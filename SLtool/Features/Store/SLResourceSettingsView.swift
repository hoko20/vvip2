import SwiftUI

/// APP 资源设置：分类 Tab 管理 + 默认接口 + 卡片显示项 + 连通性测试。
/// 布局分为「分类 Tab」「默认接口」「测试与恢复」三大块；
/// 编辑页统一使用本地草稿，点「保存」才一次性写回配置，避免逐字触发列表重载。
struct SLResourceSettingsView: View {
    @ObservedObject private var resources = SLResourceStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var showAddTab = false
    @State private var expandingTabID: String?
    @State private var showResetConfirm = false
    @State private var testResult: TestResult?

    private var config: SLResourceConfig { resources.config }
    private var currentTab: SLResourceTab? {
        config.tabs.first { $0.id == config.selectedTabID }
    }

    private struct TestResult {
        let ok: Bool
        let text: String
    }

    var body: some View {
        List {
            tabsSection
            defaultsSection
            toolsSection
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
        .navigationDestination(isPresented: $showAddTab) {
            SLResourceTabEditorView(tab: nil)
        }
        .alert("恢复默认配置？", isPresented: $showResetConfirm) {
            Button("取消", role: .cancel) {}
            Button("恢复", role: .destructive) {
                resources.reset()
                testResult = nil
            }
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

            Button {
                showAddTab = true
            } label: {
                Label("添加分类 / 接口", systemImage: "plus.circle.fill")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(SLTheme.accent)
            }

            ForEach(config.tabs) { tab in
                HStack(spacing: 10) {
                    NavigationLink {
                        SLResourceTabEditorView(tab: tab)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: tab.id == config.selectedTabID ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 15))
                                .foregroundStyle(tab.id == config.selectedTabID ? SLTheme.accent : .tertiary)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(tab.title.isEmpty ? "未命名" : tab.title)
                                    .font(.system(size: 13, weight: tab.id == config.selectedTabID ? .semibold : .regular))
                                    .foregroundStyle(tab.enabled ? Color.primary : .secondary)
                                Text(tabSummary(tab))
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 0)

                    Toggle("", isOn: Binding(
                        get: { tab.enabled },
                        set: { var t = tab; t.enabled = $0; resources.update(tab: t) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if config.tabs.count > 1 {
                        Button(role: .destructive) { resources.remove(tab: tab) } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
        } header: {
            Text("分类 Tab")
        } footer: {
            Text("点分类可编辑名称、分类 ID 与独立接口；勾选圆点表示当前显示，右侧开关控制显隐。")
        }
    }

    private func tabSummary(_ tab: SLResourceTab) -> String {
        var parts: [String] = []
        if !tab.categoryID.isEmpty { parts.append("分类 \(tab.categoryID)") }
        if !tab.listTemplate.isEmpty { parts.append("独立列表接口") }
        else if !tab.baseURL.isEmpty { parts.append("独立站点") }
        return parts.isEmpty ? "继承默认接口" : parts.joined(separator: " · ")
    }

    // MARK: - 默认接口

    private var defaultsSection: some View {
        Section {
            NavigationLink {
                SLResourceEndpointEditorView()
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("默认接口与卡片显示项")
                        .font(.system(size: 13, weight: .medium))
                    Text("站点根、列表/详情模板、排序、令牌、请求头、卡片字段")
                        .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                        .lineLimit(2)
                }
            }
        } header: {
            Text("默认接口（Tab 留空时继承）")
        }
    }

    // MARK: - 测试与恢复

    private var toolsSection: some View {
        Section {
            Button {
                Task { await testCurrentTab() }
            } label: {
                HStack {
                    Label(testing ? "测试中…" : "测试当前 Tab", systemImage: "network")
                        .font(.system(size: 13))
                    Spacer()
                    if let testResult {
                        Text(testResult.text)
                            .font(.system(size: 11))
                            .foregroundStyle(testResult.ok ? SLTheme.accent : SLTheme.danger)
                            .lineLimit(1)
                    }
                }
            }
            .disabled(testing)

            Button("恢复默认配置", role: .destructive) { showResetConfirm = true }
                .font(.system(size: 13))
        } header: {
            Text("测试与恢复")
        } footer: {
            Text("测试会按当前 Tab 接口拉第 1 页，只做连通性与解析校验。")
        }
    }

    @State private var testing = false

    private func testCurrentTab() async {
        testing = true
        testResult = nil
        defer { testing = false }
        let snapshot = config
        let tab = currentTab
        do {
            let page = try await SLResourceService.shared.loadList(page: 1,
                                                                   config: snapshot, tab: tab)
            testResult = TestResult(ok: true, text: "成功 · 本页 \(page.items.count) 条")
        } catch {
            testResult = TestResult(ok: false, text: "失败：\(error.localizedDescription)")
        }
    }
}

// MARK: - 默认接口编辑

private struct SLResourceEndpointEditorView: View {
    @ObservedObject private var resources = SLResourceStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var baseURL: String
    @State private var listTemplate: String
    @State private var detailTemplate: String
    @State private var sort: String
    @State private var token: String
    @State private var headersText: String
    @State private var headersError: String?
    @State private var saveError: String?

    init() {
        let c = SLResourceStore.shared.config
        _baseURL = State(initialValue: c.baseURL)
        _listTemplate = State(initialValue: c.listTemplate)
        _detailTemplate = State(initialValue: c.detailTemplate)
        _sort = State(initialValue: c.sort)
        _token = State(initialValue: c.token)
        _headersText = State(initialValue: SLResourceHeaderText.encode(c.headers))
        _headersError = State(initialValue: nil)
        _saveError = State(initialValue: nil)
    }

    var body: some View {
        List {
            Section {
                field("站点根", text: $baseURL, mono: true)
                field("排序", text: $sort, mono: true)
                field("令牌", text: $token, mono: true)
                templateField("默认列表模板", text: $listTemplate,
                              prompt: "https://...",
                              hint: "占位符：{category}/{id} 分类 · {page} 页码 · {sort} 排序 · {token} 令牌")
                templateField("默认详情模板", text: $detailTemplate,
                              prompt: "留空则不请求详情",
                              hint: "占位符：{id} 条目 ID · {token} 令牌 · {category} 分类")
                headerField
                if let saveError {
                    Text(saveError).font(.system(size: 11)).foregroundStyle(SLTheme.danger)
                }
            } header: {
                Text("接口配置")
            } footer: {
                Text("接口返回结构会自动探测外层壳、分页与常见字段别名，无需严格匹配某一站点。")
            }

            Section("卡片显示项") {
                Toggle("浏览数", isOn: cardBinding(\.showViews))
                Toggle("下载数", isOn: cardBinding(\.showDownloads))
                Toggle("更新时间", isOn: cardBinding(\.showTime))
                Toggle("顶部角标", isOn: cardBinding(\.showNotice))
                Toggle("标记徽章", isOn: cardBinding(\.showMark))
            }
            .font(.system(size: 13))
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .slPageBackground()
        .navigationTitle("默认接口")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("保存") { save() }.fontWeight(.semibold)
            }
        }
        .onChange(of: headersText) { _, newValue in
            headersError = SLResourceHeaderText.validate(newValue)
        }
    }

    private var headerField: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("自定义请求头（JSON）").font(.system(size: 12)).foregroundStyle(.secondary)
            TextField("{}", text: $headersText, axis: .vertical)
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(1...4)
            Text(headersError ?? "值支持 {token}；留空 JSON 对象即可。")
                .font(.system(size: 10))
                .foregroundStyle(headersError == nil ? Color.tertiary : SLTheme.warning)
        }
        .padding(.vertical, 4)
    }

    private func field(_ title: String, text: Binding<String>, mono: Bool) -> some View {
        HStack {
            Text(title).font(.system(size: 12)).foregroundStyle(.secondary)
                .frame(width: 68, alignment: .leading)
            TextField("", text: text)
                .font(.system(size: 12, design: mono ? .monospaced : .default))
        }
    }

    private func templateField(_ title: String, text: Binding<String>, prompt: String, hint: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 12)).foregroundStyle(.secondary)
            TextField(prompt, text: text, axis: .vertical)
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(2...5)
            Text(hint).font(.system(size: 10)).foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
    }

    private func cardBinding(_ keyPath: WritableKeyPath<SLCardFields, Bool>) -> Binding<Bool> {
        Binding(get: { resources.config.cardFields[keyPath: keyPath] },
                set: { resources.config.cardFields[keyPath: keyPath] = $0 })
    }

    private func save() {
        guard headersError == nil else { return }
        guard let headers = SLResourceHeaderText.parse(headersText) else { return }
        var c = resources.config
        c.baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        c.listTemplate = listTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        c.detailTemplate = detailTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        c.sort = sort.trimmingCharacters(in: .whitespacesAndNewlines)
        c.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        c.headers = headers
        guard !c.listTemplate.isEmpty else {
            saveError = "列表模板不能为空"
            return
        }
        saveError = nil
        resources.config = c
        dismiss()
    }
}

