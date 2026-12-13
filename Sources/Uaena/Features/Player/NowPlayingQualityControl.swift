import SwiftUI

/// The served-quality badge under the scrubber. Tapping it opens 音源优选,
/// where the quality preference, the platform's tiers and every custom
/// source's answers live together. While AutoMix hands over to the next
/// song, the badge gives way to MeloX's 混音中 status pill.
struct NowPlayingQualityControl: View {
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var autoMix = PlayerService.shared.autoMixStatus
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showBubble = false
    @State private var bubbleOptions: [AudioQualityOption] = []
    @State private var bubbleLoading = false
    @State private var bubbleError: String?

    private var currentQuality: AudioQuality? {
        player.servedQuality.flatMap(AudioQuality.init(rawValue:))
    }

    private var title: String {
        // KuGou can resolve a playable stream without reporting its encoding.
        // Keep the control available without presenting the preference as fact.
        if player.audioQualityBadgeState == nil, player.currentTrack != nil {
            return String(localized: "音质")
        }
        switch player.audioQualityBadgeState {
        case .quality(let level):
            return AudioQuality(rawValue: level).map(qualityTitle) ?? String(localized: "音质")
        case .externalSource:
            return currentQuality.map(qualityTitle) ?? String(localized: "音质")
        case nil:
            return ""
        }
    }

    /// The unified name alone: the badge is short, and every platform's
    /// tier reads the same here.
    private func qualityTitle(_ quality: AudioQuality) -> String {
        quality.displayName
    }

    private var badgeQuality: AudioQuality? {
        switch player.audioQualityBadgeState {
        case .quality(let level): return AudioQuality(rawValue: level)
        case .externalSource: return currentQuality
        case nil: return nil
        }
    }

