import Foundation
import Combine
import UIKit
import Darwin
import Minimuxer
import MinimuxerCommon

/// JIT 启用失败的分类，供 UI 给出针对性提示。
///
/// SLtool 部署目标为 iOS 26，底层走 rppairing 的 debug proxy：
/// attach 前必须能找到目标进程；TXM 机型还需要调试器在 App 运行期间
/// 响应其内存准备断点，单纯的 attach-then-detach 只完成调试附加，
/// 并不等于真正拿到可写可执行内存。
enum JITFailure: LocalizedError {
    /// 目标 App 尚未运行（底层 "App is not running"）。
    case appNotRunning(app: String)
    /// 设备通道 / 本机回环隧道不可用。
    case tunnel(String)
    /// attach 被系统拒绝或超时。
    case attachRejected(reason: String, requiresTXM: Bool)
    /// 其它未分类错误。
    case unknown(String)

    var errorDescription: String? {
        switch self {
        case .appNotRunning(let app):
            return "「\(app)」还没有运行。请先打开它并切到后台，再点「启用 JIT」。"
        case .tunnel(let text):
            return "设备通道不可用：\(text)。请确认本机回环隧道已连接（Clash Mi / Clash Meta 的 Loopback，或 LocalDevVPN）。"
        case .attachRejected(let reason, let requiresTXM):
            if requiresTXM {
                return "调试器附加失败。本机属于 TXM 机型，必须在 App 启动时由调试器响应内存准备请求；当前轻量 attach 方式无法完成该握手。\(reason)"
            }
            return "系统拒绝了调试附加。请确认开发者模式已开启、配对文件有效、App 带 get-task-allow 签名。\(reason)"
        case .unknown(let text):
            return "JIT 启用失败：\(text)"
        }
    }
}

/// 当前设备是否需要 TXM 的运行期内存准备协议。
///
/// 移植判断用：A15/M2（iPhone14,x / iPad14,x）在 iOS 26 起需要，
/// iOS 27 起除 2020 iPad Pro（iPad8,9~8,12）外都需要。
/// SLtool 部署目标就是 iOS 26，因此不写任何 iOS 25 及以下的分支。
enum JITDeviceCapability {
    static var requiresTXMPreparation: Bool {
        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        guard let model = machineModel() else { return major >= 27 }
        return requiresTXMPreparation(model: model, osMajorVersion: major)
    }

    static func requiresTXMPreparation(model: String, osMajorVersion: Int) -> Bool {
        let family = model.prefix { $0.isLetter }
        let numbers = model.dropFirst(family.count).split(separator: ",").compactMap { Int($0) }
        guard numbers.count == 2 else { return osMajorVersion >= 27 }
        let (major, minor) = (numbers[0], numbers[1])
        if osMajorVersion >= 27 {
            return !(family == "iPad" && major == 8 && (9...12).contains(minor))
        }
        switch family {
        case "iPhone", "iPad": return major >= 14
        default: return false
        }
    }

