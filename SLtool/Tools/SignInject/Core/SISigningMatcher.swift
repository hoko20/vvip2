import Foundation

/// 一份描述文件相对于「当前证书 + 当前包名」的可用性评估。
/// 项目页预检与签名引擎共用这一套判定，保证界面提示和真实签名结果一致。
struct SIProfileEvaluation: Identifiable {
    let profile: SIProfile
    let isExpired: Bool
    let teamMatches: Bool
    let bundleMatches: Bool
    /// nil = 旧数据里没有记录描述文件包含的证书列表，无法提前判断
    let containsCertificate: Bool?
    let issueText: String?
    let score: Int

    var id: UUID { profile.id }

    /// 无需改包名即可直接签名
    var isUsable: Bool {
        !isExpired && teamMatches && bundleMatches && (containsCertificate ?? true)
    }

    /// 证书团队一致、未过期且包含当前证书。
    /// 即使描述文件的 App ID 和项目包名不同，只要满足这三条，签名器都可以把
    /// App 包名对齐为描述文件的 App ID（企业证书签第三方 IPA 的常态）后使用。
    var canSignWithAlignedBundle: Bool {
        !isExpired && teamMatches && (containsCertificate ?? true)
    }

    /// 可用，但需要把项目包名对齐为描述文件的 App ID
    var requiresBundleAlignment: Bool {
        canSignWithAlignedBundle && !bundleMatches
    }
}

/// 一次「导入证书签名」的完整解析结果：证书、描述文件，以及实际写入 App 的包名。
/// 包名可能与项目当前包名不同 —— 描述文件不覆盖当前包名时，签名器会把 App 包名
/// 对齐为描述文件的 App ID，而不是直接报「没有匹配的描述文件」。
struct SISigningPlan {
    let cert: SICertificate
    let profile: SIProfile
    let evaluation: SIProfileEvaluation
    /// 项目原本的包名
    let originalBundleID: String
    /// 实际写入 Info.plist / 用于签名校验的包名
    let bundleID: String
    let explicitProfile: Bool

    var aligned: Bool { bundleID != originalBundleID }
}

/// 证书 / 描述文件 / 包名的匹配与诊断。
///
/// 之前签名失败只抛一句「没有匹配 xxx 的有效描述文件」，用户无法判断是
/// 没导入 mobileprovision、描述文件过期、Team 不一致还是 Bundle ID 不匹配。
/// 这里统一给出原因和可执行的处理建议，UI 与 SISigner 都从这里取结果。
enum SISigningMatcher {

    // MARK: - 归一化

