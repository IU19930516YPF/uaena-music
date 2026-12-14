import Foundation
import Security
import SwiftUI

/// Uaena Music 自有收藏歌单（机主要求联网）：本地文件离线可用，
/// 联网同步双通道——iCloud 键值存储（随 Apple ID，证书含 iCloud
/// 能力时生效）+ 可选 GitHub 私有仓（机主自填令牌存钥匙串，
/// 绝不写公开仓、绝不硬编码令牌）。冲突按歌单 updatedAt 最新为准，
/// 删除用墓碑记录防复活。
struct UaenaPlaylist: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String
    var tracks: [Track] = []
    var updatedAt: Date = Date()
}

private struct UaenaPlaylistPayload: Codable {
    var playlists: [UaenaPlaylist] = []
    var deleted: [String: Date] = [:] // uuid -> 删除时间
}

@MainActor
final class UaenaPlaylistStore: ObservableObject {
    static let shared = UaenaPlaylistStore()
    @Published private(set) var playlists: [UaenaPlaylist] = []
    @Published var syncMessage: String?

    private var payload = UaenaPlaylistPayload()
    private let kvsKey = "uaena.playlists.v1"
    private var localURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("uaena-playlists.json")
    }

    private init() {
        if let data = try? Data(contentsOf: localURL),
           let decoded = try? JSONDecoder().decode(UaenaPlaylistPayload.self, from: data) {
            payload = decoded
        }
        // iCloud 键值：无 entitlement 时 synchronize 静默失败，不影响本地。
        if let data = NSUbiquitousKeyValueStore.default.data(forKey: kvsKey),
           let remote = try? JSONDecoder().decode(UaenaPlaylistPayload.self, from: data) {
            merge(remote)
        }
        refresh()
        NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: NSUbiquitousKeyValueStore.default, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self,
                      let data = NSUbiquitousKeyValueStore.default.data(forKey: self.kvsKey),
                      let remote = try? JSONDecoder().decode(UaenaPlaylistPayload.self, from: data)
                else { return }
                self.merge(remote); self.persist(push: false)
            }
        }
        Task { await syncGitHub(pullOnly: true) }
    }

    private func refresh() {
        playlists = payload.playlists.sorted { $0.updatedAt > $1.updatedAt }
    }

    private func merge(_ remote: UaenaPlaylistPayload) {
        for (id, date) in remote.deleted {
            if (payload.deleted[id] ?? .distantPast) < date { payload.deleted[id] = date }
        }
        var byID = Dictionary(uniqueKeysWithValues: payload.playlists.map { ($0.id, $0) })
        for list in remote.playlists {
            if let local = byID[list.id] {
                if list.updatedAt > local.updatedAt { byID[list.id] = list }
            } else { byID[list.id] = list }
        }
        payload.playlists = byID.values.filter {
            (payload.deleted[$0.id.uuidString] ?? .distantPast) < $0.updatedAt
        }
        refresh()
    }

    private func persist(push: Bool = true) {
        refresh()
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? data.write(to: localURL, options: .completeFileProtection)
        if push {
            NSUbiquitousKeyValueStore.default.set(data, forKey: kvsKey)
            NSUbiquitousKeyValueStore.default.synchronize()
            Task { await syncGitHub(pullOnly: false) }
        }
    }

    func contains(_ track: Track, in playlist: UaenaPlaylist) -> Bool {
        playlist.tracks.contains { $0.id == track.id }
    }

    @discardableResult
    func create(name: String, adding track: Track? = nil) -> UaenaPlaylist {
        var list = UaenaPlaylist(name: name)
        if let track { list.tracks = [track] }
        payload.playlists.append(list)
        persist()
        return list
    }

    func toggle(_ track: Track, in playlist: UaenaPlaylist) {
        guard let i = payload.playlists.firstIndex(where: { $0.id == playlist.id }) else { return }
        if let j = payload.playlists[i].tracks.firstIndex(where: { $0.id == track.id }) {
            payload.playlists[i].tracks.remove(at: j)
        } else {
            payload.playlists[i].tracks.append(track)
        }
        payload.playlists[i].updatedAt = Date()
        persist()
    }

    func removeTrack(at offsets: IndexSet, from playlist: UaenaPlaylist) {
        guard let i = payload.playlists.firstIndex(where: { $0.id == playlist.id }) else { return }
        payload.playlists[i].tracks.remove(atOffsets: offsets)
        payload.playlists[i].updatedAt = Date()
        persist()
    }

    func delete(_ playlist: UaenaPlaylist) {
        payload.playlists.removeAll { $0.id == playlist.id }
        payload.deleted[playlist.id.uuidString] = Date()
        persist()
    }

    // MARK: GitHub 私有仓同步（可选，机主自填）

    var githubRepo: String {
        get { UserDefaults.standard.string(forKey: "uaena.sync.repo") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "uaena.sync.repo") }
    }
    var githubToken: String {
        get { Self.keychainGet() ?? "" }
        set { Self.keychainSet(newValue) }
    }

    private static func keychainSet(_ value: String) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: "app.uaena.music.sync",
                                kSecAttrAccount as String: "github"]
        SecItemDelete(q as CFDictionary)
        guard !value.isEmpty else { return }
        var add = q
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
    private static func keychainGet() -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: "app.uaena.music.sync",
                                kSecAttrAccount as String: "github",
                                kSecReturnData as String: true]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// 拉私有仓 uaena-playlists.json 合并；push 时再写回合并结果。
    func syncGitHub(pullOnly: Bool) async {
        let repo = githubRepo.trimmingCharacters(in: .whitespaces)
        let token = githubToken.trimmingCharacters(in: .whitespaces)
        guard repo.contains("/"), !token.isEmpty,
              let url = URL(string: "https://api.github.com/repos/\(repo)/contents/uaena-playlists.json")
        else { return }
        var sha: String?
        var getReq = URLRequest(url: url)
        getReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        getReq.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        if let (data, resp) = try? await URLSession.shared.data(for: getReq),
           (resp as? HTTPURLResponse)?.statusCode == 200,
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            sha = obj["sha"] as? String
            if let b64 = (obj["content"] as? String)?.replacingOccurrences(of: "\n", with: ""),
               let raw = Data(base64Encoded: b64),
               let remote = try? JSONDecoder().decode(UaenaPlaylistPayload.self, from: raw) {
                merge(remote)
                try? JSONEncoder().encode(payload).write(to: localURL, options: .completeFileProtection)
            }
        }
        guard !pullOnly, let data = try? JSONEncoder().encode(payload) else {
            if pullOnly { syncMessage = "已联网同步 Uaena 歌单" }
            return
        }
        var body: [String: Any] = ["message": "Uaena playlists sync",
                                   "content": data.base64EncodedString()]
        if let sha { body["sha"] = sha }
        var putReq = URLRequest(url: url)
        putReq.httpMethod = "PUT"
        putReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        putReq.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        putReq.httpBody = try? JSONSerialization.data(withJSONObject: body)
        if let (_, resp) = try? await URLSession.shared.data(for: putReq),
           [200, 201].contains((resp as? HTTPURLResponse)?.statusCode ?? 0) {
            syncMessage = "Uaena 歌单已同步到私有仓"
        } else {
            syncMessage = "Uaena 歌单联网同步失败，本地已保存，联网后自动重试"
        }
    }
}

