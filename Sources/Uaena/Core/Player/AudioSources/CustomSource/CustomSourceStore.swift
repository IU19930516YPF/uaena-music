import CryptoKit
import Foundation
import os.log

/// One imported LX Music custom-source script.
struct CustomSource: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var summary: String
    var version: String
    var author: String
    var homepage: String
    var script: String
    /// Where an online import came from, for re-downloading.
    var sourceURL: String?
    var isEnabled: Bool
    var importedAt: Date
    /// Platforms and tiers from the last successful load, shown before loading again.
    var capabilities: [String: [String]]?

    var info: [String: String] {
        ["name": name, "description": summary, "version": version, "author": author,
         "homepage": homepage, "rawScript": script]
    }
}

/// One entry of the daily audited source manifest in remote-config.json.
struct RemoteSourceUpdate: Decodable {
    var id: String        // preset slug, e.g. "changqing"
    var name: String?
    var version: String
    var url: String       // https download address of the audited script
    var sha256: String    // pinned digest of the audited script
}

/// The user's imported audio sources: stored in Application Support, tried in
/// list order before the built-in platforms. Scripts are evaluated only when a
/// track needs them or the settings page is open.
@MainActor
final class CustomSourceStore: ObservableObject {
    static let shared = CustomSourceStore()

    enum Status: Equatable {
        case idle
        case loading
        case ready
        case failed(String)
    }

    enum Latency: Equatable {
        case measuring
        case measured(milliseconds: Int)
        case failed(String)
    }

    enum ImportError: LocalizedError {
        case empty, tooLarge, notScript, invalidURL, download(Int)

        var errorDescription: String? {
            switch self {
            case .empty: return String(localized: "文件为空")
            case .tooLarge: return String(localized: "脚本超过 5 MB")
            case .notScript: return String(localized: "不是有效的音源脚本")
            case .invalidURL: return String(localized: "请输入 http 或 https 链接")
            case .download(let status): return String(localized: "下载失败（HTTP \(status)）")
            }
        }
    }

    static let maximumScriptSize = 5 * 1024 * 1024
    private static let log = Logger(subsystem: "app.uaena.music", category: "custom-source")

    @Published private(set) var sources: [CustomSource] = []
    @Published private(set) var statuses: [String: Status] = [:]
    @Published private(set) var updateNotices: [String: LXScriptRuntime.UpdateNotice] = [:]

    /// Last latency check of each loaded script; not stored.
    @Published private(set) var latencies: [String: Latency] = [:]

    private var measurements: [String: Task<Void, Never>] = [:]
    private var runtimes: [String: LXScriptRuntime] = [:]
    /// A script that failed to load (e.g. never finishes initializing) is
    /// not retried on every song: the failure is believed for a while, so
    /// one broken script cannot add its whole init timeout to each play.
    /// Reloading, re-enabling or updating the script clears it (`unload`).
    private var loadFailures: [String: (error: Error, expiry: Date)] = [:]
    static let loadFailureLifetime: TimeInterval = 10 * 60
    /// Finishes only once the runtime is registered, so every waiter can use it.
    private var loading: [String: (token: UUID, task: Task<LXScriptRuntime.Capabilities, Error>)] = [:]
    private let fileURL: URL

