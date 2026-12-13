import SwiftUI

/// Uaena 升降调 / 变速 panel: pitch shift in semitones and playback
/// speed, applied natively through the engine's time-pitch node.
/// All branding and copy are Uaena's own.
struct UaenaPitchSpeedView: View {
    @ObservedObject private var player = PlayerService.shared

    private var pitchText: String {
        player.pitchSemitones == 0 ? "原调" : String(format: "%+d 半音", player.pitchSemitones)
    }

    private var speedText: String {
        String(format: "%.2fx", player.playbackSpeed)
    }

    var body: some View {
        ZStack {
            UaenaBackgroundLayer()
            ScrollView {
                VStack(spacing: 16) {
                    pitchCard
                    speedCard
                    rememberCard
                    Button(role: .destructive) {
                        player.resetPitchSpeed()
                    } label: {
                        Label("恢复原调原速", systemImage: "arrow.counterclockwise")
                            .font(.system(size: 17, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                    }
                    .buttonStyle(.bordered)
                    .disabled(player.pitchSemitones == 0 && player.playbackSpeed == 1.0)
                }
                .padding(16)
            }
        }
        .navigationTitle("升降调 · 变速")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private var pitchCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("升降调", systemImage: "arrow.up.and.down")
                    .font(.headline)
                Spacer()
                Text(pitchText)
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            HStack(spacing: 12) {
                stepButton(systemImage: "minus.circle.fill", label: "降半音") {
                    player.setPitchSemitones(player.pitchSemitones - 1)
                }
                .disabled(player.pitchSemitones <= -6)
                Slider(
                    value: Binding(
                        get: { Double(player.pitchSemitones) },
                        set: { player.setPitchSemitones(Int($0.rounded())) }
                    ),
                    in: -6...6, step: 1
                )
                stepButton(systemImage: "plus.circle.fill", label: "升半音") {
                    player.setPitchSemitones(player.pitchSemitones + 1)
                }
                .disabled(player.pitchSemitones >= 6)
            }
            HStack {
                Text("降 6").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text("原调").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text("升 6").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private var speedCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("变速", systemImage: "speedometer")
                    .font(.headline)
                Spacer()
                Text(speedText)
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(
                value: Binding(
                    get: { player.playbackSpeed },
                    set: { player.setPlaybackSpeed($0) }
                ),
                in: 0.75...1.5, step: 0.05
            )
            HStack(spacing: 8) {
                ForEach([0.75, 0.9, 1.0, 1.1, 1.25, 1.5], id: \.self) { speed in
                    Button(String(format: "%.2gx", speed)) {
                        player.setPlaybackSpeed(speed)
                    }
                    .buttonStyle(.bordered)
                    .tint(player.playbackSpeed == speed ? .accentColor : .secondary)
                    .frame(maxWidth: .infinity)
                }
            }
            Text("变速不改变音调，歌词与锁屏进度同步跟随。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private var rememberCard: some View {
        Toggle(isOn: $player.rememberPitchSpeedPerTrack) {
            VStack(alignment: .leading, spacing: 2) {
                Text("单曲记忆").font(.headline)
                Text("每首歌单独记住升降调与速度；关闭后当前设置带到下一首。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func stepButton(systemImage: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 28))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}
