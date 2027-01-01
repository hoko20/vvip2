import Foundation
import Network
import UIKit

/// 无 Wi-Fi 纯流量续签联动协调器（分阶段：外网阶段 / 隧道阶段）。
///
/// 纯蜂窝下 `pdp_ip0` 与 `10.7.0.1` 回环路由互斥，无法同时拥有外网与本机回环。
/// 因此把一次续签拆成两个不重叠的时间窗：
/// - 外网阶段（蜂窝数据开）：证书校验、App ID / 描述文件申请等 Apple 门户请求；
/// - 隧道阶段（蜂窝数据关 + LocalDevVPN 已连）：设备连接、IPA 上传、安装/注入描述文件，
///   全走本机回环，不需要外网。
/// 仅在「纯蜂窝流量 + 本机回环隧道不可达 + 用户已开启联动」时拉起系统快捷指令，
/// 收到 `sltool://cellular-refresh-ready` 回调或有界超时后，轮询隧道是否真正就绪；
/// 隧道阶段结束后再单独拉起「恢复数据网」指令恢复外网。不绕过本机回环隧道。
enum SLCellularRefreshCoordinator {
    /// 线程安全地持有等待期间的 UIBackgroundTaskIdentifier，供过期回调与正常结束两侧配对。
    private final class BackgroundWaitToken {
        private let lock = NSLock()
        private var id: UIBackgroundTaskIdentifier = .invalid

        func set(_ newID: UIBackgroundTaskIdentifier) {
            lock.lock()
            id = newID
            lock.unlock()
        }

        func end() {
            lock.lock()
            let current = id
            id = .invalid
            lock.unlock()
            if current != .invalid { UIApplication.shared.endBackgroundTask(current) }
        }
    }

    /// 等快捷指令回调的上限（关蜂窝数据 + 连 LocalDevVPN 通常 2~5 秒；
    /// 同时给 AppIntents 的 27 秒续签哨兵留足余量）。
    private static let shortcutTimeoutSeconds: Double = 12
    /// 回调后轮询隧道就绪的次数与间隔（16 × 150ms ≈ 2.4s）。
    private static let settleAttempts = 16
    private static let settleIntervalNanos: UInt64 = 150_000_000
    /// 12s 回调 + 2.4s 隧道轮询合计 ≈ 14.4s，低于 AppIntents 27s 哨兵。
    /// 回调时刻意保持蜂窝数据关闭，不再等待外网（外网请求已前置到隧道阶段之前）。
    private static let wanPollIntervalNanos: UInt64 = 200_000_000

    /// 常驻监控外网路径，避免每次等待都新建 NWPathMonitor 并在回调里 cancel/resume 造成挂死。
    private static let wanMonitor: NWPathMonitor = {
        let monitor = NWPathMonitor()
        monitor.start(queue: DispatchQueue.global(qos: .utility))
        return monitor
    }()

    private static let lock = NSLock()
    private static var generation: UInt64 = 0
    private static var waitingGeneration: UInt64?
    private static var pendingContinuation: CheckedContinuation<Bool, Never>?

