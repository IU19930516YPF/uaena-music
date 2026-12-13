import Combine
import CoreImage
import Foundation
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

extension Notification.Name {
    /// 背景图或参数变化时发出，object 为变化的页面 key（String）。
    /// SwiftUI 侧直接观察 `UaenaBackgroundStore.shared` 即可，
    /// 此通知供 UIKit/AppKit 宿主刷新背板用。
    static let uaenaBackgroundChanged = Notification.Name("uaena.customBackgroundChanged")
}

/// 一页（或全局）的背景四项参数，全部 0...1，持久化在 UserDefaults，
/// 重启保留。未定制的页面不存参数，跟随全局。
struct UaenaBackgroundParams: Equatable {
    /// 背景图不透明度。
    var opacity: Double
    /// 背景模糊强度（图层模糊半径与材质遮罩的合成强度）。
    var blur: Double
    /// 背景暗化/压白强度，保文字对比度。
    var dim: Double
    /// 玻璃透明度，默认 0.98（98% 高透明，机主 2026-12-14 反馈再提高），滑杆步进 2%。
    var glassTransparency: Double

    static let `default` = UaenaBackgroundParams(
        opacity: 0.85, blur: 0.35, dim: 0.18, glassTransparency: 0.98)

    /// 刚选完图时的推荐值：图基本原样、轻模糊、轻暗化。
    static func picked(glassTransparency: Double) -> UaenaBackgroundParams {
        UaenaBackgroundParams(opacity: 0.90, blur: 0.38, dim: 0.24,
                              glassTransparency: glassTransparency)
    }

    var clamped: UaenaBackgroundParams {
        UaenaBackgroundParams(
            opacity: min(max(opacity, 0), 1),
            blur: min(max(blur, 0), 1),
            dim: min(max(dim, 0), 1),
            glassTransparency: min(max(glassTransparency, 0), 1))
    }

    fileprivate var dictionary: [String: Double] {
        ["opacity": opacity, "blur": blur, "dim": dim, "glass": glassTransparency]
    }

    fileprivate init(dictionary: [String: Double], fallback: UaenaBackgroundParams) {
        opacity = dictionary["opacity"] ?? fallback.opacity
        blur = dictionary["blur"] ?? fallback.blur
        dim = dictionary["dim"] ?? fallback.dim
        glassTransparency = dictionary["glass"] ?? fallback.glassTransparency
        self = clamped
    }

    init(opacity: Double, blur: Double, dim: Double, glassTransparency: Double) {
        self.opacity = opacity
        self.blur = blur
        self.dim = dim
        self.glassTransparency = glassTransparency
    }
}

/// 自定义背景存储：全局图 + 逐页图存 Application Support，
/// 参数存 UserDefaults。图片只存本机，不上报。
///
/// 页面以字符串 key 区分，`"global"` 为全局；各页传自己的稳定 key
/// （如 `"home"`、`"library"`、`"player"`）。逐页未定制时跟随全局：
/// 图取逐页图 ?? 全局图，参数取逐页参数 ?? 全局参数。
@MainActor
final class UaenaBackgroundStore: ObservableObject {
    static let shared = UaenaBackgroundStore()
    static let globalKey = "global"

    /// 每次图/参数变化自增，驱动背景层与玻璃表面实时刷新。
    @Published private(set) var revision = 0
    /// 全局背景是否启用（有全局图且未被恢复默认关掉）。
    @Published private(set) var globalEnabled: Bool

