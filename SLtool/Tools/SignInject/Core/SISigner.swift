import Foundation
import ZIPFoundation
import SideSign

/// 签名注入流水线：解包 → 改配置 → 静态注入 dylib → 独立签名 → 打包 → 安装。
///
/// 签名身份默认来自工具自己导入的 P12 + 描述文件（AppBundleSigner 只需要
/// Team + KeyStore + ProvisioningProfile，全程不碰 SLtool 账号或 Apple 登录）。
/// 备用路径可改用 SLtool 自身账号重签（由 SISltoolFallback 提供）。
@MainActor
final class SISigner: ObservableObject {
    static let shared = SISigner()

    @Published private(set) var stage: SIStage = .unpack
    @Published private(set) var detail: String = ""
    @Published private(set) var running = false
    @Published var errorText: String?
    /// 本次签名过程的结构化日志，供过程页实时展示（对齐 LCSign）。
    @Published private(set) var logs: [SILogEntry] = []

    private var entryBusy = false
    private var logStart = Date()
    private init() {}

    /// 记录一条带耗时的日志。elapsed 为距本次任务开始的秒数。
    private func log(_ category: SILogCategory, _ message: String) {
        let elapsed = Date().timeIntervalSince(logStart)
        let line = String(format: "%.1fs", elapsed)
        logs.append(SILogEntry(time: Date(), category: category, message: "\(message)  (\(line))"))
    }

    // MARK: - 对外入口

    /// 签名并打包（不安装）。返回产物 IPA。
    func sign(project: SIProject, workspace: SIWorkspace) async throws -> URL {
        try begin()
        defer { end() }
        do {
            return try await run(project: project, workspace: workspace)
        } catch {
            let text = Self.friendly(error)
            errorText = text
            // 失败原因必须进入结构化日志：过程页只读 logs，若只写 errorText，
            // 用户会在失败页看到日志停在最后一步（如「证书」）却不知道为何失败。
            log(.system, "签名失败：\(text)")
            workspace.updateProject({ $0.lastError = text }, id: project.id)
            LogStore.shared.error("[SignInject] 签名失败 \(project.effectiveName)：\(text)")
            throw SIError.message(text)
        }
    }

    /// 把一个已签好的 IPA 安装到设备。供签名过程页完成后单独点「安装」复用。
    func installIPA(_ ipa: URL, bundleID: String) async throws {
        guard !running else { throw SIError.message("签名进行中，请等它结束") }
        running = true
        defer { running = false }
        advance(.install, "准备设备通道…")

        guard let pairing = PairingService.shared.current else {
            throw SIError.message("还没有配对文件。请先在 SLtool 的「设置 → 配对」导入，签名注入只读取它，不会修改。")
        }
        let settings = (try? Store.shared.read(Settings.self, from: "settings")) ?? Settings()

        // 隧道预检：原生安装链路要求本机回环隧道已就绪
        if !(await SLNativeInstaller.probeTunnel()) {
            throw SIError.message("本地回环隧道未就绪。请打开 LocalDevVPN 并保持连接后重试。")
        }

        advance(.install, "连接设备…")
        _ = try await DeviceService.shared.connect(pairing: pairing, settings: settings)
        let data = try await Task.detached(priority: .userInitiated) {
            // mmap 映射代替整包匿名内存，削掉安装时的峰值内存（大 IPA 可差数百 MB）。
            try Data(contentsOf: ipa, options: .mappedIfSafe)
        }.value
        advance(.install, "安装中…")
        try await DeviceService.shared.install(ipaData: data, bundleID: bundleID)
        log(.system, "安装完成 \(bundleID)")
        LogStore.shared.info("[SignInject] 安装完成 \(bundleID)")
    }

    // MARK: - 主流程

