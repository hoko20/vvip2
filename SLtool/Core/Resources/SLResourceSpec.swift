import Foundation

// MARK: - 宽松解码辅助：导入第三方 JSON 时缺字段一律走默认值，不整份失败

extension KeyedDecodingContainer {
    func slDecode<T: Decodable>(_ type: T.Type, forKey key: K, default defaultValue: T) -> T {
        (try? decodeIfPresent(type, forKey: key)) ?? defaultValue
    }
}

/// SLResourceSpec v1：一份 JSON 完整描述一个资源接口（请求 / 分页 / 解析 / 媒体 / 显示）。
/// 一个 Spec 对应列表页的一个分类 Tab，可导入、导出、编辑，不绑定任何单一站点。
struct SLResourceSpec: Codable, Identifiable, Hashable {
    var schemaVersion: Int = 1
    var id: String = UUID().uuidString
    var name: String = "未命名"
    var enabled: Bool = true
    var variables: [String: String] = [:]
    var list: SLResourceListSpec = SLResourceListSpec()
    var detail: SLResourceDetailSpec = SLResourceDetailSpec()
    var parse: SLResourceParseSpec = SLResourceParseSpec()
    var media: SLResourceMediaSpec = SLResourceMediaSpec()
    var display: SLCardFields = SLCardFields()

    enum CodingKeys: String, CodingKey {
        case schemaVersion, id, name, enabled, variables, list, detail, parse, media, display
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = c.slDecode(Int.self, forKey: .schemaVersion, default: 1)
        id = c.slDecode(String.self, forKey: .id, default: UUID().uuidString)
        name = c.slDecode(String.self, forKey: .name, default: "未命名")
        enabled = c.slDecode(Bool.self, forKey: .enabled, default: true)
        variables = c.slDecode([String: String].self, forKey: .variables, default: [:])
        list = c.slDecode(SLResourceListSpec.self, forKey: .list, default: SLResourceListSpec())
        detail = c.slDecode(SLResourceDetailSpec.self, forKey: .detail, default: SLResourceDetailSpec())
        parse = c.slDecode(SLResourceParseSpec.self, forKey: .parse, default: SLResourceParseSpec())
        media = c.slDecode(SLResourceMediaSpec.self, forKey: .media, default: SLResourceMediaSpec())
        display = c.slDecode(SLCardFields.self, forKey: .display, default: SLCardFields())
    }

    var summary: String {
        let method = list.method.isEmpty ? "GET" : list.method.uppercased()
        let cat = variables["category"] ?? ""
        return cat.isEmpty ? "\(method) · 自定义接口" : "\(method) · 分类 \(cat)"
    }

    /// 列表请求占位符：{id} 与 {category} 同为分类 ID，兼容老模板。
    func listValues(page: Int) -> [String: String] {
        var v = baseValues
        v["page"] = String(page)
        v["id"] = v["category"] ?? ""
        return v
    }

    /// 详情请求占位符：{id} 为条目 ID。
    func detailValues(itemID: String) -> [String: String] {
        var v = baseValues
        v["page"] = "1"
        v["id"] = itemID
        return v
    }

    private var baseValues: [String: String] {
        var v: [String: String] = [
            "category": "", "id": "", "page": "1", "sort": "", "token": "", "query": ""
        ]
        for (key, value) in variables where !key.isEmpty {
            v[key] = value
        }
        return v
    }

    /// 内置默认接口（gd.hseon.cn），与标准 JSON 示例一致。
    static func makeDefault(id: String = UUID().uuidString, name: String = "追剧") -> SLResourceSpec {
        var s = SLResourceSpec()
        s.id = id
        s.name = name
        s.variables = [
            "category": "2",
            "sort": "update",
            "token": "d935586a-a70e-436f-9ff4-2a2d89f98add",
            "query": ""
        ]
        s.list = SLResourceListSpec(
            method: "GET",
            url: "https://gd.hseon.cn/index.php/api/AppSet/categoryArticle?id={category}&page={page}&sortType={sort}",
            headers: [:], body: "", pagination: SLPaginationSpec()
        )
        s.detail = SLResourceDetailSpec(
            enabled: true,
            method: "GET",
            url: "https://gd.hseon.cn/index.php/api/AppSet/articleDetail?id={id}&token={token}",
            headers: [:], body: ""
        )
        s.media = SLResourceMediaSpec(baseURL: "https://gd.hseon.cn", join: "slash")
        return s
    }
}

struct SLResourceListSpec: Codable, Hashable {
    var method: String = "GET"
    var url: String = ""
    var headers: [String: String] = [:]
    var body: String = ""
    var pagination: SLPaginationSpec = SLPaginationSpec()

    enum CodingKeys: String, CodingKey {
        case method, url, headers, body, pagination
    }

