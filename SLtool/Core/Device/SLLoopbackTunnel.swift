import Foundation
import Darwin
import MinimuxerCommon

/// 本机回环隧道（utun）轻量探测工具。
///
/// iOS 26.4 及以上与 iOS 27 上，设备通道统一为「远程配对（RPPairing）+ 本机回环隧道」：
/// Clash Mi / Clash Meta（Loopback.yaml，Wi-Fi 下使用）、LocalDevVPN（已安装用户）。
/// 本工具只做毫秒级可达性判断与 remotepairingd 动态端口发现，不建立任何 socket 转发。
enum SLLoopbackTunnel {
    /// 系统里是否存在 utun 接口（用户态回环 VPN 已建立）。
    static func hasUTunInterface() -> Bool {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0 else { return false }
        defer { freeifaddrs(addrs) }
        var cursor = addrs
        while let current = cursor {
            let name = String(cString: current.pointee.ifa_name)
            if name.hasPrefix("utun") { return true }
            cursor = current.pointee.ifa_next
        }
        return false
    }

    /// 系统里是否存在 ipsec 接口（IKEv2 内核 VPN）。
    /// iOS 26.4+ 的 Classic 本机配对走本机回环隧道时必须有它，仅有 utun 不够。
    static func hasIKEv2Interface() -> Bool {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0 else { return false }
        defer { freeifaddrs(addrs) }
        var cursor = addrs
        while let current = cursor {
            let name = String(cString: current.pointee.ifa_name)
            if name.hasPrefix("ipsec") { return true }
            cursor = current.pointee.ifa_next
        }
        return false
    }

    /// 探测回环隧道对端端口是否打开。
    /// 超时给到 800ms，避免首次回环建连较慢造成假阴性。
    static func isReachable(host: String, port: UInt16, timeoutMs: Int = 800) -> Bool {
        NetworkUtils.testTCP(ip: host, port: port, timeoutMs: timeoutMs)
    }

    /// 探测当前 remotepairingd 端口：先试系统默认 49152，
    /// 不通时并行扫 49153...49167（iOS 27 上端口可能漂移），全部失败返回 nil。
    /// 首次建连较慢时，失败后再放宽超时重扫一轮。
    static func resolveRemotePairingPort(host: String) async -> UInt16? {
        let defaultPort: UInt16 = 49152
        if isReachable(host: host, port: defaultPort, timeoutMs: 800) { return defaultPort }
        if let found = await scanRemotePairingPorts(host: host, timeoutMs: 400) {
            return found
        }
        if isReachable(host: host, port: defaultPort, timeoutMs: 1500) { return defaultPort }
        return await scanRemotePairingPorts(host: host, timeoutMs: 1000)
    }

    private static func scanRemotePairingPorts(host: String, timeoutMs: Int) async -> UInt16? {
        await withTaskGroup(of: UInt16?.self, returning: UInt16?.self) { group in
            for port in UInt16(49153)...49167 {
                group.addTask {
                    isReachable(host: host, port: port, timeoutMs: timeoutMs) ? port : nil
                }
            }
            for await result in group {
                if let port = result {
                    group.cancelAll()
                    return port
                }
            }
            return nil
        }
    }
}
