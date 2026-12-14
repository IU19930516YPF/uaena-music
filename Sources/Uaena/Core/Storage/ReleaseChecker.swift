import Foundation
#if os(iOS)
import UIKit
#endif

/// Looks up the latest GitHub release. iOS has no Sparkle, so Settings
/// offers a manual check that links to the release page for re-sideloading.
enum ReleaseChecker {
    enum UpdateError: LocalizedError {
        case noRelease
        var errorDescription: String? { "Uaena 暂无已发布版本，请稍后再检查更新。" }
    }

    struct Release {
        let version: String
        /// Build number parsed from the release notes (`构建 110`), when present.
        let build: Int?
        /// Release notes shown in the update prompt.
        let notes: String
        /// The release page (fallback download link).
        let url: URL
        /// Direct download URL of the iOS IPA asset, when present.
        let ipaURL: URL?
        /// IPA asset size in bytes (download integrity check).
        let ipaSize: Int64?
    }

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    static var currentBuild: Int {
        Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0
    }

    /// Newer by version, then by build number within the same version.
    static func isNewer(_ release: Release) -> Bool {
        let remote = release.version.trimmingCharacters(in: .whitespaces)
            .lowercased().hasPrefix("v") ? String(release.version.dropFirst()) : release.version
        if isNewer(remote, than: currentVersion) { return true }
        // 同版本绝不提示（构建号缺失/相等/更低都不弹），
        // 避免已是最新还重复提示更新。
        if remote == currentVersion, let build = release.build { return build > currentBuild }
        return false
    }

    static func latest() async throws -> Release {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(UaenaIdentity.releaseRepository)/releases/latest")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        return try parseLatest(data: data, response: response)
    }

    static func parseLatest(data: Data, response: URLResponse) throws -> Release {
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 404 { throw UpdateError.noRelease }
        guard (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = obj["tag_name"] as? String,
              let html = obj["html_url"] as? String, let url = URL(string: html)
        else { throw ProviderRequestError.decoding("release") }
        let assets = obj["assets"] as? [[String: Any]] ?? []
        // 双版本资产：按设备选对应包（iPad 选 iPad 版，其余 iPhone 版），
        // 旧单包资产名不含后缀时回退任意 .ipa。
        #if os(iOS)
        let wantPad = UIDevice.current.userInterfaceIdiom == .pad
        #else
        let wantPad = false
        #endif
        let ipas = assets.filter { ($0["name"] as? String)?.lowercased().hasSuffix(".ipa") == true }
        let ipa = ipas.first {
            let n = ($0["name"] as? String)?.lowercased() ?? ""
            return wantPad ? n.contains("ipad") : n.contains("iphone")
        } ?? ipas.first
        let ipaURL = (ipa?["browser_download_url"] as? String).flatMap(URL.init)
        let ipaSize = (ipa?["size"] as? NSNumber)?.int64Value
        let notes = (obj["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // 只认说明首行的构建号，正文里提到的旧构建号不能误判为新版。
        let firstLine = notes.split(separator: "\n").first.map(String.init) ?? ""
        let build = firstLine.range(of: #"(?:构建|build)[:： ]*(\d+)"#, options: .regularExpression)
            .flatMap { Int(firstLine[$0].filter(\.isNumber)) }
        return Release(version: tag.hasPrefix("v") ? String(tag.dropFirst()) : tag,
                       build: build, notes: notes, url: url, ipaURL: ipaURL, ipaSize: ipaSize)
    }

    /// True when `remote` is newer than `local` (numeric dotted compare).
    static func isNewer(_ remote: String, than local: String) -> Bool {
        let a = remote.split(separator: ".").map { Int($0) ?? 0 }
        let b = local.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}
