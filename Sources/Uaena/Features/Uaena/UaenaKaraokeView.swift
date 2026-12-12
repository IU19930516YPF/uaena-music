import AVFoundation
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

// Uaena 独有功能：本地 K 歌。
// - AVAudioEngine 采集麦克风：实时自相关音高检测 + 录音落盘 + 人声监听（耳返）。
// - 伴奏：从文件导入音频，用 AVAudioPlayerNode 播放，可调伴奏音量；
//   不导入伴奏也能清唱录音。本页不接 Uaena 播放引擎，也不做多人房间（需服务器）。
// - 逐句评分是简化算法：按每句内音高稳定性、有声比例与能量打分，
//   不是与原唱旋律逐音比对，界面上如实标注，不冒充专业评分。
// 权限：需要麦克风权限（Info.plist 须含 NSMicrophoneUsageDescription），
// 拒绝时弹窗说明并可跳系统设置。

// MARK: - 音高检测（自相关，降采样后计算）

private func uaenaKaraokeAnalyze(_ buffer: AVAudioPCMBuffer) -> (midi: Double, rms: Double) {
    guard let channel = buffer.floatChannelData?[0] else { return (0, 0) }
    let count = Int(buffer.frameLength)
    guard count > 1024 else { return (0, 0) }

    var sum: Float = 0
    for i in 0..<count { sum += channel[i] * channel[i] }
    let rms = Double(sqrt(sum / Float(count)))
    guard rms > 0.008 else { return (0, rms) }

    // 4 倍降采样把计算量压下来，音高范围按人声 70–600 Hz。
    let factor = 4
    let length = min(count / factor, 1024)
    var samples = [Float](repeating: 0, count: length)
    for i in 0..<length {
        var acc: Float = 0
        for j in 0..<factor { acc += channel[i * factor + j] }
        samples[i] = acc / Float(factor)
    }
    let sampleRate = buffer.format.sampleRate / Double(factor)
    let minPeriod = max(Int(sampleRate / 600), 2)
    let maxPeriod = min(Int(sampleRate / 70), length / 2)
    guard maxPeriod > minPeriod else { return (0, rms) }

    var bestPeriod = 0
    var bestCorrelation: Float = 0
    for period in minPeriod...maxPeriod {
        var correlation: Float = 0
        let limit = length - period
        for i in 0..<limit { correlation += samples[i] * samples[i + period] }
        correlation /= Float(limit)
        if correlation > bestCorrelation {
            bestCorrelation = correlation
            bestPeriod = period
        }
    }
    guard bestPeriod > 0, bestCorrelation > Float(rms * rms) * 0.3 else { return (0, rms) }
    let frequency = sampleRate / Double(bestPeriod)
    let midi = 69 + 12 * log2(frequency / 440)
    return (midi, rms)
}

// MARK: - 录音 / 伴奏 / 监听引擎

