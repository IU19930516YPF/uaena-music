import SwiftUI

/// The 音乐库 glyph: a rounded square with a beamed double note cut out of
/// it, under two stacked layers. No SF Symbol matches this on every supported
/// OS, so it is drawn here and tinted with the current foreground style like
/// a template symbol. Geometry is in units of the square's width.
struct LibraryStackIcon: View {
    var body: some View {
        // Shown as a template image, like an SF Symbol: on glass surfaces a
        // drawn shape gets vibrancy and turns gray, while template images
        // take the foreground style exactly like the neighbouring symbols.
        Image(decorative: Self.templateImage, scale: Self.renderScale)
            .renderingMode(.template)
            .resizable()
            .interpolation(.high)
            .antialiased(true)
            .aspectRatio(1, contentMode: .fit)
            .accessibilityHidden(true)
    }

    private static let renderSize: CGFloat = 64
    private static let renderScale: CGFloat = 3

    /// The glyph rasterized once in black; tinted at display time.
    @MainActor static let templateImage: CGImage = {
        let renderer = ImageRenderer(content: GlyphShape().fill(Color.black)
            .frame(width: renderSize, height: renderSize))
        renderer.scale = renderScale
        if let image = renderer.cgImage { return image }
        let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return context.makeImage()!
    }()

    /// Glyph height in square widths; the glyph is centered in its frame.
    private static let height: CGFloat = 1.33
    /// Top of the square below the two layers.
    private static let squareTop: CGFloat = 0.33

    /// Maps unit coordinates (square width = 1, glyph top = 0) into `rect`.
    private struct Grid {
        let unit: CGFloat
        let origin: CGPoint
        init(_ rect: CGRect) {
            unit = min(rect.width, rect.height / LibraryStackIcon.height)
            origin = CGPoint(x: rect.midX - unit / 2,
                             y: rect.midY - unit * LibraryStackIcon.height / 2)
        }
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: origin.x + x * unit, y: origin.y + y * unit)
        }
        func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
            CGRect(origin: point(x, y), size: CGSize(width: w * unit, height: h * unit))
        }
    }

    private struct GlyphShape: Shape {
        func path(in rect: CGRect) -> Path {
            let stack = StackShape().path(in: rect).cgPath
            let note = NoteShape().path(in: rect).cgPath
            return Path(stack.subtracting(note))
        }
    }

    private struct StackShape: Shape {
        func path(in rect: CGRect) -> Path {
            let g = Grid(rect)
            var path = Path()
            let layer: CGFloat = 0.076
            for (y, width) in [(CGFloat(0), CGFloat(0.53)), (0.153, 0.76)] {
                path.addRoundedRect(in: g.rect((1 - width) / 2, y, width, layer),
                                    cornerSize: CGSize(width: layer / 2 * g.unit, height: layer / 2 * g.unit))
            }
            path.addRoundedRect(in: g.rect(0, squareTop, 1, 1),
                                cornerSize: CGSize(width: 0.19 * g.unit, height: 0.19 * g.unit),
                                style: .continuous)
            return path
        }
    }

    /// Two notes joined by a beam that rises to the right.
    private struct NoteShape: Shape {
        func path(in rect: CGRect) -> Path {
            let g = Grid(rect)
            let top = squareTop
            var path = Path()
            // Beam.
            path.move(to: g.point(0.356, top + 0.262))
            path.addLine(to: g.point(0.729, top + 0.186))
            path.addLine(to: g.point(0.729, top + 0.320))
            path.addLine(to: g.point(0.356, top + 0.392))
            path.closeSubpath()
            // Stems.
            path.addRect(g.rect(0.356, top + 0.30, 0.062, 0.40))
            path.addRect(g.rect(0.669, top + 0.22, 0.060, 0.44))
            // Heads, tilted like engraved note heads.
            for (x, y) in [(CGFloat(0.312), CGFloat(0.700)), (0.626, 0.660)] {
                let head = Path(ellipseIn: CGRect(x: -0.112, y: -0.080, width: 0.224, height: 0.160))
                let transform = CGAffineTransform(translationX: g.point(x, top + y).x, y: g.point(x, top + y).y)
                    .rotated(by: -.pi / 7)
                    .scaledBy(x: g.unit, y: g.unit)
                path.addPath(head, transform: transform)
            }
            return path
        }
    }
}

