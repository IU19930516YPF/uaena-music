import AVFoundation
import SwiftUI

// Uaena 独有功能：郭德纲于谦相声专区。
// 数据来自喜马拉雅公开接口（专辑搜索 + 移动端曲目列表，2026-12-11 实测可用）；
// 只收标题或主播含「郭德纲 / 于谦」的专辑，其他人一律过滤掉。
// 播放用本页自带的 AVPlayer，不依赖 Uaena 播放引擎内部实现；
// 付费或接口未给出免费地址的曲目不绕过，点播时弹窗说明。
// 页内不挂任何已登录提示。

// MARK: - 数据模型

private struct UaenaXiangshengAlbum: Identifiable, Hashable {
    var id: Int64
    var title: String
    var cover: String?
    var playCount: Int64
    var nickname: String
    var trackCount: Int
    var isPaid: Bool
    var year: Int?
}

private struct UaenaXiangshengTrack: Identifiable, Hashable {
    var id: Int64
    var title: String
    var duration: Double
    var playURL: String?
    var isPaid: Bool
    var playCount: Int64
}

// MARK: - 公开接口

private enum UaenaXimalayaAPI {
    private static let userAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15"

    /// 双关键词合并去重，再严格过滤只留郭德纲 / 于谦。
    static func fetchAlbums(page: Int, keyword: String?) async throws -> [UaenaXiangshengAlbum] {
        let keywords = keyword.map { [$0] } ?? ["郭德纲于谦", "郭德纲相声"]
        var merged: [UaenaXiangshengAlbum] = []
        var seen = Set<Int64>()
        for word in keywords {
            for album in try await fetchAlbums(page: page, keyword: word)
            where seen.insert(album.id).inserted {
                merged.append(album)
            }
        }
        return merged
    }

    private static func fetchAlbums(page: Int, keyword: String) async throws -> [UaenaXiangshengAlbum] {
        var components = URLComponents(string: "https://search.ximalaya.com/front/v1")
        components?.queryItems = [
            URLQueryItem(name: "core", value: "album"),
            URLQueryItem(name: "kw", value: keyword),
            URLQueryItem(name: "page", value: "\(page)"),
            URLQueryItem(name: "rows", value: "30"),
            URLQueryItem(name: "condition", value: "relation"),
            URLQueryItem(name: "device", value: "iPhone"),
        ]
        guard let url = components?.url else { throw URLError(.badURL) }
        let root = try await getJSON(url)
        guard let response = root["response"] as? [String: Any],
              let docs = response["docs"] as? [[String: Any]] else {
            throw URLError(.cannotParseResponse)
        }
        return docs.compactMap { doc in
            guard let id = int64(doc["id"]) else { return nil }
            let title = ((doc["title"] as? String) ?? "未命名专辑")
                .replacingOccurrences(of: "<em>", with: "")
                .replacingOccurrences(of: "</em>", with: "")
            let nickname = (doc["nickname"] as? String) ?? ""
            guard title.contains("郭德纲") || title.contains("于谦")
                    || nickname.contains("郭德纲") || nickname.contains("于谦")
            else { return nil }
            let yearText = (doc["last_uptrack_at"] as? String).map { String($0.prefix(4)) }
            return UaenaXiangshengAlbum(
                id: id,
                title: title,
                cover: doc["cover_path"] as? String,
                playCount: int64(doc["play"]) ?? 0,
                nickname: nickname,
                trackCount: Int(int64(doc["tracks"]) ?? 0),
                isPaid: (doc["is_paid"] as? Bool) ?? false,
                year: yearText.flatMap(Int.init))
        }
    }

    static func fetchTracks(albumID: Int64, page: Int) async throws -> [UaenaXiangshengTrack] {
        let urlString =
            "https://mobile.ximalaya.com/mobile/others/ca/album/track/\(albumID)/true/\(page)/30"
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }
        let root = try await getJSON(url)
        guard let tracksObject = root["tracks"] as? [String: Any],
              let list = tracksObject["list"] as? [[String: Any]] else {
            throw URLError(.cannotParseResponse)
        }
        return list.compactMap { item in
            guard let id = int64(item["trackId"]) else { return nil }
            let candidates = ["playPathAacv224", "playPathHq", "playPathAacv164",
                              "playUrl64", "playUrl32"]
            let playURL = candidates
                .compactMap { item[$0] as? String }
                .first { !$0.isEmpty }
                .map(https)
            return UaenaXiangshengTrack(
                id: id,
                title: (item["title"] as? String) ?? "未命名曲目",
                duration: (item["duration"] as? NSNumber)?.doubleValue ?? 0,
                playURL: playURL,
                isPaid: (item["isPaid"] as? Bool) ?? false,
                playCount: int64(item["playtimes"]) ?? 0)
        }
    }

    private static func getJSON(_ url: URL) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, _) = try await URLSession.shared.data(for: request)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.cannotParseResponse)
        }
        return root
    }

    /// 接口常返回 http:// 或 // 开头地址，统一升级为 https 满足 ATS。
    static func https(_ raw: String) -> String {
        if raw.hasPrefix("//") { return "https:" + raw }
        if raw.hasPrefix("http://") { return "https://" + raw.dropFirst(7) }
        return raw
    }

    private static func int64(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber { return number.int64Value }
        if let string = value as? String { return Int64(string) }
        return nil
    }
}