    static func normalizedBundleID(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalizedTeamID(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    static func normalizedSerial(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    /// 与 SIProfile.matches 保持同一套包名匹配规则（精确 / 通配 *）。
    static func bundleMatches(pattern: String, bundleID: String) -> Bool {
        let p = normalizedBundleID(pattern)
        let b = normalizedBundleID(bundleID)
        guard !p.isEmpty, !b.isEmpty else { return false }
        if p == "*" || p == b { return true }
        if p.hasSuffix("*") {
            return b.hasPrefix(String(p.dropLast()))
        }
        return false
    }

    /// 描述文件里记录的证书序列号是否包含当前证书。
    /// 返回 nil 表示旧记录没有保存证书列表，需要签名时解析描述文件再判断。
    static func certificate(_ cert: SICertificate, isContainedIn profile: SIProfile) -> Bool? {
        guard let serials = profile.certificateSerials, !serials.isEmpty else { return nil }
        let target = normalizedSerial(cert.serial)
        guard !target.isEmpty else { return nil }
        return serials.contains { normalizedSerial($0) == target }
    }

    /// 当描述文件不覆盖当前包名时，推导实际应该写入 App 的包名：
    /// - 当前包名已被覆盖（精确或通配）→ 原样返回；
    /// - 描述文件是显式 App ID（如 com.sabb.app）→ 直接使用该 App ID；
    /// - 描述文件是通配（如 com.sabb.*）→ 保留当前包名的最后一段拼到通配前缀下
    ///   （com.hoko20.SLtool → com.sabb.SLtool），末段为空/非法时退回 App。
    static func alignedBundleID(profile: SIProfile, current: String) -> String {
        let bid = normalizedBundleID(current)
        let pattern = normalizedBundleID(profile.bundleIdentifier)
        if bundleMatches(pattern: pattern, bundleID: bid) { return bid }
        guard !pattern.isEmpty else { return bid }
        guard pattern.hasSuffix("*") else { return pattern }
        let prefix = String(pattern.dropLast())
        if prefix.isEmpty { return bid }
        let suffix = bid.split(separator: ".").last.map(String.init) ?? ""
        let cleaned = suffix.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return prefix + (cleaned.isEmpty ? "App" : cleaned)
    }

    // MARK: - 评估

    static func evaluate(profile: SIProfile, cert: SICertificate?, bundleID: String) -> SIProfileEvaluation {
        let bid = normalizedBundleID(bundleID)
        let isExpired = profile.isExpired
        let profileTeam = normalizedTeamID(profile.teamIdentifier)
        let certTeam = cert.map { normalizedTeamID($0.teamID) } ?? ""
        let teamMatches: Bool
        if certTeam.isEmpty {
            teamMatches = true
        } else {
            teamMatches = certTeam == profileTeam
        }
        let bundleCovered = bundleMatches(pattern: profile.bundleIdentifier, bundleID: bid)
        let contains = cert.flatMap { certificate($0, isContainedIn: profile) }

        var reasons: [String] = []
        if isExpired { reasons.append("已过期") }
        if !teamMatches {
            reasons.append("Team 不匹配（证书 \(certTeam.isEmpty ? "—" : certTeam) / 描述文件 \(profileTeam.isEmpty ? "—" : profileTeam)）")
        }
        if contains == false {
            reasons.append("描述文件不包含所选证书")
        }
        if !bundleCovered {
            let aligned = alignedBundleID(profile: profile, current: bid)
            if isExpired || !teamMatches || contains == false {
                reasons.append("Bundle ID 是 \(profile.bundleIdentifier)，也不匹配 \(bid.isEmpty ? "（空）" : bid)")
            } else {
                reasons.append("Bundle ID 是 \(profile.bundleIdentifier)，签名时会把包名对齐为 \(aligned)")
            }
        }

        var score = 0
        if !isExpired { score += 100 }
        if teamMatches { score += 200 }
        if bundleCovered { score += 500 }
        if profile.bundleIdentifier == bid {
            score += 400
        } else if profile.bundleIdentifier.hasSuffix("*") {
            // 通配前缀越长越精确
            score += profile.bundleIdentifier.count
        }
        if contains == true { score += 80 }
        if profile.isWildcard { score += 10 }

        return SIProfileEvaluation(profile: profile,
                                   isExpired: isExpired,
                                   teamMatches: teamMatches,
                                   bundleMatches: bundleCovered,
                                   containsCertificate: contains,
                                   issueText: reasons.isEmpty ? nil : reasons.joined(separator: "；"),
                                   score: score)
    }

    /// 全部描述文件的评估结果：可签名（含对齐包名后可用）优先，其次无需改包名优先，
    /// 再按评分高者优先，最后到期晚者优先。
    static func evaluations(cert: SICertificate?, profiles: [SIProfile], bundleID: String) -> [SIProfileEvaluation] {
        profiles
            .map { evaluate(profile: $0, cert: cert, bundleID: bundleID) }
            .sorted { a, b in
                if a.canSignWithAlignedBundle != b.canSignWithAlignedBundle { return a.canSignWithAlignedBundle }
                if a.isUsable != b.isUsable { return a.isUsable }
                if a.score != b.score { return a.score > b.score }
                return a.profile.expiry > b.profile.expiry
            }
    }

    /// 不改包名即可直接使用的最佳描述文件（扩展匹配、严格匹配都用它）。
    static func bestProfile(cert: SICertificate?, profiles: [SIProfile], bundleID: String) -> SIProfileEvaluation? {
        evaluations(cert: cert, profiles: profiles, bundleID: bundleID).first { $0.isUsable }
    }

    /// 允许对齐包名后使用的最佳描述文件（同团队、未过期、包含证书）。
    static func bestAlignableProfile(cert: SICertificate?, profiles: [SIProfile], bundleID: String) -> SIProfileEvaluation? {
        evaluations(cert: cert, profiles: profiles, bundleID: bundleID).first { $0.canSignWithAlignedBundle }
    }

    // MARK: - 证书 / 描述文件解析

    /// 未指定证书时优先选「有可用描述文件且未过期」的证书，其次未过期，最后才退回第一张。
    static func resolveCertificate(project: SIProject, index: SIWorkspaceIndex) -> SICertificate? {
        if let id = project.certificateID,
           let selected = index.certificates.first(where: { $0.id == id }) {
            return selected
        }
        guard !index.certificates.isEmpty else { return nil }
        let bid = normalizedBundleID(project.effectiveBundleID)
        let sorted = index.certificates.sorted { a, b in
            if a.isExpired != b.isExpired { return !a.isExpired }
            let aHasProfile = bestAlignableProfile(cert: a, profiles: index.profiles, bundleID: bid) != nil
            let bHasProfile = bestAlignableProfile(cert: b, profiles: index.profiles, bundleID: bid) != nil
            if aHasProfile != bHasProfile { return aHasProfile }
            return a.expiry > b.expiry
        }
        return sorted.first
    }

    /// 解析项目最终使用的描述文件（包含可能需要对齐包名的情形）。
    /// - 项目显式指定了 profileID：返回该描述文件的评估结果（即使不可用），由调用方决定报错文案；
    /// - 未指定：优先严格匹配当前包名，其次同团队可对齐包名的描述文件，都没有则为 nil。
    static func resolveProfile(project: SIProject,
                               cert: SICertificate?,
                               profiles: [SIProfile]) -> (profile: SIProfile?, evaluation: SIProfileEvaluation?, explicit: Bool) {
        let bid = normalizedBundleID(project.effectiveBundleID)
        if let id = project.profileID,
           let selected = profiles.first(where: { $0.id == id }) {
            let ev = evaluate(profile: selected, cert: cert, bundleID: bid)
            return (selected, ev, true)
        }
        if let best = bestAlignableProfile(cert: cert, profiles: profiles, bundleID: bid) {
            return (best.profile, best, false)
        }
        return (nil, nil, false)
    }

    /// 签名前的完整解析：证书、描述文件、实际签名包名。
    /// 解析失败直接抛出带逐份原因与处理步骤的错误，供预检与签名引擎共用。
    static func resolvePlan(project: SIProject, index: SIWorkspaceIndex) throws -> SISigningPlan {
        guard !index.certificates.isEmpty else {
            throw SIError.message("证书库是空的。请先在「证书」页导入带私钥的 .p12 与匹配的 mobileprovision。")
        }
        guard let cert = resolveCertificate(project: project, index: index) else {
            throw SIError.message("没有可用的签名证书。请在「证书」页导入带私钥的 .p12。")
        }
        guard !cert.isExpired else {
            throw SIError.message("证书「\(cert.teamName.isEmpty ? cert.subject : cert.teamName)」已于 \(SICertificate.dateText(cert.expiry)) 过期，请导入当前有效的证书。")
        }
        guard FileManager.default.fileExists(atPath: SIPaths.p12(cert.p12File).path) else {
            throw SIError.message("证书文件已丢失（可能清理过缓存），请重新导入「\(cert.name)」。")
        }
        let rawBID = normalizedBundleID(project.effectiveBundleID)
        guard !rawBID.isEmpty else {
            throw SIError.message("项目 Bundle ID 为空。请编辑项目（编辑应用信息 → Bundle ID）填写正确的包名。")
        }

        let profiles = index.profiles
        if let id = project.profileID,
           let selected = profiles.first(where: { $0.id == id }) {
            let ev = evaluate(profile: selected, cert: cert, bundleID: rawBID)
            guard ev.canSignWithAlignedBundle else {
                throw SIError.message("所选描述文件「\(selected.name)」不可用：\(ev.issueText ?? "不可用")。\n可在项目页把描述文件切回「自动匹配（推荐）」，或重新导入匹配的描述文件。")
            }
            guard FileManager.default.fileExists(atPath: SIPaths.profile(selected.file).path) else {
                throw SIError.message("描述文件文件已丢失（可能清理过缓存），请重新导入「\(selected.name)」。")
            }
            return SISigningPlan(cert: cert,
                                 profile: selected,
                                 evaluation: ev,
                                 originalBundleID: rawBID,
                                 bundleID: alignedBundleID(profile: selected, current: rawBID),
                                 explicitProfile: true)
        }

        if let ev = bestProfile(cert: cert, profiles: profiles, bundleID: rawBID) {
            return try makePlan(cert: cert, evaluation: ev, rawBID: rawBID, explicit: false)
        }
        if let ev = bestAlignableProfile(cert: cert, profiles: profiles, bundleID: rawBID) {
            return try makePlan(cert: cert, evaluation: ev, rawBID: rawBID, explicit: false)
        }
        throw SIError.message(profileFailureMessage(cert: cert, profiles: profiles, bundleID: rawBID))
    }

    private static func makePlan(cert: SICertificate,
                                 evaluation ev: SIProfileEvaluation,
                                 rawBID: String,
                                 explicit: Bool) throws -> SISigningPlan {
        let profile = ev.profile
        guard FileManager.default.fileExists(atPath: SIPaths.profile(profile.file).path) else {
            throw SIError.message("描述文件文件已丢失（可能清理过缓存），请重新导入「\(profile.name)」。")
        }
        return SISigningPlan(cert: cert,
                             profile: profile,
                             evaluation: ev,
                             originalBundleID: rawBID,
                             bundleID: alignedBundleID(profile: profile, current: rawBID),
                             explicitProfile: explicit)
    }

    // MARK: - 文案

    static func daysLeft(to date: Date) -> Int {
        Calendar.current.dateComponents([.day], from: Date(), to: date).day ?? 0
    }

    static func summary(_ profile: SIProfile) -> String {
        let days = daysLeft(to: profile.expiry)
        let expiryText = days < 0 ? "已过期" : "还剩 \(days) 天"
        let wildcard = profile.isWildcard ? "（通配）" : ""
        return "\(profile.bundleIdentifier)\(wildcard) · Team \(profile.teamIdentifier) · \(expiryText)"
    }

    /// 例如 com.hoko20.SLtool -> com.hoko20.*，给用户导入描述文件时的建议。
    static func wildcardHint(for bundleID: String) -> String {
        let bid = normalizedBundleID(bundleID)
        guard let dot = bid.lastIndex(of: ".") else { return "*" }
        return String(bid[..<dot]) + ".*"
    }

    /// 无可用描述文件时的完整诊断：逐份说明原因 + 可执行的处理步骤。
    static func profileFailureMessage(cert: SICertificate?, profiles: [SIProfile], bundleID: String) -> String {
        let bid = normalizedBundleID(bundleID)
        var lines: [String] = []

        if profiles.isEmpty {
            lines.append("没有可用的描述文件：证书库里还没有导入 .mobileprovision。")
        } else {
            lines.append("没有可用于当前证书的有效描述文件（已导入 \(profiles.count) 份）：")
            let evals = evaluations(cert: cert, profiles: profiles, bundleID: bid)
            for ev in evals.prefix(5) {
                lines.append("• \(ev.profile.name)：\(ev.issueText ?? "不可用")")
            }
            if evals.count > 5 {
                lines.append("• …另有 \(evals.count - 5) 份")
            }
        }

        lines.append("")
        lines.append("说明：描述文件的 App ID 与项目包名不一致时，签名器会自动把包名对齐为描述文件的 App ID（显式 App ID 直接使用，通配则保留原包名最后一段），无需手动改包名；上面的原因都是无法通过对齐解决的。")
        lines.append("")
        lines.append("处理方法：")
        var step = 1
        if let cert {
            lines.append("\(step). 确认描述文件的 Team ID 为 \(cert.teamID)、尚未过期，且创建时勾选了这张证书；任一项不满足都需要重新导入或重新申请描述文件。")
        } else {
            lines.append("\(step). 在「证书」页导入带私钥的 .p12 与同团队的 mobileprovision。")
        }
        step += 1
        lines.append("\(step). 只有 .p12 证书不能完成签名，必须同时有同团队且包含该证书的 mobileprovision；把 .p12 与 .mobileprovision 放进同一个 zip 可一次导入。")
        return lines.joined(separator: "\n")
    }

    /// 项目页点「打包签名」前的前置检查。返回 nil 表示可以进入签名流程。
    /// 仅针对「导入的证书 + 签名 IPA」路径；TIPA / 仅改配置 / SLtool 账号签名不在这里拦截。
    /// 直接复用 resolvePlan，保证预检结论与真正签名时的结果一致。
    static func preflightFailure(project: SIProject, index: SIWorkspaceIndex) -> String? {
        guard project.signingSource == .imported,
              !project.configOnlyNoSign,
              project.effectiveExportFormat == .ipa else { return nil }
        do {
            _ = try resolvePlan(project: project, index: index)
            return nil
        } catch {
            if let e = error as? LocalizedError, let desc = e.errorDescription { return desc }
            return error.localizedDescription
        }
    }
}
