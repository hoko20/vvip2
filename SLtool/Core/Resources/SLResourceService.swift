import Foundation

/// 通用资源站网络服务：完全由 SLResourceSpec 驱动（请求 / 分页 / 解析 / 媒体）。
final class SLResourceService {
    static let shared = SLResourceService()
    private init() {}

    /// 单次扫描替换占位符，避免参数值里含 {page} 等文本时被二次展开。
    static func expand(_ template: String, values: [String: String]) -> String {
        let chars = Array(template)
        var out = ""
        out.reserveCapacity(template.count)
        var i = 0
        while i < chars.count {
            if chars[i] == "{", let close = chars[(i + 1)...].firstIndex(of: "}") {
                let key = String(chars[(i + 1)..<close])
                if let replacement = values[key] {
                    out += replacement
                    i = close + 1
                    continue
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 拉一页列表（page 为内部页序，从 1 开始；pageStart 由 Spec 换算）。
    func loadList(page: Int, spec: SLResourceSpec) async throws -> SLResourcePage {
        let pag = spec.list.pagination
        let requestPage = page + max(pag.pageStart, 1) - 1
        let request = try makeRequest(method: spec.list.method,
                                      url: spec.list.url,
                                      headers: spec.list.headers,
                                      body: spec.list.body,
                                      values: spec.listValues(page: requestPage),
                                      pagination: pag,
                                      internalPage: page)
        let data = try await fetch(request)
        let parsed = try SLResourceParser.unwrapList(data, spec: spec)
        let aliases = SLResourceParser.mergedAliases(spec.parse.fields)
        let items = parsed.rows.enumerated().map { index, row in
            SLResourceParser.mapItem(row, sourceKey: spec.id,
                                     fallbackID: "\(spec.id)-\(requestPage)-\(index)", aliases: aliases)
        }
        return SLResourcePage(items: items, currentPage: parsed.page,
                              lastPage: parsed.lastPage, total: parsed.total, hasMore: parsed.hasMore)
    }

    /// 拉详情；详情未启用或地址为空时直接用列表项字段渲染。
    func loadDetail(item: SLResourceItem, spec: SLResourceSpec) async throws -> SLResourceDetail {
        let aliases = SLResourceParser.mergedAliases(spec.parse.fields)
        let detail = spec.detail
        guard detail.enabled,
              !detail.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return SLResourceParser.mapDetail([:], fallback: item, aliases: aliases)
        }
        let request = try makeRequest(method: detail.method,
                                      url: detail.url,
                                      headers: detail.headers,
                                      body: detail.body,
                                      values: spec.detailValues(itemID: item.id),
                                      pagination: nil,
                                      internalPage: 1)
        let data = try await fetch(request)
        let obj = try SLResourceParser.unwrapDetail(data, spec: spec)
        return SLResourceParser.mapDetail(obj, fallback: item, aliases: aliases)
    }

    /// 按 Spec 拉第 1 页并探测响应真实键名，用于设置页字段映射辅助。
    func probeList(spec: SLResourceSpec) async throws -> SLResourceProbe {
        let pag = spec.list.pagination
        let requestPage = max(pag.pageStart, 1)
        let request = try makeRequest(method: spec.list.method,
                                      url: spec.list.url,
                                      headers: spec.list.headers,
                                      body: spec.list.body,
                                      values: spec.listValues(page: requestPage),
                                      pagination: pag,
                                      internalPage: 1)
        let data = try await fetch(request)
        return try SLResourceParser.probe(data, spec: spec)
    }

    /// 直接探测已获取的响应数据（设置页测试时可复用同一次请求）。
    static func probe(data: Data, spec: SLResourceSpec) throws -> SLResourceProbe {
        try SLResourceParser.probe(data, spec: spec)
    }

    /// 封面/图片地址：绝对路径直用，相对路径拼到 Spec 的 media.baseURL。
    static func mediaURL(_ path: String, spec: SLResourceSpec) -> URL? {
        let text = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("http://") || text.hasPrefix("https://") { return URL(string: text) }
        var root = spec.media.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if root.isEmpty, let fallback = siteRoot(of: spec.list.url) { root = fallback }
        guard !root.isEmpty else { return nil }
        let suffix = (spec.media.join == "none" || text.hasPrefix("/")) ? text : "/" + text
        return URL(string: root + suffix)
    }

    private static func siteRoot(of url: String) -> String? {
        guard let url = URL(string: url.replacingOccurrences(of: "\\{[^{}]+\\}", with: "1", options: .regularExpression)),
              let scheme = url.scheme, let host = url.host else { return nil }
        return "\(scheme)://\(host)"
    }

    private func makeRequest(method: String, url urlTemplate: String, headers: [String: String],
                             body bodyTemplate: String, values: [String: String],
                             pagination: SLPaginationSpec?, internalPage: Int) throws -> URLRequest {
        let expanded = Self.expand(urlTemplate, values: values)
            .replacingOccurrences(of: " ", with: "%20")
        guard !expanded.isEmpty, var url = URL(string: expanded) else { throw SLResourceError.badURL }

        if let pag = pagination, pag.mode.lowercased() != "none", var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            var query = comps.queryItems ?? []
            if !pag.pageParam.isEmpty && !urlTemplate.contains("{page}") {
                let value: Int
                if pag.mode.lowercased() == "offset" {
                    value = (internalPage - 1) * max(pag.pageSize, 1)
                } else {
                    value = internalPage + max(pag.pageStart, 1) - 1
                }
                query.append(URLQueryItem(name: pag.pageParam, value: String(value)))
            }
            if !pag.pageSizeParam.isEmpty {
                query.append(URLQueryItem(name: pag.pageSizeParam, value: String(max(pag.pageSize, 1))))
            }
            if !query.isEmpty {
                comps.queryItems = query
                if let rebuilt = comps.url { url = rebuilt }
            }
        }

        let httpMethod = method.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = httpMethod.isEmpty ? "GET" : httpMethod
        request.setValue("Mozilla/5.0 (iOS)", forHTTPHeaderField: "User-Agent")

        var hasContentType = false
        for (key, value) in headers {
            let expandedValue = Self.expand(value, values: values)
            request.setValue(expandedValue, forHTTPHeaderField: key)
            if key.lowercased() == "content-type" { hasContentType = true }
        }
        let bodyText = Self.expand(bodyTemplate, values: values)
        if !bodyText.isEmpty {
            request.httpBody = bodyText.data(using: .utf8)
            if !hasContentType {
                request.setValue(bodyText.hasPrefix("{") ? "application/json; charset=utf-8"
                                                        : "application/x-www-form-urlencoded; charset=utf-8",
                                 forHTTPHeaderField: "Content-Type")
            }
        }
        return request
    }

    private func fetch(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else { throw SLResourceError.httpStatus(status) }
        return data
    }
}
