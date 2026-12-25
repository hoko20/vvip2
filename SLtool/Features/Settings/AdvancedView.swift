import SwiftUI
import UIKit

struct AdvancedView: View {
    @EnvironmentObject private var model: AppModel

    @State private var mirrorMode: MirrorMode = .github
    @State private var customPrefix = ""
    @State private var testing = false
    @State private var testResult: String?
    @State private var testOK = false
    @State private var showLoopbackConf = false
    @State private var copiedConf = false
    @State private var probingDirect = false
    @State private var directProbeResult: SLDirectLockdownTransport.ProbeResult?

    private static let loopbackConf = """
    [Interface]
    PrivateKey = AIIeeUDvk3NeAFJ9BWCQvPJize/9WZibMnGJ/0rt5k4=
    Address = 10.7.0.10/24

    [Peer]
    PublicKey = kHDoekeYhBvfW9a9UQ+UCmpbG423eejTjcjW+DT+JF0=
    AllowedIPs = 10.7.0.1/32
    Endpoint = 127.0.0.1:51820
    """

    enum MirrorMode: String, CaseIterable, Identifiable {
        case github, ghproxy, ghfast, custom

        var id: String { rawValue }

        var title: String {
            switch self {
            case .github: return "直连"
            case .ghproxy: return "gh-proxy"
            case .ghfast: return "ghfast"
            case .custom: return "自定义"
            }
        }