    private func run(project: SIProject, workspace: SIWorkspace) async throws -> URL {
        let fm = FileManager.default
        guard workspace.sourceExists(project) else {
            throw SIError.message("源 IPA 已丢失（可能清理过缓存），请重新导入")
        }
        // 三条出口（统一以 effectiveExportFormat 判断，避免 UI/产物不一致）：
        //    - 正常签名（effectiveExportFormat=.ipa 且非 configOnlyNoSign）
        //    - 仅修改配置不签名（configOnlyNoSign）：跳过签名、剥掉失效旧签名，产出未签名 IPA
        //    - TIPA 免签（exportFormat=.tipa）：剥签名，产出 TIPA
        let noSign = project.configOnlyNoSign || project.effectiveExportFormat == .tipa

        // 先解析签名方案（证书 + 描述文件 + 实际包名），再改写 Info.plist。
        // 描述文件 App ID 与项目包名不同时，这里给出要对齐后的包名，配置改写与签名必须用同一个值。
        var importedPlan: SISigningPlan?
        if !noSign && project.signingSource == .imported {
            importedPlan = try SISigningMatcher.resolvePlan(project: project, index: workspace.index)
        }
        let targetBundleID = importedPlan?.bundleID ?? project.effectiveBundleID

        log(.system, "任务 打包签名")
        log(.system, "项目 \(project.effectiveName)")
        log(.system, "包名 \(targetBundleID)")
        if let plan = importedPlan, plan.aligned {
            log(.system, "包名对齐 \(plan.originalBundleID) → \(plan.bundleID)（描述文件 \(plan.profile.name) 的 App ID 为 \(plan.profile.bundleIdentifier)）")
        }
        log(.system, "版本 \(project.version.isEmpty ? "沿用原值" : project.version)")

        let work = SIPaths.work.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        // 1. 解包
        advance(.unpack, "解包 IPA…")
        let unpacked = work.appendingPathComponent("unpacked", isDirectory: true)
        try await Task.detached(priority: .userInitiated) {
            try fm.unzipItem(at: SIPaths.sourceIPA(project.id), to: unpacked)
        }.value
        guard let appURL = await Self.findApp(in: unpacked) else {
            throw SIError.message("IPA 结构不正确（缺少 Payload/*.app）")
        }
        log(.ipa, "解包完成，找到 \(appURL.lastPathComponent)")

        // 2. 改配置（包名使用签名方案解析出的 targetBundleID，含对齐后的包名）
        advance(.configure, "改写应用配置…")
        let configNotes = try Self.applyConfiguration(project, bundleID: targetBundleID, appURL: appURL)
        for note in configNotes { log(.injector, note) }

        if project.removeExtensions {
            try Self.stripExtensions(in: appURL)
            log(.injector, "已移除所有扩展（PlugIns）")
        }

        // 3. 注入 dylib
        let activeDylibs = project.dylibs.filter { $0.enabled && workspace.dylibExists($0) }
        if project.useLoadControl {
            // LoadControl：只把 SILoader 注入主程序 Mach-O，插件放进 Frameworks 由 Loader 运行时加载。
            advance(.inject, "装配 LoadControl（\(activeDylibs.count) 个插件）…")
            try await Self.installLoadControl(project, dylibs: activeDylibs, appURL: appURL)
        } else if !activeDylibs.isEmpty {
            advance(.inject, "注入 \(activeDylibs.count) 个 dylib…")
            try await Self.inject(activeDylibs, appURL: appURL)
        }
        if project.dylibs.isEmpty || activeDylibs.isEmpty {
            log(.injector, "没有启用的插件，跳过注入")
        }
        // 修复文件导入：注入独立的 FileImportFix dylib，强制文件选择器走复制模式。
        if project.fixFileImport {
            advance(.inject, "注入 FileImportFix（修复文件导入）…")
            try Self.installFileImportFix(appURL: appURL)
            log(.injector, "已注入 FileImportFix")
        }

        // 4. 签名。
        if !noSign {
            advance(.sign, "正在签名…")
            switch project.signingSource {
            case .imported:
                guard let plan = importedPlan else {
                    throw SIError.message("缺少签名方案，请重试")
                }
                let (customEntitlements, entitlementsNote) = Self.loadCustomEntitlements(project: project)
                if let entitlementsNote { log(.signer, entitlementsNote) }
                try await signWithImported(plan: plan, workspace: workspace, project: project,
                                           customEntitlements: customEntitlements, appURL: appURL)
            case .sltool:
                try await SISltoolFallback.sign(appURL: appURL, project: project)
            }

            // 4.5 备用：签名完成后再用 SLtool 自身证书重签一次
            if workspace.index.useSLtoolResign, project.signingSource != .sltool {
                advance(.sign, "备用：用 SLtool 自身证书重签…")
                try await SISltoolFallback.sign(appURL: appURL, project: project)
            }
        } else if project.configOnlyNoSign {
            advance(.sign, "仅修改配置：跳过签名，移除旧签名…")
            Self.stripSignature(in: appURL)
        } else {
            advance(.sign, "TIPA 免签：移除旧签名…")
            Self.stripSignature(in: appURL)
        }

        // 移除 Embedded：不保留 embedded.mobileprovision（TrollStore / 越狱环境常用）。
        if project.removeEmbedded {
            Self.removeEmbeddedProfiles(in: appURL)
            log(.signer, "已移除 embedded.mobileprovision（不嵌入描述文件）")
        }

        // 5. 打包。实际格式以 effectiveExportFormat 为准（configOnlyNoSign 强制 .ipa）
        let format: SIExportFormat = project.effectiveExportFormat
        advance(.package, format == .tipa ? "打包 TIPA…" : "打包 IPA…")
        let output = SIPaths.output(for: project)
        if fm.fileExists(atPath: output.path) { try fm.removeItem(at: output) }
        let zipLevel = Self.compressionLevel(for: project.compressionLevel)
        log(.ipa, "压缩级别 \(project.compressionLevel.title)")
        try await Task.detached(priority: .userInitiated) {
            try fm.zipDirectory(at: unpacked, to: output, compressionLevel: zipLevel)
        }.value
        let outSize = (try? output.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard outSize > 0 else {
            throw SIError.message("打包结果为空，请重试")
        }
        log(.ipa, "打包完成 \(output.lastPathComponent)（\(outSize / 1024) KB）")
        log(.system, "全部完成")

        workspace.updateProject({ p in
            p.lastOutputIPA = output.lastPathComponent
            p.lastSignedAt = Date()
            p.lastError = nil
            // 按描述文件对齐包名后，把对齐结果写回项目，后续界面与安装使用的就是真实包名。
            if let plan = importedPlan, plan.aligned {
                p.bundleID = plan.bundleID
            }
        }, id: project.id)
        LogStore.shared.info("[SignInject] \(format.title) 打包完成 \(project.effectiveName)")
        return output
    }

    /// TIPA 免签：删除 app bundle 上的签名产物。注入/改写 Mach-O 后旧签名必然失效，
    /// 留着反而可能让越狱环境误判；删掉后由目标环境自行签名或用 TrollStore 安装。
    private static func stripSignature(in appURL: URL) {
        let fm = FileManager.default
        let plugins = appURL.appendingPathComponent("PlugIns", isDirectory: true)
        var candidates: [URL] = [appURL]
        if let entries = try? fm.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil) {
            candidates.append(contentsOf: entries.filter { $0.pathExtension.lowercased() == "appex" })
        }
        for bundle in candidates {
            let codeSig = bundle.appendingPathComponent("_CodeSignature", isDirectory: true)
            if fm.fileExists(atPath: codeSig.path) { try? fm.removeItem(at: codeSig) }
            let embedded = bundle.appendingPathComponent("embedded.mobileprovision")
            if fm.fileExists(atPath: embedded.path) { try? fm.removeItem(at: embedded) }
        }
    }

