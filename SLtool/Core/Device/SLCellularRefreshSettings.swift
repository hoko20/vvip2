import Foundation

/// 无 Wi-Fi 纯流量续签联动配置。
///
/// iOS 沙盒禁止第三方 App 直接开关蜂窝数据或飞行模式，因此由用户预先在系统「快捷指令」
/// 中建好切换网络状态的指令，SLtool 通过 `shortcuts://run-shortcut` 拉起它，
/// 并在 `sltool://cellular-refresh-ready` 回调后继续走原来的本机回环隧道预检与设备连接。
/// 所有读写都直接落在 UserDefaults 上，供 UI（@AppStorage）与后台设备连接线程安全共享。
enum SLCellularRefreshSettings {
    static let enabledKey = "sl.cellularRefresh.enabled"
    static let shortcutNameKey = "sl.cellularRefresh.shortcutName"
    static let restoreShortcutNameKey = "sl.cellularRefresh.restoreShortcutName"
    static let startupRestoreKey = "sl.cellularRefresh.startupRestore"
    static let backgroundKeepAliveKey = "sl.backgroundKeepAlive.enabled"

    static let defaultShortcutName = "SL流量续签"
    static let defaultRestoreShortcutName = "SL恢复数据网"
    static let callbackScheme = "sltool"
    static let callbackHost = "cellular-refresh-ready"
    static let callbackURLString = "sltool://cellular-refresh-ready"
    static let localDevEnableCallbackURLString = "localdevvpn://enable?scheme=sltool"

    static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    /// 冷启动自愈开关（默认关）：自身覆盖安装重启可能打断最后的恢复数据网指令，
    /// 开启后冷启动检测到无 Wi-Fi 且无外网时自动拉起恢复数据网快捷指令。
    static var startupRestoreEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: startupRestoreKey) }
        set { UserDefaults.standard.set(newValue, forKey: startupRestoreKey) }
    }

    /// 后台保活开关（默认开）：安装/续签切到后台时播放静音音频吊住进程，
    /// 等快捷指令与回调完成，无需手动回到 App。
    static var backgroundKeepAliveEnabled: Bool {
        get {
            let ud = UserDefaults.standard
            guard ud.object(forKey: backgroundKeepAliveKey) != nil else { return true }
            return ud.bool(forKey: backgroundKeepAliveKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: backgroundKeepAliveKey) }
    }

    static var shortcutName: String {
        get {
            let raw = (UserDefaults.standard.string(forKey: shortcutNameKey) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? defaultShortcutName : raw
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            UserDefaults.standard.set(trimmed.isEmpty ? defaultShortcutName : trimmed, forKey: shortcutNameKey)
        }
    }

    static var restoreShortcutName: String {
        get {
            let raw = (UserDefaults.standard.string(forKey: restoreShortcutNameKey) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? defaultRestoreShortcutName : raw
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            UserDefaults.standard.set(trimmed.isEmpty ? defaultRestoreShortcutName : trimmed,
                                      forKey: restoreShortcutNameKey)
        }
    }

    /// 隧道阶段结束后恢复蜂窝数据的快捷指令（只需「设定蜂窝数据 → 打开」）。
    static func restoreShortcutURL() -> URL? {
        let name = restoreShortcutName
        guard !name.isEmpty else { return nil }
        return URL(string: "shortcuts://run-shortcut?name=\(encodeQueryValue(name))")
    }

    /// 严格编码查询值：中文指令名与 URL 中的 `?` `&` 不能被代理或快捷指令截断。
    static func encodeQueryValue(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "?&=/+:#@%")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    /// 构造 `shortcuts://run-shortcut`，把回调 URL（含代次）作为 text 输入传给快捷指令。
    static func runShortcutURL(generation: UInt64? = nil) -> URL? {
        let name = shortcutName
        guard !name.isEmpty else { return nil }
        let callback: String
        if let generation {
            callback = "\(callbackURLString)?g=\(generation)"
        } else {
            callback = callbackURLString
        }
        let encName = encodeQueryValue(name)
        let encInput = encodeQueryValue(callback)
        return URL(string: "shortcuts://run-shortcut?name=\(encName)&input=text&text=\(encInput)")
    }
}
