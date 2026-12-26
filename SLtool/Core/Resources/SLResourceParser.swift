import Foundation

/// 通用资源接口解析：外层壳探测 + 字段别名映射 + 分页容错。
/// 不绑定任何单一站点的数据结构，保留原 SLResourceError 作为统一错误类型。
enum SLResourceParser {

    /// 默认字段别名：按优先级从高到低尝试，覆盖常见资源站 / CMS / REST 接口。
    static let defaultAliases: [String: [String]] = [
        "id":        ["id", "article_id", "app_id", "aid", "uuid", "key"],
        "title":     ["title", "name", "app_name", "appName", "subject"],
        "cover":     ["cover", "icon", "image", "logo", "thumb", "thumbnail", "pic", "img", "avatar"],
        "subtitle":  ["notice", "subtitle", "desc", "description", "summary", "intro"],
        "mark":      ["mark", "badge", "tag", "label", "category_name"],
        "createdAt": ["create_time_text", "created_at", "create_time", "date", "pubDate"],
        "updatedAt": ["update_time_text", "updated_at", "update_time", "modified_at", "updated"],
        "views":     ["red_views", "views", "view_count", "play_count", "hits", "clicks"],
        "downloads": ["red_downloads", "downloads", "download_count", "down_count"],
        "content":   ["content", "body", "desc", "description", "intro", "summary", "readme"],
        "links":     ["vers", "versions", "links", "urls", "link_list"],
        "images":    ["images", "screenshots", "pics", "gallery", "photos"],
        "files":     ["files", "attachments", "resources"]
    ]

    private static let listPaths = [
        "data.data", "data.list", "data.items", "data.rows", "data.results", "data.records",
        "data", "list", "items", "rows", "results", "records", "content"
    ]
    private static let detailPaths = ["data.detail", "data.info", "data", "result", "payload"]
    private static let currentPagePaths = ["data.current_page", "current_page", "page", "pagination.page"]
    private static let lastPagePaths = ["data.last_page", "last_page", "total_pages", "pages", "pagination.total_pages"]
    private static let totalPaths = ["data.total", "total", "count", "pagination.total"]
    private static let hasMorePaths = ["data.has_more", "has_more", "hasNext", "next"]

    /// 每页只计算一次合并别名表，避免逐条 Mirror 反射。
    static func mergedAliases(_ override: SLFieldMap) -> [String: [String]] {
        var result = defaultAliases
        func merge(_ name: String, _ custom: [String]) {
            guard !custom.isEmpty else { return }
            result[name] = custom + (defaultAliases[name] ?? [])
        }
        merge("id", override.id)
        merge("title", override.title)
        merge("cover", override.cover)
        merge("subtitle", override.subtitle)
        merge("mark", override.mark)
        merge("createdAt", override.createdAt)
        merge("updatedAt", override.updatedAt)
        merge("views", override.views)
        merge("downloads", override.downloads)
        merge("content", override.content)
        merge("links", override.links)
        merge("images", override.images)
        merge("files", override.files)
        return result
    }

    // MARK: - 解包

    static func unwrapList(_ data: Data) throws -> (rows: [[String: Any]], page: Int, lastPage: Int, total: Int, hasMore: Bool) {
        guard let root = try? JSONSerialization.jsonObject(with: data) else {
            throw SLResourceError.invalidData
        }
        // 裸数组：直接当单页列表
        if let array = root as? [[String: Any]] {
            return (array, 1, 1, array.count, false)
        }
        guard let dict = root as? [String: Any] else {
            throw SLResourceError.invalidData
        }
        try validateStatus(dict)

        // 命中即停，避免对同一个大数组重复做 cast
        var rows: [[String: Any]] = []
        for path in listPaths {
            if let found = value(at: path, in: dict) as? [[String: Any]] {
                rows = found
                break
            }
        }

        let current = intValue(firstValue(in: dict, paths: currentPagePaths)) ?? 1
        let last = intValue(firstValue(in: dict, paths: lastPagePaths)) ?? current
        let total = intValue(firstValue(in: dict, paths: totalPaths)) ?? rows.count
        let hasMore: Bool
        if let rawFlag = firstValue(in: dict, paths: hasMorePaths) {
            hasMore = boolValue(rawFlag) ?? (current < last)
        } else {
            hasMore = current < last
        }
        return (rows, current, max(last, current), total, hasMore)
    }

    static func unwrapDetail(_ data: Data) throws -> [String: Any] {
        guard let root = try? JSONSerialization.jsonObject(with: data) else {
            throw SLResourceError.invalidData
        }
        guard let dict = root as? [String: Any] else { throw SLResourceError.invalidData }
        try validateStatus(dict)
        for path in detailPaths {
            if let found = value(at: path, in: dict) as? [String: Any] { return found }
        }
        return dict
    }

    /// 状态码容错：只检查常见状态键，且值不在成功集合时才判失败。
    private static func validateStatus(_ dict: [String: Any]) throws {
        for key in ["code", "status", "errcode", "error_code"] {
            guard let raw = dict[key], !isSuccessCode(raw) else { continue }
            let msg = (dict["msg"] as? String) ?? (dict["message"] as? String) ?? ""
            throw SLResourceError.apiFailed(msg)
        }
    }