    // MARK: - 独立证书签名

    private func signWithImported(plan: SISigningPlan,
                                  workspace: SIWorkspace,
                                  project: SIProject,
                                  customEntitlements: [String: any Sendable]?,
                                  appURL: URL) async throws {
        let cert = plan.cert
        let profileRecord = plan.profile
        let bundleID = plan.bundleID
        log(.signer, "证书 \(cert.teamName.isEmpty ? cert.subject : cert.teamName)")

        guard FileManager.default.fileExists(atPath: SIPaths.p12(cert.p12File).path) else {
            throw SIError.message("证书文件已丢失（可能清理过缓存），请重新导入 \(cert.name)")
        }
        log(.signer, "读取证书私钥…")
        let p12 = try await Task.detached(priority: .userInitiated) {
            try Data(contentsOf: SIPaths.p12(cert.p12File))
        }.value
        let keyStore: KeyStore
        do {
            keyStore = try await Task.detached(priority: .userInitiated) {
                try KeyStore(p12Data: p12, password: cert.password)
            }.value
        } catch {
            throw SIError.message("证书私钥解密失败（密码不对或文件损坏）：\(error.localizedDescription)")
        }
        log(.signer, "私钥校验通过")

        let wildcardTag = profileRecord.isWildcard ? "（通配）" : ""
        log(.signer, "描述文件 \(profileRecord.name) · \(profileRecord.bundleIdentifier)\(wildcardTag) · Team \(profileRecord.teamIdentifier)")
        if plan.aligned {
            log(.signer, "包名对齐 \(plan.originalBundleID) → \(bundleID)")
        }

        guard FileManager.default.fileExists(atPath: SIPaths.profile(profileRecord.file).path) else {
            throw SIError.message("描述文件已丢失（可能清理过缓存），请重新导入 \(profileRecord.name)")
        }
        let profileData = try await Task.detached(priority: .userInitiated) {
            try Data(contentsOf: SIPaths.profile(profileRecord.file))
        }.value
        let profile: ProvisioningProfile
        do {
            profile = try await Task.detached(priority: .userInitiated) {
                try ProvisioningProfile(data: profileData)
            }.value
        } catch {
            throw SIError.message("描述文件解析失败：\(error.localizedDescription)")
        }

        // 以描述文件内的真实字段再校验一次，防止索引元数据与文件内容不一致。
        let certTeam = SISigningMatcher.normalizedTeamID(cert.teamID)
        let profileTeam = SISigningMatcher.normalizedTeamID(profile.teamIdentifier)
        guard certTeam == profileTeam else {
            throw SIError.message("描述文件 Team 不匹配：证书 Team 为 \(cert.teamID)，描述文件「\(profileRecord.name)」Team 为 \(profile.teamIdentifier)。请导入同一 Team 的描述文件。")
        }
        guard SISigningMatcher.bundleMatches(pattern: profile.bundleIdentifier, bundleID: bundleID) else {
            let liveAligned = SISigningMatcher.alignedBundleID(profile: profileRecord, current: plan.originalBundleID)
            throw SIError.message("描述文件内容与导入记录不一致：文件里覆盖 \(profile.bundleIdentifier)，按记录对齐后的包名是 \(bundleID)（应为 \(liveAligned)）。请重新导入描述文件「\(profileRecord.name)」后再试。")
        }

        // 证书必须是描述文件 DeveloperCertificates 里列出的证书之一，否则装包时会校验失败。
        let profileCertificates = profile.certificates
        if profileCertificates.isEmpty {
            log(.signer, "提示：未能读取描述文件内的证书列表，跳过证书包含校验")
        } else if !profileCertificates.contains(where: {
            $0.serialNumberHex.caseInsensitiveCompare(keyStore.certificate.serialNumberHex) == .orderedSame
        }) {
            throw SIError.message("描述文件「\(profileRecord.name)」不包含当前签名证书（\(cert.subject)）。请使用同一 Team 且创建时勾选了这张证书的描述文件，或改用描述文件包含的证书。")
        } else {
            log(.signer, "描述文件证书校验通过")
        }

        // 扩展（PlugIns/*.appex）需要各自匹配的描述文件。
        // 主描述文件是通配并覆盖扩展时直接沿用；否则为每个扩展找精确/通配的可用描述文件。
        var signingProfiles: [ProvisioningProfile] = [profile]
        var includedProfileIDs: Set<UUID> = [profileRecord.id]
        let extensionIDs = Self.extensionBundleIDs(in: appURL)
        for extID in extensionIDs where !SISigningMatcher.bundleMatches(pattern: profileRecord.bundleIdentifier, bundleID: extID) {
            guard let extRecord = SISigningMatcher.bestProfile(cert: cert,
                                                               profiles: workspace.index.profiles,
                                                               bundleID: extID)?.profile else {
                log(.signer, "提示：扩展 \(extID) 没有匹配的描述文件，将沿用主描述文件；若安装失败请导入覆盖该扩展的 mobileprovision，或开启「移除所有扩展」")
                continue
            }
            if includedProfileIDs.contains(extRecord.id) { continue }
            guard FileManager.default.fileExists(atPath: SIPaths.profile(extRecord.file).path) else {
                log(.signer, "提示：扩展描述文件 \(extRecord.name) 文件已丢失，将沿用主描述文件")
                continue
            }
            do {
                let extData = try Data(contentsOf: SIPaths.profile(extRecord.file))
                let extProfile = try ProvisioningProfile(data: extData)
                let extCerts = extProfile.certificates
                if !extCerts.isEmpty,
                   !extCerts.contains(where: {
                       $0.serialNumberHex.caseInsensitiveCompare(keyStore.certificate.serialNumberHex) == .orderedSame
                   }) {
                    log(.signer, "提示：扩展描述文件 \(extRecord.name) 不包含当前证书，将沿用主描述文件")
                    continue
                }
                signingProfiles.append(extProfile)
                includedProfileIDs.insert(extRecord.id)
                log(.signer, "扩展描述文件 \(extRecord.name) → \(extID)")
            } catch {
                log(.signer, "提示：扩展描述文件 \(extRecord.name) 解析失败（\(error.localizedDescription)），将沿用主描述文件")
            }
        }

        log(.signer, "执行签名…")

        // 签名器只用 team.identifier 生成 entitlements 前缀（application-identifier /
        // com.apple.developer.team-identifier），type 不参与签名，取 organization 即可。
        let team = Team(identifier: cert.teamID, name: cert.teamName, type: .organization, account: nil)
        let signer = AppBundleSigner(team: team, keyStore: keyStore)
        if let customEntitlements, !customEntitlements.isEmpty {
            log(.signer, "合并自定义 Entitlements \(customEntitlements.count) 项（身份字段由描述文件决定）")
        }
        if project.removeEmbedded {
            log(.signer, "不写入 embedded.mobileprovision")
        }
        do {
            try await signer.signApp(at: appURL,
                                     provisioningProfiles: signingProfiles,
                                     customEntitlements: customEntitlements,
                                     embedProvisioningProfile: !project.removeEmbedded)
        } catch {
            throw SIError.message("代码签名失败：\(error.localizedDescription)")
        }
        log(.signer, "代码签名完成\(plan.aligned ? "（包名 \(bundleID)）" : "")")
        LogStore.shared.info("[SignInject] 使用导入证书 \(cert.serial) 签名\(plan.aligned ? "，包名对齐为 \(bundleID)" : "")")
    }

