import Foundation
#if os(iOS)
import UIKit
#endif

/// Remote breadcrumb monitor: app open -> tap player -> present -> appear.
/// Fire-and-forget POST to owner's server; no personal data, only step names.
enum UaenaDiag {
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
