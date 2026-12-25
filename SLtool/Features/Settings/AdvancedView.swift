import SwiftUI

struct AdvancedView: View {
    @EnvironmentObject private var model: AppModel

    @State private var testing = false
    @State private var testResult: String?
    @State private var testOK = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                tunnelCard
                diagnoseCard
            }
            .padding(18)
        }
        .slPageBackground()
        .navigationTitle("连接")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - 隧道

    private var tunnelCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 14) {
                Text("本机回环隧道")
                    .font(.system(size: 14, weight: .semibold))
                Text("iOS 26.4+ 统一使用「远程配对 + 本机回环隧道」连接设备，Wi-Fi 下安装、刷新和续签前需打开本机回环 VPN。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if model.pairing == nil {
                    Text("还没有导入远程配对文件，请先在「设置 → 配对文件」导入或自助配对。")
                        .font(.system(size: 10))
                        .foregroundStyle(SLTheme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("支持范围")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    supportLine("系统：iOS 26 / 27")
                    supportLine("网络：Wi-Fi")
                    supportLine("隧道：LocalDevVPN（WireGuard 内核）或 Clash Mi / Clash Meta 的 Loopback，选一即可，或选择其它同等能力的App")
                    supportLine("配对：远程配对（RPPairing）；iOS 26 导入配对文件，iOS 27 可在设备上自助配对")
                    supportLine("配对文件只需一份，在「设置 → 配对文件」导入")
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
            }
        }
    }

    private func supportLine(_ text: String) -> some View {
        Text("· \(text)")
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - 诊断

    private var diagnoseCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("连接诊断")
                    .font(.system(size: 14, weight: .semibold))
                Text("按当前设置通过本机回环隧道连接设备并检查 DDI，失败原因直接显示在下面。")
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
            testResult = "还没有导入远程配对文件"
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
