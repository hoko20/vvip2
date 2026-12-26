import SwiftUI

/// APP 资源设置：自定义分类 Tab、接口模板、字段映射与卡片显示项。
struct SLResourceSettingsView: View {
    @ObservedObject private var resources = SLResourceStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var editTarget: TabEditTarget?
    @State private var showResetConfirm = false
    @State private var testResult: String?
    @State private var testing = false
    @State private var headersText = "{}"
    @State private var headersError: String?

    private var config: SLResourceConfig { resources.config }
    private var currentTab: SLResourceTab? {
        config.tabs.first { $0.id == config.selectedTabID }
    }

    var body: some View {
        List {
            tabsSection
            displaySection
            endpointsSection
            testSection
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .slPageBackground()
        .navigationTitle("APP资源设置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("完成") { dismiss() }.fontWeight(.semibold)
            }
        }
        .onAppear { syncHeadersText() }
        .sheet(item: $editTarget) { target in
            SLResourceTabEditView(tab: target.tab) { saved in
                if target.tab == nil {
                    resources.addTab(saved)
                } else {
                    resources.update(tab: saved)
                }
                testResult = nil
            }
            .environmentObject(resources)
        }
        .alert("恢复默认配置？", isPresented: $showResetConfirm) {
            Button("取消", role: .cancel) {}
            Button("恢复", role: .destructive) { resetAll() }
        } message: {
            Text("分类 Tab、接口模板、请求头和字段映射都会恢复到内置默认值。")
        }
    }

    // MARK: - 分类 Tab