    private static func machineModel() -> String? {
        var size = 0
        guard sysctlbyname("hw.machine", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.machine", &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }
}

/// 隧道参数（由 minimuxer 在连接过程中回填）
final class TunnelConfig: @unchecked Sendable {
    var tunnelIfaceIp: String?
    var tunnelIfaceSubnetMask: String?
    var tunnelPeerIp: String?
    var tunnelPeerSubnetMask: String?
    var tunnelPeerReachable = false
    var overrideTunnelPeerIp = ""
    var overrideTunnelPeerReachable = false
    var remoteServerIp = "127.0.0.1"
    var remoteReachable = false
    var useLocalVPN = true
    /// 免回环本机转发桥端口；非 nil 时连接模式临时切到 .remoteServer(127.0.0.1)
    var directBridgePort: UInt16?
}

/// 设备通道：启动 minimuxer、挂载 DDI、安装/卸载应用。
@MainActor
final class DeviceService: ObservableObject {
    static let shared = DeviceService()

    enum State: Equatable {
        case idle
        case connecting
        case ready
        case failed(String)

        var text: String {
            switch self {
            case .idle: return "未连接"
            case .connecting: return "连接中…"
            case .ready: return "已连接"
            case .failed(let reason): return "连接失败：\(reason)"
            }
        }
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var udid: String?

    private let config = TunnelConfig()
    /// 持有通知订阅（替代丢弃 token 的 addObserver），避免重复注册时回调叠加。
    private var cancellables = Set<AnyCancellable>()
    private var didStart = false
    /// 当前连接使用的配对内容，换了配对文件必须重建通道
    private var activePairing: String?
    /// 最近一次成功连接用的配对与设置：注入失败重建通道时直接复用
    private var lastPairing: PairingFile?
    private var lastSettings: Settings?

    private init() {
        // 上一次连接失败的红字不应该一直挂到下次手动重试：
        // 用户切出去打开 LocalDevVPN 再回来时，状态应回到「未连接」，
        // 由下一次连接给出新的结论，而不是继续显示旧错误。
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                if case .failed = self.state {
                    self.state = .idle
                    LogStore.shared.info("回到前台，清除上一次设备连接失败状态")
                }
            }
            .store(in: &cancellables)
    }

    var isReady: Bool { state == .ready }

    func connect(pairing: PairingFile, settings: Settings) async throws -> String {
        lastPairing = pairing
        lastSettings = settings

        if activePairing != pairing.content {
            LogStore.shared.info("配对文件已变化，重建设备通道")
            didStart = false
            state = .idle
            self.udid = nil
            activePairing = pairing.content
        }

        guard settings.useLocalVPN || settings.useDirectLockdown else {
            let text = "设备通道已关闭。请在「设置 → 连接与高级」打开「使用本机回环隧道」或「优先免回环直连」后重试"
            state = .failed(text)
            LogStore.shared.error("设备连接失败：\(text)")
            throw SLToolError.deviceUnavailable(text)
        }

        let startedAt = Date()
        // 免回环直连只服务本机 lockdownd（62078），必须带 Classic 本机配对记录才能建会话；
        // remotepairingd（49152）会立即重置来自本机自身地址的连接，所以 RPPairing-only 文件
        // 不能用免回环直连，只能走本机回环隧道。
        let directEligible = settings.useDirectLockdown && pairing.hasLockdownRecord
        if settings.useDirectLockdown && !pairing.hasLockdownRecord {
            LogStore.shared.warn("当前配对文件没有本机配对（lockdown）记录，免回环直连只服务本机 lockdownd（62078）；本次改用本机回环隧道")
        }
        let bridgeMode = directEligible
        var rpPort: UInt16 = MinimuxerConstants.remotePairingPort
        var discoveredRPPort: UInt16? = nil
        do {
            // 必须在 bind 之前：bindConnectionConfig 内部会立即做一次 TCP 探测，
            // 沿用旧的 8000ms 超时会让不可达地址空等 8 秒。
            Minimuxer.shared.set(MinimuxerParams(deviceProbeTimeout: settings.deviceProbeTimeout))

            // 通道 1：免回环直连（Wi-Fi / 个人热点，无需 VPN），仅本机 lockdownd 62078。
            // 每次都 forceRefresh 重验路由，Wi-Fi ↔ 热点切换后不会拿旧接口假成功。
            let bridge: SLDirectLockdownBridge.Info?
            if directEligible {
                bridge = await SLDirectLockdownBridge.shared.startIfAvailable(forceRefresh: true)
                if bridge == nil {
                    LogStore.shared.warn("免回环直连当前不可用（需连接 Wi-Fi 或开启个人热点且配对文件带本机配对记录），本次改用本机回环隧道")
                }
            } else {
                SLDirectLockdownBridge.shared.stop()
                bridge = nil
            }

            // iOS 的 remotepairingd 端口不固定：从 49152 起顺序分配，被其它服务占用时会顺延
            // （实测可见 55021 等）；连到被占用的 49152 会 TCP 成功但首包即 RST（errno 54）。
            // 先问 Bonjour 本机 _remotepairing._tcp，回环隧道用真实端口。
            // 纯 Classic 走免回环桥时不依赖 remotepairingd 端口：跳过 0.3~2 秒的 Bonjour 查询。
            if !directEligible || (bridge == nil && pairing.isRemote) {
                discoveredRPPort = await SLNativeInstaller.discoverRemotePairingPort(timeout: 2.0)
                rpPort = discoveredRPPort ?? MinimuxerConstants.remotePairingPort
                if let discoveredRPPort {
                    LogStore.shared.info("Bonjour 发现系统远程配对端口：\(discoveredRPPort)")
                    Minimuxer.shared.set(MinimuxerParams(remotePairingPort: discoveredRPPort))
                }
            }

            let peer = settings.overrideTunnelPeerIP.isEmpty ? "10.7.0.1" : settings.overrideTunnelPeerIP
            // 通道 2（或回退）：本机回环隧道。Bonjour 没发现时再做隧道端口扫描。
            if pairing.isRemote, bridge == nil, discoveredRPPort == nil {
                if let found = await SLLoopbackTunnel.resolveRemotePairingPort(host: peer) {
                    rpPort = found
                }
                Minimuxer.shared.set(MinimuxerParams(remotePairingPort: rpPort))
                if rpPort != MinimuxerConstants.remotePairingPort {
                    LogStore.shared.info("发现 remotepairingd 动态端口：\(rpPort)")
                }
            }

            if let bridge {
                try preflightBridge(bridge)
            } else {
                if settings.useDirectLockdown {
                    LogStore.shared.warn("免回环直连未命中，本次改用本机回环隧道")
                }
                try preflightTunnel(peer: peer, servicePort: pairing.isRemote ? rpPort : MinimuxerConstants.lockdowndPort)
            }

            // 通道或配对变化时重建已建立的 minimuxer 通道；
            // 否则直接复用 .ready，避免每次刷新都重走 DDI 挂载。
            if config.directBridgePort != bridge?.lockdownPort || config.useLocalVPN != (bridge == nil) {
                didStart = false
                state = .idle
                self.udid = nil
            }
            if state == .ready, let udid {
                await Minimuxer.shared.network.refreshEndpoint()
                return udid
            }
            state = .connecting
            await bind(settings: settings, bridge: bridge, rpPort: rpPort)

            do {
                let udid = try await startCoreAndWait(pairing: pairing, bridge: bridge)
                let elapsed = String(format: "%.1f", Date().timeIntervalSince(startedAt))
                let channel = bridge == nil ? "本机回环隧道" : "免回环直连（lockdownd 62078）"
                LogStore.shared.info("设备连接成功（耗时 \(elapsed) 秒，通道 \(channel) · \(pairing.modeText)）")
                return udid
            } catch let directError {
                guard bridge != nil else { throw directError }
                // 之前跳过了 Bonjour（纯 Classic 直接走桥）；回退隧道若含远程配对记录，
                // 现在才需要真实的 remotepairingd 端口。
                if pairing.isRemote, discoveredRPPort == nil {
                    let fallbackPeer = settings.overrideTunnelPeerIP.isEmpty ? "10.7.0.1" : settings.overrideTunnelPeerIP
                    if let port = await SLNativeInstaller.discoverRemotePairingPort(timeout: 1.5) {
                        rpPort = port
                        LogStore.shared.info("Bonjour 发现系统远程配对端口：\(port)")
                        Minimuxer.shared.set(MinimuxerParams(remotePairingPort: port))
                    } else if let found = await SLLoopbackTunnel.resolveRemotePairingPort(host: fallbackPeer) {
                        rpPort = found
                        LogStore.shared.info("发现 remotepairingd 动态端口：\(found)")
                        Minimuxer.shared.set(MinimuxerParams(remotePairingPort: found))
                    }
                }
                // 免回环桥只走 lockdown；Classic 配对在 iOS 26.4+ 走本机回环隧道还要求
                // ipsec/IKEv2，只有 utun 时回退必然撞 .invalidVPN，会把真正的失败原因盖掉。
                let tunnelCanServeClassic = pairing.isRemote || SLLoopbackTunnel.hasIKEv2Interface()
                guard tunnelCanServeClassic,
                      SLLoopbackTunnel.hasUTunInterface(),
                      SLLoopbackTunnel.isReachable(host: peer, port: MinimuxerConstants.lockdowndPort, timeoutMs: 600)
                        || SLLoopbackTunnel.isReachable(host: peer, port: rpPort, timeoutMs: 600) else {
                    throw directError
                }
                // 仅当本机回环隧道确实可用时才自动回退，避免把「免回环握手失败」误报成「没开 VPN」。
                LogStore.shared.warn("免回环直连握手失败，自动回退本机回环隧道：\(directError.localizedDescription)")
                SLDirectLockdownBridge.shared.stop()
                didStart = false
                state = .connecting
                self.udid = nil
                try? await Minimuxer.shared.core.stop()
                try? await Minimuxer.shared.emproxy.stop()
                await bind(settings: settings, bridge: nil, rpPort: rpPort)
                do {
                    let udid = try await startCoreAndWait(pairing: pairing, bridge: nil)
                    let elapsed = String(format: "%.1f", Date().timeIntervalSince(startedAt))
                    LogStore.shared.info("设备连接成功（回退本机回环隧道，耗时 \(elapsed) 秒）")
                    return udid
                } catch let fallbackError {
                    throw SLToolError.deviceUnavailable(
                        "免回环直连失败：\(directError.localizedDescription)；回退本机回环隧道也失败：\(describe(fallbackError, remotePairing: pairing.isRemote))"
                    )
                }
            }
        } catch {
            didStart = false
            SLDirectLockdownBridge.shared.stop()
            await bind(settings: settings, bridge: nil, rpPort: rpPort)
            let text = describe(error, bridgeMode: bridgeMode, remotePairing: pairing.isRemote)
            state = .failed(text)
            let elapsed = String(format: "%.1f", Date().timeIntervalSince(startedAt))
            let channel = bridgeMode ? "免回环直连" : "本机回环隧道"
            LogStore.shared.error("设备连接失败（耗时 \(elapsed) 秒，通道 \(channel)）：\(text)")
            throw SLToolError.deviceUnavailable(text)
        }
    }

    /// 免回环桥端口预检：只探测桥自己监听的 127.0.0.1 高位端口（沙盒允许）。
    /// 桥只转发本机 lockdownd（62078），不再为 remotepairingd 建监听。
    private func preflightBridge(_ bridge: SLDirectLockdownBridge.Info) throws {
        guard SLLoopbackTunnel.isReachable(host: bridge.host, port: bridge.lockdownPort, timeoutMs: 800) else {
            throw SLToolError.deviceUnavailable(
                "免回环桥端口不可达（127.0.0.1:\(bridge.lockdownPort) → 62078）。请连接 Wi-Fi 或开启个人热点后重试"
            )
        }
        LogStore.shared.info("免回环桥端口预检通过：\(bridge.lockdownPort) → 本机 62078（\(bridge.route.label)）")
    }

    /// 连接前快速判定本机回环隧道是否可用（不启动设备握手）。
    private func preflightTunnel(peer: String, servicePort: UInt16) throws {
        guard SLLoopbackTunnel.hasUTunInterface() else {
            throw SLToolError.deviceUnavailable(
                "没有检测到本机回环隧道（utun）。请打开 Clash Mi / Clash Meta 并启用 Loopback，或打开 LocalDevVPN 后重试"
            )
        }
        // 给两轮 800ms 探测，避免回环首次建连慢导致的假阴性。
        var reachable = false
        for _ in 0..<2 {
            reachable = SLLoopbackTunnel.isReachable(host: peer, port: MinimuxerConstants.lockdowndPort, timeoutMs: 800)
                || SLLoopbackTunnel.isReachable(host: peer, port: servicePort, timeoutMs: 800)
            if reachable { break }
        }
        guard reachable else {
            throw SLToolError.deviceUnavailable(
                "回环隧道对端 \(peer)（\(servicePort)）不可达。请连接 Wi-Fi 后重试，并确认本机回环 VPN（Clash Mi / Clash Meta 的 Loopback，或 LocalDevVPN）已连接、「覆盖隧道对端 IP」与隧道回环地址一致；纯数据网不支持"
            )
        }
        LogStore.shared.info("本机回环隧道预检通过：\(peer):\(servicePort)")
    }

    /// 免回环桥只转发本机 lockdownd（62078），必须按 Classic lockdown 记录建会话；
    /// 走回环隧道时按配对文件模式选择（合并文件优先远程配对）。
    private func preferredProtocol(pairing: PairingFile, bridge: SLDirectLockdownBridge.Info?) -> PairingProtocol {
        if bridge != nil { return .lockdown }
        return pairing.isRemote ? .rppairing : .lockdown
    }

    /// 启动 minimuxer 核心、等待就绪并挂载 DDI。
    private func startCoreAndWait(pairing: PairingFile, bridge: SLDirectLockdownBridge.Info?) async throws -> String {
        let preferred = preferredProtocol(pairing: pairing, bridge: bridge)
        if !didStart {
            // 之前可能已启动过（换配对 / 退出登录后再连），先彻底停掉再重建
            try? await Minimuxer.shared.core.stop()
            try? await Minimuxer.shared.emproxy.stop()

            let channel = bridge == nil ? "本机回环隧道" : "免回环直连（lockdownd 62078）"
            LogStore.shared.info("启动设备通道…（\(channel) · \(preferred.rawValue) · \(pairing.modeText)）")
            do {
                try await Minimuxer.shared.core.start(pairingFile: pairing.content,
                                                      mountPath: AppPaths.documents.path,
                                                      preferred: preferred)
            } catch {
                // 远程配对偶发握手失败，等一秒重试一次（对应 SideStore 的 withRemotePairingRetry）
                guard preferred == .rppairing else { throw error }
                LogStore.shared.warn("远程配对握手失败，1.5 秒后重试：\(error.localizedDescription)")
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                try await Minimuxer.shared.core.start(pairingFile: pairing.content,
                                                      mountPath: AppPaths.documents.path,
                                                      preferred: preferred)
            }
            didStart = true

            // core.start 内部已启动 network 监听；主动刷新一次 endpoint，
            // 避免隧道切换后还要等下一次 NWPath 事件才更新 deviceEndpointIp。
            await Minimuxer.shared.network.refreshEndpoint()
        }

        try await waitUntilReady(bridgeMode: bridge != nil, remotePairing: pairing.isRemote)

        let id = try await Minimuxer.shared.core.fetchUDID()
        try await Minimuxer.shared.core.mountDDI(docsPath: AppPaths.documents.path)

        udid = id
        state = .ready
        LogStore.shared.info("设备已连接 UDID \(id)")
        return id
    }

    /// - Parameter onUploaded: IPA 完整上传后、下发安装指令前调用。
    ///   自身覆盖安装要用它在 installd 接管前让出前台；普通安装传 nil。
    func install(ipaData: Data, bundleID: String, onUploaded: (() -> Void)? = nil) async throws {
        LogStore.shared.info("上传 IPA（\(ipaData.count / 1024) KB）")
        do {
            try await Minimuxer.shared.core.sendIpaAfc(bundleId: bundleID, ipaBytes: ipaData)
        } catch {
            // 长距离 RSD 隧道上偶发 jktcp 段重传耗尽（RwAfc / TimedOut），
            // 重建隧道后重试一次即可恢复；不重签、不重传整个流程。
            let text = error.localizedDescription
            guard text.localizedCaseInsensitiveContains("RwAfc")
                    || text.localizedCaseInsensitiveContains("TimedOut") else { throw error }
            LogStore.shared.warn("IPA 上传中断（\(text)），重建设备通道后重试一次")
            _ = try await reconnectTunnel()
            do {
                try await Minimuxer.shared.core.sendIpaAfc(bundleId: bundleID, ipaBytes: ipaData)
                LogStore.shared.info("重建通道后 IPA 上传成功")
            } catch {
                // Classic 免回环直连的 jktcp 软件 TCP 栈在大包长连接尾声仍可能重传耗尽；
                // 若已导入远程配对文件，自动改用系统 remotepairingd 回环隧道完成本次安装，
                // 不改动用户在「连接与高级」里的开关设置。
                let retryText = error.localizedDescription
                guard let remote = PairingService.shared.remotePairing,
                      let baseSettings = lastSettings,
                      retryText.localizedCaseInsensitiveContains("RwAfc")
                          || retryText.localizedCaseInsensitiveContains("TimedOut") else { throw error }
                LogStore.shared.warn("免回环直连大包上传再次中断（\(retryText)），自动改用远程配对 + 本机回环隧道重试（需已连接 LocalDevVPN）")
                var fallbackSettings = baseSettings
                fallbackSettings.useDirectLockdown = false
                fallbackSettings.useLocalVPN = true
                didStart = false
                state = .idle
                udid = nil
                try? await Minimuxer.shared.core.stop()
                try? await Minimuxer.shared.emproxy.stop()
                _ = try await connect(pairing: remote, settings: fallbackSettings)
                try await Minimuxer.shared.core.sendIpaAfc(bundleId: bundleID, ipaBytes: ipaData)
                LogStore.shared.info("切换到本机回环隧道后 IPA 上传成功")
            }
        }
        // 必须等 IPA 完整上传再让出前台。之前用固定 2.5 秒定时挂起：
        // 几十 MB 的包 AFC 上传常常超过 2.5 秒，App 在上传中途被冻住，
        // installd 拿到不完整的包 → "This action could not be completed (-22410)"。
        onUploaded?()
        LogStore.shared.info("设备开始安装 \(bundleID)")
        try await Minimuxer.shared.core.installIpa(bundleId: bundleID)
        LogStore.shared.info("安装完成 \(bundleID)")
    }

    /// 只把描述文件装进设备的 Profile 数据库（misagent），不重装应用。
    /// 这是 Gnoix / SideStore 的经典刷新方式：应用本体和签名都不动。
    func installProvisioningProfile(_ data: Data) async throws {
        LogStore.shared.info("注入描述文件（\(data.count / 1024) KB）")
        do {
            try await Minimuxer.shared.core.installProvisioningProfile(profile: data)
        } catch {
            // iOS 26 上 misagent 的写入会话常常是一次性的：第一次成功后连接还挂着，
            // 但再次写入会被直接拒绝。把整条隧道停掉重建，多数情况下能恢复。
            LogStore.shared.warn("描述文件注入被拒绝，重建通道后重试一次：\(error.localizedDescription)")
            try await reconnectTunnel()
            try await Minimuxer.shared.core.installProvisioningProfile(profile: data)
            LogStore.shared.info("重建通道后描述文件注入成功")
        }
        LogStore.shared.info("描述文件已注入")
    }

    /// 注入失败后的自愈：停掉通道再按上次的配对/设置重新连接。
    /// 只重建通道，不改配对文件；仍失败时由调用方回退到覆盖安装。
    func reconnectTunnel() async throws -> String {
        guard let pairing = lastPairing, let settings = lastSettings else {
            throw SLToolError.deviceUnavailable("没有可重连的设备通道")
        }
        didStart = false
        state = .idle
        udid = nil
        try? await Minimuxer.shared.core.stop()
        try? await Minimuxer.shared.emproxy.stop()
        // 给系统一点时间释放旧的 misagent / RSD 会话，立刻重连容易撞回同一个拒绝。
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        return try await connect(pairing: pairing, settings: settings)
    }

    /// 为已安装应用启用 JIT（attach 调试器后由系统放开内存限制）。
    ///
    /// SLtool 部署目标 iOS 26，底层走 rppairing 的 debug proxy。调用方须先启动目标 App
    /// 并让它留在后台——attach 前底层要按 bundle id 找到运行中的进程，否则会失败。
    /// 通道层保留一次"重建通道重试"（隧道漂移是真实的通道问题，与系统版本无关）。
    ///
    /// 注意：返回的"成功"只代表 debugserver attach 成功。TXM 机型还需要 App 自己在
    /// 运行期发内存准备请求并由调试器应答，当前轻量通道不提供这段会话服务。
    @discardableResult
    func enableJIT(bundleID: String, appName: String = "", waitForProcess: Bool = false) async throws -> Bool {
        // state == .ready 只说明"上次连接成功"，隧道此刻可能已经断了。
        // 用一次轻量探测确认设备真可达；关掉 WiFi-only 检查以兼容数据网。
        switch await Minimuxer.shared.core.isReady(withNetworkCheck: false, withDDIMountCheck: false) {
        case .success(true):
            break
        case .success(false):
            throw JITFailure.tunnel("设备无响应")
        case .failure(let error):
            throw JITFailure.tunnel(error.localizedDescription)
        }

        let requiresTXM = JITDeviceCapability.requiresTXMPreparation
        // 主动 JIT（用户点了按钮，App 刚被拉起）多给两次进程可见性等待；
        // 容器启动里的宿主 attach 仍只做一次通道重建，不拖慢 guest 启动。
        let attempts = waitForProcess ? 3 : 2
        var lastError: Error?
        for attempt in 0..<attempts {
            do {
                try await Minimuxer.shared.core.debugApp(appId: bundleID)
                if requiresTXM {
                    LogStore.shared.warn("\(bundleID) 调试附加完成，但本机需要 TXM 内存准备；当前轻量 JIT 不保证生效")
                } else {
                    LogStore.shared.info("已为 \(bundleID) 启用 JIT（第 \(attempt + 1) 次尝试）")
                }
                return requiresTXM == false
            } catch {
                lastError = error
                let reason = error.localizedDescription
                // 目标进程刚打开时可能还没被 debug proxy 看见；用户主动触发的
                // JIT 流程给几次短暂等待，容器启动的宿主 attach 保持原行为。
                if reason.localizedCaseInsensitiveContains("not running") {
                    if waitForProcess && attempt < attempts - 1 {
                        LogStore.shared.info("\(bundleID) 尚未进入调试可见状态，等待后重试（\(attempt + 1)/\(attempts - 1)）")
                        try? await Task.sleep(nanoseconds: 700_000_000)
                        continue
                    }
                    throw JITFailure.appNotRunning(app: appName.isEmpty ? bundleID : appName)
                }
                guard attempt == 0 else { break }
                LogStore.shared.warn("JIT attach 失败，重建设备通道后重试：\(reason)")
                // 换一条全新的调试通道，规避 RPPairing 端口漂移。
                try? await reconnectTunnel()
                try? await Task.sleep(nanoseconds: 600_000_000)
            }
        }
        // 走到这里说明 attach 两次都失败：归类为系统拒绝 attach。
        throw JITFailure.attachRejected(reason: lastError?.localizedDescription ?? "未知原因",
                                        requiresTXM: requiresTXM)
    }

    /// 当前正在运行的 TXM JIT 会话。切换 App 时可主动结束。
    private var txmJITHandle: SLTXMJITSessionHandle?

    /// 以完整 TXM 协议为 App 启用 JIT：调试器挂起启动 App、保持 attach 并应答
    /// 内存准备请求。仅 TXM 机型调用；会话内部会 kill_existing 再挂起启动，
    /// 因此调用前不要手动 openApp。
    func startTXMJIT(
        bundleID: String,
        appName: String,
        jitProtocol: SLJITProtocol = .universal,
        onEvent: @escaping @Sendable (SLTXMJITEvent) -> Void
    ) async throws {
        switch await Minimuxer.shared.core.isReady(withNetworkCheck: false, withDDIMountCheck: false) {
        case .success(true):
            break
        case .success(false):
            throw JITFailure.tunnel("设备无响应")
        case .failure(let error):
            throw JITFailure.tunnel(error.localizedDescription)
        }
        // 同一时刻只允许一个 TXM 会话：新会话会 kill_existing，旧会话先结束。
        txmJITHandle?.stop()
        txmJITHandle = nil
        let handle = try await Minimuxer.shared.core.startTXMJITSession(
            bundleID: bundleID,
            appName: appName,
            jitProtocol: jitProtocol,
            onEvent: onEvent
        )
        txmJITHandle = handle
        LogStore.shared.info("已为 \(bundleID) 启动 TXM JIT 会话（\(jitProtocol.rawValue)）")
    }

    /// 主动结束当前 TXM JIT 会话（杀掉被调试的 App 让调试器安全 detach）。
    func stopTXMJIT() {
        txmJITHandle?.stop()
        txmJITHandle = nil
    }

    func remove(bundleID: String) async throws {
        try await Minimuxer.shared.core.removeApp(bundleId: bundleID)
        LogStore.shared.info("已卸载 \(bundleID)")
    }

    // MARK: - 应用数据容器（AFC 只读）

    /// 列出某个 App 数据容器里的条目。path 是相对容器根的路径（"" 为根）。
    func listAppData(bundleID: String, path: String) async throws -> [String] {
        try await Minimuxer.shared.core.afcListDirectory(bundleId: bundleID, path: path)
    }

    func readAppData(bundleID: String, path: String) async throws -> Data {
        try await Minimuxer.shared.core.afcReadFile(bundleId: bundleID, path: path)
    }

    func appDataInfo(bundleID: String, path: String) async throws -> (isDirectory: Bool, fileSize: Int64) {
        try await Minimuxer.shared.core.afcGetFileInfo(bundleId: bundleID, path: path)
    }

    func reset() {
        MinimuxerDirectConfig.shared.classicDirectEnabled = false
        state = .idle
        udid = nil
        didStart = false
        activePairing = nil
        SLDirectLockdownBridge.shared.stop()
        restoreDefaultGatewayPorts()
    }

    private func waitUntilReady(bridgeMode: Bool = false, remotePairing: Bool = false) async throws {
        var lastError = "未知错误"
        for attempt in 0..<6 {
            // 关掉 minimuxer 内部的 withNetworkCheck：它只认 isWifiSatisfied（主路径是 WiFi），
            // 蜂窝数据下即使 LocalDevVPN 的 utun 隧道已建立也会被误判成 noConnection。
            // 真正的设备可达性由 isReady 后面的 endpoint.ip() + testDeviceConnection(ifaddr:)
            // 做 TCP 端口探测，那个才是准确判断；这一步多余的 WiFi 检查会挡住数据网续签。
            let result = await Minimuxer.shared.core.isReady(withNetworkCheck: false, withDDIMountCheck: false)
            switch result {
            case .success(true):
                return
            case .success(false):
                lastError = "设备无响应"
            case .failure(let error):
                lastError = describe(error, bridgeMode: bridgeMode, remotePairing: remotePairing)
                // 终态错误多等也不会自愈，立刻失败，避免「测试连接」空转。
                if case .noVPN = error {
                    throw SLToolError.deviceUnavailable(lastError)
                }
                // 隧道已连但对端 IP 不对时没必要空等 6 轮 × 2 秒，
                // 留一轮给网络监听更新 endpoint 后立即给出明确提示。
                if attempt >= 1, case .noDevice = error {
                    throw SLToolError.deviceUnavailable(
                        config.directBridgePort == nil
                            ? "找不到设备地址 · 请确认本机回环隧道已连上，且「覆盖隧道对端 IP」与隧道回环地址一致（默认 10.7.0.1）"
                            : "免回环直连找不到设备端点 · 请确认已连接 Wi-Fi 或开启个人热点"
                    )
                }
                if attempt >= 1, case .notReachable = error {
                    throw SLToolError.deviceUnavailable(lastError)
                }
            }
            if attempt < 5 {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        throw SLToolError.deviceUnavailable(lastError)
    }

    /// 桥关闭后必须把 gateway 的 lockdown/unknown/rppairing 端口恢复为系统默认，
    /// 否则下一次隧道连接会继续去连已关闭的桥端口。
    private func restoreDefaultGatewayPorts(remotePairingPort: UInt16 = MinimuxerConstants.remotePairingPort) {
        MinimuxerDirectConfig.shared.classicDirectEnabled = false
        config.directBridgePort = nil
        config.useLocalVPN = true
        Minimuxer.shared.gateway.setPort(MinimuxerConstants.lockdowndPort, for: .lockdown)
        Minimuxer.shared.gateway.setPort(remotePairingPort, for: .unknown)
        Minimuxer.shared.gateway.setPort(remotePairingPort, for: .rppairing)
    }

    private func bind(settings: Settings,
                      bridge: SLDirectLockdownBridge.Info?,
                      rpPort: UInt16 = MinimuxerConstants.remotePairingPort) async {
        config.useLocalVPN = bridge == nil
        config.overrideTunnelPeerIp = settings.overrideTunnelPeerIP

        let directCfg = MinimuxerDirectConfig.shared
        directCfg.logger = { text in LogStore.shared.info("免回环隧道：\(text)") }
        directCfg.remotePairingPortCandidates = [rpPort, MinimuxerConstants.remotePairingPort]
        directCfg.classicDirectEnabled = bridge != nil
        let preferredRoute = bridge?.route
        directCfg.socketDialer = { port in
            // 统一经本机 127.0.0.1 回环代理：交给 Rust/tokio/jktcp 的是标准 IPv4 socket，
            // 而不是 IPv4-mapped + IPV6_BOUND_IF=lo0 的非常规 fd（大块 AFC 上传会 TimedOut）。
            if let fd = SLDirectLockdownBridge.shared.openProxiedConnection(to: port,
                                                                           preferred: preferredRoute) {
                return fd
            }
            MinimuxerDirectConfig.shared.log("端口 \(port) 免回环代理拨号失败")
            return nil
        }

        if let bridge {
            // 复用 minimuxer 既有的 .remoteServer 模式：endpoint 指向 127.0.0.1，
            // 只把 lockdown 指向本机高位端口（桥转发到 62078）；remotepairingd 端口
            // 保持默认，桥不服务 49152（它会重置来自本机自身地址的连接）。
            config.remoteServerIp = bridge.host
            config.directBridgePort = bridge.lockdownPort
            Minimuxer.shared.gateway.setPort(bridge.lockdownPort, for: .lockdown)
            Minimuxer.shared.gateway.setPort(rpPort, for: .rppairing)
            Minimuxer.shared.gateway.setPort(rpPort, for: .unknown)
        } else {
            config.remoteServerIp = "127.0.0.1"
            restoreDefaultGatewayPorts(remotePairingPort: rpPort)
        }

        let binding = ConnectionConfigBinding(
            setTunnelIfaceIp: { [config] value in config.tunnelIfaceIp = value },
            setTunnelPeerIp: { [config] value in config.tunnelPeerIp = value },
            setTunnelPeerSubnetMask: { [config] value in config.tunnelPeerSubnetMask = value },
            setTunnelPeerReachable: { [config] value in config.tunnelPeerReachable = value },
            setTunnelIfaceSubnetMask: { [config] value in config.tunnelIfaceSubnetMask = value },
            getRemoteServerIp: { [config] in config.remoteServerIp },
            setRemoteReachable: { [config] value in config.remoteReachable = value },
            getOverrideTunnelPeerIp: { [config] in config.overrideTunnelPeerIp },
            setOverrideTunnelPeerReachable: { [config] value in config.overrideTunnelPeerReachable = value },
            getConnectionMode: { [config] in
                config.directBridgePort == nil && config.useLocalVPN ? .localVPN : .remoteServer
            },
            resolveServicePort: nil
        )
        await Minimuxer.shared.core.bindConnectionConfig(binding)
    }

    private func describe(_ error: Error, bridgeMode: Bool = false, remotePairing: Bool = false) -> String {
        let raw: String
        if let minimuxerError = error as? MinimuxerError {
            raw = Minimuxer.shared.core.describeError(minimuxerError)
        } else {
            raw = error.localizedDescription
        }

        if raw.contains("NoVPN") || raw.localizedCaseInsensitiveContains("utun interface") {
            return bridgeMode
                ? "免回环直连握手失败：未检测到本机回环隧道（\(raw)）。请连接 Wi-Fi 或开启个人热点后重试"
                : "没有检测到本机回环隧道（utun）。请打开 Clash Mi / Clash Meta 并启用 Loopback，或打开 LocalDevVPN 后重试"
        }
        if let minimuxerError = error as? MinimuxerError, case .invalidVPN = minimuxerError {
            if bridgeMode {
                return "免回环直连握手失败：\(raw)。请确认已连接 Wi-Fi 或开启个人热点，且配对文件带本机（Classic）配对记录"
            }
            if remotePairing {
                // idevice 把隧道里的 Connection refused / reset 映射成 InvalidVPN，与 Classic/IKEv2 无关。
                return "远程配对经本机回环隧道连接失败：\(raw)。请确认本机回环 VPN（Clash Mi Loopback / LocalDevVPN）已连接、「覆盖隧道对端 IP」正确（默认 10.7.0.1），且隧道转发了 remotepairingd 端口"
            }
            if raw.localizedCaseInsensitiveContains("ipsec")
                || raw.localizedCaseInsensitiveContains("IKEv2") {
                return "iOS 26.4+ 的本机配对（Classic）走回环隧道需要 IKEv2（LocalDevVPN）。本机配对建议直接开「优先免回环直连」（Wi-Fi / 个人热点下无需 VPN）；也可改用远程配对（RPPairing）+ 本机回环隧道"
            }
            return "本机回环隧道连接失败：\(raw)。请检查本机回环 VPN 连接状态与「覆盖隧道对端 IP」设置"
        }
        if let minimuxerError = error as? MinimuxerError, case .invalidPairing(let proto, let reason) = minimuxerError {
            return "配对握手被拒绝（\(proto.rawValue)）：\(reason)。请检查配对文件是否与当前设备匹配、锁屏密码是否修改过"
        }
        if raw.contains("DownloadImage") || raw.localizedCaseInsensitiveContains("Failed to download file") {
            return "下载开发者磁盘镜像（DDI）失败，通常是访问 GitHub 受限。到「设置 → 连接与高级」把 DDI 镜像切成 ghproxy 或填自定义前缀后重试"
        }
        if raw.contains("NoDevice") || raw.localizedCaseInsensitiveContains("tunnel peer IP") {
            // 隧道其实已经建起来、但对端地址不对时也会报这个错。
            return bridgeMode
                ? "免回环直连找不到设备端点 · 请确认已连接 Wi-Fi 或开启个人热点"
                : "找不到设备地址 · 确认本机回环隧道已连上，且「覆盖隧道对端 IP」与隧道回环地址一致（默认 10.7.0.1）"
        }
        return raw
    }
}