    var body: some View {
        ZStack {
            if autoMix.isActive {
                AutoMixStatusPill(status: autoMix)
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
            } else if !title.isEmpty {
                // Keep the trigger separate from the scrubber gesture.
                qualityButton
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: autoMix.isActive)
    }

    /// The scrubber row's coordinate space, in which `visibleFrame` is reported.
    static let rowSpace = "nowPlayingScrubberRow"
    /// The overlay slot the badge is centred in at the row's bottom edge.
    static let slotSize = CGSize(width: 148, height: 24)

    /// The drawn capsule's frame in `rowSpace`, so the scrubber row's finger
    /// fallback can match the visible badge exactly.
    var visibleFrame: Binding<CGRect>? = nil

    /// Tapping the badge pops the quality bubble; shared with the scrubber
    /// row's finger fallback (see `NowPlayingScrubber`).
    static let bubbleNotification = Notification.Name("uaena.qualityBubble")

    @MainActor static func open(player: PlayerService) {
        // The 混音中 status is not a control: the scrubber row's finger
        // fallback, which still holds the badge's last frame, must not open
        // the bubble through it mid-hand-over.
        guard player.currentTrack != nil, !player.isSwitchingAudioQuality,
              !player.autoMixStatus.isActive else { return }
        NotificationCenter.default.post(name: bubbleNotification, object: nil)
    }

    /// The bubble's 切换音源 entry: the full 音源优选 page.
    @MainActor static func openSourcePicker(player: PlayerService) {
        guard let track = player.currentTrack, !player.isSwitchingAudioQuality else { return }
        MeteredDownloadCenter.shared.playbackSourceRequest = DownloadSourceRequest(track: track)
    }

    private var qualityButton: some View {
        Button {
            showBubble = true
        } label: {
            HStack(spacing: 4) {
                if player.isSwitchingAudioQuality {
                    ProgressView().controlSize(.mini).tint(.white)
                } else if let badgeQuality,
                          [AudioQuality.lossless, .hires, .jyeffect, .sky, .jymaster].contains(badgeQuality) {
                    QualityWaveMark()
                        .stroke(style: StrokeStyle(lineWidth: 0.85, lineCap: .round, lineJoin: .round))
                        .frame(width: 15, height: 11)
                }
                Text(title)
                    .lineLimit(1)
            }
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.white.opacity(0.70))
            .padding(.horizontal, 7)
            .frame(height: 21)
            .overlay {
                Capsule().strokeBorder(.white.opacity(0.28), lineWidth: 0.75)
            }
            .fixedSize(horizontal: true, vertical: false)
            // Taps count only on the drawn capsule, not the wider slot.
            .contentShape(Capsule())
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.rowSpace)) } action: { frame in
                visibleFrame?.wrappedValue = frame
            }
            .frame(maxWidth: .infinity, minHeight: 24)
        }
        .buttonStyle(.plain)
        .disabled(player.currentTrack == nil || player.isSwitchingAudioQuality)
        .accessibilityLabel("当前音质")
        .accessibilityValue(title)
        .accessibilityHint("打开音源优选，选择音质或音源")
        .accessibilityIdentifier("nowPlayingAudioQuality")
        .onReceive(NotificationCenter.default.publisher(for: Self.bubbleNotification)) { _ in
            showBubble = true
        }
        .popover(isPresented: $showBubble, arrowEdge: .bottom) {
            qualityBubble
                .modifier(QualityBubblePresentation())
        }
        .onChange(of: showBubble) { shown in
            if shown { Task { await loadBubbleOptions() } }
        }
    }

    // MARK: - Quality bubble

    private var bubblePlatformName: String {
        if let source = player.currentExternalSourceID { return source.displayName }
        return player.currentTrack?.provider.name ?? ""
    }

    private func loadBubbleOptions() async {
        guard let track = player.currentTrack else { return }
        bubbleLoading = true
        bubbleError = nil
        do {
            let options = try await MusicLibrary.songAudioQualityOptions(id: track.id)
            bubbleOptions = AudioQualityOption.unified(options).reversed()
        } catch {
            bubbleOptions = []
            bubbleError = PlaybackFailure.describe(error)
        }
        bubbleLoading = false
    }

    /// 约大小：标题里有真实码率就用它估算，否则按档位典型码率估算，均标注「约」。
    private func approxSize(_ option: AudioQualityOption) -> String? {
        guard let track = player.currentTrack, track.duration > 0 else { return nil }
        var kbps: Double?
        if let range = option.title.range(of: "kbps") {
            let head = option.title[..<range.lowerBound]
            let digits = head.reversed().drop(while: { $0 == " " })
                .prefix(while: { $0.isNumber || $0 == "." })
            kbps = Double(String(digits.reversed()))
        }
        if kbps == nil {
            switch option.quality {
            case .standard: kbps = 128
            case .higher: kbps = 192
            case .exhigh: kbps = 320
            case .lossless: kbps = 900
            case .hires: kbps = 1800
            case .jyeffect: kbps = 1200
            case .sky: kbps = 1000
            case .jymaster: kbps = 2304
            }
        }
        guard let kbps, kbps > 0 else { return nil }
        let mb = kbps * track.duration / 8 / 1000
        return String(format: "约%.1f MB", mb)
    }

    private func chooseBubble(_ quality: AudioQuality) {
        showBubble = false
        if player.currentExternalSourceID == nil, !player.playsDownloadedCopy {
            Task { await player.switchAudioQuality(to: quality, alwaysHighest: false) }
        } else {
            SettingsManager.shared.alwaysHighestAudioQuality = false
            SettingsManager.shared.audioQuality = quality
            Task { await player.switchSource(to: .official(quality)) }
        }
    }

    private var qualityBubble: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(bubblePlatformName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 8)
            if bubbleLoading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).tint(.white)
                    Text("正在获取音质…").font(.system(size: 13)).foregroundStyle(.white.opacity(0.7))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            } else if let bubbleError {
                Text(bubbleError)
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.7))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            } else if bubbleOptions.isEmpty {
                Text("暂无可播放音质")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.7))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            } else {
                ForEach(bubbleOptions) { option in
                    let current = badgeQuality == option.quality
                    Button {
                        if !current { chooseBubble(option.quality) }
                    } label: {
                        HStack(spacing: 8) {
                            Text(option.quality.displayName)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(current ? Color.white : Color.white.opacity(0.85))
                                .padding(.horizontal, 10)
                                .frame(height: 24)
                                .background(Capsule().fill(current ? Color.red.opacity(0.85) : Color.white.opacity(0.14)))
                            if let size = approxSize(option) {
                                Text(size)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.white.opacity(0.55))
                                    .monospacedDigit()
                            }
                            Spacer(minLength: 12)
                            if current {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.red)
                            } else if !option.isPlayable {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.white.opacity(0.4))
                            }
                        }
                        .padding(.horizontal, 16)
                        .frame(height: 40)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!option.isPlayable && !current)
                    .opacity(option.isPlayable || current ? 1 : 0.45)
                }
            }
            Divider().overlay(Color.white.opacity(0.15))
                .padding(.top, 6)
            Button {
                showBubble = false
                Self.openSourcePicker(player: player)
            } label: {
                HStack {
                    Text("切换音源")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.5))
                }
                .padding(.horizontal, 16)
                .frame(height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .frame(width: 250)
        .background(Color.black.opacity(0.72))
    }
}

