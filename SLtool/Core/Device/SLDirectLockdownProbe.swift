import Darwin
import Foundation
import UIKit

/// 免回环直连能力探测（只读、无副作用）。
///
/// 背景：iOS 26.4+ 起，沙盒 App 在具备「本地可送达、非回环、非点对点 IPv4 接口」
/// 时，可以通过双栈 socket + `IPV6_BOUND_IF = lo0` + 绑定非回环源地址，
/// 直接访问本机 `lockdownd`（TCP 62078），无需打开 LocalDevVPN 回环隧道。
///
/// 本模块只发一次未认证的 `QueryType` 请求确认通道是否可达：
/// - 不携带任何配对记录、凭据或令牌；
/// - 不修改路由、接口、系统设置或现有设备连接通道；
/// - 不授予任何特权服务，仅用于判断当前设备是否值得接入免回环方案。
struct SLDirectLockdownProbeResult: Sendable {
    let reachable: Bool
    let interfaceName: String?
    let sourceIP: String?
    let destination: String?
    let iosVersion: String
    let detail: String
    let attempts: [String]
}

/// 上游连接失败原因；支持字符串字面量，方便在 Result 中直接标注上下文。
struct SLDirectLockdownError: Error, CustomStringConvertible, Sendable {
    let message: String
    var description: String { message }
}

/// 一次经 `QueryType` 验证可用的免回环上游路由，供只读探测与转发桥共用。
struct SLDirectLockdownRoute: Equatable, Sendable {
    let interfaceName: String
    let sourceIP: String
    /// 探测成功的 IPv4-mapped IPv6 目标（`::ffff:<ifaceIP>` 或 `::ffff:0.0.0.0`）
    let destination: String

    var label: String { "\(interfaceName)[\(sourceIP)] → \(destination)" }
}

/// 49152（remoted / RSD）上游建连策略。
/// 62078 走非回环双栈源（ldprobe 已验证）；49152 的 TLS 服务可能对源地址有更严格校验，
/// 因此按「回环源优先、非回环源兜底」逐个实测，选中服务端真正愿意协商的一条。
enum SLDirectLockdownUpstreamStrategy: String, CaseIterable, Sendable {
    case loopbackIPv4 = "回环 IPv4(127.0.0.1)"
    case loopbackDualStack = "双栈回环源(::ffff:127.0.0.1 + lo0)"
    case nonLoopbackDualStack = "双栈非回环源(en0/bridge100 + lo0)"
}

enum SLDirectLockdownProbe {
    static let lockdownPort: UInt16 = 62078
    static let remotePairingPort: UInt16 = 49152
    private static let connectTimeoutMs: Int32 = 600
    private static let ioTimeoutMs: Int32 = 900
    private static let maxFrameBytes = 1_048_576

    /// 在后台线程跑阻塞式 socket 探测，不会卡住 UI。
    static func run() async -> SLDirectLockdownProbeResult {
        let iosVersion = await MainActor.run { UIDevice.current.systemVersion }
        return await Task.detached(priority: .utility) {
            let found = resolveBestRouteSync()
            if let route = found.route {
                return SLDirectLockdownProbeResult(
                    reachable: true,
                    interfaceName: route.interfaceName,
                    sourceIP: route.sourceIP,
                    destination: route.destination,
                    iosVersion: iosVersion,
                    detail: "当前设备支持免回环直连（接口 \(route.interfaceName)，源 \(route.sourceIP)）",
                    attempts: found.attempts
                )
            }
            let detail = found.attempts.isEmpty
                ? "没有可用的非回环 IPv4 接口（连上 Wi-Fi 或开启个人热点后可再试）"
                : "当前设备不支持免回环直连，请继续使用 LocalDevVPN"
            return SLDirectLockdownProbeResult(
                reachable: false,
                interfaceName: nil,
                sourceIP: nil,
                destination: nil,
                iosVersion: iosVersion,
                detail: detail,
                attempts: found.attempts
            )
        }.value
    }

    /// 后台找一条经 `QueryType` 验证过的可用路由，供转发桥启动前复用。
    static func resolveBestRoute() async -> (route: SLDirectLockdownRoute?, attempts: [String]) {
        await Task.detached(priority: .utility) { resolveBestRouteSync() }.value
    }

    /// 是否存在 LocalDevVPN 建立的 utun / ipsec 接口。毫秒级，供连接前快速判定。
    static func hasLocalVPNInterface() -> Bool {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return false }
        defer { freeifaddrs(ifap) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let pointer = cursor {
            let entry = pointer.pointee
            defer { cursor = entry.ifa_next }
            let name = String(cString: entry.ifa_name)
            if name.hasPrefix("utun") || name.hasPrefix("ipsec") { return true }
        }
        return false
    }