// MARK: - 本页自带播放器（AVPlayer，不接 Uaena 播放引擎）

@MainActor
private final class UaenaXiangshengPlayer: ObservableObject {
    @Published private(set) var currentTrack: UaenaXiangshengTrack?
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published var rate: Float = 1.0 {
        didSet { if isPlaying { player?.rate = rate } }
    }

    private var player: AVPlayer?
    private var queue: [UaenaXiangshengTrack] = []
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?

    func play(_ track: UaenaXiangshengTrack, in tracks: [UaenaXiangshengTrack]) {
        queue = tracks.filter { $0.playURL != nil }
        start(track)
    }

    private func start(_ track: UaenaXiangshengTrack) {
        guard let raw = track.playURL, let url = URL(string: raw) else { return }
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        tearDownObservers()
        let item = AVPlayerItem(url: url)
        if let player {
            player.replaceCurrentItem(with: item)
        } else {
            player = AVPlayer(playerItem: item)
        }
        currentTrack = track
        currentTime = 0
        duration = track.duration
        player?.rate = rate
        isPlaying = true
        timeObserver = player?.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 2), queue: .main
        ) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                self.currentTime = time.seconds.isFinite ? time.seconds : 0
                if let total = self.player?.currentItem?.duration.seconds,
                   total.isFinite, total > 0 {
                    self.duration = total
                }
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.playNext() }
        }
    }

    func togglePlayPause() {
        guard let player else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            player.rate = rate
            isPlaying = true
        }
    }

    func seek(to seconds: Double) {
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 2))
        currentTime = seconds
    }

    func playNext() { step(by: 1) }
    func playPrevious() { step(by: -1) }

    private func step(by offset: Int) {
        guard let currentTrack,
              let index = queue.firstIndex(of: currentTrack) else { return }
        let next = index + offset
        guard queue.indices.contains(next) else {
            isPlaying = false
            return
        }
        start(queue[next])
    }

    func stop() {
        player?.pause()
        tearDownObservers()
        player = nil
        currentTrack = nil
        isPlaying = false
        currentTime = 0
        duration = 0
    }

    private func tearDownObservers() {
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
    }
}

// MARK: - 玻璃卡片样式（本文件自带，不依赖外部组件）

private struct UaenaXiangshengGlassCard: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(.ultraThinMaterial,
                        in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(.white.opacity(0.35), lineWidth: 0.8)
            }
    }
}

private func uaenaXiangshengFormatCount(_ count: Int64) -> String {
    if count >= 100_000_000 {
        return String(format: "%.1f亿", Double(count) / 100_000_000)
    }
    if count >= 10_000 {
        return String(format: "%.1f万", Double(count) / 10_000)
    }
    return "\(count)"
}

private func uaenaXiangshengFormatDuration(_ seconds: Double) -> String {
    let total = Int(seconds.rounded())
    if total >= 3600 {
        return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }
    return String(format: "%d:%02d", total / 60, total % 60)
}

// MARK: - 专辑列表页

struct UaenaXiangshengView: View {
    @StateObject private var player = UaenaXiangshengPlayer()
    @State private var albums: [UaenaXiangshengAlbum] = []
    @State private var page = 1
    @State private var isLoading = false
    @State private var hasMore = true
    @State private var statusText = "正在加载相声专辑…"
    @State private var searchText = ""
    @State private var activeKeyword: String?

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                LinearGradient(
                    colors: [.pink.opacity(0.28), .purple.opacity(0.20), .blue.opacity(0.22)],
                    startPoint: .topLeading, endPoint: .bottomTrailing)
                    .ignoresSafeArea()

