import Foundation
import SideSign

/// 2FA 是否已触发的门闩。进入验证后禁止任何认证层网络重试：
/// 重试会重跑整个 authenticate、再次要验证码，并把 UI 的 continuation 搞乱。
private final class TwoFactorGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    func mark() { lock.lock(); entered = true; lock.unlock() }
    var isEntered: Bool { lock.lock(); defer { lock.unlock() }; return entered }
}

/// Apple ID 登录、2FA、团队列表。
final class AuthService {
    static let shared = AuthService()

    private var portal = DeveloperPortal()

    /// 单次登录的链路计数：定位"这次登录打了几次请求 / 2FA 回调"，不跨次累加。
    private final class AuthMetrics: @unchecked Sendable {
        private let lock = NSLock()
        private var requests = 0
        private var twoFactors = 0
        func bumpRequest() { lock.lock(); requests += 1; lock.unlock() }
        func bumpTwoFactor() { lock.lock(); twoFactors += 1; lock.unlock() }
        func snapshot() -> (Int, Int) { lock.lock(); defer { lock.unlock() }; return (requests, twoFactors) }
    }

    func signIn(appleID: String,
                password: String,
                settings: Settings,
                verification: DeveloperPortal.VerificationHandler?,
                onAuthRetry: (() -> Void)? = nil) async throws -> (account: Account, session: Session) {
        let trimmed = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SLToolError.message("请输入 Apple ID") }
        guard !password.isEmpty else { throw SLToolError.message("请输入密码") }

        var anisette = try await AnisetteService.shared.fetch(settings: settings, scope: .login, forceFresh: true)
        portal = Self.makePortal(settings: settings)
        let gate = TwoFactorGate()
        let metrics = AuthMetrics()
        let guardedVerification: DeveloperPortal.VerificationHandler? = verification.map { base in
            { request in
                gate.mark()
                metrics.bumpTwoFactor()
                return try await base(request)
            }
        }

        func attempt(_ data: AnisetteData) async throws -> AuthSession {
            metrics.bumpRequest()
            return try await Self.withNetworkRetry("Apple 登录", canRetry: { !gate.isEntered }) {
                try await portal.authenticate(appleID: trimmed,
                                              password: password,
                                              anisetteData: data,
                                              xcodeVersion: settings.xcodeVersion,
                                              verificationHandler: guardedVerification)
            }
        }

