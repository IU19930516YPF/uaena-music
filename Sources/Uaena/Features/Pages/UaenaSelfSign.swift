// Uaena 内置自签名（机主个人使用）：证书只导入一次存手机本地（密码钥匙串），
// 点「立即更新」后自动下载、自动签名、半本地 HTTP 服务器 + itms-services 弹系统安装确认。
// 全本地通配符 HTTPS 证书服务已停运、证书被吊销过期（2026-12-14 查明），
// 改半本地路线（签名软件 0.1.3 实测）：iOS 要求清单必须是可信 HTTPS，
// 本地 http 清单被系统拒绝卡“准备”；清单由 api.palera.in/genPlist 按参数
// 生成（只发包名/应用名/版本/本地取包地址，不上传 IPA 与证书），
// 包走 127.0.0.1 本地服务器，Safari 打开安装页跳转 itms-services。
// 签名核心 Zsign、本地服务器做法源自开源 Feather（GPL-3.0）同类机制。
#if os(iOS)
import Foundation
import Security
import SwiftUI
import UniformTypeIdentifiers
import Vapor
import Zip
import Zsign

enum UaenaCertStore {
    static var dir: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("UaenaCert", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    static var p12: URL { dir.appendingPathComponent("cert.p12") }
    static var provision: URL { dir.appendingPathComponent("cert.mobileprovision") }
    static var isImported: Bool {
        func nonEmpty(_ url: URL) -> Bool {
            ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)??.int64Value ?? 0) > 0
        }
        return nonEmpty(p12) && nonEmpty(provision)
    }
    static func save(p12Data: Data, provisionData: Data, password: String) throws {
        try p12Data.write(to: p12, options: .completeFileProtection)
        try provisionData.write(to: provision, options: .completeFileProtection)
        Keychain.set(password)
    }
    static var password: String { Keychain.get() ?? "" }

    /// 已导入证书的有效期信息（只在本机解析已存文件，不外发、不打日志）。
    struct ExpiryInfo {
        let expirationDate: Date
        let teamName: String?
        let appIDName: String?
        /// 剩余整天数（到期当天为 0，过期为负）。
        var daysRemaining: Int {
            let cal = Calendar.current
            return cal.dateComponents([.day],
                                      from: cal.startOfDay(for: Date()),
                                      to: cal.startOfDay(for: expirationDate)).day ?? 0
        }
    }

    /// 到期日取描述文件 ExpirationDate 与 p12 证书 notAfter 中较早者
    /// （任一先过期签名都会失效）；两者都读不到返回 nil。
    static func expiryInfo() -> ExpiryInfo? {
        let provisionInfo = provisionExpiry()
        let certDate = p12NotAfter()
        let dates = [provisionInfo?.date, certDate].compactMap { $0 }
        guard let earliest = dates.min() else { return nil }
        return ExpiryInfo(expirationDate: earliest,
                          teamName: provisionInfo?.teamName,
                          appIDName: provisionInfo?.appIDName)
    }

    /// mobileprovision 是 CMS 签名包裹的 plist，截取其中的 XML 段解析。
    private static func provisionExpiry() -> (date: Date, teamName: String?, appIDName: String?)? {
        guard let data = try? Data(contentsOf: provision),
              let text = String(data: data, encoding: .isoLatin1),
              let start = text.range(of: "<?xml"),
              let end = text.range(of: "</plist>"),
              let plistData = String(text[start.lowerBound..<end.upperBound])
                .data(using: .isoLatin1),
              let plist = try? PropertyListSerialization.propertyList(
                from: plistData, options: [], format: nil) as? [String: Any],
              let date = plist["ExpirationDate"] as? Date
        else { return nil }
        return (date, plist["TeamName"] as? String, plist["AppIDName"] as? String)
    }

    /// 用钥匙串里的密码打开 p12，读证书 notAfter。
    private static func p12NotAfter() -> Date? {
        guard let data = try? Data(contentsOf: p12) else { return nil }
        let options = [kSecImportExportPassphrase as String: password] as CFDictionary
        var items: CFArray?
        guard SecPKCS12Import(data as CFData, options, &items) == errSecSuccess,
              let dicts = items as? [[String: Any]],
              let identity = dicts.first?[kSecImportItemIdentity as String]
        else { return nil }
        var cert: SecCertificate?
        guard SecIdentityCopyCertificate(identity as! SecIdentity, &cert) == errSecSuccess,
              let cert
        else { return nil }
        // iOS 没有 SecCertificateCopyValues（macOS 专有），手动解析
        // 证书 DER：Certificate → tbsCertificate → validity 的 notAfter。
        return Self.derNotAfter(SecCertificateCopyData(cert) as Data)
    }

    /// 最小 DER TLV 读取：只走 Certificate/tbsCertificate/validity 三层。
    private static func derNotAfter(_ data: Data) -> Date? {
        let bytes = [UInt8](data)
        func tlv(_ pos: Int) -> (tag: UInt8, content: Range<Int>, next: Int)? {
            guard pos + 2 <= bytes.count else { return nil }
            let tag = bytes[pos]
            var len = Int(bytes[pos + 1])
            var header = 2
            if len & 0x80 != 0 {
                let count = len & 0x7F
                guard count > 0, count <= 4, pos + 2 + count <= bytes.count else { return nil }
                len = 0
                for i in 0..<count { len = len << 8 | Int(bytes[pos + 2 + i]) }
                header += count
            }
            let start = pos + header
            guard start + len <= bytes.count else { return nil }
            return (tag, start..<(start + len), start + len)
        }
        // Certificate SEQ → tbsCertificate SEQ
        guard let cert = tlv(0), cert.tag == 0x30,
              let tbs = tlv(cert.content.lowerBound), tbs.tag == 0x30
        else { return nil }
        var pos = tbs.content.lowerBound
        // tbs 子项顺序：[0] 版本（可选）、serial、signature、issuer、validity
        if let first = tlv(pos), first.tag == 0xA0 { pos = first.next }
        for _ in 0..<3 { // serial、signature、issuer
            guard let item = tlv(pos) else { return nil }
            pos = item.next
        }
        guard let validity = tlv(pos), validity.tag == 0x30,
              let notBefore = tlv(validity.content.lowerBound),
              let notAfter = tlv(notBefore.next),
              let text = String(bytes: bytes[notAfter.content], encoding: .ascii)
        else { return nil }
        return parseASN1Time(text, tag: notAfter.tag)
    }

    /// UTCTime（YYMMDDHHMMSSZ）/ GeneralizedTime（YYYYMMDDHHMMSSZ）。
    private static func parseASN1Time(_ text: String, tag: UInt8) -> Date? {
        let digits = text.filter(\.isNumber)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        if tag == 0x17, digits.count >= 12 { // UTCTime
            formatter.dateFormat = "yyMMddHHmmss"
            // 50 年分界：<50 为 20xx，>=50 为 19xx（DateFormatter 默认近似）
            return formatter.date(from: String(digits.prefix(12)))
        }
        if tag == 0x18, digits.count >= 14 { // GeneralizedTime
            formatter.dateFormat = "yyyyMMddHHmmss"
            return formatter.date(from: String(digits.prefix(14)))
        }
        return nil
    }

    enum Keychain {
        static let service = "app.uaena.music.cert"
        static func set(_ value: String) {
            let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: "p12"]
            SecItemDelete(q as CFDictionary)
            var add = q
            add[kSecValueData as String] = Data(value.utf8)
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(add as CFDictionary, nil)
        }
        static func get() -> String? {
            let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: "p12",
                                    kSecReturnData as String: true]
            var out: CFTypeRef?
            guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
                  let data = out as? Data else { return nil }
            return String(data: data, encoding: .utf8)
        }
    }
}

