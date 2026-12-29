import Foundation
import Network
import UIKit

/// 无 Wi-Fi 纯流量续签联动协调器。
///
/// 仅在「纯蜂窝流量 + 本机回环隧道不可达 + 用户已开启联动」时拉起系统快捷指令，
/// 收到 `sltool://cellular-refresh-ready` 回调或有界超时后，轮询隧道是否真正就绪。
/// 不绕过本机回环隧道，只把「短暂关蜂窝数据清回环路由 + 连 LocalDevVPN + 恢复蜂窝数据」自动化。
enum SLCellularRefreshCoordinator {
    /// 等快捷指令回调的上限（切飞行模式 + 连 LocalDevVPN 通常 2~5 秒；
    /// 同时给 AppIntents 的 27 秒续签哨兵留足余量）。
    private static let shortcutTimeoutSeconds: Double = 12
    /// 回调后轮询隧道就绪的次数与间隔（16 × 150ms ≈ 2.4s）。
    private static let settleAttempts = 16
    private static let settleIntervalNanos: UInt64 = 150_000_000
    /// 快捷指令在回调之后才「打开蜂窝数据」恢复外网，最多等 5 秒再交给续签流程。
    /// 与 12s 回调 + 2.4s 隧道轮询合计 ≈ 19.4s，低于 AppIntents 27s 哨兵。
    private static let wanWaitTimeoutNanos: UInt64 = 5_000_000_000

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
                                  servicePort: UInt16,
                                  skipInitialProbe: Bool = false) async -> Bool {
        if !skipInitialProbe, probeReachable(peer: peer, port: servicePort) {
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
            return await waitForExisting(gen: existingGen, peer: peer, port: servicePort)
        }
        generation &+= 1
        let gen = generation
        waitingGeneration = gen
        lock.unlock()

        guard let url = SLCellularRefreshSettings.runShortcutURL(generation: gen) else {
            clearPending(gen: gen)
            return false
        }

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
            if probeReachable(peer: peer, port: servicePort) {
                LogStore.shared.info("纯流量联动：本机回环隧道已就绪（第 \(attempt + 1) 次探测）")
                await waitForInternetBeforeResuming()
                return true
            }
            if attempt + 1 < settleAttempts {
                try? await Task.sleep(nanoseconds: settleIntervalNanos)
            }
        }
        LogStore.shared.warn("纯流量联动：快捷指令已返回，但本机回环隧道仍未就绪")
        return false
    }

    private static func waitForExisting(gen: UInt64?, peer: String, port: UInt16) async -> Bool {
        for _ in 0..<settleAttempts {
            if Task.isCancelled { return false }
            if probeReachable(peer: peer, port: port) {
                await waitForInternetBeforeResuming()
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

    /// 纯流量编排里，快捷指令在「打开 SLtool 回调链接」之后才执行「打开蜂窝数据」，
    /// 所以回调到达瞬间可能仍无外网；SLtool 紧接着要向 Apple 门户核对证书状态，
    /// 太早发请求会撞上「似乎已断开与互联网的连接」。这里短暂等待有效 WAN 路由恢复。
    ///
    /// 用一次 NWPathMonitor 订阅而非反复建损坏检查器；超时也直接放行，
    /// 让后续证书校验层自己的瞬时离线重试兜底，不会卡住任务卡。
    private static func waitForInternetBeforeResuming() async {
        let hasWAN = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let monitor = NWPathMonitor()
            let finishLock = NSLock()
            var resumed = false
            // 强捕获 monitor：它是局部对象，若无强引用会在闭包返回后立刻释放，
            // pathUpdateHandler 永远不会回调；cancel 后底层队列/句柄已释放。
            // 锁内只决定胜负，避免 pathUpdateHandler 与超时 Task 重复 resume。
            let finish: (Bool) -> Void = { ok in
                finishLock.lock()
                guard !resumed else { finishLock.unlock(); return }
                resumed = true
                finishLock.unlock()
                monitor.cancel()
                continuation.resume(returning: ok)
            }
            monitor.pathUpdateHandler = { path in
                guard path.status == .satisfied else { return }
                // utun 自身可能让 path.satisfied，必须确认真实 WAN 接口在线
                if path.usesInterfaceType(.cellular) || path.usesInterfaceType(.wifi) {
                    finish(true)
                }
            }
            monitor.start(queue: DispatchQueue.global(qos: .utility))
            Task {
                try? await Task.sleep(nanoseconds: wanWaitTimeoutNanos)
                finish(false)
            }
        }
        LogStore.shared.info("纯流量联动：外网恢复等待=\(hasWAN ? "已就绪" : "超时（交给证书层重试兜底）")")
    }

    private static func clearPending(gen: UInt64) {
        lock.lock()
        guard waitingGeneration == gen else {
            lock.unlock()
            return
        }
        waitingGeneration = nil
        pendingContinuation = nil
        lock.unlock()
    }

    private static func probeReachable(peer: String, port: UInt16) -> Bool {
        guard SLLoopbackTunnel.hasUTunInterface() else { return false }
        for _ in 0..<2 {
            if SLLoopbackTunnel.isReachable(host: peer, port: port, timeoutMs: 800) { return true }
        }
        return false
    }
}
