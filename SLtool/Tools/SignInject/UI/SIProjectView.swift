import SwiftUI
import UniformTypeIdentifiers

/// 项目详情：LCSign 式单页长卡片流。
/// 项目头 → 输出 → 已注入插件 → 签名证书 → 主二进制信息；
/// 底栏「项目配置」点击后淡入弹出配置浮层（锚在按钮上方），「签名并安装」打包后在过程页确认是否安装。
/// 所有控件都对应真实能力，不放假入口。
struct SIProjectView: View {
    let projectID: UUID
    @StateObject private var workspace = SIWorkspace.shared
    @StateObject private var signer = SISigner.shared
    @State private var showIPAImport = false
    @State private var showIconPicker = false
    @State private var showDylibPicker = false
    @State private var showDylibFileManager = false
    @State private var showEdit = false
    @State private var showProfilePicker = false
    @State private var navigateToCertificates = false
    @State private var preflightMessage = ""
    @State private var showPreflightAlert = false
    @State private var infoExpanded = false
    @State private var showCrashInfo = false
    @State private var showProcess = false
    @State private var toast: String?
    @State private var showMinOSAlert = false
    @State private var editMinOS = ""
    @State private var dependencies: [String] = []
    @State private var depsLoaded = false
    @State private var depsExpanded = false
    @State private var editingOutputName = false
    @State private var outputNameDraft = ""
    // LCSign 对齐新增状态：Entitlements 导入、清空插件确认、插件排序方向、高级设置折叠
    @State private var showEntitlementsPicker = false
    @State private var showClearPluginsAlert = false
    @State private var pluginSortAscending = true
    @State private var showAdvancedConfig = false
    /// 项目配置面板（对齐 LCSign：底栏「项目配置」点击后淡入弹出，锚在按钮上方，不再用系统 sheet）
    @State private var showConfigSheet = false
    /// 面板下拉拖拽位移（LCSign `_configPanelDrag`）：向下拖过阈值即淡出关闭
    @State private var configPanelDrag: CGFloat = 0

    // 编辑表单的临时值
    @State private var editName = ""
    @State private var editDisplayName = ""
    @State private var editBundleID = ""
    @State private var editVersion = ""
    @State private var editBuild = ""

    private var project: SIProject? { workspace.index.projects.first { $0.id == projectID } }
    private var projectConfigOnly: Bool { project?.configOnlyNoSign ?? false }

