import SwiftUI
import UIKit

struct AdvancedView: View {
    @EnvironmentObject private var model: AppModel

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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                tunnelCard
                diagnoseCard
            }
            .padding(18)
        }
        .slPageBackground()
        .navigationTitle("连接与高级")
        .navigationBarTitleDisplayMode(.inline)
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
                    supportLine("iOS 26.4+ 大包安装推荐远程配对 + 本机回环隧道；免回环直连上传失败时会自动切换")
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