import Darwin
import Foundation
import MinimuxerCommon

/// 免回环本机多端口转发桥。
///
/// minimuxer 在 `.remoteServer` 模式下连接 `127.0.0.1:<桥端口>`；本桥在
/// 本机高位端口监听，按目标端口把流量透明转发到对应的本机系统服务：
/// - `lockdownPort` → 62078（lockdownd）
/// - `remotePairingPort` → 49152 或漂移后的 remotepairingd 端口
///
/// 上游连接使用 `SLDirectLockdownTransport` 的双栈 socket 直连本机服务，
/// 不携带凭据、不解析协议、不修改系统路由，失败时直接停止并交由上层回退隧道。
final class SLDirectLockdownBridge: @unchecked Sendable {
    struct Info: Sendable {
        let host: String
        /// 对应本机 62078（lockdownd）
        let lockdownPort: UInt16
        /// 本机转发监听端口
        let remotePairingPort: UInt16
        /// 上游 remotepairingd 真实端口（Bonjour 发现，默认 49152）
        let targetRemotePairingPort: UInt16
        let route: SLDirectLockdownTransport.Route
    }

    static let shared = SLDirectLockdownBridge()

    private let lock = NSLock()
    /// 每次 stop 递增；accept/relay 循环靠它自行退出并关闭自己持有的 fd。
    private var generation: UInt64 = 0
    private var info: Info?

    private init() {}

    var current: Info? {
        lock.lock()
        defer { lock.unlock() }
        return info
    }

    /// 启动（或复用）转发桥。任何一步失败都返回 nil，由调用方回退回环隧道。
    /// `forceRefresh` 用于网络切换（Wi-Fi ↔ 个人热点）后重新验证并重建路径。
    func startIfAvailable(forceRefresh: Bool = false,
                          remotePairingPort: UInt16 = MinimuxerConstants.remotePairingPort) async -> Info? {
        if !forceRefresh, let existing = current, existing.targetRemotePairingPort == remotePairingPort {
            return existing
        }
        var probe = await SLDirectLockdownTransport.runProbe()
        if !probe.reachable, forceRefresh {
            // 网络切换瞬间（Wi-Fi ↔ 热点）可能有一次假阴性，短暂后重试一次。
            try? await Task.sleep(nanoseconds: 300_000_000)
            probe = await SLDirectLockdownTransport.runProbe()
        }
        LogStore.shared.info("免回环桥探测：\(probe.reachable ? "可用" : "不可用") · \(probe.detail)")
        for line in probe.attempts {
            LogStore.shared.info("  \(line)")
        }
        guard probe.reachable, let route = probe.route else {
            stop()
            return nil
        }
        if let existing = current,
           existing.route == route,
           existing.targetRemotePairingPort == remotePairingPort {
            return existing
        }
        stop()
        return await Task.detached(priority: .utility) {
            self.startWithRoute(route, remotePairingPort: remotePairingPort)
        }.value
    }

    /// 只标记停止；监听 fd 与已建立连接的 fd 由各自循环在 200ms 内自行关闭。
    func stop() {
        lock.lock()
        generation &+= 1
        info = nil
        lock.unlock()
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return self.generation == generation
    }

