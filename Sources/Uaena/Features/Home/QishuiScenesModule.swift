import Combine
import SwiftUI
#if os(macOS)
import CoreGraphics
#endif

/// Qishui's listening modes: the fixed six, two rows of three, full width.
struct QishuiScenesModule: View {
    let scenes: [QishuiListeningScene]
    let isLoading: Bool
    #if os(macOS)
    @State private var modeIcons: [String: CGImage] = ListeningModeIcons.cachedThumbnails ?? [:]
    #endif

    var body: some View {
        let shown = QishuiListeningScene.fixedSix(serverScenes: scenes)
        #if os(macOS)
        QishuiSceneShelf(scenes: shown, isLoading: isLoading, modeIcons: modeIcons)
            .task {
                guard modeIcons.isEmpty else { return }
                let icons = await ListeningModeIcons.loadThumbnails()
                if !Task.isCancelled { modeIcons = icons }
            }
        #else
        QishuiSceneShelf(scenes: shown, isLoading: isLoading)
        #endif
    }
}

/// The listening-mode cards. Kept apart from the page so playback state
/// changes re-render only this shelf, and only when the shown scene actually
/// changes — not on every PlayerService publish.
private struct QishuiSceneShelf: View {
    private static let columns = 3
    private static let spacing: CGFloat = 10

    let scenes: [QishuiListeningScene]
    let isLoading: Bool
    #if os(macOS)
    let modeIcons: [String: CGImage]
    #endif
    @State private var playback = Playback()
    @State private var appeared = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .subheadline) private var scale: CGFloat = 1
    private let player = PlayerService.shared

    private struct Playback: Equatable {
        var mode: String?
        var isPending = false
        var isPlaying = false
    }

    var body: some View {
        Group {
            if isLoading && scenes.isEmpty { loadingShelf } else { shelf }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("qishuiListeningModes")
        .onAppear { appeared = true }
        .onReceive(player.$pendingQishuiScene.combineLatest(player.$source, player.$isPlaying)
            .map { pending, source, isPlaying in Self.playback(pending: pending, source: source, isPlaying: isPlaying) }
            .removeDuplicates()) { playback = $0 }
    }

    private var shelf: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Self.spacing), count: Self.columns),
                  spacing: Self.spacing) {
            ForEach(Array(scenes.enumerated()), id: \.element.id) { index, scene in
                card(scene)
                    .opacity(appeared || reduceMotion ? 1 : 0)
                    .offset(y: appeared || reduceMotion ? 0 : 14)
                    .animation(reduceMotion ? nil
                               : .spring(response: 0.45, dampingFraction: 0.85)
                                   .delay(Double(index) * 0.05),
                               value: appeared)
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    private var loadingShelf: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Self.spacing), count: Self.columns),
                  spacing: Self.spacing) {
            ForEach(0..<6, id: \.self) { _ in skeleton }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    private func card(_ scene: QishuiListeningScene) -> some View {
        ListeningModeCard(title: scene.title, mode: scene.mode, icon: modeIcon(for: scene.mode),
                          status: status(of: scene), sideOverride: 0) {
            player.playQishuiScene(scene)
        }
        .equatable()
    }

    private var skeleton: some View {
        SkeletonView(cornerRadius: ListeningModeCard.cornerRadius)
            .aspectRatio(1, contentMode: .fit)
            .accessibilityHidden(true)
    }

    private func status(of scene: QishuiListeningScene) -> ListeningModeCard.Status {
        guard scene.mode == playback.mode else { return .idle }
        return playback.isPending ? .loading : .current(isPlaying: playback.isPlaying)
    }

    private static func playback(pending: QishuiListeningScene?, source: PlaySource, isPlaying: Bool) -> Playback {
        if let pending { return .init(mode: pending.mode, isPending: true) }
        guard let feed = source.qishuiFeed, case .scene(let scene) = feed.kind else { return .init() }
        return .init(mode: scene.mode, isPlaying: isPlaying)
    }

    private func modeIcon(for mode: String) -> Image {
        #if os(macOS)
        ListeningModeIcons.image(for: mode, in: modeIcons)
        #else
        ListeningModeIcons.image(for: mode)
        #endif
    }
}
