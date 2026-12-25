import SwiftUI

/// 设置 →「安装」→「高级」：DDI 镜像、安装选项、Bundle ID 标识规则与自身续签。
/// 从「连接与高级」拆出，让连接/隧道设置与安装设置各归其位。
struct InstallAdvancedView: View {
    @EnvironmentObject private var model: AppModel

    @State private var mirrorMode: MirrorMode = .github
    @State private var customPrefix = ""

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
                ddiCard
                installCard
                bundleIDCard
                selfCard
            }
            .padding(18)
        }
        .slPageBackground()
        .navigationTitle("高级")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            customPrefix = model.settings.ddiMirrorPrefix
            mirrorMode = Self.mode(for: model.settings.ddiMirrorPrefix)
        }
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

    // MARK: - 工具

    private func binding<T>(_ keyPath: WritableKeyPath<Settings, T>) -> Binding<T> {
        Binding(get: { model.settings[keyPath: keyPath] },
                set: { model.settings[keyPath: keyPath] = $0
                       model.saveSettings() })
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
}