    /// 读取包内 PlugIns/*.appex 的 CFBundleIdentifier，用于匹配各自的描述文件。
    private static func extensionBundleIDs(in appURL: URL) -> [String] {
        let fm = FileManager.default
        let plugins = appURL.appendingPathComponent("PlugIns", isDirectory: true)
        guard let entries = try? fm.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil) else { return [] }
        var ids: [String] = []
        for appex in entries where appex.pathExtension.lowercased() == "appex" {
            guard let data = try? Data(contentsOf: appex.appendingPathComponent("Info.plist")),
                  let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
                  let bid = info["CFBundleIdentifier"] as? String,
                  !bid.isEmpty else { continue }
            ids.append(bid)
        }
        return ids
    }

    // MARK: - 配置改写

    @discardableResult
    private static func applyConfiguration(_ project: SIProject, bundleID: String, appURL: URL) throws -> [String] {
        var notes: [String] = []
        let plistURL = appURL.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              var info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else {
            throw SIError.message("无法读取 Info.plist")
        }
        // bundleID 是签名方案解析后的最终包名（可能已按描述文件 App ID 对齐），
        // 不能用 project.effectiveBundleID，否则 Info.plist 与描述文件会对不上。
        let targetBundleID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !targetBundleID.isEmpty {
            info["CFBundleIdentifier"] = targetBundleID
        }
        if !project.displayName.isEmpty {
            info["CFBundleDisplayName"] = project.displayName
        }
        if !project.version.isEmpty {
            info["CFBundleShortVersionString"] = project.version
        }
        if !project.build.isEmpty {
            info["CFBundleVersion"] = project.build
        }

        // ---- LCSign 对齐：信息改写类开关，全部落到 Info.plist ----

        // 开启文件访问：在「文件」App 直接访问应用文档
        if project.enableFileAccess {
            info["UIFileSharingEnabled"] = true
            info["LSSupportsOpeningDocumentsInPlace"] = true
            notes.append("已开启文件访问")
        } else {
            info.removeValue(forKey: "UIFileSharingEnabled")
            info.removeValue(forKey: "LSSupportsOpeningDocumentsInPlace")
        }

        // 移除应用跳转：删掉 CFBundleURLTypes，避免自签 App 抢占已装应用的 URL Scheme
        if project.removeURLSchemes {
            info.removeValue(forKey: "CFBundleURLTypes")
            notes.append("已移除 URL Scheme 配置")
        }

        // 修复深色图标：禁掉 iOS 18 的图标自动深色/浅色变体切换
        if project.fixDarkIcon {
            info["UIDesignRequiresCompatibility"] = true
            notes.append("已开启深色图标兼容声明")
        }

        // 修复白色图标：重写图标引用为包内真实图片，去掉对 Assets.car 图标名的依赖
        if project.fixWhiteIcon, let note = fixWhiteIcon(in: appURL, info: &info) {
            notes.append(note)
        }

        // 游戏模式声明
        switch project.gameMode {
        case .keep: break
        case .on:
            info["GCSupportsGameMode"] = true
            notes.append("已声明游戏模式：开启")
        case .off:
            info["GCSupportsGameMode"] = false
            notes.append("已声明游戏模式：关闭")
        }

        // 最低系统版本：仅当用户指定时覆盖
        if !project.minOSVersion.isEmpty {
            info["MinimumOSVersion"] = project.minOSVersion
            notes.append("最低系统版本 \(project.minOSVersion)")
        }

        // 移除 Watch：删除 Watch App / WatchPlaceholder 目录，并清理 Info.plist 里残留的
        // Watch 组件配置（对齐 LCSign：即使没有 Watch 目录也会清残留配置）。
        if project.removeWatch {
            var changed = removeWatch(in: appURL)
            for key in ["WKWatchKitApp", "WKOnlyWatchApp", "WKCompanionAppBundleIdentifier", "WKAppBundleIdentifier"]
            where info[key] != nil {
                info.removeValue(forKey: key)
                changed = true
            }
            if changed {
                notes.append("已移除 Watch 内容与残留配置")
            }
        }

        let out = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try out.write(to: plistURL, options: .atomic)

        // 主程序改名后，扩展标识要保持「主 id + 后缀」前缀关系，否则 installd 拒绝。
        if !targetBundleID.isEmpty {
            alignExtensions(in: appURL, hostID: targetBundleID)
        }
        return notes
    }

    /// CFBundleIconFiles 里的每个条目都能在包里找到对应图片（含 @2x/@3x 变体）时视为有效。
    private static func iconReferencesAreValid(_ info: [String: Any], in appURL: URL) -> Bool {
        guard let names = info["CFBundleIconFiles"] as? [String], !names.isEmpty else { return false }
        let fm = FileManager.default
        let exts = ["png", "jpg", "jpeg"]
        for name in names where !name.isEmpty {
            let base = (name as NSString).deletingPathExtension
            var found = false
            for ext in exts {
                let candidates = ["\(base).\(ext)", "\(base)@2x.\(ext)", "\(base)@3x.\(ext)"]
                if candidates.contains(where: { fm.fileExists(atPath: appURL.appendingPathComponent($0).path) }) {
                    found = true
                    break
                }
            }
            if !found { return false }
        }
        return true
    }

    /// 修复白色图标：桌面图标变白通常是因为重签后系统按 CFBundleIconName 去 Assets.car
    /// 找图标失败。这里把图标引用改写成包内实际存在的图片文件名（去掉 @2x/@3x 与扩展名），
    /// 同时清掉 CFBundleIconName，让系统直接读包内 PNG。
    /// 若现有 CFBundleIconFiles 已全部指向包内真实图片则跳过（对齐 LCSign）。
    private static func fixWhiteIcon(in appURL: URL, info: inout [String: Any]) -> String? {
        if iconReferencesAreValid(info, in: appURL) { return nil }
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: appURL,
                                                        includingPropertiesForKeys: [.isRegularFileKey],
                                                        options: [.skipsHiddenFiles]) else { return nil }
        let imageExts: Set<String> = ["png", "jpg", "jpeg"]
        var iconBases: [String] = []
        var otherBases: [String] = []
        for url in entries where imageExts.contains(url.pathExtension.lowercased()) {
            let raw = url.deletingPathExtension().lastPathComponent
            let base = raw
                .replacingOccurrences(of: "@2x", with: "")
                .replacingOccurrences(of: "@3x", with: "")
            let lower = base.lowercased()
            if lower.contains("appicon") || lower.hasPrefix("icon") || lower.contains("icon") {
                iconBases.append(base)
            } else {
                otherBases.append(base)
            }
        }
        var bases = Array(Set(iconBases)).sorted()
        if bases.isEmpty { bases = Array(Set(otherBases)).sorted() }
        guard !bases.isEmpty else { return nil }

        info["CFBundleIconFiles"] = bases
        info.removeValue(forKey: "CFBundleIconName")
        for key in ["CFBundleIcons", "CFBundleIcons~ipad"] {
            if var icons = info[key] as? [String: Any] {
                if var primary = icons["CFBundlePrimaryIcon"] as? [String: Any] {
                    primary["CFBundleIconFiles"] = bases
                    primary.removeValue(forKey: "CFBundleIconName")
                    icons["CFBundlePrimaryIcon"] = primary
                } else {
                    icons["CFBundlePrimaryIcon"] = ["CFBundleIconFiles": bases]
                }
                info[key] = icons
            }
        }
        return "已修复白色图标（重写 \(bases.count) 个图标引用）"
    }

    /// 删除 Watch 相关目录。返回是否真的删了东西。
    @discardableResult
    private static func removeWatch(in appURL: URL) -> Bool {
        let fm = FileManager.default
        var removed = false
        for name in ["Watch", "WatchPlaceholder"] {
            let dir = appURL.appendingPathComponent(name, isDirectory: true)
            if fm.fileExists(atPath: dir.path) {
                try? fm.removeItem(at: dir)
                removed = true
                LogStore.shared.info("[SignInject] 已移除 \(name) 目录")
            }
        }
        return removed
    }

    /// 读取项目自定义 entitlements（plist 字典）。返回 (字典, 说明文字)。
    private static func loadCustomEntitlements(project: SIProject) -> ([String: any Sendable]?, String?) {
        let url = SIPaths.customEntitlements(project.id)
        guard FileManager.default.fileExists(atPath: url.path) else { return (nil, nil) }
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dict = plist as? [String: Any],
              !dict.isEmpty else {
            return (nil, "提示：自定义 Entitlements 文件无法读取或为空，已跳过")
        }
        // Swift 不允许 `as? any Sendable`（marker protocol 不能条件转换），
        // 这里按 plist 的值类型显式递归转换，遇到不支持的类型直接跳过该键。
        var sendable: [String: any Sendable] = [:]
        for (key, value) in dict {
            if let converted = sendableEntitlementValue(value) {
                sendable[key] = converted
            }
        }
        guard !sendable.isEmpty else {
            return (nil, "提示：自定义 Entitlements 含不支持的值类型，已跳过")
        }
        return (sendable, "读取自定义 Entitlements \(sendable.count) 项（\(project.customEntitlementsName ?? url.lastPathComponent)）")
    }

    /// 把 PropertyListSerialization 解出的值转成 Sendable（String / Data / Date / Bool / Int / Double / Array / Dictionary）。
    private static func sendableEntitlementValue(_ value: Any) -> (any Sendable)? {
        switch value {
        case let v as String:
            return v
        case let v as Data:
            return v
        case let v as Date:
            return v
        case let n as NSNumber:
            let type = String(cString: n.objCType)
            if type == "c" || type == "B" {
                return n.boolValue
            }
            if type == "f" || type == "d" {
                return n.doubleValue
            }
            return Int(n.int64Value)
        case let arr as [Any]:
            var out: [any Sendable] = []
            out.reserveCapacity(arr.count)
            for item in arr {
                guard let converted = sendableEntitlementValue(item) else { return nil }
                out.append(converted)
            }
            return out
        case let sub as [String: Any]:
            var out: [String: any Sendable] = [:]
            for (key, item) in sub {
                guard let converted = sendableEntitlementValue(item) else { return nil }
                out[key] = converted
            }
            return out
        default:
            return nil
        }
    }

    /// 不嵌入描述文件：删除主 App 与 PlugIns 下各 appex 的 embedded.mobileprovision。
    private static func removeEmbeddedProfiles(in appURL: URL) {
        let fm = FileManager.default
        var bundles: [URL] = [appURL]
        let plugins = appURL.appendingPathComponent("PlugIns", isDirectory: true)
        if let entries = try? fm.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil) {
            bundles.append(contentsOf: entries.filter { $0.pathExtension.lowercased() == "appex" })
        }
        for bundle in bundles {
            let embedded = bundle.appendingPathComponent("embedded.mobileprovision")
            if fm.fileExists(atPath: embedded.path) { try? fm.removeItem(at: embedded) }
        }
    }

    /// 修复文件导入：把内置 SIFileImportFix.dylib 复制进 Frameworks 并注入主程序。
    private static func installFileImportFix(appURL: URL) throws {
        guard let dylib = SIPaths.bundledFileImportFix,
              FileManager.default.fileExists(atPath: dylib.path) else {
            throw SIError.message("当前安装包不含 FileImportFix。请用带 FileImportFix 的最新版重试，或关闭「修复文件导入」")
        }
        let fm = FileManager.default
        let frameworks = appURL.appendingPathComponent("Frameworks", isDirectory: true)
        try fm.createDirectory(at: frameworks, withIntermediateDirectories: true)
        let dst = frameworks.appendingPathComponent("SIFileImportFix.dylib")
        if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
        try fm.copyItem(at: dylib, to: dst)
        guard let exec = mainExecutable(appURL: appURL) else {
            throw SIError.message("找不到主程序可执行文件，无法注入 FileImportFix")
        }
        var errBuf = [CChar](repeating: 0, count: 512)
        let rc = "@executable_path/Frameworks/SIFileImportFix.dylib".withCString { lp in
            exec.path.withCString { p in
                si_inject_dylib(p, lp, 0, &errBuf, Int32(errBuf.count))
            }
        }
        if rc < 0 {
            let msg = String(cString: errBuf)
            throw SIError.message("注入 FileImportFix 失败：\(msg.isEmpty ? "代码 \(rc)" : msg)")
        }
    }

    /// 压缩级别映射到 SideSign 的 libdeflate 压缩等级（1 / 6 / 9）。
    private static func compressionLevel(for level: SICompressionLevel) -> FileManager.CompressionLevel {
        switch level {
        case .fast: return .fastest
        case .balanced: return .standard
        case .best: return .maximum
        }
    }

    private static func alignExtensions(in appURL: URL, hostID: String) {
        let fm = FileManager.default
        let plugins = appURL.appendingPathComponent("PlugIns", isDirectory: true)
        guard let entries = try? fm.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil) else { return }
        for appex in entries where appex.pathExtension.lowercased() == "appex" {
            let plistURL = appex.appendingPathComponent("Info.plist")
            guard let d = try? Data(contentsOf: plistURL),
                  var info = (try? PropertyListSerialization.propertyList(from: d, format: nil)) as? [String: Any] else { continue }
            let suffix = appex.deletingPathExtension().lastPathComponent
            info["CFBundleIdentifier"] = "\(hostID).\(suffix)"
            if let out = try? PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0) {
                try? out.write(to: plistURL, options: .atomic)
            }
        }
    }

    private static func stripExtensions(in appURL: URL) throws {
        let fm = FileManager.default
        let plugins = appURL.appendingPathComponent("PlugIns", isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil) else { return }
        for item in items where item.pathExtension.lowercased() == "appex" {
            try? fm.removeItem(at: item)
        }
    }

    // MARK: - 静态注入

    private static func inject(_ dylibs: [SIDylibRef], appURL: URL) async throws {
        let fm = FileManager.default
        let frameworks = appURL.appendingPathComponent("Frameworks", isDirectory: true)
        try fm.createDirectory(at: frameworks, withIntermediateDirectories: true)

        // 先把所有 dylib 复制进 Frameworks（主程序与扩展共用这一份）
        for ref in dylibs {
            let src = SIPaths.dylib(ref.fileName)
            let dst = frameworks.appendingPathComponent(ref.fileName)
            try await Task.detached(priority: .userInitiated) {
                if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
                try fm.copyItem(at: src, to: dst)
            }.value
        }

        // 收集目标 Mach-O：主程序 +（按需）扩展的可执行文件
        var targets: [(url: URL, loadPath: String)] = []
        if let exec = Self.mainExecutable(appURL: appURL) {
            let mains = dylibs.filter { $0.target == .main || $0.target == .all }
            for ref in mains { targets.append((exec, ref.loadPath)) }
        }
        let needsExt = dylibs.contains { $0.target == .extensions || $0.target == .all }
        if needsExt {
            let plugins = appURL.appendingPathComponent("PlugIns", isDirectory: true)
            if let exts = try? fm.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil) {
                for appex in exts where appex.pathExtension.lowercased() == "appex" {
                    guard let exec = Self.mainExecutable(appURL: appex) else { continue }
                    for ref in dylibs where ref.target == .extensions || ref.target == .all {
                        // appex 的 @executable_path 是 .app/PlugIns/x.appex/，
                        // 回两级到 .app/ 再进 Frameworks。
                        let path = "@executable_path/../../Frameworks/\(ref.fileName)"
                        targets.append((exec, path))
                    }
                }
            }
        }

        // 每个 (目标, dylib) 组合调用 C 注入器。注入是原地写，只改 load commands。
        try await Task.detached(priority: .userInitiated) {
            var errBuf = [CChar](repeating: 0, count: 512)
            for (url, loadPath) in targets {
                errBuf = [CChar](repeating: 0, count: 512)
                let rc = url.path.withCString { p in
                    loadPath.withCString { lp in
                        si_inject_dylib(p, lp, 0, &errBuf, Int32(errBuf.count))
                    }
                }
                if rc < 0 {
                    let msg = String(cString: errBuf)
                    throw SIError.message("注入 \(URL(fileURLWithPath: loadPath).lastPathComponent) 到 \(url.lastPathComponent) 失败：\(msg.isEmpty ? "代码 \(rc)" : msg)")
                }
            }
        }.value
    }

    // MARK: - LoadControl 装配

    /// 复制 loader + 插件进 Frameworks，写运行时配置，只把 loader 注入主程序 Mach-O。
    private static func installLoadControl(_ project: SIProject,
                                           dylibs: [SIDylibRef],
                                           appURL: URL) async throws {
        guard let loader = SIPaths.bundledLoader,
              FileManager.default.fileExists(atPath: loader.path) else {
            throw SIError.message("当前安装包不含 LoadControl loader。请用带 loader 的最新版签名注入工具重新签名，或关闭 LoadControl 用经典注入。")
        }

        let fm = FileManager.default
        let frameworks = appURL.appendingPathComponent("Frameworks", isDirectory: true)
        try fm.createDirectory(at: frameworks, withIntermediateDirectories: true)

        // 1. loader 本体
        let loaderDst = frameworks.appendingPathComponent("SILoader.dylib")
        if fm.fileExists(atPath: loaderDst.path) { try fm.removeItem(at: loaderDst) }
        try fm.copyItem(at: loader, to: loaderDst)

        // 2. 插件（按 order 排序写配置）
        let ordered = dylibs.sorted { $0.order < $1.order }
        for ref in ordered {
            let src = SIPaths.dylib(ref.fileName)
            let dst = frameworks.appendingPathComponent(ref.fileName)
            if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
            try fm.copyItem(at: src, to: dst)
        }

        // 3. 运行时配置
        var config = SILoaderConfig()
        config.crashSelfHeal = project.crashSelfHeal
        config.plugins = ordered.map {
            SILoaderPlugin(fileName: $0.fileName,
                           enabled: $0.enabled,
                           order: $0.order,
                           target: $0.target.rawValue,
                           autoDisabled: false)
        }
        let encoder = JSONEncoder()
        let data = (try? encoder.encode(config)) ?? Data("{\"plugins\":[]}".utf8)
        try data.write(to: appURL.appendingPathComponent("SILoaderConfig.json"), options: .atomic)

        // 4. 只注入 loader 到主程序
        guard let exec = mainExecutable(appURL: appURL) else {
            throw SIError.message("找不到主程序可执行文件，无法装配 LoadControl")
        }
        try await Task.detached(priority: .userInitiated) {
            var errBuf = [CChar](repeating: 0, count: 512)
            let rc = "@executable_path/Frameworks/SILoader.dylib".withCString { lp in
                exec.path.withCString { p in
                    si_inject_dylib(p, lp, 0, &errBuf, Int32(errBuf.count))
                }
            }
            if rc < 0 {
                let msg = String(cString: errBuf)
                throw SIError.message("注入 LoadControl loader 失败：\(msg.isEmpty ? "代码 \(rc)" : msg)")
            }
        }.value
    }

    private static func mainExecutable(appURL: URL) -> URL? {
        guard let infoData = try? Data(contentsOf: appURL.appendingPathComponent("Info.plist")),
              let info = (try? PropertyListSerialization.propertyList(from: infoData, format: nil)) as? [String: Any],
              let name = info["CFBundleExecutable"] as? String, !name.isEmpty else { return nil }
        let url = appURL.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private static func findApp(in directory: URL) async -> URL? {
        let payload = directory.appendingPathComponent("Payload", isDirectory: true)
        let contents = (try? FileManager.default.contentsOfDirectory(at: payload,
                                                                     includingPropertiesForKeys: nil,
                                                                     options: [.skipsHiddenFiles])) ?? []
        return contents.first { $0.pathExtension.lowercased() == "app" }
    }

    // MARK: - 工具

    private func begin() throws {
        guard !entryBusy else { throw SIError.message("已有签名任务在进行，请等它结束") }
        entryBusy = true
        running = true
        errorText = nil
        logStart = Date()
        logs = []
        log(.system, "新任务开始")
    }

    private func end() {
        entryBusy = false
        running = false
        // 保留最后的 stage/detail，过程页据此定位失败发生在哪一步、渲染失败进度条。
        // running=false 后首页 toast 不再展示，故不会造成误导。
    }

    private func advance(_ next: SIStage, _ text: String) {
        stage = next
        detail = text
        let category: SILogCategory
        switch next {
        case .unpack, .package: category = .ipa
        case .configure, .inject: category = .injector
        case .sign: category = .signer
        case .install: category = .system
        }
        log(category, text.replacingOccurrences(of: "…", with: ""))
        LogStore.shared.info("[SignInject][\(next.title)] \(text)")
    }

    static func friendly(_ error: Error) -> String {
        if let e = error as? LocalizedError, let desc = e.errorDescription { return desc }
        return error.localizedDescription
    }
}