/// Navigation symbols shared by the tab bars and the sidebar.
enum NavigationSymbol {
    /// Marker name for the custom 音乐库 glyph; `NavigationIcon` draws it.
    static let library = "uaena.library.stack"
    /// Marker name for the custom 相声折扇 glyph; `NavigationIcon` draws it.
    static let xiangsheng = "uaena.xiangsheng.fan"
    /// 我的下载, filled like the other sidebar symbols.
    static let downloads = "arrow.down.circle.fill"
}

/// A navigation icon by name: SF Symbols, plus the custom 音乐库 glyph.
struct NavigationIcon: View {
    let name: String

    var body: some View {
        if name == NavigationSymbol.library {
            LibraryStackIcon()
        } else if name == NavigationSymbol.xiangsheng {
            XiangshengFanIcon()
        } else {
            Image(systemName: name).resizable().scaledToFit()
        }
    }
}

#if os(iOS)
extension LibraryStackIcon {
    /// Template bitmap for system tab bars, which only accept images.
    @MainActor static let tabBarImage: UIImage = {
        let renderer = ImageRenderer(content: GlyphShape().fill(Color.black).frame(width: 27, height: 27))
        renderer.scale = 3
        return (renderer.uiImage ?? UIImage()).withRenderingMode(.alwaysTemplate)
    }()
}
#endif

/// 相声折扇图标（自绘线条，替代话筒）：半圆扇面+放射扇骨+扇柄圆点，
/// 与底栏其他线条图标同风格；选中态由外层 tint 成红色。
struct XiangshengFanIcon: View {
    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            // Thin strokes and few ribs: at tab-bar size thick dense ribs
            // merge into a solid semicircle (owner screenshot 2026-12-14).
            let lw = max(1.6, w * 0.072)
            let style = StrokeStyle(lineWidth: lw, lineCap: .round, lineJoin: .round)
            let pivot = CGPoint(x: w * 0.5, y: h * 0.96)
            let radius = min(w * 0.50, h * 0.94)
            // 扇面外弧（上半圆）
            var arc = Path()
            arc.addArc(center: pivot, radius: radius,
                       startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
            context.stroke(arc, with: .foreground, style: style)
            // 内弧：扇面折痕，线条感不填充
            var inner = Path()
            inner.addArc(center: pivot, radius: radius * 0.64,
                         startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
            context.stroke(inner, with: .foreground,
                           style: StrokeStyle(lineWidth: lw * 0.8, lineCap: .round))
            // 放射扇骨：5 根，间距宽、根根可辨
            for i in 0...4 {
                let angle = Double.pi * (1.0 - Double(i) / 4.0)
                let end = CGPoint(x: pivot.x + radius * cos(angle),
                                  y: pivot.y - radius * sin(angle))
                var rib = Path()
                rib.move(to: pivot)
                rib.addLine(to: end)
                context.stroke(rib, with: .foreground,
                               style: StrokeStyle(lineWidth: lw * 0.85, lineCap: .round))
            }
            // 扇柄圆点（小）
            let dot = radius * 0.16
            context.fill(Path(ellipseIn: CGRect(x: pivot.x - dot / 2, y: pivot.y - dot / 2,
                                                width: dot, height: dot)),
                         with: .foreground)
        }
        .accessibilityHidden(true)
    }
}

#if os(iOS)
extension XiangshengFanIcon {
    /// Template bitmap for system tab bars, which only accept images.
    @MainActor static let tabBarImage: UIImage = {
        let renderer = ImageRenderer(
            content: XiangshengFanIcon().foregroundStyle(Color.black)
                .frame(width: 34, height: 34))
        renderer.scale = 3
        return (renderer.uiImage ?? UIImage()).withRenderingMode(.alwaysTemplate)
    }()
}
#endif
