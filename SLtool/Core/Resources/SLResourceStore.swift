import Foundation

/// APP 资源仓库：以 SLResourceSpec 列表为主数据，兼容旧「追剧 APP」配置一次性迁移。
final class SLResourceStore: ObservableObject {
    static let shared = SLResourceStore()
    private static let storeName = "sl-resource-specs"
    private static let legacyName = "sl-resource-config"

    private struct State: Codable {
        var specs: [SLResourceSpec] = []
        var selectedSpecID: String = ""
        var showTabs: Bool = true
    }

    @Published var specs: [SLResourceSpec] {
        didSet { revision += 1; persist() }
    }
    @Published var selectedSpecID: String {
        didSet { revision += 1; persist() }
    }
    /// 仅控制 Tab 栏显示，不递增 revision：开关 Tab 栏不应触发列表重新请求。
    @Published var showTabs: Bool = true {
        didSet { persist() }
    }
    /// 配置版本号；列表页以它作为 .task(id:)，任何配置修改都只触发一次重新加载。
    @Published private(set) var revision = 0

    private init() {
        let saved = Store.shared.read(State.self, from: Self.storeName)
        if let saved, !saved.specs.isEmpty {
            specs = saved.specs
            selectedSpecID = saved.selectedSpecID
            showTabs = saved.showTabs
        } else if let legacy = Store.shared.read(SLResourceConfig.self, from: Self.legacyName) {
            let migrated = SLResourceSpecImporter.migrate(config: legacy)
            let resolvedSpecs = migrated.isEmpty ? [SLResourceSpec.makeDefault()] : migrated
            specs = resolvedSpecs
            selectedSpecID = resolvedSpecs.first?.id ?? ""
            showTabs = legacy.showTabs
        } else {
            let def = SLResourceSpec.makeDefault()
            specs = [def]
            selectedSpecID = def.id
        }
        if !specs.contains(where: { $0.id == selectedSpecID }) {
            selectedSpecID = specs.first?.id ?? ""
        }
    }

    private func persist() {
        Store.shared.write(State(specs: specs, selectedSpecID: selectedSpecID, showTabs: showTabs), to: Self.storeName)
    }

    var currentSpec: SLResourceSpec? {
        specs.first { $0.id == selectedSpecID }
    }

    var visibleSpecs: [SLResourceSpec] {
        specs.filter(\.enabled)
    }

    /// 一次性迁移旧「追剧 APP」配置；已有新配置则不覆盖用户自定义。
    func migrateIfNeeded(from settings: StoreSettings) {
        guard Store.shared.read(State.self, from: Self.storeName) == nil,
              Store.shared.read(SLResourceConfig.self, from: Self.legacyName) == nil else { return }
        var c = SLResourceConfig()
        c.baseURL = settings.dramaBaseURL
        c.listTemplate = settings.dramaListTemplate.isEmpty ? SLResourceConfig().listTemplate : settings.dramaListTemplate
        c.detailTemplate = settings.dramaDetailTemplate
        c.sort = settings.dramaSort
        c.token = settings.dramaToken
        c.tabs = [SLResourceTab(title: "追剧", categoryID: settings.dramaCategoryID,
                                sort: settings.dramaSort, isBuiltin: true)]
        c.selectedTabID = c.tabs[0].id
        let migrated = SLResourceSpecImporter.migrate(config: c)
        specs = migrated.isEmpty ? [SLResourceSpec.makeDefault()] : migrated
        selectedSpecID = specs.first?.id ?? ""
    }

    func select(spec: SLResourceSpec) {
        guard spec.enabled, selectedSpecID != spec.id else { return }
        selectedSpecID = spec.id
    }

    func addSpec(_ spec: SLResourceSpec) {
        var added = spec
        added.enabled = true
        if added.id.isEmpty || specs.contains(where: { $0.id == added.id }) {
            added.id = UUID().uuidString
        }
        specs.append(added)
        selectedSpecID = added.id
    }

    func update(spec: SLResourceSpec) {
        guard let i = specs.firstIndex(where: { $0.id == spec.id }) else { return }
        specs[i] = spec
        normalizeSelection()
    }

    func remove(spec: SLResourceSpec) {
        guard specs.count > 1 else { return }
        specs.removeAll { $0.id == spec.id }
        normalizeSelection()
    }

    /// 保证 selectedSpecID 始终指向有效分类，优先选中启用项；全部禁用时退回首项，避免空 Spec 发请求。
    private func normalizeSelection() {
        guard !specs.contains(where: { $0.id == selectedSpecID && $0.enabled }) else { return }
        if let enabled = specs.first(where: \.enabled) {
            selectedSpecID = enabled.id
        } else if let first = specs.first {
            selectedSpecID = first.id
        } else {
            selectedSpecID = ""
        }
    }

    func move(spec: SLResourceSpec, offset: Int) {
        guard let i = specs.firstIndex(where: { $0.id == spec.id }) else { return }
        let target = i + offset
        guard specs.indices.contains(target) else { return }
        specs.swapAt(i, target)
    }

    func reset() {
        let def = SLResourceSpec.makeDefault()
        specs = [def]
        selectedSpecID = def.id
    }
}
