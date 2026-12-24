import Darwin
import Foundation
import UIKit

/// 免回环直连能力探测（只读、无副作用）。
///
/// 原理：iOS 26.4+ 在具备「本地可送达、非回环、非点对点 IPv4 接口」时，
/// 用双栈 socket + `IPV6_BOUND_IF = lo0` + IPv4-mapped IPv6 目的地址，
/// 可从沙盒内直达本机 `lockdownd`（TCP 62078），无需 LocalDevVPN 回环隧道。
/// 本模块只发一次未认证的 `QueryType` 请求确认通道是否可达：
/// - 不携带配对记录、凭据或令牌；
/// - 不修改路由、接口、系统设置或现有设备连接通道；
/// - 不授予特权服务，仅用于判断当前设备是否具备免回环 62078 通道。
struct SLDirectLockdownProbeResult: Sendable {
    let reachable: Bool
    let interfaceName: String?
    let sourceIP: String?
    let destination: String?
    let iosVersion: String
    let detail: String
    let attempts: [String]
}

/// 一次经 `QueryType` 验证可用的 62078 免回环路由，供只读探测与转发桥共用。
struct SLDirectLockdownRoute: Equatable, Sendable {
    let interfaceName: String
    let sourceIP: String
    /// IPv4-mapped IPv6 目的地址（`::ffff:<ifaceIP>` 或 `::ffff:0.0.0.0`）
    let destination: String
    /// 可选的显式源地址绑定；nil 表示由内核按 lo0 出口自动选源
    let sourceBind: String?

    var label: String {
        let src = sourceBind.map { " ← src \($0)" } ?? ""
        return "\(interfaceName)[\(sourceIP)] → \(destination)\(src)"
    }
}

/// 62078 上游建连失败原因（Result 的 Failure 类型必须遵循 Error）。
struct SLDirectLockdownError: Error, CustomStringConvertible, Sendable {
    let message: String
    var description: String { message }
}

enum SLDirectLockdownProbe {
    static let lockdownPort: UInt16 = 62078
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

    private static func resolveBestRouteSync() -> (route: SLDirectLockdownRoute?, attempts: [String]) {
        let candidates = nonLoopbackIPv4Interfaces()
        var attempts: [String] = []
        guard !candidates.isEmpty else { return (nil, attempts) }

        for iface in candidates.prefix(3) {
            // 两种目标组合：目的为接口自身 IP（不显式绑源），或目的通配 + 显式绑非回环源。
            let pairs: [(destination: String, sourceBind: String?)] = [
                ("::ffff:\(iface.ip)", nil),
                ("::ffff:0.0.0.0", iface.ip)
            ]
            for pair in pairs {
                let route = SLDirectLockdownRoute(
                    interfaceName: iface.name,
                    sourceIP: iface.ip,
                    destination: pair.destination,
                    sourceBind: pair.sourceBind
                )
                switch openUpstream(route: route) {
                case .failure(let reason):
                    attempts.append("\(route.label): \(reason)")
                case .success(let fd):
                    defer { _ = close(fd) }
                    guard sendAll(fd, data: queryTypeFrame(), timeoutMs: ioTimeoutMs) else {
                        attempts.append("\(route.label): 发送 QueryType 失败 errno=\(errno)")
                        continue
                    }
                    guard let response = readFrame(fd, timeoutMs: ioTimeoutMs) else {
                        attempts.append("\(route.label): 未收到 lockdownd 响应")
                        continue
                    }
                    guard response.range(of: Data("com.apple.mobile.lockdown".utf8)) != nil else {
                        attempts.append("\(route.label): 响应不是 lockdown 服务")
                        continue
                    }
                    attempts.append("\(route.label): 命中 com.apple.mobile.lockdown")
                    return (route, attempts)
                }
            }
        }
        return (nil, attempts)
    }

    // MARK: - 接口枚举

    private struct IPv4Candidate {
        let name: String
        let ip: String
        let flags: UInt32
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
            let name = String(cString: entry.ifa_name)
            let isLoopback = flags & UInt32(IFF_LOOPBACK) != 0
            let isPointToPoint = flags & UInt32(IFF_POINTOPOINT) != 0
            let isTunnel = name.hasPrefix("utun") || name.hasPrefix("ipsec")
            guard !isLoopback, !isPointToPoint, !isTunnel else { continue }

            var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &sin.sin_addr, &text, socklen_t(text.count)) != nil else { continue }
            let ip = String(cString: text)
            guard !ip.hasPrefix("127.") else { continue }

            result.append(IPv4Candidate(name: name, ip: ip, flags: flags))
        }

        return result.sorted {
            let rank: (IPv4Candidate) -> Int = { $0.name == "en0" ? 0 : ($0.name.hasPrefix("bridge") ? 1 : 2) }
            if rank($0) != rank($1) { return rank($0) < rank($1) }
            let aUp = $0.flags & UInt32(IFF_UP) != 0 ? 0 : 1
            let bUp = $1.flags & UInt32(IFF_UP) != 0 ? 0 : 1
            if aUp != bUp { return aUp < bUp }
            return $0.name < $1.name
        }
    }

    // MARK: - 62078 上游建连

    private static func fail(_ message: String) -> Result<Int32, SLDirectLockdownError> {
        .failure(SLDirectLockdownError(message: message))
    }

    /// 建立一条到本机 62078（lockdownd）的双栈连接。成功时移交 fd 所有权，调用方负责 close。
    static func openUpstream(route: SLDirectLockdownRoute) -> Result<Int32, SLDirectLockdownError> {
        let label = route.label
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

        if let sourceBind = route.sourceBind {
            var source = sockaddr_in6()
            source.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            source.sin6_family = sa_family_t(AF_INET6)
            let mapped = "::ffff:\(sourceBind)"
            guard mapped.withCString({ inet_pton(AF_INET6, $0, &source.sin6_addr) }) == 1 else {
                return fail("\(label): 无效源地址 \(mapped)")
            }
            let bindRC = withUnsafePointer(to: &source) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            guard bindRC == 0 else { return fail("\(label): bind errno=\(errno)") }
        }

        var target = sockaddr_in6()
        target.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        target.sin6_family = sa_family_t(AF_INET6)
        target.sin6_port = lockdownPort.bigEndian
        guard route.destination.withCString({ inet_pton(AF_INET6, $0, &target.sin6_addr) }) == 1 else {
            return fail("\(label): 无效目的地址 \(route.destination)")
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
            guard poll(&pfd, 1, connectTimeoutMs) > 0 else { return fail("\(label): connect 超时") }
            var soError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length)
            guard soError == 0 else { return fail("\(label): connect SO_ERROR=\(soError)") }
        }

        handedOff = true
        return .success(fd)
    }

    /// 4 字节大端长度 + QueryType plist 帧。
    private static func queryTypeFrame() -> Data {
        var body = (try? PropertyListSerialization.data(
            fromPropertyList: ["Request": "QueryType"],
            format: .xml,
            options: 0
        )) ?? Data("<plist version=\"1.0\"><dict><key>Request</key><string>QueryType</string></dict></plist>".utf8)
        // lockdownd 的 XML plist 期望带 Apple DTD 声明，插在 <plist 之前。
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
}