        var prefix: String {
            switch self {
            case .github: return ""
            case .ghproxy: return "https://gh-proxy.com/"
            case .ghfast: return "https://ghfast.top/"
            case .custom: return ""
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                tunnelCard
                ddiCard
                installCard
                bundleIDCard
                selfCard
                diagnoseCard
            }
            .padding(18)
        }
        .background(SLTheme.background)
        .navigationTitle("连接与高级")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            customPrefix = model.settings.ddiMirrorPrefix
            mirrorMode = Self.mode(for: model.settings.ddiMirrorPrefix)
        }
    }

    // MARK: - 隧道

    private var tunnelCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 14) {
                Toggle(isOn: localVPNBinding) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("使用本机回环隧道")
                            .font(.system(size: 14, weight: .semibold))
                        Text("Wi-Fi 下续签、安装，需配合本机回环 VPN")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                .tint(SLTheme.accent)

                Toggle(isOn: directLockdownBinding) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("优先免回环直连（仅本机配对）")
                            .font(.system(size: 14, weight: .semibold))
                        Text("Wi-Fi / 个人热点下通过本机 lockdownd 建立直连隧道，无需 VPN；需本机（Classic）配对记录")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                .tint(SLTheme.accent)

                if model.settings.useDirectLockdown, let pairing = model.pairing, !pairing.hasLockdownRecord {
                    Text("当前自动匹配到远程配对文件，免回环直连不会启用，将使用本机回环隧道；如需免回环直连，请在「配对文件」页导入本机配对文件")
                        .font(.system(size: 10))
                        .foregroundStyle(SLTheme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !model.settings.useDirectLockdown, PairingService.shared.remotePairing == nil, model.pairing?.hasRemoteRecord == false {
                    Text("当前自动匹配到本机配对文件；本机回环隧道需要远程配对文件，请在「配对文件」页导入")
                        .font(.system(size: 10))
                        .foregroundStyle(SLTheme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("支持范围")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    supportLine("系统：iOS 26 / 27")
                    supportLine("网络：Wi-Fi、个人热点")
                    supportLine("隧道：LocalDevVPN、Clash Mi / Clash Meta")
                    supportLine("配对：iOS 26 导入配对文件；iOS 27 可在设备上自助配对")
                    supportLine("「配对文件」页分别保存本机 / 远程两份，按本页开关自动匹配")
                    supportLine("免回环直连只服务本机 lockdownd（62078），需本机配对；远程配对（RPPairing）请改用本机回环隧道")
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(SLTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                Divider()

                field(label: "覆盖隧道对端 IP",
                      text: binding(\.overrideTunnelPeerIP),
                      placeholder: "默认 10.7.0.1")

                Text("默认 10.7.0.1，与隧道配置一致即可")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)

                Divider()

                Button {
                    guard !probingDirect else { return }
                    probingDirect = true
                    directProbeResult = nil
                    Task {
                        let result = await SLDirectLockdownTransport.runProbe()
                        directProbeResult = result
                        probingDirect = false
                        LogStore.shared.info("免回环直连探测：\(result.reachable ? "可用" : "不可用") · \(result.detail)")
                        for line in result.attempts {
                            LogStore.shared.info("  \(line)")
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        if probingDirect {
                            ProgressView()
                                .scaleEffect(0.7)
                        }
                        Image(systemName: "waveform.path.ecg")
                        Text(probingDirect ? "检测中…" : "检测免回环直连 lockdownd（只读）")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SLTheme.accent)
                }
                .buttonStyle(.plain)
                .disabled(probingDirect)

                if let directProbeResult {
                    Text(directProbeResult.detail)
                        .font(.system(size: 11))
                        .foregroundStyle(directProbeResult.reachable ? SLTheme.accent : Color.secondary)
                    Text("iOS \(directProbeResult.iosVersion) · 仅检测能力，不改变当前连接通道")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }

                Divider()

                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { showLoopbackConf.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right")
                            .rotationEffect(.degrees(showLoopbackConf ? 90 : 0))
                        Text("Loopback.conf 配置内容")
                        Spacer()
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SLTheme.accent)
                }
                .buttonStyle(.plain)

                if showLoopbackConf {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(Self.loopbackConf)
                            .font(.system(size: 10, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(SLTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                        HStack(spacing: 8) {
                            Text("WireGuard 配置参考；SLtool 请用 Clash Mi / Clash Meta")
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                            Spacer()
                            Button(copiedConf ? "已复制" : "复制") {
                                UIPasteboard.general.string = Self.loopbackConf
                                copiedConf = true
                                Task {
                                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                                    copiedConf = false
                                }
                            }
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(SLTheme.accent)
                        }
                    }
                }
            }
        }
    }

    private func supportLine(_ text: String) -> some View {
        Text("· \(text)")
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// 两条通道互斥，且始终保留一条，避免误关后完全无法连接设备。
    private var directLockdownBinding: Binding<Bool> {
        Binding(get: { model.settings.useDirectLockdown },
                set: { enabled in
                    model.settings.useDirectLockdown = enabled
                    model.settings.useLocalVPN = !enabled
                    model.saveSettings()
                    DeviceService.shared.reset()
                })
    }

    private var localVPNBinding: Binding<Bool> {
        Binding(get: { model.settings.useLocalVPN },
                set: { enabled in
                    model.settings.useLocalVPN = enabled
                    model.settings.useDirectLockdown = !enabled
                    model.saveSettings()
                    DeviceService.shared.reset()
                })
    }

    // MARK: - DDI 镜像

    private var ddiCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("开发者镜像（DDI）下载源")
                    .font(.system(size: 14, weight: .semibold))
                Text("安装应用前需要下载一次 DDI。直连 GitHub 在国内常被拦，可以换镜像。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                Picker("镜像", selection: $mirrorMode) {
                    ForEach(MirrorMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: mirrorMode) { _, mode in
                    if mode != .custom {
                        model.settings.ddiMirrorPrefix = mode.prefix
                        model.saveSettings()
                    }
                }

                if mirrorMode == .custom {
                    field(label: "自定义前缀",
                          text: Binding(get: { customPrefix },
                                        set: { customPrefix = $0
                                               model.settings.ddiMirrorPrefix = $0
                                               model.saveSettings() }),
                          placeholder: "https://你的镜像/")
                }

                Text("当前：\(model.settings.ddiMirrorPrefix.isEmpty ? "直连 raw.githubusercontent.com" : model.settings.ddiMirrorPrefix)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }

    // MARK: - 安装选项

    private var installCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: binding(\.stripExtensions)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("安装时移除应用扩展")
                            .font(.system(size: 14, weight: .semibold))
                        Text("小组件、分享扩展等每个都要占一个 App ID，免费账号只有 10 个。开启后这些功能会失效，但更省名额")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                .tint(SLTheme.accent)
            }
        }
    }

    // MARK: - 标识规则

    private var bundleIDCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Bundle ID 标识规则")
                    .font(.system(size: 14, weight: .semibold))
                Text("所有标识统一为「原始ID.团队ID」（如 com.hoko20.SLtool.PJP25LQZX9，团队 ID 大写）。关闭开关则用原始 ID；若原始 ID 已被占用，安装时会提示可一键改用团队 ID。刷新已安装的应用时始终沿用原有标识，不受开关影响。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                Toggle(isOn: binding(\.importUsesTeamID)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("导入 IPA 时加团队 ID")
                            .font(.system(size: 14, weight: .semibold))
                        Text("默认开启。新安装的应用标识为「原始ID.团队ID」，避免公共包名被占用")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                .tint(SLTheme.accent)

                Toggle(isOn: binding(\.selfSignUsesTeamID)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("自身签名时加团队 ID")
                            .font(.system(size: 14, weight: .semibold))
                        Text("默认开启。SLtool 自身标识为 \(Settings.selfBundleID(team: model.account?.team.identifier))")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                .tint(SLTheme.accent)
            }
        }
    }

    // MARK: - 自身续签

    private var selfCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("自身续签")
                    .font(.system(size: 14, weight: .semibold))
                Text("留空则把当前安装包重新签名后续签；填地址则先下载该 IPA 再安装（适合发版后直接升级）。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                field(label: "SLtool IPA 下载地址",
                      text: binding(\.selfUpdateURL),
                      placeholder: "https://…/SLtool.ipa")

                Text(model.settings.selfUpdateURL.isEmpty
                     ? "当前：打包本机版本（不联网下载）"
                     : "当前：从上面的地址下载")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)

                Text("续签过程不会在 IPA 缓存里留副本，完成后临时文件自动删除。")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)

                Divider()

                field(label: "自身签名标识的团队后缀",
                      text: binding(\.selfBundleIDTeam),
                      placeholder: "留空 = 自动用当前团队 ID")

                Text("默认即「自身标识 + 团队 ID」，例如 com.hoko20.SLtool.PJP25LQZX9，标识固定、刷新时覆盖安装，不占新名额。留空会自动取当前登录的团队 ID；想手动指定就填团队 ID，也可直接粘贴设备上已装的完整标识原样覆盖。")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)

                Text("当前标识：\(model.settings.selfSignUsesTeamID ? Settings.selfBundleID(team: model.settings.selfBundleIDTeam.isEmpty ? model.account?.team.identifier : model.settings.selfBundleIDTeam) : Settings.selfBaseBundleID)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(SLTheme.accent)
            }
        }
    }

    // MARK: - 诊断

    private var diagnoseCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("连接诊断")
                    .font(.system(size: 14, weight: .semibold))
                Text("会按当前通道设置（免回环直连或本机回环隧道）连接设备并检查 DDI，失败原因直接显示在下面。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                Button {
                    Task { await runDiagnose() }
                } label: {
                    HStack(spacing: 6) {
                        if testing {
                            ProgressView().scaleEffect(0.7)
                        } else {
                            Image(systemName: "stethoscope")
                        }
                        Text(testing ? "测试中…" : "测试设备连接")
                    }
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(SLTheme.accent)
                }
                .buttonStyle(.plain)
                .disabled(testing)

                if let testResult {
                    Text(testResult)
                        .font(.system(size: 11))
                        .fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(testOK ? SLTheme.success : SLTheme.danger)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background((testOK ? SLTheme.success : SLTheme.danger).opacity(0.1),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
        }
    }

    // MARK: - 工具

    private func binding<T>(_ keyPath: WritableKeyPath<Settings, T>) -> Binding<T> {
        Binding(get: { model.settings[keyPath: keyPath] },
                set: { model.settings[keyPath: keyPath] = $0
                       model.saveSettings()
                       DeviceService.shared.reset() })
    }

    private func field(label: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            TextField(placeholder, text: text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.system(size: 12, design: .monospaced))
                .padding(11)
                .background(SLTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private static func mode(for prefix: String) -> MirrorMode {
        switch prefix {
        case "": return .github
        case MirrorMode.ghproxy.prefix: return .ghproxy
        case MirrorMode.ghfast.prefix: return .ghfast
        default: return .custom
        }
    }

    private func runDiagnose() async {
        testing = true
        defer { testing = false }
        testResult = nil

        guard let pairing = model.pairing else {
            testOK = false
            testResult = "还没有导入配对文件"
            return
        }

        DeviceService.shared.reset()
        do {
            let udid = try await DeviceService.shared.connect(pairing: pairing, settings: model.settings)
            testOK = true
            testResult = "连接成功 · \(udid)"
        } catch {
            testOK = false
            testResult = error.localizedDescription
        }
    }
}