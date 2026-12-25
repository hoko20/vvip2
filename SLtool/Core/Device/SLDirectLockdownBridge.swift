import Darwin
import Foundation
import MinimuxerCommon

/// 免回环本机 lockdownd 转发桥。
///
/// minimuxer 在 `.remoteServer` 模式下连接 `127.0.0.1:<桥端口>`；本桥在本机高位端口监听，
/// 把流量透明转发到本机 lockdownd（62078），上游连接使用 `SLDirectLockdownTransport`
/// 的免回环路径（`::ffff:<接口IPv4>` + `IPV6_BOUND_IF=lo0` + 接口源地址）。
///
/// 只转发 62078：iOS 的 remotepairingd（49152）会立即断开来自本机自身地址的连接，
/// 远程配对（RPPairing）只能走本机回环隧道。
final class SLDirectLockdownBridge: @unchecked Sendable {
    struct Info: Sendable {
        let host: String
        /// 本机转发监听端口（`127.0.0.1:<lockdownPort>` → 62078）
        let lockdownPort: UInt16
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
    func startIfAvailable(forceRefresh: Bool = false) async -> Info? {
        if !forceRefresh, let existing = current {
            return existing
        }
        var probe = await SLDirectLockdownTransport.runProbe()
        if !probe.reachable, forceRefresh {
            // 网络切换瞬间（Wi-Fi ↔ 热点）可能有一次假阴性，短暂后重试一次。
            try? await Task.sleep(nanoseconds: 300_000_000)
            probe = await SLDirectLockdownTransport.runProbe()
        }
        LogStore.shared.info("免回环直连探测：\(probe.reachable ? "可用" : "不可用") · \(probe.detail)")
        for line in probe.attempts {
            LogStore.shared.info("  \(line)")
        }
        guard probe.reachable, let route = probe.route else {
            stop()
            return nil
        }
        if let existing = current, existing.route == route {
            return existing
        }
        stop()
        return await Task.detached(priority: .utility) {
            self.startWithRoute(route)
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

    /// 为 Classic 免回环直连提供一条标准 `127.0.0.1` IPv4 socket。
    ///
    /// 之前把 `AF_INET6` + `::ffff:<en0 IP>` + `IPV6_BOUND_IF=lo0` 的 fd 直接交给
    /// Rust `idevice_from_fd`，tokio/jktcp 软件 TCP 栈就跑在非常规 IPv4-mapped socket 上：
    /// 控制帧（lockdownd / 心跳 / CoreDeviceProxy / RSD 握手）都正常，
    /// 但大块 AFC 上传会在 0 KB 处 `RwAfc: Socket(Kind(TimedOut))`。
    /// 而远程配对 + 本机回环隧道走的是标准 IPv4 loopback socket，安装一直正常。
    ///
    /// 这里在 `127.0.0.1` 开临时端口，由本桥把流量透明转发到免回环上游，
    /// 返回给 Rust 的是标准 IPv4 loopback client fd（阻塞模式，由 `idevice_from_fd`
    /// 自行 dup 并设非阻塞）。这样 Rust 侧看到的 socket 形态与远程配对回环一致。
    func openProxiedConnection(to targetPort: UInt16,
                               preferred: SLDirectLockdownTransport.Route? = nil) -> Int32? {
        let listenFD = socket(AF_INET, SOCK_STREAM, 0)
        guard listenFD >= 0 else {
            LogStore.shared.warn("免回环代理创建监听 socket 失败 errno=\(errno)")
            return nil
        }
        defer { _ = close(listenFD) }
        var reuse: Int32 = 1
        _ = setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var noSigPipe: Int32 = 1
        _ = setsockopt(listenFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bindRC: Int32 = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0 else {
            LogStore.shared.warn("免回环代理绑定本机端口失败 errno=\(errno)")
            return nil
        }
        guard listen(listenFD, 1) == 0 else {
            LogStore.shared.warn("免回环代理监听失败 errno=\(errno)")
            return nil
        }
        var bound = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRC: Int32 = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(listenFD, $0, &boundLen)
            }
        }
        guard nameRC == 0, bound.sin_port != 0 else {
            LogStore.shared.warn("免回环代理读取监听端口失败 errno=\(errno)")
            return nil
        }

        // 标准 IPv4 阻塞 socket 连到临时监听端口，idevice_from_fd 会接管这条 fd。
        let clientFD = socket(AF_INET, SOCK_STREAM, 0)
        guard clientFD >= 0 else { return nil }
        _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var dest = sockaddr_in()
        dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dest.sin_family = sa_family_t(AF_INET)
        dest.sin_addr.s_addr = inet_addr("127.0.0.1")
        dest.sin_port = bound.sin_port
        let connectRC: Int32 = withUnsafePointer(to: &dest) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(clientFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connectRC == 0 else {
            _ = close(clientFD)
            LogStore.shared.warn("免回环代理本机连接失败 errno=\(errno)")
            return nil
        }
        let acceptedFD = accept(listenFD, nil, nil)
        guard acceptedFD >= 0 else {
            _ = close(clientFD)
            LogStore.shared.warn("免回环代理 accept 失败 errno=\(errno)")
            return nil
        }
        _ = setsockopt(acceptedFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var seen = Set<String>()
        var details: [String] = []
        guard case .success(let upstream) = SLDirectLockdownTransport.openAny(
            port: targetPort,
            preferred: preferred,
            attempts: { line in
                if seen.insert(line).inserted { details.append(line) }
            }
        ) else {
            _ = close(acceptedFD)
            _ = close(clientFD)
            LogStore.shared.warn("免回环代理上游连接失败（端口 \(targetPort)）")
            if !details.isEmpty {
                LogStore.shared.warn("免回环代理上游路径明细：\(details.joined(separator: "；"))")
            }
            return nil
        }

        SLDirectLockdownTransport.setNonBlocking(acceptedFD)
        SLDirectLockdownTransport.setNonBlocking(upstream.fd)
        lock.lock()
        let gen = generation
        lock.unlock()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer {
                _ = close(acceptedFD)
                _ = close(upstream.fd)
            }
            guard let self else { return }
            let startedAt = Date()
            let stats = self.relay(clientFD: acceptedFD,
                                   upstreamFD: upstream.fd,
                                   generation: gen)
            let elapsed = String(format: "%.1f", Date().timeIntervalSince(startedAt))
            LogStore.shared.info(
                "免回环代理会话结束：端口 \(targetPort)，上行 \(stats.up) B / 下行 \(stats.down) B，"
                + "先关闭=\(stats.closer)，耗时 \(elapsed) 秒（\(upstream.route.label)）"
            )
        }
        return clientFD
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

    private func startWithRoute(_ route: SLDirectLockdownTransport.Route) -> Info? {
        lock.lock()
        if let existing = info {
            lock.unlock()
            return existing
        }
        lock.unlock()

        guard let lockdownListener = makeListener() else { return nil }

        lock.lock()
        if let existing = info {
            lock.unlock()
            _ = close(lockdownListener.fd)
            return existing
        }
        generation &+= 1
        let gen = generation
        let created = Info(host: "127.0.0.1",
                           lockdownPort: lockdownListener.port,
                           route: route)
        info = created
        lock.unlock()

        LogStore.shared.info("免回环桥已启动：127.0.0.1:\(created.lockdownPort) → 本机 62078（\(route.label)）")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.acceptLoop(listenFD: lockdownListener.fd,
                             generation: gen,
                             route: route)
        }
        return created
    }

    private func acceptLoop(listenFD: Int32,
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
                            route: route,
                            generation: generation)
            }
        }
    }

