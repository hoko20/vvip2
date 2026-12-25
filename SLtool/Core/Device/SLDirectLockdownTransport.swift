import Darwin
import Foundation
import UIKit
import MinimuxerCommon

/// 免回环本机服务传输层（独立实现，仅用于 lockdownd 62078）。
///
/// 原理（公开的 BSD socket 行为，非第三方代码）：沙盒拒绝 App 直接 `connect`
/// `127.0.0.1:62078` 或本机 Wi-Fi 地址；而 iOS 26.4+ 的 lockdownd 会校验来源地址，
/// 只接受本机接口上的 on-link 地址。做法：
/// - `AF_INET6` socket 关闭 `IPV6_V6ONLY`，使用 IPv4-mapped 目的地址 `::ffff:<接口IPv4>`；
/// - `IPV6_BOUND_IF = lo0`，让内核把连接留在本机内部投递，绕过沙盒对 62078 的限制；
/// - 源地址绑定为同一接口的 IPv4，lockdownd 的来源校验会接受。
///
/// 适用范围：**仅 lockdownd（62078）**。iOS 的 remotepairingd（49152）会立即
/// 断开来自本机自身地址的连接（所有策略均被重置），远程配对（RPPairing）无法走
/// 这条直连通道；远程配对只能通过回环隧道（LocalDevVPN / Clash Mi）。
/// 需要 Wi-Fi（`en*`）或个人热点桥（`bridge*`）提供非回环 IPv4 接口。
enum SLDirectLockdownTransport {
    /// 一条已验证的接口路径。
    struct Route: Equatable, Sendable {
        let interfaceName: String
        let interfaceIP: String

