import Foundation

struct PairingFile: Codable, Equatable {
    var content: String
    var udid: String?
    var identifier: String?
    /// "lockdown"（本机配对）或 "rppairing"（远程配对）
    var mode: String?
    var importedAt: Date = Date()

    var isRemote: Bool { mode == "rppairing" }

    /// 是否带完整的本机配对（lockdown）记录。合并文件（远程配对 + 本机配对）也返回 true；
    /// 免回环直连走 lockdownd 62078 时必须使用本机配对记录。
    var hasLockdownRecord: Bool {
        Self.parse(content)?["_lockdownOK"] as? Bool == true
    }

    /// 是否带完整的远程配对（RPPairing）记录。
    var hasRemoteRecord: Bool {
        Self.parse(content)?["_remoteOK"] as? Bool == true
    }

    var modeText: String {
        if hasLockdownRecord && hasRemoteRecord { return "本机 + 远程配对" }
        return isRemote ? "远程配对" : "本机配对"
    }

    var summary: String {
        let value = udid ?? identifier
        guard let value, value.count > 6 else { return modeText }
        return String(value.prefix(8)) + "…" + String(value.suffix(4))
    }

    /// 解析 plist 并附加两种配对记录的完整性标记。
    fileprivate static func parse(_ content: String) -> [String: Any]? {
        guard let data = content.data(using: .utf8),
              let raw = try? PropertyListSerialization.propertyList(from: data, format: nil),
              var plist = raw as? [String: Any] else { return nil }
        let remoteOK = remoteKeys.allSatisfy { plist[$0] != nil }
        let lockdownOK = lockdownKeys.allSatisfy { plist[$0] != nil }
        plist["_remoteOK"] = remoteOK
        plist["_lockdownOK"] = lockdownOK
        return plist
    }

    fileprivate static let remoteKeys = ["private_key", "public_key", "identifier"]
    fileprivate static let lockdownKeys = ["WiFiMACAddress", "SystemBUID", "RootPrivateKey", "HostPrivateKey",
                                           "HostID", "RootCertificate", "UDID", "EscrowBag",
                                           "HostCertificate", "DeviceCertificate"]
}

/// 配对文件导入、双槽位保存与按开关自动匹配。
final class PairingService {
    static let shared = PairingService()

    /// 两类配对文件分别保存，互不覆盖；合并文件（同时含两类记录）会同时写入两个槽位。
    enum Slot: String, CaseIterable {
        case local
        case remote

        var title: String {
            self == .local ? "本机配对文件" : "远程配对文件"
        }

        var subtitle: String {
            self == .local
                ? "Classic · 免回环直连（本机 lockdownd 62078）"
                : "RPPairing · 本机回环隧道（49152）"
        }

        var storeKey: String { "pairing.\(rawValue)" }
    }

    private let legacyKey = "pairing"
    private var cachedLegacy: PairingFile?
    private var cachedSlots: [Slot: PairingFile] = [:]

    /// 与「连接与高级」的「优先免回环直连」开关同步，决定 `current` 自动匹配哪一份。
    var prefersDirectLockdown: Bool = false {
        didSet {
            guard oldValue != prefersDirectLockdown else { return }
            syncLegacy()
        }
    }

    init() {
        reload()
    }

    func reload() {
        cachedLegacy = Store.shared.read(PairingFile.self, from: legacyKey)
        cachedSlots = [:]
        for slot in Slot.allCases {
            cachedSlots[slot] = Store.shared.read(PairingFile.self, from: slot.storeKey)
        }
        migrateLegacyIfNeeded()
    }

    /// 老版本只保存一份 `pairing`：按内容自动归档到对应槽位，保留老 key 兼容。
    private func migrateLegacyIfNeeded() {
        guard let legacy = cachedLegacy else { return }
        if legacy.hasRemoteRecord, cachedSlots[.remote] == nil {
            cachedSlots[.remote] = legacy
            Store.shared.write(legacy, to: Slot.remote.storeKey)
        }
        if legacy.hasLockdownRecord, cachedSlots[.local] == nil {
            cachedSlots[.local] = legacy
            Store.shared.write(legacy, to: Slot.local.storeKey)
        }
    }

    /// 当前生效的配对文件：按「连接与高级」开关自动匹配。
    /// - 优先免回环直连 → 本机配对优先（缺失时回退远程配对）
    /// - 使用本机回环隧道 → 远程配对优先（缺失时回退本机配对）
    var current: PairingFile? {
        let preferred: Slot = prefersDirectLockdown ? .local : .remote
        let fallback: Slot = prefersDirectLockdown ? .remote : .local
        if let hit = cachedSlots[preferred] { return hit }
        if let legacy = cachedLegacy,
           (preferred == .local ? legacy.hasLockdownRecord : legacy.hasRemoteRecord) {
            return legacy
        }
        return cachedSlots[fallback] ?? cachedLegacy
    }

    /// 当前生效配对文件所在的槽位（便于界面显示「自动使用中」）。
    var activeSlot: Slot? {
        guard let cur = current else { return nil }
        if cachedSlots[.local] == cur { return .local }
        if cachedSlots[.remote] == cur { return .remote }
        return cur.hasRemoteRecord && !cur.hasLockdownRecord ? .remote : .local
    }

    func pair(for slot: Slot) -> PairingFile? { cachedSlots[slot] }

    var localPairing: PairingFile? { cachedSlots[.local] }
    var remotePairing: PairingFile? { cachedSlots[.remote] }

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

        guard let plist = PairingFile.parse(trimmed) else {
            throw SLToolError.message("不是有效的配对文件（plist 解析失败）")
        }
        let hasRemote = plist["_remoteOK"] as? Bool == true
        let hasLocal = plist["_lockdownOK"] as? Bool == true
        guard hasRemote || hasLocal else {
            throw SLToolError.message(
                "无法识别这份配对文件。\n远程配对缺少：\(PairingFile.remoteKeys.joined(separator: "、"))\n本机配对缺少：\(PairingFile.lockdownKeys.prefix(4).joined(separator: "、"))…"
            )
        }

        let mode: String = hasRemote ? "rppairing" : "lockdown"
        let file = PairingFile(content: trimmed,
                               udid: plist["UDID"] as? String,
                               identifier: plist["identifier"] as? String,
                               mode: mode)
        if hasLocal {
            cachedSlots[.local] = file
            Store.shared.write(file, to: Slot.local.storeKey)
        }
        if hasRemote {
            cachedSlots[.remote] = file
            Store.shared.write(file, to: Slot.remote.storeKey)
        }
        syncLegacy()
        LogStore.shared.info("配对文件已导入：\(file.modeText)")
        return file
    }

    /// 清除指定槽位（另一个槽位保持不变），并重算当前生效文件。
    func clear(slot: Slot) {
        cachedSlots[slot] = nil
        Store.shared.remove(slot.storeKey)
        syncLegacy()
    }

    /// 清除全部配对文件（含老 key 与两个槽位）。
    func clear() {
        cachedSlots = [:]
        for slot in Slot.allCases { Store.shared.remove(slot.storeKey) }
        cachedLegacy = nil
        Store.shared.remove(legacyKey)
    }

    private func syncLegacy() {
        let preferred: Slot = prefersDirectLockdown ? .local : .remote
        let chosen = cachedSlots[preferred] ?? cachedSlots[preferred == .local ? .remote : .local]
        cachedLegacy = chosen
        if let chosen {
            Store.shared.write(chosen, to: legacyKey)
        } else {
            Store.shared.remove(legacyKey)
        }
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