// MARK: - 分类 Tab 编辑

private struct SLResourceTabEditorView: View {
    @ObservedObject private var resources = SLResourceStore.shared
    @Environment(\.dismiss) private var dismiss

    let tab: SLResourceTab?

    @State private var title: String
    @State private var categoryID: String
    @State private var sort: String
    @State private var listTemplate: String
    @State private var baseURL: String
    @State private var detailTemplate: String
    @State private var headersText: String
    @State private var headersError: String?
    @State private var saveError: String?
    @State private var titlePaths: String
    @State private var coverPaths: String
    @State private var viewsPaths: String
    @State private var downloadsPaths: String

    init(tab: SLResourceTab?) {
        self.tab = tab
        _title = State(initialValue: tab?.title ?? "")
        _categoryID = State(initialValue: tab?.categoryID ?? "")
        _sort = State(initialValue: tab?.sort ?? "")
        _listTemplate = State(initialValue: tab?.listTemplate ?? "")
        _baseURL = State(initialValue: tab?.baseURL ?? "")
        _detailTemplate = State(initialValue: tab?.detailTemplate ?? "")
        _headersText = State(initialValue: SLResourceHeaderText.encode(tab?.headers ?? [:]))
        _headersError = State(initialValue: nil)
        _saveError = State(initialValue: nil)
        _titlePaths = State(initialValue: (tab?.fieldOverrides.title ?? []).joined(separator: ", "))
        _coverPaths = State(initialValue: (tab?.fieldOverrides.cover ?? []).joined(separator: ", "))
        _viewsPaths = State(initialValue: (tab?.fieldOverrides.views ?? []).joined(separator: ", "))
        _downloadsPaths = State(initialValue: (tab?.fieldOverrides.downloads ?? []).joined(separator: ", "))
    }