@MainActor
final class UaenaSelfSigner {
    static let shared = UaenaSelfSigner()
    private var server: Application?
    private let port = Int.random(in: 4000...8000)
    /// 系统是否已取走安装清单（看门狗据此判断安装确认有没有弹出）。
    private(set) var manifestFetched = false
    private(set) var payloadFetched = false

    /// 下载好的 IPA → 解包 → 证书签名 → 打包 → 本地服务器 → 系统安装确认。
    /// 解包/签名/打包是 23MB 级同步重活，绝不能在主线程跑：主线程
    /// 本就长期高负载（日志主线程 97%、温度严重），同步堵住数秒会
    /// 被系统看门狗回收表现为闪退（机主 2026-12-14 18:43 反馈）。
    /// 重活全挪后台线程，主线程只起服务器与弹安装确认。
    /// 返回半本地安装页地址，调用方用 Safari 打开并起看门狗。
    func signAndInstall(ipaURL: URL, version: String,
                        onStage: @escaping @Sendable (String) -> Void = { _ in }) async throws -> URL {
        let signedIPA = try await Task.detached(priority: .userInitiated) {
            try await Self.prepareSignedIPA(ipaURL: ipaURL, version: version, onStage: onStage)
        }.value
        onStage("正在准备系统安装确认…")
        manifestFetched = false
        payloadFetched = false
        try startServer(ipa: signedIPA, version: version)
        guard let url = URL(string: "http://127.0.0.1:\(port)/install")
        else { throw NSError(domain: "UaenaSelfSign", code: 3,
                             userInfo: [NSLocalizedDescriptionKey: "安装页地址生成失败"]) }
        return url
    }