    /// 极短的 TCP 可达性预检（默认 200ms），避免进入 minimuxer 的长重试循环。
    /// 仅用于 IPv4 本机桥端口或隧道对端，不做任何协议握手。
    static func isTCPReachable(host: String, port: UInt16, timeoutMs: Int32 = 200) -> Bool {
        guard !host.isEmpty, port > 0 else { return false }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { _ = close(fd) }
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard host.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else { return false }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 { return true }
        let err = errno
        guard err == EINPROGRESS || err == EWOULDBLOCK else { return false }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, timeoutMs) > 0 else { return false }
        var soError: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length)
        return soError == 0
    }

    private static func resolveBestRouteSync() -> (route: SLDirectLockdownRoute?, attempts: [String]) {
        let interfaces = nonLoopbackIPv4Interfaces()
        var attempts: [String] = []
        guard !interfaces.isEmpty else { return (nil, attempts) }

        // 每个候选接口试两种目标（::ffff:<接口IP> 与 ::ffff:0.0.0.0），均绑定非回环源地址。
        // 与 ldprobe 对非点对点 IPv4 接口的验证组合一致，最多 4 次短超时探测。
        for iface in interfaces.prefix(2) {
            let combinations = [
                "::ffff:\(iface.ip)",
                "::ffff:0.0.0.0"
            ]
            for destination in combinations {
                let route = SLDirectLockdownRoute(
                    interfaceName: iface.name,
                    sourceIP: iface.ip,
                    destination: destination
                )
                let outcome = probeOnce(route: route)
                attempts.append(outcome.log)
                if outcome.ok { return (route, attempts) }
            }
        }
        return (nil, attempts)
    }

    // MARK: - 接口枚举

    private struct IPv4Candidate {
        let name: String
        let ip: String
        let flags: UInt32
        let priority: Int
    }

    private static func nonLoopbackIPv4Interfaces() -> [IPv4Candidate] {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return [] }
        defer { freeifaddrs(ifap) }

        var result: [IPv4Candidate] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let pointer = cursor {
            let entry = pointer.pointee
            defer { cursor = entry.ifa_next }
            guard let addr = entry.ifa_addr,
                  addr.pointee.sa_family == sa_family_t(AF_INET),
                  Int(addr.pointee.sa_len) >= MemoryLayout<sockaddr_in>.size else { continue }

            let flags = entry.ifa_flags
            let isLoopback = flags & UInt32(IFF_LOOPBACK) != 0
            let isPointToPoint = flags & UInt32(IFF_POINTOPOINT) != 0
            let name = String(cString: entry.ifa_name)
            let isTunnel = name.hasPrefix("utun") || name.hasPrefix("ipsec")
            guard !isLoopback, !isPointToPoint, !isTunnel else { continue }

            var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &sin.sin_addr, &text, socklen_t(text.count)) != nil else { continue }
            let ip = String(cString: text)
            guard !ip.hasPrefix("127.") else { continue }

            // en0（Wi-Fi）优先，bridge100（个人热点桥）次之，其余接口最后。
            let priority: Int
            if name == "en0" { priority = 0 }
            else if name.hasPrefix("bridge") { priority = 1 }
            else { priority = 2 }
            result.append(IPv4Candidate(name: name, ip: ip, flags: flags, priority: priority))
        }

        return result.sorted {
            if $0.priority != $1.priority { return $0.priority < $1.priority }
            let aUp = $0.flags & UInt32(IFF_UP) != 0 ? 0 : 1
            let bUp = $1.flags & UInt32(IFF_UP) != 0 ? 0 : 1
            if aUp != bUp { return aUp < bUp }
            return $0.name < $1.name
        }
    }

    // MARK: - 单次探测

    private static func fail(_ message: String) -> Result<Int32, SLDirectLockdownError> {
        .failure(SLDirectLockdownError(message: message))
    }

    /// 建立一条到本机指定服务端口的非回环双栈连接。成功时调用方负责 `close(fd)`。
    /// 探测（62078）和转发桥（62078 / 49152）共用同一套 socket 选项与 bind/connect 规则，避免行为漂移。
    static func openUpstream(
        route: SLDirectLockdownRoute,
        port: UInt16 = SLDirectLockdownProbe.lockdownPort
    ) -> Result<Int32, SLDirectLockdownError> {
        let destination = route.destination
        let bindIPv4 = route.sourceIP
        let label = "\(route.label):\(port)"
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return fail("\(label): socket errno=\(errno)") }
        var handedOff = false
        defer { if !handedOff { _ = close(fd) } }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        // 双栈 socket：目的地址是 IPv4-mapped IPv6，才能走 lo0 出口绕过沙盒的 62078 规则。
        var v6only: Int32 = 0
        _ = setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, socklen_t(MemoryLayout<Int32>.size))

        var loIndex = if_nametoindex("lo0")
        guard loIndex != 0 else { return fail("\(label): 找不到 lo0") }
        let boundIf = setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &loIndex, socklen_t(MemoryLayout<UInt32>.size))
        guard boundIf == 0 else { return fail("\(label): IPV6_BOUND_IF errno=\(errno)") }

        var source = sockaddr_in6()
        source.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        source.sin6_family = sa_family_t(AF_INET6)
        let mapped = "::ffff:\(bindIPv4)"
        guard mapped.withCString({ inet_pton(AF_INET6, $0, &source.sin6_addr) }) == 1 else {
            return fail("\(label): 无效源地址 \(mapped)")
        }
        let bindRC = withUnsafePointer(to: &source) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard bindRC == 0 else { return fail("\(label): bind errno=\(errno)") }

        var target = sockaddr_in6()
        target.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        target.sin6_family = sa_family_t(AF_INET6)
        target.sin6_port = port.bigEndian
        guard destination.withCString({ inet_pton(AF_INET6, $0, &target.sin6_addr) }) == 1 else {
            return fail("\(label): 无效目的地址 \(destination)")
        }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let connectRC = withUnsafePointer(to: &target) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        if connectRC != 0 {
            let err = errno
            guard err == EINPROGRESS || err == EWOULDBLOCK else {
                return fail("\(label): connect errno=\(err)")
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let polled = poll(&pfd, 1, connectTimeoutMs)
            guard polled > 0 else { return fail("\(label): connect 超时") }
            var soError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length)
            guard soError == 0 else { return fail("\(label): connect SO_ERROR=\(soError)") }
        }

        handedOff = true
        return .success(fd)
    }

    // MARK: - 49152（remoted / RSD）上游策略探查

    /// 按「回环源优先」实测 49152 上游，返回第一条服务端愿意协商 TLS 的策略。
    /// 判据是发 ClientHello 后是否收到任意响应字节（ServerHello 或 TLS alert 都算源被接受），
    /// 而不是只看 TCP 能否连上：remoted 可能 TCP 握手成功、收到首包后立刻 RST。
    static func probeRemotePairing(route: SLDirectLockdownRoute) -> (strategy: SLDirectLockdownUpstreamStrategy?, attempts: [String]) {
        let hello = minimalTLSClientHello()
        var attempts: [String] = []
        for strategy in SLDirectLockdownUpstreamStrategy.allCases {
            switch openRemotePairingUpstream(route: route, strategy: strategy) {
            case .failure(let reason):
                attempts.append("49152[\(strategy.rawValue)] 建连失败：\(reason.message)")
            case .success(let fd):
                defer { _ = close(fd) }
                guard sendAll(fd, data: hello, timeoutMs: ioTimeoutMs) else {
                    attempts.append("49152[\(strategy.rawValue)] 发送探测帧失败 errno=\(errno)")
                    continue
                }
                switch firstResponse(fd, timeoutMs: ioTimeoutMs) {
                case .data(let count):
                    attempts.append("49152[\(strategy.rawValue)] 收到 \(count) B 响应，源地址被 remoted 接受")
                    return (strategy, attempts)
                case .reset(let err):
                    attempts.append("49152[\(strategy.rawValue)] 上行 \(hello.count) B 后被重置 errno=\(err)")
                case .closed:
                    attempts.append("49152[\(strategy.rawValue)] 上行 \(hello.count) B 后上游直接关闭")
                case .timeout:
                    attempts.append("49152[\(strategy.rawValue)] 等待响应超时")
                }
            }
        }
        return (nil, attempts)
    }

    /// 用指定策略打开 49152 上游连接。成功时调用方负责 `close(fd)`。
    static func openRemotePairingUpstream(
        route: SLDirectLockdownRoute,
        strategy: SLDirectLockdownUpstreamStrategy
    ) -> Result<Int32, SLDirectLockdownError> {
        switch strategy {
        case .loopbackIPv4:
            return openDirectIPv4(host: "127.0.0.1", port: remotePairingPort)
        case .loopbackDualStack:
            return openDualStack(source: "::ffff:127.0.0.1", destination: "::ffff:127.0.0.1", port: remotePairingPort)
        case .nonLoopbackDualStack:
            return openUpstream(route: route, port: remotePairingPort)
        }
    }

    private static func openDirectIPv4(host: String, port: UInt16) -> Result<Int32, SLDirectLockdownError> {
        let label = "49152[\(SLDirectLockdownUpstreamStrategy.loopbackIPv4.rawValue)]"
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return fail("\(label): socket errno=\(errno)") }
        var handedOff = false
        defer { if !handedOff { _ = close(fd) } }
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard host.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
            return fail("\(label): 无效地址 \(host)")
        }
        if case .failure(let reason) = connectWithTimeout(fd, addr: addr, label: label) {
            return .failure(reason)
        }
        handedOff = true
        return .success(fd)
    }

    private static func openDualStack(source: String, destination: String, port: UInt16) -> Result<Int32, SLDirectLockdownError> {
        let label = "49152[\(SLDirectLockdownUpstreamStrategy.loopbackDualStack.rawValue)]"
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return fail("\(label): socket errno=\(errno)") }
        var handedOff = false
        defer { if !handedOff { _ = close(fd) } }
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var v6only: Int32 = 0
        _ = setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, socklen_t(MemoryLayout<Int32>.size))
        var loIndex = if_nametoindex("lo0")
        guard loIndex != 0 else { return fail("\(label): 找不到 lo0") }
        guard setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &loIndex, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            return fail("\(label): IPV6_BOUND_IF errno=\(errno)")
        }

        var src = sockaddr_in6()
        src.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        src.sin6_family = sa_family_t(AF_INET6)
        guard source.withCString({ inet_pton(AF_INET6, $0, &src.sin6_addr) }) == 1 else {
            return fail("\(label): 无效源地址 \(source)")
        }
        let bindRC = withUnsafePointer(to: &src) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard bindRC == 0 else { return fail("\(label): bind errno=\(errno)") }

        var dst = sockaddr_in6()
        dst.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        dst.sin6_family = sa_family_t(AF_INET6)
        dst.sin6_port = port.bigEndian
        guard destination.withCString({ inet_pton(AF_INET6, $0, &dst.sin6_addr) }) == 1 else {
            return fail("\(label): 无效目的地址 \(destination)")
        }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let rc = withUnsafePointer(to: &dst) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        if rc != 0 {
            let err = errno
            guard err == EINPROGRESS || err == EWOULDBLOCK else { return fail("\(label): connect errno=\(err)") }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&pfd, 1, connectTimeoutMs) > 0 else { return fail("\(label): connect 超时") }
            var soError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length)
            guard soError == 0 else { return fail("\(label): connect SO_ERROR=\(soError)") }
        }
        handedOff = true
        return .success(fd)
    }

    private static func connectWithTimeout(_ fd: Int32, addr: sockaddr_in, label: String) -> Result<Void, SLDirectLockdownError> {
        var address = addr
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let rc = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 { return .success(()) }
        let err = errno
        guard err == EINPROGRESS || err == EWOULDBLOCK else {
            return .failure(SLDirectLockdownError(message: "\(label): connect errno=\(err)"))
        }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, connectTimeoutMs) > 0 else {
            return .failure(SLDirectLockdownError(message: "\(label): connect 超时"))
        }
        var soError: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length)
        guard soError == 0 else {
            return .failure(SLDirectLockdownError(message: "\(label): connect SO_ERROR=\(soError)"))
        }
        return .success(())
    }

    private enum FirstResponse {
        case data(Int)
        case reset(Int32)
        case closed
        case timeout
    }

    private static func firstResponse(_ fd: Int32, timeoutMs: Int32) -> FirstResponse {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let polled = poll(&pfd, 1, timeoutMs)
        guard polled > 0 else { return .timeout }
        guard pfd.revents & Int16(POLLIN) != 0 else {
            return pfd.revents & Int16(POLLERR) != 0 ? .reset(errno) : .timeout
        }
        var chunk = [UInt8](repeating: 0, count: 256)
        let received = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
        if received > 0 { return .data(received) }
        if received == 0 { return .closed }
        return .reset(errno)
    }

    /// 最小合法 TLS 1.2 ClientHello（record + handshake），用于判断 remoted 是否接受源地址。
    /// 不携带任何凭据；只关心服务端是否回数据（ServerHello / alert）还是直接 RST。
    private static func minimalTLSClientHello() -> Data {
        var random = [UInt8](repeating: 0, count: 32)
        for i in 0..<random.count { random[i] = UInt8((i * 37 + 11) & 0xFF) }
        var body: [UInt8] = [0x03, 0x03] // ClientHello version TLS 1.2
        body.append(contentsOf: random)
        body.append(0x00) // session_id length
        body.append(contentsOf: [0x00, 0x06]) // cipher suites length
        body.append(contentsOf: [0x13, 0x01, 0x13, 0x02, 0x13, 0x03])
        body.append(0x01) // compression methods length
        body.append(0x00) // null compression
        body.append(contentsOf: [0x00, 0x00]) // extensions length
        var handshake: [UInt8] = [0x01]
        let hLen = body.count
        handshake.append(contentsOf: [UInt8((hLen >> 16) & 0xFF), UInt8((hLen >> 8) & 0xFF), UInt8(hLen & 0xFF)])
        handshake.append(contentsOf: body)
        var record: [UInt8] = [0x16, 0x03, 0x01]
        let rLen = handshake.count
        record.append(contentsOf: [UInt8((rLen >> 8) & 0xFF), UInt8(rLen & 0xFF)])
        record.append(contentsOf: handshake)
        return Data(record)
    }

    private static func probeOnce(route: SLDirectLockdownRoute) -> (ok: Bool, log: String) {
        switch openUpstream(route: route) {
        case .failure(let reason):
            return (false, reason.message)
        case .success(let fd):
            defer { _ = close(fd) }
            guard sendAll(fd, data: queryTypeFrame(), timeoutMs: ioTimeoutMs) else {
                return (false, "\(route.label): 发送 QueryType 失败 errno=\(errno)")
            }
            guard let response = readFrame(fd, timeoutMs: ioTimeoutMs) else {
                return (false, "\(route.label): 未收到 lockdownd 响应")
            }
            guard response.range(of: Data("com.apple.mobile.lockdown".utf8)) != nil else {
                return (false, "\(route.label): 响应不是 lockdown 服务")
            }
            return (true, "\(route.label): 命中 com.apple.mobile.lockdown")
        }
    }

    /// 4 字节大端长度 + plist 的 lockdown 帧。
    private static func queryTypeFrame() -> Data {
        let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
            + "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
            + "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">"
            + "<plist version=\"1.0\"><dict><key>Request</key><string>QueryType</string></dict></plist>"
        let body = Data(xml.utf8)
        var length = UInt32(body.count).bigEndian
        var frame = Data()
        withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
        frame.append(body)
        return frame
    }

    private static func sendAll(_ fd: Int32, data: Data, timeoutMs: Int32) -> Bool {
        let deadline = Date().timeIntervalSince1970 + Double(timeoutMs) / 1000.0
        var sent = 0
        while sent < data.count {
            let remaining = deadline - Date().timeIntervalSince1970
            guard remaining > 0 else { return false }
            let waitMs = Int32(min(300, max(1, remaining * 1000)))
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&pfd, 1, waitMs) > 0 else { return false }
            let written = data.dropFirst(sent).withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return send(fd, base, raw.count, 0)
            }
            if written > 0 {
                sent += written
            } else if written < 0 && (errno == EINTR || errno == EAGAIN) {
                continue
            } else {
                return false
            }
        }
        return true
    }

    private static func readFrame(_ fd: Int32, timeoutMs: Int32) -> Data? {
        let deadline = Date().timeIntervalSince1970 + Double(timeoutMs) / 1000.0
        guard let header = readExact(fd, count: 4, deadline: deadline) else { return nil }
        let payloadLength = header.withUnsafeBytes { raw -> UInt32 in
            var value: UInt32 = 0
            withUnsafeMutableBytes(of: &value) { memcpy($0.baseAddress, raw.baseAddress, MemoryLayout<UInt32>.size) }
            return value.bigEndian
        }
        guard payloadLength > 0, payloadLength <= maxFrameBytes else { return nil }
        return readExact(fd, count: Int(payloadLength), deadline: deadline)
    }

    private static func readExact(_ fd: Int32, count: Int, deadline: TimeInterval) -> Data? {
        var buffer = Data()
        buffer.reserveCapacity(count)
        while buffer.count < count {
            let remaining = deadline - Date().timeIntervalSince1970
            guard remaining > 0 else { return nil }
            let waitMs = Int32(min(300, max(1, remaining * 1000)))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, waitMs) > 0 else { return nil }
            var chunk = [UInt8](repeating: 0, count: min(4096, count - buffer.count))
            let received = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            if received > 0 {
                buffer.append(contentsOf: chunk.prefix(received))
            } else if received == 0 {
                return nil
            } else if errno == EINTR || errno == EAGAIN {
                continue
            } else {
                return nil
            }
        }
        return buffer
    }
}
