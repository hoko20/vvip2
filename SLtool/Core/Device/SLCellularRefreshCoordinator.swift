import Foundation
import UIKit

/// 无 Wi-Fi 纯流量续签联动协调器。
///
/// 仅在「纯蜂窝流量 + 本机回环隧道不可达 + 用户已开启联动」时拉起系统快捷指令，
/// 收到 `sltool://cellular-refresh-ready` 回调或有界超时后，轮询隧道是否真正就绪。
/// 不绕过本机回环隧道，只把「手动切飞行模式 / 蜂窝数据并连 LocalDevVPN」自动化。
enum SLCellularRefreshCoordinator {
    /// 等快捷指令回调的上限（切飞行模式 + 连 LocalDevVPN 通常 2~5 秒；
    /// 同时给 AppIntents 的 27 秒续签哨兵留足余量）。
    private static let shortcutTimeoutSeconds: Double = 12
    /// 回调后轮询隧道就绪的次数与间隔（16 × 150ms ≈ 2.4s）。
    private static let settleAttempts = 16
    private static let settleIntervalNanos: UInt64 = 150_000_000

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
            if probeReachable(peer: peer, port: port) { return true }
            lock.lock()
            let stillWaiting = (waitingGeneration == gen && pendingContinuation != nil)
            lock.unlock()
            if !stillWaiting { return false }
            try? await Task.sleep(nanoseconds: settleIntervalNanos)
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
