import Foundation

/// APP 资源站网络与解析错误。
enum SLResourceError: LocalizedError {
    case badURL
    case httpStatus(Int)
    case apiFailed(String)
    case invalidData

    var errorDescription: String? {
        switch self {
        case .badURL: return "接口地址无效，请到「APP资源设置」检查"
        case .httpStatus(let code): return "服务器返回 \(code)"
        case .apiFailed(let msg): return msg.isEmpty ? "接口返回失败" : msg
        case .invalidData: return "数据格式无法解析"
        }
    }
}
