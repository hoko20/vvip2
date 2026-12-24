import Darwin
import Foundation
import UIKit
import MinimuxerCommon

/// 免回环本机服务传输层（独立实现）。
///
/// 原理：沙盒拒绝 App 直接连接本机回环地址上的系统服务端口（62078 / 49152），
/// 但允许从本机非回环 IPv4 接口（Wi-Fi `en0`、个人热点 `bridge100`）发起的
/// IPv4-mapped IPv6 双栈连接。对 `AF_INET6` socket 关闭 `IPV6_V6ONLY`、
/// 用 `IPV6_BOUND_IF=lo0` 把流量留在设备内部、源地址绑定为接口自身 IPv4，
/// 目的地址指向同一接口的 IPv4-mapped 地址，即可被内核投递到本机服务，
/// 且满足 iOS 26.4+ 对来源地址的检查。
///
/// 该传输与端口无关，62078（lockdownd）、49152 及漂移后的 remotepairingd
/// 端口均走同一套连接策略；需要 Wi-Fi 或个人热点（提供非回环非点对点 IPv4 接口）。
enum SLDirectLockdownTransport {
    /// 一条已验证的连接路径。
    struct Route: Equatable, Sendable {
        let interfaceName: String
        let interfaceIP: String
        /// `::ffff:<interfaceIP>` 或 `::ffff:0.0.0.0`
        let destination: String
        /// 绑定的 IPv4 源地址；nil 表示不显式绑定源地址
        let sourceBind: String?
        /// 0...6 为双栈 lo0 策略，7 为普通 IPv4 直连接口地址
        let strategy: Int

        var label: String {
            let source = sourceBind.map { "源 \($0)" } ?? "无源绑定"
            return "\(interfaceName)[\(interfaceIP)] → \(destination)（\(source)，策略 \(strategy)）"
        }
    }

    struct ProbeResult: Sendable {
        let reachable: Bool
        let detail: String
        let interfaceName: String?
        let sourceIP: String?
        let iosVersion: String
        let attempts: [String]
        let route: Route?
    }

    enum TransportError: Error, CustomStringConvertible, Sendable {
        case failure(String)

        var description: String {
            switch self {
            case .failure(let text): return text
            }
        }
    }

    private static let connectTimeoutMs: Int32 = 600
    private static let responseTimeoutMs: Int32 = 900
    private static let maxFrameBytes = 256 * 1024

    // MARK: - 接口枚举

    private struct Candidate {
        let name: String
        let ip: String
    }

