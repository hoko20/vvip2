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

struct SLCardFields: Codable, Hashable {
    var showViews = true
    var showDownloads = true
    var showTime = true
    var showNotice = true
    var showMark = true

    enum CodingKeys: String, CodingKey {
        case showViews, showDownloads, showTime, showNotice, showMark
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        showViews = c.slDecode(Bool.self, forKey: .showViews, default: true)
        showDownloads = c.slDecode(Bool.self, forKey: .showDownloads, default: true)
        showTime = c.slDecode(Bool.self, forKey: .showTime, default: true)
        showNotice = c.slDecode(Bool.self, forKey: .showNotice, default: true)
        showMark = c.slDecode(Bool.self, forKey: .showMark, default: true)
    }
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

    enum CodingKeys: String, CodingKey {
        case id, title, cover, subtitle, mark, createdAt, updatedAt, views, downloads
        case content, links, images, files
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.slDecode([String].self, forKey: .id, default: [])
        title = c.slDecode([String].self, forKey: .title, default: [])
        cover = c.slDecode([String].self, forKey: .cover, default: [])
        subtitle = c.slDecode([String].self, forKey: .subtitle, default: [])
        mark = c.slDecode([String].self, forKey: .mark, default: [])
        createdAt = c.slDecode([String].self, forKey: .createdAt, default: [])
        updatedAt = c.slDecode([String].self, forKey: .updatedAt, default: [])
        views = c.slDecode([String].self, forKey: .views, default: [])
        downloads = c.slDecode([String].self, forKey: .downloads, default: [])
        content = c.slDecode([String].self, forKey: .content, default: [])
        links = c.slDecode([String].self, forKey: .links, default: [])
        images = c.slDecode([String].self, forKey: .images, default: [])
        files = c.slDecode([String].self, forKey: .files, default: [])
    }

    /// 字段名与显示名，供设置页字段探测点选使用。
    struct FieldDef: Identifiable, Hashable {
        let key: String
        let label: String
        var id: String { key }
    }

    static let editableFields: [FieldDef] = [
        FieldDef(key: "id", label: "条目 ID"),
        FieldDef(key: "title", label: "标题"),
        FieldDef(key: "cover", label: "封面"),
        FieldDef(key: "subtitle", label: "副标题 / 角标"),
        FieldDef(key: "mark", label: "标记"),
        FieldDef(key: "createdAt", label: "创建时间"),
        FieldDef(key: "updatedAt", label: "更新时间"),
        FieldDef(key: "views", label: "浏览数"),
        FieldDef(key: "downloads", label: "下载数"),
        FieldDef(key: "content", label: "说明内容"),
        FieldDef(key: "links", label: "链接列表"),
        FieldDef(key: "images", label: "截图"),
        FieldDef(key: "files", label: "文件")
    ]

    func paths(for key: String) -> [String] {
        switch key {
        case "id": return id
        case "title": return title
        case "cover": return cover
        case "subtitle": return subtitle
        case "mark": return mark
        case "createdAt": return createdAt
        case "updatedAt": return updatedAt
        case "views": return views
        case "downloads": return downloads
        case "content": return content
        case "links": return links
        case "images": return images
        case "files": return files
        default: return []
        }
    }

    mutating func append(_ path: String, for key: String) {
        guard !path.isEmpty, !paths(for: key).contains(path) else { return }
        switch key {
        case "id": id.insert(path, at: 0)
        case "title": title.insert(path, at: 0)
        case "cover": cover.insert(path, at: 0)
        case "subtitle": subtitle.insert(path, at: 0)
        case "mark": mark.insert(path, at: 0)
        case "createdAt": createdAt.insert(path, at: 0)
        case "updatedAt": updatedAt.insert(path, at: 0)
        case "views": views.insert(path, at: 0)
        case "downloads": downloads.insert(path, at: 0)
        case "content": content.insert(path, at: 0)
        case "links": links.insert(path, at: 0)
        case "images": images.insert(path, at: 0)
        case "files": files.insert(path, at: 0)
        default: break
        }
    }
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
