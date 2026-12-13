import SwiftUI

/// A song waiting for the user to pick where its download comes from.
struct DownloadSourceRequest: Identifiable {
    let id = UUID()
    let track: Track
}

/// The sheet a single-song download opens, in the recording's dark-card
/// style: 已缓存 first, then the official platform's tiers (约大小/已下载勾),
/// then third-party sources behind 一键查询, each expandable to its tiers
/// with real size/format and the 最佳 mark. Opening asks the official
/// platform only; third-party rows are asked on 一键查询 or per row.
struct DownloadSourcePicker: View {
    let track: Track
    @StateObject private var search: DownloadSourceSearch
    @Environment(\.dismiss) private var dismiss
    @State private var official: [AudioQualityOption] = []
    @State private var officialLoading = true
    @State private var cachedQuality: AudioQuality?
    @State private var cachedSizeText: String?
    @State private var cachedFormat: String?
    @State private var downloadedQualities: Set<AudioQuality> = []
    @State private var expanded: Set<String> = []

    init(track: Track) {
        self.track = track
        _search = StateObject(wrappedValue: DownloadSourceSearch(track: track))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(track.name).font(.headline).foregroundStyle(.white).lineLimit(2)
                        Text(subtitle).font(.subheadline).foregroundStyle(.white.opacity(0.55)).lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                    if let cachedQuality {
                        sectionTitle("已缓存")
                        card {
                            tierRow(quality: cachedQuality,
                                    sizeText: cachedSizeText,
                                    format: cachedFormat,
                                    trailing: downloadedQualities.contains(cachedQuality) ? "已下载" : "已缓存",
                                    checked: true) {
                                if !downloadedQualities.contains(cachedQuality) {
                                    download(quality: cachedQuality)
                                }
                            }
                        }
                        Text("直接保存已缓存的音频文件到本地，无需重新下载。")
                            .font(.footnote).foregroundStyle(.white.opacity(0.45))
                    }

                    sectionTitle("官方音源 · \(track.provider.name)")
                    card {
                        if officialLoading {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small).tint(.white)
                                Text("正在获取音质…").foregroundStyle(.white.opacity(0.6))
                            }
                            .padding(.horizontal, 14).frame(height: 48)
                        } else if official.isEmpty {
                            Text("官方音源暂无可下载音质")
                                .foregroundStyle(.white.opacity(0.6))
                                .padding(.horizontal, 14).frame(height: 48)
                        } else {
                            ForEach(Array(official.enumerated()), id: \.element.id) { index, option in
                                if index > 0 { rowDivider }
                                tierRow(quality: option.quality,
                                        sizeText: approxSize(option),
                                        format: nil,
                                        trailing: downloadedQualities.contains(option.quality) ? "已下载" : nil,
                                        checked: downloadedQualities.contains(option.quality),
                                        enabled: option.isPlayable) {
                                    download(quality: option.quality)
                                }
                            }
                        }
                    }

                    HStack {
                        sectionTitle("第三方音源")
                        Spacer()
                        Button {
                            search.start()
                            expanded = Set(search.sources.map(\.id))
                        } label: {
                            HStack(spacing: 4) {
                                if search.isSearching { ProgressView().controlSize(.mini).tint(.red) }
                                Text("一键查询").font(.system(size: 13, weight: .medium))
                            }
                            .foregroundStyle(.red)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(search.isSearching || !search.hasUnasked)
                    }
                    card {
                        if search.sources.isEmpty {
                            Text("没有启用的第三方音源")
                                .foregroundStyle(.white.opacity(0.6))
                                .padding(.horizontal, 14).frame(height: 48)
                        } else {
                            ForEach(Array(search.sources.enumerated()), id: \.element.id) { index, source in
                                if index > 0 { rowDivider }
                                thirdPartySource(source)
                            }
                        }
                    }
                    Text("默认不发起请求，可一键查询全部或展开单个音源查询，有效音质自动排在前面。")
                        .font(.footnote).foregroundStyle(.white.opacity(0.45))
                }
                .padding(16)
            }
            .background(Color(red: 0.07, green: 0.07, blue: 0.08).ignoresSafeArea())
            .navigationTitle("选择下载音源")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Color(red: 0.07, green: 0.07, blue: 0.08), for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.foregroundStyle(.red)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await loadOfficial() }
                        search.start()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .foregroundStyle(.red)
                    .help("重新查询")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 560, minHeight: 520, idealHeight: 640)
        #endif
        .task { await loadAll() }
        .onDisappear { search.cancel() }
    }

    private var subtitle: String {
        [track.artistNames, track.album.name].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.system(size: 13, weight: .medium)).foregroundStyle(.white.opacity(0.55))
    }

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var rowDivider: some View {
        Divider().overlay(Color.white.opacity(0.08)).padding(.leading, 14)
    }

    private func tierRow(quality: AudioQuality, sizeText: String?, format: String?,
                         trailing: String?, checked: Bool, enabled: Bool = true,
                         isBest: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(quality.displayName)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background(Capsule().fill(Color.white.opacity(0.14)))
                if let sizeText {
                    Text(sizeText).font(.system(size: 13)).foregroundStyle(.white.opacity(0.75)).monospacedDigit()
                }
                if let format {
                    Text(format).font(.system(size: 12)).foregroundStyle(.white.opacity(0.45))
                }
                if isBest {
                    Text("最佳")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.red)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.red.opacity(0.16)))
                }
                Spacer(minLength: 10)
                if let trailing {
                    Text(trailing).font(.system(size: 12.5)).foregroundStyle(.white.opacity(0.55))
                }
                if checked {
                    Image(systemName: "checkmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.red)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
    }

    /// 第三方音源行：名称 + 可用数/点击查询，展开后逐档列大小/格式/最佳。
    @ViewBuilder
    private func thirdPartySource(_ source: DownloadSourceSearch.Source) -> some View {
        let rows = preferredRows(source)
        let foundRows = rows.filter { if case .found? = $0.result { return true }; return false }
        let isExpanded = expanded.contains(source.id)
        VStack(spacing: 0) {
            Button {
                if isExpanded { expanded.remove(source.id) } else { expanded.insert(source.id) }
            } label: {
                HStack(spacing: 10) {
                    Text(source.name)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                    Spacer(minLength: 10)
                    if source.isLoading || rows.contains(where: \.isQuerying) {
                        ProgressView().controlSize(.mini).tint(.white)
                    }
                    Text(foundRows.isEmpty ? "点击查询" : "\(foundRows.count) 个可用")
                        .font(.system(size: 12.5))
                        .foregroundStyle(foundRows.isEmpty ? .white.opacity(0.45) : .red)
                        .monospacedDigit()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.4))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .padding(.horizontal, 14)
                .frame(height: 52)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if isExpanded {
                if let failure = source.failure {
                    Text(failure).font(.footnote).foregroundStyle(.white.opacity(0.55))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14).padding(.bottom, 12)
                } else if rows.isEmpty {
                    Text(source.isLoading ? "正在加载音源…" : "尚未加载，查询时载入")
                        .font(.footnote).foregroundStyle(.white.opacity(0.55))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14).padding(.bottom, 12)
                } else {
                    ForEach(sortedRows(rows), id: \.id) { row in
                        rowDivider
                        thirdPartyRow(row)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func thirdPartyRow(_ row: DownloadSourceSearch.Row) -> some View {
        let requested = CustomSourcePin.quality(token: row.pin.token)
        switch row.result {
        case .found(let found):
            tierRow(quality: found.quality,
                    sizeText: found.byteCount.map { String(format: "%.1f MB", Double($0) / 1_000_000) },
                    format: found.format?.rawValue.uppercased(),
                    trailing: nil,
                    checked: downloadedQualities.contains(found.quality),
                    isBest: row.pin == search.bestPin) {
                download(pin: row.pin, quality: found.quality)
            }
        case .failed(let reason):
            HStack(spacing: 10) {
                Text(CustomSourcePin.tokenTitle(row.pin.token))
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.5))
                    .padding(.horizontal, 10).frame(height: 24)
                    .background(Capsule().fill(Color.white.opacity(0.08)))
                Text(reason).font(.system(size: 12.5)).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 14).frame(height: 50)
        case nil:
            Button { if !row.isQuerying { search.query(row.pin) } } label: {
                HStack(spacing: 10) {
                    Text(CustomSourcePin.tokenTitle(row.pin.token))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .padding(.horizontal, 10).frame(height: 24)
                        .background(Capsule().fill(Color.white.opacity(0.10)))
                    Text(row.isQuerying ? "正在查询…" : "未查询 · 点按查询")
                        .font(.system(size: 12.5)).foregroundStyle(.white.opacity(0.5))
                    Spacer()
                    if row.isQuerying { ProgressView().controlSize(.mini).tint(.white) }
                }
                .padding(.horizontal, 14).frame(height: 50)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    /// 只列歌曲所属平台的行（与录屏一致）；该平台无行时列全部。
    private func preferredRows(_ source: DownloadSourceSearch.Source) -> [DownloadSourceSearch.Row] {
        let own = source.platforms
            .filter { CustomSourcePin.platformName($0.code) == track.provider.name }
            .flatMap(\.rows)
        return own.isEmpty ? source.platforms.flatMap(\.rows) : own
    }

    /// 有效音质排前面：已查到可用按档位降序，其余在后。
    private func sortedRows(_ rows: [DownloadSourceSearch.Row]) -> [DownloadSourceSearch.Row] {
        rows.sorted { lhs, rhs in
            let lf: Bool = if case .found? = lhs.result { true } else { false }
            let rf: Bool = if case .found? = rhs.result { true } else { false }
            if lf != rf { return lf }
            return DownloadSourceSearch.rank(CustomSourcePin.quality(token: lhs.pin.token))
                > DownloadSourceSearch.rank(CustomSourcePin.quality(token: rhs.pin.token))
        }
    }

    /// 约大小：标题真实码率优先，否则档位典型码率估算，标注「约」。
    private func approxSize(_ option: AudioQualityOption) -> String? {
        guard track.duration > 0 else { return nil }
        var kbps: Double?
        if let range = option.title.range(of: "kbps") {
            let head = option.title[..<range.lowerBound]
            let digits = head.reversed().drop(while: { $0 == " " })
                .prefix(while: { $0.isNumber || $0 == "." })
            kbps = Double(String(digits.reversed()))
        }
        if kbps == nil {
            switch option.quality {
            case .standard: kbps = 128
            case .higher: kbps = 192
            case .exhigh: kbps = 320
            case .lossless: kbps = 900
            case .hires: kbps = 1800
            case .jyeffect: kbps = 1200
            case .sky: kbps = 1000
            case .jymaster: kbps = 2304
            }
        }
        guard let kbps, kbps > 0 else { return nil }
        return String(format: "约 %.1f MB", kbps * track.duration / 8 / 1000)
    }

    private func loadAll() async {
        await loadLocal()
        await loadOfficial()
    }

    private func loadOfficial() async {
        officialLoading = true
        if let options = try? await MusicLibrary.songAudioQualityOptions(id: track.id) {
            official = AudioQualityOption.unified(options).reversed()
        } else {
            official = []
        }
        officialLoading = false
    }

    private func loadLocal() async {
        let files = (try? await OfflineStore.shared.playableCopies(accountScope: DownloadManager.scope, trackID: track.id)) ?? []
        downloadedQualities = Set(files.compactMap {
            AudioQuality(rawValue: $0.descriptor.identity.quality)
        })
        if let entry = try? await AudioCache.shared.storedEntry(for: track.id),
           let quality = entry.metadata.servedQuality.flatMap(AudioQuality.init(rawValue:)) {
            cachedQuality = quality
            if let size = (try? entry.fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? nil {
                cachedSizeText = String(format: "%.1f MB", Double(size) / 1_000_000)
            }
            cachedFormat = entry.fileURL.pathExtension.uppercased()
        }
    }

    private func download(pin: CustomSourcePin? = nil, quality: AudioQuality) {
        let track = track
        dismiss()
        MeteredDownloadCenter.shared.confirmNetwork(bulk: false, count: 1, network: DownloadManager.shared.network) { metered in
            Task { await DownloadManager.shared.enqueue(track: track, quality: quality.rawValue, allowsMetered: metered, pin: pin) }
        }
    }
}

/// One section per enabled custom source, one row per platform and tier.
/// Rows show what is already known; tapping one without an address asks
/// for it (one request), tapping one with an address picks it.
struct CustomSourceSections: View {
    @ObservedObject var search: DownloadSourceSearch
    var bestPin: CustomSourcePin?
    var currentPin: CustomSourcePin?
    let action: (CustomSourcePin, DownloadCandidateResult.Found) -> Void

    var body: some View {
        ForEach(search.sources) { source in
            Section {
                if let failure = source.failure {
                    Text(failure).font(.callout).foregroundStyle(.secondary)
                } else if source.platforms.isEmpty {
                    if source.isLoading {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在加载音源").foregroundStyle(.secondary)
                        }
                    } else {
                        Text("尚未加载，查询时载入").font(.callout).foregroundStyle(.secondary)
                    }
                }
                ForEach(source.platforms) { platform in
                    ForEach(platform.rows) { row in
                        candidateRow(row, platform: platform)
                    }
                }
            } header: {
                HStack(spacing: 6) {
                    Text(source.name)
                    if source.isLoading, source.failure == nil { ProgressView().controlSize(.mini) }
                }
            }
        }
    }

    private func candidateRow(_ row: DownloadSourceSearch.Row, platform: DownloadSourceSearch.Platform) -> some View {
        let requested = CustomSourcePin.quality(token: row.pin.token)
        let found: DownloadCandidateResult.Found? = if case .found(let value)? = row.result { value } else { nil }
        let isCurrent = row.pin == currentPin
        // The row that is playing stays visible as such even when its own
        // check failed (a slow server, say): playback already reached it.
        let detail: String = {
            if row.isQuerying { return String(localized: "正在查询…") }
            if isCurrent, found == nil, row.result != nil {
                return String(localized: "正在播放 · 本次查询：\(Self.detail(row.result, requested: requested))")
            }
            return Self.detail(row.result, requested: requested)
        }()
        let canAsk = found == nil && !row.isQuerying
        return Button {
            if let found { action(row.pin, found) } else if canAsk { search.query(row.pin) }
        } label: {
            SourceOptionLabel(title: "\(platform.name) · \(CustomSourcePin.tokenTitle(row.pin.token))",
                              detail: detail, warning: Self.warning(row.result, requested: requested),
                              isLoading: row.isQuerying, isAvailable: found != nil || isCurrent || canAsk,
                              isBest: row.pin == bestPin, isCurrent: isCurrent)
        }
        .buttonStyle(.plain)
        .disabled(found == nil && !canAsk)
    }

    static func detail(_ result: DownloadCandidateResult?, requested: AudioQuality) -> String {
        switch result {
        case nil:
            return String(localized: "未查询 · 点按查询")
        case .failed(let reason):
            return reason
        case .found(let found):
            var parts = [AudioQualityOption.unifiedTitle(quality: found.quality, bitrate: found.bitrate, estimated: true)]
            if let format = found.format { parts.append(format.rawValue.uppercased()) }
            if let size = found.byteCount { parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
            if found.elapsed > 0 { parts.append(String(format: String(localized: "%.1f 秒"), found.elapsed)) }
            if found.isEncrypted { parts.append(String(localized: "加密流")) }
            // A tier below the one asked for is told apart in red, below.
            if AudioQualityOption.isBelow(found.quality, requested) { parts.removeFirst() }
            return parts.joined(separator: " · ")
        }
    }

    /// The red line for a file below the tier the source names.
    static func warning(_ result: DownloadCandidateResult?, requested: AudioQuality) -> String? {
        guard case .found(let found)? = result, AudioQualityOption.isBelow(found.quality, requested) else { return nil }
        return AudioQualityOption(quality: requested, title: "")
            .served(found.quality, title: AudioQualityOption.unifiedTitle(quality: found.quality, bitrate: found.bitrate, estimated: true))
            .warning
    }
}

/// A source row: title, a detail line, and its state on the trailing edge.
struct SourceOptionLabel: View {
    let title: String
    let detail: String
    /// In red under the detail: no permission, or a tier the file does not hold.
    var warning: String? = nil
    var isLoading = false
    var isAvailable = true
    var isBest = false
    var isCurrent = false

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title).foregroundStyle(isAvailable || isLoading ? .primary : .secondary)
                    if isBest {
                        Text("最佳")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Theme.accent.opacity(0.12), in: Capsule())
                    }
                }
                if !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                if let warning, !warning.isEmpty {
                    Text(warning).font(.caption).foregroundStyle(.red).lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if isLoading {
                ProgressView().controlSize(.small)
            } else if isCurrent {
                Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Theme.accent)
            } else if isAvailable {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}
