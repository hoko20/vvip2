import Foundation

/// 标准接口 JSON 导入导出与旧配置迁移。
enum SLResourceSpecImporter {
    enum ImportError: LocalizedError {
        case invalidJSON
        case unsupportedVersion(Int)
        case missingName
        case missingURL
        case invalidURL

        var errorDescription: String? {
            switch self {
            case .invalidJSON: return "不是合法的 JSON 文本"
            case .unsupportedVersion(let v): return "不支持的 schemaVersion：\(v)（当前支持 1）"
            case .missingName: return "缺少 name（分类名称）"
            case .missingURL: return "缺少 list.url（列表接口地址）"
            case .invalidURL: return "list.url 必须是 http/https 地址"
            }
        }
    }

    /// 校验并解码一份 SLResourceSpec v1 JSON；缺字段走默认值，关键字段必须合法。
    static func validate(_ data: Data) throws -> SLResourceSpec {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ImportError.invalidJSON
        }
        let version = (obj["schemaVersion"] as? NSNumber)?.intValue ?? 1
        guard version == 1 else { throw ImportError.unsupportedVersion(version) }
        let name = (obj["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !name.isEmpty else { throw ImportError.missingName }
        let list = obj["list"] as? [String: Any]
        let url = (list?["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !url.isEmpty else { throw ImportError.missingURL }
        let probe = url.replacingOccurrences(of: "\\{[^{}]+\\}", with: "1", options: .regularExpression)
        guard let parsed = URL(string: probe),
              ["http", "https"].contains(parsed.scheme?.lowercased() ?? "") else {
            throw ImportError.invalidURL
        }
        let spec: SLResourceSpec
        do {
            spec = try JSONDecoder().decode(SLResourceSpec.self, from: data)
        } catch {
            throw ImportError.invalidJSON
        }
        var result = spec
        result.name = name
        if result.id.isEmpty { result.id = UUID().uuidString }
        return result
    }

    static func export(_ spec: SLResourceSpec) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(spec)
    }

    /// 旧「追剧 APP」/ 早期 Tab 配置一次性迁移为标准 Spec 列表。
    static func migrate(config: SLResourceConfig) -> [SLResourceSpec] {
        config.tabs.map { tab in
            var spec = SLResourceSpec()
            spec.id = tab.id
            spec.name = tab.title.isEmpty ? "默认" : tab.title
            spec.enabled = tab.enabled
            spec.variables = [
                "category": tab.categoryID,
                "sort": tab.sort.isEmpty ? config.sort : tab.sort,
                "token": config.token,
                "query": ""
            ]
            let headers = tab.headers.isEmpty ? config.headers : tab.headers
            spec.list = SLResourceListSpec(
                method: "GET",
                url: tab.listTemplate.isEmpty ? config.listTemplate : tab.listTemplate,
                headers: headers,
                body: "",
                pagination: SLPaginationSpec()
            )
            spec.detail = SLResourceDetailSpec(
                enabled: !config.detailTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                method: "GET",
                url: tab.detailTemplate.isEmpty ? config.detailTemplate : tab.detailTemplate,
                headers: headers,
                body: ""
            )
            spec.parse.fields = tab.fieldOverrides
            spec.media = SLResourceMediaSpec(
                baseURL: tab.baseURL.isEmpty ? config.baseURL : tab.baseURL,
                join: "slash"
            )
            spec.display = config.cardFields
            return spec
        }
    }
}