    init(method: String = "GET", url: String = "", headers: [String: String] = [:],
         body: String = "", pagination: SLPaginationSpec = SLPaginationSpec()) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.pagination = pagination
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        method = c.slDecode(String.self, forKey: .method, default: "GET")
        url = c.slDecode(String.self, forKey: .url, default: "")
        headers = c.slDecode([String: String].self, forKey: .headers, default: [:])
        body = c.slDecode(String.self, forKey: .body, default: "")
        pagination = c.slDecode(SLPaginationSpec.self, forKey: .pagination, default: SLPaginationSpec())
    }
}

struct SLPaginationSpec: Codable, Hashable {
    /// page / offset / none
    var mode: String = "page"
    /// 请求页参数名；留空表示地址里已含 {page} 占位符，不额外追加
    var pageParam: String = ""
    var pageStart: Int = 1
    var pageSizeParam: String = ""
    var pageSize: Int = 20
    var pagePath: String = ""
    var lastPagePath: String = ""
    var totalPath: String = ""
    var hasMorePath: String = ""

    enum CodingKeys: String, CodingKey {
        case mode, pageParam, pageStart, pageSizeParam, pageSize
        case pagePath, lastPagePath, totalPath, hasMorePath
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = c.slDecode(String.self, forKey: .mode, default: "page")
        pageParam = c.slDecode(String.self, forKey: .pageParam, default: "")
        pageStart = c.slDecode(Int.self, forKey: .pageStart, default: 1)
        pageSizeParam = c.slDecode(String.self, forKey: .pageSizeParam, default: "")
        pageSize = c.slDecode(Int.self, forKey: .pageSize, default: 20)
        pagePath = c.slDecode(String.self, forKey: .pagePath, default: "")
        lastPagePath = c.slDecode(String.self, forKey: .lastPagePath, default: "")
        totalPath = c.slDecode(String.self, forKey: .totalPath, default: "")
        hasMorePath = c.slDecode(String.self, forKey: .hasMorePath, default: "")
    }
}

struct SLResourceDetailSpec: Codable, Hashable {
    var enabled: Bool = true
    var method: String = "GET"
    var url: String = ""
    var headers: [String: String] = [:]
    var body: String = ""

    enum CodingKeys: String, CodingKey {
        case enabled, method, url, headers, body
    }

    init(enabled: Bool = true, method: String = "GET", url: String = "",
         headers: [String: String] = [:], body: String = "") {
        self.enabled = enabled
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = c.slDecode(Bool.self, forKey: .enabled, default: true)
        method = c.slDecode(String.self, forKey: .method, default: "GET")
        url = c.slDecode(String.self, forKey: .url, default: "")
        headers = c.slDecode([String: String].self, forKey: .headers, default: [:])
        body = c.slDecode(String.self, forKey: .body, default: "")
    }
}

struct SLResourceParseSpec: Codable, Hashable {
    var rootPaths: [String] = []
    var detailRootPaths: [String] = []
    var status: SLResourceStatusSpec = SLResourceStatusSpec()
    var fields: SLFieldMap = SLFieldMap()

    enum CodingKeys: String, CodingKey {
        case rootPaths, detailRootPaths, status, fields
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rootPaths = c.slDecode([String].self, forKey: .rootPaths, default: [])
        detailRootPaths = c.slDecode([String].self, forKey: .detailRootPaths, default: [])
        status = c.slDecode(SLResourceStatusSpec.self, forKey: .status, default: SLResourceStatusSpec())
        fields = c.slDecode(SLFieldMap.self, forKey: .fields, default: SLFieldMap())
    }
}

struct SLResourceStatusSpec: Codable, Hashable {
    var paths: [String] = ["code", "status", "errcode", "error_code"]
    var success: [String] = ["0", "1", "200", "ok", "success", "true"]

    enum CodingKeys: String, CodingKey { case paths, success }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        paths = c.slDecode([String].self, forKey: .paths, default: ["code", "status", "errcode", "error_code"])
        success = c.slDecode([String].self, forKey: .success, default: ["0", "1", "200", "ok", "success", "true"])
    }
}

struct SLResourceMediaSpec: Codable, Hashable {
    var baseURL: String = ""
    var join: String = "slash"

    enum CodingKeys: String, CodingKey { case baseURL, join }

    init(baseURL: String = "", join: String = "slash") {
        self.baseURL = baseURL
        self.join = join
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        baseURL = c.slDecode(String.self, forKey: .baseURL, default: "")
        join = c.slDecode(String.self, forKey: .join, default: "slash")
    }
}

/// 字段探测结果：列出接口响应里真实出现的键，供点选加入字段映射。
struct SLResourceProbe {
    let topLevelKeys: [String]
    let rowKeys: [String]
    let rowCount: Int
    let pageInfo: String
}
