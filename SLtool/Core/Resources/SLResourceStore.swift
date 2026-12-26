import Foundation

/// APP 资源配置仓库：分类 Tab 增删改排序 + 旧「追剧 APP」配置一次性迁移。
final class SLResourceStore: ObservableObject {
    static let shared = SLResourceStore()
    private static let storeName = "sl-resource-config"

    @Published var config: SLResourceConfig {
        didSet { persist() }
    }

    private init() {
        var loaded = Store.shared.read(SLResourceConfig.self, from: Self.storeName) ?? SLResourceConfig()
        if loaded.tabs.isEmpty {
            loaded.tabs = [SLResourceTab(title: "默认", isBuiltin: true)]
        }
        if !loaded.tabs.contains(where: { $0.id == loaded.selectedTabID }) {
            loaded.selectedTabID = loaded.tabs.first?.id ?? ""
        }
        config = loaded
    }

    private func persist() {
        Store.shared.write(config, to: Self.storeName)
    }

    /// 一次性迁移旧「追剧 APP」配置；已写过新配置则不覆盖用户自定义。
    func migrateIfNeeded(from settings: StoreSettings) {
        guard Store.shared.read(SLResourceConfig.self, from: Self.storeName) == nil else { return }
        var c = SLResourceConfig()
        c.baseURL = settings.dramaBaseURL
        // 老列表模板的 {id} 是分类 ID；新模板用 {category}，展开时二者都会填分类值
        c.listTemplate = settings.dramaListTemplate
        c.detailTemplate = settings.dramaDetailTemplate
        c.sort = settings.dramaSort
        c.token = settings.dramaToken
        c.tabs = [SLResourceTab(title: "追剧", categoryID: settings.dramaCategoryID,
                                sort: settings.dramaSort, isBuiltin: true)]
        c.selectedTabID = c.tabs[0].id
        config = c
    }

    func select(tab: SLResourceTab) {
        guard config.selectedTabID != tab.id else { return }
        config.selectedTabID = tab.id
    }

    func addTab(_ tab: SLResourceTab) {
        config.tabs.append(tab)
        config.selectedTabID = tab.id
    }

    func update(tab: SLResourceTab) {
        guard let i = config.tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        config.tabs[i] = tab
    }

    func remove(tab: SLResourceTab) {
        guard config.tabs.count > 1 else { return }
        config.tabs.removeAll { $0.id == tab.id }
        if config.selectedTabID == tab.id { config.selectedTabID = config.tabs.first?.id ?? "" }
    }

    func move(tab: SLResourceTab, offset: Int) {
        guard let i = config.tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        let target = i + offset
        guard config.tabs.indices.contains(target) else { return }
        config.tabs.swapAt(i, target)
    }
}
