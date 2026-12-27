import SwiftUI
import UIKit

/// 单个 SLResourceSpec 的完整可视化编辑：请求、变量、分页、详情、解析路径、字段映射、媒体与显示。
/// 编辑用本地草稿，点「保存」一次性写回，避免逐字触发列表重载。
struct SLResourceSpecEditorView: View {
    @ObservedObject private var resources = SLResourceStore.shared
    @Environment(\.dismiss) private var dismiss

    let spec: SLResourceSpec

    @State private var draft: SLResourceSpec
    @State private var variableRows: [(key: String, value: String)]
    @State private var newVarKey = ""
    @State private var newVarValue = ""
    @State private var headersText: String
    @State private var detailHeadersText: String
    @State private var headersError: String?
    @State private var detailHeadersError: String?
    @State private var saveError: String?
    @State private var probe: SLResourceProbe?
    @State private var probing = false
    @State private var probeKeyTarget: ProbeKeyTarget?
    @State private var showExport = false

    private struct ProbeKeyTarget: Identifiable {
        let id = UUID()
        let key: String
    }

    init(spec: SLResourceSpec) {
        self.spec = spec
        _draft = State(initialValue: spec)
        _variableRows = State(initialValue: spec.variables.keys.sorted().map { ($0, spec.variables[$0] ?? "") })
        _headersText = State(initialValue: Self.encodeHeaders(spec.list.headers))
        _detailHeadersText = State(initialValue: Self.encodeHeaders(spec.detail.headers))
        _headersError = State(initialValue: nil)
        _detailHeadersError = State(initialValue: nil)
        _saveError = State(initialValue: nil)
    }