    private nonisolated static func prepareSignedIPA(ipaURL: URL, version: String,
                                                     onStage: @escaping @Sendable (String) -> Void) async throws -> URL {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("uaena-selfsign", isDirectory: true)
        try? fm.removeItem(at: work)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let unzipDir = work.appendingPathComponent("unzipped", isDirectory: true)
        onStage("正在解包更新包…")
        // 解包失败清目录重试一次；仍失败给中文分步原因，不甩 ZipError 码。
        var unzipError: Error?
        for _ in 1...2 {
            do {
                try? fm.removeItem(at: unzipDir)
                try Zip.unzipFile(ipaURL, destination: unzipDir, overwrite: true, password: nil)
                unzipError = nil; break
            } catch { unzipError = error }
        }
        if let unzipError {
            throw NSError(domain: "UaenaSelfSign", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "解包失败：更新包可能下载不完整（\(unzipError.localizedDescription)），请重试更新"])
        }
        let payload = unzipDir.appendingPathComponent("Payload")
        guard let appName = try fm.contentsOfDirectory(atPath: payload.path).first(where: { $0.hasSuffix(".app") })
        else { throw NSError(domain: "UaenaSelfSign", code: 1,
                             userInfo: [NSLocalizedDescriptionKey: "IPA 里找不到应用"]) }
        let appURL = payload.appendingPathComponent(appName)
        // 权限收紧：内嵌签名只能更新音乐软件本身，校验 Bundle ID 才签，
        // 不能签别的 IPA、不能导出滥用。分享给别人也是各自导自己的证书、只能更新本软件。
        let info = NSDictionary(contentsOf: appURL.appendingPathComponent("Info.plist"))
        guard info?["CFBundleIdentifier"] as? String == "app.uaena.music" else {
            throw NSError(domain: "UaenaSelfSign", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "不是 Uaena Music 官方更新包，已拒绝签名"])
        }
        onStage("正在用你的证书签名…")
        let ok: Bool = await withCheckedContinuation { cont in
            _ = Zsign.sign(appPath: appURL.path,
                           provisionPath: UaenaCertStore.provision.path,
                           p12Path: UaenaCertStore.p12.path,
                           p12Password: UaenaCertStore.password,
                           entitlementsPath: "",
                           removeProvision: false) { cont.resume(returning: $0) }
        }
        guard ok else { throw NSError(domain: "UaenaSelfSign", code: 2,
                                      userInfo: [NSLocalizedDescriptionKey: "签名失败，请检查证书与密码"]) }
        onStage("正在打包签名后的安装包…")
        let signedIPA = work.appendingPathComponent("Uaena-\(version)-signed.ipa")
        do {
            try Zip.zipFiles(paths: [payload], zipFilePath: signedIPA, password: nil, progress: nil)
        } catch {
            throw NSError(domain: "UaenaSelfSign", code: 6, userInfo: [
                NSLocalizedDescriptionKey: "打包失败：\(error.localizedDescription)，请重试更新"])
        }
        return signedIPA
    }

    /// 半本地服务器：纯 HTTP 绑 0.0.0.0，取包地址用 127.0.0.1 回环；
    /// 清单走 api.palera.in/genPlist 可信 HTTPS 生成。
    private func startServer(ipa: URL, version: String) throws {
        server?.shutdown()
        var env = try Environment.detect()
        try LoggingSystem.bootstrap(from: &env)
        let app = Application(env)
        app.threadPool = .init(numberOfThreads: 1)
        app.http.server.configuration.hostname = "127.0.0.1"
        app.http.server.configuration.address = .hostname("0.0.0.0", port: port)
        app.http.server.configuration.port = port
        // 清单 HTTPS 托管生成：只发包名/应用名/版本/本地取包地址。
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = "api.palera.in"
        comps.path = "/genPlist"
        comps.queryItems = [
            .init(name: "bundleid", value: "app.uaena.music"),
            .init(name: "name", value: "Uaena Music"),
            .init(name: "version", value: version),
            .init(name: "fetchurl", value: "http://127.0.0.1:\(port)/app.ipa"),
        ]
        let manifestURL = comps.url?.absoluteString ?? ""
        // 清单地址自带 ? 与 &，整体百分号编码防系统截断。
        let encoded = manifestURL.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? manifestURL
        let itms = "itms-services://?action=download-manifest&url=\(encoded)"
        app.get("install") { _ in
            Response(status: .ok, headers: ["Content-Type": "text/html; charset=utf-8"],
                     body: .init(string: "<html><head><meta charset=\"utf-8\"></head>"
                        + "<body style=\"background:#111;color:#fff;text-align:center;padding-top:40vh;font-family:-apple-system\">"
                        + "<p>正在弹出系统安装确认…</p>"
                        + "<p><a style=\"color:#ff5a5a;font-size:20px\" href=\"\(itms)\">没有弹出？点这里安装</a></p>"
                        + "<script>window.location=\"\(itms)\"</script></body></html>"))
        }
        app.get("app.ipa") { req in
            Task { @MainActor in UaenaSelfSigner.shared.payloadFetched = true }
            return req.fileio.streamFile(at: ipa.path)
        }
        try app.server.start()
        server = app
    }

    /// 本机局域网 IPv4（Wi-Fi en0 优先，其次蜂窝 pdp_ip0）。
    private nonisolated static func localAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var fallback: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let interface = current.pointee
            if interface.ifa_addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(interface.ifa_addr,
                               socklen_t(interface.ifa_addr.pointee.sa_len),
                               &hostname, socklen_t(hostname.count),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    let address = String(cString: hostname)
                    if name == "en0" { return address }
                    if name == "pdp_ip0" { fallback = address }
                }
            }
            ptr = interface.ifa_next
        }
        return fallback
    }
}

