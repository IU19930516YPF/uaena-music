import SwiftUI
import UniformTypeIdentifiers
import WebKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// What plugins may show: a web page for signing in, a file picker, a toast,
/// and an external link (`uaena.ui`, `uaena.files.pick`). Each is shown with the
/// plugin's name, so the user knows who asked.
@MainActor
final class PluginInterface: ObservableObject, PluginInterfaceServices {
    static let shared = PluginInterface()

    @Published var webSession: PluginWebSession?
    @Published var pageSession: PluginPageSession?
    #if os(iOS)
    private let picker = FilePicker()
    #endif

    private init() {}

    func install() { PluginServices.interface = self }

    func openWebSession(_ request: PluginWebSessionRequest, plugin: PluginManifest) async throws -> PluginWebSessionResult {
        // One page at a time; a new request ends the previous one.
        webSession?.finish(.failure(CancellationError()))
        let session = PluginWebSession(request: request, pluginName: plugin.name.localized)
        webSession = session
        defer { if webSession === session { webSession = nil } }
        return try await session.run()
    }

    func openPage(_ request: PluginPageRequest, plugin: PluginManifest, directory: URL) async throws -> any PluginPageHandle {
        let page = PluginPageSession(request: request, pluginName: plugin.name.localized, directory: directory, interface: self)
        try await page.load()
        return page
    }

    func openExternal(_ url: URL) {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }

    func toast(_ text: String, plugin: PluginManifest) {
        ToastCenter.shared.show("\(plugin.name.localized)：\(text.prefix(200))")
    }

    func pickFile(types: [String], plugin: PluginManifest) async throws -> URL? {
        let contentTypes = types.compactMap { UTType(filenameExtension: $0) ?? UTType($0) }
        let allowed = contentTypes.isEmpty ? [UTType.item] : contentTypes
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.allowedContentTypes = allowed
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = String(localized: "「\(plugin.name.localized)」请求选择一个文件")
        return await withCheckedContinuation { continuation in
            panel.begin { response in continuation.resume(returning: response == .OK ? panel.url : nil) }
        }
        #else
        return try await withCheckedThrowingContinuation { continuation in
            picker.present(allowed, asCopy: true) { result in
                switch result {
                case .success(let urls): continuation.resume(returning: urls.first)
                case .failure(let error) where (error as NSError).code == NSUserCancelledError: continuation.resume(returning: nil)
                case .failure(let error): continuation.resume(throwing: error)
                }
            }
        }
        #endif
    }
}

/// One plugin sign-in page: an isolated web view whose cookies go back to the
/// plugin once the page reaches the address or sets the cookie it waits for.
@MainActor
final class PluginWebSession: NSObject, ObservableObject, Identifiable, WKNavigationDelegate, WKHTTPCookieStoreObserver {
    let id = UUID()
    let request: PluginWebSessionRequest
    let pluginName: String
    let webView: WKWebView
    @Published private(set) var address = ""
    @Published private(set) var isLoading = false
    private var continuation: CheckedContinuation<PluginWebSessionResult, Error>?
    private var finished = false

    init(request: PluginWebSessionRequest, pluginName: String) {
        self.request = request
        self.pluginName = pluginName
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.customUserAgent = request.userAgent
        webView.navigationDelegate = self
        configuration.websiteDataStore.httpCookieStore.add(self)
    }

    var title: String { request.title ?? String(localized: "\(pluginName) 登录") }