    var body: some View {
        List {
            Section("基本信息") {
                TextField("分类名称（必填）", text: $draft.name)
                    .font(.system(size: 13))
                Toggle("启用此分类", isOn: $draft.enabled)
                    .font(.system(size: 13))
                if let saveError {
                    Text(saveError).font(.system(size: 11)).foregroundStyle(SLTheme.danger)
                }
            }

            Section {
                Picker("方法", selection: $draft.list.method) {
                    Text("GET").tag("GET")
                    Text("POST").tag("POST")
                    Text("PUT").tag("PUT")
                }
                .pickerStyle(.segmented)
                VStack(alignment: .leading, spacing: 6) {
                    Text("列表地址").font(.system(size: 12)).foregroundStyle(.secondary)
                    TextField("https://...", text: $draft.list.url, axis: .vertical)
                        .font(.system(size: 11, design: .monospaced)).lineLimit(2...5)
                    Text("占位符：{category} {id} {page} {sort} {token} {query} + 自定义变量")
                        .font(.system(size: 10)).foregroundStyle(.tertiary)
                }
                .padding(.vertical, 4)
                VStack(alignment: .leading, spacing: 6) {
                    Text("请求头（JSON）").font(.system(size: 12)).foregroundStyle(.secondary)
                    TextField("{}", text: $headersText, axis: .vertical)
                        .font(.system(size: 11, design: .monospaced)).lineLimit(1...4)
                    Text(headersError ?? "值支持占位符；留空 JSON 对象即可。")
                        .font(.system(size: 10))
                        .foregroundStyle(headersError == nil ? Color.secondary.opacity(0.7) : SLTheme.warning)
                }
                .padding(.vertical, 4)
                VStack(alignment: .leading, spacing: 6) {
                    Text("请求体（POST / PUT，可选）").font(.system(size: 12)).foregroundStyle(.secondary)
                    TextField("留空则不发送", text: $draft.list.body, axis: .vertical)
                        .font(.system(size: 11, design: .monospaced)).lineLimit(1...5)
                    Text("支持 JSON 或 form 格式，值支持占位符。")
                        .font(.system(size: 10)).foregroundStyle(.tertiary)
                }
                .padding(.vertical, 4)
            } header: {
                Text("列表请求")
            }

            Section {
                ForEach(variableRows.indices, id: \.self) { i in
                    HStack(spacing: 8) {
                        TextField("键", text: Binding(
                            get: { variableRows[i].key },
                            set: { variableRows[i].key = $0 }
                        ))
                        .font(.system(size: 12, design: .monospaced))
                        TextField("值", text: Binding(
                            get: { variableRows[i].value },
                            set: { variableRows[i].value = $0 }
                        ))
                        .font(.system(size: 12, design: .monospaced))
                        Button { variableRows.remove(at: i) } label: {
                            Image(systemName: "minus.circle").foregroundStyle(SLTheme.danger)
                        }
                        .buttonStyle(.plain)
                    }
                }
                HStack(spacing: 8) {
                    TextField("新键", text: $newVarKey)
                        .font(.system(size: 12, design: .monospaced))
                    TextField("值", text: $newVarValue)
                        .font(.system(size: 12, design: .monospaced))
                    Button {
                        let k = newVarKey.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !k.isEmpty else { return }
                        variableRows.append((k, newVarValue))
                        newVarKey = ""
                        newVarValue = ""
                    } label: {
                        Image(systemName: "plus.circle").foregroundStyle(SLTheme.accent)
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("变量占位符")
            } footer: {
                Text("这里的值会填进 URL / 请求头 / 请求体里的 {键名}；category、sort、token 等通常在这里设置。")
            }

            Section {
                Picker("分页模式", selection: $draft.list.pagination.mode) {
                    Text("页码").tag("page")
                    Text("偏移").tag("offset")
                    Text("单页").tag("none")
                }
                .pickerStyle(.segmented)
                field("页参数名", text: $draft.list.pagination.pageParam)
                field("起始页", text: Binding(
                    get: { String(draft.list.pagination.pageStart) },
                    set: { draft.list.pagination.pageStart = Int($0) ?? 1 }
                ))
                field("每页参数", text: $draft.list.pagination.pageSizeParam)
                field("每页数量", text: Binding(
                    get: { String(draft.list.pagination.pageSize) },
                    set: { draft.list.pagination.pageSize = Int($0) ?? 20 }
                ))
                field("当前页路径", text: $draft.list.pagination.pagePath)
                field("末页路径", text: $draft.list.pagination.lastPagePath)
                field("总数路径", text: $draft.list.pagination.totalPath)
                field("更多标志路径", text: $draft.list.pagination.hasMorePath)
            } header: {
                Text("分页")
            } footer: {
                Text("页参数名留空表示地址里已含 {page}；响应路径留空则自动探测常见字段。")
            }

            Section {
                Toggle("启用详情请求", isOn: $draft.detail.enabled)
                    .font(.system(size: 13))
                if draft.detail.enabled {
                    Picker("方法", selection: $draft.detail.method) {
                        Text("GET").tag("GET")
                        Text("POST").tag("POST")
                    }
                    .pickerStyle(.segmented)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("详情地址").font(.system(size: 12)).foregroundStyle(.secondary)
                        TextField("留空则用列表信息", text: $draft.detail.url, axis: .vertical)
                            .font(.system(size: 11, design: .monospaced)).lineLimit(2...4)
                        Text("占位符：{id} 条目 ID · {token} 令牌 · {category} 分类")
                            .font(.system(size: 10)).foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 4)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("请求头（JSON）").font(.system(size: 12)).foregroundStyle(.secondary)
                        TextField("{}", text: $detailHeadersText, axis: .vertical)
                            .font(.system(size: 11, design: .monospaced)).lineLimit(1...4)
                        Text(detailHeadersError ?? "留空继承列表请求头。")
                            .font(.system(size: 10))
                            .foregroundStyle(detailHeadersError == nil ? Color.secondary.opacity(0.7) : SLTheme.warning)
                    }
                    .padding(.vertical, 4)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("请求体（可选）").font(.system(size: 12)).foregroundStyle(.secondary)
                        TextField("留空则不发送", text: $draft.detail.body, axis: .vertical)
                            .font(.system(size: 11, design: .monospaced)).lineLimit(1...4)
                    }
                    .padding(.vertical, 4)
                }
            } header: {
                Text("详情请求")
            }

            Section {
                csvField("列表根路径", text: $draft.parse.rootPaths)
                csvField("详情根路径", text: $draft.parse.detailRootPaths)
                csvField("状态码字段", text: $draft.parse.status.paths)
                csvField("成功状态值", text: $draft.parse.status.success)
            } header: {
                Text("解析路径")
            } footer: {
                Text("按顺序尝试点分路径，命中即停；留空自动探测。状态码检查留空则跳过。")
            }

            Section {
                ForEach(SLFieldMap.editableFields) { entry in
                    field(entry.label, text: pathsBinding(for: entry.key), width: 92, mono: true)
                }
            } header: {
                Text("字段映射（逗号分隔候选路径）")
            } footer: {
                Text("支持点分路径与数组下标，如 artwork.url、stats.install_count、gallery.0.url；留空走内置别名。")
            }

            Section {
                field("媒体根地址", text: $draft.media.baseURL, width: 84, mono: true)
                Picker("相对路径拼接", selection: $draft.media.join) {
                    Text("补斜杠").tag("slash")
                    Text("直接拼接").tag("none")
                }
                .pickerStyle(.segmented)
                Toggle("浏览数", isOn: $draft.display.showViews)
                Toggle("下载数", isOn: $draft.display.showDownloads)
                Toggle("更新时间", isOn: $draft.display.showTime)
                Toggle("顶部角标", isOn: $draft.display.showNotice)
                Toggle("标记徽章", isOn: $draft.display.showMark)
            } header: {
                Text("媒体与卡片显示")
            }
            .font(.system(size: 13))

            Section {
                Button {
                    Task { await testDraft() }
                } label: {
                    HStack {
                        Label(probing ? "测试中…" : "测试并探测字段", systemImage: "network")
                        Spacer()
                        if let probe {
                            Text(probe.pageInfo).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                .disabled(probing)

                if let probe {
                    if !probe.topLevelKeys.isEmpty {
                        Text("响应顶层键：" + probe.topLevelKeys.joined(separator: " · "))
                            .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                            .textSelection(.enabled)
                    }
                    if !probe.rowKeys.isEmpty {
                        Text("条目字段（点一个键选择映射目标）：").font(.system(size: 11)).foregroundStyle(.secondary)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(probe.rowKeys, id: \.self) { key in
                                    Button { probeKeyTarget = ProbeKeyTarget(key: key) } label: {
                                        Text(key).font(.system(size: 10.5, design: .monospaced))
                                            .padding(.horizontal, 8).padding(.vertical, 5)
                                            .background(SLTheme.card, in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(SLTheme.accent)
                                }
                            }
                        }
                    }
                }

                Button("查看 / 导出 JSON") { showExport = true }
                    .font(.system(size: 13))

                HStack {
                    Button("上移") { resources.move(spec: spec, offset: -1) }
                    Button("下移") { resources.move(spec: spec, offset: 1) }
                    Spacer()
                    Button("删除", role: .destructive) {
                        resources.remove(spec: spec)
                        dismiss()
                    }
                    .disabled(resources.specs.count <= 1)
                }
                .font(.system(size: 13))
            } header: {
                Text("测试与操作")
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .slPageBackground()
        .navigationTitle("编辑接口")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("保存") { save() }.fontWeight(.semibold)
            }
        }
        .onChange(of: headersText) { _, newValue in headersError = Self.validateHeaders(newValue) }
        .onChange(of: detailHeadersText) { _, newValue in detailHeadersError = Self.validateHeaders(newValue) }
        .sheet(item: $probeKeyTarget) { target in
            NavigationStack {
                List {
                    Section {
                        Button("作为列表根路径") {
                            if !draft.parse.rootPaths.contains(target.key) {
                                draft.parse.rootPaths.append(target.key)
                            }
                            probeKeyTarget = nil
                        }
                        .font(.system(size: 13))
                    } header: {
                        Text("键：\(target.key)")
                    }
                    Section("映射到字段（优先于默认别名）") {
                        ForEach(SLFieldMap.editableFields) { entry in
                            Button(entry.label) {
                                draft.parse.fields.append(target.key, for: entry.key)
                                probeKeyTarget = nil
                            }
                            .font(.system(size: 13))
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                .slPageBackground()
                .navigationTitle("选择映射目标")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("完成") { probeKeyTarget = nil }
                    }
                }
            }
        }
        .sheet(isPresented: $showExport) {
            SLResourceJSONSheet(spec: currentDraftSpec())
        }
    }

    private func currentDraftSpec() -> SLResourceSpec {
        var s = draft
        s.variables = Dictionary(uniqueKeysWithValues: variableRows
            .map { ($0.key.trimmingCharacters(in: .whitespacesAndNewlines), $0.value) }
            .filter { !$0.0.isEmpty })
        s.list.headers = Self.parseHeaders(headersText) ?? [:]
        s.detail.headers = Self.parseHeaders(detailHeadersText) ?? [:]
        return s
    }

    private func field(_ label: String, text: Binding<String>, width: CGFloat = 84, mono: Bool = false) -> some View {
        HStack {
            Text(label).font(.system(size: 12)).foregroundStyle(.secondary)
                .frame(width: width, alignment: .leading)
            TextField("自动", text: text)
                .font(.system(size: 12, design: mono ? .monospaced : .default))
        }
    }

    private func csvField(_ label: String, text: Binding<[String]>) -> some View {
        field(label, text: Binding(
            get: { text.wrappedValue.joined(separator: ", ") },
            set: { value in
                text.wrappedValue = value.split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            }
        ), width: 84, mono: true)
    }

    private func pathsBinding(for key: String) -> Binding<String> {
        Binding(
            get: { draft.parse.fields.paths(for: key).joined(separator: ", ") },
            set: { value in
                let paths = value.split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                switch key {
                case "id": draft.parse.fields.id = paths
                case "title": draft.parse.fields.title = paths
                case "cover": draft.parse.fields.cover = paths
                case "subtitle": draft.parse.fields.subtitle = paths
                case "mark": draft.parse.fields.mark = paths
                case "createdAt": draft.parse.fields.createdAt = paths
                case "updatedAt": draft.parse.fields.updatedAt = paths
                case "views": draft.parse.fields.views = paths
                case "downloads": draft.parse.fields.downloads = paths
                case "content": draft.parse.fields.content = paths
                case "links": draft.parse.fields.links = paths
                case "images": draft.parse.fields.images = paths
                case "files": draft.parse.fields.files = paths
                default: break
                }
            }
        )
    }

    private static func encodeHeaders(_ headers: [String: String]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: headers, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    private static func parseHeaders(_ text: String) -> [String: String]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [:] }
        guard let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var out: [String: String] = [:]
        for (k, v) in obj {
            guard let s = v as? String else { return nil }
            out[k] = s
        }
        return out
    }

    private static func validateHeaders(_ text: String) -> String? {
        parseHeaders(text) == nil ? "请求头需要是合法 JSON 对象，且值必须为字符串" : nil
    }

    private func save() {
        guard headersError == nil, detailHeadersError == nil else {
            saveError = "请先修正请求头 JSON"
            return
        }
        var s = currentDraftSpec()
        s.name = s.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.name.isEmpty else {
            saveError = "请填写分类名称"
            return
        }
        guard !s.list.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            saveError = "请填写列表地址"
            return
        }
        saveError = nil
        resources.update(spec: s)
        dismiss()
    }

    private func testDraft() async {
        probing = true
        probe = nil
        defer { probing = false }
        let snapshot = currentDraftSpec()
        do {
            probe = try await SLResourceService.shared.probeList(spec: snapshot)
        } catch {
            probe = SLResourceProbe(topLevelKeys: [], rowKeys: [], rowCount: 0,
                                    pageInfo: "失败：\(error.localizedDescription)")
        }
    }
}

/// JSON 查看 / 导入 / 导出通用 sheet。
struct SLResourceJSONSheet: View {
    enum Mode {
        case viewExport
        case importNew
        case replace(SLResourceSpec)