    init(fileURL: URL = UaenaDirectories.applicationSupport("CustomSources").appendingPathComponent("sources.json")) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
           let stored = try? JSONDecoder().decode([CustomSource].self, from: data) {
            sources = Self.enabledFirst(stored)
        }
        installPresetSourcesIfNeeded()
    }

    /// Bundled LX sources (private build copy): seeded once on first launch,
    /// all enabled, in the user's preferred order. Deleting them afterwards
    /// is respected. Scripts are stored as-is; two of them are obfuscated
    /// and never contain a literal "lx", so they bypass the import guard.
    private func installPresetSourcesIfNeeded() {
        let seededKey = "preset.sources.seeded.v1"
        // Every launch:补齐 missing preset sources (upgrade over a build
        // whose seeding failed must still get all 22), enable preset ones.
        let presets: [(file: String, path: String)] = [
            ("changqing", "changqing/latest.js"), ("huanyin", "huanyin/latest.js"),
            ("qdy", "qdy/latest.js"), ("feichangdao", "feichangdao/latest.js"),
            ("fish", "fish/latest.js"), ("flower", "flower/latest.js"),
            ("grass", "grass/latest.js"), ("helloworld", "https://anhe-player.loc.cc/sources/650f22588d.js"),
            ("huibq", "huibq/latest.js"), ("hyw", "https://cdn.jsdelivr.net/gh/iuypf001126uk-dotcom/coda-build@main/Sources/Uaena/Core/Preset/Sources/hyw.js"),
            ("ikun", "archive/ikun/latest.js"), ("jiexiang", "jiexiang/latest.js"),
            ("juhe", "juhe/latest.js"), ("qingliang", "qingliang/latest.js"),
            ("sixyin", "archive/sixyin/latest.js"), ("suyin", "suyin/latest.js"),
            ("xinghai", "https://cdn.jsdelivr.net/gh/iuypf001126uk-dotcom/coda-build@main/Sources/Uaena/Core/Preset/Sources/xinghai.js"), ("xinglan", "xinglan/latest.js"),
            ("yuningxi", "yuningxi/latest.js"),
            ("qixian", "https://anhe-player.loc.cc/sources/45d10645f1.js"),
            // Uaena-branded cleaned copies (contact details removed), hosted
            // in this repo so the daily manifest hash matches what ships.
            ("dialen", "https://cdn.jsdelivr.net/gh/iuypf001126uk-dotcom/coda-build@main/Sources/Uaena/Core/Preset/Sources/dialen.js"), ("anni", "https://cdn.jsdelivr.net/gh/iuypf001126uk-dotcom/coda-build@main/Sources/Uaena/Core/Preset/Sources/anni.js"),
        ]
        var added = 0
        for preset in presets {
            let id = "preset-\(preset.file)"
            guard let url = PresetResources.file("Sources/\(preset.file).js"),
                  let text = try? String(contentsOf: url, encoding: .utf8),
                  !text.isEmpty, text.utf8.count <= Self.maximumScriptSize else { continue }
            let header = Self.header(of: text)
            let name = header["name"].flatMap { $0.isEmpty ? nil : $0 } ?? preset.file
            let sourceURL = preset.path.hasPrefix("https://")
                ? preset.path
                : "https://cdn.jsdelivr.net/gh/pdone/lx-music-source@main/\(preset.path)"
            if let index = sources.firstIndex(where: { $0.id == id }) {
                // A remotely updated preset (daily audited manifest) wins over
                // the bundled copy; never revert it on launch.
                let remoteHashes = UserDefaults.standard.dictionary(forKey: Self.remoteHashKey) as? [String: String] ?? [:]
                let isRemoteCurrent = remoteHashes[id] == Self.sha256Hex(sources[index].script)
                // Zero-operation upgrade: bundled preset script replaces the
                // previously seeded copy whenever it changes (e.g. HYW
                // v1.3.0, helloworld v260925 in 0.6.6).
                if !isRemoteCurrent && sources[index].script != text || !sources[index].isEnabled {
                    if !isRemoteCurrent {
                        sources[index].name = String(name.prefix(48))
                        sources[index].summary = String((header["description"] ?? "").prefix(200))
                        sources[index].version = String((header["version"] ?? "").prefix(24))
                        sources[index].author = String((header["author"] ?? "").prefix(48))
                        sources[index].homepage = String((header["homepage"] ?? "").prefix(200))
                        sources[index].script = text
                        sources[index].sourceURL = sourceURL
                        sources[index].capabilities = nil
                    }
                    sources[index].isEnabled = true
                    added += 1
                }
                continue
            }
            guard !sources.contains(where: { $0.name == String(name.prefix(48)) }) else { continue }
            sources.append(CustomSource(
                id: id,
                name: String(name.prefix(48)),
                summary: String((header["description"] ?? "").prefix(200)),
                version: String((header["version"] ?? "").prefix(24)),
                author: String((header["author"] ?? "").prefix(48)),
                homepage: String((header["homepage"] ?? "").prefix(200)),
                script: text,
                sourceURL: sourceURL,
                isEnabled: true,
                importedAt: Date(),
                capabilities: nil))
            added += 1
        }
        if added > 0 {
            sources = Self.enabledFirst(sources)
            save()
            RunLog.info(.source, "预置音源已安装并启用：\(added) 个")
        }
        if added == presets.count || !sources.isEmpty {
            UserDefaults.standard.set(true, forKey: seededKey)
        }
    }

    /// Enabled sources first, each group keeping its relative order.
    private static func enabledFirst(_ sources: [CustomSource]) -> [CustomSource] {
        sources.filter(\.isEnabled) + sources.filter { !$0.isEnabled }
    }

    var enabledSources: [CustomSource] { sources.filter(\.isEnabled) }
    var hasEnabledSources: Bool { sources.contains(where: \.isEnabled) }

    // MARK: - Remote daily updates

    static let remoteHashKey = "uaena.remote.sourceHashes"

    nonisolated static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Applies the assistant-audited daily manifest from remote-config.json.
    /// Only existing preset sources can be updated; each script is downloaded
    /// over HTTPS and must match the pinned SHA-256, otherwise the old script
    /// is kept untouched. No user action, no new IPA needed.
    func applyRemoteUpdates(_ updates: [RemoteSourceUpdate]) async {
        var hashes = UserDefaults.standard.dictionary(forKey: Self.remoteHashKey) as? [String: String] ?? [:]
        var changed = 0
        for update in updates {
            let id = "preset-\(update.id)"
            guard let index = sources.firstIndex(where: { $0.id == id }) else { continue }
            let expected = update.sha256.lowercased()
            if Self.sha256Hex(sources[index].script) == expected {
                hashes[id] = expected
                continue
            }
            guard let url = URL(string: update.url), url.scheme?.lowercased() == "https" else {
                RunLog.warning(.source, "远程音源 \(update.id)：地址不是 https，已保留旧版")
                continue
            }
            do {
                var request = URLRequest(url: url, timeoutInterval: 30)
                request.cachePolicy = .reloadIgnoringLocalCacheData
                request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
                let (data, response) = try await URLSession.shared.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      data.count <= Self.maximumScriptSize,
                      let text = String(data: data, encoding: .utf8), !text.isEmpty,
                      Self.sha256Hex(text) == expected else {
                    RunLog.warning(.source, "远程音源 \(update.id)：下载或校验失败，已保留旧版")
                    continue
                }
                guard let current = sources.firstIndex(where: { $0.id == id }) else { continue }
                let header = Self.header(of: text)
                if let name = header["name"], !name.isEmpty { sources[current].name = String(name.prefix(48)) }
                sources[current].summary = String((header["description"] ?? sources[current].summary).prefix(200))
                sources[current].version = String((header["version"] ?? update.version).prefix(24))
                sources[current].author = String((header["author"] ?? sources[current].author).prefix(48))
                sources[current].homepage = String((header["homepage"] ?? sources[current].homepage).prefix(200))
                sources[current].script = text
                sources[current].sourceURL = update.url
                sources[current].isEnabled = true
                sources[current].capabilities = nil
                hashes[id] = expected
                unload(id)
                changed += 1
                RunLog.info(.source, "远程音源已自动更新：\(sources[current].name) \(sources[current].version)")
            } catch {
                RunLog.warning(.source, "远程音源 \(update.id)：更新失败（\(RunLog.describe(error))），已保留旧版")
            }
        }
        UserDefaults.standard.set(hashes, forKey: Self.remoteHashKey)
        if changed > 0 {
            sources = Self.enabledFirst(sources)
            save()
        }
    }

    // MARK: - Import

    /// Imports a script file; an existing source with the same name is replaced.
    @discardableResult
    func importScript(_ data: Data, fileName: String, sourceURL: String? = nil) async throws -> CustomSource {
        guard !data.isEmpty else { throw ImportError.empty }
        guard data.count <= Self.maximumScriptSize else { throw ImportError.tooLarge }
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else {
            throw ImportError.notScript
        }
        let source = try upsert(script: text, fallbackName: (fileName as NSString).deletingPathExtension, sourceURL: sourceURL)
        RunLog.info(.source, "导入音源 \(source.name) \(source.version)（\(sourceURL == nil ? "本地文件" : "在线链接")）")
        _ = try? await capabilities(of: source.id)
        return source
    }

    /// Adds or replaces (by name) a source without loading it.
    @discardableResult
    private func upsert(script text: String, fallbackName: String, sourceURL: String?) throws -> CustomSource {
        guard !text.isEmpty else { throw ImportError.empty }
        guard text.utf8.count <= Self.maximumScriptSize else { throw ImportError.tooLarge }
        guard text.contains("lx") else { throw ImportError.notScript }
        let header = Self.header(of: text)
        let name = header["name"].flatMap { $0.isEmpty ? nil : $0 } ?? (fallbackName.isEmpty ? String(localized: "未命名音源") : fallbackName)
        let existing = sources.firstIndex { $0.name == String(name.prefix(48)) }
        let source = CustomSource(
            id: existing.map { sources[$0].id } ?? UUID().uuidString,
            name: String(name.prefix(48)),
            summary: String((header["description"] ?? "").prefix(200)),
            version: String((header["version"] ?? "").prefix(24)),
            author: String((header["author"] ?? "").prefix(48)),
            homepage: String((header["homepage"] ?? "").prefix(200)),
            script: text,
            sourceURL: sourceURL,
            isEnabled: existing.map { sources[$0].isEnabled } ?? true,
            importedAt: Date(),
            capabilities: nil)
        if let existing {
            sources[existing] = source
        } else {
            sources.append(source)
        }
        sources = Self.enabledFirst(sources)
        unload(source.id)
        save()
        return source
    }

    func importOnline(_ address: String) async throws -> CustomSource {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { throw ImportError.invalidURL }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw ImportError.download(http.statusCode)
        }
        return try await importScript(data, fileName: url.lastPathComponent, sourceURL: url.absoluteString)
    }

    /// Reads `@name`, `@version` and similar tags from the leading comment block.
    nonisolated static func header(of script: String) -> [String: String] {
        guard let start = script.range(of: "/*"), let end = script.range(of: "*/", range: start.upperBound..<script.endIndex),
              script[script.startIndex..<start.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return [:] }
        var fields: [String: String] = [:]
        for line in script[start.upperBound..<end.lowerBound].split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: CharacterSet(charactersIn: "* \t!"))
            guard trimmed.hasPrefix("@") else { continue }
            let parts = trimmed.dropFirst().split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard let key = parts.first, fields[String(key)] == nil else { continue }
            fields[String(key)] = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
        }
        return fields
    }

    // MARK: - Editing

    func setEnabled(_ id: String, _ enabled: Bool) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        RunLog.info(.source, "\(enabled ? "启用" : "停用")音源 \(sources[index].name)")
        sources[index].isEnabled = enabled
        sources = Self.enabledFirst(sources)
        if !enabled { unload(id) }
        save()
    }

    func remove(_ id: String) {
        if let source = sources.first(where: { $0.id == id }) { RunLog.info(.source, "删除音源 \(source.name)") }
        unload(id)
        sources.removeAll { $0.id == id }
        statuses[id] = nil
        updateNotices[id] = nil
        save()
    }

    func reload(_ id: String) async {
        if let source = sources.first(where: { $0.id == id }) { RunLog.info(.source, "重新载入音源 \(source.name)") }
        unload(id)
        _ = try? await capabilities(of: id)
    }

    /// Loads every enabled script so the settings page can show what each offers.
    func loadEnabled() async {
        await withTaskGroup(of: Void.self) { group in
            for source in enabledSources where runtimes[source.id] == nil && loading[source.id] == nil {
                group.addTask { _ = try? await self.capabilities(of: source.id) }
            }
        }
    }

    /// Warms every enabled script up in the background after launch, a few
    /// at a time, so the first song does not pay the scripts' load time
    /// (and a script that never initializes fails here, once, instead of
    /// in front of the listener). Skipped while the device is hot.
    func warmUp() {
        let thermal = ProcessInfo.processInfo.thermalState
        guard thermal != .serious, thermal != .critical else { return }
        let pending = enabledSources.filter { runtimes[$0.id] == nil && loading[$0.id] == nil }
        guard !pending.isEmpty else { return }
        Task(priority: .utility) { [weak self] in
            for batchStart in stride(from: 0, to: pending.count, by: 4) {
                guard let self else { return }
                let batch = Array(pending[batchStart..<min(batchStart + 4, pending.count)])
                await withTaskGroup(of: Void.self) { group in
                    for source in batch {
                        group.addTask { _ = try? await self.capabilities(of: source.id) }
                    }
                }
            }
        }
    }

    // MARK: - Latency

    var isMeasuringLatency: Bool { latencies.values.contains(.measuring) }

    /// Measures every enabled script. Only runs when the user asks: each check
    /// is a real request to the script's service.
    func measureLatencies() {
        for source in enabledSources { measureLatency(source.id) }
    }

    @discardableResult
    func measureLatency(_ id: String) -> Task<Void, Never>? {
        if let running = measurements[id] { return running }
        guard sources.contains(where: { $0.id == id && $0.isEnabled }) else { return nil }
        latencies[id] = .measuring
        let task = Task {
            let result: Latency
            do {
                let (runtime, capabilities) = try await runtime(for: id)
                result = .measured(milliseconds: try await CustomAudioSource.measureLatency(runtime: runtime, capabilities: capabilities))
            } catch {
                result = .failed(PlaybackFailure.describe(error))
            }
            // Cancelled when the script was unloaded, so the result is stale.
            guard !Task.isCancelled else { return }
            measurements[id] = nil
            latencies[id] = result
        }
        measurements[id] = task
        return task
    }

    // MARK: - Runtimes

    /// The loaded runtime and its declared platforms, loading the script on first use.
    func runtime(for id: String) async throws -> (LXScriptRuntime, LXScriptRuntime.Capabilities) {
        let capabilities = try await capabilities(of: id)
        guard let runtime = runtimes[id] else { throw LXScriptRuntime.RuntimeError.notLoaded }
        return (runtime, capabilities)
    }

    @discardableResult
    private func capabilities(of id: String) async throws -> LXScriptRuntime.Capabilities {
        if let pending = loading[id] { return try await pending.task.value }
        guard let source = sources.first(where: { $0.id == id }) else { throw LXScriptRuntime.RuntimeError.notLoaded }
        if runtimes[id] != nil { return source.capabilities ?? [:] }
        if let failure = loadFailures[id] {
            if failure.expiry > Date() { throw failure.error }
            loadFailures[id] = nil
        }

        let runtime = LXScriptRuntime(name: source.name)
        runtime.onUpdateNotice = { [weak self] notice in
            Task { @MainActor in self?.updateNotices[id] = notice }
        }
        statuses[id] = .loading
        let token = UUID()
        let task = Task { try await self.load(source, into: runtime, token: token) }
        loading[id] = (token, task)
        return try await task.value
    }

    private func load(_ source: CustomSource, into runtime: LXScriptRuntime, token: UUID) async throws -> LXScriptRuntime.Capabilities {
        let id = source.id
        do {
            let capabilities = try await runtime.load(script: source.script, info: source.info)
            // A newer import, reload or removal replaced this load while it ran.
            guard loading[id]?.token == token else { throw LXScriptRuntime.RuntimeError.notLoaded }
            loading[id] = nil
            loadFailures[id] = nil
            runtimes[id] = runtime
            statuses[id] = capabilities.isEmpty ? .failed(String(localized: "脚本没有声明可用的平台")) : .ready
            if capabilities.isEmpty {
                RunLog.warning(.source, "音源 \(source.name) 已加载，但没有声明可用的平台")
            } else {
                RunLog.info(.source, "音源 \(source.name) 已加载：\(capabilities.keys.sorted().joined(separator: "、"))")
                // Tiers in words Uaena does not know are never asked: say which, to add them.
                let unknown = Set(capabilities.values.flatMap(LXQualityToken.unknown)).sorted()
                if !unknown.isEmpty {
                    RunLog.info(.source, "音源 \(source.name) 声明了未识别的音质：\(unknown.joined(separator: "、"))")
                }
            }
            if let index = sources.firstIndex(where: { $0.id == id }), sources[index].capabilities != capabilities {
                sources[index].capabilities = capabilities
                save()
            }
            return capabilities
        } catch {
            runtime.close()
            if loading[id]?.token == token {
                loading[id] = nil
                loadFailures[id] = (error, Date().addingTimeInterval(Self.loadFailureLifetime))
                statuses[id] = .failed(error.localizedDescription)
            }
            Self.log.error("load script=\(source.name, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            RunLog.error(.source, "音源 \(source.name) 加载失败：\(RunLog.describe(error))")
            throw error
        }
    }

    private func unload(_ id: String) {
        measurements.removeValue(forKey: id)?.cancel()
        latencies[id] = nil
        loadFailures[id] = nil
        loading[id]?.task.cancel()
        loading[id] = nil
        runtimes.removeValue(forKey: id)?.close()
        statuses[id] = .idle
        updateNotices[id] = nil
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(sources)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            Self.log.error("save error=\(error.localizedDescription, privacy: .public)")
        }
    }
}
