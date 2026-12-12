import AVFoundation
import SwiftUI
#if canImport(ShazamKit)
import ShazamKit
#endif
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// Uaena 独有功能：听歌识曲。
// - 首选 ShazamKit：AVAudioEngine 采集麦克风，SHSession 实时匹配，
//   结果展示歌名 / 歌手 / 封面，并保存识别历史。
// - 真识别需要 App 具备 com.apple.developer.shazamkit entitlement；
//   没有 entitlement 时 SHSession 会报错，本页如实显示错误并自动降级为
//   「只录音」模式：录下 10 秒环境声可回放，并说明如何开通，
//   不假装识别成功。
// 权限：需要麦克风权限（Info.plist 须含 NSMicrophoneUsageDescription）。

// MARK: - 识别结果与历史

private struct UaenaRecognitionResult: Identifiable, Uaenable {
    var id = UUID()
    var title: String
    var artist: String
    var artworkURL: String?
    var appleMusicURL: String?
    var date: Date
}

private enum UaenaRecognitionHistory {
    private static let key = "uaena.recognition.history"

    static func load() -> [UaenaRecognitionResult] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode(
                [UaenaRecognitionResult].self, from: data) else { return [] }
        return decoded
    }

    static func save(_ results: [UaenaRecognitionResult]) {
        if let data = try? JSONEncoder().encode(Array(results.prefix(30))) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

// MARK: - 识别引擎

@MainActor
private final class UaenaRecognitionEngine: NSObject, ObservableObject {
    enum Phase: Equatable {
        case idle
        case listening
        case recordingOnly   // 降级：只录音
        case matched
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var result: UaenaRecognitionResult?
    @Published private(set) var level: Double = 0
    @Published private(set) var secondsLeft: Int = 0
    @Published private(set) var hasClip = false
    @Published private(set) var isPlayingClip = false
    @Published private(set) var degradedReason: String?

    private var audioEngine: AVAudioEngine?
    #if canImport(ShazamKit)
    private var session: SHSession?
    #endif
    private var clipFile: AVAudioFile?
    private var clipURL: URL?
    private var clipPlayer: AVAudioPlayer?
    private var countdownTask: Task<Void, Never>?

    var isBusy: Bool { phase == .listening || phase == .recordingOnly }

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

    func start() {
        guard !isBusy else { return }
        stopClipPlayback()
        result = nil
        degradedReason = nil
        hasClip = false
        do {
            #if os(iOS)
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.record, mode: .default)
            try audioSession.setActive(true)
            #endif
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0 else {
                phase = .failed("没有检测到麦克风输入")
                return
            }

            // 无论识别还是降级，都同时把环境声录下来，失败后可回放。
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("uaena-recognition-clip.caf")
            try? FileManager.default.removeItem(at: url)
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            clipFile = file
            clipURL = url

            #if canImport(ShazamKit)
            let shazam = SHSession()
            shazam.delegate = self
            session = shazam
            #endif
            #if canImport(ShazamKit)
            let tapSession = session
            #endif

            input.installTap(onBus: 0, bufferSize: 8192, format: format) {
                [weak self] buffer, time in
                try? file.write(from: buffer)
                #if canImport(ShazamKit)
                tapSession?.matchStreamingBuffer(buffer, at: time)
                #endif
                let rms = Self.rms(of: buffer)
                Task { @MainActor in self?.level = min(rms * 8, 1) }
            }
            engine.prepare()
            try engine.start()
            audioEngine = engine
            #if canImport(ShazamKit)
            phase = .listening
            startCountdown(seconds: 20) { [weak self] in
                self?.finish(with: .failed("20 秒内没有识别出来，靠近音源再试一次"))
            }
            #else
            degrade(reason: "当前系统不支持 ShazamKit")
            #endif
        } catch {
            phase = .failed("启动失败：\(error.localizedDescription)")
            teardown()
        }
    }

    func stop() {
        finish(with: .idle)
    }

    /// Shazam 不可用时降级：继续录满 10 秒，只录音 + 说明。
    private func degrade(reason: String) {
        degradedReason = reason
        phase = .recordingOnly
        startCountdown(seconds: 10) { [weak self] in
            self?.finish(with: .idle)
        }
    }

    private func finish(with newPhase: Phase) {
        countdownTask?.cancel()
        countdownTask = nil
        teardown()
        hasClip = clipURL != nil
        level = 0
        secondsLeft = 0
        phase = newPhase
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(
            false, options: .notifyOthersOnDeactivation)
        #endif
    }

    private func teardown() {
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine?.stop()
        audioEngine = nil
        #if canImport(ShazamKit)
        session = nil
        #endif
        clipFile = nil
    }

    private func startCountdown(seconds: Int, onExpire: @escaping () -> Void) {
        countdownTask?.cancel()
        secondsLeft = seconds
        countdownTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                self.secondsLeft -= 1
                if self.secondsLeft <= 0 {
                    onExpire()
                    return
                }
            }
        }
    }

    // MARK: 录音回放（降级模式）

    func toggleClipPlayback() {
        if isPlayingClip {
            stopClipPlayback()
            return
        }
        guard let clipURL else { return }
        do {
            #if os(iOS)
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
            #endif
            let player = try AVAudioPlayer(contentsOf: clipURL)
            player.play()
            clipPlayer = player
            isPlayingClip = true
            let duration = player.duration
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(duration, 0.1) * 1_000_000_000))
                await MainActor.run {
                    if self.isPlayingClip { self.stopClipPlayback() }
                }
            }
        } catch {
            phase = .failed("回放失败：\(error.localizedDescription)")
        }
    }

    func stopClipPlayback() {
        clipPlayer?.stop()
        clipPlayer = nil
        isPlayingClip = false
    }

    private nonisolated static func rms(of buffer: AVAudioPCMBuffer) -> Double {
        guard let channel = buffer.floatChannelData?[0] else { return 0 }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<count { sum += channel[i] * channel[i] }
        return Double(sqrt(sum / Float(count)))
    }
}

