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
        normalizedVersion(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0")
    }

    static var currentBuild: Int {
        // 签名工具可能把构建号写成数字而非字符串，两种都认。
        if let s = Bundle.main.infoDictionary?["CFBundleVersion"] as? String {
            return Int(s.trimmingCharacters(in: .whitespaces)) ?? 0
        }
        return (Bundle.main.infoDictionary?["CFBundleVersion"] as? NSNumber)?.intValue ?? 0
    }

    /// 规范化版本号：去空白、去 v 前缀、去尾部 .0，
    /// 让 "v0.6.23" / "0.6.23 " / "0.6.23.0" 都判为同一版本。
    static func normalizedVersion(_ raw: String) -> String {
        var v = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.lowercased().hasPrefix("v") { v = String(v.dropFirst()) }
        // 去预发布/构建后缀：0.6.24-beta、0.6.24+126 都按 0.6.24 算，
        // 否则末段 Int 解析失败变 0，误判成 0.6.0（豆包修复）。
        if let cut = v.firstIndex(where: { $0 == "-" || $0 == "+" }) {
            v = String(v[..<cut])
        }
        var parts = v.split(separator: ".").map { Int($0.prefix(while: \.isNumber)) ?? 0 }
        while parts.count > 1, parts.last == 0 { parts.removeLast() }
        return parts.map(String.init).joined(separator: ".")
    }

    static func isNewer(_ release: Release) -> Bool {
        isNewer(release, currentVersion: currentVersion, currentBuild: currentBuild)
    }

    /// Newer by version, then by build number within the same version.
    /// 同版本同构建绝不弹窗；同版本但本机或远程构建号未知也不弹，
    /// 避免更新到最新后还被强制更新弹窗挡住。
    static func isNewer(_ release: Release, currentVersion: String, currentBuild: Int) -> Bool {
        let remote = normalizedVersion(release.version)
        let local = normalizedVersion(currentVersion)
        if isNewer(remote, than: local) { return true }
        if remote == local, let build = release.build, currentBuild > 0 {
            return build > currentBuild
        }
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
        let a = normalizedVersion(remote).split(separator: ".").map { Int($0) ?? 0 }
        let b = normalizedVersion(local).split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}
