import SwiftUI
#if os(iOS)
import PhotosUI
import UIKit
#endif

/// Uaena Music 开屏：黑底金色 UAENA 大字浮现（主主题），或深红底白应援棒
/// （备选主题），右下跳过，短暂展示后自动进首页；支持自定义开屏图。
/// 开屏只是覆盖层，首页在底下并行加载，不阻塞启动。
enum UaenaSplashTheme: String, CaseIterable {
    case goldOnBlack
    case redStick
    case both
    case random
    var title: String {
        switch self {
        case .goldOnBlack: return "黑金 UAENA"
        case .redStick: return "深红应援棒"
        case .both: return "一起"
        case .random: return "随机"
        }
    }
}

enum UaenaSplashStore {
    static var theme: UaenaSplashTheme {
        get { UaenaSplashTheme(rawValue: UserDefaults.standard.string(forKey: "uaena.splash.theme") ?? "") ?? .goldOnBlack }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "uaena.splash.theme") }
    }
    /// 「一起」的顺序：true=先深红后黑金（默认，黑金在后面），false=先黑金后深红。
    static var bothRedFirst: Bool {
        get { UserDefaults.standard.object(forKey: "uaena.splash.bothRedFirst") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "uaena.splash.bothRedFirst") }
    }
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "uaena.splash.enabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "uaena.splash.enabled") }
    }
    static var customImageURL: URL? {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        guard let url = dir?.appendingPathComponent("UaenaSplash/custom-splash.jpg"),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }
    static func saveCustomImage(_ data: Data) {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let folder = dir.appendingPathComponent("UaenaSplash", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: folder.appendingPathComponent("custom-splash.jpg"), options: .atomic)
    }
    static func clearCustomImage() {
        if let url = customImageURL { try? FileManager.default.removeItem(at: url) }
    }
}

struct UaenaSplashOverlay: ViewModifier {
    @State private var showing = UaenaSplashStore.enabled
    func body(content: Content) -> some View {
        content.overlay {
            if showing {
                UaenaSplashView { withAnimation(.easeOut(duration: 0.35)) { showing = false } }
                    .transition(.opacity)
                    .zIndex(999)
            }
        }
    }
}

struct UaenaSplashView: View {
    let onFinish: () -> Void
    @State private var appeared = false
    @State private var customImage: Image?
    /// 本次启动实际显示的主题：随机在出现时抽定，两个一起先黑金后深红。
    @State private var stage: UaenaSplashTheme = .goldOnBlack

    var body: some View {
        ZStack {
            if let customImage {
                customImage.resizable().scaledToFill().ignoresSafeArea()
            } else if stage == .redStick {
                Color(red: 0.45, green: 0.02, blue: 0.05).ignoresSafeArea()
                VStack(spacing: 28) {
                    Image("UaenaLogo").resizable().scaledToFit()
                        .frame(width: 150, height: 150)
                        .clipShape(RoundedRectangle(cornerRadius: 34))
                        .opacity(appeared ? 1 : 0)
                        .scaleEffect(appeared ? 1 : 0.92)
                    Text("Uaena Music · 只为知恩")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                }
            } else {
                Color.black.ignoresSafeArea()
                VStack(spacing: 6) {
                    goldText
                    goldText
                        .scaleEffect(x: 1, y: -1)
                        .opacity(0.28)
                        .mask(LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom))
                        .frame(height: 44)
                        .clipped()
                }
                .opacity(appeared ? 1 : 0.15)
                .blur(radius: appeared ? 0 : 6)
                VStack {
                    Spacer()
                    HStack {
                        Text("Uaena Music · 自定义启动图")
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.55))
                        Spacer()
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 36)
                }
            }
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    Button("跳过") { onFinish() }
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16).padding(.vertical, 8)
                        .background(.white.opacity(0.18), in: Capsule())
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 30)
            }
        }
        .onAppear {
            loadCustomImage()
            let theme = UaenaSplashStore.theme
            stage = theme == .random
                ? (Bool.random() ? .goldOnBlack : .redStick)
                : theme == .both
                    ? (UaenaSplashStore.bothRedFirst ? .redStick : .goldOnBlack)
                    : (theme == .redStick ? .redStick : .goldOnBlack)
            withAnimation(.easeOut(duration: 1.1)) { appeared = true }
            if theme == .both, customImage == nil {
                // 一起：默认先深红后黑金（顺序可在开屏设置调整），各约 1.4 秒，可跳过。
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                    withAnimation(.easeInOut(duration: 0.35)) {
                        stage = UaenaSplashStore.bothRedFirst ? .goldOnBlack : .redStick
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) { onFinish() }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { onFinish() }
            }
        }
    }

    private var goldText: some View {
        Text("UAENA")
            .font(.system(size: 64, weight: .bold, design: .serif))
            .kerning(6)
            .foregroundStyle(LinearGradient(
                colors: [Color(red: 0.98, green: 0.87, blue: 0.55),
                         Color(red: 0.83, green: 0.64, blue: 0.25),
                         Color(red: 0.55, green: 0.40, blue: 0.12)],
                startPoint: .top, endPoint: .bottom))
    }

    private func loadCustomImage() {
        guard let url = UaenaSplashStore.customImageURL,
              let data = try? Data(contentsOf: url) else { return }
        #if os(iOS)
        if let ui = UIImage(data: data) { customImage = Image(uiImage: ui) }
        #elseif os(macOS)
        if let ns = NSImage(data: data) { customImage = Image(nsImage: ns) }
        #endif
    }
}

struct UaenaSplashSettingsView: View {
    @State private var theme = UaenaSplashStore.theme
    @State private var enabled = UaenaSplashStore.enabled
    @State private var bothRedFirst = UaenaSplashStore.bothRedFirst
    @State private var hasCustom = UaenaSplashStore.customImageURL != nil
    #if os(iOS)
    @State private var pickerItem: PhotosPickerItem?
    #endif

    var body: some View {
        Form {
            Section("开屏") {
                Toggle("显示开屏", isOn: $enabled)
                    .onChange(of: enabled) { UaenaSplashStore.enabled = $0 }
                Picker("开屏主题", selection: $theme) {
                    ForEach(UaenaSplashTheme.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .onChange(of: theme) { UaenaSplashStore.theme = $0 }
                if theme == .both {
                    Picker("一起的顺序", selection: $bothRedFirst) {
                        Text("先深红，后黑金").tag(true)
                        Text("先黑金，后深红").tag(false)
                    }
                    .onChange(of: bothRedFirst) { UaenaSplashStore.bothRedFirst = $0 }
                }
            }
            Section("自定义启动图") {
                #if os(iOS)
                PhotosPicker(selection: $pickerItem, matching: .images) {
                    Label(hasCustom ? "更换自定义启动图" : "选择自定义启动图", systemImage: "photo")
                }
                .onChange(of: pickerItem) { item in
                    Task {
                        if let data = try? await item?.loadTransferable(type: Data.self) {
                            UaenaSplashStore.saveCustomImage(data)
                            hasCustom = UaenaSplashStore.customImageURL != nil
                        }
                        pickerItem = nil
                    }
                }
                #endif
                if hasCustom {
                    Button("移除自定义启动图", role: .destructive) {
                        UaenaSplashStore.clearCustomImage()
                        hasCustom = false
                    }
                }
                Text("自定义启动图会全屏显示，右下角仍可跳过。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .scrollContentBackground(.hidden)
        .background { UaenaBackgroundLayer() }
        .navigationTitle("开屏设置")
    }
}