    func run() async throws -> PluginWebSessionResult {
        let store = webView.configuration.websiteDataStore.httpCookieStore
        for cookie in request.cookies {
            guard let name = cookie["name"], let value = cookie["value"] else { continue }
            var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .path: cookie["path"] ?? "/"]
            properties[.domain] = cookie["domain"] ?? request.url.host ?? ""
            if let made = HTTPCookie(properties: properties) { await store.setCookie(made) }
        }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            webView.load(URLRequest(url: request.url))
        }
    }

    func cancel() { finish(.failure(CancellationError())) }

    func finish(_ result: Result<PluginWebSessionResult, Error>) {
        guard !finished else { return }
        finished = true
        webView.configuration.websiteDataStore.httpCookieStore.remove(self)
        webView.stopLoading()
        continuation?.resume(with: result)
        continuation = nil
    }

    private func complete() {
        guard !finished else { return }
        let url = webView.url?.absoluteString ?? request.url.absoluteString
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            let list = cookies.map { cookie in
                ["name": cookie.name, "value": cookie.value, "domain": cookie.domain, "path": cookie.path]
            }
            Task { @MainActor in self?.finish(.success(PluginWebSessionResult(url: url, cookies: list))) }
        }
    }

    // MARK: WKNavigationDelegate

    nonisolated func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        let address = navigationAction.request.url?.absoluteString ?? ""
        let reached = await MainActor.run { request.finishURLPrefixes.contains { !$0.isEmpty && address.hasPrefix($0) } }
        if reached {
            await MainActor.run { complete() }
            return .cancel
        }
        return .allow
    }

    nonisolated func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        Task { @MainActor in
            address = webView.url?.host ?? ""
            isLoading = true
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in isLoading = false }
    }

    // MARK: WKHTTPCookieStoreObserver

    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        cookieStore.getAllCookies { cookies in
            let names = Set(cookies.filter { !$0.value.isEmpty }.map(\.name))
            Task { @MainActor [weak self] in
                guard let self, !self.request.finishCookies.isEmpty,
                      self.request.finishCookies.contains(where: names.contains) else { return }
                self.complete()
            }
        }
    }
}

struct PluginWebSessionView: View {
    @ObservedObject var session: PluginWebSession

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Theme.Spacing.component) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.title).font(Theme.Typography.sectionTitle)
                    Text(session.address.isEmpty ? String(localized: "由插件「\(session.pluginName)」打开") : session.address)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if session.isLoading { ProgressView().controlSize(.small) }
                Button("取消") { session.cancel() }
            }
            .padding(Theme.Layout.contentInset)
            PluginWebBrowser(webView: session.webView)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #if os(macOS)
        .frame(minWidth: 760, minHeight: 600)
        #endif
    }
}

#if os(macOS)
private struct PluginWebBrowser: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#else
private struct PluginWebBrowser: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#endif

/// One isolated page a plugin drives (`uaena.ui.openPage`): hidden until the
/// plugin shows it (a platform verification step only the user can complete).
/// Navigation stays on the plugin's declared hosts; the page may reach its
/// declared fetch hosts through the `codaFetch` bridge (same cookie jar),
/// which is how platform security components call their cross-origin APIs.
@MainActor
final class PluginPageSession: NSObject, ObservableObject, Identifiable, PluginPageHandle, WKNavigationDelegate {
    let id = UUID()
    let request: PluginPageRequest
    let pluginName: String
    let directory: URL
    let webView: WKWebView
    @Published private(set) var title: String
    @Published private(set) var isLoading = false
    private weak var interface: PluginInterface?
    private var bridge: PluginPageBridge?
    private var loadContinuation: CheckedContinuation<Void, Error>?
    private var closed = false
    private var lost = false
    #if os(iOS)
    private var presentedController: UIViewController?
    #endif

    init(request: PluginPageRequest, pluginName: String, directory: URL, interface: PluginInterface) {
        self.request = request
        self.pluginName = pluginName
        self.directory = directory
        self.interface = interface
        title = String(localized: "\(pluginName) 安全验证")
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // A real viewport even while hidden: platform security components
        // fingerprint innerWidth/innerHeight and lay out against it.
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
        super.init()
        // The passport flows these pages run are the platform's PC web flows.
        webView.customUserAgent = PluginRuntime.defaultUserAgent
        webView.navigationDelegate = self
        let bridge = PluginPageBridge(page: self)
        self.bridge = bridge
        configuration.userContentController.addScriptMessageHandler(bridge, contentWorld: .page, name: "codaFetch")
    }