    private let defaults: UserDefaults
    private var paramsByKey: [String: UaenaBackgroundParams] = [:]
    private var imageCache: [String: PlatformImage] = [:]
    /// Pre-blurred backdrop variants, keyed "key|blurBucket". The backdrop
    /// used to blur + material-blend full-screen on every frame of every
    /// scroll (2026-12-14 owner heat/scroll-lag report: CPU 126%, 2.75W);
    /// now the blur is baked once at reduced resolution and scrolling only
    /// composites a static image.
    private var blurredCache: [String: PlatformImage] = [:]
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private static let paramsPrefix = "uaena.bgParams."
    private static let enabledKey = "uaena.bgEnabled"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        globalEnabled = defaults.bool(forKey: Self.enabledKey)
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix(Self.paramsPrefix) {
            let pageKey = String(key.dropFirst(Self.paramsPrefix.count))
            if let dict = defaults.dictionary(forKey: key) as? [String: Double] {
                paramsByKey[pageKey] = UaenaBackgroundParams(
                    dictionary: dict, fallback: .default)
            }
        }
        // 0.6.13: owner asked for visibly higher transparency by default,
        // not via the slider. One-time bump of stored values at or below
        // the old 96% default to 98%; later slider choices are kept.
        if !defaults.bool(forKey: "uaena.glassTransparencyBump.v2") {
            defaults.set(true, forKey: "uaena.glassTransparencyBump.v2")
            for (pageKey, params) in paramsByKey where params.glassTransparency <= 0.96 {
                var bumped = params
                bumped.glassTransparency = 0.98
                paramsByKey[pageKey] = bumped
                defaults.set(bumped.dictionary, forKey: Self.paramsPrefix + pageKey)
            }
        }
    }

    // MARK: - 路径

    /// Application Support/UaenaBackground/custom-background-<key>.jpg
    static func fileURL(for key: String = globalKey) -> URL {
        let safe = key.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
            .appendingPathComponent("UaenaBackground", isDirectory: true)
        try? FileManager.default.createDirectory(at: base,
                                                 withIntermediateDirectories: true)
        return base.appendingPathComponent(
            "custom-background-\(safe.isEmpty ? globalKey : safe).jpg")
    }

    func hasImage(for key: String) -> Bool {
        FileManager.default.fileExists(atPath: Self.fileURL(for: key).path)
    }

    var hasGlobalImage: Bool { hasImage(for: Self.globalKey) }

    // MARK: - 参数

    /// 本页自己的参数；未定制返回 nil（跟随全局）。
    func ownParams(for key: String) -> UaenaBackgroundParams? {
        paramsByKey[key]
    }

    var globalParams: UaenaBackgroundParams {
        paramsByKey[Self.globalKey] ?? .default
    }

    /// 本页生效参数：逐页参数 ?? 全局参数 ?? 默认值。
    func resolvedParams(for key: String) -> UaenaBackgroundParams {
        paramsByKey[key] ?? globalParams
    }

    func isCustomized(_ key: String) -> Bool {
        key != Self.globalKey && (paramsByKey[key] != nil || hasImage(for: key))
    }

    /// 写本页参数并持久化（key 为 global 时即写全局参数）。
    func setParams(_ params: UaenaBackgroundParams?, for key: String) {
        if let params {
            let value = params.clamped
            paramsByKey[key] = value
            defaults.set(value.dictionary, forKey: Self.paramsPrefix + key)
        } else {
            paramsByKey.removeValue(forKey: key)
            defaults.removeObject(forKey: Self.paramsPrefix + key)
        }
        notify(key)
    }

    // MARK: - 图片

    /// 本页生效图片：逐页图 ?? 全局图；全局未启用且本页无自有图时为 nil。
    /// 本页有自有图或自有参数时，即使全局关闭也显示（逐页定制独立生效）。
    func resolvedImage(for key: String) -> PlatformImage? {
        if hasImage(for: key), key != Self.globalKey {
            return loadImage(for: key)
        }
        let ownCustomized = paramsByKey[key] != nil
        guard globalEnabled || ownCustomized, hasGlobalImage else { return nil }
        return loadImage(for: Self.globalKey)
    }

    /// Backdrop image with blur + desaturation baked in, cached per blur
    /// bucket (0.05 steps). Falls back to the raw image if CI fails.
    func resolvedBlurredImage(for key: String, blur: Double) -> PlatformImage? {
        guard let raw = resolvedImage(for: key) else { return nil }
        let bucket = Int((min(max(blur, 0), 1) * 20).rounded())
        let cacheKey = "\(key)|\(bucket)"
        if let cached = blurredCache[cacheKey] { return cached }
        guard let baked = Self.bakeBackdrop(raw, blur: Double(bucket) / 20) else { return raw }
        if blurredCache.count > 12 { blurredCache.removeAll() }
        blurredCache[cacheKey] = baked
        return baked
    }

    private static func bakeBackdrop(_ image: PlatformImage, blur: Double) -> PlatformImage? {
        #if os(iOS)
        guard let cg = image.cgImage else { return nil }
        #else
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        #endif
        // Backdrop detail is blurred away anyway; bake at <=720px long side
        // so the GPU only ever samples a small texture.
        let longSide = CGFloat(max(cg.width, cg.height))
        let scale = min(1, 720 / longSide)
        var ci = CIImage(cgImage: cg)
        if scale < 1 {
            ci = ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        if let controls = CIFilter(name: "CIColorControls") {
            controls.setValue(ci, forKey: kCIInputImageKey)
            controls.setValue(0.82, forKey: kCIInputSaturationKey)
            ci = controls.outputImage ?? ci
        }
        if blur > 0.01, let gaussian = CIFilter(name: "CIGaussianBlur") {
            // Clamp edges so the blur does not fade to transparent borders.
            let clamped = ci.clampedToExtent()
            gaussian.setValue(clamped, forKey: kCIInputImageKey)
            gaussian.setValue(blur * 18, forKey: kCIInputRadiusKey)
            if let out = gaussian.outputImage {
                ci = out.cropped(to: ci.extent)
            }
        }
        guard let outCG = ciContext.createCGImage(ci, from: ci.extent) else { return nil }
        #if os(iOS)
        return UIImage(cgImage: outCG)
        #else
        return NSImage(cgImage: outCG, size: NSSize(width: outCG.width, height: outCG.height))
        #endif
    }

    private func loadImage(for key: String) -> PlatformImage? {
        if let cached = imageCache[key] { return cached }
        let image = PlatformImage(contentsOfFile: Self.fileURL(for: key).path)
        if let image { imageCache[key] = image }
        return image
    }

    /// 保存选图：压缩到最长边 1600、JPEG 0.85，避免原图占空间/解码卡顿。
    /// 同时写入选图推荐参数（保留当前玻璃透明度），并同步返回该参数，
    /// 调用方须用它刷新面板状态，避免随后「一键用到全局」用旧值覆盖。
    @discardableResult
    func saveImage(data: Data, for key: String) -> UaenaBackgroundParams? {
        guard let image = PlatformImage(data: data),
              let jpeg = Self.jpegData(from: image) else { return nil }
        do {
            try jpeg.write(to: Self.fileURL(for: key), options: .atomic)
        } catch {
            return nil
        }
        imageCache.removeValue(forKey: key)
        blurredCache = blurredCache.filter { !$0.key.hasPrefix("\(key)|") }
        if key == Self.globalKey { setGlobalEnabled(true) }
        let picked = UaenaBackgroundParams.picked(
            glassTransparency: resolvedParams(for: key).glassTransparency)
        setParams(picked, for: key)
        return picked
    }

    func removeImage(for key: String) {
        try? FileManager.default.removeItem(at: Self.fileURL(for: key))
        imageCache.removeValue(forKey: key)
        blurredCache = blurredCache.filter { !$0.key.hasPrefix("\(key)|") }
        notify(key)
    }

    private static func jpegData(from image: PlatformImage) -> Data? {
        let maxSide: CGFloat = 1600
        #if os(iOS)
        let scale = min(1, maxSide / max(image.size.width, image.size.height))
        let size = CGSize(width: image.size.width * scale,
                          height: image.size.height * scale)
        let resized = UIGraphicsImageRenderer(size: size).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        return resized.jpegData(compressionQuality: 0.85)
        #else
        let pixelSize = image.representations.first.map {
            CGSize(width: $0.pixelsWide, height: $0.pixelsHigh)
        } ?? image.size
        let scale = min(1, maxSide / max(pixelSize.width, pixelSize.height))
        let size = NSSize(width: pixelSize.width * scale,
                          height: pixelSize.height * scale)
        let resized = NSImage(size: size)
        resized.lockFocus()
        image.draw(in: NSRect(origin: .zero, size: size))
        resized.unlockFocus()
        guard let tiff = resized.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .jpeg,
                                  properties: [.compressionFactor: 0.85])
        #endif
    }

    // MARK: - 一键用到全局 / 恢复默认

    /// 一键用到全局：本页参数设为全局默认，并清除所有逐页定制差异，
    /// 全 App 页面实时跟随全局。
    ///
    /// 已修逻辑：本页有自己的图才替换全局图；本页没选图、只是跟随
    /// 全局时绝不动全局图、只推送参数——旧写法先删全局图再拷贝，
    /// 没图时点「一键用到全局」反而把全局背景删掉变成恢复默认
    /// （2026-12-13 真机反馈）。
    @discardableResult
    func applyToGlobal(from key: String, params: UaenaBackgroundParams) -> Bool {
        let fm = FileManager.default
        let globalURL = Self.fileURL(for: Self.globalKey)
        if key != Self.globalKey, hasImage(for: key) {
            // 先拷到临时文件再替换，拷贝失败时旧全局图保持完好。
            let tempURL = globalURL.deletingLastPathComponent()
                .appendingPathComponent(".custom-background-global.tmp.jpg")
            try? fm.removeItem(at: tempURL)
            do {
                try fm.copyItem(at: Self.fileURL(for: key), to: tempURL)
                _ = try fm.replaceItemAt(globalURL, withItemAt: tempURL)
            } catch {
                try? fm.removeItem(at: tempURL)
                return false
            }
            imageCache.removeValue(forKey: Self.globalKey)
            blurredCache = blurredCache.filter { !$0.key.hasPrefix("\(Self.globalKey)|") }
        }
        setGlobalEnabled(hasGlobalImage)
        // 全局参数先落盘，再清逐页差异（清差异不能误删刚写的全局参数）。
        paramsByKey[Self.globalKey] = params.clamped
        defaults.set(params.clamped.dictionary,
                     forKey: Self.paramsPrefix + Self.globalKey)
        clearPerPageCustomizations()
        notify(Self.globalKey)
        return true
    }

    private func clearPerPageCustomizations() {
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix(Self.paramsPrefix)
            && key != Self.paramsPrefix + Self.globalKey {
            defaults.removeObject(forKey: key)
        }
        paramsByKey = paramsByKey.filter { $0.key == Self.globalKey }
        let directory = Self.fileURL(for: Self.globalKey).deletingLastPathComponent()
        if let files = try? FileManager.default.contentsOfDirectory(atPath: directory.path) {
            for file in files where file.hasPrefix("custom-background-")
                && file != "custom-background-\(Self.globalKey).jpg" {
                try? FileManager.default.removeItem(
                    at: directory.appendingPathComponent(file))
            }
        }
        imageCache = imageCache.filter { $0.key == Self.globalKey }
        blurredCache = blurredCache.filter { $0.key.hasPrefix("\(Self.globalKey)|") }
    }

    /// 恢复默认（逐页）：只清本页图与参数，改为跟随全局，
    /// 全局背景本身不受影响。
    func resetPage(_ key: String) {
        guard key != Self.globalKey else { resetGlobal(); return }
        removeImage(for: key)
        setParams(nil, for: key)
    }

    /// 恢复默认（全局）：清全局图与全局参数并关闭，全局跟随页
    /// 回到默认渐变；各页单独定制不受影响。
    func resetGlobal() {
        removeImage(for: Self.globalKey)
        setParams(nil, for: Self.globalKey)
        setGlobalEnabled(false)
        notify(Self.globalKey)
    }

    private func setGlobalEnabled(_ enabled: Bool) {
        globalEnabled = enabled
        defaults.set(enabled, forKey: Self.enabledKey)
    }

    private func notify(_ key: String) {
        revision &+= 1
        NotificationCenter.default.post(name: .uaenaBackgroundChanged, object: key)
    }
}
