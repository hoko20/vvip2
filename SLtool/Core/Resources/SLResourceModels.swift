import Foundation

// MARK: - 通用 APP 资源配置（替代原「追剧 APP」单接口配置）
//
// 接口差异全部下沉到配置：默认模板 + 每个分类 Tab 可覆盖独立的列表/详情模板、
// 站点根地址、请求头和字段映射，因此同一套 UI 可兼容不同结构的资源接口。

struct SLResourceConfig: Codable {
    var baseURL: String = "https://gd.hseon.cn"
    var listTemplate: String = "https://gd.hseon.cn/index.php/api/AppSet/categoryArticle?id={category}&page={page}&sortType={sort}"
    var detailTemplate: String = "https://gd.hseon.cn/index.php/api/AppSet/articleDetail?id={id}&token={token}"
    var sort: String = "update"
    var token: String = "d935586a-a70e-436f-9ff4-2a2d89f98add"
    /// 自定义请求头，值支持 {token}
    var headers: [String: String] = [:]
    /// 是否显示顶部分类 Tab 栏
    var showTabs: Bool = true
    /// 卡片上显示哪些附加信息
    var cardFields: SLCardFields = SLCardFields()
    /// 分类 Tab（可自定义增删、显隐、排序；每个 Tab 可覆盖接口）
    var tabs: [SLResourceTab] = [SLResourceTab(title: "追剧", categoryID: "2", isBuiltin: true)]
    var selectedTabID: String = ""

    init() {}

    enum CodingKeys: String, CodingKey {
        case baseURL, listTemplate, detailTemplate, sort, token, headers
        case showTabs, cardFields, tabs, selectedTabID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        baseURL = (try? c.decodeIfPresent(String.self, forKey: .baseURL)) ?? "https://gd.hseon.cn"
        listTemplate = (try? c.decodeIfPresent(String.self, forKey: .listTemplate)) ?? SLResourceConfig().listTemplate
        detailTemplate = (try? c.decodeIfPresent(String.self, forKey: .detailTemplate)) ?? SLResourceConfig().detailTemplate
        sort = (try? c.decodeIfPresent(String.self, forKey: .sort)) ?? "update"
        token = (try? c.decodeIfPresent(String.self, forKey: .token)) ?? ""
        headers = (try? c.decodeIfPresent([String: String].self, forKey: .headers)) ?? [:]
        showTabs = (try? c.decodeIfPresent(Bool.self, forKey: .showTabs)) ?? true
        cardFields = (try? c.decodeIfPresent(SLCardFields.self, forKey: .cardFields)) ?? SLCardFields()
        tabs = (try? c.decodeIfPresent([SLResourceTab].self, forKey: .tabs)) ?? [SLResourceTab(title: "默认", isBuiltin: true)]
        selectedTabID = (try? c.decodeIfPresent(String.self, forKey: .selectedTabID)) ?? ""
    }
}

struct SLCardFields: Codable {
    var showViews = true
    var showDownloads = true
    var showTime = true
    var showNotice = true
    var showMark = true
}

/// 单个分类 Tab；留空的覆盖项继承全局配置，因此一个 Tab 可以完全指向另一个接口/站点。
struct SLResourceTab: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var categoryID: String
    var sort: String = ""
    var listTemplate: String = ""
    var baseURL: String = ""
    var detailTemplate: String = ""
    var headers: [String: String] = [:]
    var fieldOverrides: SLFieldMap = SLFieldMap()
    var enabled: Bool = true
    var isBuiltin: Bool = false

    init(id: String = UUID().uuidString,
         title: String,
         categoryID: String = "",
         sort: String = "",
         listTemplate: String = "",
         baseURL: String = "",
         detailTemplate: String = "",
         headers: [String: String] = [:],
         fieldOverrides: SLFieldMap = SLFieldMap(),
         enabled: Bool = true,
         isBuiltin: Bool = false) {
        self.id = id
        self.title = title
        self.categoryID = categoryID
        self.sort = sort
        self.listTemplate = listTemplate
        self.baseURL = baseURL
        self.detailTemplate = detailTemplate
        self.headers = headers
        self.fieldOverrides = fieldOverrides
        self.enabled = enabled
        self.isBuiltin = isBuiltin
    }
}

/// 字段别名覆盖表；每一项是候选路径数组（支持点分路径），为空则走内置默认别名。
struct SLFieldMap: Codable, Hashable {
    var id: [String] = []
    var title: [String] = []
    var cover: [String] = []
    var subtitle: [String] = []
    var mark: [String] = []
    var createdAt: [String] = []
    var updatedAt: [String] = []
    var views: [String] = []
    var downloads: [String] = []
    var content: [String] = []
    var links: [String] = []
    var images: [String] = []
    var files: [String] = []
}

/// 统一列表项模型，与具体接口字段解耦。
struct SLResourceItem: Identifiable, Equatable {
    let sourceKey: String
    let id: String
    let title: String
    let cover: String
    let subtitle: String
    let mark: String
    let createdAt: String
    let updatedAt: String
    let views: Int
    let downloads: Int

    static func == (lhs: SLResourceItem, rhs: SLResourceItem) -> Bool {
        lhs.sourceKey == rhs.sourceKey && lhs.id == rhs.id
    }
}

struct SLResourceLink: Identifiable, Hashable {
    let key: String
    let value: String
    var id: String { "\(key)|\(value)" }
}

struct SLResourceDetail {
    let id: String
    let title: String
    let cover: String
    let subtitle: String
    let content: String
    let mark: String
    let createdAt: String
    let updatedAt: String
    let views: Int
    let downloads: Int
    let links: [SLResourceLink]
    let images: [String]
    let files: [String]
}

struct SLResourcePage {
    let items: [SLResourceItem]
    let currentPage: Int
    let lastPage: Int
    let total: Int
    let hasMore: Bool
}