    private func allows(host: String) -> Bool {
        let host = host.lowercased()
        return request.allowedHosts.contains { pattern in
            let pattern = pattern.lowercased()
            if pattern == "*" { return true }
            if pattern.hasPrefix("*.") {
                let base = String(pattern.dropFirst(2))
                return host == base || host.hasSuffix("." + base)
            }
            return host == pattern
        }
    }

    func load() async throws {
        guard !closed else { throw PluginError.host("cancelled", "Page is closed") }
        lost = false
        try await withCheckedThrowingContinuation { continuation in
            loadContinuation?.resume(throwing: PluginError.host("cancelled", "Page reload superseded"))
            loadContinuation = continuation
            isLoading = true
            RunLog.info(.plugin, "openPage 加载 \(request.url.host ?? "?")（\(pluginName)）")
            webView.load(URLRequest(url: request.url))
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard let self, self.loadContinuation != nil else { return }
                self.finishLoad(.failure(PluginError.host("network", "Page load timed out")))
            }
        }
    }

    private func finishLoad(_ result: Result<Void, Error>) {
        isLoading = false
        loadContinuation?.resume(with: result)
        loadContinuation = nil
    }

    func evaluate(script: String, arguments: [String: Any]) async throws -> Any {
        guard !closed else { throw PluginError.host("cancelled", "Page is closed") }
        guard !lost else { throw PluginError.host("page-lost", "Page process ended") }
        do {
            let value = try await webView.callAsyncJavaScript(script, arguments: arguments, in: nil, contentWorld: .page)
            return value ?? NSNull()
        } catch {
            if closed { throw PluginError.host("cancelled", "Page is closed") }
            if lost { throw PluginError.host("page-lost", "Page process ended") }
            let nsError = error as NSError
            if nsError.domain == WKError.errorDomain,
               nsError.code == WKError.Code.webContentProcessTerminated.rawValue {
                lost = true
                throw PluginError.host("page-lost", "Page process ended")
            }
            let message = (nsError.userInfo["WKJavaScriptExceptionMessage"] as? String) ?? nsError.localizedDescription
            RunLog.warning(.plugin, "openPage 脚本错误（\(pluginName)）：\(String(message.prefix(200)))")
            throw PluginError.host("script", String(message.prefix(300)))
        }
    }

    func runScriptFile(_ relativePath: String) async throws {
        let parts = relativePath.split(separator: "/").map(String.init)
        guard !parts.isEmpty, !parts.contains(".."), !relativePath.hasPrefix("/") else {
            throw PluginError.host("invalid-argument", "Bad script path")
        }
        let url = parts.reduce(directory) { $0.appendingPathComponent($1) }
        guard let script = try? String(contentsOf: url, encoding: .utf8) else {
            throw PluginError.host("script", "Bundled script not found: \(relativePath)")
        }
        _ = try await evaluate(script: script, arguments: [:])
    }

    func cookies() async -> [[String: String]] {
        await withCheckedContinuation { continuation in
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                continuation.resume(returning: cookies.map {
                    ["name": $0.name, "value": $0.value, "domain": $0.domain, "path": $0.path]
                })
            }
        }
    }

    func show(title: String?) async {
        if let title, !title.isEmpty { self.title = title }
        #if os(iOS)
        // Present from the topmost view controller, not as a SwiftUI sheet on
        // the root view: the login sheet is already presented when a platform
        // asks for its verification page (Qishui 2046), and a second sheet on
        // the root is silently dropped — the user then waits forever on
        // "已扫码" while the verification waits unseen.
        guard presentedController == nil else { return }
        let host = UIHostingController(rootView: PluginPageSessionView(page: self))
        host.modalPresentationStyle = .pageSheet
        host.isModalInPresentation = true
        if let presenter = Self.topmostViewController() {
            presentedController = host
            RunLog.info(.plugin, "openPage 显示验证页（\(pluginName)）")
            presenter.present(host, animated: true)
            return
        }
        RunLog.warning(.plugin, "openPage 无可用呈现层级，回退根 sheet（\(pluginName)）")
        interface?.pageSession = self
        #else
        interface?.pageSession = self
        #endif
    }

    #if os(iOS)
    private static func topmostViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? scenes.flatMap(\.windows).first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
    #endif

    func hide() async {
        #if os(iOS)
        if let presentedController {
            self.presentedController = nil
            presentedController.dismiss(animated: true)
        }
        #endif
        if interface?.pageSession === self { interface?.pageSession = nil }
    }

    /// The user dismissed the shown page: let the page's own flow settle.
    func dismissFromUser() {
        webView.evaluateJavaScript("window.dispatchEvent(new Event('coda:dismiss'))", completionHandler: nil)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            await self?.hide()
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        finishLoad(.failure(PluginError.host("cancelled", "Page is closed")))
        #if os(iOS)
        presentedController?.dismiss(animated: true)
        presentedController = nil
        #endif
        if interface?.pageSession === self { interface?.pageSession = nil }
        webView.stopLoading()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "codaFetch", contentWorld: .page)
        bridge = nil
    }

    /// The `codaFetch` bridge: https only, exact declared fetch hosts, the
    /// page's cookie jar in both directions.
    func bridgeFetch(_ message: [String: Any]) async -> [String: Any] {
        func failure(_ text: String) -> [String: Any] { ["status": 0, "headers": [:], "body": "", "error": text] }
        guard !closed, let address = message["url"] as? String, let url = URL(string: address),
              url.scheme?.lowercased() == "https", let host = url.host?.lowercased(),
              request.fetchHosts.contains(host) else {
            RunLog.warning(.plugin, "openPage 桥接拦截（\(pluginName)）：\(URL(string: message["url"] as? String ?? "")?.host ?? "无主机")")
            return failure("bridge target not allowed")
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = (message["method"] as? String ?? "GET").uppercased()
        urlRequest.timeoutInterval = 30
        for (field, value) in message["headers"] as? [String: Any] ?? [:] {
            guard !["host", "cookie", "content-length"].contains(field.lowercased()) else { continue }
            urlRequest.setValue("\(value)", forHTTPHeaderField: field)
        }
        if let userAgent = message["userAgent"] as? String,
           urlRequest.value(forHTTPHeaderField: "User-Agent") == nil {
            urlRequest.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        if let body = message["body"] as? String { urlRequest.httpBody = Data(body.utf8) }
        let store = webView.configuration.websiteDataStore.httpCookieStore
        let jar = await withCheckedContinuation { continuation in
            store.getAllCookies { continuation.resume(returning: $0) }
        }
        let matching = jar.filter { cookie in
            let domain = cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain
            return (host == domain || host.hasSuffix("." + domain)) && url.path.hasPrefix(cookie.path)
        }
        if !matching.isEmpty {
            urlRequest.setValue(matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; "),
                                forHTTPHeaderField: "Cookie")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration,
                                 delegate: PluginPageRedirectGuard(hosts: request.fetchHosts), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.data(for: urlRequest)
            guard let http = response as? HTTPURLResponse else { return failure("bad response") }
            if let finalURL = http.url,
               let setCookies = http.allHeaderFields["Set-Cookie"] as? String {
                for cookie in HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": setCookies], for: finalURL) {
                    await store.setCookie(cookie)
                }
            }
            var headers: [String: String] = [:]
            for (field, value) in http.allHeaderFields { headers["\(field)"] = "\(value)" }
            RunLog.info(.plugin, "openPage 桥接 \(host) → \(http.statusCode)")
            return ["status": http.statusCode, "headers": headers,
                    "body": String(decoding: data, as: UTF8.self),
                    "url": http.url?.absoluteString ?? address]
        } catch {
            RunLog.warning(.plugin, "openPage 桥接失败 \(host)：\(error.localizedDescription.prefix(120))")
            return failure(error.localizedDescription)
        }
    }

    // MARK: WKNavigationDelegate

    nonisolated func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url else { return .cancel }
        if ["about", "blob", "data", "javascript"].contains(url.scheme?.lowercased() ?? "") { return .allow }
        // Only the main frame is confined to the declared hosts. Subframes
        // belong to the platform's own components (security/verification
        // iframes on their CDNs); cancelling them breaks the component
        // without protecting anything the main frame could not already do.
        guard navigationAction.targetFrame?.isMainFrame ?? true else {
            return url.scheme?.lowercased() == "https" ? .allow : .cancel
        }
        let allowed = await MainActor.run {
            url.scheme?.lowercased() == "https" && (url.host.map { self.allows(host: $0) } ?? false)
        }
        if !allowed {
            await MainActor.run {
                RunLog.warning(.plugin, "openPage 导航拦截（\(pluginName)）：\(url.host ?? url.scheme ?? "?")")
            }
        }
        return allowed ? .allow : .cancel
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            RunLog.info(.plugin, "openPage 加载完成 \(webView.url?.host ?? "?")")
            finishLoad(.success(()))
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in finishLoad(.failure(PluginError.host("network", error.localizedDescription))) }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in
            RunLog.warning(.plugin, "openPage 加载失败（\(pluginName)）：\(error.localizedDescription.prefix(160))")
            finishLoad(.failure(PluginError.host("network", error.localizedDescription)))
        }
    }

    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Task { @MainActor in
            lost = true
            finishLoad(.failure(PluginError.host("page-lost", "Page process ended")))
        }
    }
}