/// Dark glass popover on compact widths too (iOS 16.4+); older systems
/// fall back to the system popover/sheet presentation.
private struct QualityBubblePresentation: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.4, macOS 13.3, *) {
            content
                .presentationCompactAdaptation(.popover)
                .presentationBackground(Color.black.opacity(0.72))
        } else {
            content
        }
    }
}

/// Three flowing strokes identify lossless/high-resolution audio without a
/// disclosure arrow. The mark remains crisp at the compact badge size.
private struct QualityWaveMark: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let width = rect.width * 0.72
        for wave in 0..<3 {
            let offset = CGFloat(wave) * rect.width * 0.14
            for step in 0...32 {
                let t = CGFloat(step) / 32
                let point = CGPoint(
                    x: rect.minX + offset + width * t,
                    y: rect.midY - sin(t * .pi * 2) * rect.height * 0.38
                )
                if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
        }
        return path
    }
}

/// MeloX's AutoMix status: a waveform that keeps pulsing, 混音中, a short
/// progress bar and the percentage, in the quality badge's place.
private struct AutoMixStatusPill: View {
    @ObservedObject var status: AutoMixTransitionStatus

    private var percent: Int { status.percent ?? 0 }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "waveform")
                .font(.system(size: 9, weight: .semibold))
                .modifier(AutoMixWaveformPulse())
            Text("混音中")
                .lineLimit(1)
            AutoMixProgressBar(fraction: Double(percent) / 100)
                .frame(width: 30, height: 3)
            Text(verbatim: "\(percent)%")
                .monospacedDigit()
                .lineLimit(1)
                .frame(minWidth: 24, alignment: .trailing)
        }
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(.white.opacity(0.86))
        .padding(.horizontal, 8)
        .frame(height: 21)
        .background(Capsule().fill(.white.opacity(0.16)))
        .overlay { Capsule().strokeBorder(.white.opacity(0.28), lineWidth: 0.75) }
        .fixedSize(horizontal: true, vertical: false)
        .frame(maxWidth: .infinity, minHeight: 24)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("自动混音中")
        .accessibilityValue(accessibilityValue)
        .accessibilityIdentifier("nowPlayingAutoMixStatus")
    }

    private var accessibilityValue: String {
        if let title = status.incomingTitle, !title.isEmpty {
            return String(localized: "正在过渡到\(title)，\(percent)%")
        }
        return "\(percent)%"
    }
}

/// A thin track the same on every OS; the system linear `ProgressView`
/// draws differently on macOS and iPadOS 16.
private struct AutoMixProgressBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.25))
                Capsule().fill(.white.opacity(0.9))
                    .frame(width: geo.size.width * min(max(fraction, 0), 1))
            }
        }
        .animation(.linear(duration: 0.12), value: fraction)
    }
}

/// The waveform's iterative variable-colour pulse (MeloX); on iPadOS 16,
/// which has no symbol effects, a gentle opacity breath stands in.
private struct AutoMixWaveformPulse: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showBubble = false
    @State private var bubbleOptions: [AudioQualityOption] = []
    @State private var bubbleLoading = false
    @State private var bubbleError: String?
    @State private var dimmed = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            content
                .symbolEffect(.variableColor.iterative, options: .repeating.speed(1.2), isActive: !reduceMotion)
        } else {
            content
                .opacity(reduceMotion ? 1 : (dimmed ? 0.35 : 1))
                .onAppear {
                    guard !reduceMotion else { return }
                    withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) { dimmed = true }
                }
        }
    }
}