        var title: String {
            switch self {
            case .viewExport: return "接口 JSON"
            case .importNew: return "导入 JSON 接口"
            case .replace: return "直接编辑 JSON"
            }
        }
        var isReadOnly: Bool {
            if case .viewExport = self { return true }
            return false
        }
    }

    let mode: Mode
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var resources = SLResourceStore.shared
    @State private var text: String
    @State private var errorText: String?
    @State private var showShare = false

    init(mode: Mode) {
        self.mode = mode
        var initial = ""
        switch mode {
        case .viewExport:
            if let spec = SLResourceStore.shared.currentSpec,
               let data = try? SLResourceSpecImporter.export(spec) {
                initial = String(data: data, encoding: .utf8) ?? ""
            }
        case .replace(let spec):
            if let data = try? SLResourceSpecImporter.export(spec) {
                initial = String(data: data, encoding: .utf8) ?? ""
            }
        case .importNew:
            initial = ""
        }
        _text = State(initialValue: initial)
        _errorText = State(initialValue: nil)
    }

    init(spec: SLResourceSpec) {
        self.mode = .viewExport
        let data = (try? SLResourceSpecImporter.export(spec)) ?? Data()
        _text = State(initialValue: String(data: data, encoding: .utf8) ?? "")
        _errorText = State(initialValue: nil)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let errorText {
                    Text(errorText)
                        .font(.system(size: 12)).foregroundStyle(SLTheme.danger)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.vertical, 8)
                        .background(SLTheme.danger.opacity(0.08))
                }
                TextEditor(text: $text)
                    .font(.system(size: 11, design: .monospaced))
                    .padding(8)
                    .disabled(mode.isReadOnly)
            }
            .navigationTitle(mode.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if mode.isReadOnly {
                        Button { showShare = true } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                    } else {
                        Button("应用") { apply() }.fontWeight(.semibold)
                    }
                }
            }
            .sheet(isPresented: $showShare) {
                SLActivityShareView(text: text)
            }
        }
    }

    private func apply() {
        guard let data = text.data(using: .utf8) else {
            errorText = "文本编码无效"
            return
        }
        do {
            let imported = try SLResourceSpecImporter.validate(data)
            switch mode {
            case .importNew:
                resources.addSpec(imported)
            case .replace(let original):
                var updated = imported
                updated.id = original.id
                resources.update(spec: updated)
            case .viewExport:
                break
            }
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}

struct SLActivityShareView: UIViewControllerRepresentable {
    let text: String

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [text], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