#if canImport(ShazamKit)
extension UaenaRecognitionEngine: SHSessionDelegate {
    nonisolated func session(_ session: SHSession,
                             didFind match: SHMatch) {
        guard let item = match.mediaItems.first else { return }
        let found = UaenaRecognitionResult(
            title: item.title ?? "未知歌名",
            artist: item.artist ?? "未知歌手",
            artworkURL: item.artworkURL?.absoluteString,
            appleMusicURL: item.appleMusicURL?.absoluteString,
            date: Date())
        Task { @MainActor in
            self.result = found
            self.finish(with: .matched)
        }
    }

    nonisolated func session(_ session: SHSession,
                             didNotFindMatchFor signature: SHSignature,
                             error: Error?) {
        // 单次签名未命中是正常情况，继续听；带错误才说明不可用。
        guard let error else { return }
        let message = error.localizedDescription
        Task { @MainActor in
            guard self.phase == .listening else { return }
            self.degrade(reason: message)
        }
    }
}
#endif

// MARK: - 页面

struct UaenaRecognitionView: View {
    @StateObject private var engine = UaenaRecognitionEngine()
    @State private var history: [UaenaRecognitionResult] = UaenaRecognitionHistory.load()
    @State private var showPermissionAlert = false
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ZStack {
                LinearGradient(
                    colors: [.pink.opacity(0.28), .indigo.opacity(0.24), .cyan.opacity(0.22)],
                    startPoint: .topLeading, endPoint: .bottomTrailing)
                    .ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 18) {
                        pulseButton
                        statusText
                        if engine.isBusy {
                            ProgressView(value: engine.level)
                                .padding(.horizontal, 40)
                        }
                        if let result = engine.result {
                            resultCard(result)
                        }
                        if engine.hasClip, !engine.isBusy {
                            clipCard
                        }
                        if !history.isEmpty {
                            historyCard
                        }
                        Text("说明：识曲由 ShazamKit 提供，需要 App 开通 ShazamKit 能力"
                             + "（entitlement）后才能真正识别；未开通时会自动降级为录音模式，"
                             + "并显示系统返回的错误，不会假装识别成功。")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(16)
                }
            }
            .navigationTitle("听歌识曲")
            // 权限弹窗挂在页面最上层。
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
                Text("听歌识曲需要用麦克风听周围正在播放的音乐，录音只保存在本机临时目录。")
            }
            .onChange(of: engine.result?.id) { _ in
                if let result = engine.result {
                    history.insert(result, at: 0)
                    UaenaRecognitionHistory.save(history)
                }
            }
            .onDisappear {
                if engine.isBusy { engine.stop() }
                engine.stopClipPlayback()
            }
        }
    }

    // MARK: 组件

    private var pulseButton: some View {
        Button {
            engine.isBusy ? engine.stop() : startWithPermission()
        } label: {
            ZStack {
                Circle()
                    .fill(.ultraThinMaterial)
                    .overlay {
                        Circle().stroke(.white.opacity(0.45), lineWidth: 1)
                    }
                Circle()
                    .fill(Color.pink.opacity(engine.isBusy ? 0.45 : 0.30))
                    .scaleEffect(engine.isBusy ? 1 + engine.level * 0.25 : 1)
                    .animation(.easeOut(duration: 0.15), value: engine.level)
                VStack(spacing: 8) {
                    Image(systemName: engine.isBusy ? "stop.fill" : "music.note")
                        .font(.system(size: 52, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(engine.isBusy ? "停止" : "开始识曲")
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 190, height: 190)
        }
        .buttonStyle(.plain)
        .padding(.top, 28)
    }

    private var statusText: some View {
        Text(statusMessage)
            .font(.system(size: 17))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(minHeight: 48)
    }

    private var statusMessage: String {
        switch engine.phase {
        case .idle:
            if let reason = engine.degradedReason {
                return "ShazamKit 暂不可用（\(reason)），已降级录音，可回放刚才录到的声音"
            }
            return "点上方按钮，开始听周围正在播放的音乐"
        case .listening:
            return "正在聆听…还剩 \(engine.secondsLeft) 秒，靠近音源效果更好"
        case .recordingOnly:
            return "ShazamKit 暂不可用，降级录音中…还剩 \(engine.secondsLeft) 秒"
        case .matched:
            return "识别成功"
        case .failed(let message):
            return message
        }
    }

    private func resultCard(_ result: UaenaRecognitionResult) -> some View {
        VStack(spacing: 14) {
            HStack(spacing: 14) {
                AsyncImage(url: result.artworkURL.flatMap(URL.init(string:))) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Color.white.opacity(0.25)
                        .overlay {
                            Image(systemName: "music.note")
                                .font(.system(size: 30))
                                .foregroundStyle(.secondary)
                        }
                }
                .frame(width: 78, height: 78)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                VStack(alignment: .leading, spacing: 6) {
                    Text(result.title)
                        .font(.system(size: 21, weight: .bold))
                        .lineLimit(2)
                    Text(result.artist)
                        .font(.system(size: 17))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 12) {
                Button {
                    copyResult(result)
                } label: {
                    Label(copied ? "已复制" : "复制歌名歌手",
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.bordered)

                if let raw = result.appleMusicURL, let url = URL(string: raw) {
                    Link(destination: url) {
                        Label("在 Apple Music 打开", systemImage: "arrow.up.forward.app")
                            .font(.system(size: 16, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(18)
        .modifier(UaenaRecognitionGlassCard())
    }

    private var clipCard: some View {
        HStack(spacing: 14) {
            Image(systemName: "waveform")
                .font(.system(size: 26))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text("刚才录到的声音")
                    .font(.system(size: 17, weight: .semibold))
                Text("降级录音保存在本机，可回放确认录到了什么")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                engine.toggleClipPlayback()
            } label: {
                Image(systemName: engine.isPlayingClip
                      ? "stop.circle.fill" : "play.circle.fill")
                    .font(.system(size: 40))
            }
            .buttonStyle(.plain)
        }
        .padding(18)
        .modifier(UaenaRecognitionGlassCard())
    }

    private var historyCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("识别历史")
                    .font(.system(size: 18, weight: .semibold))
                Spacer()
                Button(role: .destructive) {
                    history = []
                    UaenaRecognitionHistory.save(history)
                } label: {
                    Text("清空").font(.system(size: 16))
                }
            }
            ForEach(history) { item in
                HStack(spacing: 12) {
                    AsyncImage(url: item.artworkURL.flatMap(URL.init(string:))) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        Color.white.opacity(0.25)
                    }
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title)
                            .font(.system(size: 17, weight: .semibold))
                            .lineLimit(1)
                        Text(item.artist)
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Text(item.date, style: .date)
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(18)
        .modifier(UaenaRecognitionGlassCard())
    }

    // MARK: 动作

    private func startWithPermission() {
        engine.requestPermission { granted in
            if granted {
                copied = false
                engine.start()
            } else {
                showPermissionAlert = true
            }
        }
    }

    private func copyResult(_ result: UaenaRecognitionResult) {
        #if os(iOS)
        UIPasteboard.general.string = "\(result.title) - \(result.artist)"
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("\(result.title) - \(result.artist)",
                                       forType: .string)
        #endif
        copied = true
    }
}

private struct UaenaRecognitionGlassCard: ViewModifier {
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
