import Foundation

/// Bundled preset resources (private build copy): five platform plugins and
/// LX custom sources shipped inside the app so a fresh install works without
/// manual importing. Seeding runs once; uninstalling or deleting afterwards
/// is respected (the seed flag stays set).
enum PresetResources {
    static var root: URL? {
        if let bundle = Bundle.main.url(forResource: "Uaena_UaenaCore", withExtension: "bundle") {
            let preset = bundle.appendingPathComponent("Preset", isDirectory: true)
            if FileManager.default.fileExists(atPath: preset.path) { return preset }
        }
        if let url = Bundle.main.url(forResource: "Preset", withExtension: nil) { return url }
        return nil
    }

    static func file(_ relative: String) -> URL? {
        guard let root else { return nil }
        let url = root.appendingPathComponent(relative)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}

@MainActor
enum PresetInstaller {
    static let pluginIndexURL = "https://cdn.jsdelivr.net/gh/GJY1026/uaena-plugins@main/index.json"
    private static let seededKey = "preset.plugins.seeded.v1"
    static let pluginIDs = ["bodian", "kugou", "netease", "qishui", "qq"]

    /// Installs and enables the bundled plugins on first launch, and presets
    /// the plugin index for updates. Permission/hosts confirmation is treated
    /// as pre-approved for these exact bundled packages (digest-pinned by the
    /// bundled index); any later update with a changed digest goes through
    /// the normal approval flow again. The qishui plugin talks to a public
    /// signing service over plain HTTP (see its manifest description); that
    /// risk is logged, not hidden.
    static func installPluginsIfNeeded(manager: PluginManager) async {
        // Runs every launch (not once): an upgrade over a build whose seeding
        // failed, or with old app data, must still end with all five preset
        // plugins installed and enabled. Already-installed ones are skipped.
        guard let indexURL = PresetResources.file("Plugins/index.json"),
              let indexData = try? Data(contentsOf: indexURL) else {
            RunLog.warning(.plugin, "预置插件资源缺失，跳过预置安装")
            return
        }
        struct Document: Decodable {
            var name: String?
            var plugins: [PluginIndex.Entry]
        }
        guard let document = try? JSONDecoder().decode(Document.self, from: indexData) else { return }
        manager.presetAddIndexIfMissing(PluginIndex(url: pluginIndexURL,
                                                    name: document.name ?? "常用音乐插件源",
                                                    entries: document.plugins, fetchedAt: nil))
        var complete = true
        for id in pluginIDs {
            guard let entry = document.plugins.first(where: { $0.id == id }) else { complete = false; continue }
            if let existing = manager.plugin(id) {
                if !existing.isApproved {
                    manager.approve(id, legacy: Array((existing.manifest.legacy ?? [:]).keys))
                } else {
                    // Preset plugins stay enabled: re-enable any source the
                    // user (or an old build) left disabled.
                    for source in existing.manifest.sources where manager.state(of: source.id) == .disabled {
                        manager.setState(.enabled, for: source.id)
                    }
                }
                continue
            }
            guard let file = PresetResources.file("Plugins/\(id).uaenaplugin"),
                  let data = try? Data(contentsOf: file) else { complete = false; continue }
            do {
                let staged = try await manager.stage(data, origin: .index(index: pluginIndexURL, url: entry.url),
                                                     expectedSHA256: entry.sha256)
                let installed = try manager.install(staged)
                manager.approve(installed.id, legacy: Array((installed.manifest.legacy ?? [:]).keys))
                RunLog.info(.plugin, "预置插件已安装并启用：\(installed.manifest.name.localized) \(installed.manifest.version)")
                if id == "qishui" {
                    RunLog.warning(.plugin, "汽水插件使用公开签名服务（明文 HTTP 发送 Cookie），已按预置启用；介意可在插件设置中停用")
                }
            } catch {
                complete = false
                RunLog.warning(.plugin, "预置插件 \(id) 安装失败：\(error.localizedDescription)")
            }
        }
        if complete {
            UserDefaults.standard.set(true, forKey: seededKey)
        }
    }
}