/// Forwards `codaFetch` messages to the page; the reply is the fetch result.
private final class PluginPageBridge: NSObject, WKScriptMessageHandlerWithReply, @unchecked Sendable {
    private weak var page: PluginPageSession?

    init(page: PluginPageSession) { self.page = page }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) async -> (Any?, String?) {
        guard let page, let body = message.body as? [String: Any] else { return (nil, "bridge unavailable") }
        return (await page.bridgeFetch(body), nil)
    }
}

/// Bridge redirects stay on the declared fetch hosts.
private final class PluginPageRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let hosts: [String]
    init(hosts: [String]) { self.hosts = hosts }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard let url = request.url, url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), hosts.contains(host) else { return nil }
        return request
    }
}

struct PluginPageSessionView: View {
    @ObservedObject var page: PluginPageSession

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Theme.Spacing.component) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(page.title).font(Theme.Typography.sectionTitle)
                    Text(String(localized: "由插件「\(page.pluginName)」打开"))
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if page.isLoading { ProgressView().controlSize(.small) }
                Button("取消") { page.dismissFromUser() }
                    .contentShape(Rectangle())
            }
            .padding(Theme.Layout.contentInset)
            PluginWebBrowser(webView: page.webView)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #if os(macOS)
        .frame(minWidth: 760, minHeight: 600)
        #endif
    }
}

/// Hosts plugin pages on the main window.
struct PluginInterfaceHost: ViewModifier {
    @ObservedObject private var interface = PluginInterface.shared

    func body(content: Content) -> some View {
        content
            .onAppear { interface.install() }
            .sheet(item: Binding(get: { interface.webSession }, set: { if $0 == nil { interface.webSession?.cancel() } })) { session in
                PluginWebSessionView(session: session)
                    .interactiveDismissDisabled()
            }
            .sheet(item: Binding(get: { interface.pageSession }, set: { if $0 == nil { interface.pageSession?.dismissFromUser() } })) { page in
                PluginPageSessionView(page: page)
                    .interactiveDismissDisabled()
            }
    }
}