@MainActor
private final class UaenaKaraokeEngine: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var isPlayingBack = false
    @Published private(set) var pitchTrail: [Double] = []
    @Published private(set) var currentMidi: Double = 0
    @Published private(set) var level: Double = 0
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var accompanimentName: String?
    @Published private(set) var hasRecording = false
    @Published var statusText = "导入伴奏或直接清唱，点「开始录音」开唱"

    @Published var accompanimentVolume: Float = 0.8 {
        didSet { accompanimentNode?.volume = accompanimentVolume }
    }
    @Published var monitorEnabled = false {
        didSet { applyMonitor() }
    }
    @Published var monitorVolume: Float = 0.5 {
        didSet { monitorMixer?.outputVolume = monitorEnabled ? monitorVolume : 0 }
    }

    /// 每句结束时回调 (句序号, 分数)，由页面推进歌词行。
    var onLineScored: ((Int, Int) -> Void)?

    private var engine: AVAudioEngine?
    private var accompanimentNode: AVAudioPlayerNode?
    private var monitorMixer: AVAudioMixerNode?
    private var recordFile: AVAudioFile?
    private var recordingURL: URL?
    private var playbackPlayer: AVAudioPlayer?
    private var timer: Timer?
    private var startedAt: Date?

    // 逐句评分状态：当前句的音高样本与能量样本。
    private(set) var lineIndex = 0
    private var lineMidis: [Double] = []
    private var lineLevels: [Double] = []
    private var lineFrameCount = 0
    var secondsPerLine: Double = 6
    private var lineStartedElapsed: Double = 0

    func requestPermission(_ completion: @escaping (Bool) -> Void) {
        #if os(iOS)
        if #available(iOS 17.0, *) {
            AVAudioApplication.requestRecordPermission { granted in
                Task { @MainActor in completion(granted) }
            }
        } else {
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                Task { @MainActor in completion(granted) }
            }
        }
        #else
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            Task { @MainActor in completion(granted) }
        }
        #endif
    }

    func startRecording() {
        guard !isRecording else { return }
        stopPlayback()
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default,
                                    options: [.defaultToSpeaker, .allowBluetooth])
            try session.setActive(true)
            #endif
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let inputFormat = input.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0 else {
                statusText = "没有检测到麦克风输入"
                return
            }

            // 人声监听（耳返）：input → 独立混音器 → 主输出，默认静音，开关控制。
            let monitor = AVAudioMixerNode()
            engine.attach(monitor)
            engine.connect(input, to: monitor, format: inputFormat)
            engine.connect(monitor, to: engine.mainMixerNode, format: inputFormat)
            monitor.outputVolume = monitorEnabled ? monitorVolume : 0
            monitorMixer = monitor

            // 伴奏节点：已导入文件时随录音一起播。
            if let accompanimentURL, let file = try? AVAudioFile(forReading: accompanimentURL) {
                let node = AVAudioPlayerNode()
                engine.attach(node)
                engine.connect(node, to: engine.mainMixerNode, format: file.processingFormat)
                node.volume = accompanimentVolume
                node.scheduleFile(file, at: nil)
                accompanimentNode = node
            }

            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("uaena-karaoke-\(Int(Date().timeIntervalSince1970)).caf")
            let file = try AVAudioFile(forWriting: url, settings: inputFormat.settings)
            recordFile = file
            recordingURL = url

            pitchTrail = []
            lineIndex = 0
            lineMidis = []
            lineLevels = []
            lineFrameCount = 0
            elapsed = 0
            lineStartedElapsed = 0

            input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) {
                [weak self] buffer, _ in
                try? file.write(from: buffer)
                let result = uaenaKaraokeAnalyze(buffer)
                Task { @MainActor in self?.ingest(midi: result.midi, rms: result.rms) }
            }

            engine.prepare()
            try engine.start()
            accompanimentNode?.play()
            self.engine = engine
            isRecording = true
            hasRecording = false
            startedAt = Date()
            statusText = accompanimentName == nil
                ? "清唱录音中，唱完点「停止」"
                : "伴奏播放中，跟唱录音中"
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) {
                [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
        } catch {
            statusText = "启动录音失败：\(error.localizedDescription)"
            teardownEngine()
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        finishCurrentLine()
        teardownEngine()
        isRecording = false
        hasRecording = recordingURL != nil
        statusText = "录音完成，可回放或再唱一遍"
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    private func teardownEngine() {
        timer?.invalidate()
        timer = nil
        engine?.inputNode.removeTap(onBus: 0)
        accompanimentNode?.stop()
        engine?.stop()
        engine = nil
        accompanimentNode = nil
        monitorMixer = nil
        recordFile = nil
        currentMidi = 0
        level = 0
    }

    private func applyMonitor() {
        monitorMixer?.outputVolume = monitorEnabled ? monitorVolume : 0
    }

    private func ingest(midi: Double, rms: Double) {
        guard isRecording else { return }
        currentMidi = midi
        level = min(rms * 6, 1)
        pitchTrail.append(midi)
        if pitchTrail.count > 160 { pitchTrail.removeFirst(pitchTrail.count - 160) }
        lineFrameCount += 1
        if midi > 0 { lineMidis.append(midi) }
        lineLevels.append(rms)
    }

    private func tick() {
        guard isRecording, let startedAt else { return }
        elapsed = Date().timeIntervalSince(startedAt)
        if elapsed - lineStartedElapsed >= secondsPerLine {
            finishCurrentLine()
            lineStartedElapsed = elapsed
        }
    }

    /// 简化评分：音高稳定性 50 分 + 有声比例 30 分 + 能量 20 分。
    /// 不与原唱旋律比对，只衡量这一句唱得稳不稳、有没有在唱。
    private func finishCurrentLine() {
        let score: Int
        if lineFrameCount == 0 || lineMidis.count < 4 {
            score = 0
        } else {
            let sorted = lineMidis.sorted()
            let median = sorted[sorted.count / 2]
            let steady = lineMidis.filter { abs($0 - median) <= 1.0 }.count
            let stability = Double(steady) / Double(lineMidis.count)
            let voiced = min(Double(lineMidis.count) / Double(lineFrameCount), 1)
            let avgLevel = lineLevels.reduce(0, +) / Double(max(lineLevels.count, 1))
            let energy = min(avgLevel / 0.06, 1)
            score = Int((stability * 50 + voiced * 30 + energy * 20).rounded())
        }
        onLineScored?(lineIndex, min(max(score, 0), 100))
        lineIndex += 1
        lineMidis = []
        lineLevels = []
        lineFrameCount = 0
    }

    // MARK: 伴奏文件

    private var accompanimentURL: URL?

    func importAccompaniment(from url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let copy = FileManager.default.temporaryDirectory
            .appendingPathComponent("uaena-accompaniment-\(url.lastPathComponent)")
        try? FileManager.default.removeItem(at: copy)
        do {
            try FileManager.default.copyItem(at: url, to: copy)
            accompanimentURL = copy
            accompanimentName = url.deletingPathExtension().lastPathComponent
            statusText = "伴奏已导入：\(accompanimentName ?? "")，点「开始录音」开唱"
        } catch {
            statusText = "伴奏导入失败：\(error.localizedDescription)"
        }
    }

    func clearAccompaniment() {
        accompanimentURL = nil
        accompanimentName = nil
        statusText = "已清除伴奏，可清唱录音"
    }

    // MARK: 回放

    func togglePlayback() {
        if isPlayingBack {
            stopPlayback()
            return
        }
        guard let recordingURL else { return }
        do {
            #if os(iOS)
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
            #endif
            let player = try AVAudioPlayer(contentsOf: recordingURL)
            player.play()
            playbackPlayer = player
            isPlayingBack = true
            statusText = "回放录音中"
            let duration = player.duration
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(duration, 0.1) * 1_000_000_000))
                await MainActor.run {
                    if self.isPlayingBack { self.stopPlayback() }
                }
            }
        } catch {
            statusText = "回放失败：\(error.localizedDescription)"
        }
    }

    func stopPlayback() {
        playbackPlayer?.stop()
        playbackPlayer = nil
        isPlayingBack = false
    }

    func resetForNewTake() {
        lineIndex = 0
        pitchTrail = []
        elapsed = 0
    }
}