    var body: some View {
        Group {
            if let project {
                content(project)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "questionmark.folder").font(.system(size: 34)).foregroundStyle(SIPalette.tertiary)
                    Text("项目不存在").font(.system(size: 16, weight: .semibold)).foregroundStyle(SIPalette.ink)
                    Text("它可能已被删除").font(.system(size: 12)).foregroundStyle(SIPalette.secondary)
                }
            }
        }
        .slPageBackground()
        .navigationTitle(project?.effectiveName ?? "项目详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.light, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    // 第一项：仅修改配置（不签名），对齐 LCSign
                    Button {
                        update { $0.configOnlyNoSign = true }
                    } label: {
                        Label("仅修改配置（不签名）", systemImage: project?.configOnlyNoSign == true ? "checkmark" : "slider.horizontal.3")
                    }
                    if !workspace.index.certificates.isEmpty {
                        Divider()
                        ForEach(workspace.index.certificates) { cert in
                            Button {
                                update { p in
                                    p.configOnlyNoSign = false
                                    p.signingSource = .imported
                                    p.certificateID = cert.id
                                }
                            } label: {
                                Label(cert.teamName.isEmpty ? cert.subject : cert.teamName,
                                      systemImage: (!projectConfigOnly && project?.signingSource == .imported && project?.certificateID == cert.id) ? "checkmark" : "key.fill")
                                .lineLimit(1)
                            }
                        }
                    }
                    Divider()
                    Button {
                        update { p in
                            p.configOnlyNoSign = false
                            p.signingSource = .sltool
                            p.certificateID = nil
                        }
                    } label: {
                        Label("使用 SLtool 账号签名", systemImage: (!projectConfigOnly && project?.signingSource == .sltool) ? "checkmark" : "person.badge.key")
                    }
                    Divider()
                    NavigationLink { SICertificateView() } label: {
                        Label("管理证书…", systemImage: "gearshape")
                    }
                } label: {
                    Text("选择")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(SIPalette.celadon)
                }
            }
        }
        .sheet(isPresented: $showIconPicker) {
            DocumentPicker(types: [.image], asCopy: true) { url in
                showIconPicker = false
                Task { await pickIcon(url) }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showIPAImport) {
            DocumentPicker(types: [.data], asCopy: true) { url in
                showIPAImport = false
                Task { await replaceSource(url) }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showDylibPicker) {
            DocumentPicker(types: [.data], asCopy: true, allowsMultiple: true, onPick: { _ in }) { urls in
                showDylibPicker = false
                Task { await importAnyDylibs(urls) }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showDylibFileManager) {
            NavigationStack {
                SLFileBrowserView(root: SIPaths.root,
                                  title: "工作文件 · 选择插件",
                                  onClose: { showDylibFileManager = false },
                                  onPickFile: { url in
                                      showDylibFileManager = false
                                      Task { await importAnyDylibs([url]) }
                                  })
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showEdit) { editSheet }
        .sheet(isPresented: $showProfilePicker) {
            DocumentPicker(types: [.data], asCopy: true) { url in
                showProfilePicker = false
                Task { await importProfileFromPicker(url) }
            }
            .ignoresSafeArea()
        }
        // 以下三个弹层原本挂在配置 sheet 内部；配置改为页面内浮层后必须回到根视图，
        // 否则浮层里触发的 DocumentPicker / 说明 sheet / 输入 alert 无法弹出。
        .sheet(isPresented: $showCrashInfo) { crashInfoSheet }
        .sheet(isPresented: $showEntitlementsPicker) {
            DocumentPicker(types: [.data], asCopy: true) { url in
                showEntitlementsPicker = false
                importEntitlements(url)
            }
            .ignoresSafeArea()
        }
        .alert("最低系统版本", isPresented: $showMinOSAlert) {
            TextField("例如 15.0", text: $editMinOS)
                .keyboardType(.decimalPad)
            Button("取消", role: .cancel) {}
            Button("确定") {
                let v = editMinOS.trimmingCharacters(in: .whitespaces)
                update { $0.minOSVersion = v }
            }
        } message: {
            Text("填写应用声明的最低 iOS 版本。留空则保持原始值。")
        }
        .alert("清空插件", isPresented: $showClearPluginsAlert) {
            Button("取消", role: .cancel) {}
            Button("清空", role: .destructive) {
                update { p in p.dylibs.removeAll() }
                withAnimation { toast = "已清空插件列表" }
            }
        } message: {
            Text("将从当前项目移除全部已注入插件（Dylibs 里的文件不会被删除）。")
        }
        .navigationDestination(isPresented: $navigateToCertificates) {
            SICertificateView()
        }
        .alert("还缺少签名材料", isPresented: $showPreflightAlert) {
            Button("导入描述文件") { showProfilePicker = true }
            Button("管理证书") { navigateToCertificates = true }
            Button("取消", role: .cancel) {}
        } message: {
            Text(preflightMessage)
        }
        .fullScreenCover(isPresented: $showProcess) {
            if let project {
                SISignProcessView(signer: signer, workspace: workspace, project: project) {
                    showProcess = false
                }
            }
        }
        .overlay { configPanelOverlay }
        .overlay(alignment: .top) { toastView }
    }

    // MARK: - 主体

    @ViewBuilder
    private func content(_ project: SIProject) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    headerCard(project)
                    outputCard(project)
                    pluginsCard(project)
                    signingCard(project)
                    binaryInfoCard(project)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 20)
            }
            bottomBar(project)
        }
    }

    // MARK: - 项目头卡

    private func headerCard(_ project: SIProject) -> some View {
        SICard(padding: 15) {
            HStack(alignment: .top, spacing: 13) {
                Button { showIconPicker = true } label: {
                    ZStack(alignment: .bottomTrailing) {
                        SLAppIcon(data: project.iconFile.flatMap {
                            try? Data(contentsOf: SIPaths.projectDir(project.id).appendingPathComponent($0))
                        }, size: 70)
                        ZStack {
                            Circle().fill(SIPalette.celadon)
                            Image(systemName: "pencil")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                        }
                        .frame(width: 23, height: 23)
                        .overlay(Circle().stroke(SIPalette.card, lineWidth: 2))
                    }
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(project.effectiveName)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(SIPalette.ink)
                            .lineLimit(1)
                        if project.isSigned {
                            SIBadge(text: "已签名", tone: .success)
                        } else if project.lastError != nil {
                            SIBadge(text: "失败", tone: .danger)
                        }
                    }
                    Text(project.effectiveBundleID)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(SIPalette.secondary)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        if !project.version.isEmpty {
                            SIBadge(text: "v\(project.version)", tone: .info)
                        }
                        SIBadge(text: project.useLoadControl ? "✓ LoadControl" : "⊗ LoadControl",
                                tone: project.useLoadControl ? .celadon : .neutral)
                        SIBadge(text: "插件 \(project.dylibs.filter { $0.enabled }.count)", tone: .neutral)
                    }
                }
                Spacer(minLength: 0)

                Button { openEdit(project) } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(SIPalette.celadon)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - 输出卡

    private func outputCard(_ project: SIProject) -> some View {
        SICard(padding: 15) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    SISection(title: "输出文件名")
                    Spacer()
                    // 右上角铅笔：点击就地编辑文件名（图1 同款位置）
                    Button { beginOutputNameEdit(project) } label: {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(SIPalette.celadon)
                    }
                    .buttonStyle(.plain)
                }

                // 文件名：点击文字即可编辑，输入即时写入（无需保存按钮）
                HStack(spacing: 8) {
                    Image(systemName: "doc.zipper")
                        .font(.system(size: 14))
                        .foregroundStyle(SIPalette.secondary)
                    if editingOutputName {
                        TextField("文件名", text: $outputNameDraft)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(SIPalette.ink)
                            .disableAutocorrection(true)
                            .onChange(of: outputNameDraft) { _, v in
                                update { $0.outputFileName = v }
                            }
                            .onSubmit { editingOutputName = false }
                    } else {
                        Text(project.resolvedOutputName)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(SIPalette.ink)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .contentShape(Rectangle())
                            .onTapGesture { beginOutputNameEdit(project) }
                    }
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 10)
                .background(SIPalette.fill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                // 导出格式 / 压缩级别：标签在左、胶囊分段在右（对齐 LCSign）
                HStack(spacing: 12) {
                    Text("导出格式")
                        .font(.system(size: 12))
                        .foregroundStyle(SIPalette.secondary)
                        .frame(width: 56, alignment: .leading)
                    SISegmentedPicker(options: SIExportFormat.allCases,
                                      selection: Binding(
                                        get: { project.exportFormat },
                                        set: { v in update { $0.exportFormat = v } }
                                      ),
                                      title: { $0.title })
                }

                HStack(spacing: 12) {
                    Text("压缩级别")
                        .font(.system(size: 12))
                        .foregroundStyle(SIPalette.secondary)
                        .frame(width: 56, alignment: .leading)
                    SISegmentedPicker(options: SICompressionLevel.allCases,
                                      selection: Binding(
                                        get: { project.compressionLevel },
                                        set: { v in update { $0.compressionLevel = v } }
                                      ),
                                      title: { $0.title })
                }

                if let output = workspace.outputURL(project), let signedAt = project.lastSignedAt {
                    ShareLink(item: output,
                              preview: SharePreview(output.lastPathComponent, image: Image(systemName: "app.badge"))) {
                        HStack(spacing: 7) {
                            Image(systemName: "square.and.arrow.up")
                            Text("分享\(project.effectiveExportFormat.title)（\(Self.dateText(signedAt))）")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .foregroundStyle(SIPalette.celadon)
                        .background(SIPalette.celadonSoft, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(project.effectiveExportFormat == .tipa
                         ? "TIPA 免签打包，供越狱 / TrollStore 使用。"
                         : "签名并安装后在这里分享 IPA 安装包。")
                        .font(.system(size: 11))
                        .foregroundStyle(SIPalette.secondary)
                }
            }
        }
    }

    /// 进入文件名就地编辑：草稿填当前完整文件名（含扩展名），保存时按导出格式统一后缀。
    private func beginOutputNameEdit(_ project: SIProject) {
        outputNameDraft = project.resolvedOutputName
        editingOutputName = true
    }

    // MARK: - 已注入插件卡

    private func pluginsCard(_ project: SIProject) -> some View {
        SICard(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    SISection(title: "已注入插件", subtitle: "\(project.dylibs.count)")
                    Spacer(minLength: 4)
                    pluginToolbar(project)
                }

                if project.dylibs.isEmpty {
                    VStack(spacing: 7) {
                        Image(systemName: "puzzlepiece.extension")
                            .font(.system(size: 26, weight: .light))
                            .foregroundStyle(SIPalette.tertiary)
                        Text("还没有插件。点右上角 + 导入 .dylib 或 zip/deb 包。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(SIPalette.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                } else {
                    ForEach(Array(project.dylibs.indices), id: \.self) { i in
                        dylibRow(project.dylibs[i], index: i, total: project.dylibs.count, project: project)
                    }
                }
            }
        }
    }

    /// 插件区工具栏：排序 / 分享全部 / 清空 / 添加（对齐 LCSign 插件区右上角图标组）。
    private func pluginToolbar(_ project: SIProject) -> some View {
        let hasDylibs = !project.dylibs.isEmpty
        return HStack(spacing: 15) {
            Button { sortDylibs() } label: {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(project.dylibs.count > 1 ? SIPalette.celadon : SIPalette.tertiary)
            }
            .buttonStyle(.plain)
            .disabled(project.dylibs.count < 2)

            Button { shareAllDylibs(project) } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(hasDylibs ? SIPalette.celadon : SIPalette.tertiary)
            }
            .buttonStyle(.plain)
            .disabled(!hasDylibs)

            Button { showClearPluginsAlert = true } label: {
                Image(systemName: "trash")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(hasDylibs ? SIPalette.danger.opacity(0.85) : SIPalette.tertiary)
            }
            .buttonStyle(.plain)
            .disabled(!hasDylibs)

            Menu {
                Button { showDylibPicker = true } label: {
                    Label("系统文件", systemImage: "doc.badge.plus")
                }
                Button { showDylibFileManager = true } label: {
                    Label("从本地文件", systemImage: "folder")
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(SIPalette.celadon)
            }
        }
    }

    /// 按名称排序插件（升序 / 降序切换），并重排 order 供 LoadControl 使用。
    private func sortDylibs() {
        pluginSortAscending.toggle()
        let ascending = pluginSortAscending
        update { p in
            p.dylibs.sort { a, b in
                let r = a.displayName.localizedCaseInsensitiveCompare(b.displayName)
                return ascending ? r == .orderedAscending : r == .orderedDescending
            }
            for i in p.dylibs.indices { p.dylibs[i].order = i }
        }
    }

    /// 一次性分享当前项目的全部插件 dylib。
    private func shareAllDylibs(_ project: SIProject) {
        let urls = project.dylibs.map { SIPaths.dylib($0.fileName) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !urls.isEmpty else {
            withAnimation { toast = "插件文件已丢失，无法分享" }
            return
        }
        let copies = SLShareExport.prepare(urls)
        SLSharePresenter.present(SLShareItem(copies, cleanup: { SLShareExport.clean(copies) }))
    }

    private func dylibRow(_ ref: SIDylibRef, index: Int, total: Int, project: SIProject) -> some View {
        let exists = workspace.dylibExists(ref)
        return HStack(spacing: 9) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(exists ? SIPalette.celadonSoft : SIPalette.fill)
                Image(systemName: exists ? "puzzlepiece.extension.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(exists ? SIPalette.celadon : SIPalette.danger)
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 2) {
                Text(ref.displayName)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(SIPalette.ink)
                    .lineLimit(1)
                if !exists {
                    Text("文件已丢失").font(.system(size: 10)).foregroundStyle(SIPalette.danger)
                } else if project.useLoadControl {
                    Text("加载顺序 \(index + 1) / \(total)").font(.system(size: 10)).foregroundStyle(SIPalette.secondary)
                }
            }
            Spacer(minLength: 0)

            if project.useLoadControl {
                VStack(spacing: 2) {
                    Button { moveDylib(id: ref.id, direction: -1) } label: {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(index == 0 ? SIPalette.tertiary : SIPalette.celadon)
                    }
                    .disabled(index == 0)
                    Button { moveDylib(id: ref.id, direction: 1) } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(index == total - 1 ? SIPalette.tertiary : SIPalette.celadon)
                    }
                    .disabled(index == total - 1)
                }
                .buttonStyle(.plain)

                Button { update { $0.dylibs.removeAll { $0.id == ref.id } } } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(SIPalette.danger.opacity(0.75))
                }
                .buttonStyle(.plain)
            }

            Toggle("", isOn: Binding(
                get: { ref.enabled },
                set: { v in update { p in
                    if let i = p.dylibs.firstIndex(where: { $0.id == ref.id }) { p.dylibs[i].enabled = v }
                } }
            ))
            .labelsHidden()
            .tint(SIPalette.celadon)
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 2)
        .overlay(alignment: .bottom) {
            Rectangle().fill(SIPalette.hairline).frame(height: 0.6)
        }
    }

    private func moveDylib(id: UUID, direction: Int) {
        update { p in
            guard let from = p.dylibs.firstIndex(where: { $0.id == id }) else { return }
            let to = from + direction
            guard to >= 0, to < p.dylibs.count else { return }
            p.dylibs.swapAt(from, to)
            for i in p.dylibs.indices { p.dylibs[i].order = i }
        }
    }

    // MARK: - 项目配置浮层（对齐 LCSign：_showConfigPanel + _configPanelDrag）

    /// LCSign 的配置面板不是系统 sheet，而是页面内浮层：点底栏「项目配置」后淡入弹出，
    /// 面板底部带小箭头指向按钮（LC 用 `_anchorScreenY`/`_containerBottomY` 定位），
    /// 支持点背景关闭、按住顶部横条下拉关闭（LC `_configPanelDrag`）。
    private var configPanelOverlay: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottomLeading) {
                if showConfigSheet, let project {
                    Rectangle()
                        .fill(Color.black.opacity(configPanelBackdropOpacity))
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { dismissConfigPanel() }
                        .transition(.opacity)

                    configPanel(project, maxHeight: min(640, geo.size.height * 0.76))
                        .padding(.horizontal, 12)
                        .padding(.bottom, 78)
                        .offset(y: max(0, configPanelDrag))
                        .scaleEffect(configPanelDrag > 0 ? max(0.94, 1 - configPanelDrag / 1800) : 1,
                                     anchor: .bottomLeading)
                        .transition(
                            .asymmetric(
                                insertion: .scale(scale: 0.90, anchor: .bottomLeading).combined(with: .opacity),
                                removal: .scale(scale: 0.94, anchor: .bottomLeading).combined(with: .opacity)
                            )
                        )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        }
        .allowsHitTesting(showConfigSheet)
    }

    private var configPanelBackdropOpacity: Double {
        max(0.06, 0.26 - Double(max(0, configPanelDrag)) / 1400)
    }

    private func configPanel(_ project: SIProject, maxHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            // 顶部抓取条：按住下拉即可关闭（不拦截面板内 ScrollView 的滚动手势）
            Capsule()
                .fill(SIPalette.tertiary.opacity(0.6))
                .frame(width: 38, height: 4)
                .padding(.top, 9)
                .padding(.bottom, 3)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .gesture(configPanelDragGesture)

            ScrollView(showsIndicators: false) {
                configContent(project)
                    .padding(.horizontal, 16)
                    .padding(.top, 9)
                    .padding(.bottom, 22)
            }
        }
        .frame(maxHeight: maxHeight)
        .background(SIPalette.card, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(SIPalette.hairline, lineWidth: 0.8)
        )
        .overlay(alignment: .bottomLeading) {
            // 小箭头指向底栏「项目配置」按钮（按钮中心距屏幕左缘约 68pt）
            SIConfigPanelArrow()
                .fill(SIPalette.card)
                .frame(width: 20, height: 10)
                .offset(x: 46, y: 9)
        }
        .shadow(color: SIPalette.ink.opacity(0.16), radius: 24, x: 0, y: 10)
    }

    private var configPanelDragGesture: some Gesture {
        DragGesture(minimumDistance: 5)
            .onChanged { value in
                if value.translation.height > 0 {
                    configPanelDrag = value.translation.height
                }
            }
            .onEnded { value in
                if value.translation.height > 80 || value.predictedEndTranslation.height > 220 {
                    dismissConfigPanel()
                } else {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                        configPanelDrag = 0
                    }
                }
            }
    }

    private func openConfigPanel() {
        configPanelDrag = 0
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            showConfigSheet = true
        }
    }

    private func dismissConfigPanel() {
        withAnimation(.easeOut(duration: 0.2)) {
            showConfigSheet = false
            configPanelDrag = 0
        }
    }

    private func configContent(_ project: SIProject) -> some View {
        VStack(alignment: .leading, spacing: 12) {
                SISection(title: "项目配置")

                // ---- 核心开关：两列磁贴，对齐 LCSign 项目配置网格 ----
                LazyVGrid(columns: [
                    GridItem(.flexible(), spacing: 10),
                    GridItem(.flexible(), spacing: 10)
                ], spacing: 10) {
                    configTile(title: "开启文件访问", icon: "folder",
                               value: project.enableFileAccess) { v in update { $0.enableFileAccess = v } }
                    configTile(title: "移除应用跳转", icon: "arrow.up.right.square",
                               value: project.removeURLSchemes) { v in update { $0.removeURLSchemes = v } }
                    configTile(title: "修复文件导入", icon: "square.and.arrow.down",
                               value: project.fixFileImport) { v in update { $0.fixFileImport = v } }
                    gameModeTile(project)
                    configTile(title: "修复白色图标", icon: "photo",
                               value: project.fixWhiteIcon) { v in update { $0.fixWhiteIcon = v } }
                    configTile(title: "修复深色图标", icon: "moon",
                               value: project.fixDarkIcon) { v in update { $0.fixDarkIcon = v } }
                    configTile(title: "移除 Watch", icon: "applewatch",
                               value: project.removeWatch) { v in update { $0.removeWatch = v } }
                    configTile(title: "移除 Embedded", icon: "doc",
                               value: project.removeEmbedded) { v in update { $0.removeEmbedded = v } }
                }

                // 直接注入主程序（关闭 LoadControl 即经典静态注入）+ 崩溃自愈
                VStack(alignment: .leading, spacing: 6) {
                    configTile(title: "直接注入主程序", icon: "bolt",
                               active: !project.useLoadControl) {
                        update { $0.useLoadControl.toggle() }
                    }
                    if project.useLoadControl {
                        SIToggleRow(title: "崩溃自愈",
                                    subtitle: "同一插件连续崩溃自动禁用，避免无限闪退",
                                    on: Binding(get: { project.crashSelfHeal },
                                                set: { v in update { $0.crashSelfHeal = v } }),
                                    divider: false)
                    }
                }

                // 最低系统版本：Menu 选择常用档 + 自定义
                Menu {
                    Button { update { $0.minOSVersion = "" } } label: {
                        if project.minOSVersion.isEmpty {
                            Label("保持原始设置", systemImage: "checkmark")
                        } else { Text("保持原始设置") }
                    }
                    ForEach(["12.0", "13.0", "14.0", "15.0", "16.0", "17.0"], id: \.self) { v in
                        Button { update { $0.minOSVersion = v } } label: {
                            if project.minOSVersion == v {
                                Label("iOS \(v)", systemImage: "checkmark")
                            } else { Text("iOS \(v)") }
                        }
                    }
                    Button { editMinOS = project.minOSVersion; showMinOSAlert = true } label: {
                        Text("自定义…")
                    }
                } label: {
                    SIValueRow(title: "最低系统版本",
                               subtitle: "修改应用声明的最低版本",
                               value: project.minOSVersion.isEmpty ? "保持原始设置" : "iOS \(project.minOSVersion)")
                }
                .buttonStyle(.plain)
                .overlay(alignment: .bottom) { Rectangle().fill(SIPalette.hairline).frame(height: 0.6) }

                // Entitlements：导入 / 清除自定义权限
                Menu {
                    Button { showEntitlementsPicker = true } label: {
                        Label(project.customEntitlementsName == nil ? "导入 Entitlements…" : "重新导入 Entitlements…",
                              systemImage: "square.and.arrow.down")
                    }
                    if project.customEntitlementsName != nil {
                        Button(role: .destructive) {
                            clearEntitlements()
                        } label: {
                            Label("清除自定义 Entitlements", systemImage: "trash")
                        }
                    }
                } label: {
                    SIValueRow(title: "Entitlements",
                               subtitle: "合并额外权限到主 App（身份字段仍由描述文件决定）",
                               value: project.customEntitlementsName ?? "未设置")
                }
                .buttonStyle(.plain)
                .overlay(alignment: .bottom) { Rectangle().fill(SIPalette.hairline).frame(height: 0.6) }

                // 高级设置（默认折叠）
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { showAdvancedConfig.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Text("高级设置")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(SIPalette.celadon)
                        Image(systemName: showAdvancedConfig ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(SIPalette.celadon)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if showAdvancedConfig {
                    VStack(alignment: .leading, spacing: 0) {
                        SIToggleRow(title: "移除所有扩展（PlugIns）",
                                    subtitle: "省 App ID 名额；会同时移除多任务组件",
                                    on: Binding(get: { project.removeExtensions },
                                                set: { v in update { $0.removeExtensions = v } }))
                        SIToggleRow(title: "新插件放在最前",
                                    subtitle: "仅影响之后新导入的插件顺序",
                                    on: Binding(get: { project.newDylibFirst },
                                                set: { v in update { $0.newDylibFirst = v } }))
                        SIToggleRow(title: "签完用 SLtool 证书重签",
                                    subtitle: "备用方案：先按上面证书签，再用 SLtool 账号证书覆盖",
                                    on: Binding(get: { workspace.index.useSLtoolResign },
                                                set: { workspace.setUseSLtoolResign($0) }),
                                    divider: false)
                    }
                }

                if project.useLoadControl {
                    Button { showCrashInfo = true } label: {
                        Label("崩溃自愈与日志说明", systemImage: "doc.text.magnifyingglass")
                            .font(.system(size: 11.5))
                            .foregroundStyle(SIPalette.celadon)
                    }
                    .buttonStyle(.plain)
                }
            }
    }

    // MARK: - 配置磁贴

    private func configTileLabel(title: String, icon: String, active: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(active ? SIPalette.celadon : SIPalette.secondary)
                .frame(width: 20)
            Text(title)
                .font(.system(size: 12, weight: active ? .semibold : .regular))
                .foregroundStyle(SIPalette.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 0)
            if active {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(SIPalette.celadon)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(active ? SIPalette.celadonSoft : SIPalette.fill,
                    in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(active ? SIPalette.celadonLine : Color.clear, lineWidth: 1)
        )
    }

    private func configTile(title: String, icon: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) { action() }
        } label: {
            configTileLabel(title: title, icon: icon, active: active)
        }
        .buttonStyle(.plain)
    }

    private func configTile(title: String, icon: String, value: Bool, set: @escaping (Bool) -> Void) -> some View {
        configTile(title: title, icon: icon, active: value) { set(!value) }
    }

    private func gameModeTile(_ project: SIProject) -> some View {
        Menu {
            ForEach(SIGameMode.allCases) { mode in
                Button {
                    update { $0.gameMode = mode }
                } label: {
                    if mode == project.gameMode {
                        Label(mode.title, systemImage: "checkmark")
                    } else {
                        Text(mode.title)
                    }
                }
            }
        } label: {
            configTileLabel(title: project.gameMode == .keep ? "游戏模式" : "游戏模式 · \(project.gameMode.title)",
                            icon: "gamecontroller",
                            active: project.gameMode != .keep)
        }
        .buttonStyle(.plain)
    }

    private func importEntitlements(_ url: URL) {
        do {
            let count = try workspace.importEntitlements(projectID: projectID, from: url)
            withAnimation { toast = "已导入 Entitlements \(count) 项" }
        } catch {
            withAnimation { signer.errorText = error.localizedDescription }
        }
    }

    private func clearEntitlements() {
        workspace.clearEntitlements(projectID: projectID)
        withAnimation { toast = "已清除自定义 Entitlements" }
    }

    // MARK: - 签名证书卡

    private func signingCard(_ project: SIProject) -> some View {
        SICard(padding: 15) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    SISection(title: "签名证书")
                    Spacer()
                    NavigationLink { SICertificateView() } label: {
                        Text(workspace.index.certificates.isEmpty ? "去导入" : "管理")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(SIPalette.celadon)
                    }
                }

                // 两个 tab：导入的证书 / SLtool 自身证书
                Picker("签名来源", selection: Binding(
                    get: { project.signingSource },
                    set: { v in update { p in
                        p.signingSource = v
                        if v == .sltool { p.configOnlyNoSign = false; p.certificateID = nil }
                    } }
                )) {
                    ForEach(SISigningSource.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)

                if project.signingSource == .imported {
                    // 导入的证书：列表选择，首项「仅修改配置不签名」，其后是证书列表。
                    // 对齐 LCSign：不在证书下方展示描述文件卡片（LC 没有这块），
                    // 描述文件由签名引擎按证书 + 包名自动匹配；缺失/不匹配会在预检弹窗里说明。
                    certList(project)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Image(systemName: "person.badge.key.fill")
                                .font(.system(size: 14))
                                .foregroundStyle(SIPalette.celadon)
                            Text("使用 SLtool 账号证书签名")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(SIPalette.ink)
                        }
                        Text(project.signingSource.detail)
                            .font(.system(size: 10.5))
                            .foregroundStyle(SIPalette.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(11)
                    .background(SIPalette.fill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
            }
        }
    }

    /// 证书选择列表：首项「仅修改配置不签名」，其后是证书库列表。
    /// 对齐 LCSign：必须明确选择一张证书（不再提供「自动选择证书」），
    /// 未选择时由预检提示先选证书；描述文件仍按 Bundle ID 自动匹配或在下方手动切换。
    private func certList(_ project: SIProject) -> some View {
        let hasSelection: Bool = project.certificateID.map { id in
            workspace.index.certificates.contains { $0.id == id }
        } ?? false
        return VStack(alignment: .leading, spacing: 0) {
            signOptionRow(icon: "slider.horizontal.3",
                          title: "仅修改配置（不签名）",
                          subtitle: "只改写配置与装配插件，导出未签名 IPA",
                          selected: project.configOnlyNoSign) {
                update { $0.configOnlyNoSign = true }
            }

            if workspace.index.certificates.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "key.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(SIPalette.tertiary)
                    Text("还没有证书，点右上「管理」导入 .p12")
                        .font(.system(size: 11))
                        .foregroundStyle(SIPalette.secondary)
                }
                .padding(.vertical, 10)
            } else {
                if !project.configOnlyNoSign && !hasSelection {
                    Text("请选择一张签名证书")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(SIPalette.warning)
                        .padding(.top, 8)
                        .padding(.bottom, 2)
                }
                ForEach(workspace.index.certificates) { cert in
                    signOptionRow(icon: "key.fill",
                                  title: cert.teamName.isEmpty ? cert.subject : cert.teamName,
                                  subtitle: "\(cert.subject) · \(cert.isExpired ? "已过期" : "有效至 \(SICertificate.dateText(cert.expiry))")",
                                  selected: !project.configOnlyNoSign && project.certificateID == cert.id) {
                        update { p in p.configOnlyNoSign = false; p.signingSource = .imported; p.certificateID = cert.id }
                    }
                }
            }
        }
        .padding(11)
        .background(SIPalette.fill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    private func signOptionRow(icon: String, title: String, subtitle: String,
                               selected: Bool, onTap: @escaping () -> Void) -> some View {
        Button(action: onTap) {
            HStack(spacing: 10) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 19))
                    .foregroundStyle(selected ? SIPalette.celadon : SIPalette.tertiary)
                ZStack {
                    Circle().fill(SIPalette.card)
                    Image(systemName: icon)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(selected ? SIPalette.celadon : SIPalette.secondary)
                }
                .frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                        .foregroundStyle(SIPalette.ink)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(SIPalette.tertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .bottom) { Rectangle().fill(SIPalette.hairline).frame(height: 0.6) }
    }

    // MARK: - 主二进制信息卡

    private func binaryInfoCard(_ project: SIProject) -> some View {
        SICard(padding: 15) {
            VStack(alignment: .leading, spacing: 4) {
                dependenciesCard(project)

                HStack {
                    SISection(title: "主二进制信息")
                    Spacer()
                    Button { withAnimation { infoExpanded.toggle() } } label: {
                        HStack(spacing: 3) {
                            Text(infoExpanded ? "收起" : "展开")
                            Image(systemName: infoExpanded ? "chevron.up" : "chevron.down")
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(SIPalette.celadon)
                    }
                    .buttonStyle(.plain)
                }

                if infoExpanded {
                    infoRow("原始包名", project.originalBundleID.isEmpty ? "—" : project.originalBundleID, mono: true)
                    infoRow("当前包名", project.effectiveBundleID, mono: true)
                    infoRow("显示名称", project.effectiveName)
                    infoRow("版本", project.version.isEmpty ? "沿用原值" : project.version)
                    infoRow("构建号", project.build.isEmpty ? "沿用原值" : project.build)
                    infoRow("插件", "\(project.dylibs.count) 个（启用 \(project.dylibs.filter { $0.enabled }.count)）")
                    infoRow("加载方式", project.useLoadControl ? "LoadControl" : "经典注入")
                    infoRow("崩溃自愈", project.crashSelfHeal ? "开启" : "关闭")
                    infoRow("签名来源", project.signingSource.title)
                    infoRow("备用重签", workspace.index.useSLtoolResign ? "开启" : "关闭")
                    infoRow("创建时间", Self.dateText(project.createdAt), divider: false)

                    Button {
                        showIPAImport = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "square.and.arrow.down")
                            Text("重新导入 IPA（替换源文件）")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .foregroundStyle(SIPalette.celadon)
                        .background(SIPalette.celadonSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 6)
                }
            }
        }
    }

    /// 主二进制依赖列表（对齐 LCSign）：默认完全折叠，点「展开」才读取并显示。
    private func dependenciesCard(_ project: SIProject) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SISection(title: "主二进制依赖", subtitle: depsLoaded ? "\(dependencies.count)" : nil)
                Spacer()
                Button {
                    withAnimation {
                        depsExpanded.toggle()
                        if depsExpanded && !depsLoaded { loadDependencies(project) }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(depsExpanded ? "收起" : "展开")
                        Image(systemName: depsExpanded ? "chevron.up" : "chevron.down")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SIPalette.celadon)
                }
                .buttonStyle(.plain)
            }

            if depsExpanded {
                if depsLoaded {
                    if dependencies.isEmpty {
                        Text("未读取到动态库依赖（可能无 LC_LOAD_DYLIB 或源文件已丢失）")
                            .font(.system(size: 11))
                            .foregroundStyle(SIPalette.secondary)
                    } else {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(dependencies, id: \.self) { dep in
                                HStack(spacing: 6) {
                                    Image(systemName: "link")
                                        .font(.system(size: 9))
                                        .foregroundStyle(SIPalette.tertiary)
                                    Text(dep)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(SIPalette.ink)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .textSelection(.enabled)
                                }
                            }
                        }
                        .padding(10)
                        .background(SIPalette.fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                } else {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("正在读取依赖…").font(.system(size: 11)).foregroundStyle(SIPalette.secondary)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .padding(.bottom, 10)
        .overlay(alignment: .bottom) { Rectangle().fill(SIPalette.hairline).frame(height: 0.6) }
    }

    private func loadDependencies(_ project: SIProject) {
        Task {
            let list = await workspace.readDependencies(project: project)
            await MainActor.run { dependencies = list; depsLoaded = true }
        }
    }

    private func infoRow(_ title: String, _ value: String, mono: Bool = false, divider: Bool = true) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.system(size: 11.5))
                .foregroundStyle(SIPalette.secondary)
                .frame(width: 66, alignment: .leading)
            Text(value)
                .font(.system(size: 12, design: mono ? .monospaced : .default))
                .foregroundStyle(SIPalette.ink)
                .lineLimit(1)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 7)
        .overlay(alignment: .bottom) {
            if divider { Rectangle().fill(SIPalette.hairline).frame(height: 0.6) }
        }
    }

    // MARK: - 底部操作栏

    private func bottomBar(_ project: SIProject) -> some View {
        let isTipa = project.effectiveExportFormat == .tipa
        let configOnly = project.configOnlyNoSign
        // 对齐 LCSign 底栏：左「项目配置」点击后淡入弹出配置浮层，右主按钮「签名并安装」。
        // 签名完成后过程页先弹「签名完成 / 现在要安装吗？」确认（稍后 / 立即安装），不自动安装；TIPA / 仅改配置只打包。
        let title = isTipa ? "打包 TIPA" : (configOnly ? "仅修改配置（不签名）" : "签名并安装")
        let symbol = isTipa ? "shippingbox" : (configOnly ? "slider.horizontal.3" : "signature")
        return SIBottomBar {
            HStack(spacing: 10) {
                Button {
                    openConfigPanel()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 13, weight: .semibold))
                        Text("项目配置")
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 13)
                    .foregroundStyle(SIPalette.celadonDeep)
                    .background(SIPalette.celadonSoft, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .stroke(SIPalette.celadonLine, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)

                SIPrimaryButton(title: title, systemImage: symbol, loading: signer.running) {
                    startSigning(project)
                }
            }
        }
    }

    /// 点「打包签名」前先做本地预检：缺证书 / 证书过期 / 描述文件缺失或不匹配时
    /// 直接弹出可操作的原因，而不是进入过程页解包、注入后才发现签不了。
    private func startSigning(_ project: SIProject) {
        if let issue = SISigningMatcher.preflightFailure(project: project, index: workspace.index) {
            preflightMessage = issue
            showPreflightAlert = true
            return
        }
        showProcess = true
    }

    private func importProfileFromPicker(_ url: URL) async {
        do {
            let profile = try await workspace.importProfile(from: url)
            withAnimation { toast = "已导入描述文件 \(profile.name)" }
        } catch {
            withAnimation { signer.errorText = error.localizedDescription }
        }
    }

    // MARK: - 编辑 / 详情弹层

    private func openEdit(_ project: SIProject) {
        editName = project.name
        editDisplayName = project.displayName
        editBundleID = project.bundleID
        editVersion = project.version
        editBuild = project.build
        showEdit = true
    }

    private var editSheet: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("编辑应用信息")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(SIPalette.ink)
            Text("留空沿用 IPA 原值。改 Bundle ID 时扩展标识会自动对齐。")
                .font(.system(size: 11))
                .foregroundStyle(SIPalette.secondary)
            editField("项目名", text: $editName, placeholder: "工作区显示名")
            editField("显示名称", text: $editDisplayName, placeholder: "App 名称")
            editField("Bundle ID", text: $editBundleID, placeholder: "留空沿用原包名", mono: true)
            HStack(spacing: 10) {
                editField("版本号", text: $editVersion, placeholder: "原版本")
                editField("构建号", text: $editBuild, placeholder: "原构建号")
            }
            HStack(spacing: 10) {
                Button { showEdit = false } label: {
                    Text("取消").font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity).padding(.vertical, 11)
                        .background(SIPalette.fill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(SIPalette.ink)
                }
                .buttonStyle(.plain)
                Button { applyEdit() } label: {
                    Text("保存").font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity).padding(.vertical, 11)
                        .background(SIPalette.celadon, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .background(SIPalette.card)
        .presentationDetents([.height(500)])
    }

    private func editField(_ title: String, text: Binding<String>, placeholder: String, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 11)).foregroundStyle(SIPalette.secondary)
            TextField(placeholder, text: text)
                .font(.system(size: 13, design: mono ? .monospaced : .default))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 11).padding(.vertical, 9)
                .background(SIPalette.fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private func applyEdit() {
        let oldBundleID = project?.effectiveBundleID ?? ""
        update { p in
            let name = editName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { p.name = name }
            p.displayName = editDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
            p.bundleID = editBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            p.version = editVersion.trimmingCharacters(in: .whitespacesAndNewlines)
            p.build = editBuild.trimmingCharacters(in: .whitespacesAndNewlines)
            // 包名变了，之前手动选的描述文件很可能不再匹配，回到自动匹配避免误用。
            if p.effectiveBundleID != oldBundleID {
                p.profileID = nil
            }
        }
        showEdit = false
        withAnimation { toast = "已保存，重新打包后生效" }
    }

    private var crashInfoSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: "bolt.shield.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(SIPalette.celadon)
                Text("崩溃自愈与日志")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(SIPalette.ink)
            }
            Text("开启 LoadControl 后，loader 会在目标 App 内接管异常：同一个插件 2 分钟内连续崩溃 3 次，会自动把它列为禁用，下次启动跳过（安全模式），避免无限闪退。")
                .font(.system(size: 12))
                .foregroundStyle(SIPalette.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider().background(SIPalette.hairline)
            VStack(alignment: .leading, spacing: 6) {
                Text("崩溃日志位置")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(SIPalette.ink)
                Text("Library/Application Support/SILoader/crash.log")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(SIPalette.celadon)
                    .textSelection(.enabled)
                Text("IPA签名工具与目标 App 相互隔离，读不到对方沙盒里的日志。要查看请用「沙盒APP应用」进到该 App 容器，按上面的路径打开 crash.log。")
                    .font(.system(size: 11))
                    .foregroundStyle(SIPalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(20)
        .background(SIPalette.card)
        .presentationDetents([.medium])
    }

    // MARK: - 提示

    private var toastView: some View {
        Group {
            if let toast {
                SLToast(text: toast, style: .success)
                    .padding(.horizontal, 16).padding(.top, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .task(id: toast) {
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        withAnimation { self.toast = nil }
                    }
            } else if let error = signer.errorText {
                SLToast(text: error, style: .danger)
                    .padding(.horizontal, 16).padding(.top, 6)
                    .task(id: error) {
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        withAnimation { signer.errorText = nil }
                    }
            }
        }
    }

    // MARK: - 动作

    private func pickIcon(_ url: URL) async {
        do {
            try await workspace.replaceIcon(projectID: projectID, from: url)
            withAnimation { toast = "图标已更新" }
        } catch {
            withAnimation { signer.errorText = error.localizedDescription }
        }
    }

    private func replaceSource(_ url: URL) async {
        guard let old = project else { return }
        let name = old.name
        workspace.deleteProject(id: projectID)
        do {
            let new = try await workspace.importIPA(from: url)
            workspace.renameProject(id: new.id, to: name)
            withAnimation { toast = "源 IPA 已替换" }
        } catch {
            withAnimation { signer.errorText = error.localizedDescription }
        }
    }

    /// 把导入的插件并入项目。newDylibFirst 开启时插到最前并重排 order，
    /// 否则追加到末尾（对齐 LCSign「新插件放在最前」）。
    private func mergeDylibs(_ refs: [SIDylibRef], into p: inout SIProject) {
        let fresh = refs.filter { ref in !p.dylibs.contains(where: { $0.fileName == ref.fileName }) }
        if p.newDylibFirst {
            p.dylibs.insert(contentsOf: fresh, at: 0)
        } else {
            p.dylibs.append(contentsOf: fresh)
        }
        for i in p.dylibs.indices { p.dylibs[i].order = i }
    }

    /// 统一入口：按扩展名把 .dylib 与 zip/deb 分流，两个添加按钮都能处理全部支持格式。
    private func importAnyDylibs(_ urls: [URL]) async {
        let dylibs = urls.filter { $0.pathExtension.lowercased() == "dylib" }
        let archives = urls.filter { ["zip", "deb"].contains($0.pathExtension.lowercased()) }
        do {
            var refs: [SIDylibRef] = []
            if !dylibs.isEmpty { refs.append(contentsOf: try await workspace.importDylibs(from: dylibs)) }
            if !archives.isEmpty { refs.append(contentsOf: try await workspace.importDylibsFromArchives(from: archives)) }
            guard !refs.isEmpty else {
                throw SIError.message("请选择 .dylib 或 zip / deb 压缩包")
            }
            update { p in mergeDylibs(refs, into: &p) }
            withAnimation { toast = "已导入 \(refs.count) 个插件" }
        } catch {
            withAnimation { signer.errorText = error.localizedDescription }
        }
    }

    private func update(_ mutate: (inout SIProject) -> Void) {
        workspace.updateProject(mutate, id: projectID)
    }

    private static func dateText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: date)
    }
}
/// 配置浮层底部指向「项目配置」按钮的小三角（LCSign 面板箭头）。
private struct SIConfigPanelArrow: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}