/// 设置页证书导入：p12 + 描述文件 + 密码，只存手机本地。
/// 文件选择走 App 统一的 UIKit 选择器（FilePicker）并放宽到所有文件：
/// SwiftUI fileImporter + [.data] 会把 .p12/.mobileprovision 灰掉点不了
/// （机主 2026-12-14 真机反馈），且靠状态回传选的是哪一类容易在
/// 选择器关闭时被清掉。选完按扩展名自动归位，选错槽位也能纠正。
struct UaenaCertImportSection: SwiftUI.View {
    @StateObject private var picker = FilePicker()
    @State private var p12Data: Data?
    @State private var provisionData: Data?
    @State private var p12Name: String?
    @State private var provisionName: String?
    @State private var password = ""
    @State private var message: String?
    @State private var imported = UaenaCertStore.isImported
    @State private var expiry: UaenaCertStore.ExpiryInfo?

    enum PickKind { case p12, provision }

    var body: some SwiftUI.View {
        Section {
            if imported {
                Label("证书已导入，更新将自动签名安装", systemImage: "checkmark.seal.fill")
                expiryRows
            }
            Button(p12Name.map { "p12 已选择：\($0)（点按重选）" } ?? "选择 p12 证书文件") { pick(.p12) }
            Button(provisionName.map { "描述文件已选择：\($0)（点按重选）" } ?? "选择描述文件（mobileprovision）") { pick(.provision) }
            SecureField("证书密码", text: $password)
            Button("保存证书（只存手机本地）") { save() }
                .disabled(p12Data == nil || provisionData == nil)
            if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
        } header: {
            Text("自更新签名证书")
        } footer: {
            Text("证书只导入一次、只存在这台手机上，密码存钥匙串。之后点「立即更新」自动下载、自动签名，只需点一下系统安装确认。")
        }
        .onAppear { refreshExpiry() }
    }