    private func makeListener() -> (fd: Int32, port: UInt16)? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            LogStore.shared.warn("免回环桥创建监听 socket 失败 errno=\(errno)")
            return nil
        }
        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0 else {
            LogStore.shared.warn("免回环桥绑定本机端口失败 errno=\(errno)")
            _ = close(fd)
            return nil
        }
        guard listen(fd, 16) == 0 else {
            LogStore.shared.warn("免回环桥监听失败 errno=\(errno)")
            _ = close(fd)
            return nil
        }
        var bound = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRC = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &boundLen)
            }
        }
        guard nameRC == 0, bound.sin_port != 0 else {
            LogStore.shared.warn("免回环桥读取监听端口失败 errno=\(errno)")
            _ = close(fd)
            return nil
        }
        return (fd, UInt16(bigEndian: bound.sin_port))
    }

    private func startWithRoute(_ route: SLDirectLockdownTransport.Route,
                                remotePairingPort: UInt16) -> Info? {
        lock.lock()
        if let existing = info, existing.targetRemotePairingPort == remotePairingPort {
            lock.unlock()
            return existing
        }
        lock.unlock()

        guard let lockdownListener = makeListener() else { return nil }
        guard let pairingListener = makeListener() else {
            _ = close(lockdownListener.fd)
            return nil
        }

        lock.lock()
        if let existing = info, existing.targetRemotePairingPort == remotePairingPort {
            lock.unlock()
            _ = close(lockdownListener.fd)
            _ = close(pairingListener.fd)
            return existing
        }
        generation &+= 1
        let gen = generation
        let created = Info(host: "127.0.0.1",
                           lockdownPort: lockdownListener.port,
                           remotePairingPort: pairingListener.port,
                           targetRemotePairingPort: remotePairingPort,
                           route: route)
        info = created
        lock.unlock()

        LogStore.shared.info(
            "免回环桥已启动：62078 → 127.0.0.1:\(created.lockdownPort)，"
            + "\(remotePairingPort) → 127.0.0.1:\(created.remotePairingPort)（\(route.label)）"
        )
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.acceptLoop(listenFD: lockdownListener.fd,
                             targetPort: MinimuxerConstants.lockdowndPort,
                             generation: gen,
                             route: route)
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.acceptLoop(listenFD: pairingListener.fd,
                             targetPort: remotePairingPort,
                             generation: gen,
                             route: route)
        }
        return created
    }

    private func acceptLoop(listenFD: Int32,
                            targetPort: UInt16,
                            generation: UInt64,
                            route: SLDirectLockdownTransport.Route) {
        defer { _ = close(listenFD) }
        while isCurrent(generation) {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let polled = poll(&pfd, 1, 200)
            guard polled > 0 else { continue }
            guard pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL) == 0 else { break }
            guard pfd.revents & Int16(POLLIN) != 0 else { continue }

            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFD, $0, &clientLen)
                }
            }
            guard clientFD >= 0 else { continue }
            let flags = fcntl(clientFD, F_GETFL, 0)
            _ = fcntl(clientFD, F_SETFL, flags | O_NONBLOCK)
            var noSigPipe: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.serve(clientFD: clientFD,
                            targetPort: targetPort,
                            route: route,
                            generation: generation)
            }
        }
    }

    private func serve(clientFD: Int32,
                       targetPort: UInt16,
                       route: SLDirectLockdownTransport.Route,
                       generation: UInt64) {
        defer { _ = close(clientFD) }
        guard isCurrent(generation) else { return }
        var seen = Set<String>()
        var details: [String] = []
        switch SLDirectLockdownTransport.openAny(port: targetPort, preferred: route, attempts: { line in
            if seen.insert(line).inserted { details.append(line) }
        }) {
        case .failure(let error):
            LogStore.shared.warn("免回环桥上游连接失败（端口 \(targetPort)）：\(error.description)")
            LogStore.shared.warn("免回环桥上游路径明细：\(details.joined(separator: "；"))")
        case .success(let upstream):
            defer { _ = close(upstream.fd) }
            let startedAt = Date()
            let stats = relay(clientFD: clientFD, upstreamFD: upstream.fd, generation: generation)
            let elapsed = String(format: "%.1f", Date().timeIntervalSince(startedAt))
            LogStore.shared.info(
                "免回环桥会话结束：端口 \(targetPort)，上行 \(stats.up) B / 下行 \(stats.down) B，"
                + "先关闭=\(stats.closer)，耗时 \(elapsed) 秒（\(upstream.route.label)）"
            )
        }
    }

    /// 双向透明转发，支持半关闭（一端 FIN 后只 shutdown 对端写方向，继续收残数）。
    private func relay(clientFD: Int32, upstreamFD: Int32, generation: UInt64) -> (up: Int, down: Int, closer: String) {
        var clientOpen = true
        var upstreamOpen = true
        var upBytes = 0
        var downBytes = 0
        var closer = "generation"
        let chunkSize = 16 * 1024

        while isCurrent(generation), clientOpen || upstreamOpen {
            var descriptors: [pollfd] = []
            if clientOpen { descriptors.append(pollfd(fd: clientFD, events: Int16(POLLIN), revents: 0)) }
            if upstreamOpen { descriptors.append(pollfd(fd: upstreamFD, events: Int16(POLLIN), revents: 0)) }
            let polled = descriptors.withUnsafeMutableBufferPointer { buf in
                poll(buf.baseAddress, nfds_t(buf.count), 200)
            }
            guard polled > 0 else { continue }

            for entry in descriptors {
                guard entry.revents != 0 else { continue }
                let fromClient = entry.fd == clientFD
                guard (fromClient && clientOpen) || (!fromClient && upstreamOpen) else { continue }
                let fromFD = entry.fd
                let toFD = fromClient ? upstreamFD : clientFD

                var chunk = [UInt8](repeating: 0, count: chunkSize)
                let received = chunk.withUnsafeMutableBytes { recv(fromFD, $0.baseAddress, $0.count, 0) }
                if received > 0 {
                    var sent = 0
                    while sent < received {
                        let written = chunk.withUnsafeBytes { raw -> Int in
                            guard let base = raw.baseAddress else { return -1 }
                            return send(toFD, base.advanced(by: sent), received - sent, 0)
                        }
                        if written > 0 {
                            sent += written
                        } else if written < 0 && (errno == EINTR || errno == EAGAIN) {
                            var out = pollfd(fd: toFD, events: Int16(POLLOUT), revents: 0)
                            _ = poll(&out, 1, 200)
                            continue
                        } else {
                            closer = "发送失败 errno=\(errno)"
                            return (upBytes, downBytes, closer)
                        }
                    }
                    if fromClient { upBytes += received } else { downBytes += received }
                } else if received == 0 {
                    closer = fromClient ? "client" : "upstream"
                    _ = shutdown(toFD, SHUT_WR)
                    if fromClient { clientOpen = false } else { upstreamOpen = false }
                    break
                } else if errno != EINTR && errno != EAGAIN {
                    closer = "接收失败 errno=\(errno)"
                    return (upBytes, downBytes, closer)
                }
            }
        }
        return (upBytes, downBytes, closer)
    }
}