    /// 可用接口：up、running、非回环、非点对点（排除蜂窝 pdp_ip*）、
    /// 非隧道（排除 utun* / ipsec*）。Wi-Fi 优先，个人热点次之。
    private static func candidates() -> [Candidate] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        var found: [Candidate] = []
        while let pointer = cursor {
            let entry = pointer.pointee
            cursor = entry.ifa_next
            guard let addr = entry.ifa_addr else { continue }
            guard Int32(addr.pointee.sa_family) == AF_INET else { continue }
            let flags = entry.ifa_flags
            guard flags & UInt32(IFF_UP) != 0, flags & UInt32(IFF_RUNNING) != 0 else { continue }
            guard flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0 else { continue }
            let name = String(cString: entry.ifa_name)
            guard !name.hasPrefix("utun"), !name.hasPrefix("ipsec"), !name.hasPrefix("pdp") else { continue }
            let sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            let host = UInt32(bigEndian: sin.sin_addr.s_addr)
            guard host >> 24 != 127, host != 0 else { continue }
            var raw = sin.sin_addr
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &raw, &text, socklen_t(text.count)) != nil else { continue }
            found.append(Candidate(name: name, ip: String(cString: text)))
        }
        return found.sorted { rank($0.name) < rank($1.name) }
    }

    private static func rank(_ name: String) -> Int {
        if name == "en0" { return 0 }
        if name.hasPrefix("bridge") { return 1 }
        return 2
    }

    /// 每个接口依次尝试的连接组合。`(iface.ip, iface.ip)` 是热点下最关键的一组：
    /// 目的与源都指向 bridge100 自身地址，避免蜂窝默认路由抢走源地址。
    private static func strategies(for item: Candidate) -> [(destination: String, sourceBind: String?, strategy: Int)] {
        let mapped = "::ffff:\(item.ip)"
        let zero = "::ffff:0.0.0.0"
        return [
            (mapped, item.ip, 1),
            (zero, item.ip, 2),
            (mapped, nil, 3),
            (zero, nil, 4),
            (mapped, "127.0.0.1", 5),
            (zero, "127.0.0.1", 6),
            (mapped, item.ip, 7),
        ]
    }

    private static func allRoutes() -> [Route] {
        candidates().flatMap { item in
            strategies(for: item).map { entry in
                Route(interfaceName: item.name,
                      interfaceIP: item.ip,
                      destination: entry.destination,
                      sourceBind: entry.sourceBind,
                      strategy: entry.strategy)
            }
        }
    }

    // MARK: - 连接

    /// 按指定路径打开到本机 `port` 的连接，成功时移交 fd 所有权（调用方负责 close）。
    static func open(port: UInt16, route: Route) -> Result<Int32, TransportError> {
        if route.strategy == 7 {
            return openPlainIPv4(ip: route.interfaceIP, port: port, route: route)
        }
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failure(.failure("\(route.label): socket errno=\(errno)")) }
        var handedOff = false
        defer { if !handedOff { _ = close(fd) } }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var v6only: Int32 = 0
        _ = setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, socklen_t(MemoryLayout<Int32>.size))

        var loIndex = if_nametoindex("lo0")
        guard loIndex != 0 else { return .failure(.failure("\(route.label): 找不到 lo0")) }
        guard setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &loIndex, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            return .failure(.failure("\(route.label): IPV6_BOUND_IF errno=\(errno)"))
        }

        if let sourceBind = route.sourceBind {
            var source = sockaddr_in6()
            source.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            source.sin6_family = sa_family_t(AF_INET6)
            let mapped = "::ffff:\(sourceBind)"
            guard mapped.withCString({ inet_pton(AF_INET6, $0, &source.sin6_addr) }) == 1 else {
                return .failure(.failure("\(route.label): 无效源地址 \(mapped)"))
            }
            let bound = withUnsafePointer(to: &source) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            guard bound == 0 else {
                return .failure(.failure("\(route.label): bind errno=\(errno)"))
            }
        }

        var target = sockaddr_in6()
        target.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        target.sin6_family = sa_family_t(AF_INET6)
        target.sin6_port = port.bigEndian
        guard route.destination.withCString({ inet_pton(AF_INET6, $0, &target.sin6_addr) }) == 1 else {
            return .failure(.failure("\(route.label): 无效目的地址 \(route.destination)"))
        }

        let result: Result<Void, TransportError> = withUnsafePointer(to: &target) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                connectNonBlocking(fd: fd,
                                   target: sockaddrPtr,
                                   length: socklen_t(MemoryLayout<sockaddr_in6>.size),
                                   route: route)
            }
        }
        switch result {
        case .failure(let error):
            return .failure(error)
        case .success:
            handedOff = true
            return .success(fd)
        }
    }

    private static func openPlainIPv4(ip: String, port: UInt16, route: Route) -> Result<Int32, TransportError> {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failure(.failure("\(route.label): socket errno=\(errno)")) }
        var handedOff = false
        defer { if !handedOff { _ = close(fd) } }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = port.bigEndian
        guard ip.withCString({ inet_pton(AF_INET, $0, &target.sin_addr) }) == 1 else {
            return .failure(.failure("\(route.label): 无效 IPv4 地址 \(ip)"))
        }
        let result: Result<Void, TransportError> = withUnsafePointer(to: &target) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                connectNonBlocking(fd: fd,
                                   target: sockaddrPtr,
                                   length: socklen_t(MemoryLayout<sockaddr_in>.size),
                                   route: route)
            }
        }
        switch result {
        case .failure(let error):
            return .failure(error)
        case .success:
            handedOff = true
            return .success(fd)
        }
    }

    private static func connectNonBlocking(
        fd: Int32,
        target: UnsafePointer<sockaddr>,
        length: socklen_t,
        route: Route
    ) -> Result<Void, TransportError> {
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var rc: Int32
        repeat {
            rc = Darwin.connect(fd, target, length)
        } while rc != 0 && errno == EINTR
        if rc == 0 { return .success(()) }

        let err = errno
        guard err == EINPROGRESS || err == EWOULDBLOCK else {
            return .failure(.failure("\(route.label): connect errno=\(err)"))
        }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let polled = poll(&pfd, 1, connectTimeoutMs)
        guard polled > 0 else {
            return .failure(.failure("\(route.label): connect 超时或 poll 错误"))
        }
        var soError: Int32 = 0
        var soLen = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &soLen) == 0, soError == 0 else {
            return .failure(.failure("\(route.label): connect SO_ERROR=\(soError)"))
        }
        return .success(())
    }

    /// 连接后短暂观察：服务若立即 RST/FIN 则视为不可用，安静或先发数据视为可用。
    private static func expectQuiet(_ fd: Int32, timeoutMs: Int32 = 200) -> Bool {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
        let polled = poll(&pfd, 1, timeoutMs)
        if polled < 0 { return false }
        if polled == 0 { return true }
        var byte: UInt8 = 0
        let peeked = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        if peeked > 0 { return true }
        if peeked == 0 { return false }
        return errno == EAGAIN || errno == EWOULDBLOCK
    }

    /// 同步按顺序尝试所有路径，返回第一条可用连接（成功时移交 fd 所有权）。
    /// 优先尝试已探测到的 `preferred`，失败时自动遍历其余接口与策略组合。
    static func openAny(port: UInt16,
                        preferred: Route? = nil,
                        attempts: ((String) -> Void)? = nil) -> Result<(fd: Int32, route: Route), TransportError> {
        var routes = allRoutes()
        if let preferred {
            routes.removeAll { $0 == preferred }
            routes.insert(preferred, at: 0)
        }
        guard !routes.isEmpty else {
            return .failure(.failure("无可用非回环 IPv4 接口（需连接 Wi-Fi 或开启个人热点）"))
        }
        var lastError: TransportError = .failure("所有免回环路径均不可用")
        for route in routes {
            switch open(port: port, route: route) {
            case .failure(let error):
                attempts?(error.description)
                lastError = error
            case .success(let fd):
                if expectQuiet(fd) {
                    return .success((fd, route))
                }
                _ = close(fd)
                let text = "\(route.label): 服务立即关闭连接"
                attempts?(text)
                lastError = .failure(text)
            }
        }
        return .failure(lastError)
    }

    /// 找出第一条可用路径。`verify` 为 nil 时只做 TCP 连接与安静检查；
    /// 探测 62078 时应传入 QueryType 协议帧校验，避免把本机其它高位端口误判为 lockdownd。
    static func resolveBestRoute(port: UInt16, verify: (@Sendable (Int32) -> Bool)? = nil) async -> (route: Route?, attempts: [String]) {
        let routes = allRoutes()
        guard !routes.isEmpty else {
            return (nil, ["无可用非回环 IPv4 接口（需连接 Wi-Fi 或开启个人热点）"])
        }
        return await Task.detached(priority: .utility) { () -> (route: Route?, attempts: [String]) in
            var attempts: [String] = []
            for route in routes {
                switch open(port: port, route: route) {
                case .failure(let error):
                    attempts.append(error.description)
                case .success(let fd):
                    defer { _ = close(fd) }
                    let quiet = expectQuiet(fd)
                    let verified = quiet && (verify?(fd) ?? true)
                    if verified {
                        attempts.append("命中 \(route.label)")
                        return (route, attempts)
                    }
                    attempts.append("\(route.label): 服务未应答或协议不匹配")
                }
            }
            return (nil, attempts)
        }.value
    }

    // MARK: - 只读能力探测（62078）

    static func runProbe() async -> ProbeResult {
        let ios = await MainActor.run { UIDevice.current.systemVersion }
        let frame = queryTypeFrame()
        let found = await resolveBestRoute(port: MinimuxerConstants.lockdowndPort) { @Sendable fd in
            guard sendAll(fd, data: frame, timeoutMs: responseTimeoutMs),
                  let response = readFrame(fd, timeoutMs: responseTimeoutMs) else {
                return false
            }
            return response.range(of: Data("com.apple.mobile.lockdown".utf8)) != nil
        }
        let attempts = found.attempts
        guard let route = found.route else {
            return ProbeResult(reachable: false,
                               detail: "当前不支持免回环直连（需连接 Wi-Fi 或开启个人热点）",
                               interfaceName: nil,
                               sourceIP: nil,
                               iosVersion: ios,
                               attempts: attempts,
                               route: nil)
        }
        return ProbeResult(reachable: true,
                           detail: "当前设备支持免回环直连（接口 \(route.interfaceName)，源 \(route.interfaceIP)）",
                           interfaceName: route.interfaceName,
                           sourceIP: route.interfaceIP,
                           iosVersion: ios,
                           attempts: attempts,
                           route: route)
    }

    /// 4 字节大端长度 + QueryType plist 帧（含 Apple DTD 声明）。
    private static func queryTypeFrame() -> Data {
        var body = (try? PropertyListSerialization.data(
            fromPropertyList: ["Request": "QueryType"],
            format: .xml,
            options: 0
        )) ?? Data("<plist version=\"1.0\"><dict><key>Request</key><string>QueryType</string></dict></plist>".utf8)
        let doctype = Data("<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n".utf8)
        if let plistTag = body.range(of: Data("<plist".utf8)) {
            body.insert(contentsOf: doctype, at: plistTag.lowerBound)
        }
        var header = UInt32(body.count).bigEndian
        var frame = Data()
        withUnsafeBytes(of: &header) { frame.append(contentsOf: $0) }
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
        let payloadLength = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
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
