import SwiftUI
#if os(iOS)
import PhotosUI
import UIKit
#endif

/// Uaena Music 开屏（网易云节奏）：亮红底白 Logo 约 1.4 秒 → 纯黑底金色
/// UAENA 大字+光扫+倒影约 3 秒，左下小字、右下纯文字跳过；支持自定义开屏图。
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
        content
        .task {
            // 冷启动防白屏兜底：开屏最多 5 秒强制消失，
            // 动画/定时器任何异常都不能把首页一直盖住（iPad 白屏）。
            try? await Task.sleep(for: .seconds(5))
            if showing { showing = false }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.didBecomeActiveNotification)) { _ in
            // 回前台绝不许开屏层还盖着（黑屏元凶之一）：直接撤掉。
            if showing { showing = false }
        }
        .overlay {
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
    /// 本次启动实际显示的主题：随机在出现时抽定，一起默认先亮红后黑金。
    @State private var stage: UaenaSplashTheme = .goldOnBlack
    /// 黑金光扫进度 0→1（斜扫过字母，倒影同步）。
    @State private var sweep: CGFloat = 0
    /// 倒影呼吸明暗。
    @State private var reflectionGlow = false
    @State private var finished = false

    var body: some View {
        ZStack {
            if let customImage {
                customImage.resizable().scaledToFill().ignoresSafeArea()
                bottomBar(left: "Uaena Music · 只为知恩", light: true)
            } else if stage == .redStick {
                // 亮红段（网易云式）：亮红底、中间只放白色 Logo 本身、无图标框。
                Color(red: 0.902, green: 0, blue: 0.149).ignoresSafeArea()
                Image("UaenaLogoWhite").resizable().scaledToFit()
                    .frame(width: 168, height: 168)
                    .shadow(color: .white.opacity(appeared ? 0.35 : 0), radius: appeared ? 26 : 4)
                    .opacity(appeared ? 1 : 0)
                    .scaleEffect(appeared ? 1 : 0.9)
                    .offset(y: -30)
                bottomBar(left: "Uaena Music · 只为知恩", light: true)
            } else {
                // 黑金段：纯黑底不透首页，金字更大居中偏上，倒影渐隐+波纹呼吸。
                Color.black.ignoresSafeArea()
                VStack(spacing: 2) {
                    goldText(sweeping: true)
                    goldText(sweeping: true)
                        .scaleEffect(x: 1, y: -1)
                        .opacity(reflectionGlow ? 0.34 : 0.22)
                        .blur(radius: 1.2)
                        .mask(LinearGradient(colors: [.clear, .black.opacity(0.9)],
                                             startPoint: .top, endPoint: .bottom))
                        .frame(height: 52)
                        .clipped()
                        .offset(x: reflectionGlow ? 1.5 : -1.5)
                }
                .offset(y: -70)
                .opacity(appeared ? 1 : 0.1)
                .blur(radius: appeared ? 0 : 7)
                .scaleEffect(appeared ? 1 : 0.96)
                bottomBar(left: "Uaena Music · 只为知恩", light: false)
            }
        }
        .onAppear { start() }
    }

    /// 左下小字 + 右下纯文字跳过（无胶囊底）。
    private func bottomBar(left: String, light: Bool) -> some View {
        VStack {
            Spacer()
            HStack(alignment: .bottom) {
                Text(left)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(light ? 0.85 : 0.55))
                Spacer()
                Button("跳过") { finish() }
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .contentShape(Rectangle())
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 34)
        }
    }

    /// 金字 + 斜光扫（mask 裁切在字母内，约 1 秒扫过）。
    private func goldText(sweeping: Bool) -> some View {
        Text("UAENA")
            .font(.system(size: 76, weight: .bold, design: .serif))
            .kerning(7)
            .foregroundStyle(LinearGradient(
                colors: [Color(red: 0.99, green: 0.90, blue: 0.60),
                         Color(red: 0.85, green: 0.66, blue: 0.27),
                         Color(red: 0.55, green: 0.40, blue: 0.12)],
                startPoint: .top, endPoint: .bottom))
            .overlay {
                if sweeping {
                    GeometryReader { geo in
                        LinearGradient(colors: [.clear, .white.opacity(0.85), .clear],
                                       startPoint: .leading, endPoint: .trailing)
                            .frame(width: geo.size.width * 0.45)
                            .rotationEffect(.degrees(18))
                            .offset(x: -geo.size.width * 0.6 + sweep * geo.size.width * 1.7)
                    }
                    .mask(
                        Text("UAENA")
                            .font(.system(size: 76, weight: .bold, design: .serif))
                            .kerning(7)
                    )
                    .allowsHitTesting(false)
                }
            }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        onFinish()
    }

    private func start() {
        loadCustomImage()
        let theme = UaenaSplashStore.theme
        stage = theme == .random
            ? (Bool.random() ? .goldOnBlack : .redStick)
            : theme == .both
                ? (UaenaSplashStore.bothRedFirst ? .redStick : .goldOnBlack)
                : (theme == .redStick ? .redStick : .goldOnBlack)
        playStage()
        if customImage != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { finish() }
        } else if theme == .both {
            // 一起：亮红约 1.4 秒 → 黑金约 3 秒（顺序可调），总约 4.4 秒，可跳过。
            let firstDuration = stage == .redStick ? 1.4 : 3.0
            let secondDuration = stage == .redStick ? 3.0 : 1.4
            DispatchQueue.main.asyncAfter(deadline: .now() + firstDuration) {
                guard !finished else { return }
                withAnimation(.easeInOut(duration: 0.35)) {
                    stage = UaenaSplashStore.bothRedFirst ? .goldOnBlack : .redStick
                }
                playStage()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + firstDuration + secondDuration) { finish() }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + (stage == .redStick ? 1.4 : 3.0)) { finish() }
        }
    }

    /// 每段入场：浮现缩放；黑金段金字浮现后光扫约 1 秒、倒影呼吸。
    private func playStage() {
        appeared = false
        sweep = 0
        withAnimation(.easeOut(duration: stage == .redStick ? 0.85 : 0.9)) { appeared = true }
        if stage == .goldOnBlack {
            withAnimation(.easeInOut(duration: 1.0).delay(0.55)) { sweep = 1 }
            reflectionGlow = false
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true).delay(0.4)) {
                reflectionGlow = true
            }
        }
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
          Group {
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
          .pageFormRows()
        }
        .pageFormStyle()
        .navigationTitle("开屏设置")
            .navigationBarTitleDisplayMode(.inline)
            .compatHiddenToolbarBackground()
    }
}
