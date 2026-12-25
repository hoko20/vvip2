import Foundation

struct PairingFile: Codable, Equatable {
    var content: String
    var udid: String?
    var identifier: String?
    var mode: String?
    var importedAt: Date = Date()

    var modeText: String { "远程配对" }

    var summary: String {
        let value = udid ?? identifier
        guard let value, value.count > 6 else { return modeText }
        return String(value.prefix(8)) + "…" + String(value.suffix(4))
    }

    /// 解析 plist 并校验远程配对（RPPairing）必需字段。
    static func parseRemote(_ content: String) -> [String: Any]? {
        guard let data = content.data(using: .utf8),
              let raw = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let plist = raw as? [String: Any],
              remoteKeys.allSatisfy({ plist[$0] != nil }) else { return nil }
        return plist
    }

    static let remoteKeys = ["private_key", "public_key", "identifier"]
}

/// 远程配对文件（RPPairing）的导入与持久化。
/// iOS 26.4+ 设备通道统一走「远程配对 + 本机回环隧道」。
final class PairingService {
    static let shared = PairingService()

    private let storeKey = "pairing.remote"
    private let legacyKey = "pairing"
    private var cached: PairingFile?

    init() {
        reload()
    }

    func reload() {
        if let remote = Store.shared.read(PairingFile.self, from: storeKey),
           PairingFile.parseRemote(remote.content) != nil {
            cached = remote
            return
        }
        // 老版本只存一份 `pairing`：仅当它是远程配对时沿用，避免旧的本机配对文件被误用。
        if let legacy = Store.shared.read(PairingFile.self, from: legacyKey),
           PairingFile.parseRemote(legacy.content) != nil {
            cached = legacy
            Store.shared.write(legacy, to: storeKey)
            return
        }
        cached = nil
    }

    var current: PairingFile? { cached }

    @discardableResult
    func importFile(at url: URL) throws -> PairingFile {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            throw SLToolError.message("无法读取该文件")
        }
        let content = String(data: data, encoding: .utf8) ?? ""
        return try importText(content)
    }

    @discardableResult
    func importText(_ content: String) throws -> PairingFile {
        var trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        // 从某些编辑器/聊天软件粘贴时会带上 BOM，导致 plist 解析失败
        trimmed = trimmed.replacingOccurrences(of: "\u{FEFF}", with: "")
        guard !trimmed.isEmpty else { throw SLToolError.message("配对文件内容为空") }

        guard let plist = PairingFile.parseRemote(trimmed) else {
            throw SLToolError.message(
                "不是有效的远程配对文件（RPPairing）。\n需包含：\(PairingFile.remoteKeys.joined(separator: "、"))\n本机配对文件（Classic / lockdown）已不再支持，请在「配对文件」页使用「在设备上自助配对」生成远程配对文件"
            )
        }

        let file = PairingFile(content: trimmed,
                               udid: plist["UDID"] as? String,
                               identifier: plist["identifier"] as? String,
                               mode: "rppairing")
        cached = file
        Store.shared.write(file, to: storeKey)
        Store.shared.write(file, to: legacyKey)
        Store.shared.remove("pairing.local")
        LogStore.shared.info("配对文件已导入：\(file.modeText) · \(file.summary)")
        return file
    }

    func clear() {
        cached = nil
        Store.shared.remove(storeKey)
        Store.shared.remove(legacyKey)
        Store.shared.remove("pairing.local")
    }

    /// 「文件」App → SLtool 里丢进来的配对文件，启动时自动识别
    @discardableResult
    func adoptFromDocuments() -> PairingFile? {
        if current != nil { return current }

        let docs = AppPaths.documents
        let files = (try? FileManager.default.contentsOfDirectory(at: docs,
                                                                  includingPropertiesForKeys: [.fileSizeKey],
                                                                  options: [.skipsHiddenFiles])) ?? []
        let allowed: Set<String> = ["mobiledevicepairing", "plist", "pairing", "txt", "json", ""]

        // 只认文件名明确是配对文件的（含 pairing / 配对），避免把任意 plist/json 误当配对文件导入。
        let candidates = files.filter { file in
            let base = (file.lastPathComponent as NSString).deletingPathExtension.lowercased()
            return (base.contains("pairing") || base.contains("配对")) && allowed.contains(file.pathExtension.lowercased())
        }

        for file in candidates {
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size > 0, size < 512_000 else { continue }
            guard let content = try? String(contentsOf: file, encoding: .utf8) else { continue }
            if let imported = try? importText(content) {
                LogStore.shared.info("已自动识别配对文件：\(file.lastPathComponent)")
                return imported
            }
        }
        return nil
    }
}
