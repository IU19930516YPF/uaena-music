import SwiftUI
#if os(iOS)
import WebKit
#endif
import Security

// 喜马拉雅账号（相声专区）：官方移动登录页手机号验证码登录，
// 登录 Cookie 只存 Keychain，只发往 *.ximalaya.com 官方接口；
// 相声数据与播放地址全部走喜马拉雅官方接口，付费专辑按账号权益，
// 不走第三方解析。凭据不打印、不外发。

@MainActor
final class UaenaXimalayaAccount: ObservableObject {
    static let shared = UaenaXimalayaAccount()
    @Published private(set) var nickname: String?
    var isLoggedIn: Bool { cookieHeader != nil }
    private(set) var cookieHeader: String?

    private let service = "app.uaena.music.ximalaya"
    private init() {
        cookieHeader = keychainRead("cookie")
        nickname = keychainRead("nickname")
    }

    func save(cookieHeader: String, nickname: String?) {
        self.cookieHeader = cookieHeader
        self.nickname = nickname
        keychainWrite("cookie", cookieHeader)
        if let nickname { keychainWrite("nickname", nickname) }
    }

    func logout() {
        cookieHeader = nil
        nickname = nil
        keychainDelete("cookie"); keychainDelete("nickname")
        #if os(iOS)
        Task {
            let store = WKWebsiteDataStore.default()
            let cookies = await store.httpCookieStore.allCookies()
            for cookie in cookies where cookie.domain.contains("ximalaya.com") {
                await store.httpCookieStore.deleteCookie(cookie)
            }
        }
        #endif
    }

    /// 带登录态打官方接口；关 Cookie 管理防 URLSession 覆盖手工 Cookie 头。
    func officialJSON(_ url: URL) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        request.setValue("https://m.ximalaya.com/", forHTTPHeaderField: "Referer")
        if let cookieHeader, url.host?.hasSuffix("ximalaya.com") == true {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        let (data, _) = try await URLSession(configuration: config).data(for: request)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.cannotParseResponse)
        }
        return root
    }

    // MARK: Keychain
    private func keychainRead(_ key: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: key,
            kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    private func keychainWrite(_ key: String, _ value: String) {
        keychainDelete(key)
        let attrs: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: key,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            kSecValueData as String: Data(value.utf8)]
        SecItemAdd(attrs as CFDictionary, nil)
    }
    private func keychainDelete(_ key: String) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: key]
        SecItemDelete(query as CFDictionary)
    }
}

/// 相声页/设置共用的喜马拉雅账号行：未登录点登录，已登录显示昵称与退出。
struct UaenaXimalayaAccountRow: View {
    @ObservedObject private var account = UaenaXimalayaAccount.shared
    @State private var showLogin = false
    @State private var confirmLogout = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "person.crop.circle")
                .font(.system(size: 26)).foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 3) {
                Text(account.isLoggedIn ? (account.nickname ?? "喜马拉雅已登录") : "登录喜马拉雅")
                    .font(.system(size: 17, weight: .semibold))
                Text(account.isLoggedIn ? "相声走官方接口，付费专辑按账号权益播放"
                                         : "手机号验证码登录官网，付费专辑按账号权益播放")
                    .font(.system(size: 14)).foregroundStyle(.secondary)
            }
            Spacer()
            if account.isLoggedIn {
                Button("退出登录", role: .destructive) { confirmLogout = true }
                    .font(.system(size: 15))
            } else {
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if !account.isLoggedIn { showLogin = true } }
        .sheet(isPresented: $showLogin) { UaenaXimalayaLoginSheet() }
        .confirmationDialog("退出喜马拉雅登录？", isPresented: $confirmLogout) {
            Button("退出登录", role: .destructive) { account.logout() }
            Button("取消", role: .cancel) {}
        }
    }
}

#if os(iOS)
/// 官方移动登录页（手机号验证码）；轮询登录 Cookie 并用官方用户信息接口核实。
struct UaenaXimalayaLoginSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var status = "在喜马拉雅官方页面用手机号验证码登录，登录后自动完成"
    @State private var checking = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text(status).font(.system(size: 14)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).padding(10)
                UaenaXimalayaWebView()
            }
            .navigationTitle("登录喜马拉雅")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("我已登录") { Task { await check(manual: true) } }
                }
            }
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    if await check(manual: false) { break }
                }
            }
        }
    }

    @discardableResult
    private func check(manual: Bool) async -> Bool {
        guard !checking else { return false }
        checking = true; defer { checking = false }
        let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
            .filter { $0.domain.contains("ximalaya.com") && !$0.value.isEmpty }
        let hasToken = cookies.contains {
            let name = $0.name.lowercased()
            return name.contains("token") || name == "1&_token" || name.contains("session")
        }
        guard hasToken else {
            if manual { status = "还没检测到登录，请在官方页面完成手机号验证码登录" }
            return false
        }
        let header = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        // 官方用户信息接口核实昵称；核实不到也先保存登录态。
        var nickname: String?
        let account = UaenaXimalayaAccount.shared
        account.save(cookieHeader: header, nickname: nil)
        if let url = URL(string: "https://www.ximalaya.com/revision/my/getCurrentUserInfo"),
           let root = try? await account.officialJSON(url) {
            let data = (root["data"] as? [String: Any]) ?? root
            nickname = (data["nickname"] as? String) ?? (data["nickName"] as? String)
            if let nickname { account.save(cookieHeader: header, nickname: nickname) }
        }
        status = "登录成功"
        dismiss()
        return true
    }
}

private struct UaenaXimalayaWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView()
        webView.customUserAgent =
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        if let url = URL(string: "https://m.ximalaya.com/login") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#else
struct UaenaXimalayaLoginSheet: View {
    var body: some View { Text("请在 iPhone/iPad 上登录喜马拉雅").padding() }
}
#endif
