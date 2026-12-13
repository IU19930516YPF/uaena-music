import PhotosUI
import SwiftUI

/// 背景定制面板：选图、透明度/模糊/暗化/玻璃透明度滑杆、
/// 一键用到全局、恢复默认。改动实时持久化并作用于当前页面
/// （面板半透明玻璃底，垫在页面背景层上预览即页面）。
///
/// 面板内容可滚动：半屏 detent 下内容比面板高，不滚动的话
/// 「一键用到全局」和「恢复默认」会被裁在屏幕外。
/// 恢复默认是独立入口，与一键用到全局分开，点了先确认。
struct UaenaBackgroundSettingsView: View {
    /// 本页背景定制 key；"global" 即改全局默认。
    var pageKey: String = UaenaBackgroundStore.globalKey
    /// 页面名，仅用于文案（如「首页」）；nil 时用通用说法。
    var pageTitle: String?
    /// 改动后回调，供 UIKit/AppKit 宿主刷新背板；SwiftUI 侧可不传。
    var onChange: (() -> Void)?

    @ObservedObject private var store = UaenaBackgroundStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var params: UaenaBackgroundParams = .default
    @State private var loaded = false
    @State private var pickerItem: PhotosPickerItem?
    @State private var status: String?
    @State private var confirmApplyToGlobal = false
    @State private var confirmReset = false

    private var isGlobal: Bool { pageKey == UaenaBackgroundStore.globalKey }
    private var pageName: String { pageTitle ?? "当前页面" }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(isGlobal
                     ? "改的是全局背景，全 App 跟随全局的页面统一生效；图片只存本机"
                     : "改的是\(pageName)的背景，未定制的页面跟随全局；图片只存本机")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                preview

                PhotosPicker(selection: $pickerItem, matching: .images) {
                    Label("从相册选择背景图", systemImage: "photo.on.rectangle.angled")
                        .frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.bordered)

                slider("背景不透明度", value: percent(\.opacity), step: 1)
                slider("背景模糊", value: percent(\.blur), step: 1)
                slider("背景暗化", value: percent(\.dim), step: 1)
                // 玻璃透明度默认 96%、步进 2%，卡片实时跟随。
                slider("玻璃透明度", value: percent(\.glassTransparency), step: 2)

                if !isGlobal {
                    Button {
                        confirmApplyToGlobal = true
                    } label: {
                        Label("一键用到全局", systemImage: "globe")
                            .frame(maxWidth: .infinity, minHeight: 50)
                    }
                    .buttonStyle(.borderedProminent)
                    Text("一键用到全局会把本页图片与四项参数设为全局默认，并清除其他页面的单独定制")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                if let status {
                    Text(status)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else if !isGlobal {
                    Text(store.isCustomized(pageKey)
                         ? "本页已单独定制，不跟随全局变化"
                         : "本页未单独定制，当前跟随全局背景")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Divider()

                // 独立入口：与一键用到全局分开摆放，先确认再执行。
                Button(role: .destructive) {
                    confirmReset = true
                } label: {
                    Label(isGlobal ? "恢复默认（清除全局背景）"
                                   : "恢复默认（跟随全局）",
                          systemImage: "arrow.counterclockwise")
                        .frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.bordered)
            }
            .padding(24)
        }
        .uaenaBackground(pageKey: pageKey)
        .navigationTitle("自定义背景")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear {
            guard !loaded else { return }
            loaded = true
            params = store.resolvedParams(for: pageKey)
        }
        .onChange(of: pickerItem) { item in
            guard let item else { return }
            status = "正在应用背景图…"
            Task { @MainActor in
                let data = try? await item.loadTransferable(type: Data.self)
                pickerItem = nil
                guard let data, let picked = store.saveImage(data: data, for: pageKey) else {
                    status = "这张图读不出来，请换一张再试"
                    return
                }
                // 同步面板状态与滑杆，否则紧接着点一键用到全局会把
                // 刚写入的参数用打开面板时的旧值覆盖掉。
                params = picked
                status = isGlobal
                    ? "背景已应用到全局；拖滑杆实时调整"
                    : "背景已应用到\(pageName)；拖滑杆实时调整，或点一键用到全局"
                onChange?()
            }
        }
        .alert("一键用到全局？", isPresented: $confirmApplyToGlobal) {
            Button("取消", role: .cancel) {}
            Button("用到全局") {
                if store.applyToGlobal(from: pageKey, params: params) {
                    params = store.resolvedParams(for: pageKey)
                    status = "已用到全局：全 App 页面统一此背景，逐页差异已清除"
                } else {
                    status = "用到全局失败，全局背景未改动，请重试"
                }
                onChange?()
            }
        } message: {
            Text(store.hasImage(for: pageKey)
                 ? "把本页图片与四项参数设为全局默认，全 App 页面统一此背景，其他页面的单独定制（图片与参数）会被清除。"
                 : "本页没有单独选图：不会删除或替换现有全局图片，只把四项参数设为全局默认；其他页面的单独定制（图片与参数）会被清除，全 App 页面统一跟随全局。")
        }
        .alert("恢复默认？", isPresented: $confirmReset) {
            Button("取消", role: .cancel) {}
            Button("恢复默认", role: .destructive) {
                if isGlobal {
                    store.resetGlobal()
                } else {
                    store.resetPage(pageKey)
                }
                onChange?()
                dismiss()
            }
        } message: {
            Text(isGlobal
                 ? "清除全局背景图与四项参数，所有跟随全局的页面恢复默认渐变。各页的单独定制不受影响。"
                 : "只清除本页的单独定制（图片与参数），改为跟随全局背景。全局背景本身不受影响。")
        }
    }

    private var preview: some View {
        ZStack {
            UaenaBackgroundLayer(pageKey: pageKey, fullScreen: false)
            Text("预览")
                .font(.footnote)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .uaenaGlass(in: Capsule(), pageKey: pageKey)
        }
        .frame(height: 120)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(.white.opacity(0.35), lineWidth: 1)
        }
    }

    private func percent(
        _ keyPath: WritableKeyPath<UaenaBackgroundParams, Double>
    ) -> Binding<Double> {
        Binding(
            get: { params[keyPath: keyPath] * 100 },
            set: { newValue in
                params[keyPath: keyPath] = min(max(newValue / 100, 0), 1)
                store.setParams(params, for: pageKey)
                onChange?()
            })
    }

    private func slider(_ title: String, value: Binding<Double>,
                        step: Double) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .frame(width: 96, alignment: .leading)
            Slider(value: value, in: 0...100, step: step)
                .accessibilityLabel(title)
            Text("\(Int(value.wrappedValue.rounded()))%")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .trailing)
        }
    }
}

/// 右上角玻璃定制按钮：点开本页背景定制面板。
/// 集成时放进各页 toolbar，或叠在页面右上角。
struct UaenaBackgroundCustomizeButton: View {
    var pageKey: String = UaenaBackgroundStore.globalKey
    var pageTitle: String?
    var onChange: (() -> Void)?

    @State private var presented = false

    var body: some View {
        Button {
            presented = true
        } label: {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 36, height: 36)
                .uaenaGlass(in: Circle(), pageKey: pageKey)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("自定义背景")
        .accessibilityIdentifier("background-customize")
        .sheet(isPresented: $presented) {
            NavigationStack {
                UaenaBackgroundSettingsView(pageKey: pageKey,
                                            pageTitle: pageTitle,
                                            onChange: onChange)
            }
            #if os(iOS)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            #elseif os(macOS)
            .frame(minWidth: 420, minHeight: 560)
            #endif
        }
    }
}