    /// 有效期展示：到期日期 + 剩余天数，14 天内标红、过期明确提示。
    @ViewBuilder
    private var expiryRows: some SwiftUI.View {
        if let expiry {
            let days = expiry.daysRemaining
            let urgent = days <= 14
            LabeledContent("证书到期") {
                Text(expiry.expirationDate.formatted(
                    .dateTime.year().month().day()))
            }
            LabeledContent("剩余有效期") {
                Text(days < 0 ? "已过期 \(-days) 天，请重新导入证书"
                     : days == 0 ? "今天到期，请尽快重新导入证书"
                     : "还有 \(days) 天")
                    .foregroundStyle(urgent ? Color.red : Color.secondary)
                    .fontWeight(urgent ? .semibold : .regular)
            }
            if let team = expiry.teamName {
                LabeledContent("团队", value: team)
                    .foregroundStyle(.secondary)
            }
            if let app = expiry.appIDName {
                LabeledContent("描述文件", value: app)
                    .foregroundStyle(.secondary)
            }
        } else {
            Text("证书有效期读取失败，重新导入证书后可显示到期时间。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func refreshExpiry() {
        expiry = imported ? UaenaCertStore.expiryInfo() : nil
    }

    private func pick(_ kind: PickKind) {
        // .item 放行所有文件，避免 p12/mobileprovision 被类型过滤灰掉。
        picker.present([.item, .data], asCopy: true) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                    message = "没读到文件内容，换个位置再选一次。"
                    return
                }
                let ext = url.pathExtension.lowercased()
                // 按扩展名归位：点错槽位也自动放对。
                let target: PickKind = ext == "mobileprovision" ? .provision
                    : (ext == "p12" || ext == "pfx") ? .p12 : kind
                if target == .p12 { p12Data = data; p12Name = url.lastPathComponent }
                else { provisionData = data; provisionName = url.lastPathComponent }
                message = nil
            case .failure(let error):
                message = "选择文件失败：\(error.localizedDescription)"
            }
        }
    }

    private func save() {
        guard let p12Data, let provisionData else { return }
        do {
            try UaenaCertStore.save(p12Data: p12Data, provisionData: provisionData, password: password)
            imported = true
            refreshExpiry()
            message = "已保存。之后更新全自动。"
        } catch {
            message = "保存失败：\(error.localizedDescription)"
        }
    }
}
#endif