    private func serve(clientFD: Int32,
                       route: SLDirectLockdownTransport.Route,
                       generation: UInt64) {
        defer { _ = close(clientFD) }
        guard isCurrent(generation) else { return }
        var seen = Set<String>()
        var details: [String] = []
        switch SLDirectLockdownTransport.openAny(port: MinimuxerConstants.lockdowndPort,
                                                 preferred: route,
                                                 attempts: { line in
            if seen.insert(line).inserted { details.append(line) }
        }) {
        case .failure(let error):
            LogStore.shared.warn("免回环桥上游连接失败（端口 62078）：\(error.description)")
            if !details.isEmpty {
                LogStore.shared.warn("免回环桥上游路径明细：\(details.joined(separator: "；"))")
            }
        case .success(let upstream):
            defer { _ = close(upstream.fd) }
            SLDirectLockdownTransport.setNonBlocking(upstream.fd)
            let startedAt = Date()
            let stats = relay(clientFD: clientFD, upstreamFD: upstream.fd, generation: generation)
            let elapsed = String(format: "%.1f", Date().timeIntervalSince(startedAt))
            LogStore.shared.info(
                "免回环桥会话结束：端口 62078，上行 \(stats.up) B / 下行 \(stats.down) B，"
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
                    // 记录真正先关闭的一方：半关闭后另一方向也会 EOF，不能覆盖首个原因。
                    if closer == "generation" {
                        closer = fromClient ? "client" : "upstream"
                    }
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
