import AVFoundation
import UIKit

/// 后台续签保活：静音音频 + UIBackgroundTask 双保险。
///
/// 0.6.521 的写法是 AVAudioEngine + 全 0 PCM + `mainMixerNode.outputVolume = 0.0`，
/// 既没有 beginBackgroundTask，也把输出音量归零。iOS 26 上这会被系统判定为
/// 「没有有效音频渲染」，快捷指令切走后进程照样被挂起：
/// - 纯流量联动的 12 秒 continuation 计时冻结，回调不到就永远卡住；
/// - AFC 上传 IPA 的同步 socket 被冻结，进度停在 87%（传输到设备）。
///
/// 现改为 SideStore 同款思路的可靠版本：播放一段「内容为静音、音量非零」的
/// WAV（运行时生成，不占包体积），并同时持有 UIBackgroundTaskIdentifier；
/// 任一方先失效还有另一方兜底。Info.plist 已声明 `UIBackgroundModes = audio`。
final class BackgroundTaskManager {
    static let shared = BackgroundTaskManager()

    private let queue = DispatchQueue(label: "SLtool.BackgroundTaskManager")
    private var player: AVAudioPlayer?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var running = false
    /// 引用计数：AppIntents 与安装流水线可能同时持有保活，
    /// 任一方先结束都不能把另一方的保活提前关掉。
    private var clients = 0

    /// 1 秒 44.1kHz / 16bit / 单声道全 0 PCM 的 WAV。
    /// 注意：音量保持 1.0，静音来自采样数据本身；不要把播放器音量设成 0，
    /// 否则 iOS 会认为没有音频输出而收回后台 audio 保活。
    private static func silenceWAVData() -> Data {
        let sampleRate: UInt32 = 44_100
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample) / 8
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = byteRate // 1 秒

        var data = Data()
        data.append(contentsOf: Array("RIFF".utf8))
        data.append(contentsOf: u32(36 + dataSize))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        data.append(contentsOf: u32(16))
        data.append(contentsOf: u16(1)) // PCM
        data.append(contentsOf: u16(channels))
        data.append(contentsOf: u32(sampleRate))
        data.append(contentsOf: u32(byteRate))
        data.append(contentsOf: u16(blockAlign))
        data.append(contentsOf: u16(bitsPerSample))
        data.append(contentsOf: Array("data".utf8))
        data.append(contentsOf: u32(dataSize))
        data.append(contentsOf: [UInt8](repeating: 0, count: Int(dataSize)))
        return data
    }

    private static func u16(_ value: UInt16) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)]
    }

    private static func u32(_ value: UInt32) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF),
         UInt8((value >> 16) & 0xFF), UInt8((value >> 24) & 0xFF)]
    }

    /// 当前是否正在保活（设置页状态显示用）。
    static var isRunning: Bool {
        shared.queue.sync { shared.running }
    }

    /// 开后台保活。可重复调用，内部按引用计数配对。
    func start() {
        queue.sync {
            clients += 1
            guard !running else { return }
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, options: [.mixWithOthers])
                try session.setActive(true)

                let audio = try AVAudioPlayer(data: Self.silenceWAVData())
                audio.volume = 1.0
                audio.numberOfLoops = -1
                audio.prepareToPlay()
                guard audio.play() else {
                    throw NSError(domain: "SLtool.KeepAlive", code: -1,
                                  userInfo: [NSLocalizedDescriptionKey: "静音音频无法开始播放"])
                }
                player = audio
                running = true

                backgroundTask = UIApplication.shared.beginBackgroundTask(
                    withName: "SLtool 安装/续签保活"
                ) { [weak self] in
                    self?.handleBackgroundExpiration()
                }
                LogStore.shared.info("[KeepAlive] 已启动（静音音频 + 后台任务，clients=\(clients)）")
            } catch {
                // 保活失败不能阻断续签：前台路径照常可用，只是失去后台窗口
                LogStore.shared.warn("[KeepAlive] 启动失败：\(error.localizedDescription)")
            }
        }
    }

    /// 系统后台任务配额耗尽时先结束旧标识，只要音频还在播就再申请一次。
    private func handleBackgroundExpiration() {
        queue.async {
            if self.backgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(self.backgroundTask)
                self.backgroundTask = .invalid
            }
            guard self.running else { return }
            self.backgroundTask = UIApplication.shared.beginBackgroundTask(
                withName: "SLtool 安装/续签保活续期"
            ) { [weak self] in
                self?.handleBackgroundExpiration()
            }
            LogStore.shared.info("[KeepAlive] 后台任务配额到期，已续期")
        }
    }

    /// 关后台保活，引用计数归零才真正停止。
    func stop() {
        queue.sync {
            clients = max(0, clients - 1)
            guard running, clients == 0 else { return }
            stopLocked()
        }
    }

    /// 自身覆盖安装让出前台前必须彻底释放保活（清零引用计数）。
    /// installd 需要宿主进程真正挂起；只要还有音频会话或 UIBackgroundTask，
    /// 系统就不会 suspend 进程，安装事务会一直停在「设备开始安装」、进度卡在 87%。
    /// 调用后流水线 defer 里的 stop() 会因 clients 已归零而安全空转。
    func forceStop() {
        queue.sync {
            clients = 0
            guard running else { return }
            stopLocked()
        }
    }

    private func stopLocked() {
        player?.stop()
        player = nil
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
        running = false
        try? AVAudioSession.sharedInstance().setActive(false,
                                                        options: .notifyOthersOnDeactivation)
        LogStore.shared.info("[KeepAlive] 已停止")
    }
}