        LogStore.shared.info("开始登录 \(trimmed)（Xcode \(settings.xcodeVersion)）")
        // -20970 只自动重试一次：旧设备身份可能是在全零序列号（"0" / C02000000000）
        // 下配置的，统一改用 C02000010000 后需要重新 provisioning 一份新身份；
        // 第二次仍 -20970 说明不是旧身份问题，立即停止，避免反复打 Apple。
        var retriedAfter20970 = false
        while true {
            do {
                let auth = try await attempt(anisette)
                // 记下这张 GrandSlam 票据绑定在哪台 Anisette 设备身份上：
                // 之后续期刷新票据必须用同一 machineID，否则会被 Apple 判 -29004。
                AnisetteService.shared.recordTicketIdentity(appleID: trimmed,
                                                            machineID: auth.session.anisetteData.machineID)
                let (requests, callbacks) = metrics.snapshot()
                LogStore.shared.info("登录成功：\(auth.account.appleID) · 认证请求 \(requests) 次 / 2FA 回调 \(callbacks) 次")
                return (auth.account, auth.session)
            } catch {
                // -20970：Apple 在密码校验前拒绝设备身份/序列号，尚未进入 2FA。
                // 此时丢弃该节点旧 ADI 并用新序列号重新配置，再试一次。
                if Self.serverErrorCode(error) == -20970, !retriedAfter20970, !gate.isEntered {
                    retriedAfter20970 = true
                    LogStore.shared.warn("登录被 Apple 以 -20970 拒绝（设备身份/序列号不被接受），重置该节点身份后重试一次")
                    AnisetteService.shared.resetLoginIdentity()
                    do {
                        anisette = try await AnisetteService.shared.fetch(settings: settings,
                                                                          scope: .login,
                                                                          forceFresh: true)
                        continue
                    } catch let fetchError {
                        LogStore.shared.warn("重置设备身份后获取 Anisette 失败：\(fetchError.localizedDescription)")
                        throw Self.localize(fetchError)
                    }
                }
                // 不再自动换 Anisette 重跑：重跑必然再次触发 2FA，既重置了用户刚输的验证码，
                // 又让 UI 的 continuation 收到"验证请求已更新"。把决定权交还用户，由失败卡片的
                // 「重试登录」显式重置设备身份后重新走一遍，行为可预期。
                if Self.isAuthRetryable(error) {
                    let (requests, callbacks) = metrics.snapshot()
                    LogStore.shared.warn("Apple 暂时拒绝本次认证（认证请求 \(requests) 次 / 2FA 回调 \(callbacks) 次），交由用户重试：\(error.localizedDescription)")
                    if let onAuthRetry { await MainActor.run { onAuthRetry() } }
                } else {
                    LogStore.shared.error("登录失败：\(error.localizedDescription)")
                }
                throw Self.localize(error)
            }
        }
    }

    func teams(for account: Account, session: Session) async throws -> [Team] {
        let list = try await portal.fetchTeams(for: account, session: session)
        LogStore.shared.info("获取到 \(list.count) 个团队")
        return list
    }

    func refreshAccount(session: Session) async throws -> Account {
        try await portal.fetchAccount(session: session)
    }

    /// 校验已保存的会话。
    ///
    /// 用 `.verify` scope 复用 5 分钟内的 Anisette：Apple 容忍小时级时间戳偏差，
    /// 短时复用是安全的，还能避开节点抖动。scope 隔离保证不会拿到登录/续期那几份
    /// 已被拒绝过的数据。真正的省请求手段在上层（`AppModel.renewedAccount` 的节流）。
    func verify(account: Account, session: Session, settings: Settings) async throws -> (account: Account, session: Session) {
        portal = Self.makePortal(settings: settings)
        // 与续期一致：以票据绑定的 machineID 为准，避免 session 里的 anisette
        // 被历史操作换成别的节点身份后校验被 Apple 误判 1100。
        var reference = session.anisetteData
        if let bound = AnisetteService.shared.ticketMachineID(for: account.appleID) {
            let current = reference.machineID.trimmingCharacters(in: .whitespacesAndNewlines)
            if current.caseInsensitiveCompare(bound) != .orderedSame {
                LogStore.shared.warn("校验：会话里的 Anisette 身份与登录票据绑定的不一致，按票据绑定的身份对齐")
                reference.machineID = bound
            }
        }
        let anisette = try await AnisetteService.shared.fetch(settings: settings,
                                                              scope: .verify,
                                                              matching: reference)

        var renewed = session
        renewed.anisetteData = anisette

        do {
            let fresh = try await Self.withNetworkRetry("账号授权校验") {
                try await portal.fetchAccount(session: renewed)
            }
            // 老版本升级上来还没有记录过「票据绑定的设备身份」：这次校验用这份 anisette
            // 真的通过了 Apple，就把它记为锚点，之后续期不用先失败一次 -29004 再自愈。
            if AnisetteService.shared.ticketMachineID(for: account.appleID) == nil {
                AnisetteService.shared.recordTicketIdentity(appleID: account.appleID,
                                                            machineID: renewed.anisetteData.machineID)
            }
            LogStore.shared.info("会话校验通过：\(fresh.appleID)")
            return (fresh, renewed)
        } catch {
            LogStore.shared.warn("会话校验失败：\(error.localizedDescription)")
            throw Self.localize(error)
        }
    }

    /// 令牌过期时的统一续期入口。
    ///
    /// 顺序对齐 Gnoix / SideStore：
    ///   1. **长效票据**（`idmsToken + sk + c`）直接换新 App Token —— 0 密码、0 SRP、0 2FA，
    ///      后台和快捷指令都能完成；
    ///   2. 票据缺失或被 Apple 拒绝，才降级用本机保存的密码静默重登；
    ///   3. 两者都不行，再把「需要重新验证」交给界面。
    func renew(account: Account, session: Session, settings: Settings) async throws -> (account: Account, session: Session) {
        portal = Self.makePortal(settings: settings)

        // 续期要用的设备身份锚点：优先取「票据绑定时记录的 machineID」，
        // 因为 session.anisetteData 可能已被历史操作换成了别的节点身份。
        // 拿错身份去刷新 GrandSlam 票据，Apple 会直接判 -29004 environment mismatch。
        var reference = session.anisetteData
        if let bound = AnisetteService.shared.ticketMachineID(for: account.appleID) {
            let current = reference.machineID.trimmingCharacters(in: .whitespacesAndNewlines)
            if current.caseInsensitiveCompare(bound) != .orderedSame {
                LogStore.shared.warn("会话里的 Anisette 身份与登录票据绑定的不一致，按票据绑定的身份重新对齐")
                reference.machineID = bound
            }
        }

        // ★ 根因修复（对齐 SideStore / LS 二合一）：
        // 一份 Anisette 一旦参与过一次失败的认证，Apple 会把「这次设备指纹 + 认证会话」
        // 临时拉黑，后续 -22411 / -22410 都是对同一份指纹的连环拒绝。旧实现把同一份
        // anisette 从预检一直用到票据、密码重登，且被拒后仍留在 5 分钟缓存里，
        // 于是「快捷指令续签」连续失败；而手动「校验」走 .verify 那份没被污染的指纹，
        // 成功后再 applySession 落盘新会话，续签才恢复正常——这正是用户看到的现象。
        //
        // 现在：每一步认证失败且判定为「指纹被拒」时，丢弃这份指纹并换新的一份重试一次。
        // 只在失败时换，正常路径零额外请求；不清磁盘 ADI（不重新 provisioning），
        // 所以后台续签不依赖「必须连上节点」，失败换指纹也不要求用户输入验证码。
        func freshAnisette() async throws -> AnisetteData {
            try await AnisetteService.shared.fetch(settings: settings,
                                                    scope: .renew,
                                                    forceFresh: true,
                                                    matching: reference)
        }
        func isFingerprintRejected(_ error: Error) -> Bool {
            guard let code = Self.serverErrorCode(error) else { return false }
            // -22411 是 Apple 的限流（SideSign GrandSlamAuthErrorCodes.rateLimited），
            // 不是「指纹被拒」。限流期间换指纹 = 再打一次认证，只会把窗口越推越长。
            return code == -22421 || code == -22410
        }

        // 续期用的 Anisette 必须与登录时同一台设备身份（machineID）。
        // 否则刷新 GrandSlam 票据会被 Apple 判 -29004 environment mismatch——
        // 这正是「开了 VPN 能检测节点，但续期/登录仍报环境不匹配」的根因。
        var identityAligned = true
        var anisette: AnisetteData
        do {
            anisette = try await AnisetteService.shared.fetch(settings: settings,
                                                              scope: .renew,
                                                              matching: reference)
        } catch let mismatch as AnisetteService.IdentityMismatch {
            identityAligned = false
            if CredentialVault.credential(for: account.appleID) == nil {
                LogStore.shared.warn("续期时设备身份与登录时不一致，且本机没有保存该账号的密码：\(mismatch.localizedDescription)")
                throw mismatch
            }
            LogStore.shared.warn("续期时设备身份与登录时不一致：跳过票据刷新，改用本机保存的密码重新登录并重新绑定设备")
            anisette = try await AnisetteService.shared.fetch(settings: settings, scope: .renew)
        }

        if identityAligned {
            // 1) 先用「Anisette + 原令牌」真校验一次（对齐手动「校验」）。
            //    探活只试一次：失败立刻降级，不在同一份指纹上反复送检。
            //    若判定为指纹被拒，换新指纹再校验一次——即使用户没手动点校验也能自愈。
            var probe = session
            probe.anisetteData = anisette
            do {
                let stillValid = try await Self.withNetworkRetry("令牌续期预检", attempts: 1) {
                    try await portal.fetchAccount(session: probe)
                }
                LogStore.shared.info("令牌预检通过（新 Anisette）：原令牌仍有效，跳过重登，无需验证码")
                return (stillValid, probe)
            } catch {
                // 限流：立刻停止，别再往下打票据/密码认证（那只会继续消耗配额、延长窗口）。
                if Self.isRateLimited(error) {
                    LogStore.shared.warn("令牌预检命中 Apple 限流（-22411），停止后续认证请求")
                    throw Self.rateLimitError()
                }
                LogStore.shared.warn("令牌续期预检未通过，继续票据/密码重登：\(error.localizedDescription)")
                // 只对真正的指纹拒绝（-22421/-22410）换指纹重试。
                // 1100（session has expired）不在这里：换指纹救不了真过期，只会多打一次
                // 认证请求、加速 Apple 限流，随后照常降级票据/密码链路即可。
                if isFingerprintRejected(error) {
                    AnisetteService.shared.discardRejected(scope: .renew)
                    if let fresh = try? await freshAnisette() {
                        anisette = fresh
                        var retry = session
                        retry.anisetteData = fresh
                        do {
                            let stillValid = try await Self.withNetworkRetry("令牌续期预检(换指纹)", attempts: 1) {
                                try await portal.fetchAccount(session: retry)
                            }
                            LogStore.shared.info("令牌预检通过（换指纹后）：原令牌仍有效，无需验证码")
                            return (stillValid, retry)
                        } catch {
                            LogStore.shared.warn("换指纹后令牌预检仍未通过，继续票据/密码重登：\(error.localizedDescription)")
                        }
                    }
                }
            }
        }

        // 2) 长效票据续期：免密码、免验证码。票据刷新同样带指纹，被拒就换一份同身份重试一次。
        var ticketFailure: String?
        if identityAligned, session.hasGrandSlamTicket {
            do {
                let renewed = try await Self.withNetworkRetry("长效票据续期") {
                    try await portal.refreshSession(session,
                                                    anisetteData: anisette,
                                                    xcodeVersion: settings.xcodeVersion)
                }
                LogStore.shared.info("长效票据续期成功（免密码、免验证码）")
                AnisetteService.shared.recordTicketIdentity(appleID: account.appleID,
                                                            machineID: renewed.anisetteData.machineID)
                return (account, renewed)
            } catch {
                // 限流：票据刷新返回 -22411 时不再换指纹重试，也不再降级密码重登。
                if Self.isRateLimited(error) {
                    LogStore.shared.warn("长效票据续期命中 Apple 限流（-22411），停止后续认证请求")
                    throw Self.rateLimitError()
                }
                if Self.isEnvironmentMismatch(error) {
                    ticketFailure = "Apple 判定当前 Anisette 设备环境与票据绑定的不一致（-29004）"
                    LogStore.shared.warn("长效票据续期被判环境不匹配（-29004），降级为密码重登：\(error.localizedDescription)")
                } else {
                    ticketFailure = error.localizedDescription
                    LogStore.shared.warn("长效票据续期失败，降级为密码重登：\(error.localizedDescription)")
                }
                // -29004（环境不匹配）也换一份同身份的新 OTP 再试一次：
                // 节点上的旧数据可能已过期或被 Apple 判环境漂移，同身份刷新后常能直接通过。
                if isFingerprintRejected(error) || Self.isEnvironmentMismatch(error) || AuthService.isSessionExpired(error) {
                    AnisetteService.shared.discardRejected(scope: .renew)
                    if let fresh = try? await freshAnisette() {
                        anisette = fresh
                        do {
                            let renewed = try await Self.withNetworkRetry("长效票据续期(换指纹)") {
                                try await portal.refreshSession(session,
                                                                anisetteData: fresh,
                                                                xcodeVersion: settings.xcodeVersion)
                            }
                            LogStore.shared.info("长效票据续期成功（换指纹后）")
                            AnisetteService.shared.recordTicketIdentity(appleID: account.appleID,
                                                                        machineID: renewed.anisetteData.machineID)
                            return (account, renewed)
                        } catch {
                            LogStore.shared.warn("换指纹后长效票据续期仍失败：\(error.localizedDescription)")
                        }
                    }
                }
            }
        }

        // 只允许用「当前账号自己的」密码静默重登：多账号保险库里若当前账号没存密码、
        // 别的账号存了，load(preferredAppleID:) 会回退到别的账号，等于把会话悄悄切成另一个 Apple ID。
        guard let saved = CredentialVault.credential(for: account.appleID) else {
            if let ticketFailure {
                // 有长效票据但不被 Apple 接受（-29004 等）：与「没有票据」区分开，
                // 否则用户看到「没有可用的长效票据」会以为是存档坏了。
                throw SLToolError.message("""
                自动续期未成功：\(ticketFailure)。
                本机没有保存密码，无法静默重新登录。请到「设置 → 账号与授权」用同一 Apple ID 重新登录一次并完成验证码，
                登录时凭据会自动保存到本机，之后过期就能自动续期。账号、证书和已安装应用都不会丢。
                """)
            }
            throw SLToolError.message("""
            Apple 会话已过期，本机没有可用的长效票据，也没有保存密码。
            请到「设置 → 账号与授权」用同一 Apple ID 重新登录一次并完成验证码，
            登录时凭据会自动保存到本机，之后过期就能自动续期。账号、证书和已安装应用都不会丢。
            """)
        }

        // 3) 密码静默重登（最后一道）。-22410/-22411 是对指纹的临时拒绝，
        //    换新指纹重试一次常能直接成功，不必把用户踢去重新登录。
        LogStore.shared.info("令牌已过期，用本机凭据静默续期：\(saved.appleID)")
        do {
            let auth = try await Self.withNetworkRetry("静默续期") {
                try await portal.authenticate(appleID: saved.appleID,
                                              password: saved.password,
                                              anisetteData: anisette,
                                              xcodeVersion: settings.xcodeVersion,
                                              verificationHandler: nil)
            }
            LogStore.shared.info("静默续期成功：\(auth.account.appleID)")
            // 密码重登会以当前 Anisette 身份重新绑定票据，更新锚点。
            AnisetteService.shared.recordTicketIdentity(appleID: saved.appleID,
                                                        machineID: auth.session.anisetteData.machineID)
            return (auth.account, auth.session)
        } catch {
            if Self.isRateLimited(error) {
                LogStore.shared.warn("静默续期命中 Apple 限流（-22411），停止换指纹重试")
                throw Self.rateLimitError()
            }
            LogStore.shared.warn("静默续期失败：\(error.localizedDescription)")
            // -20970：旧设备身份可能是在全零序列号时期配置的，Apple 在 o=init 阶段直接拒绝。
            // 丢弃该节点旧 ADI、用新序列号重新配置一份新身份后再静默重登一次（只一次）。
            if Self.serverErrorCode(error) == -20970 {
                LogStore.shared.warn("静默续期被 -20970 拒绝（旧设备身份），重置该节点身份后重试一次")
                AnisetteService.shared.resetLoginIdentity()
                if let reidentified = try? await AnisetteService.shared.fetch(settings: settings,
                                                                               scope: .renew,
                                                                               forceFresh: true) {
                    do {
                        let auth = try await Self.withNetworkRetry("静默续期(新设备身份)") {
                            try await portal.authenticate(appleID: saved.appleID,
                                                          password: saved.password,
                                                          anisetteData: reidentified,
                                                          xcodeVersion: settings.xcodeVersion,
                                                          verificationHandler: nil)
                        }
                        LogStore.shared.info("静默续期成功（新设备身份）：\(auth.account.appleID)")
                        AnisetteService.shared.recordTicketIdentity(appleID: saved.appleID,
                                                                    machineID: auth.session.anisetteData.machineID)
                        return (auth.account, auth.session)
                    } catch {
                        LogStore.shared.warn("新设备身份静默续期仍失败：\(error.localizedDescription)")
                        throw Self.localize(error)
                    }
                }
            }
            if isFingerprintRejected(error) || AuthService.isSessionExpired(error) {
                AnisetteService.shared.discardRejected(scope: .renew)
                if let fresh = try? await freshAnisette() {
                    do {
                        let auth = try await Self.withNetworkRetry("静默续期(换指纹)") {
                            try await portal.authenticate(appleID: saved.appleID,
                                                          password: saved.password,
                                                          anisetteData: fresh,
                                                          xcodeVersion: settings.xcodeVersion,
                                                          verificationHandler: nil)
                        }
                        LogStore.shared.info("静默续期成功（换指纹后）：\(auth.account.appleID)")
                        AnisetteService.shared.recordTicketIdentity(appleID: saved.appleID,
                                                                    machineID: auth.session.anisetteData.machineID)
                        return (auth.account, auth.session)
                    } catch {
                        LogStore.shared.warn("换指纹后静默续期仍失败：\(error.localizedDescription)")
                        throw Self.localize(error)
                    }
                }
            }
            throw Self.localize(error)
        }
    }

    /// 从 Apple / SideSign 的错误里取出底层错误码。
    /// `ServerError.underlyingError` 的文案形如 "This action could not be completed. Try again. (-22421)"，
    /// 所以既要认枚举，也要能从文案尾巴兜底解析。
    private static func serverErrorCode(_ error: Error) -> Int? {
        if let serverError = error as? ServerError,
           case .underlyingError(let code, _) = serverError {
            return code
        }
        let raw = error.localizedDescription
        guard let range = raw.range(of: #"\((-?\d+)\)\s*$"#, options: .regularExpression) else { return nil }
        return Int(String(raw[range].dropFirst().dropLast()))
    }

    /// Apple 对当前认证会话 / 设备指纹的临时拒绝，换一份 Anisette 值得重试一次。
    /// -22411 不在这里：它是服务端限流（rateLimited），换指纹无效且会加剧限流。
    /// -20970 也不在这里：它在 `signIn` 中单独处理（丢弃旧设备身份、换新序列号重新配置后只重试一次）。
    private static func isAuthRetryable(_ error: Error) -> Bool {
        guard let code = serverErrorCode(error) else { return false }
        return code == -22421 || code == -22410
    }

    /// Apple 判定「设备环境不匹配」：`-29004`。
    /// 续期用到的 Anisette 设备身份（machineID / deviceID / 序列号 / 客户端信息）与
    /// 票据绑定的登录身份不一致时出现；它不是密码错误，也不是限流。
    /// 同身份刷新一份新 OTP 可能恢复；身份本身变了就只能换回原节点或重新登录。
    static func isEnvironmentMismatch(_ error: Error) -> Bool {
        if serverErrorCode(error) == -29004 { return true }
        let raw = error.localizedDescription
        return raw.contains("-29004") || raw.localizedCaseInsensitiveContains("environment mismatch")
    }

    /// Apple 认证限流：`-22411` = `GrandSlamAuthErrorCodes.rateLimited`，
    /// 文案通常是 "This action cannot be completed at this time (-22411)"。
    /// 限流是账号/IP 维度的临时窗口，换指纹、换节点重试都无效，只会继续消耗配额。
    /// 正确做法是停止重试，明确告诉用户等 1–2 分钟再试。
    static func isRateLimited(_ error: Error) -> Bool {
        if let code = serverErrorCode(error), code == -22411 { return true }
        let raw = error.localizedDescription
        return raw.contains("(-22411)")
            || raw.localizedCaseInsensitiveContains("too many attempts")
            || raw.localizedCaseInsensitiveContains("rate limit")
    }

    /// 限流统一的用户提示：明确「等待」而不是诱导重新登录。
    /// 限流是账号/IP 维度的临时窗口，此时任何认证（包括重新登录）都会被拒，
    /// 反复点、换节点、换设备信息只会延长窗口。
    private static func rateLimitError() -> Error {
        SLToolError.message("""
        Apple 认证服务暂时限流（-22411），短时间内请求太频繁。
        请等 1–2 分钟后再续签；连续点续签、换节点或频繁改设备信息都会延长限流窗口。
        账号、证书和已安装应用都不会丢，不需要重新登录。
        """)
    }

    /// 这条错误是不是「令牌过期」。
    /// Apple 的原文是 `1100` / `session has expired`，中文是我们自己转换过的版本，
    /// 三种都要认，否则自动续期永远触发不了。
    static func isSessionExpired(_ error: Error) -> Bool {
        let raw = error.localizedDescription
        return raw.contains("1100")
            || raw.localizedCaseInsensitiveContains("session has expired")
            || raw.contains("会话已过期")
            || raw.contains("会话已失效")
    }

    /// 换新一份 Anisette，不动令牌。
    ///
    /// Apple 会核对 `X-Apple-I-MD*` 里的时间戳与机器标识；几小时前的那份拿去请求
    /// 开发者接口容易被判 1100。这里只把这份一次性数据换新，不校验令牌、也不重登。
    /// 按 `.operation` scope 复用 5 分钟：批量刷新由上层 120 秒会话缓存再兜一层，
    /// 既不重复请求节点，也不会拿到登录/校验那几份已被拒绝的数据。
    func freshen(_ session: Session, settings: Settings) async throws -> Session {
        var renewed = session
        // 必须与登录时同一台设备身份：不同身份的 anisette 换进同一个会话，
        // Apple 会视为另一台设备（提前 1100 / 之后续期 -29004）。
        renewed.anisetteData = try await AnisetteService.shared.fetch(settings: settings,
                                                                       scope: .operation,
                                                                       matching: session.anisetteData)
        return renewed
    }

    /// Apple 认证请求也做有限次瞬时网络重试。
    ///
    /// 之前只有 Anisette 节点会重试，真正登录 / 校验那一下遇到连接重置就直接报错，
    /// 于是日志里写着「已自动重试」，用户却仍然失败。这里把重试补到业务请求上，
    /// 只对连接中断 / 超时生效，账号密码错误或 2FA 不会重复提交。
    private static func withNetworkRetry<T>(_ label: String,
                                            attempts: Int = 3,
                                            canRetry: () -> Bool = { true },
                                            _ body: () async throws -> T) async throws -> T {
        var lastError: Error?
        let maxAttempts = max(1, attempts)
        for attempt in 0..<maxAttempts {
            do {
                return try await body()
            } catch {
                lastError = error
                // 已进入 2FA 后绝不重试：重跑会重新要验证码、重置 UI 的 continuation。
                guard isTransientNetwork(error), attempt < maxAttempts - 1, canRetry() else { throw error }
                LogStore.shared.warn("\(label) 遇到网络抖动，正在重试（\(attempt + 1)/\(maxAttempts - 1)）：\(error.localizedDescription)")
                try? await Task.sleep(nanoseconds: 600_000_000 * UInt64(attempt + 1))
            }
        }
        throw lastError ?? SLToolError.message("\(label)失败")
    }

    private static func isTransientNetwork(_ error: Error) -> Bool {
        AnisetteService.isTransientNetworkError(error)
    }

    /// 若同步过客户端信息，就用同一套 User-Agent 发往 Apple，保持指纹一致
    private static func makePortal(settings: Settings) -> DeveloperPortal {
        guard let userAgent = AnisetteService.userAgentOverride(from: settings) else {
            return DeveloperPortal()
        }
        var headers = SideSignHeaders()
        headers.grandSlam.userAgent = userAgent
        headers.appleAuth.userAgent = userAgent
        headers.developerServices.userAgent = userAgent
        return DeveloperPortal(customHeaders: headers)
    }

    /// 免费账号优先，其余取第一个
    static func preferredTeam(from teams: [Team]) -> Team? {
        teams.first(where: { $0.type == .free }) ?? teams.first
    }

    // MARK: - 错误转中文

    /// 本机直连 Apple 认证域名失败时的统一提示（首次 Anisette provisioning 必须走 Apple）。
    static let appleUnreachableMessage = """
    本机当前直连不上 Apple 认证服务（gsa.apple.com）。
    首次给节点配置 Anisette 设备身份、登录和校验都需要设备先能访问 Apple，只换 Anisette 节点无效。
    请开启 VPN（需代理 Apple 域名）或更换网络后重试。
    """

    /// 网络类失败按「真正连不上的主机」区分文案：
    /// - Apple 域名：设备连不上 Apple，换节点无效；
    /// - Anisette 节点域名：指明是哪台节点断了，引导换节点/开 VPN。
    static func networkFailureMessage(for error: Error) -> String {
        let host = AnisetteService.failingHost(of: error)
        if AnisetteService.isAppleHost(host) {
            return """
            本机直连 Apple 认证服务（\(host ?? "gsa.apple.com")）被当前网络中断/超时，已自动重试仍未成功。
            首次给节点配置 Anisette 设备身份、登录和校验都需要设备直接访问 Apple，只换 Anisette 节点无效。
            请开启 VPN（需代理 Apple 域名）或更换网络后重试。
            """
        }
        if let host, !host.isEmpty {
            return """
            到 Anisette 节点 \(host) 的连接被当前网络中断/超时，已自动重试仍未成功。
            可到「Anisette 服务器」换其他节点；若每个节点都是同样报错，说明当前网络访问不到这些节点，请开 VPN 或换网络后重试。
            """
        }
        return "到 Apple / Anisette 节点的链路被当前网络中断，已自动重试仍未成功。开 VPN 后可以成功，说明是本地网络到苹果服务不稳定：请连接 VPN 或换网络重试；若固定了 Anisette 节点，也可到「Anisette 服务器」取消固定后重试"
    }

    static func localize(_ error: Error) -> Error {
        let raw = error.localizedDescription
        // -22411 是服务端限流，不是指纹被拒：换设备信息/换节点无效，还会延长窗口。
        if isRateLimited(error) {
            return rateLimitError()
        }
        if isEnvironmentMismatch(error) {
            return SLToolError.message("""
            Apple 判定本次请求设备环境不匹配（-29004）：续期用的 Anisette 设备身份与登录时绑定的不一致。
            请到「设置 → Anisette 服务器」换回登录时用的节点（或取消固定 / 关闭新版设备信息覆盖），
            或到「设置 → 账号与授权」重新登录一次。
            """)
        }
        if let code = serverErrorCode(error), code == -22421 || code == -22410 {
            return SLToolError.message("""
            Apple 暂时拒绝了这次登录（\(code)）。账号密码没有错，不用改。
            程序已自动换设备信息重试过；若仍失败，等 1–2 分钟、换网络或到「Anisette 服务器」更换节点后重试。
            """)
        }
        if let code = serverErrorCode(error), code == -20970 {
            return SLToolError.message("""
            Apple 要求客户端标识（-20970）：设备身份序列号/客户端标识被拒，账号密码没有错，不用改密码。
            本版本已统一使用新的设备序列号（C02000010000），并自动重置设备身份重试过一次仍被拒绝。
            请确认网络/VPN 正常、等 1–2 分钟后重试；若仍失败，到「设置 → Anisette 服务器」换一台 Mac 节点后重试，或导出日志反馈。
            """)
        }
        if raw.contains("1100") || raw.localizedCaseInsensitiveContains("session has expired") {
            return SLToolError.message("Apple 判定会话已过期（1100）：令牌对账号接口失效，需要重新登录")
        }
        if raw.contains("503") || raw.localizedCaseInsensitiveContains("<html") || raw.localizedCaseInsensitiveContains("unparseable") {
            return SLToolError.message("Apple 认证服务暂时不可用（503）。到「Anisette 服务器 → 客户端信息」点一次同步，或换节点后等几分钟再试")
        }
        if raw.contains("401") {
            return SLToolError.message("该 Anisette 服务器被 Apple 拒绝（401），换一个节点重试")
        }
        if raw.contains("-45061") || raw.localizedCaseInsensitiveContains("not provisioned for this server") {
            return SLToolError.message("Anisette 节点的设备配置（-45061）已失效。程序已自动重置重试；若仍失败，到「Anisette 服务器」换节点，或取消固定节点后重试")
        }
        // 瞬时网络抖动：程序内已自动重试，仍失败才提示用户检查链路。
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut,
                 .cannotFindHost, .cannotConnectToHost, .cannotLoadFromNetwork:
                return SLToolError.message(networkFailureMessage(for: error))
            default:
                break
            }
        }
        if raw.contains("网络连接已中断") || raw.contains("似乎已断开")
            || raw.localizedCaseInsensitiveContains("socket is not connected")
            || raw.localizedCaseInsensitiveContains("network connection was lost") {
            return SLToolError.message(networkFailureMessage(for: error))
        }
        if let error = error as? DeveloperPortalError {
            return SLToolError.message(message(for: error))
        }
        if let error = error as? AnisetteError {
            return SLToolError.message(message(for: error))
        }
        return SLToolError.message(error.localizedDescription)
    }

    private static func message(for error: DeveloperPortalError) -> String {
        switch error {
        case .incorrectCredentials:
            return "Apple ID 或密码不正确"
        case .requiresTwoFactorAuthentication:
            return "该账号需要双重验证"
        case .incorrectVerificationCode:
            return "验证码不正确，请重新输入"
        case .tooManyAttempts(let cause):
            return "尝试次数过多：\(cause)"
        case .tooManyCertificates(let cause):
            return "证书数量已达上限：\(cause)"
        case .noTeams:
            return "该账号没有任何开发团队"
        case .appSpecificPasswordRequired:
            return "该账号需要 App 专用密码（在 appleid.apple.com 生成）"
        case .invalidAnisetteData(let cause):
            return "Anisette 数据无效：\(cause)"
        case .authenticationHandshakeFailed(let cause):
            return "认证握手失败：\(cause)"
        case .accountRepairRequired(_, let message):
            return "账号需要修复：\(message)"
        case .invalid2FAResponse(let cause):
            return "双重验证响应无效：\(cause ?? "未知原因")"
        case .userCancelled:
            return "已取消登录"
        case .maximumAppIDLimitReached(let cause):
            return "App ID 数量已达上限：\(cause)"
        case .bundleIdentifierUnavailable(let cause):
            return "Bundle ID 已被占用：\(cause)"
        default:
            return error.errorDescription ?? "登录失败"
        }
    }

    private static func message(for error: AnisetteError) -> String {
        switch error {
        case .noServersConfigured:
            return "没有配置 Anisette 服务器"
        case .allServersFailed:
            return "所有 Anisette 服务器都不可用，请检查网络后重试"
        case .outdatedV1Server(let server, _):
            return "Anisette 服务器版本过旧：\(server.absoluteString)"
        case .badServerResponse(let code, let payload):
            return "Anisette 服务器返回 \(code)：\(payload.prefix(140))"
        case .serverListFetchFailed(let reason):
            return "获取 Anisette 服务器列表失败：\(reason)"
        case .invalidAnisetteData:
            return "Anisette 数据无效，请在高级设置中清除缓存后重试"
        default:
            return error.errorDescription ?? "Anisette 请求失败"
        }
    }
}