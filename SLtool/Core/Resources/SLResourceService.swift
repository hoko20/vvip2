import Foundation

/// 通用 APP 资源站网络服务：模板展开 + 请求 + 通用解包。
final class SLResourceService {
    static let shared = SLResourceService()
    private init() {}

    private static let placeholderKeys: Set<String> = ["category", "id", "page", "sort", "token", "query"]

    struct Resolved {
        let listTemplate: String
        let detailTemplate: String
        let baseURL: String
        let sort: String
        let token: String
        let headers: [String: String]
        let fieldMap: SLFieldMap
    }

    static func effectiveTab(config: SLResourceConfig, tab: SLResourceTab?) -> SLResourceTab? {
        tab ?? config.tabs.first { $0.id == config.selectedTabID } ?? config.tabs.first
    }

    static func resolve(config: SLResourceConfig, tab: SLResourceTab?) -> Resolved {
        let t = effectiveTab(config: config, tab: tab)
        func pick(_ specific: String, _ fallback: String) -> String {
            specific.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fallback : specific
        }
        return Resolved(
            listTemplate: pick(t?.listTemplate ?? "", config.listTemplate),
            detailTemplate: pick(t?.detailTemplate ?? "", config.detailTemplate),
            baseURL: pick(t?.baseURL ?? "", config.baseURL),
            sort: pick(t?.sort ?? "", config.sort),
            token: config.token,
            headers: (t?.headers.isEmpty == false ? t?.headers : config.headers) ?? [:],
            fieldMap: t?.fieldOverrides ?? SLFieldMap()
        )
    }

    /// 拉一页列表（{id} 与 {category} 在列表请求里都代表分类 ID，兼容老模板）。
    func loadList(page: Int, config: SLResourceConfig, tab: SLResourceTab?) async throws -> SLResourcePage {
        let t = Self.effectiveTab(config: config, tab: tab)
        let r = Self.resolve(config: config, tab: t)
        let category = t?.categoryID ?? ""
        guard let url = expand(r.listTemplate, values: [
            "category": enc(category), "id": enc(category), "page": String(page),
            "sort": enc(r.sort), "token": enc(r.token), "query": ""
        ]) else { throw SLResourceError.badURL }
        let data = try await fetch(url, headers: r.headers, token: r.token)
        let parsed = try SLResourceParser.unwrapList(data)
        let aliases = SLResourceParser.mergedAliases(r.fieldMap) // 每页只算一次
        let sourceKey = t?.id ?? "default"
        let items = parsed.rows.enumerated().map { index, row in
            SLResourceParser.mapItem(row, sourceKey: sourceKey,
                                     fallbackID: "\(sourceKey)-\(page)-\(index)", aliases: aliases)
        }
        return SLResourcePage(items: items, currentPage: parsed.page,
                              lastPage: parsed.lastPage, total: parsed.total, hasMore: parsed.hasMore)
    }

    /// 拉详情；详情模板留空则不请求，直接用列表项字段渲染。
    func loadDetail(item: SLResourceItem, config: SLResourceConfig, tab: SLResourceTab?) async throws -> SLResourceDetail {
        let t = Self.effectiveTab(config: config, tab: tab)
        let r = Self.resolve(config: config, tab: t)
        let aliases = SLResourceParser.mergedAliases(r.fieldMap)
        guard !r.detailTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return SLResourceParser.mapDetail([:], fallback: item, aliases: aliases)
        }
        guard let url = expand(r.detailTemplate, values: [
            "category": enc(t?.categoryID ?? ""), "id": enc(item.id), "page": "1",
            "sort": enc(r.sort), "token": enc(r.token), "query": ""
        ]) else { throw SLResourceError.badURL }
        let data = try await fetch(url, headers: r.headers, token: r.token)
        let obj = try SLResourceParser.unwrapDetail(data)
        return SLResourceParser.mapDetail(obj, fallback: item, aliases: aliases)
    }

    /// 封面/图片地址：绝对路径直用，相对路径拼到当前 Tab 的站点根。
    static func mediaURL(_ path: String, config: SLResourceConfig, tab: SLResourceTab?) -> URL? {
        let text = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("http://") || text.hasPrefix("https://") { return URL(string: text) }
        let root = resolve(config: config, tab: tab).baseURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = text.hasPrefix("/") ? text : "/" + text
        return URL(string: root + suffix)
    }

    /// 单次扫描替换，避免参数值里含 {page} 等文本时被二次展开。
    private func expand(_ template: String, values: [String: String]) -> URL? {
        let chars = Array(template)
        var out = ""
        out.reserveCapacity(template.count)
        var i = 0
        while i < chars.count {
            if chars[i] == "{", let close = chars[(i + 1)...].firstIndex(of: "}") {
                let key = String(chars[(i + 1)..<close])
                if Self.placeholderKeys.contains(key), let replacement = values[key] {
                    out += replacement
                    i = close + 1
                    continue
                }
            }
            out.append(chars[i])
            i += 1
        }
        return URL(string: out.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func enc(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? text
    }

    private func fetch(_ url: URL, headers: [String: String], token: String) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Mozilla/5.0 (iOS)", forHTTPHeaderField: "User-Agent")
        for (key, value) in headers {
            request.setValue(value.replacingOccurrences(of: "{token}", with: token),
                             forHTTPHeaderField: key)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else { throw SLResourceError.httpStatus(status) }
        return data
    }
}
