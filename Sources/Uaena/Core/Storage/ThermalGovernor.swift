import Foundation

/// 控温：温度等级或低电量模式升高时，自动降低非必要开销——频谱 FFT
/// 降频、流动背景帧率下调（临界时暂停）、歌词时钟放宽、性能采样放宽、
/// AutoMix 智能分析跳过。播放本身不受影响。
@MainActor
public final class ThermalGovernor: ObservableObject {
    public static let shared = ThermalGovernor()

    @Published private(set) var thermalState: ProcessInfo.ThermalState
    @Published private(set) var lowPowerMode: Bool
    private var observers: [NSObjectProtocol] = []

    private init() {
        thermalState = ProcessInfo.processInfo.thermalState
        lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification,
                               object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            },
            center.addObserver(forName: .NSProcessInfoPowerStateDidChange,
                               object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            },
        ]
        applySpectrumGate()
    }

    /// 远程配置（RemoteControl 下发，拉不到用内置默认值）。
    private var remoteEnabled = true
    private var remoteFluidFrameRates: [Int]?
    private var remoteFFTStrides: [Int]?
    private var remoteLyricClockMilliseconds: [Int]?
    private var remoteSkipSmartAnalysisLevel: Int?
    /// 功能开关（远程可调）：关流动背景 / 关频谱分析。
    @Published var fluidBackgroundEnabled = true
    @Published var spectrumEnabled = true {
        didSet { applySpectrumGate() }
    }

    func applyRemote(_ thermal: RemoteControl.Config.Thermal?) {
        remoteEnabled = thermal?.enabled ?? true
        remoteFluidFrameRates = thermal?.fluidFrameRates
        remoteFFTStrides = thermal?.fftStrides
        remoteLyricClockMilliseconds = thermal?.lyricClockMilliseconds
        remoteSkipSmartAnalysisLevel = thermal?.skipSmartAnalysisLevel
        objectWillChange.send()
        applySpectrumGate()
    }

    private func remoteValue(_ values: [Int]?, _ fallback: [Int]) -> Int {
        let table = (values?.count == 4 ? values : nil) ?? fallback
        return table[min(level, 3)]
    }

    /// 主线程占用自检触发的临时降载截止时间（PerformanceMonitor 写入）。
    private var loadShedUntil: Date = .distantPast

    /// 主线程持续满载时临时按严重档降载 60 秒：流动背景 6fps、
    /// 逐字歌词 15fps、频谱隔六跳、歌词时钟 150ms。播放不受影响。
    func shedLoad(reason: String) {
        let until = Date().addingTimeInterval(60)
        guard until.timeIntervalSince(loadShedUntil) > 30 else { return }
        loadShedUntil = until
        objectWillChange.send()
        applySpectrumGate()
        RunLog.warning(.performance, "主线程满载自检降载 60 秒：\(reason)")
    }

    /// 0 正常 / 1 偏热 / 2 严重 / 3 临界；低电量模式至少按 1 处理。
    /// 远程关控温时恒为 0。
    var level: Int {
        guard remoteEnabled else { return 0 }
        let shed = Date() < loadShedUntil ? 2 : 0
        return max(thermalState.rawValue, lowPowerMode ? 1 : 0, shed)
    }

    /// 流动背景目标帧率；临界时 0 = 暂停动画只留静态帧。
    var fluidFrameRate: Int {
        // Safe mode after a crash: static backdrop only.
        fluidBackgroundEnabled && !PlaybackGuard.safeMode
            ? remoteValue(remoteFluidFrameRates, [24, 18, 6, 0]) : 0
    }

    /// 歌词时钟间隔（毫秒）。
    var lyricClockMilliseconds: Int {
        remoteValue(remoteLyricClockMilliseconds, [50, 66, 150, 250])
    }

    /// 严重以上跳过 AutoMix 智能分析（BeatNet），走普通交叉淡化。
    var skipsSmartAnalysis: Bool { level >= (remoteSkipSmartAnalysisLevel ?? 2) }

    private func refresh() {
        let state = ProcessInfo.processInfo.thermalState
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        guard state != thermalState || lowPower != lowPowerMode else { return }
        thermalState = state
        lowPowerMode = lowPower
        applySpectrumGate()
        RunLog.info(.performance, "控温等级 \(level)（温度 \(state.rawValue)\(lowPower ? "，低电量" : "")）：背景 \(fluidFrameRate)fps，频谱每 \(AudioSpectrum.fftStride) 跳算一次")
    }

    private func applySpectrumGate() {
        // FFT 跳算步长：正常每跳都算，偏热隔一跳，严重隔三跳，临界暂停。
        AudioSpectrum.fftStride = spectrumEnabled && !PlaybackGuard.safeMode
            ? remoteValue(remoteFFTStrides, [2, 3, 6, 1_000_000]) : 1_000_000
    }
}
