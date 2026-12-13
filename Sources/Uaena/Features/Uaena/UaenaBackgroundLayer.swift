import SwiftUI

/// 全屏背景层：默认低饱和渐变打底，自定义图（逐页图 ?? 全局图）
/// 叠加其上，图片不透明度/模糊/暗化实时跟随参数。无图或全局关闭时
/// 只剩渐变——浅色清透微蓝灰/丁香柔光，深色低饱和深紫蓝，
/// 绝不纯黑死黑，高透明玻璃透出的就是它。
///
/// 用法：垫在页面内容之下并忽略安全区，如
/// `content.background { UaenaBackgroundLayer(pageKey: "home") }`
/// 或 `ZStack { UaenaBackgroundLayer(pageKey: "home"); content }`，
/// 或直接 `content.uaenaBackground(pageKey: "home")`。
/// 页面内容与滚动视图须透明底，否则实心底会盖住本层。
struct UaenaBackgroundLayer: View {
    /// 本页背景定制 key；未定制跟随全局。全局层传默认 "global"。
    var pageKey: String = UaenaBackgroundStore.globalKey
    /// 全屏垫底时忽略安全区；嵌进预览卡等小区域时传 false。
    var fullScreen: Bool = true

    @ObservedObject private var store = UaenaBackgroundStore.shared
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if fullScreen {
            layer.ignoresSafeArea()
        } else {
            layer
        }
    }

    private var layer: some View {
        // Exact container frame: a scaledToFill photo's ideal size must never
        // widen a ZStack sibling (that made whole pages zoom/overflow
        // horizontally on 相声/音效 pages).
        GeometryReader { proxy in
            layerContent(size: proxy.size)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .clipped()
        }
    }

    private func layerContent(size: CGSize) -> some View {
        let params = store.resolvedParams(for: pageKey)
        return ZStack {
            backdropGradient
            if let image = store.resolvedBlurredImage(for: pageKey, blur: params.blur) {
                // Blur + desaturation are baked into the cached image
                // (UaenaBackgroundStore); a live .blur + full-screen material
                // here re-blended the whole screen every scroll frame and
                // heated the phone (2026-12-14 owner report).
                Image(platformImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .clipped()
                    .opacity(params.opacity)
                // 柔光遮罩随模糊强度叠加，压住图片细节保文字可读。
                // 纯色面代替材质：视觉接近，零 backdrop 采样。
                Rectangle()
                    .fill(colorScheme == .dark ? Color.black : Color.white)
                    .opacity(0.10 + params.blur * 0.22)
                (colorScheme == .dark ? Color.black : Color.white)
                    .opacity(0.07)
                // 暗化滑杆：浅色压白、深色压黑。
                (colorScheme == .dark ? Color.black : Color.white)
                    .opacity(params.dim * 0.88)
            }
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var backdropGradient: some View {
        let dark = colorScheme == .dark
        return ZStack {
            LinearGradient(
                colors: dark
                    ? [Color(red: 0.10, green: 0.11, blue: 0.18),
                       Color(red: 0.08, green: 0.10, blue: 0.16),
                       Color(red: 0.13, green: 0.10, blue: 0.17)]
                    : [Color(red: 0.84, green: 0.88, blue: 0.98),
                       Color(red: 0.93, green: 0.86, blue: 0.96),
                       Color(red: 0.82, green: 0.91, blue: 0.98)],
                startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(
                colors: [dark
                    ? Color(red: 0.45, green: 0.42, blue: 0.72).opacity(0.22)
                    : Color(red: 0.62, green: 0.60, blue: 0.88).opacity(0.16),
                         .clear],
                center: .topTrailing, startRadius: 0, endRadius: 560)
            RadialGradient(
                colors: [dark
                    ? Color(red: 0.72, green: 0.42, blue: 0.52).opacity(0.15)
                    : Color(red: 0.92, green: 0.62, blue: 0.72).opacity(0.12),
                         .clear],
                center: .bottomLeading, startRadius: 0, endRadius: 520)
            RadialGradient(
                colors: [dark
                    ? Color(red: 0.35, green: 0.52, blue: 0.78).opacity(0.20)
                    : Color(red: 0.55, green: 0.72, blue: 0.92).opacity(0.14),
                         .clear],
                center: .bottomTrailing, startRadius: 0, endRadius: 480)
        }
    }
}

// MARK: - 高透明玻璃

/// 高透明液态玻璃表面：极薄材质 + 微 tint 面 + 方向性高光描边。
/// 透明度默认跟随背景参数（全局或指定页，默认 96%），滑杆一动
/// 所有玻璃卡片实时跟随。开启「降低透明度」时退为实心底。
struct UaenaGlassModifier<S: Shape>: ViewModifier {
    let shape: S
    /// 显式透明度 0...1；nil 时跟随参数。
    var transparency: Double?
    /// 取哪一页的玻璃透明度参数；nil 取全局。
    var pageKey: String?

    @ObservedObject private var store = UaenaBackgroundStore.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var resolvedTransparency: Double {
        let value = transparency
            ?? store.resolvedParams(for: pageKey ?? UaenaBackgroundStore.globalKey)
                .glassTransparency
        return min(max(value, 0), 1)
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceTransparency {
            content.background(Platform.windowBackgroundColor, in: shape)
        } else {
            let t = resolvedTransparency
            let dark = colorScheme == .dark
            content
                .background {
                    ZStack {
                        // 材质层：高透明（≥95%，默认 98%）时整层跳过——
                        // 每张卡一次 backdrop 模糊是滚动卡顿/发热主因，
                        // 此时材质只剩个位数强度，肉眼无差。透明度调低
                        // 才逐渐磨砂。
                        if t < 0.95 {
                            shape.fill(.ultraThinMaterial)
                                .opacity(1 - t * 0.92)
                        }
                        // tint 面：给玻璃一点体感，不糊成实心卡。
                        shape.fill((dark ? Color.black : Color.white)
                            .opacity((1 - t) * 0.20 + 0.02))
                        shape.fill(LinearGradient(
                            colors: [.white.opacity(dark ? 0.07 : 0.18),
                                     .white.opacity(0.01),
                                     .black.opacity(dark ? 0.06 : 0.02)],
                            startPoint: .topLeading, endPoint: .bottomTrailing))
                        // 高光描边：透明度再高也留得住玻璃轮廓。
                        shape.stroke(LinearGradient(
                            colors: [.white.opacity(dark ? 0.28 : 0.58),
                                     .white.opacity(dark ? 0.04 : 0.10),
                                     .white.opacity(dark ? 0.14 : 0.30)],
                            startPoint: .topLeading, endPoint: .bottomTrailing),
                            lineWidth: 1)
                    }
                    .clipShape(shape)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
        }
    }
}

extension View {
    /// 把自定义背景层垫到本视图之下（全屏、忽略安全区）。
    func uaenaBackground(pageKey: String = UaenaBackgroundStore.globalKey) -> some View {
        background { UaenaBackgroundLayer(pageKey: pageKey) }
    }

    /// 高透明玻璃卡面（圆角矩形）。透明度默认跟随全局参数（96%），
    /// 传 pageKey 跟随该页参数，传 transparency 显式指定。
    func uaenaGlass(cornerRadius: CGFloat = 20,
                    transparency: Double? = nil,
                    pageKey: String? = nil) -> some View {
        modifier(UaenaGlassModifier(
            shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
            transparency: transparency, pageKey: pageKey))
    }

    /// 高透明玻璃卡面（任意形状，如 Capsule / Circle）。
    func uaenaGlass<S: Shape>(in shape: S,
                              transparency: Double? = nil,
                              pageKey: String? = nil) -> some View {
        modifier(UaenaGlassModifier(shape: shape,
                                   transparency: transparency, pageKey: pageKey))
    }
}