    /// 处理 `sltool://cellular-refresh-ready`（含 `?g=<generation>`），
    /// 返回是否消费了本次回调。普通 URL 直接返回 false。
    @discardableResult
    static func handleCallback(_ url: URL) -> Bool {
        guard url.scheme == SLCellularRefreshSettings.callbackScheme,
              url.host == SLCellularRefreshSettings.callbackHost else { return false }

        let gen = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == "g" })?
            .value
            .flatMap(UInt64.init)

        lock.lock()
        guard let currentGen = waitingGeneration,
              (gen == nil || gen == currentGen),
              let continuation = pendingContinuation else {
            lock.unlock()
            LogStore.shared.info("收到纯流量联动回调，但当前没有在途等待（可能由快捷指令直接触发续签）")
            return false
        }
        waitingGeneration = nil
        pendingContinuation = nil
        lock.unlock()
        continuation.resume(returning: true)
        return true
    }

    /// 确保本机回环隧道可达。
    /// - Returns: `true` 表示隧道已就绪；`false` 表示不满足联动条件、无法拉起快捷指令或超时。
    static func ensureTunnelReady(peer: String,
                                  servicePorts: [UInt16],
                                  skipInitialProbe: Bool = false) async -> Bool {
        guard !servicePorts.isEmpty else { return false }
        if !skipInitialProbe, probeReachable(peer: peer, ports: servicePorts) {
            return true
        }
        guard SLCellularRefreshSettings.enabled, SLLoopbackTunnel.isCellularOnly() else {
            return false
        }

        // 先做无副作用的 URL / canOpenURL 检查，再原子占用在途槽位，
        // 避免 await MainActor.run 期间被并发调用抢占 generation。
        guard let probeURL = SLCellularRefreshSettings.runShortcutURL() else { return false }
        let canOpen = await MainActor.run { () -> Bool in
            UIApplication.shared.canOpenURL(probeURL)
        }
        guard canOpen else {
            LogStore.shared.warn("纯流量联动：无法打开系统「快捷指令」，请确认已安装且 Info.plist 已声明 shortcuts")
            return false
        }

        lock.lock()
        // 已有在途联动：不重复弹快捷指令，只做有界轮询等待在途结果把隧道带起来。
        if pendingContinuation != nil || waitingGeneration != nil {
            let existingGen = waitingGeneration
            lock.unlock()
            return await waitForExisting(gen: existingGen, peer: peer, ports: servicePorts)
        }
        generation &+= 1
        let gen = generation
        waitingGeneration = gen
        lock.unlock()

        guard let url = SLCellularRefreshSettings.runShortcutURL(generation: gen) else {
            clearPending(gen: gen)
            return false
        }

        // 切到系统快捷指令后本 App 会进后台；即使静音保活被系统回收，
        // 也用 UIBackgroundTask 撑住这段等待，并在配额到期时主动解挂 continuation，
        // 避免 12 秒 Task.sleep 在挂起期间冻结、流水线永远停在「连接设备」。
        let waitToken = BackgroundWaitToken()
        let waitID = await MainActor.run {
            UIApplication.shared.beginBackgroundTask(withName: "SLtool 纯流量联动等待") {
                SLCellularRefreshCoordinator.clearPending(gen: gen)
                waitToken.end()
            }
        }
        waitToken.set(waitID)
        defer { waitToken.end() }

        // 先安装 continuation 再异步 open，消除「回调早于等待注册」的竞态。
        let callbackArrived = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            lock.lock()
            guard waitingGeneration == gen, pendingContinuation == nil else {
                lock.unlock()
                continuation.resume(returning: false)
                return
            }
            pendingContinuation = continuation
            lock.unlock()

            Task {
                try? await Task.sleep(nanoseconds: UInt64(SLCellularRefreshCoordinator.shortcutTimeoutSeconds * 1_000_000_000))
                SLCellularRefreshCoordinator.clearPending(gen: gen)
            }
            DispatchQueue.main.async {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            }
        }

        LogStore.shared.info("纯流量联动：快捷指令回调到达=\(callbackArrived)，开始轮询本机回环隧道")
        for attempt in 0..<settleAttempts {
            if Task.isCancelled { return false }
            if probeReachable(peer: peer, ports: servicePorts) {
                LogStore.shared.info("纯流量联动：本机回环隧道已就绪（第 \(attempt + 1) 次探测，蜂窝保持关闭）")
                return true
            }
            if attempt + 1 < settleAttempts {
                try? await Task.sleep(nanoseconds: settleIntervalNanos)
            }
        }
        LogStore.shared.warn("纯流量联动：快捷指令已返回，但本机回环隧道仍未就绪")
        return false
    }

    private static func waitForExisting(gen: UInt64?, peer: String, ports: [UInt16]) async -> Bool {
        for _ in 0..<settleAttempts {
            if Task.isCancelled { return false }
            if probeReachable(peer: peer, ports: ports) {
                return true
            }
            lock.lock()
            let stillWaiting = (waitingGeneration == gen && pendingContinuation != nil)
            lock.unlock()
            if !stillWaiting { return false }
            try? await Task.sleep(nanoseconds: settleIntervalNanos)
        }
        return false
    }

    /// 隧道阶段结束后恢复蜂窝数据（外网），供下一轮 Apple 门户请求使用。
    /// 仅拉起用户配置的「恢复数据网」快捷指令，不等待回调；8 秒节流防止冷启动自愈与
    /// 外网前置在同一无网窗口里重复拉起。外网一旦恢复就清零节流，不影响后续隧道结束恢复。
    /// Wi-Fi 或未开启联动时立即返回，零副作用。
    ///
    /// 关键：联动已「关闭蜂窝数据」时 pdp_ip* 无 IPv4，isCellularOnly() 为 false，
    /// 所以这里必须用 isNoWiFi()，否则停在关网状态后永远无法恢复外网。
    private static let restoreCooldown: TimeInterval = 8
    private static let restoreLock = NSLock()
    private static var lastRestoreAt: Date = .distantPast

    private static func clearRestoreCooldown() {
        restoreLock.lock()
        lastRestoreAt = .distantPast
        restoreLock.unlock()
    }

    /// - Parameter afterTunnel: 隧道阶段结束后的恢复调用。前置自愈阶段可能刚拉过一次
    ///   恢复指令并留下 8 秒冷却，若隧道结束恢复也吃这个冷却，手机会停在关蜂窝无外网状态；
    ///   故隧道结束路径用 1.5 秒短防抖，前置路径仍用 8 秒防抖。
    static func restoreInternet(afterTunnel: Bool = false) {
        guard SLCellularRefreshSettings.enabled, SLLoopbackTunnel.isNoWiFi() else { return }
        guard !hasInternet() else { return }
        let now = Date()
        let cooldown: TimeInterval = afterTunnel ? 1.5 : restoreCooldown
        restoreLock.lock()
        guard now.timeIntervalSince(lastRestoreAt) > cooldown else {
            restoreLock.unlock()
            return
        }
        lastRestoreAt = now
        restoreLock.unlock()
        guard let url = SLCellularRefreshSettings.restoreShortcutURL() else { return }
        LogStore.shared.info("纯流量联动：拉起恢复数据网快捷指令「\(SLCellularRefreshSettings.restoreShortcutName)」（隧道后=\(afterTunnel)）")
        Task { @MainActor in
            guard UIApplication.shared.canOpenURL(url) else { return }
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    }

    /// 冷启动自愈（默认关）：自身覆盖安装重启可能打断最后一次「恢复数据网」指令，
    /// 导致手机停在关蜂窝状态。仅在「开关开 + 联动开 + 无 Wi-Fi + 实测无外网」时拉起恢复指令；
    /// 每次进程启动最多检查一次，Wi-Fi 下零副作用。
    private static var startupRestoreChecked = false

    static func restoreInternetOnLaunchIfNeeded() {
        guard !startupRestoreChecked else { return }
        startupRestoreChecked = true
        guard SLCellularRefreshSettings.startupRestoreEnabled,
              SLCellularRefreshSettings.enabled,
              SLLoopbackTunnel.isNoWiFi() else { return }
        // 延后 0.5s 让常驻 WAN monitor 拿到有效路径，且不阻塞启动主线程。
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
            guard !hasInternet() else { return }
            LogStore.shared.info("纯流量联动：冷启动自愈，无 Wi-Fi 且无外网，拉起恢复数据网快捷指令")
            restoreInternet()
        }
    }

    /// 外网阶段前置：若上一次停在「关蜂窝数据」状态，先恢复蜂窝并等 WAN 就绪再发门户请求。
    /// 有界轮询常驻 `wanMonitor.currentPath`，不在 pathUpdateHandler 里 cancel/resume，
    /// 超时直接放行交给证书层重试兜底，不会挂死。
    static func ensureInternetBeforePortal() async {
        guard SLCellularRefreshSettings.enabled, SLLoopbackTunnel.isNoWiFi() else { return }
        if hasInternet() {
            clearRestoreCooldown()
            return
        }
        LogStore.shared.info("纯流量联动：外网阶段前无 WAN，先拉起恢复数据网快捷指令")
        restoreInternet()
        // 7 秒窗口：给「SL恢复数据网」打开蜂窝 + 系统网络栈建链留足时间，
        // 避免恢复尚未生效就进入隧道阶段、与「SL流量续签」两条快捷指令撞车。
        // 12s 回调 + 2.4s 隧道轮询 + 7s ≈ 21.4s，仍低于 AppIntents 27s 哨兵。
        let deadline = Date().addingTimeInterval(7)
        while Date() < deadline {
            if Task.isCancelled { return }
            if hasInternet(quick: true) {
                clearRestoreCooldown()
                LogStore.shared.info("纯流量联动：外网阶段 WAN 已就绪")
                return
            }
            try? await Task.sleep(nanoseconds: wanPollIntervalNanos)
        }
        // 超时不清冷却：隧道后恢复走独立的 1.5 秒短防抖，不需要清 8 秒冷却；
        // 若在此清掉，外层 catch 的失败兜底会在几秒内重复拉起「恢复数据网」。
        LogStore.shared.warn("纯流量联动：外网阶段等待 WAN 超时，交给证书层重试兜底")
    }

    /// 真实外网判据：NWPath 在蜂窝刚关闭时仍可能短暂显示 satisfied，
    /// 补 Apple 门户 IP 的 TCP 探测，避免误判「有外网」而跳过恢复蜂窝。
    /// 纯蜂窝刚恢复时 250ms 单次探测容易因建链抖动误判「无 WAN」，导致每一轮
    /// 都多余拉起「恢复数据网」并与随后的「SL流量续签」撞车；故判定默认给
    /// 3 × 500ms 机会，5/7 秒轮询则传 quick=true 用 1 × 400ms 保持轮询节奏。
    private static func hasInternet(quick: Bool = false) -> Bool {
        let path = wanMonitor.currentPath
        guard path.status == .satisfied,
              (path.usesInterfaceType(.cellular) || path.usesInterfaceType(.wifi)) else { return false }
        if quick {
            return SLLoopbackTunnel.isReachable(host: "17.0.0.1", port: 443, timeoutMs: 400)
        }
        for _ in 0..<3 {
            if SLLoopbackTunnel.isReachable(host: "17.0.0.1", port: 443, timeoutMs: 500) {
                return true
            }
        }
        return false
    }

    private static func clearPending(gen: UInt64) {
        lock.lock()
        guard waitingGeneration == gen else {
            lock.unlock()
            return
        }
        waitingGeneration = nil
        let continuation = pendingContinuation
        pendingContinuation = nil
        lock.unlock()
        // 超时路径必须解挂，否则 withCheckedContinuation 永不返回，诊断卡一直「测试中…」。
        continuation?.resume(returning: false)
    }

    private static func probeReachable(peer: String, ports: [UInt16]) -> Bool {
        guard SLLoopbackTunnel.hasUTunInterface() else { return false }
        for port in ports {
            for _ in 0..<2 {
                if SLLoopbackTunnel.isReachable(host: peer, port: port, timeoutMs: 800) { return true }
            }
        }
        return false
    }
}
