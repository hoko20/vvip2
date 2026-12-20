import Foundation

/// 识别「App 被卸载后重装」并清理 Keychain 里上一个安装的账号。
///
/// iOS 卸载 App 只清沙盒，Keychain 会保留。所以重装后「登录 Apple ID」页还会
/// 出现上一个安装的保险库账号——用户会以为软件没删干净。
///
/// 做法：UserDefaults（随沙盒删除）和 Keychain 各存一个安装 ID。
/// 两边不一致（Keychain 有、沙盒没有）就是重装，清掉账号保险库和密码；
/// 证书是故意保留的——重装后复用原证书，避免再占一个 Apple 证书名额。
enum InstallIdentity {
    private static let key = "install.instanceID"

    static func reconcileKeychain() {
        let defaults = UserDefaults.standard
        let current = defaults.string(forKey: key)
        let vaultID = AccountVault.installID()

        var installID: String
        let supportExists = FileManager.default.fileExists(atPath: AppPaths.support.path)
        let legacyReinstall = current == nil
            && vaultID == nil
            && !AccountVault.all().isEmpty
            && !supportExists   // 老版本没存安装 ID；沙盒目录不在 ⇒ 是重装

        // 只有沙盒数据目录也消失了，才算真正的「卸载重装」。
        // 覆盖安装更新时 Application Support 仍在；此时即便 UserDefaults 的安装 ID
        // 丢失/漂移（系统清理偏好、升级写入失败），也绝不能清空保险库和密码——
        // 否则用户「上次登录过、这次更新后」凭据全没，自动续期随之失效，
        // 表现就是账号还在（从授权文件恢复）、但显示未保存密码/已保存账号 0。
        let isReinstall = (vaultID != nil && (current ?? "") != vaultID && !supportExists) || legacyReinstall
        if isReinstall {
            // 有授权文件的账号 = 用户有意在重装后恢复的账号：密码和保险库条目必须一起留。
            // 只清掉没有授权文件的陈旧账号，避免「账号恢复了、密码没了」的半登录状态。
            let keepIDs = AccountArchiveStore.restorableAppleIDs()
            cleanStaleCredentials(keeping: keepIDs)
            installID = UUID().uuidString
            LogStore.shared.info("检测到重新安装：保留 \(keepIDs.count) 个有授权文件的账号凭据，清理其余陈旧账号（证书保留用于续签）")
        } else {
            installID = current ?? vaultID ?? UUID().uuidString
        }
        defaults.set(installID, forKey: key)
        AccountVault.setInstallID(installID)
    }

    /// 按账号清理 Keychain 凭据：只删没有授权文件的账号。
    /// 授权文件还在说明用户要恢复这个账号，它的密码必须一起保留，
    /// 否则冷启动从 Documents 恢复账号后，自动续期会因为「没有保存密码」直接失败。
    private static func cleanStaleCredentials(keeping keepIDs: Set<String>) {
        for entry in AccountVault.all() {
            let id = entry.appleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if keepIDs.contains(id) { continue }
            AccountVault.remove(appleID: entry.appleID)
        }
        for id in CredentialVault.allAppleIDs() where !keepIDs.contains(id) {
            CredentialVault.delete(appleID: id)
        }
    }
}
