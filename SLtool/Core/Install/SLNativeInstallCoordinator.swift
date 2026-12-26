import Foundation
import SwiftUI

/// 商店原生安装的统一入口与进度状态。
/// 原生引擎的 C 回调在后台线程触发，这里统一切回主线程更新 SwiftUI 进度条，
/// 并把「隧道预检 → 配对文件 → 上传 → 系统安装 → 结果 banner」收敛到一处，
/// 供下载任务详情页、详情页和自动安装共用。
@MainActor
final class SLNativeInstallCoordinator: ObservableObject {
    static let shared = SLNativeInstallCoordinator()

    @Published private(set) var activeURL: URL?
    @Published private(set) var activeName: String?
    @Published private(set) var phaseText = ""
    @Published private(set) var fraction: Double = 0
    @Published private(set) var isInstalling = false

    private init() {}

    @discardableResult
    func install(package: URL, bundleID: String, name: String, model: AppModel) async -> Bool {
        guard !isInstalling else {
            model.banner = "已有安装任务进行中，请稍候"
            return false
        }
        guard await SLNativeInstaller.probeTunnel() else {
            model.banner = SLNativeInstaller.tunnelHint
            return false
        }
        guard let pairing = model.pairing else {
            model.banner = "请先导入 RPPairing 远程配对文件"
            return false
        }
        guard SLNativeInstaller.isAvailable else {
            model.banner = "当前构建不含原生安装组件，请在设置里改用重签安装或重新构建"
            return false
        }
        guard SLNativeInstaller.isSystemVersionSupported() else {
            model.banner = "原生安装需要 iOS 17.4 及以上"
            return false
        }
        let pairingFile: URL
        do {
            pairingFile = try SLNativeInstaller.preparePairingFile(pairing.content)
        } catch {
            model.banner = "准备配对文件失败：\(error.localizedDescription)"
            return false
        }
        let resolvedID = bundleID.isEmpty ? (try? IPAPreflight.readBundleID(package)) ?? "" : bundleID

        activeURL = package
        activeName = name
        phaseText = "连接设备"
        fraction = 0
        isInstalling = true
        model.banner = "\(name) 正在原生安装，请保持 LocalDevVPN 连接…"
        defer {
            isInstalling = false
            activeURL = nil
            activeName = nil
            phaseText = ""
            fraction = 0
        }

        do {
            let outcome = try await SLNativeInstaller.install(
                package: package,
                bundleID: resolvedID,
                pairingFile: pairingFile
            ) { phase in
                // C 回调在原生安装线程，切回主线程更新进度 UI。
                Task { @MainActor in SLNativeInstallCoordinator.shared.apply(phase: phase) }
            }
            model.banner = outcome.upgraded ? "\(name) 已升级安装" : "\(name) 原生安装完成"
            return true
        } catch {
            model.banner = "原生安装失败：\(error.localizedDescription)"
            return false
        }
    }

    private func apply(phase: SLNativeInstaller.Phase) {
        guard isInstalling else { return }
        switch phase {
        case .connecting:
            phaseText = "连接设备"
            fraction = 0
        case .uploading(let value):
            phaseText = "上传 IPA"
            fraction = min(0.8, max(0, value) * 0.8)
        case .installing(let value):
            phaseText = "系统安装中"
            fraction = 0.8 + min(0.2, max(0, value) * 0.2)
        }
    }
}

/// 按商店设置里的「安装方式」统一分派：原生 / 重签 / OTA 备用。
@MainActor
enum StoreInstallDispatcher {
    static func install(package: URL,
                        bundleID: String,
                        name: String,
                        model: AppModel,
                        presentOTA: (() -> Void)? = nil) async {
        switch model.settings.storeInstallMethod {
        case .native:
            _ = await SLNativeInstallCoordinator.shared.install(
                package: package, bundleID: bundleID, name: name, model: model
            )
        case .resign:
            do {
                try await model.install(ipa: package)
            } catch {
                model.banner = "重签安装失败：\(error.localizedDescription)"
            }
        case .ota:
            let gateway = StoreSettingsStore.shared.settings.otaManifestGateway
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard gateway.hasPrefix("https://"),
                  let url = URL(string: gateway), url.host != nil else {
                model.banner = "OTA 备用未启用，请先在「商店设置 → 安装方式」填写 https manifest 网关"
                return
            }
            if let presentOTA {
                presentOTA()
            } else {
                model.banner = "OTA 备用安装需手动触发，请到「下载任务」点安装"
            }
        }
    }
}
