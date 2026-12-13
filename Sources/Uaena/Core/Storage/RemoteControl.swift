import Foundation

/// 远程控制（用户 2026-12-13 要求：助理能远程调控）。
///
/// 助理改 coda-build 仓库根目录的 `remote-config.json` 并推送，App 启动
/// 与每小时拉取一次执行：控温参数、特效/功能开关、日志上报开关，以及
/// 带 id 与过期时间的维护指令（立即上报日志、清缓存等，每条只执行一次）。
/// 拉不到配置就用内置默认值。不执行任意代码，不碰账号凭据。
/// 执行结果写运行日志，随日志上报回后台，助理能看到。
@MainActor
public final class RemoteControl {
    public static let shared = RemoteControl()

    struct Config: Decodable {
        var version: Int = 1
        var thermal: Thermal?
        var features: Features?
        var logUpload: LogUpload?
        var sources: [RemoteSourceUpdate] = []
        var commands: [Command] = []

        struct Thermal: Decodable {
            var enabled: Bool?
            var fluidFrameRates: [Int]?      // [正常, 偏热, 严重, 临界]
            var fftStrides: [Int]?
            var lyricClockMilliseconds: [Int]?
            var skipSmartAnalysisLevel: Int?
        }
        struct Features: Decodable {
            var fluidBackground: Bool?
            var spectrum: Bool?
            var pitchSpeed: Bool?
            var lockScreenLyrics: Bool?
        }
        struct LogUpload: Decodable {
            var enabled: Bool?
        }
        struct Command: Decodable {
            var id: String
            var action: String               // uploadLog / clearCache / clearLog
            var expiresAt: String?           // ISO8601
        }

        init(version: Int) { self.version = version }
        enum CodingKeys: String, CodingKey { case version, thermal, features, logUpload, sources, commands }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
            thermal = try c.decodeIfPresent(Thermal.self, forKey: .thermal)
            features = try c.decodeIfPresent(Features.self, forKey: .features)
            logUpload = try c.decodeIfPresent(LogUpload.self, forKey: .logUpload)
            sources = try c.decodeIfPresent([RemoteSourceUpdate].self, forKey: .sources) ?? []
            commands = try c.decodeIfPresent([Command].self, forKey: .commands) ?? []
        }
    }

    private(set) var config = Config(version: 1)
    private var timer: Timer?
    private static let executedKey = "uaena.remote.executedCommands"

    private var configURL: URL {
        URL(string: "https://raw.githubusercontent.com/\(UaenaIdentity.releaseRepository)/main/remote-config.json")!
    }

    public func start() {
        guard timer == nil else { return }
        _Concurrency.Task { await refresh() }
        let timer = Timer(timeInterval: 3600, repeats: true) { _ in
            DispatchQueue.main.async { RemoteControl.shared.kick() }
        }
        timer.tolerance = 300
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func kick() {
        _Concurrency.Task { await refresh() }
    }

    func refresh() async {
        var request = URLRequest(url: configURL)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode(Config.self, from: data)
        else { return }   // 拉不到用默认值，不报错打扰
        config = decoded
        apply()
        if !decoded.sources.isEmpty {
            await CustomSourceStore.shared.applyRemoteUpdates(decoded.sources)
        }
        await runCommands()
    }

    private func apply() {
        ThermalGovernor.shared.applyRemote(config.thermal)
        if let fluid = config.features?.fluidBackground {
            ThermalGovernor.shared.fluidBackgroundEnabled = fluid
        }
        if let spectrum = config.features?.spectrum {
            ThermalGovernor.shared.spectrumEnabled = spectrum
        }
        if let pitch = config.features?.pitchSpeed {
            PlaybackGuard.remotePitchSpeedEnabled = pitch
        }
        if let lyric = config.features?.lockScreenLyrics {
            PlaybackGuard.remoteLockScreenLyricsEnabled = lyric
        }
        LogUploader.shared.remoteEnabled = config.logUpload?.enabled
    }

    private func runCommands() async {
        var executed = Set(UserDefaults.standard.stringArray(forKey: Self.executedKey) ?? [])
        let formatter = ISO8601DateFormatter()
        for command in config.commands where !executed.contains(command.id) {
            if let expires = command.expiresAt, let date = formatter.date(from: expires), date < Date() {
                executed.insert(command.id)
                continue
            }
            executed.insert(command.id)
            switch command.action {
            case "uploadLog":
                RunLog.info(.app, "远程指令 \(command.id)：立即上报日志")
                await LogUploader.shared.upload(reason: "远程指令", force: true)
            case "clearCache":
                let freed = Self.clearCaches()
                RunLog.info(.app, "远程指令 \(command.id)：清缓存完成，释放约 \(freed / 1024)KB")
                await LogUploader.shared.upload(reason: "远程指令结果")
            case "clearLog":
                await RunLog.clear()
                RunLog.info(.app, "远程指令 \(command.id)：运行日志已清空")
            default:
                RunLog.warning(.app, "远程指令 \(command.id)：未知动作 \(command.action)，已忽略")
            }
        }
        UserDefaults.standard.set(Array(executed.suffix(100)), forKey: Self.executedKey)
    }

    private static func clearCaches() -> Int64 {
        let manager = FileManager.default
        guard let caches = manager.urls(for: .cachesDirectory, in: .userDomainMask).first,
              let items = try? manager.contentsOfDirectory(at: caches, includingPropertiesForKeys: [.fileSizeKey])
        else { return 0 }
        var freed: Int64 = 0
        for item in items {
            if let size = try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize { freed += Int64(size) }
            try? manager.removeItem(at: item)
        }
        URLCache.shared.removeAllCachedResponses()
        return freed
    }
}
