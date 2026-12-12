import SwiftUI

// Uaena 独有功能：音效均衡参数页。
// 重要说明（诚实标注）：本页目前只是参数页，尚未接入 Uaena 播放引擎，
// 调整滑杆不会改变当前播放声音。参数持久化在 UserDefaults，并通过
// UaenaEqualizerSettings.load() 与变更通知暴露给播放引擎，
// 引擎侧接入 AVAudioUnitEQ（或等价 DSP）后读取即可生效，无需改本页。

// MARK: - 参数模型（供播放引擎接入时读取）

struct UaenaEqualizerSettings: Equatable {
    /// 10 段中心频率（Hz）。
    static let bandFrequencies: [Int] = [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    static let bandCount = 10
    static let gainRange: ClosedRange<Double> = -12...12

    var isEnabled: Bool
    var presetName: String
    /// 每段增益（dB），长度恒为 bandCount，超出范围自动钳制。
    var gains: [Double]
    /// 前级增益（dB）。
    var preamp: Double

    init(isEnabled: Bool, presetName: String, gains: [Double], preamp: Double) {
        self.isEnabled = isEnabled
        self.presetName = presetName
        self.gains = (0..<Self.bandCount).map { index in
            let value = index < gains.count ? gains[index] : 0
            return min(max(value.isFinite ? value : 0, Self.gainRange.lowerBound),
                       Self.gainRange.upperBound)
        }
        self.preamp = min(max(preamp.isFinite ? preamp : 0, Self.gainRange.lowerBound),
                          Self.gainRange.upperBound)
    }

    static let flat = UaenaEqualizerSettings(
        isEnabled: false, presetName: "原声",
        gains: [Double](repeating: 0, count: bandCount), preamp: 0)

    // MARK: 持久化

    private enum Key {
        static let enabled = "uaena.equalizer.enabled"
        static let preset = "uaena.equalizer.preset"
        static let gains = "uaena.equalizer.gains"
        static let preamp = "uaena.equalizer.preamp"
    }

    /// 参数变更通知：播放引擎接入后监听此通知热更新 EQ。
    static let didChangeNotification =
        Notification.Name("uaena.equalizer.didChange")

    static func load(from defaults: UserDefaults = .standard) -> UaenaEqualizerSettings {
        let gains = (defaults.array(forKey: Key.gains) as? [NSNumber])?
            .map(\.doubleValue) ?? []
        return UaenaEqualizerSettings(
            isEnabled: defaults.bool(forKey: Key.enabled),
            presetName: defaults.string(forKey: Key.preset) ?? "原声",
            gains: gains,
            preamp: defaults.double(forKey: Key.preamp))
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(isEnabled, forKey: Key.enabled)
        defaults.set(presetName, forKey: Key.preset)
        defaults.set(gains, forKey: Key.gains)
        defaults.set(preamp, forKey: Key.preamp)
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }
}

// MARK: - 预设

private struct UaenaEqualizerPreset: Identifiable {
    var name: String
    var gains: [Double]
    var id: String { name }
}

private let uaenaEqualizerPresets: [UaenaEqualizerPreset] = [
    .init(name: "原声", gains: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
    .init(name: "流行", gains: [0, 1, 2, 1, -1, -1, 1, 2, 2, 1]),
    .init(name: "摇滚", gains: [3, 2, 1, -1, -2, -1, 1, 3, 3, 2]),
    .init(name: "电子", gains: [4, 3, 1, 0, -1, 0, 1, 3, 4, 3]),
    .init(name: "古典", gains: [-1, 0, 0, -1, -1, 0, 1, 2, 3, 3]),
    .init(name: "爵士", gains: [2, 1, 0, 1, -1, -1, 0, 1, 2, 2]),
    .init(name: "超重低音", gains: [6, 5, 4, 2, 0, -1, -2, -2, -1, 0]),
    .init(name: "清澈人声", gains: [-2, -2, -1, 0, 1, 3, 4, 3, 1, 0]),
    .init(name: "民谣", gains: [2, 1, 0, 1, -1, -1, 0, 1, 2, 2]),
    .init(name: "钢琴", gains: [-1, 0, 1, 2, 2, 2, 1, 1, 0, -1]),
    .init(name: "深夜", gains: [-2, -1, 0, 0, 1, 2, 3, 3, 2, 1]),
    .init(name: "车载", gains: [4, 3, 2, 1, 1, 2, 2, 1, 0, 0]),
    .init(name: "耳机", gains: [2, 2, 1, 0, 0, 0, -1, -2, -3, -4]),
    .init(name: "现场", gains: [3, 3, 2, 1, 0, 1, 2, 2, 1, 0]),
]

// MARK: - 页面

struct UaenaEqualizerView: View {
    @State private var settings = UaenaEqualizerSettings.load()

    private var isCustom: Bool {
        !uaenaEqualizerPresets.contains {
            $0.name == settings.presetName && $0.gains == settings.gains
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                LinearGradient(
                    colors: [.teal.opacity(0.26), .blue.opacity(0.22), .purple.opacity(0.24)],
                    startPoint: .topLeading, endPoint: .bottomTrailing)
                    .ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 16) {
                        noticeCard
                        curveCard
                        presetCard
                        bandCard
                        preampCard
                        Button(role: .destructive) {
                            settings = .flat
                            settings.save()
                        } label: {
                            Label("恢复原声（全部归零）", systemImage: "arrow.counterclockwise")
                                .font(.system(size: 17, weight: .semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(16)
                }
            }
            .navigationTitle("音效均衡")
            .onChange(of: settings) { newValue in newValue.save() }
        }
    }

    // MARK: 卡片

    private var noticeCard: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 22))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 5) {
                Text("参数页 · 尚未接入播放引擎")
                    .font(.system(size: 17, weight: .semibold))
                Text("这里的调整会保存下来，但暂时不会改变正在播放的声音；"
                     + "等播放引擎接入均衡器后会自动按这组参数生效。")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(18)
        .modifier(UaenaEqualizerGlassCard())
    }