    private var tabsSection: some View {
        Section {
            Toggle("显示分类 Tab 栏", isOn: Binding(
                get: { config.showTabs },
                set: { resources.config.showTabs = $0 }
            ))
            .font(.system(size: 13))

            ForEach(config.tabs) { tab in
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(tab.title.isEmpty ? "未命名" : tab.title)
                            .font(.system(size: 13, weight: tab.id == config.selectedTabID ? .semibold : .regular))
                        Text(tab.categoryID.isEmpty ? "默认分类" : "分类 \(tab.categoryID)")
                            .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Toggle("", isOn: Binding(
                        get: { tab.enabled },
                        set: { var t = tab; t.enabled = $0; resources.update(tab: t) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                }
                .contentShape(Rectangle())
                .onTapGesture { editTarget = TabEditTarget(tab: tab) }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if config.tabs.count > 1 {
                        Button(role: .destructive) { resources.remove(tab: tab) } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }

            Button {
                editTarget = TabEditTarget(tab: nil)
            } label: {
                Label("添加分类 Tab", systemImage: "plus.circle")
                    .font(.system(size: 13, weight: .medium))
            }
        } header: {
            Text("分类 Tab（点条目可编辑名称与独立接口）")
        } footer: {
            Text("每个 Tab 可单独设置分类 ID、排序，或留空继承默认接口；填写独立列表模板即可接入其它站点。")
        }
    }

    // MARK: - 显示项

    private var displaySection: some View {
        Section("卡片显示项") {
            Toggle("浏览数", isOn: Binding(get: { config.cardFields.showViews },
                                           set: { resources.config.cardFields.showViews = $0 }))
            Toggle("下载数", isOn: Binding(get: { config.cardFields.showDownloads },
                                           set: { resources.config.cardFields.showDownloads = $0 }))
            Toggle("更新时间", isOn: Binding(get: { config.cardFields.showTime },
                                             set: { resources.config.cardFields.showTime = $0 }))
            Toggle("顶部角标", isOn: Binding(get: { config.cardFields.showNotice },
                                             set: { resources.config.cardFields.showNotice = $0 }))
            Toggle("标记徽章", isOn: Binding(get: { config.cardFields.showMark },
                                             set: { resources.config.cardFields.showMark = $0 }))
        }
        .font(.system(size: 13))
    }

    // MARK: - 默认接口

    private var endpointsSection: some View {
        Section {
            labeledField("站点根", text: Binding(
                get: { config.baseURL },
                set: { resources.config.baseURL = $0 }
            ))
            labeledField("排序", text: Binding(
                get: { config.sort },
                set: { resources.config.sort = $0 }
            ))
            labeledField("令牌", text: Binding(
                get: { config.token },
                set: { resources.config.token = $0 }
            ))

            VStack(alignment: .leading, spacing: 6) {
                Text("默认列表模板").font(.system(size: 12)).foregroundStyle(.secondary)
                TextField("https://...", text: Binding(
                    get: { config.listTemplate },
                    set: { resources.config.listTemplate = $0 }
                ), axis: .vertical)
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(2...5)
                Text("占位符：{category}/{id} 分类 · {page} 页码 · {sort} 排序 · {token} 令牌")
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            .padding(.vertical, 4)

            VStack(alignment: .leading, spacing: 6) {
                Text("默认详情模板").font(.system(size: 12)).foregroundStyle(.secondary)
                TextField("留空则不请求详情", text: Binding(
                    get: { config.detailTemplate },
                    set: { resources.config.detailTemplate = $0 }
                ), axis: .vertical)
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(2...5)
                Text("占位符：{id} 条目 ID · {token} 令牌 · {category} 分类")
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            .padding(.vertical, 4)

            VStack(alignment: .leading, spacing: 6) {
                Text("自定义请求头（JSON）").font(.system(size: 12)).foregroundStyle(.secondary)
                TextField("{}", text: $headersText, axis: .vertical)
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(1...4)
                    .onChange(of: headersText) { _, newValue in applyHeaders(newValue) }
                if let headersError {
                    Text(headersError).font(.system(size: 10)).foregroundStyle(SLTheme.warning)
                } else {
                    Text("值支持 {token}；留空 JSON 对象即可。")
                        .font(.system(size: 10)).foregroundStyle(.tertiary)
                }
            }
            .padding(.vertical, 4)
        } header: {
            Text("默认接口（Tab 留空时继承）")
        } footer: {
            Text("接口返回结构会自动探测外层壳、分页与常见字段别名，无需严格匹配某一站点。")
        }
    }

    private var testSection: some View {
        Section {
            Button {
                Task { await testCurrentTab() }
            } label: {
                HStack {
                    Label(testing ? "测试中…" : "测试当前 Tab",
                          systemImage: "network")
                    Spacer()
                    if let testResult {
                        Text(testResult).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(testing)
            Button("恢复默认配置", role: .destructive) { showResetConfirm = true }
        } footer: {
            Text("测试会按当前 Tab 接口拉第 1 页，只做连通性与解析校验。")
        }
    }

    private func labeledField(_ title: String, text: Binding<String>) -> some View {
        HStack {
            Text(title).font(.system(size: 12)).foregroundStyle(.secondary)
                .frame(width: 68, alignment: .leading)
            TextField("", text: text)
                .font(.system(size: 12, design: .monospaced))
        }
    }

    private func syncHeadersText() {
        if let data = try? JSONSerialization.data(withJSONObject: config.headers, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            headersText = text
        }
        headersError = nil
    }

    private func applyHeaders(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            headersError = headersText.isEmpty ? nil : "请求头需要是合法 JSON 对象"
            return
        }
        var parsed: [String: String] = [:]
        for (key, value) in obj {
            guard let s = value as? String else {
                headersError = "请求头的值必须是字符串"
                return
            }
            parsed[key] = s
        }
        headersError = nil
        resources.config.headers = parsed
    }

    private func resetAll() {
        var c = SLResourceConfig()
        c.selectedTabID = c.tabs.first?.id ?? ""
        resources.config = c
        syncHeadersText()
        testResult = nil
    }

    private func testCurrentTab() async {
        testing = true
        testResult = nil
        defer { testing = false }
        do {
            let page = try await SLResourceService.shared.loadList(page: 1,
                                                                   config: config, tab: currentTab)
            testResult = "成功 · 本页 \(page.items.count) 条"
        } catch {
            testResult = "失败：\(error.localizedDescription)"
        }
    }
}

private struct TabEditTarget: Identifiable {
    let id = UUID()
    let tab: SLResourceTab?
}

/// 新增/编辑单个分类 Tab：可覆盖独立接口与字段别名。
private struct SLResourceTabEditView: View {
    @EnvironmentObject private var resources: SLResourceStore
    @Environment(\.dismiss) private var dismiss

    let tab: SLResourceTab?
    let onSave: (SLResourceTab) -> Void

    @State private var title: String
    @State private var categoryID: String
    @State private var sort: String
    @State private var listTemplate: String
    @State private var baseURL: String
    @State private var detailTemplate: String
    @State private var titlePaths: String
    @State private var coverPaths: String
    @State private var viewsPaths: String
    @State private var downloadsPaths: String

    init(tab: SLResourceTab?, onSave: @escaping (SLResourceTab) -> Void) {
        self.tab = tab
        self.onSave = onSave
        _title = State(initialValue: tab?.title ?? "")
        _categoryID = State(initialValue: tab?.categoryID ?? "")
        _sort = State(initialValue: tab?.sort ?? "")
        _listTemplate = State(initialValue: tab?.listTemplate ?? "")
        _baseURL = State(initialValue: tab?.baseURL ?? "")
        _detailTemplate = State(initialValue: tab?.detailTemplate ?? "")
        _titlePaths = State(initialValue: (tab?.fieldOverrides.title ?? []).joined(separator: ", "))
        _coverPaths = State(initialValue: (tab?.fieldOverrides.cover ?? []).joined(separator: ", "))
        _viewsPaths = State(initialValue: (tab?.fieldOverrides.views ?? []).joined(separator: ", "))
        _downloadsPaths = State(initialValue: (tab?.fieldOverrides.downloads ?? []).joined(separator: ", "))
    }

    var body: some View {
        NavigationStack {
            List {
                Section("分类") {
                    TextField("名称（必填）", text: $title)
                    TextField("分类 ID（对应列表接口 {category}）", text: $categoryID)
                    TextField("排序（留空继承默认）", text: $sort)
                }
                Section("独立接口（留空继承默认）") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("列表模板").font(.system(size: 11)).foregroundStyle(.secondary)
                        TextField("https://...", text: $listTemplate, axis: .vertical)
                            .font(.system(size: 11, design: .monospaced)).lineLimit(2...5)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("站点根地址").font(.system(size: 11)).foregroundStyle(.secondary)
                        TextField("https://...", text: $baseURL)
                            .font(.system(size: 11, design: .monospaced))
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("详情模板").font(.system(size: 11)).foregroundStyle(.secondary)
                        TextField("留空继承默认", text: $detailTemplate, axis: .vertical)
                            .font(.system(size: 11, design: .monospaced)).lineLimit(2...4)
                    }
                }
                Section {
                    field("标题", text: $titlePaths)
                    field("封面", text: $coverPaths)
                    field("浏览", text: $viewsPaths)
                    field("下载", text: $downloadsPaths)
                } header: {
                    Text("字段别名覆盖（可选，逗号分隔，优先于默认）")
                } footer: {
                    Text("支持点分路径，如 data.icon、info.views；留空自动探测。")
                }
                if let tab {
                    Section {
                        HStack {
                            Button("上移") { resources.move(tab: tab, offset: -1) }
                            Button("下移") { resources.move(tab: tab, offset: 1) }
                            Spacer()
                            Button("删除", role: .destructive) {
                                resources.remove(tab: tab)
                                dismiss()
                            }
                            .disabled(resources.config.tabs.count <= 1)
                        }
                        .font(.system(size: 13))
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .slPageBackground()
            .navigationTitle(tab == nil ? "添加分类 Tab" : "编辑分类 Tab")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") { save() }.fontWeight(.semibold)
                }
            }
        }
    }

    private func field(_ title: String, text: Binding<String>) -> some View {
        HStack {
            Text(title).font(.system(size: 12)).foregroundStyle(.secondary)
                .frame(width: 40, alignment: .leading)
            TextField("自动", text: text)
                .font(.system(size: 11, design: .monospaced))
        }
    }

    private func save() {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return }
        var saved = tab ?? SLResourceTab(title: cleanTitle)
        saved.title = cleanTitle
        saved.categoryID = categoryID.trimmingCharacters(in: .whitespacesAndNewlines)
        saved.sort = sort.trimmingCharacters(in: .whitespacesAndNewlines)
        saved.listTemplate = listTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        saved.baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        saved.detailTemplate = detailTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        func split(_ s: String) -> [String] {
            s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        saved.fieldOverrides.title = split(titlePaths)
        saved.fieldOverrides.cover = split(coverPaths)
        saved.fieldOverrides.views = split(viewsPaths)
        saved.fieldOverrides.downloads = split(downloadsPaths)
        onSave(saved)
        dismiss()
    }
}