                ScrollView {
                    LazyVStack(spacing: 12) {
                        if albums.isEmpty {
                            Text(statusText)
                                .font(.system(size: 16))
                                .foregroundStyle(.secondary)
                                .padding(.top, 60)
                        }
                        ForEach(albums) { album in
                            NavigationLink {
                                UaenaXiangshengTracksView(album: album, player: player)
                            } label: {
                                albumRow(album)
                            }
                            .buttonStyle(.plain)
                            .onAppear {
                                if album.id == albums.last?.id { loadMore() }
                            }
                        }
                        if isLoading, !albums.isEmpty {
                            ProgressView("加载中…")
                                .font(.system(size: 15))
                                .padding(.vertical, 8)
                        }
                        Text("数据与播放源来自喜马拉雅公开接口，只收郭德纲、于谦的相声；付费内容不提供播放。")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.vertical, 12)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, player.currentTrack == nil ? 24 : 150)
                }

                if player.currentTrack != nil {
                    UaenaXiangshengPlayerBar(player: player)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                        .zIndex(10)
                }
            }
            .navigationTitle("郭德纲于谦相声")
            .searchable(text: $searchText, prompt: "搜专辑（仍只显示郭德纲于谦）")
            .onSubmit(of: .search) { applySearch() }
            .onChange(of: searchText) { newValue in
                if newValue.isEmpty, activeKeyword != nil { applySearch() }
            }
            .task { if albums.isEmpty { loadMore(reset: true) } }
            .refreshable { loadMore(reset: true) }
        }
    }

    private func albumRow(_ album: UaenaXiangshengAlbum) -> some View {
        HStack(spacing: 14) {
            AsyncImage(url: album.cover.map { URL(string: UaenaXimalayaAPI.https($0)) } ?? nil) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Color.white.opacity(0.25)
                    .overlay {
                        Image(systemName: "theatermasks.fill")
                            .font(.system(size: 26))
                            .foregroundStyle(.secondary)
                    }
            }
            .frame(width: 68, height: 68)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

            VStack(alignment: .leading, spacing: 6) {
                Text(album.title)
                    .font(.system(size: 17, weight: .semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(albumMeta(album))
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .modifier(UaenaXiangshengGlassCard())
        .contentShape(Rectangle())
    }

    private func albumMeta(_ album: UaenaXiangshengAlbum) -> String {
        let year = album.year.map { " · \($0)年" } ?? ""
        let paid = album.isPaid ? " · 付费专辑" : " · 免费"
        return "\(album.nickname) · 播放 \(uaenaXiangshengFormatCount(album.playCount))"
            + " · \(album.trackCount) 集\(year)\(paid)"
    }

    private func applySearch() {
        let trimmed = searchText.trimmingCharacters(in: .whitespaces)
        activeKeyword = trimmed.isEmpty ? nil : trimmed
        loadMore(reset: true)
    }

    private func loadMore(reset: Bool = false) {
        guard !isLoading, reset || hasMore else { return }
        isLoading = true
        let requestPage = reset ? 1 : page
        let keyword = activeKeyword
        Task {
            do {
                let fetched = try await UaenaXimalayaAPI.fetchAlbums(
                    page: requestPage, keyword: keyword)
                await MainActor.run {
                    if reset {
                        albums = fetched
                        page = 2
                    } else {
                        let known = Set(albums.map(\.id))
                        albums += fetched.filter { !known.contains($0.id) }
                        page = requestPage + 1
                    }
                    hasMore = !fetched.isEmpty
                    statusText = albums.isEmpty ? "暂时没有找到相声专辑，稍后再试" : ""
                    isLoading = false
                }
            } catch {
                await MainActor.run {
                    statusText = albums.isEmpty
                        ? "加载失败：\(error.localizedDescription)，下拉重试"
                        : statusText
                    isLoading = false
                }
            }
        }
    }
}

// MARK: - 专辑曲目页

private struct UaenaXiangshengTracksView: View {
    let album: UaenaXiangshengAlbum
    @ObservedObject var player: UaenaXiangshengPlayer

    @State private var tracks: [UaenaXiangshengTrack] = []
    @State private var page = 1
    @State private var isLoading = false
    @State private var hasMore = true
    @State private var statusText = "正在加载曲目…"
    @State private var alertMessage: String?

    var body: some View {
        ZStack(alignment: .bottom) {
            LinearGradient(
                colors: [.pink.opacity(0.28), .purple.opacity(0.20), .blue.opacity(0.22)],
                startPoint: .topLeading, endPoint: .bottomTrailing)
                .ignoresSafeArea()

            ScrollView {
                LazyVStack(spacing: 10) {
                    if tracks.isEmpty {
                        Text(statusText)
                            .font(.system(size: 16))
                            .foregroundStyle(.secondary)
                            .padding(.top, 60)
                    }
                    ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                        Button { tap(track) } label: { trackRow(track, index: index) }
                            .buttonStyle(.plain)
                            .onAppear {
                                if track.id == tracks.last?.id { loadMore() }
                            }
                    }
                    if isLoading, !tracks.isEmpty {
                        ProgressView("加载中…").font(.system(size: 15)).padding(.vertical, 8)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, player.currentTrack == nil ? 24 : 150)
            }

            if player.currentTrack != nil {
                UaenaXiangshengPlayerBar(player: player)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                    .zIndex(10)
            }
        }
        .navigationTitle(album.title)
        .task { if tracks.isEmpty { loadMore(reset: true) } }
        // 弹窗挂在页面最上层。
        .alert("这一集暂时不能播",
               isPresented: Binding(get: { alertMessage != nil },
                                    set: { if !$0 { alertMessage = nil } })) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private func trackRow(_ track: UaenaXiangshengTrack, index: Int) -> some View {
        let isCurrent = player.currentTrack?.id == track.id
        return HStack(spacing: 12) {
            Text(isCurrent && player.isPlaying ? "▶" : "\(index + 1)")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(isCurrent ? Color.accentColor : .secondary)
                .frame(width: 34)
            VStack(alignment: .leading, spacing: 5) {
                Text(track.title)
                    .font(.system(size: 16, weight: isCurrent ? .bold : .regular))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(trackMeta(track))
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .modifier(UaenaXiangshengGlassCard())
        .contentShape(Rectangle())
    }

    private func trackMeta(_ track: UaenaXiangshengTrack) -> String {
        let paid = track.isPaid ? " · 付费"
            : (track.playURL == nil ? " · 暂无免费地址" : "")
        return "\(uaenaXiangshengFormatDuration(track.duration))"
            + " · 播放 \(uaenaXiangshengFormatCount(track.playCount))\(paid)"
    }

    private func tap(_ track: UaenaXiangshengTrack) {
        if player.currentTrack?.id == track.id {
            player.togglePlayPause()
            return
        }
        guard track.playURL != nil else {
            alertMessage = track.isPaid
                ? "这是付费内容，本页不绕过付费，请在喜马拉雅官方 App 内收听。"
                : "接口没有给出免费播放地址，换一集试试。"
            return
        }
        player.play(track, in: tracks)
    }

    private func loadMore(reset: Bool = false) {
        guard !isLoading, reset || hasMore else { return }
        isLoading = true
        let requestPage = reset ? 1 : page
        let albumID = album.id
        Task {
            do {
                let fetched = try await UaenaXimalayaAPI.fetchTracks(
                    albumID: albumID, page: requestPage)
                await MainActor.run {
                    if reset {
                        tracks = fetched
                        page = 2
                    } else {
                        let known = Set(tracks.map(\.id))
                        tracks += fetched.filter { !known.contains($0.id) }
                        page = requestPage + 1
                    }
                    hasMore = !fetched.isEmpty
                    statusText = tracks.isEmpty ? "这个专辑暂时没有曲目" : ""
                    isLoading = false
                }
            } catch {
                await MainActor.run {
                    statusText = tracks.isEmpty
                        ? "加载失败：\(error.localizedDescription)"
                        : statusText
                    isLoading = false
                }
            }
        }
    }
}

// MARK: - 底部播放条

private struct UaenaXiangshengPlayerBar: View {
    @ObservedObject var player: UaenaXiangshengPlayer
    @State private var scrubValue: Double?
    private let rates: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]

    var body: some View {
        VStack(spacing: 8) {
            Text(player.currentTrack?.title ?? "")
                .font(.system(size: 16, weight: .semibold))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 10) {
                Text(uaenaXiangshengFormatDuration(scrubValue ?? player.currentTime))
                    .font(.system(size: 14).monospacedDigit())
                    .foregroundStyle(.secondary)
                Slider(
                    value: Binding(
                        get: { scrubValue ?? player.currentTime },
                        set: { scrubValue = $0 }),
                    in: 0...max(player.duration, 1),
                    onEditingChanged: { editing in
                        if !editing, let value = scrubValue {
                            player.seek(to: value)
                            scrubValue = nil
                        }
                    })
                Text(uaenaXiangshengFormatDuration(player.duration))
                    .font(.system(size: 14).monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 26) {
                Menu {
                    ForEach(rates, id: \.self) { rate in
                        Button {
                            player.rate = rate
                        } label: {
                            if player.rate == rate {
                                Label(rateLabel(rate), systemImage: "checkmark")
                            } else {
                                Text(rateLabel(rate))
                            }
                        }
                    }
                } label: {
                    Text(rateLabel(player.rate))
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 52)
                }
                Spacer()
                Button { player.playPrevious() } label: {
                    Image(systemName: "backward.fill").font(.system(size: 24))
                }
                Button { player.togglePlayPause() } label: {
                    Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 46))
                }
                Button { player.playNext() } label: {
                    Image(systemName: "forward.fill").font(.system(size: 24))
                }
                Spacer()
                Button { player.stop() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(.secondary)
                }
                .frame(width: 52)
            }
        }
        .padding(16)
        .modifier(UaenaXiangshengGlassCard())
    }

    private func rateLabel(_ rate: Float) -> String {
        rate == 1 ? "1x" : String(format: "%.2gx", rate)
    }
}
