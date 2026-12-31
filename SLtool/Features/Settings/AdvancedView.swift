import SwiftUI
import UIKit

struct AdvancedView: View {
    @EnvironmentObject private var model: AppModel

    @State private var testing = false
    @State private var testResult: String?
    @State private var testOK = false

    @AppStorage("sl.cellularRefresh.enabled") private var cellularEnabled = false
    @AppStorage("sl.cellularRefresh.startupRestore") private var startupRestoreEnabled = false
    @AppStorage("sl.backgroundKeepAlive.enabled") private var backgroundKeepAliveEnabled = true
    @AppStorage("sl.cellularRefresh.shortcutName") private var cellularShortcutName = SLCellularRefreshSettings.defaultShortcutName
    @AppStorage("sl.cellularRefresh.restoreShortcutName") private var restoreShortcutName = SLCellularRefreshSettings.defaultRestoreShortcutName
    @State private var copiedTag: String?
    @State private var shortcutTestNote: String?
    @State private var networkNote = ""
    @State private var keepAliveRunning = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                tunnelCard
                cellularCard
                diagnoseCard
            }
            .padding(18)
        }
        .slPageBackground()
        .navigationTitle("连接")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            refreshNetworkNote()
            keepAliveRunning = BackgroundTaskManager.isRunning
        }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            let running = BackgroundTaskManager.isRunning
            if running != keepAliveRunning { keepAliveRunning = running }
        }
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

    // MARK: - 纯流量续签联动

    private var cellularCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("纯流量续签（快捷指令联动）")
                    .font(.system(size: 14, weight: .semibold))
                Text("无 Wi-Fi 纯蜂窝下，本机回环路由会被蜂窝接口抢占，无法同时拥有外网与回环。开启后采用分阶段续签：先在蜂窝数据开启时完成证书与描述文件等联网请求，再自动拉起快捷指令关闭蜂窝数据、连上 LocalDevVPN 进入纯本机回环的隧道阶段完成安装/注入，结束后单独拉起「恢复数据网」指令恢复外网。仍依赖本机回环隧道与有效配对文件，不是免回环。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack {
                    Text("当前网络")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(networkNote.isEmpty ? "检测中…" : networkNote)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(SLLoopbackTunnel.isCellularOnly() ? SLTheme.warning : Color.secondary)
                }
                Button("刷新网络状态") { refreshNetworkNote() }
                    .font(.system(size: 11))
                    .foregroundStyle(SLTheme.accent)
                    .buttonStyle(.plain)

                Toggle("检测到纯流量时自动联动快捷指令", isOn: $cellularEnabled)
                    .font(.system(size: 12, weight: .medium))

                VStack(alignment: .leading, spacing: 4) {
                    Toggle("启动时自动恢复数据网", isOn: $startupRestoreEnabled)
                        .font(.system(size: 12, weight: .medium))
                        .disabled(!cellularEnabled)
                    Text("默认关闭。自身续签重启后若停在关蜂窝状态，开启后冷启动检测到无 Wi-Fi 且无外网时自动运行「恢复数据网」指令；Wi-Fi 下不触发。需先开启上方联动。")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Toggle("后台保活", isOn: $backgroundKeepAliveEnabled)
                        .font(.system(size: 12, weight: .medium))
                    Text(keepAliveRunning ? "保活状态：运行中（静音音频 + 后台任务）" : "保活状态：待命（安装/续签启动时自动开启）")
                        .font(.system(size: 10))
                        .foregroundStyle(keepAliveRunning ? SLTheme.accent : Color.secondary)
                    Text("默认开启。安装/续签切到快捷指令时继续在后台运行，无需手动回到软件；此保活不会出现在系统多任务卡片里，可在日志中搜索 [KeepAlive] 确认。iOS 内存紧张时仍可能中断任务。")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("快捷指令名称")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    TextField(SLCellularRefreshSettings.defaultShortcutName, text: $cellularShortcutName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(size: 12, design: .monospaced))
                        .padding(11)
                        .background(SLTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("恢复数据网快捷指令名称")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    TextField(SLCellularRefreshSettings.defaultRestoreShortcutName, text: $restoreShortcutName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(size: 12, design: .monospaced))
                        .padding(11)
                        .background(SLTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                copyButton(tag: "sl_cb",
                           label: "复制 SLtool 回调链接",
                           value: SLCellularRefreshSettings.callbackURLString)
                copyButton(tag: "vpn_cb",
                           label: "复制 LocalDevVPN 回调链接",
                           value: SLCellularRefreshSettings.localDevEnableCallbackURLString)

                Button {
                    testShortcut()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "play.circle")
                        Text("测试运行该快捷指令")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SLTheme.accent)
                }
                .buttonStyle(.plain)

                Button {
                    testRestoreShortcut()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "wifi")
                        Text("测试恢复数据网指令")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SLTheme.accent)
                }
                .buttonStyle(.plain)

                if let shortcutTestNote {
                    Text(shortcutTestNote)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("一次性配置（系统「快捷指令」新建同名指令）")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    stepLine("1. LocalDevVPN 的「Start LocalDevVPN」动作（此时数据网保持开启）")
                    stepLine("2. 「等待」→ 1 秒")
                    stepLine("3. 「设定蜂窝数据」→ 关闭（清掉蜂窝接口对 10.7.0.1 回环的抢占）")
                    stepLine("4. 「等待」→ 2 秒")
                    stepLine("5. 「打开 URL」→ 粘贴上方「SLtool 回调链接」（此时保持蜂窝数据关闭，不要恢复）")
                    stepLine("6. 末尾加「停止并输出」→ 选「打开 URL」，「如果无处可输出」选「不执行任何操作」，避免弹权限框")
                    stepLine("顺序不可颠倒：先关数据网再启动 LocalDevVPN 会连不上隧道；回调后也不要打开数据网，SLtool 会在隧道阶段结束后单独恢复。")
                    stepLine("另建一条恢复数据网指令「\(SLCellularRefreshSettings.defaultRestoreShortcutName)」（或上方自定义名称）：")
                    stepLine("1. 「设定蜂窝数据」→ 打开")
                    stepLine("2. 末尾加「停止并输出」→ 选「打开 URL」，「如果无处可输出」选「不执行任何操作」")
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(SLTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    private func stepLine(_ text: String) -> some View {
        Text("· \(text)")
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func copyButton(tag: String, label: String, value: String) -> some View {
        Button {
            UIPasteboard.general.string = value
            copiedTag = tag
        } label: {
            HStack(spacing: 6) {
                Image(systemName: copiedTag == tag ? "checkmark" : "doc.on.doc")
                Text(copiedTag == tag ? "已复制：\(label)" : label)
            }
            .font(.system(size: 11))
            .foregroundStyle(SLTheme.accent)
        }
        .buttonStyle(.plain)
    }

    private func refreshNetworkNote() {
        let cellular = SLLoopbackTunnel.isCellularOnly()
        let utun = SLLoopbackTunnel.hasUTunInterface()
        networkNote = "\(cellular ? "纯蜂窝流量（无 Wi-Fi）" : "非纯蜂窝") · \(utun ? "utun 已建立" : "utun 未建立")"
    }

    private func testShortcut() {
        guard let url = SLCellularRefreshSettings.runShortcutURL() else {
            shortcutTestNote = "快捷指令名称不能为空"
            return
        }
        guard UIApplication.shared.canOpenURL(url) else {
            shortcutTestNote = "无法打开系统「快捷指令」，请确认未卸载且已按上方步骤建好同名指令"
            return
        }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
        shortcutTestNote = "已拉起快捷指令「\(SLCellularRefreshSettings.shortcutName)」"
    }

    private func testRestoreShortcut() {
        guard let url = SLCellularRefreshSettings.restoreShortcutURL() else {
            shortcutTestNote = "恢复数据网快捷指令名称不能为空"
            return
        }
        guard UIApplication.shared.canOpenURL(url) else {
            shortcutTestNote = "无法打开系统「快捷指令」，请确认已建好同名恢复指令"
            return
        }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
        shortcutTestNote = "已拉起恢复数据网快捷指令「\(SLCellularRefreshSettings.restoreShortcutName)」"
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
