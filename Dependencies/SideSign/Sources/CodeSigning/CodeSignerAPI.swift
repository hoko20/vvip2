//
//  CodeSignerAPI.swift
//  SideSign
//
//  Created by Magesh K on 30/08/26.
//  Copyright © 2026 SideSign. All rights reserved.
//

import Foundation
import CodeSignKit

public protocol CodeSignerAPI: Sendable {
    var team: Team { get }
    var keyStore: KeyStore { get }

    func signApp(at appURL: URL, provisioningProfiles profiles: [ProvisioningProfile], progress: Progress?) async throws
}

public extension CodeSignerAPI {
    func signApp(at appURL: URL, provisioningProfiles profiles: [ProvisioningProfile]) async throws {
        try await signApp(at: appURL, provisioningProfiles: profiles, progress: nil)
    }
}

public struct AppBundleSigner: CodeSignerAPI, Sendable {
    public let team: Team
    public let keyStore: KeyStore

    private enum SigningTargetType: CustomStringConvertible {
        case mainAppBundleDirectory
        case mainAppExecutable
        case appExtensionBundle(identifier: String)
        case appExtensionExecutable(identifier: String)
        case framework
        case dylib
        case unmatched

        var description: String {
            switch self {
            case .mainAppBundleDirectory:
                return ".mainAppBundleDirectory"
            case .mainAppExecutable:
                return ".mainAppExecutable"
            case .appExtensionBundle(let id):
                return ".appExtensionBundle('\(id)')"
            case .appExtensionExecutable(let id):
                return ".appExtensionExecutable('\(id)')"
            case .framework:
                return ".framework"
            case .dylib:
                return ".dylib"
            case .unmatched:
                return ".unmatched"
            }
        }
    }

    public init(team: Team, keyStore: KeyStore) {
        self.team = team
        self.keyStore = keyStore
    }

    /// 签名模式：把「续签/安装管线」和「工具页 SignInject」彻底分开，互不干扰。
    private enum SigningMode: Equatable {
        /// 续签 / 安装管线（InstallPipeline → SigningService）：
        /// 保持 0.6.530 原有逻辑——精确 > 最长通配 > 主描述文件兜底；
        /// 不改写、不校验 application-identifier，扩展直接复用宿主描述文件；
        /// 始终写入 embedded.mobileprovision。
        case legacy
        /// 工具页 SignInject（导入证书签名）：
        /// 对齐 LCSign——多描述文件打分、通配 application-identifier 展开、
        /// 显式 App ID 校验（扩展回退宿主描述文件时放行）、自定义 entitlements、
        /// 可选不写入 embedded.mobileprovision。
        case signInject
    }

    /// 原有入口（续签 / 安装管线使用），行为与 0.6.530 完全一致。
    public func signApp(at appURL: URL, provisioningProfiles profiles: [ProvisioningProfile], progress: Progress? = nil) async throws {
        try await performSign(at: appURL,
                              provisioningProfiles: profiles,
                              customEntitlements: nil,
                              embedProvisioningProfile: true,
                              mode: .legacy,
                              progress: progress)
    }

    /// 工具页 SignInject 专用入口：
    /// - 多描述文件按「精确 > 最长通配 > 主描述文件回退（告警）」打分选择；
    /// - 通配描述文件的 application-identifier 展开为 TEAMID.<bundleID>；
    /// - 显式 App ID 与 Bundle ID 不一致时报错（扩展回退主描述文件时放行并告警）；
    /// - 支持主 App 自定义 entitlements（不覆盖身份类字段）；
    /// - embedProvisioningProfile=false 时不写入 embedded.mobileprovision（TrollStore / 无描述文件场景）。
    public func signApp(at appURL: URL,
                        provisioningProfiles profiles: [ProvisioningProfile],
                        customEntitlements: [String: any Sendable]?,
                        embedProvisioningProfile: Bool,
                        progress: Progress? = nil) async throws {
        try await performSign(at: appURL,
                              provisioningProfiles: profiles,
                              customEntitlements: customEntitlements,
                              embedProvisioningProfile: embedProvisioningProfile,
                              mode: .signInject,
                              progress: progress)
    }

