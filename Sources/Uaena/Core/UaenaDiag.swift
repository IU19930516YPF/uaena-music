import Foundation
#if os(iOS)
import UIKit
#endif

/// Remote breadcrumb monitor: app open -> tap player -> present -> appear.
/// Fire-and-forget POST to owner's server; no personal data, only step names.
enum UaenaDiag {
    /// Remote switches fetched from owner's server, checked on open/foreground.
    static var fluidOff: Bool { UserDefaults.standard.bool(forKey: "uaena.remote.fluidOff") }
    static func refreshRemoteConfig() {
        var req = URLRequest(url: URL(string: "https://i.zxcvbnm123.kdns.fr/uaena-music-config.json")!)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 10
        URLSession.shared.dataTask(with: req) { data, _, _ in
            guard let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            if let v = obj["fluidOff"] as? Bool {
                UserDefaults.standard.set(v, forKey: "uaena.remote.fluidOff")
            }
            note("remote_config_ok")
        }.resume()
    }
    static func note(_ step: String) {
        #if os(iOS)
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        let os = UIDevice.current.systemVersion
        #else
        let device = "other"; let os = ""
        #endif
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        var req = URLRequest(url: URL(string: "https://i.zxcvbnm123.kdns.fr/uaena-music-diag.php")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let body = "step=\(step)&device=\(device)&os=\(os)&version=\(version)&build=\(build)"
        req.httpBody = body.data(using: .utf8)
        req.timeoutInterval = 10
        URLSession.shared.dataTask(with: req).resume()
    }
}