// MARK: - 收藏弹窗分区

struct UaenaPlaylistSheetSection: View {
    let track: Track
    var isPlayerPanel = false
    let onClose: () -> Void
    @ObservedObject private var store = UaenaPlaylistStore.shared
    @State private var newName = ""
    @State private var creating = false

    private var foreground: Color { isPlayerPanel ? .white : .primary }
    private var secondary: Color { isPlayerPanel ? .white.opacity(0.6) : .secondary }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Uaena Music").font(Theme.Typography.secondary.weight(.semibold))
                Text("自有歌单 · 联网同步").font(Theme.Typography.secondary).foregroundStyle(secondary)
                Spacer()
                Button { creating.toggle() } label: {
                    Image(systemName: "plus.circle.fill").font(.system(size: 22)).foregroundStyle(Theme.accent)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }.accessibilityLabel("新建 Uaena 歌单")
            }.padding(.top, Theme.Spacing.component)
            if creating {
                HStack {
                    TextField("歌单名称", text: $newName).textFieldStyle(.plain)
                        .foregroundStyle(foreground)
                    Button("创建并收藏") {
                        let name = newName.trimmingCharacters(in: .whitespaces)
                        guard !name.isEmpty else { return }
                        store.create(name: name, adding: track)
                        ToastCenter.shared.show("已收藏到「\(name)」")
                        onClose()
                    }.foregroundStyle(Theme.accent)
                        .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                }.padding(.vertical, Theme.Spacing.control)
            }
            if store.playlists.isEmpty && !creating {
                Text("还没有 Uaena 歌单，点右上角 + 新建")
                    .font(Theme.Typography.secondary).foregroundStyle(secondary)
                    .padding(.vertical, Theme.Spacing.control)
            }
            ForEach(store.playlists) { list in
                let contains = store.contains(track, in: list)
                Button {
                    store.toggle(track, in: list)
                    ToastCenter.shared.show(contains ? "已从「\(list.name)」中移除" : "已收藏到「\(list.name)」")
                    onClose()
                } label: {
                    HStack(spacing: Theme.Spacing.component) {
                        Image(systemName: "music.note.list").font(.system(size: 20))
                            .foregroundStyle(.white).frame(width: 48, height: 48)
                            .background(Theme.accent, in: RoundedRectangle(cornerRadius: 9))
                        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                            Text(list.name).font(Theme.Typography.body.weight(.semibold))
                            Text("\(list.tracks.count) 首\(contains ? " · 已包含这首歌" : "")")
                                .font(Theme.Typography.secondary).foregroundStyle(secondary)
                        }.lineLimit(1)
                        Spacer(minLength: 4)
                        if contains {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 25)).foregroundStyle(Theme.accent)
                                .frame(width: 44, height: 44)
                        }
                    }.padding(.vertical, Theme.Spacing.control).contentShape(Rectangle())
                }
                Divider().overlay(foreground.opacity(0.08))
            }
        }
    }
}