        var label: String {
            "\(interfaceName)[\(interfaceIP)]"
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

    private static let connectTimeoutMs: Int32 = 1200
    private static let responseTimeoutMs: Int32 = 900
    private static let maxFrameBytes = 256 * 1024

    // MARK: - 接口枚举

    private struct Candidate {
        let name: String
        let ip: String
    }

    /// 可用接口：Wi-Fi（`en*`，排除热点 AP 侧 `ap*`）与个人热点桥（`bridge*`）。
    /// 只接受 up、running 且非 loopback / 非点对点的 IPv4。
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
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
            guard !name.hasPrefix("ap") else { continue }
            let sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            let host = UInt32(bigEndian: sin.sin_addr.s_addr)
            guard host >> 24 != 127, host != 0 else { continue }
            guard host >> 24 != 169, host >> 16 != 0xfe80 else { continue }
            var raw = sin.sin_addr
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &raw, &text, socklen_t(text.count)) != nil else { continue }
            found.append(Candidate(name: name, ip: String(cString: text)))
        }
        return found.sorted { rank($0.name) < rank($1.name) }
    }

    private static func rank(_ name: String) -> Int {
        if name == "en0" { return 0 }
        if name.hasPrefix("en") { return 1 }
        if name.hasPrefix("bridge") { return 2 }
        return 3
    }

    static func allRoutes() -> [Route] {
        candidates().map { Route(interfaceName: $0.name, interfaceIP: $0.ip) }
    }

    // MARK: - 连接

    /// 按指定接口 `open` 到本机 `port`（62078）的连接。优先显式绑定源地址为该接口 IP
    /// （已在设备上验证 lockdownd 接受），绑定失败或连接失败时再尝试不绑定源地址。
    static func open(port: UInt16, route: Route) -> Result<Int32, TransportError> {
        let first = openOnce(port: port, route: route, bindSource: true)
        switch first {
        case .success:
            return first
        case .failure(let error):
            let second = openOnce(port: port, route: route, bindSource: false)
            switch second {
            case .success:
                return second
            case .failure:
                return .failure(error)
            }
        }
    }

    private static func openOnce(port: UInt16, route: Route, bindSource: Bool) -> Result<Int32, TransportError> {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failure(.failure("\(route.label): socket errno=\(errno)")) }
        var handedOff = false
        defer { if !handedOff { _ = close(fd) } }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var v6only: Int32 = 0
        guard setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            return .failure(.failure("\(route.label): IPV6_V6ONLY errno=\(errno)"))
        }

        var loIndex = if_nametoindex("lo0")
        guard loIndex != 0 else { return .failure(.failure("\(route.label): 找不到 lo0")) }
        guard setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &loIndex, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            return .failure(.failure("\(route.label): IPV6_BOUND_IF errno=\(errno)"))
        }

        if bindSource {
            var source = sockaddr_in6()
            source.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            source.sin6_family = sa_family_t(AF_INET6)
            let mapped = "::ffff:\(route.interfaceIP)"
            guard mapped.withCString({ inet_pton(AF_INET6, $0, &source.sin6_addr) }) == 1 else {
                return .failure(.failure("\(route.label): 无效源地址 \(mapped)"))
            }
            let bound = withUnsafePointer(to: &source) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            guard bound == 0 else {
                return .failure(.failure("\(route.label): bind 源地址 errno=\(errno)"))
            }
        }

        var target = sockaddr_in6()
        target.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        target.sin6_family = sa_family_t(AF_INET6)
        target.sin6_port = port.bigEndian
        let mappedDest = "::ffff:\(route.interfaceIP)"
        guard mappedDest.withCString({ inet_pton(AF_INET6, $0, &target.sin6_addr) }) == 1 else {
            return .failure(.failure("\(route.label): 无效目的地址 \(mappedDest)"))
        }

        let result: Result<Void, TransportError> = withUnsafePointer(to: &target) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                connectNonBlocking(fd: fd,
                                   target: sockaddrPtr,
                                   length: socklen_t(MemoryLayout<sockaddr_in6>.size),
                                   label: route.label)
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
        label: String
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
            return .failure(.failure("\(label): connect errno=\(err)"))
        }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let polled = poll(&pfd, 1, connectTimeoutMs)
        guard polled > 0 else {
            return .failure(.failure("\(label): connect 超时或 poll 错误"))
        }
        var soError: Int32 = 0
        var soLen = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &soLen) == 0, soError == 0 else {
            return .failure(.failure("\(label): connect SO_ERROR=\(soError)"))
        }
        // 恢复阻塞模式，保持 fd 移交前的默认语义。
        // 注意：Rust `idevice_from_fd` 内部会 `dup(fd)` 后自行 `set_nonblocking(true)`
        // 再交给 tokio，因此大块 AFC 超时并非由这里是否阻塞决定；
        // 真正避免非常规 IPv4-mapped/lo0 fd 进入 jktcp 的是 `SLDirectLockdownBridge.openProxiedConnection`。
        _ = fcntl(fd, F_SETFL, flags)
        return .success(())
    }

    /// 桥转发（poll + read/write）需要非阻塞 fd；FFI 拨号器保持默认阻塞。
    static func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    }

    /// 同步按顺序尝试所有接口，返回第一条成功建立 TCP 连接的路径（移交 fd 所有权）。
    /// 只建立到 lockdownd（62078）的连接；是否能作为 lockdownd 使用由上层会话验证。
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
                return .success((fd: fd, route: route))
            }
        }
        return .failure(lastError)
    }

    // MARK: - 只读能力探测（lockdownd 62078）

    /// 探测本机 lockdownd 是否能通过免回环直连访问。
    /// 发送 QueryType 并校验响应里出现 `com.apple.mobile.lockdown`，确认对端确实是 lockdownd。
    static func runProbe() async -> ProbeResult {
        let ios = await MainActor.run { UIDevice.current.systemVersion }
        let frame = queryTypeFrame()
        let routes = allRoutes()
        guard !routes.isEmpty else {
            return ProbeResult(reachable: false,
                               detail: "当前不支持免回环直连（需连接 Wi-Fi 或开启个人热点）",
                               interfaceName: nil,
                               sourceIP: nil,
                               iosVersion: ios,
                               attempts: ["无可用非回环 IPv4 接口（需连接 Wi-Fi 或开启个人热点）"],
                               route: nil)
        }
        let found = await Task.detached(priority: .utility) { () -> (route: Route?, attempts: [String]) in
            var attempts: [String] = []
            for route in routes {
                guard case .success(let fd) = open(port: MinimuxerConstants.lockdowndPort, route: route) else {
                    attempts.append("\(route.label): TCP 连接失败")
                    continue
                }
                defer { _ = close(fd) }
                guard sendAll(fd, data: frame, timeoutMs: responseTimeoutMs),
                      let response = readFrame(fd, timeoutMs: responseTimeoutMs),
                      response.range(of: Data("com.apple.mobile.lockdown".utf8)) != nil else {
                    attempts.append("\(route.label): 62078 无应答或协议不匹配")
                    continue
                }
                attempts.append("命中 \(route.label)（QueryType 校验通过）")
                return (route, attempts)
            }
            return (nil, attempts)
        }.value
        guard let route = found.route else {
            return ProbeResult(reachable: false,
                               detail: "当前不支持免回环直连（需连接 Wi-Fi 或开启个人热点）",
                               interfaceName: nil,
                               sourceIP: nil,
                               iosVersion: ios,
                               attempts: found.attempts,
                               route: nil)
        }
        return ProbeResult(reachable: true,
                           detail: "lockdownd（62078）免回环直连可用（接口 \(route.interfaceName)，源 \(route.interfaceIP)）",
                           interfaceName: route.interfaceName,
                           sourceIP: route.interfaceIP,
                           iosVersion: ios,
                           attempts: found.attempts,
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