    private func performSign(at appURL: URL,
                             provisioningProfiles profiles: [ProvisioningProfile],
                             customEntitlements: [String: any Sendable]?,
                             embedProvisioningProfile: Bool,
                             mode: SigningMode,
                             progress: Progress?) async throws
    {
        debugLog("[SideSign] AppBundleSigner.signApp called")
        verboseLog("[SideSign] URL: \(appURL.path), Profiles: \(profiles.map { "\($0.name) (\($0.bundleIdentifier))" }), mode: \(mode == .legacy ? "legacy" : "signInject"), embedProfile: \(embedProvisioningProfile), customEntitlements: \(customEntitlements?.count ?? 0)")

        guard let appBundle = AppBundle(fileURL: appURL) else {
            debugLog("[SideSign] AppBundleSigner.signApp error: Failed to parse AppBundle")
            verboseLog("[SideSign] Path: \(appURL.path)")
            throw SignerError.invalidApp(cause: "无法解析应用包：\(appURL.path)")
        }

        debugLog("[SideSign] AppBundleSigner.signApp started")
        verboseLog("[SideSign] BundleID: \(appBundle.bundleIdentifier)")

        /// 原有匹配逻辑（0.6.530，续签 / 安装管线）：精确 > 最长通配 > 首份兜底。
        func legacyProfile(for app: AppBundle) -> ProvisioningProfile? {
            let bundleID = app.bundleIdentifier
            // 1. 精确匹配优先
            if let exact = profiles.first(where: { $0.bundleIdentifier == bundleID }) {
                return exact
            }
            // 2. 通配描述文件：com.xxx.* 覆盖其前缀下的主 App 与扩展，取前缀最长（最具体）的一份
            let wildcardMatches = profiles.filter { p in
                guard p.bundleIdentifier.hasSuffix("*") else { return false }
                return bundleID.hasPrefix(String(p.bundleIdentifier.dropLast()))
            }
            if let best = wildcardMatches.max(by: { $0.bundleIdentifier.count < $1.bundleIdentifier.count }) {
                return best
            }
            // 3. 兜底：沿用第一份（兼容旧调用方只传一份 profile 的行为）
            return profiles.first
        }

        /// 工具页 SignInject 的匹配逻辑（对齐 LCSign）：
        /// 打分：精确 = 1000000 + 长度，通配按前缀长度，最长前缀优先；
        /// 都不匹配返回 -1（由调用方回退到主描述文件并明确告警）。
        /// matched = false 表示用的是回退的主描述文件（LCSign 对无匹配描述的扩展同样这么做）。
        func resolveProfileForSignInject(for app: AppBundle) -> (profile: ProvisioningProfile, matched: Bool)? {
            let bundleID = app.bundleIdentifier
            let scored = profiles.map { ($0, Self.profileMatchScore($0, bundleID: bundleID)) }
            if let best = scored.filter({ $0.1 >= 0 }).max(by: { $0.1 < $1.1 }) {
                let kind = best.1 >= 1_000_000 ? "exact" : "wildcard"
                verboseLog("[SideSign] Profile match for '\(bundleID)': \(best.0.name) (\(best.0.bundleIdentifier)) score=\(best.1) [\(kind)]")
                return (best.0, true)
            }
            if let fallback = profiles.first {
                verboseLog("[SideSign] WARNING: No provisioning profile matches Bundle ID '\(bundleID)'; falling back to main profile '\(fallback.name)' (\(fallback.bundleIdentifier)) like LCSign does. The extension keeps the main profile's entitlements.")
                debugLog("[SideSign] Profile fallback for '\(bundleID)' -> '\(fallback.bundleIdentifier)'")
                return (fallback, false)
            }
            return nil
        }

        func resolve(for app: AppBundle) -> (profile: ProvisioningProfile, matched: Bool)? {
            switch mode {
            case .legacy:
                return legacyProfile(for: app).map { ($0, true) }
            case .signInject:
                return resolveProfileForSignInject(for: app)
            }
        }

        var entitlementsByURL: [URL: String] = [:]

        func prepare(_ app: AppBundle, applyCustomEntitlements: Bool) throws {
            verboseLog("[SideSign] AppBundleSigner.prepare started for: \(app.bundleIdentifier)")

            guard let resolved = resolve(for: app) else {
                debugLog("[SideSign] AppBundleSigner.prepare error: Missing provisioning profile")
                verboseLog("[SideSign] BundleID: \(app.bundleIdentifier)")
                throw SignerError.missingProvisioningProfile(bundleIdentifier: app.bundleIdentifier)
            }
            let matchedProfile = resolved.profile
            let profileMatchedBundle = resolved.matched

            var filteredEntitlements = matchedProfile.entitlements
            verboseLog("[SideSign] Original profile entitlements: \(filteredEntitlements)")

            let applicationEntitlements = app.entitlements

            for (key, _) in filteredEntitlements {
                if let applicationValue = applicationEntitlements[key] {
                    if key == "keychain-access-groups" {
                        guard let groups = applicationValue as? [String] else {
                            verboseLog("[SideSign] The app's keychain-access-groups entitlement is not an array of strings.")
                            continue
                        }

                        filteredEntitlements[key] = try groups.map { group in
                            guard let separator = group.firstIndex(of: ".") else {
                                debugLog("[SideSign] The keychain access group does not contain a Team ID prefix")
                                verboseLog("[SideSign] Group: '\(group)'")
                                throw SignerError.invalidApp(cause: "钥匙串访问组「\(group)」缺少 Team ID 前缀。")
                            }
                            return matchedProfile.teamIdentifier + group[separator...]
                        }
                    }
                } else if key != "application-identifier"               &&
                          key != "com.apple.developer.team-identifier"  &&
                          key != "get-task-allow"
                {
                    filteredEntitlements.removeValue(forKey: key)
                }
            }

            // 工具页 SignInject 专属逻辑：通配展开 / 显式 App ID 校验 / 自定义 entitlements。
            // 续签 / 安装管线（legacy）完全跳过这里，保持 0.6.530 原有行为。
            if mode == .signInject {
                // application-identifier：通配描述文件展开为 TEAMID.<bundleID>；
                // 显式 App ID 必须与 TEAMID.<bundleID> 完全一致，否则签名产物装机校验必然失败。
                let teamID = matchedProfile.teamIdentifier
                let expectedAppID = "\(teamID).\(app.bundleIdentifier)"

                func resolveAppID(_ raw: String) throws -> String {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.contains("*") {
                        let prefix: String
                        if trimmed == "*" {
                            prefix = ""
                        } else if trimmed.hasSuffix("*") {
                            prefix = String(trimmed.dropLast())
                        } else if let star = trimmed.firstIndex(of: "*") {
                            prefix = String(trimmed[..<star])
                        } else {
                            prefix = trimmed
                        }
                        if trimmed == "*" || expectedAppID.hasPrefix(prefix) {
                            verboseLog("[SideSign] application-identifier: \(trimmed) <- wildcard profile, expanded to \(expectedAppID)")
                            return expectedAppID
                        }
                        verboseLog("[SideSign] WARNING: wildcard application-identifier '\(trimmed)' does not cover '\(expectedAppID)'; left as-is")
                        return trimmed
                    }
                    guard trimmed == expectedAppID else {
                        if !profileMatchedBundle {
                            // 扩展没有匹配的描述文件，沿用主描述文件（与 LCSign 的
                            // "No selected provisioning profile matches Bundle ID: %s, using the main profile" 一致）：
                            // entitlements 原样保留主 App 的 application-identifier，不中断签名。
                            verboseLog("[SideSign] WARNING: Bundle '\(app.bundleIdentifier)' has no matching profile; using main profile '\(matchedProfile.name)' with its entitlements unchanged (application-identifier='\(trimmed)').")
                            return trimmed
                        }
                        throw SignerError.invalidApp(cause: "描述文件「\(matchedProfile.name)」的 App ID 为 \(trimmed)，但应用需要 \(expectedAppID)。请导入覆盖包名「\(app.bundleIdentifier)」的描述文件或通配描述文件；若这是带扩展（PlugIns）的应用，也可以在安装时选「移除扩展安装」或在「项目配置」开启「移除所有扩展」。")
                    }
                    return trimmed
                }

                for key in ["application-identifier", "com.apple.application-identifier"] {
                    if let raw = filteredEntitlements[key] as? String {
                        filteredEntitlements[key] = try resolveAppID(raw)
                    }
                }

                // 自定义 entitlements 只合并到主 App，且不覆盖由描述文件决定的身份字段。
                if applyCustomEntitlements, let custom = customEntitlements {
                    for (key, value) in custom where !Self.protectedEntitlementKeys.contains(key) {
                        filteredEntitlements[key] = value
                    }
                    verboseLog("[SideSign] Merged custom entitlements for \(app.bundleIdentifier): \(custom.keys.sorted())")
                }
            }

            verboseLog("[SideSign] Filtered entitlements for signing: \(filteredEntitlements)")

            let plist = try PropertyListSerialization.data(
                fromPropertyList: filteredEntitlements,
                format: .xml,
                options: 0
            )

            guard let string = String(data: plist, encoding: .utf8) else {
                debugLog("[SideSign] AppBundleSigner.prepare error: Failed to convert plist data to XML string")
                throw SignerError.unknown(cause: "无法把 entitlements 转成 XML。")
            }

            verboseLog("[SideSign] Prepared Entitlements XML for \(app.bundleIdentifier):\n\(string)")
            entitlementsByURL[app.fileURL.resolvingSymlinksInPath()] = string

            let profileURL = app.fileURL.appendingPathComponent("embedded.mobileprovision")
            if mode == .signInject && !embedProvisioningProfile {
                if FileManager.default.fileExists(atPath: profileURL.path) {
                    try? FileManager.default.removeItem(at: profileURL)
                }
                verboseLog("[SideSign] Skipping embedded.mobileprovision for \(app.bundleIdentifier) (removeEmbedded enabled)")
            } else {
                verboseLog("[SideSign] Writing mobileprovision to: \(profileURL.path)")
                try matchedProfile.data.write(to: profileURL)
            }
        }

        do {
            try prepare(appBundle, applyCustomEntitlements: true)

            for ext in appBundle.appExtensions {
                verboseLog("[SideSign] Found app extension: \(ext.bundleIdentifier) at \(ext.fileURL.path)")
                try prepare(ext, applyCustomEntitlements: false)
            }

            let keyData = try keyStore.exportP12()

            verboseLog("[SideSign] Invoking CodeSigner.sign for appPath: \(appBundle.fileURL.path)")
            try CodeSigner.sign(
                appPath: appBundle.fileURL.path,
                keyData: keyData,
                entitlementProvider: { path in
                    let normPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
                    let appResolved = appBundle.fileURL.resolvingSymlinksInPath()

                    let targetType: SigningTargetType
                    let xml: String

                    if normPath.isEmpty {
                        targetType = .mainAppBundleDirectory
                        xml = entitlementsByURL[appResolved] ?? ""
                    } else {
                        let url: URL = normPath.hasPrefix("/") ? URL(fileURLWithPath: normPath) : appBundle.fileURL.appendingPathComponent(normPath)
                        let resolved = url.resolvingSymlinksInPath()

                        if resolved == appResolved {
                            targetType = .mainAppBundleDirectory
                            xml = entitlementsByURL[appResolved] ?? ""
                        } else if let matchedExt = appBundle.appExtensions.first(where: { ext in
                            let extResolved = ext.fileURL.resolvingSymlinksInPath()
                            return resolved == extResolved ||
                                   resolved.path.hasPrefix(extResolved.path + "/") ||
                                   resolved.lastPathComponent == extResolved.lastPathComponent ||
                                   resolved.deletingPathExtension().lastPathComponent == extResolved.deletingPathExtension().lastPathComponent
                        }) {
                            let extResolved = matchedExt.fileURL.resolvingSymlinksInPath()
                            if resolved == extResolved {
                                targetType = .appExtensionBundle(identifier: matchedExt.bundleIdentifier)
                            } else {
                                targetType = .appExtensionExecutable(identifier: matchedExt.bundleIdentifier)
                            }
                            xml = entitlementsByURL[extResolved] ?? ""
                        } else if resolved.pathExtension.lowercased() == "framework" || resolved.path.contains(".framework") {
                            targetType = .framework
                            xml = ""
                        } else if resolved.pathExtension.lowercased() == "dylib" || resolved.lastPathComponent.hasSuffix(".dylib") {
                            targetType = .dylib
                            xml = ""
                        } else if resolved.deletingLastPathComponent() == appResolved ||
                                  resolved.path.hasPrefix(appResolved.path + "/") {
                            targetType = .mainAppExecutable
                            xml = entitlementsByURL[appResolved] ?? ""
                        } else {
                            targetType = .unmatched
                            xml = ""
                        }
                    }

                    let xmlStatus = xml.isEmpty ? "none" : "present (\(xml.count) bytes)"
                    verboseLog("[SideSign] AppBundleSigner entitlementProvider queried path: '\(path)' [Type: \(targetType)], xml: \(xmlStatus)")
                    return xml
                },
                progress: {
                    progress?.completedUnitCount += 1
                }
            )

            debugLog("[SideSign] AppBundleSigner.signApp completed successfully")
            verboseLog("[SideSign] App URL: \(appURL.path)")
        } catch {
            debugLog("[SideSign] AppBundleSigner.signApp failed with error: \(error)")
            throw error
        }
    }

    /// 描述文件匹配打分（与 LCSign 的匹配策略一致）：
    /// 精确相等 = 1000000 + Bundle ID 长度；通配 `prefix*` = 前缀长度；不匹配 = -1。
    static func profileMatchScore(_ profile: ProvisioningProfile, bundleID: String) -> Int {
        let pattern = profile.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let bid = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty, !bid.isEmpty else { return -1 }
        if pattern == bid { return 1_000_000 + bid.count }
        if pattern.hasSuffix("*") {
            let prefix = String(pattern.dropLast())
            if prefix.isEmpty { return 0 }
            if bid.hasPrefix(prefix) { return prefix.count }
        }
        return -1
    }

    /// 自定义 entitlements 不能覆盖的身份字段（由 Team ID + 描述文件决定）。
    private static let protectedEntitlementKeys: Set<String> = [
        "application-identifier",
        "com.apple.application-identifier",
        "com.apple.developer.team-identifier",
        "get-task-allow"
    ]
}