// MARK: - 音乐库分区

struct UaenaLibrarySection: View {
    @ObservedObject private var store = UaenaPlaylistStore.shared
    @State private var opened: UaenaPlaylist?
    @State private var newName = ""
    @State private var creating = false
    @State private var showSync = false
    @State private var repo = ""
    @State private var token = ""

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.component) {
            HStack {
                Text("Uaena Music 歌单").font(Theme.Typography.sectionTitle.weight(.bold))
                Spacer()
                Button { creating.toggle() } label: {
                    Image(systemName: "plus.circle.fill").font(.system(size: 24)).foregroundStyle(Theme.accent)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }.accessibilityLabel("新建 Uaena 歌单")
                Button { showSync.toggle(); repo = store.githubRepo } label: {
                    Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                        .font(.system(size: 24)).foregroundStyle(Theme.accent)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }.accessibilityLabel("Uaena 歌单联网同步设置")
            }
            if creating {
                HStack {
                    TextField("歌单名称", text: $newName).textFieldStyle(.plain)
                    Button("创建") {
                        let name = newName.trimmingCharacters(in: .whitespaces)
                        guard !name.isEmpty else { return }
                        store.create(name: name); newName = ""; creating = false
                    }.foregroundStyle(Theme.accent)
                }.padding(Theme.Spacing.control).compatGlass(in: Capsule())
            }
            if showSync {
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text("联网同步：优先 iCloud 随 Apple ID 同步；也可填 GitHub 私有仓（格式 账号/仓库名）与令牌，歌单只写该私有仓，令牌只存本机钥匙串。")
                        .font(Theme.Typography.caption).foregroundStyle(.secondary)
                    TextField("GitHub 私有仓 账号/仓库名", text: $repo).textFieldStyle(.plain)
                    SecureField("GitHub 令牌（只存钥匙串）", text: $token).textFieldStyle(.plain)
                    HStack {
                        Button("保存并同步") {
                            store.githubRepo = repo
                            if !token.isEmpty { store.githubToken = token; token = "" }
                            Task { await store.syncGitHub(pullOnly: false) }
                        }.foregroundStyle(Theme.accent)
                        if let msg = store.syncMessage {
                            Text(msg).font(Theme.Typography.caption).foregroundStyle(.secondary)
                        }
                    }
                }.padding(Theme.Spacing.control).compatGlass(in: RoundedRectangle(cornerRadius: 16))
            }
            if store.playlists.isEmpty {
                Text("还没有 Uaena 歌单，在歌曲收藏弹窗或这里新建，联网自动同步。")
                    .font(Theme.Typography.secondary).foregroundStyle(.secondary)
            }
            ForEach(store.playlists) { list in
                Button { opened = list } label: {
                    HStack(spacing: Theme.Spacing.component) {
                        Image(systemName: "music.note.list").font(.system(size: 20))
                            .foregroundStyle(.white).frame(width: 52, height: 52)
                            .background(Theme.accent, in: RoundedRectangle(cornerRadius: 10))
                        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                            Text(list.name).font(Theme.Typography.body.weight(.semibold))
                            Text("\(list.tracks.count) 首 · Uaena Music")
                                .font(Theme.Typography.secondary).foregroundStyle(.secondary)
                        }.lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }.padding(.vertical, Theme.Spacing.tight).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
        .sheet(item: $opened) { list in
            UaenaPlaylistDetail(playlistID: list.id)
        }
    }
}

struct UaenaPlaylistDetail: View {
    let playlistID: UUID
    @ObservedObject private var store = UaenaPlaylistStore.shared
    @Environment(\.dismiss) private var dismiss

    private var playlist: UaenaPlaylist? { store.playlists.first { $0.id == playlistID } }

    var body: some View {
        NavigationStack {
            Group {
                if let playlist {
                    List {
                        Section {
                            Button {
                                if let first = playlist.tracks.first {
                                    PlayerService.shared.play(tracks: playlist.tracks, source: .none, startAt: first)
                                }
                            } label: { Label("播放全部（\(playlist.tracks.count) 首）", systemImage: "play.fill") }
                                .disabled(playlist.tracks.isEmpty)
                        }
                        Section {
                            ForEach(playlist.tracks) { track in
                                Button {
                                    PlayerService.shared.play(tracks: playlist.tracks, source: .none, startAt: track)
                                } label: {
                                    VStack(alignment: .leading) {
                                        Text(track.name).foregroundStyle(.primary)
                                        Text(track.artistNames).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .onDelete { store.removeTrack(at: $0, from: playlist) }
                        }
                        Section {
                            Button(role: .destructive) {
                                store.delete(playlist); dismiss()
                            } label: { Label("删除歌单", systemImage: "trash") }
                        }
                    }
                    .navigationTitle(playlist.name)
                } else {
                    Text("歌单已删除").foregroundStyle(.secondary)
                }
            }
            .background { UaenaBackgroundLayer(pageKey: "library") }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
