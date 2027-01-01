import Foundation
import SideSign

/// 把解包后的 .app 用本地证书 + 描述文件重新签名。
///
/// 只服务于「续签 / 安装」管线（InstallPipeline），与工具页 SignInject 的 IPA 签名互相独立：
/// - 这里必须走 SideSign 的旧入口 `signApp(at:provisioningProfiles:)`（legacy 模式，0.6.530 行为：
///   精确 > 最长通配 > 主描述文件兜底；不校验 application-identifier；扩展直接复用宿主描述文件）。
/// - 不要改成带 customEntitlements / embedProvisioningProfile 的新入口（那是 SignInject 专用的
///   LCSign 严格模式：显式 App ID 强校验，会误伤「扩展复用宿主描述文件」的续签/安装包）。
final class SigningService {
    static let shared = SigningService()

    func sign(appURL: URL, team: Team, keyStore: KeyStore, profiles: [ProvisioningProfile]) async throws {
        let signer = AppBundleSigner(team: team, keyStore: keyStore)
        try await signer.signApp(at: appURL, provisioningProfiles: profiles)
        LogStore.shared.info("签名完成 \(appURL.lastPathComponent)")
    }
}