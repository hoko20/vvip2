import SwiftUI
import UniformTypeIdentifiers

struct PairingView: View {
    @EnvironmentObject private var model: AppModel
    /// 订阅主题：下面自助配对入口用主题色绘制，改色后即时生效。
    @EnvironmentObject private var theme: AppTheme

    @State private var showImporter = false
    @State private var pasted = ""
    @State private var error: String?
    @State private var message: String?
    @State private var saving = false
    /// 清除确认（nil = 清除全部，具体槽位 = 只清除该份）
    @State private var confirmClear: PairingService.Slot? = nil
    @State private var confirmClearAll = false

    private var trimmed: String {
        pasted.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var prefersDirect: Bool { model.settings.useDirectLockdown }
    private var activeSlot: PairingService.Slot? { PairingService.shared.activeSlot }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                autoMatchCard
                slotCard(.local)
                slotCard(.remote)
                importButtons
                pasteCard
                footerNote
            }
            .padding(18)
        }
        .slPageBackground()
        .navigationTitle("配对文件")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { model.reloadPairing() }
        .sheet(isPresented: $showImporter) {
            DocumentPicker(types: [.data], asCopy: false) { url in
                showImporter = false
                importFile(url)
            }
            .ignoresSafeArea()
        }
        .overlay {
            if let slot = confirmClear {
                SLConfirmDialog(title: "清除\(slot.title)？",
                                message: "只清除这一份配对文件，另一份不受影响。清除后如对应的通道需要它，请重新导入。",
                                confirmTitle: "清除",
                                confirmRole: .destructive) {
                    PairingService.shared.clear(slot: slot)
                    model.reloadPairing()
                    message = "已清除\(slot.title)"
                    error = nil
                    confirmClear = nil
                } onCancel: {
                    confirmClear = nil
                }
            } else if confirmClearAll {
                SLConfirmDialog(title: "清除全部配对文件？",
                                message: "本机配对与远程配对都会清除，无法恢复；安装、刷新和续签都需要重新导入。退出登录不会删除它。",
                                confirmTitle: "清除全部",
                                confirmRole: .destructive) {
                    PairingService.shared.clear()
                    model.reloadPairing()
                    message = "已清除全部配对文件，安装或刷新前需要重新导入"
                    error = nil
                    confirmClearAll = false
                } onCancel: {
                    confirmClearAll = false
                }
            }
        }
    }

    // MARK: - 自动匹配状态

    private var autoMatchCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("自动匹配")
                        .font(.system(size: 15, weight: .semibold))
                    Spacer()
                    SLBadge(text: prefersDirect ? "优先免回环直连" : "使用本机回环隧道",
                            color: theme.accent)
                }

                if let slot = activeSlot, let file = model.pairing {
                    Text("当前使用：\(slot.title) · \(file.modeText) · \(file.summary)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(SLTheme.success)
                    Text(prefersDirect
                         ? "按「连接与高级」开关，优先使用本机配对文件；缺失时自动回退远程配对文件。"
                         : "按「连接与高级」开关，优先使用远程配对文件；缺失时自动回退本机配对文件。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else {
                    Text("还没有配对文件：安装、刷新和续签都会失败。分别导入本机配对与远程配对后，会按「连接与高级」的开关自动选择。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(SLTheme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }

                NavigationLink {
                    AdvancedView().environmentObject(model)
                } label: {
                    HStack(spacing: 6) {
                        Text("前往「连接与高级」切换通道开关")
                            .font(.system(size: 11, weight: .medium))
                        Image(systemName: "chevron.forward")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundStyle(theme.accent)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - 双槽位卡片

    private func slotCard(_ slot: PairingService.Slot) -> some View {
        let file = PairingService.shared.pair(for: slot)
        let isActive = activeSlot == slot && file != nil
        return SLCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: slot == .local ? "iphone" : "wifi")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.accent)
                    Text(slot.title)
                        .font(.system(size: 14, weight: .semibold))
                    Spacer()
                    if isActive {
                        SLBadge(text: "自动使用中", color: SLTheme.success)
                    } else if let file {
                        SLBadge(text: file.modeText, color: theme.accent)
                    } else {
                        SLBadge(text: "未保存", color: SLTheme.warning)
                    }
                }

                Text(slot.subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                if let file {
                    Text(file.summary)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.primary)
                    HStack(spacing: 12) {
                        Button {
                            confirmClear = slot
                        } label: {
                            Text("清除此份")
                                .font(.system(size: 11.5))
                                .foregroundStyle(SLTheme.danger)
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    Text("未导入。导入时会自动识别类型并存入对应槽位，无需手动选择。")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    // MARK: - 导入入口

    private var importButtons: some View {
        VStack(spacing: 10) {
            SLPrimaryButton(title: "从文件导入（自动识别本机 / 远程）", systemImage: "doc.badge.plus") {
                showImporter = true
            }

            // iOS 27 上旧的浅灰整条按钮与卡片/主按钮风格割裂，
            // 改成与功能入口一致的卡片行：主题色图标块 + 标题副标题 + 主题色箭头。
            NavigationLink {
                OnDevicePairingView().environmentObject(model)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "iphone.and.computer")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(theme.accent)
                        .frame(width: 38, height: 38)
                        .background(theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                    VStack(alignment: .leading, spacing: 3) {
                        Text("在设备上自助配对")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.primary)
                        Text("iOS 27+ · 无需电脑，直接生成远程配对文件")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 6)
                    Image(systemName: "chevron.forward")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.accent.opacity(0.75))
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(theme.accent.opacity(0.18), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)

            if PairingService.shared.localPairing != nil || PairingService.shared.remotePairing != nil || model.pairing != nil {
                Button(role: .destructive) {
                    confirmClearAll = true
                } label: {
                    Text("清除全部配对文件")
                        .font(.system(size: 13))
                }
            }
        }
    }

    // MARK: - 粘贴

    private var pasteCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("或粘贴内容")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Text("\(pasted.count) 字符")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            TextEditor(text: $pasted)
                .font(.system(size: 11, design: .monospaced))
                .frame(height: 180)
                .padding(8)
                .scrollContentBackground(.hidden)
                .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.primary.opacity(0.06), lineWidth: 1)
                )
                .onChange(of: pasted) { _, _ in
                    message = nil
                    error = nil
                }

            Button {
                savePasted()
            } label: {
                HStack(spacing: 8) {
                    if saving {
                        ProgressView().tint(.white).scaleEffect(0.85)
                    } else {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    Text(saving ? "保存中…" : "保存配对文件")
                        .font(.system(size: 16, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .foregroundStyle(.white)
                .background(trimmed.isEmpty ? Color(uiColor: .systemGray3) : SLTheme.accent,
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(trimmed.isEmpty || saving)

            if let message {
                feedback(message, color: SLTheme.success)
            }

            if let error {
                feedback(error, color: SLTheme.danger)
            }
        }
    }

    private func feedback(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var footerNote: some View {
        Text("支持本机配对文件（Classic / lockdown）与远程配对文件（RPPairing），分别保存互不覆盖；若一份文件同时含两类记录，会同时写入两个槽位。保存后写入 App 私有目录，按「连接与高级」的通道开关自动匹配，重启 App 依然有效。若提示缺少字段，说明这份内容不完整，需要用电脑重新生成。")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
    }

    // MARK: - 动作

    private func importFeedback(_ imported: PairingFile) -> String {
        let slots: [String] = {
            var names: [String] = []
            if imported.hasLockdownRecord { names.append(PairingService.Slot.local.title) }
            if imported.hasRemoteRecord { names.append(PairingService.Slot.remote.title) }
            return names
        }()
        return "已保存（\(slots.joined(separator: " + "))）· \(imported.summary)"
    }

    private func savePasted() {
        guard !trimmed.isEmpty else { return }
        saving = true
        defer { saving = false }
        do {
            let imported = try PairingService.shared.importText(trimmed)
            model.reloadPairing()
            error = nil
            message = importFeedback(imported)
            LogStore.shared.info("配对文件已保存：\(imported.modeText)")
        } catch {
            message = nil
            self.error = error.localizedDescription
            LogStore.shared.warn("配对文件保存失败：\(error.localizedDescription)")
        }
    }

    private func importFile(_ url: URL) {
        do {
            let imported = try PairingService.shared.importFile(at: url)
            model.reloadPairing()
            error = nil
            message = importFeedback(imported)
            LogStore.shared.info("配对文件已保存：\(imported.modeText)")
        } catch {
            message = nil
            self.error = error.localizedDescription
            LogStore.shared.warn("配对文件保存失败：\(error.localizedDescription)")
        }
    }
}
