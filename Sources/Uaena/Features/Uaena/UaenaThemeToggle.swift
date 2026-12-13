import SwiftUI

/// Uaena 液态玻璃深浅色开关（机主 2026-12-14 指定效果，原生实现）：
/// 胶囊玻璃轨道内滑块滑动时月亮→日食光环→太阳形变，轨道背景丝绸
/// 波纹在黑金与米白之间一起过渡。点按或拖动切换深/浅色；「跟随系统」
/// 为旁置小钮，选中时滑块停在系统当前明暗一侧。
struct UaenaThemeToggle: View {
    @Binding var appearance: AppAppearance
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragProgress: Double?

    /// 0 = 深色（月亮，左），1 = 浅色（太阳，右）。
    private var targetProgress: Double {
        switch appearance {
        case .dark: return 0
        case .light: return 1
        case .auto: return systemScheme == .dark ? 0 : 1
        }
    }
    private var progress: Double { dragProgress ?? targetProgress }

    private var animation: Animation {
        if reduceMotion { return .easeOut(duration: 0.15) }
        if ThermalGovernor.shared.level >= 2 {
            return .spring(response: 0.35, dampingFraction: 0.9)
        }
        return .spring(response: 0.62, dampingFraction: 0.82)
    }

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                Text("主题")
                Text(appearance.displayName)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            capsule
            Button {
                withAnimation(animation) { appearance = .auto }
            } label: {
                Text("跟随系统")
                    .font(Theme.Typography.caption.weight(appearance == .auto ? .semibold : .regular))
                    .foregroundStyle(appearance == .auto ? Theme.accent : .secondary)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Capsule().fill(Color.primary.opacity(appearance == .auto ? 0.10 : 0.05)))
            }
            .buttonStyle(.plain)
        }
        .animation(animation, value: targetProgress)
    }

    private var capsule: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let knob = h - 8
            let x = 4 + (w - knob - 8) * CGFloat(progress)
            ZStack(alignment: .leading) {
                track(width: w, height: h)
                knobView(size: knob)
                    .offset(x: x)
            }
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let p = (value.location.x - knob / 2) / max(1, w - knob)
                        dragProgress = min(1, max(0, p))
                    }
                    .onEnded { value in
                        let p = dragProgress ?? targetProgress
                        dragProgress = nil
                        // A plain tap toggles; a drag settles to the nearer side.
                        let moved = abs(value.translation.width) > 6
                        withAnimation(animation) {
                            appearance = moved
                                ? (p >= 0.5 ? .light : .dark)
                                : (targetProgress >= 0.5 ? .dark : .light)
                        }
                    }
            )
        }
        .frame(width: 118, height: 52)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("主题深浅色开关")
        .accessibilityValue(appearance.displayName)
        .accessibilityAddTraits(.isButton)
    }

    /// Silk-ripple track: black-gold in dark, cream in light, waves slide
    /// with the knob so background and slider transition together.
    private func track(width w: CGFloat, height h: CGFloat) -> some View {
        let t = progress
        let darkA = Color(red: 0.05, green: 0.04, blue: 0.03)
        let darkB = Color(red: 0.45, green: 0.32, blue: 0.10)
        let lightA = Color(red: 0.98, green: 0.95, blue: 0.89)
        let lightB = Color(red: 0.92, green: 0.82, blue: 0.62)
        return ZStack {
            Capsule().fill(LinearGradient(
                colors: [mix(darkA, lightA, t), mix(darkB, lightB, t)],
                startPoint: .leading, endPoint: .trailing))
            Canvas { context, size in
                for i in 0..<3 {
                    var path = Path()
                    let baseY = size.height * (0.30 + 0.20 * Double(i))
                    let amp = size.height * 0.10
                    let phase = t * Double.pi * 2 + Double(i) * 1.3
                    path.move(to: CGPoint(x: 0, y: baseY))
                    for step in 0...40 {
                        let px = size.width * Double(step) / 40
                        let py = baseY + sin(px / size.width * Double.pi * 2.4 + phase) * amp
                        path.addLine(to: CGPoint(x: px, y: py))
                    }
                    context.stroke(path, with: .color(.white.opacity(0.16 - 0.04 * Double(i))),
                                   style: StrokeStyle(lineWidth: 7, lineCap: .round))
                }
            }
            .clipShape(Capsule())
            Capsule().strokeBorder(Color.white.opacity(0.35), lineWidth: 1)
            // Glass sheen.
            Capsule().fill(LinearGradient(
                colors: [.white.opacity(0.28), .white.opacity(0.02)],
                startPoint: .top, endPoint: .center))
        }
        .frame(width: w, height: h)
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
    }

    /// Moon (crescent) → eclipse ring → sun (disc + rays), driven by progress.
    private func knobView(size: CGFloat) -> some View {
        let t = progress
        let eclipse = 1 - abs(t - 0.5) * 2          // peaks mid-slide
        let sunAmount = max(0, (t - 0.45) / 0.55)
        let moonAmount = max(0, (0.55 - t) / 0.55)
        return ZStack {
            Circle()
                .fill(LinearGradient(
                    colors: [mix(Color(red: 0.16, green: 0.15, blue: 0.20),
                                 Color(red: 1.0, green: 0.85, blue: 0.45), t),
                             mix(Color(red: 0.05, green: 0.05, blue: 0.08),
                                 Color(red: 0.98, green: 0.62, blue: 0.18), t)],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
            // Eclipse corona: glowing ring strongest halfway.
            Circle()
                .stroke(Color(red: 1.0, green: 0.80, blue: 0.40).opacity(eclipse * 0.95),
                        lineWidth: 2.5)
                .frame(width: size * 0.52, height: size * 0.52)
                .shadow(color: Color(red: 1.0, green: 0.75, blue: 0.30).opacity(eclipse),
                        radius: 6)
            // Crescent moon: bright disc masked by an offset disc.
            ZStack {
                Circle().fill(Color(red: 0.96, green: 0.93, blue: 0.82))
                    .frame(width: size * 0.46, height: size * 0.46)
                Circle().fill(Color(red: 0.10, green: 0.10, blue: 0.14))
                    .frame(width: size * 0.42, height: size * 0.42)
                    .offset(x: size * 0.13)
            }
            .opacity(moonAmount)
            .scaleEffect(0.7 + 0.3 * moonAmount)
            // Sun disc + rays grow in on the light side.
            ZStack {
                ForEach(0..<8, id: \.self) { i in
                    Capsule()
                        .fill(Color(red: 1.0, green: 0.72, blue: 0.25))
                        .frame(width: 2.5, height: size * 0.13)
                        .offset(y: -size * 0.34)
                        .rotationEffect(.degrees(Double(i) * 45))
                }
                Circle().fill(Color(red: 1.0, green: 0.80, blue: 0.35))
                    .frame(width: size * 0.40, height: size * 0.40)
            }
            .opacity(sunAmount)
            .scaleEffect(0.6 + 0.4 * sunAmount)
            .rotationEffect(.degrees(t * 40))
            Circle().strokeBorder(Color.white.opacity(0.45), lineWidth: 1)
        }
        .frame(width: size, height: size)
        .shadow(color: .black.opacity(0.25), radius: 5, y: 2)
    }

    private func mix(_ a: Color, _ b: Color, _ t: Double) -> Color {
        #if os(iOS)
        let ca = UIColor(a), cb = UIColor(b)
        #else
        let ca = NSColor(a), cb = NSColor(b)
        #endif
        var ar: CGFloat = 0, ag: CGFloat = 0, ab: CGFloat = 0, aa: CGFloat = 0
        var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
        #if os(iOS)
        ca.getRed(&ar, green: &ag, blue: &ab, alpha: &aa)
        cb.getRed(&br, green: &bg, blue: &bb, alpha: &ba)
        #else
        ca.usingColorSpace(.sRGB)?.getRed(&ar, green: &ag, blue: &ab, alpha: &aa)
        cb.usingColorSpace(.sRGB)?.getRed(&br, green: &bg, blue: &bb, alpha: &ba)
        #endif
        return Color(red: ar + (br - ar) * t,
                     green: ag + (bg - ag) * t,
                     blue: ab + (bb - ab) * t,
                     opacity: aa + (ba - aa) * t)
    }
}