    private static func isSuccessCode(_ raw: Any) -> Bool {
        if let n = raw as? NSNumber { return [0, 1, 200].contains(n.intValue) }
        if let i = raw as? Int { return [0, 1, 200].contains(i) }
        if let s = (raw as? String)?.lowercased() {
            return ["0", "1", "200", "ok", "success", "true"].contains(s)
        }
        return true
    }

    // MARK: - 映射

    static func mapItem(_ dict: [String: Any], sourceKey: String,
                        fallbackID: String, aliases: [String: [String]]) -> SLResourceItem {
        func field(_ name: String) -> Any? {
            firstValue(in: dict, paths: aliases[name] ?? [])
        }
        let rawID = stringValue(field("id"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return SLResourceItem(
            sourceKey: sourceKey,
            id: rawID.isEmpty ? fallbackID : rawID,
            title: stringValue(field("title")) ?? "",
            cover: stringValue(field("cover")) ?? "",
            subtitle: stringValue(field("subtitle")) ?? "",
            mark: stringValue(field("mark")) ?? "",
            createdAt: stringValue(field("createdAt")) ?? "",
            updatedAt: stringValue(field("updatedAt")) ?? "",
            views: intValue(field("views")) ?? 0,
            downloads: intValue(field("downloads")) ?? 0
        )
    }

    static func mapDetail(_ dict: [String: Any], fallback item: SLResourceItem,
                          aliases: [String: [String]]) -> SLResourceDetail {
        func field(_ name: String) -> Any? {
            firstValue(in: dict, paths: aliases[name] ?? [])
        }
        var links = parseLinks(field("links"))
        for key in ["url", "download_url", "ipa_url", "link", "download"] {
            if let s = stringValue(dict[key]), !s.isEmpty {
                links.append(SLResourceLink(key: key, value: s))
            }
        }
        return SLResourceDetail(
            id: stringValue(field("id")) ?? item.id,
            title: stringValue(field("title")) ?? item.title,
            cover: stringValue(field("cover")) ?? item.cover,
            subtitle: stringValue(field("subtitle")) ?? item.subtitle,
            content: stringValue(field("content")) ?? "",
            mark: stringValue(field("mark")) ?? item.mark,
            createdAt: stringValue(field("createdAt")) ?? item.createdAt,
            updatedAt: stringValue(field("updatedAt")) ?? item.updatedAt,
            views: intValue(field("views")) ?? item.views,
            downloads: intValue(field("downloads")) ?? item.downloads,
            links: links,
            images: parseStrings(field("images")),
            files: parseStrings(field("files"))
        )
    }

    private static func parseLinks(_ any: Any?) -> [SLResourceLink] {
        guard let list = any as? [Any] else { return [] }
        return list.compactMap { entry in
            if let pair = entry as? [String], pair.count >= 2 {
                return SLResourceLink(key: pair[0], value: pair[1])
            }
            if let s = stringValue(entry), !s.isEmpty {
                return SLResourceLink(key: "链接", value: s)
            }
            guard let d = entry as? [String: Any] else { return nil }
            let k = stringValue(d["key"]) ?? stringValue(d["name"]) ?? stringValue(d["title"]) ?? "链接"
            let v = stringValue(d["value"]) ?? stringValue(d["url"]) ?? stringValue(d["link"]) ?? ""
            return v.isEmpty ? nil : SLResourceLink(key: k, value: v)
        }
    }

    private static func parseStrings(_ any: Any?) -> [String] {
        if let list = any as? [Any] {
            return list.compactMap { entry in
                if let s = stringValue(entry) { return s }
                if let d = entry as? [String: Any] {
                    return stringValue(d["url"]) ?? stringValue(d["path"])
                        ?? stringValue(d["src"]) ?? stringValue(d["file"])
                }
                return nil
            }
        }
        if let s = stringValue(any), !s.isEmpty { return [s] }
        return []
    }

    // MARK: - 取值工具

    static func value(at path: String, in dict: [String: Any]) -> Any? {
        var current: Any = dict
        for part in path.split(separator: ".") {
            guard let d = current as? [String: Any], let next = d[String(part)] else { return nil }
            current = next
        }
        return current
    }

    static func firstValue(in dict: [String: Any], paths: [String]) -> Any? {
        for p in paths {
            if let v = value(at: p, in: dict), !(v is NSNull) { return v }
        }
        return nil
    }

    static func stringValue(_ any: Any?) -> String? {
        guard let any, !(any is NSNull) else { return nil }
        if let s = any as? String { return s }
        if let n = any as? NSNumber { return n.stringValue }
        return nil
    }

    static func intValue(_ any: Any?) -> Int? {
        guard let any, !(any is NSNull) else { return nil }
        if let i = any as? Int { return i }
        if let n = any as? NSNumber { return n.intValue }
        if let s = any as? String {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if let i = Int(trimmed) { return i }
            if let d = Double(trimmed) { return Int(d) }
        }
        return nil
    }

    private static func boolValue(_ any: Any) -> Bool? {
        if let b = any as? Bool { return b }
        if let n = any as? NSNumber { return n.boolValue }
        if let s = (any as? String)?.lowercased() {
            if ["1", "true", "yes"].contains(s) { return true }
            if ["0", "false", "no"].contains(s) { return false }
        }
        return nil
    }
}