    private var curveCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: $settings.isEnabled) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("启用均衡器")
                        .font(.system(size: 18, weight: .semibold))
                    Text(settings.isEnabled
                         ? "当前预设：\(isCustom ? "自定义" : settings.presetName)"
                         : "关闭时按原声参数保存")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                }
            }
            UaenaEqualizerCurve(gains: settings.gains, enabled: settings.isEnabled)
                .frame(height: 130)
        }
        .padding(18)
        .modifier(UaenaEqualizerGlassCard())
    }

    private var presetCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("预设")
                .font(.system(size: 18, weight: .semibold))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 10)],
                      spacing: 10) {
                ForEach(uaenaEqualizerPresets) { preset in
                    let selected = !isCustom && settings.presetName == preset.name
                    Button {
                        settings.presetName = preset.name
                        settings.gains = preset.gains
                        settings.isEnabled = preset.name != "原声" || settings.isEnabled
                    } label: {
                        Text(preset.name)
                            .font(.system(size: 16, weight: selected ? .bold : .regular))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(
                                selected ? Color.accentColor.opacity(0.85)
                                    : Color.white.opacity(0.22),
                                in: Capsule())
                            .foregroundStyle(selected ? .white : .primary)
                            .overlay {
                                Capsule().stroke(.white.opacity(0.4), lineWidth: 0.8)
                            }
                    }
                    .buttonStyle(.plain)
                }
                if isCustom {
                    Text("自定义")
                        .font(.system(size: 16, weight: .bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(Color.accentColor.opacity(0.85), in: Capsule())
                        .foregroundStyle(.white)
                }
            }
        }
        .padding(18)
        .modifier(UaenaEqualizerGlassCard())
    }

    private var bandCard: some View {
        VStack(spacing: 14) {
            ForEach(UaenaEqualizerSettings.bandFrequencies.indices, id: \.self) { index in
                HStack(spacing: 12) {
                    Text(frequencyLabel(UaenaEqualizerSettings.bandFrequencies[index]))
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 62, alignment: .leading)
                    Slider(value: gainBinding(index),
                           in: UaenaEqualizerSettings.gainRange, step: 0.5)
                    Text(gainLabel(settings.gains[index]))
                        .font(.system(size: 15).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 64, alignment: .trailing)
                }
            }
            Text("每段范围 −12 到 +12 dB，拖动后自动保存并变为「自定义」")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
        }
        .padding(18)
        .modifier(UaenaEqualizerGlassCard())
        .opacity(settings.isEnabled ? 1 : 0.55)
    }

    private var preampCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("前级增益")
                .font(.system(size: 18, weight: .semibold))
            HStack(spacing: 12) {
                Image(systemName: "speaker.wave.2.fill").font(.system(size: 18))
                Slider(value: $settings.preamp,
                       in: UaenaEqualizerSettings.gainRange, step: 0.5)
                Text(gainLabel(settings.preamp))
                    .font(.system(size: 15).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 64, alignment: .trailing)
            }
            Text("整体音量补偿；多段推高时适当调低可避免破音。")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
        }
        .padding(18)
        .modifier(UaenaEqualizerGlassCard())
        .opacity(settings.isEnabled ? 1 : 0.55)
    }

    // MARK: 工具

    private func gainBinding(_ index: Int) -> Binding<Double> {
        Binding(
            get: { settings.gains[index] },
            set: { settings.gains[index] = $0 })
    }

    private func frequencyLabel(_ hertz: Int) -> String {
        hertz >= 1000 ? "\(hertz / 1000)kHz" : "\(hertz)Hz"
    }

    private func gainLabel(_ gain: Double) -> String {
        gain == 0 ? "0 dB" : String(format: "%+.1f dB", gain)
    }
}

