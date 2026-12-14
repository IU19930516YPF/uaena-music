import Foundation

/// 播放闪退守卫（机主 2026-12-14 多次反馈点击播放闪退，日志后台无
/// 崩溃前上报）：点播每一步同步落盘面包屑并写持久标记；若进程在
/// 播放确认前死掉，下次启动检出标记 -> 进入安全模式（升降调/变速
/// 强制原调原速、锁屏逐句歌词停用），并立即上报日志。安全模式下
/// 成功播放一首后自动解除。远程配置可单独关升降调/锁屏歌词。
public enum PlaybackGuard {
    private static let pendingKey = "uaena.playGuard.pendingStep"
    /// Set while a song is sounding. If it survives to the next launch,
    /// the process died mid-playback (2026-12-14 08:30 background play,
    /// main thread pinned at 99-100%, then gone) rather than the user
    /// pausing or the app closing cleanly.
    private static let playingKey = "uaena.playGuard.playing"
    private static let safeModeKey = "uaena.playGuard.safeMode"

    /// 上次点播未确认播放就进程结束 -> 本次安全模式降级。
    public private(set) static var safeMode: Bool =
        UserDefaults.standard.bool(forKey: safeModeKey)

    /// 远程开关（RemoteControl 下发，默认开）。
    public static var remotePitchSpeedEnabled = true
    public static var remoteLockScreenLyricsEnabled = true

    public static var pitchSpeedAllowed: Bool { !safeMode && remotePitchSpeedEnabled }
    public static var lockScreenLyricsAllowed: Bool { !safeMode && remoteLockScreenLyricsEnabled }

    /// 启动时调用（recordLaunch 后）：检出上次未完成的点播。
    public static func checkAtLaunch() {
        let defaults = UserDefaults.standard
        let step = defaults.string(forKey: pendingKey)
        let wasPlaying = defaults.bool(forKey: playingKey)
        defaults.removeObject(forKey: pendingKey)
        defaults.removeObject(forKey: playingKey)
        guard (step?.isEmpty == false) || wasPlaying else { return }
        let detail = step?.isEmpty == false ? step! : "播放中"
        safeMode = true
        defaults.set(true, forKey: safeModeKey)
        RunLog.breadcrumb(.playback,
            "守卫：上次在「\(detail)」后进程结束，疑似闪退；本次安全模式（原调原速、停锁屏逐句歌词、停动态背景与频谱），成功播放后自动解除")
        Task { @MainActor in
            await LogUploader.shared.upload(reason: "闪退守卫", force: true)
        }
    }

    /// 点播开始：写持久标记 + 同步落盘。
    public static func beginPlay(_ detail: String) {
        checkpoint("点播 \(detail)")
    }

    public static func checkpoint(_ step: String) {
        let defaults = UserDefaults.standard
        defaults.set(step, forKey: pendingKey)
        defaults.synchronize()
        RunLog.breadcrumb(.playback, "守卫面包屑：\(step)")
    }

    /// 引擎确认在播：清标记；安全模式成功播放后解除。
    public static func confirmPlaying() {
        let defaults = UserDefaults.standard
        let hadPending = defaults.string(forKey: pendingKey) != nil
        if hadPending {
            defaults.removeObject(forKey: pendingKey)
        }
        if !defaults.bool(forKey: playingKey) {
            defaults.set(true, forKey: playingKey)
        }
        if hadPending { defaults.synchronize() }
        if safeMode {
            safeMode = false
            defaults.set(false, forKey: safeModeKey)
            RunLog.breadcrumb(.playback, "守卫：安全模式下播放成功，解除安全模式")
        }
    }

    /// 用户主动暂停/停止：不是闪退，清标记。
    public static func clearPending() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: pendingKey)
        defaults.removeObject(forKey: playingKey)
        defaults.synchronize()
    }
}
