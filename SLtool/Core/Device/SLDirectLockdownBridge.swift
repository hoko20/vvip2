import Darwin
import Foundation

/// 免回环直连的本机转发桥。
///
/// 原理：沙盒只拦本机 62078/49152 等系统服务端口的回环连接，不拦其它本地高位端口。
/// 本桥在 `127.0.0.1:<临时端口>` 上监听两个端口，把 minimuxer 发来的流量
/// 原样转发到 `SLDirectLockdownProbe.openUpstream(route:port:)` 建立的双栈 socket
/// （`IPV6_BOUND_IF=lo0` + 非回环 IPv4 源地址 → 本机真服务端口）：
/// - `lockdownPort` → 62078（lockdownd）
/// - `remotePairingPort` → 49152（remoted，远程配对/RSD 必需）
///
/// 这样不必替换 minimuxer 预编译的 `idevice_tcp_provider_new`，失败时也可直接
/// 停止桥并回退到原 LocalDevVPN 路径；不携带任何凭据，不做协议解析。
final class SLDirectLockdownBridge: @unchecked Sendable {
    struct Info: Sendable {
        let host: String
        /// 对应本机 62078（lockdownd）
        let lockdownPort: UInt16
        /// 对应本机 49152（remoted / remote pairing）
        let remotePairingPort: UInt16
        let route: SLDirectLockdownRoute
        /// 49152 上游实测可用的建连策略
        let rpStrategy: SLDirectLockdownUpstreamStrategy
    }

    static let shared = SLDirectLockdownBridge()

    private let lock = NSLock()
    /// 每次 stop 递增；各 accept/relay 循环靠它自行退出并关闭自己持有的 fd，
    /// 避免跨线程 close 同一个 fd 造成双重关闭或 fd 复用竞态。
    private var generation: UInt64 = 0
    private var info: Info?
    /// 最近一次 49152（remoted）拒绝原因，供上层给出准确提示，不误导成「没开 LocalDevVPN」。
    private var lastRSDFailure: String?

    private init() {}

    var current: Info? {
        lock.lock()
        defer { lock.unlock() }
        return info
    }

    var rsdFailureReason: String? {
        lock.lock()
        defer { lock.unlock() }
        return lastRSDFailure
    }

    /// 启动（或复用）转发桥。任何一步失败都返回 nil，由调用方回退 LocalDevVPN。
    /// `forceRefresh` 用于网络切换（Wi-Fi ↔ 个人热点）后重新验证并重建路由。
    func startIfAvailable(forceRefresh: Bool = false) async -> Info? {
        if !forceRefresh, let existing = current { return existing }
        let found = await SLDirectLockdownProbe.resolveBestRoute()
        guard let route = found.route else {
            for line in found.attempts {
                LogStore.shared.info("免回环桥探测：\(line)")
            }
            stop()
            return nil
        }
        if let existing = current, existing.route == route {
            return existing
        }
        stop()
        return await Task.detached(priority: .utility) { self.startWithRoute(route) }.value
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

    /// 在 127.0.0.1 上开一个系统分配的高位端口并进入监听。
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

    private func startWithRoute(_ route: SLDirectLockdownRoute) -> Info? {
        lock.lock()
        if let existing = info {
            lock.unlock()
            return existing
        }
        lock.unlock()

        // 49152（remoted / RSD）的 TLS 服务可能对源地址有更严格校验：
        // 仅做 TCP 连通不够，必须实测 ClientHello 后是否收到响应，否则会
        // 反复「上行 188 B → 下行 0 B → errno=54」并白等十余秒握手超时。
        let rsd = SLDirectLockdownProbe.probeRemotePairing(route: route)
        for line in rsd.attempts {
            LogStore.shared.info("免回环桥 49152 预检：\(line)")
        }
        guard let rpStrategy = rsd.strategy else {
            let reason = "49152（remoted）拒绝免回环源地址（TLS 探测帧发出后被重置或超时）"
            lock.lock()
            lastRSDFailure = reason
            lock.unlock()
            LogStore.shared.warn("免回环桥不可用：\(reason)，请打开 LocalDevVPN 兜底")
            return nil
        }
        lock.lock()
        lastRSDFailure = nil
        if let existing = info {
            lock.unlock()
            return existing
        }

        guard let lockdownListener = makeListener() else {
            lock.unlock()
            return nil
        }
        guard let rpListener = makeListener() else {
            _ = close(lockdownListener.fd)
            lock.unlock()
            return nil
        }

        generation &+= 1
        let gen = generation
        let created = Info(
            host: "127.0.0.1",
            lockdownPort: lockdownListener.port,
            remotePairingPort: rpListener.port,
            route: route,
            rpStrategy: rpStrategy
        )
        info = created
        lock.unlock()

        LogStore.shared.info(
            "免回环桥已启动：lockdown 127.0.0.1:\(created.lockdownPort) → 62078，"
            + "remoted 127.0.0.1:\(created.remotePairingPort) → 49152[\(rpStrategy.rawValue)]（\(route.label)）"
        )
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.acceptLoop(
                listenFD: lockdownListener.fd,
                generation: gen,
                route: route,
                upstreamPort: SLDirectLockdownProbe.lockdownPort,
                rpStrategy: rpStrategy
            )
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.acceptLoop(
                listenFD: rpListener.fd,
                generation: gen,
                route: route,
                upstreamPort: SLDirectLockdownProbe.remotePairingPort,
                rpStrategy: rpStrategy
            )
        }
        return created
    }

    private func acceptLoop(listenFD: Int32, generation: UInt64, route: SLDirectLockdownRoute, upstreamPort: UInt16, rpStrategy: SLDirectLockdownUpstreamStrategy) {
        defer { _ = close(listenFD) }
        while isCurrent(generation) {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let polled = poll(&pfd, 1, 200)
            guard polled > 0 else { continue }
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
                self?.serve(
                    clientFD: clientFD,
                    route: route,
                    upstreamPort: upstreamPort,
                    rpStrategy: rpStrategy,
                    generation: generation
                )
            }
        }
    }

    private func serve(
        clientFD: Int32,
        route: SLDirectLockdownRoute,
        upstreamPort: UInt16,
        rpStrategy: SLDirectLockdownUpstreamStrategy,
        generation: UInt64
    ) {
        defer { _ = close(clientFD) }
        guard isCurrent(generation) else { return }
        let upstream: Result<Int32, SLDirectLockdownError> = upstreamPort == SLDirectLockdownProbe.remotePairingPort
            ? SLDirectLockdownProbe.openRemotePairingUpstream(route: route, strategy: rpStrategy)
            : SLDirectLockdownProbe.openUpstream(route: route, port: upstreamPort)
        switch upstream {
        case .failure(let reason):
            LogStore.shared.warn("免回环桥上游连接失败（端口 \(upstreamPort)）：\(reason)")
        case .success(let upstreamFD):
            defer { _ = close(upstreamFD) }
            let startedAt = Date()
            let stats = relay(clientFD: clientFD, upstreamFD: upstreamFD, generation: generation)
            let elapsed = String(format: "%.1f", Date().timeIntervalSince(startedAt))
            let suffix = upstreamPort == SLDirectLockdownProbe.remotePairingPort ? "[\(rpStrategy.rawValue)]" : ""
            LogStore.shared.info(
                "免回环桥会话结束：端口 \(upstreamPort)\(suffix)，上行 \(stats.up) B / 下行 \(stats.down) B，"
                + "先关闭=\(stats.closer)，耗时 \(elapsed) 秒（\(route.label)）"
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