    var body: some View {
        List {
            Section {
                TextField("名称（必填）", text: $title)
                    .font(.system(size: 13))
                field("分类 ID", text: $categoryID, width: 76)
                field("排序", text: $sort, width: 76)
                if let saveError {
                    Text(saveError).font(.system(size: 11)).foregroundStyle(SLTheme.danger)
                }
            } header: {
                Text("分类信息")
            } footer: {
                Text("分类 ID 会填进列表模板的 {category}/{id}；留空则使用默认模板的分类值。")
            }

            Section {
                templateField("列表模板", text: $listTemplate, prompt: "留空继承默认")
                field("站点根", text: $baseURL, width: 68, mono: true)
                templateField("详情模板", text: $detailTemplate, prompt: "留空继承默认")
                VStack(alignment: .leading, spacing: 6) {
                    Text("请求头（JSON）").font(.system(size: 12)).foregroundStyle(.secondary)
                    TextField("{}", text: $headersText, axis: .vertical)
                        .font(.system(size: 11, design: .monospaced))
                        .lineLimit(1...4)
                    Text(headersError ?? "留空继承默认请求头；值支持 {token}。")
                        .font(.system(size: 10))
                        .foregroundStyle(headersError == nil ? Color.tertiary : SLTheme.warning)
                }
                .padding(.vertical, 4)
            } header: {
                Text("独立接口（留空继承默认）")
            } footer: {
                Text("填独立列表模板即可接入其它站点；仅改站点根时，封面相对路径会拼到该站点根。")
            }

            Section {
                field("标题", text: $titlePaths, width: 40, mono: true)
                field("封面", text: $coverPaths, width: 40, mono: true)
                field("浏览", text: $viewsPaths, width: 40, mono: true)
                field("下载", text: $downloadsPaths, width: 40, mono: true)
            } header: {
                Text("字段别名覆盖（可选）")
            } footer: {
                Text("逗号分隔，支持点分路径，如 data.icon、info.views；留空自动探测。")
            }

            if let tab {
                Section("排序与删除") {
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
        .navigationTitle(tab == nil ? "添加分类" : "编辑分类")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("保存") { save() }.fontWeight(.semibold)
            }
        }
        .onChange(of: headersText) { _, newValue in
            headersError = SLResourceHeaderText.validate(newValue)
        }
    }

    private func field(_ label: String, text: Binding<String>, width: CGFloat, mono: Bool = false) -> some View {
        HStack {
            Text(label).font(.system(size: 12)).foregroundStyle(.secondary)
                .frame(width: width, alignment: .leading)
            TextField("自动", text: text)
                .font(.system(size: 12, design: mono ? .monospaced : .default))
        }
    }

    private func templateField(_ label: String, text: Binding<String>, prompt: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.system(size: 12)).foregroundStyle(.secondary)
            TextField(prompt, text: text, axis: .vertical)
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(2...5)
        }
        .padding(.vertical, 4)
    }

    private func save() {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else {
            saveError = "请填写分类名称"
            return
        }
        guard headersError == nil, let headers = SLResourceHeaderText.parse(headersText) else { return }
        var saved = tab ?? SLResourceTab(title: cleanTitle)
        saved.title = cleanTitle
        saved.categoryID = categoryID.trimmingCharacters(in: .whitespacesAndNewlines)
        saved.sort = sort.trimmingCharacters(in: .whitespacesAndNewlines)
        saved.listTemplate = listTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        saved.baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        saved.detailTemplate = detailTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        saved.headers = headers
        func split(_ s: String) -> [String] {
            s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        saved.fieldOverrides.title = split(titlePaths)
        saved.fieldOverrides.cover = split(coverPaths)
        saved.fieldOverrides.views = split(viewsPaths)
        saved.fieldOverrides.downloads = split(downloadsPaths)
        if tab == nil {
            resources.addTab(saved)
        } else {
            resources.update(tab: saved)
        }
        dismiss()
    }
}

// MARK: - 请求头 JSON 解析

private enum SLResourceHeaderText {
    static func encode(_ headers: [String: String]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: headers, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    static func validate(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard parse(trimmed) != nil else { return "请求头需要是合法 JSON 对象，且值必须为字符串" }
        return nil
    }

    static func parse(_ text: String) -> [String: String]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [:] }
        guard let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var parsed: [String: String] = [:]
        for (key, value) in obj {
            guard let s = value as? String else { return nil }
            parsed[key] = s
        }
        return parsed
    }
}
