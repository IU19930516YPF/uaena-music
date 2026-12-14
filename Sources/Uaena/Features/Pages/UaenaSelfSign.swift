// Uaena 内置自签名（机主个人使用）：证书只导入一次存手机本地（密码钥匙串），
// 点「立即更新」后自动下载、自动签名、本地 HTTPS 服务器 + itms-services 弹系统安装确认。
// 签名核心 Zsign、本地服务器做法源自开源 Feather（GPL-3.0）同类机制。
#if os(iOS)
import Foundation
import Security
import SwiftUI
import UniformTypeIdentifiers
import Vapor
import NIOSSL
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
        FileManager.default.fileExists(atPath: p12.path)
            && FileManager.default.fileExists(atPath: provision.path)
    }
    static func save(p12Data: Data, provisionData: Data, password: String) throws {
        try p12Data.write(to: p12, options: .completeFileProtection)
        try provisionData.write(to: provision, options: .completeFileProtection)
        Keychain.set(password)
    }
    static var password: String { Keychain.get() ?? "" }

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

    /// 下载好的 IPA → 解包 → 证书签名 → 打包 → 本地服务器 → 系统安装确认。
    func signAndInstall(ipaURL: URL, version: String) async throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("uaena-selfsign", isDirectory: true)
        try? fm.removeItem(at: work)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let unzipDir = work.appendingPathComponent("unzipped", isDirectory: true)
        try Zip.unzipFile(ipaURL, destination: unzipDir, overwrite: true, password: nil)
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
        let signedIPA = work.appendingPathComponent("Uaena-\(version)-signed.ipa")
        try Zip.zipFiles(paths: [payload], zipFilePath: signedIPA, password: nil, progress: nil)
        try startServer(ipa: signedIPA, version: version)
        let host = commonName() ?? "127.0.0.1"
        let manifest = "https://\(host):\(port)/manifest.plist"
        guard let url = URL(string: "itms-services://?action=download-manifest&url=\(manifest)")
        else { throw NSError(domain: "UaenaSelfSign", code: 3) }
        await UIApplication.shared.open(url)
    }

    private func commonName() -> String? {
        guard let u = Bundle.main.url(forResource: "commonName", withExtension: "txt") else { return nil }
        return try? String(contentsOf: u, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func startServer(ipa: URL, version: String) throws {
        server?.shutdown()
        var env = try Environment.detect()
        try LoggingSystem.bootstrap(from: &env)
        let app = Application(env)
        app.threadPool = .init(numberOfThreads: 1)
        if let crt = Bundle.main.url(forResource: "server", withExtension: "crt"),
           let pem = Bundle.main.url(forResource: "server", withExtension: "pem") {
            app.http.server.configuration.tlsConfiguration = try TLSConfiguration.makeServerConfiguration(
                certificateChain: NIOSSLCertificate.fromPEMFile(crt.path).map { .certificate($0) },
                privateKey: .privateKey(try NIOSSLPrivateKey(file: pem.path, format: .pem)))
        }
        app.http.server.configuration.hostname = commonName() ?? "127.0.0.1"
        app.http.server.configuration.address = .hostname("0.0.0.0", port: port)
        app.http.server.configuration.port = port
        let host = commonName() ?? "127.0.0.1"
        let manifest: [String: Any] = ["items": [[
            "assets": [["kind": "software-package",
                        "url": "https://\(host):\(port)/app.ipa"]],
            "metadata": ["bundle-identifier": "app.uaena.music",
                         "bundle-version": version,
                         "kind": "software", "title": "Uaena Music"],
        ]]]
        let manifestData = (try? PropertyListSerialization.data(
            fromPropertyList: manifest, format: .xml, options: .zero)) ?? Data()
        app.get("manifest.plist") { _ in
            Response(status: .ok, headers: ["Content-Type": "text/xml"],
                     body: .init(data: manifestData))
        }
        app.get("app.ipa") { req in req.fileio.streamFile(at: ipa.path) }
        try app.server.start()
        server = app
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

    enum PickKind { case p12, provision }

    var body: some SwiftUI.View {
        Section {
            if imported {
                Label("证书已导入，更新将自动签名安装", systemImage: "checkmark.seal.fill")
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
            message = "已保存。之后更新全自动。"
        } catch {
            message = "保存失败：\(error.localizedDescription)"
        }
    }
}
#endif