// MARK: - 曲线图

private struct UaenaEqualizerCurve: View {
    let gains: [Double]
    let enabled: Bool

    var body: some View {
        Canvas { context, size in
            let midY = size.height / 2
            // 零线与 ±6 dB 参考线。
            for offset in [-6.0, 0.0, 6.0] {
                let y = midY - CGFloat(offset / 12) * (size.height / 2 - 12)
                var line = Path()
                line.move(to: CGPoint(x: 10, y: y))
                line.addLine(to: CGPoint(x: size.width - 10, y: y))
                context.stroke(
                    line,
                    with: .color(.primary.opacity(offset == 0 ? 0.35 : 0.14)),
                    style: StrokeStyle(lineWidth: 1,
                                       dash: offset == 0 ? [] : [4, 4]))
            }
            let points = gains.enumerated().map { index, gain in
                CGPoint(
                    x: 14 + (size.width - 28) * CGFloat(index)
                        / CGFloat(max(gains.count - 1, 1)),
                    y: midY - CGFloat(gain / 12) * (size.height / 2 - 12))
            }
            guard points.count > 1 else { return }
            var curve = Path()
            curve.move(to: points[0])
            for i in 1..<points.count {
                let control = CGPoint(x: (points[i - 1].x + points[i].x) / 2,
                                      y: points[i - 1].y)
                let control2 = CGPoint(x: (points[i - 1].x + points[i].x) / 2,
                                       y: points[i].y)
                curve.addCurve(to: points[i], control1: control, control2: control2)
            }
            let color = enabled ? Color.accentColor : Color.secondary
            context.stroke(curve, with: .color(color),
                           style: StrokeStyle(lineWidth: 3, lineCap: .round,
                                              lineJoin: .round))
            for point in points {
                let dot = Path(ellipseIn: CGRect(x: point.x - 4, y: point.y - 4,
                                                 width: 8, height: 8))
                context.fill(dot, with: .color(color))
                context.stroke(dot, with: .color(.white.opacity(0.9)), lineWidth: 1.2)
            }
        }
        .background(.white.opacity(0.10),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(.white.opacity(0.35), lineWidth: 0.8)
        }
    }
}

private struct UaenaEqualizerGlassCard: ViewModifier {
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