// MARK: - 页面

struct UaenaKaraokeView: View {
    @StateObject private var engine = UaenaKaraokeEngine()
    @State private var lyricsText = ""
    @State private var lineScores: [Int: Int] = [:]
    @State private var lastScore: Int?
    @State private var showImporter = false
    @State private var showLyricsEditor = false
    @State private var showPermissionAlert = false
    @State private var secondsPerLine: Double = 6

    private var lines: [String] {
        let parsed = lyricsText
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return parsed.isEmpty
            ? ["把歌词粘贴进来", "一句一行", "跟着伴奏唱", "每句结束自动评分"]
            : parsed
    }

    private var totalScore: Int? {
        guard !lineScores.isEmpty else { return nil }
        return lineScores.values.reduce(0, +) / lineScores.count
    }

    var body: some View {
        NavigationStack {
            ZStack {
                LinearGradient(
                    colors: [.orange.opacity(0.26), .pink.opacity(0.22), .purple.opacity(0.24)],
                    startPoint: .topLeading, endPoint: .bottomTrailing)
                    .ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 16) {
                        lyricCard
                        pitchCard
                        controlCard
                        mixerCard
                        scoreCard
                        Text("评分说明：简化算法，按每句音高稳定性、有声比例与能量打分，"
                             + "不与原唱旋律逐音比对，仅供娱乐参考。多人实时 K 歌房需要服务器，"
                             + "当前只有本地跟唱与录音。")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(16)
                }

                // 逐句分数弹窗：最上层短暂显示。
                if let lastScore {
                    VStack(spacing: 4) {
                        Text("\(lastScore)")
                            .font(.system(size: 54, weight: .heavy))
                        Text(scoreComment(lastScore))
                            .font(.system(size: 18, weight: .semibold))
                    }
                    .padding(.horizontal, 36)
                    .padding(.vertical, 22)
                    .background(.ultraThinMaterial,
                                in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .stroke(.white.opacity(0.4), lineWidth: 1)
                    }
                    .zIndex(100)
                    .transition(.scale.combined(with: .opacity))
                }
            }
            .navigationTitle("K 歌")
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: [.audio]) { result in
                if case .success(let url) = result {
                    engine.importAccompaniment(from: url)
                }
            }
            .sheet(isPresented: $showLyricsEditor) { lyricsEditor }
            .alert("需要麦克风权限", isPresented: $showPermissionAlert) {
                #if os(iOS)
                Button("去系统设置") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                #endif
                Button("取消", role: .cancel) {}
            } message: {
                Text("K 歌录音与评分需要使用麦克风，录音只保存在本机临时目录，不会上传。")
            }
            .onAppear {
                engine.onLineScored = { index, score in
                    lineScores[index] = score
                    withAnimation(.spring(duration: 0.35)) { lastScore = score }
                    Task {
                        try? await Task.sleep(nanoseconds: 1_600_000_000)
                        await MainActor.run {
                            withAnimation { lastScore = nil }
                        }
                    }
                }
            }
            .onDisappear {
                if engine.isRecording { engine.stopRecording() }
                engine.stopPlayback()
            }
        }
    }

    // MARK: 卡片

    private var lyricCard: some View {
        let current = min(engine.lineIndex, lines.count - 1)
        return VStack(spacing: 10) {
            Text(engine.accompanimentName ?? "本地 K 歌")
                .font(.system(size: 17, weight: .semibold))
                .lineLimit(1)
            if current > 0 {
                Text(lines[current - 1])
                    .font(.system(size: 17))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(lines[current])
                .font(.system(size: 30, weight: .bold))
                .multilineTextAlignment(.center)
                .lineLimit(2)
            if current + 1 < lines.count {
                Text(lines[current + 1])
                    .font(.system(size: 17))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            HStack(spacing: 12) {
                Button {
                    showLyricsEditor = true
                } label: {
                    Label("编辑歌词", systemImage: "text.alignleft")
                        .font(.system(size: 16))
                }
                Text("每句 \(Int(secondsPerLine)) 秒")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                Slider(value: $secondsPerLine, in: 3...12, step: 1)
                    .frame(width: 110)
                    .onChange(of: secondsPerLine) { value in
                        engine.secondsPerLine = value
                    }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(18)
        .modifier(UaenaKaraokeGlassCard())
    }

    private var pitchCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("实时音高")
                    .font(.system(size: 17, weight: .semibold))
                Spacer()
                Text(engine.currentMidi > 0
                     ? noteName(engine.currentMidi)
                     : (engine.isRecording ? "未检测到人声" : "未开始"))
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
            }
            UaenaKaraokePitchTrail(samples: engine.pitchTrail)
                .frame(height: 92)
            HStack(spacing: 10) {
                Image(systemName: "mic.fill").font(.system(size: 16))
                ProgressView(value: engine.level)
                Text(String(format: "%d:%02d", Int(engine.elapsed) / 60,
                            Int(engine.elapsed) % 60))
                    .font(.system(size: 15).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .modifier(UaenaKaraokeGlassCard())
    }

    private var controlCard: some View {
        VStack(spacing: 14) {
            Text(engine.statusText)
                .font(.system(size: 16))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            HStack(spacing: 14) {
                Button {
                    engine.isRecording ? engine.stopRecording() : startWithPermission()
                } label: {
                    Label(engine.isRecording ? "停止" : "开始录音",
                          systemImage: engine.isRecording ? "stop.circle.fill" : "mic.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(engine.isRecording ? .red : .accentColor)

                Button {
                    engine.togglePlayback()
                } label: {
                    Label(engine.isPlayingBack ? "停止回放" : "回放录音",
                          systemImage: engine.isPlayingBack ? "stop.fill" : "play.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.bordered)
                .disabled(!engine.hasRecording || engine.isRecording)
            }

            HStack(spacing: 14) {
                Button {
                    showImporter = true
                } label: {
                    Label(engine.accompanimentName == nil ? "导入伴奏" : "更换伴奏",
                          systemImage: "music.note.list")
                        .font(.system(size: 16))
                }
                .disabled(engine.isRecording)
                if engine.accompanimentName != nil {
                    Button(role: .destructive) {
                        engine.clearAccompaniment()
                    } label: {
                        Label("清除伴奏", systemImage: "trash")
                            .font(.system(size: 16))
                    }
                    .disabled(engine.isRecording)
                }
            }
        }
        .padding(18)
        .modifier(UaenaKaraokeGlassCard())
    }

    private var mixerCard: some View {
        VStack(spacing: 14) {
            volumeRow(title: "伴奏音量", icon: "music.note",
                      value: $engine.accompanimentVolume)
            Toggle(isOn: $engine.monitorEnabled) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("人声监听（耳返）")
                        .font(.system(size: 17))
                    Text("把自己的声音实时送回耳机，建议戴耳机使用，避免啸叫")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
            }
            volumeRow(title: "监听音量", icon: "ear",
                      value: $engine.monitorVolume)
                .disabled(!engine.monitorEnabled)
                .opacity(engine.monitorEnabled ? 1 : 0.45)
        }
        .padding(18)
        .modifier(UaenaKaraokeGlassCard())
    }

    private func volumeRow(title: String, icon: String,
                           value: Binding<Float>) -> some View {
        HStack(spacing: 12) {
            Label(title, systemImage: icon)
                .font(.system(size: 17))
                .frame(width: 128, alignment: .leading)
            Slider(value: value, in: 0...1)
            Text("\(Int(value.wrappedValue * 100))%")
                .font(.system(size: 15).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .trailing)
        }
    }

    private var scoreCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("逐句评分")
                    .font(.system(size: 17, weight: .semibold))
                Spacer()
                if let totalScore {
                    Text("平均 \(totalScore) 分")
                        .font(.system(size: 17, weight: .bold))
                }
            }
            if lineScores.isEmpty {
                Text("开始录音后，每句结束会在这里出分")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(lines.indices, id: \.self) { index in
                    if let score = lineScores[index] {
                        HStack(spacing: 10) {
                            Text(lines[index])
                                .font(.system(size: 16))
                                .lineLimit(1)
                            Spacer()
                            Text("\(score) 分")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(score >= 80 ? .green
                                                 : (score >= 60 ? .orange : .secondary))
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .modifier(UaenaKaraokeGlassCard())
    }

    private var lyricsEditor: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("一句一行粘贴歌词，录音时按「每句秒数」逐句推进并评分。")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                TextEditor(text: $lyricsText)
                    .font(.system(size: 18))
                    .frame(minHeight: 260)
                    .padding(8)
                    .background(.ultraThinMaterial,
                                in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                Spacer()
            }
            .padding(16)
            .navigationTitle("编辑歌词")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showLyricsEditor = false }
                        .font(.system(size: 17, weight: .semibold))
                }
            }
        }
    }

    // MARK: 动作

    private func startWithPermission() {
        engine.requestPermission { granted in
            if granted {
                lineScores = [:]
                engine.resetForNewTake()
                engine.secondsPerLine = secondsPerLine
                engine.startRecording()
            } else {
                showPermissionAlert = true
            }
        }
    }

    private func noteName(_ midi: Double) -> String {
        let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
        let rounded = Int(midi.rounded())
        return "\(names[((rounded % 12) + 12) % 12])\(rounded / 12 - 1)"
    }

    private func scoreComment(_ score: Int) -> String {
        switch score {
        case 90...: return "唱得漂亮"
        case 80..<90: return "很稳"
        case 60..<80: return "不错"
        case 1..<60: return "再接再厉"
        default: return "这一句没唱出声"
        }
    }
}

// MARK: - 音高轨迹图

private struct UaenaKaraokePitchTrail: View {
    let samples: [Double]

    var body: some View {
        Canvas { context, size in
            // 参考网格：每 12 半音一条。
            for midi in stride(from: 48.0, through: 72.0, by: 12.0) {
                var path = Path()
                let y = yPosition(midi, in: size)
                path.move(to: CGPoint(x: 8, y: y))
                path.addLine(to: CGPoint(x: size.width - 8, y: y))
                context.stroke(path, with: .color(.primary.opacity(0.12)), lineWidth: 0.8)
            }
            guard samples.count > 1 else {
                context.draw(
                    Text("开始录音后这里显示实时音高线")
                        .font(.system(size: 15))
                        .foregroundColor(.secondary),
                    at: CGPoint(x: size.width / 2, y: size.height / 2))
                return
            }
            var segment: [CGPoint] = []
            func flush() {
                guard segment.count > 1 else { segment = []; return }
                var path = Path()
                path.move(to: segment[0])
                for point in segment.dropFirst() { path.addLine(to: point) }
                context.stroke(path, with: .color(.green.opacity(0.9)),
                               style: StrokeStyle(lineWidth: 2.4, lineCap: .round,
                                                  lineJoin: .round))
                segment = []
            }
            for (index, midi) in samples.enumerated() {
                guard midi > 0 else { flush(); continue }
                let x = 8 + (size.width - 16) * CGFloat(index)
                    / CGFloat(max(samples.count - 1, 1))
                segment.append(CGPoint(x: x, y: yPosition(midi, in: size)))
            }
            flush()
        }
        .background(.white.opacity(0.10),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(.white.opacity(0.35), lineWidth: 0.8)
        }
    }

    private func yPosition(_ midi: Double, in size: CGSize) -> CGFloat {
        let normalized = min(max((midi - 45) / 31, 0), 1)
        return size.height - 10 - CGFloat(normalized) * (size.height - 20)
    }
}

private struct UaenaKaraokeGlassCard: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(.ultraThinMaterial,
                        in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .stroke(.white.opacity(0.35), lineWidth: 0.8)
            }
    }
}
