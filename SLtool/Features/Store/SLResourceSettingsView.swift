import SwiftUI
import UniformTypeIdentifiers

/// APP 资源设置：以 SLResourceSpec 为中心管理分类接口，
/// 支持 JSON 文件导入 / 粘贴导入 / 导出 / 完整可视化编辑 / 字段探测。
struct SLResourceSettingsView: View {
    @ObservedObject private var resources = SLResourceStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var showImportFile = false
    @State private var showImportPaste = false
    @State private var showExportJSON = false
    @State private var showResetConfirm = false
    @State private var importError: String?
    @State private var testResult: String?
    @State private var testing = false

    var body: some View {
        List {
            specsSection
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
        .fileImporter(isPresented: $showImportFile, allowedContentTypes: [.json]) { result in
            handleFileImport(result)
        }
        .sheet(isPresented: $showImportPaste) {
            SLResourceJSONSheet(mode: .importNew)
        }
        .sheet(isPresented: $showExportJSON) {
            SLResourceJSONSheet(mode: .viewExport)
        }
        .alert("恢复默认配置？", isPresented: $showResetConfirm) {
            Button("取消", role: .cancel) {}
            Button("恢复", role: .destructive) {
                resources.reset()
                testResult = nil
            }
        } message: {
            Text("所有分类接口会恢复到内置默认配置，自定义 JSON 定义将被清除。")
        }
    }

    // MARK: - 接口分类

    private var specsSection: some View {
        Section {
            Toggle("显示分类 Tab 栏", isOn: $resources.showTabs)
                .font(.system(size: 13))

            Button {
                showImportFile = true
            } label: {
                Label("导入 JSON 文件", systemImage: "doc.badge.plus")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(SLTheme.accent)
            }

            Button {
                showImportPaste = true
            } label: {
                Label("粘贴 JSON 导入", systemImage: "clipboard")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(SLTheme.accent)
            }

            if let importError {
                Text(importError).font(.system(size: 11)).foregroundStyle(SLTheme.danger)
            }

            ForEach(resources.specs) { spec in
                HStack(spacing: 10) {
                    NavigationLink {
                        SLResourceSpecEditorView(spec: spec)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: spec.id == resources.selectedSpecID ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 15))
                                .foregroundStyle(spec.id == resources.selectedSpecID ? SLTheme.accent : Color.primary.opacity(0.35))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(spec.name.isEmpty ? "未命名" : spec.name)
                                    .font(.system(size: 13, weight: spec.id == resources.selectedSpecID ? .semibold : .regular))
                                    .foregroundStyle(spec.enabled ? Color.primary : .secondary)
                                Text(spec.summary)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 0)

                    Toggle("", isOn: Binding(
                        get: { spec.enabled },
                        set: { var s = spec; s.enabled = $0; resources.update(spec: s) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if resources.specs.count > 1 {
                        Button(role: .destructive) { resources.remove(spec: spec) } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }

            Button {
                addSpec()
            } label: {
                Label("添加分类", systemImage: "plus.circle.fill")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(SLTheme.accent)
            }
        } header: {
            Text("接口分类")
        } footer: {
            Text("每个分类对应一份独立接口定义，点条目可编辑请求、分页、字段映射；导入 JSON 会新增一个分类。")
        }
    }

    // MARK: - 测试与恢复

    private var toolsSection: some View {
        Section {
            Button { showExportJSON = true } label: {
                Label("导出当前接口 JSON", systemImage: "square.and.arrow.up")
                    .font(.system(size: 13))
            }
            Button {
                Task { await testCurrent() }
            } label: {
                HStack {
                    Label(testing ? "测试中…" : "测试当前接口", systemImage: "network")
                        .font(.system(size: 13))
                    Spacer()
                    if let testResult {
                        Text(testResult).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            .disabled(testing)
            Button("恢复默认配置", role: .destructive) { showResetConfirm = true }
                .font(.system(size: 13))
        } header: {
            Text("导入导出与测试")
        } footer: {
            Text("JSON 定义遵循 SLResourceSpec v1；测试会拉取第 1 页并探测真实字段键，可在编辑页点选映射。")
        }
    }

    private func addSpec() {
        var copy = resources.currentSpec ?? SLResourceSpec.makeDefault()
        copy.id = UUID().uuidString
        copy.name = "新分类"
        resources.addSpec(copy)
    }

    private func handleFileImport(_ result: Result<URL, Error>) {
        importError = nil
        switch result {
        case .failure(let error):
            importError = error.localizedDescription
        case .success(let url):
            guard url.startAccessingSecurityScopedResource() else {
                importError = "无法读取所选文件"
                return
            }
            defer { url.stopAccessingSecurityScopedResource() }
            do {
                let data = try Data(contentsOf: url)
                let imported = try SLResourceSpecImporter.validate(data)
                resources.addSpec(imported)
            } catch {
                importError = error.localizedDescription
            }
        }
    }

    private func testCurrent() async {
        testing = true
        testResult = nil
        defer { testing = false }
        let snapshot = resources.currentSpec ?? SLResourceSpec()
        do {
            let probe = try await SLResourceService.shared.probeList(spec: snapshot)
            testResult = probe.pageInfo
        } catch {
            testResult = "失败：\(error.localizedDescription)"
        }
    }
}
