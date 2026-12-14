#if os(iOS)
import SafariServices
import SwiftUI
import UIKit

/// iOS in-app updater, Dopamine-style. Detects a newer GitHub release,
/// downloads the IPA with a circular progress ring, then hands it to
/// TrollStore for installation via `apple-magnifier://install?url=`.
///
/// Auto-install requires **TrollStore** (which registers the
/// `apple-magnifier` scheme and installs unsigned IPAs system-wide). On a
/// plain AltStore/SideStore sideload there is no such install primitive, so
/// the updater falls back to opening the release page for a manual reinstall.
@MainActor
final class IOSUpdater: NSObject, ObservableObject {
    static let shared = IOSUpdater()

    enum Phase {
        case idle
        case checking
        case upToDate
        case available(ReleaseChecker.Release)
        case downloading(Double)        // 0…1
        case working(String)            // 校验/解包/签名/打包/安装分步提示
        case readyToInstall(URL)        // local .ipa (non-TrollStore)
        case handedOff                  // passed to TrollStore
        case failed(String)
    }

    @Published var phase: Phase = .idle
    @Published var showSheet = false
    /// 本机证书导入状态（每台设备独立存储，iPhone 导入不等于 iPad 已导入）。
    @Published var certImported = UaenaCertStore.isImported
    /// Last release found, kept so a failed download can retry in place.
    private(set) var lastRelease: ReleaseChecker.Release?
    private var lastCheckAt: Date?

    /// Forced update: there is no "later". The sheet cannot be swiped away
    /// while an update is available or downloading; the only exits are
    /// updating, or — after a failure — closing until the next automatic
    /// re-check (launch / foreground / hourly) prompts again.
    var isDismissLocked: Bool {
        switch phase {
        case .available, .downloading, .working: return true
        default: return false
        }
    }

    /// Automatic re-check when due (foreground return, hourly loop).
    /// Throttled so quick app switches don't hammer the release API, and
    /// never interrupts a download already in flight.
    func checkIfDue(minInterval: TimeInterval = 30 * 60) {
        if case .downloading = phase { return }
        if let lastCheckAt, Date().timeIntervalSince(lastCheckAt) < minInterval { return }
        check(interactive: false)
    }

    private var downloadTask: URLSessionDownloadTask?
    private var progressContinuation: CheckedContinuation<URL, Error>?
    /// Destination filename for the current download. Set on the main actor in
    /// `download(_:)` before the task starts, then read once from the download
    /// delegate queue — the download is single-flight, so this hand-off is safe.
    nonisolated(unsafe) private var pendingDownloadFilename = "Uaena.ipa"
    /// 断点续传数据：下载中断后换镜像接着下，不从头来。
    nonisolated(unsafe) private var resumeData: Data?

    func check(interactive: Bool) {
        // Keep a network update sheet from stealing input during transition UI tests.
        if !interactive && ProcessInfo.processInfo.environment["UAENA_PLAYER_TRANSITION_DIAGNOSTICS"] == "1" { return }
        lastCheckAt = Date()
        certImported = UaenaCertStore.isImported
        phase = .checking
        if interactive { showSheet = true }
        Task {
            do {
                let latest = try await ReleaseChecker.latest()
                if ReleaseChecker.isNewer(latest) {
                    RunLog.info(.update, "\(interactive ? "手动" : "自动")检查更新：发现新版本 \(latest.version)（强制更新）")
                    lastRelease = latest
                    phase = .available(latest)
                    // Forced update: always prompt, no "later" memory.
                    showSheet = true
                } else {
                    RunLog.info(.update, "\(interactive ? "手动" : "自动")检查更新：已是最新版本 \(ReleaseChecker.currentVersion)")
                    phase = .upToDate
                    if !interactive { showSheet = false }
                }
            } catch {
                RunLog.warning(.update, "检查更新失败：\(RunLog.describe(error))")
                // Automatic checks fail silently; only a manual check or a
                // failed download surfaces the error with a retry.
                if interactive {
                    phase = .failed(error.localizedDescription)
                } else {
                    phase = .idle
                    showSheet = false
                }
            }
        }
    }

    /// Uaena签名 path: hand IPA URL to our signer, which downloads,
    /// signs with owner's certificate automatically, pops install prompt.
    func installViaUaenaSign(_ release: ReleaseChecker.Release) {
        guard let ipaURL = release.ipaURL else { openReleasePage(release); return }
        // 内置自签名优先：证书已导入则下载后自动签名安装，机主只点系统确认。
        if UaenaCertStore.isImported {
            pendingDownloadFilename = "Uaena-\(release.version).ipa"
            phase = .downloading(0)
            Task {
                do {
                    let localURL = try await downloadIPAVerified(from: ipaURL, expectedSize: release.ipaSize)
                    phase = .working("正在解包并签名…")
                    let installPage = try await UaenaSelfSigner.shared.signAndInstall(
                        ipaURL: localURL, version: release.version) { stage in
                        Task { @MainActor in self.phase = .working(stage) }
                    }
                    phase = .handedOff
                    presentInstallPage(installPage)
                    armInstallWatchdog(release: release)
                } catch {
                    RunLog.error(.update, "自更新失败：\(RunLog.describe(error))")
                    phase = .failed("自动签名安装失败：\(error.localizedDescription)，可改用「下载 IPA」")
                }
            }
            return
        }
        // 未导入证书：不跳别的软件，留在更新弹窗内直接导入
        // （证书按设备独立存储，每台设备各导入一次）。
        certImported = false
        RunLog.info(.update, "本机未导入自更新证书，留在弹窗内导入，不跳其他软件")
        phase = .available(release)
        showSheet = true
    }

    private var installWatchdog: Task<Void, Never>?

    /// 半本地安装页用 Safari 打开（页内跳转 itms-services 弹系统确认）。
    private func presentInstallPage(_ url: URL) {
        guard let scene = UIApplication.shared.connectedScenes
            .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
              let root = scene.keyWindow?.rootViewController else {
            UIApplication.shared.open(url)
            return
        }
        var presenter = root
        while let next = presenter.presentedViewController { presenter = next }
        presenter.present(SFSafariViewController(url: url), animated: true)
    }

    /// 看门狗：25 秒内系统没来取包 = 安装确认没弹出（清单走可信
    /// HTTPS 托管，本地只观察取包），先关 Safari 弹层再给中文原因
    /// 与重试/换方式，绝不无限卡在“准备”。
    private func armInstallWatchdog(release: ReleaseChecker.Release) {
        installWatchdog?.cancel()
        installWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(25))
            guard !Task.isCancelled, let self else { return }
            if !UaenaSelfSigner.shared.payloadFetched {
                // 先关掉 Safari 安装页弹层，失败提示才看得见。
                if let scene = UIApplication.shared.connectedScenes
                    .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
                   let root = scene.keyWindow?.rootViewController {
                    var top = root
                    while let next = top.presentedViewController { top = next }
                    if top is SFSafariViewController { top.dismiss(animated: true) }
                }
                phase = .failed("系统安装确认长时间没有弹出，可能是清单生成服务暂时不可用。"
                    + "请确认网络正常后点「重试更新」；仍不行可改用下方「下载 IPA」"
                    + "交给 Uaena签名或全能签安装。")
                showSheet = true
            }
        }
    }

    /// Download path: download the IPA into Documents (findable in the
    /// Files app under On My iPhone ▸ Uaena), then open the share sheet so the
    /// user can Save to Files or hand it straight to a signing app.
    func download(_ release: ReleaseChecker.Release) {
        guard let ipaURL = release.ipaURL else {
            openReleasePage(release)
            return
        }
        pendingDownloadFilename = "Uaena-\(release.version).ipa"
        phase = .downloading(0)
        Task {
            do {
                let localURL = try await downloadIPAVerified(from: ipaURL, expectedSize: release.ipaSize)
                phase = .readyToInstall(localURL)
                share(localURL)
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    func openReleasePage(_ release: ReleaseChecker.Release) {
        UIApplication.shared.open(release.url)
    }

    // MARK: - Download (non-TrollStore fallback)

    /// 下载完整性校验：大小与 release 资产一致且 zip 头正确才算好，
    /// 不一致自动重下（最多 3 次）。0.6.21 真机 ZipError 错误0 即
    /// 下载文件不完整/临时文件被回收后直接解包所致。
    private func downloadIPAVerified(from url: URL, expectedSize: Int64?) async throws -> URL {
        var lastError: Error?
        // 多镜像：直连失败自动换加速镜像重下（断点续传接着下）。
        let mirrors = [url,
                       URL(string: "https://ghfast.top/" + url.absoluteString),
                       URL(string: "https://gh-proxy.com/" + url.absoluteString)]
            .compactMap { $0 }
        for attempt in 1...3 {
            do {
                phase = .downloading(0)
                let local = try await downloadIPA(from: mirrors[min(attempt - 1, mirrors.count - 1)])
                phase = .working("正在校验下载包…")
                let size = (try? FileManager.default.attributesOfItem(atPath: local.path)[.size] as? NSNumber)?.int64Value ?? 0
                if let expectedSize, expectedSize > 0, size != expectedSize {
                    throw NSError(domain: "UaenaUpdate", code: 10, userInfo: [
                        NSLocalizedDescriptionKey: "下载校验失败：包大小 \(size) 与官方 \(expectedSize) 不一致（第 \(attempt) 次）"])
                }
                let head = (try? FileHandle(forReadingFrom: local).read(upToCount: 2)) ?? nil
                guard head == Data([0x50, 0x4B]) else { // "PK"
                    throw NSError(domain: "UaenaUpdate", code: 11, userInfo: [
                        NSLocalizedDescriptionKey: "下载校验失败：文件不是完整的安装包（第 \(attempt) 次）"])
                }
                RunLog.info(.update, "更新包下载校验通过：\(size) 字节")
                return local
            } catch {
                lastError = error
                RunLog.warning(.update, "更新包下载第 \(attempt) 次失败：\(RunLog.describe(error))")
            }
        }
        throw lastError ?? URLError(.cannotLoadFromNetwork)
    }

    private func downloadIPA(from url: URL) async throws -> URL {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        return try await withCheckedThrowingContinuation { continuation in
            progressContinuation = continuation
            let task = resumeData.map { session.downloadTask(withResumeData: $0) }
                ?? session.downloadTask(with: url)
            downloadTask = task
            task.resume()
        }
    }

    /// Present the system share sheet for the downloaded IPA. This offers both
    /// "Save to Files" and "Copy to <app>" for any installed signing tool
    /// (全能签 / ESign / AltStore / Sideloadly …) that registers as an `.ipa`
    /// document handler — the direct import path requested in #50. Re-invokable
    /// from the "导入到签名工具" button in the sheet.
    func share(_ url: URL) {
        guard let scene = UIApplication.shared.connectedScenes
            .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
              let root = scene.keyWindow?.rootViewController else { return }
        // Present on top of whatever is frontmost (the update sheet is itself a
        // presented controller).
        var presenter = root
        while let next = presenter.presentedViewController { presenter = next }
        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        // iPad requires a popover anchor.
        if let pop = activity.popoverPresentationController {
            pop.sourceView = presenter.view
            pop.sourceRect = CGRect(x: presenter.view.bounds.midX,
                                    y: presenter.view.bounds.midY, width: 0, height: 0)
            pop.permittedArrowDirections = []
        }
        presenter.present(activity, animated: true)
    }
}

extension IOSUpdater: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64,
                                totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        Task { @MainActor in
            if case .downloading = self.phase { self.phase = .downloading(fraction) }
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        // Move into Documents (findable in Files under On My iPhone ▸ Uaena via
        // UIFileSharingEnabled) before the temp download is reaped.
        let dir = (try? FileManager.default.url(for: .documentDirectory,
                                                in: .userDomainMask,
                                                appropriateFor: nil,
                                                create: true))
            ?? FileManager.default.temporaryDirectory
        let dest = dir.appendingPathComponent(pendingDownloadFilename)
        try? FileManager.default.removeItem(at: dest)
        // 移动失败必须复制兜底：临时下载文件在回调返回后会被系统
        // 回收，直接把临时路径交出去解包必报 ZipError（0.6.21 真机）。
        var ok = (try? { try FileManager.default.moveItem(at: location, to: dest); return true }()) ?? false
        if !ok { ok = (try? { try FileManager.default.copyItem(at: location, to: dest); return true }()) ?? false }
        let result = dest
        resumeData = nil
        Task { @MainActor in
            if ok, FileManager.default.fileExists(atPath: result.path) {
                self.progressContinuation?.resume(returning: result)
            } else {
                self.progressContinuation?.resume(throwing: NSError(domain: "UaenaUpdate", code: 12,
                    userInfo: [NSLocalizedDescriptionKey: "下载完成但保存安装包失败，请重试"]))
            }
            self.progressContinuation = nil
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                didCompleteWithError error: Error?) {
        guard let error else { return }
        if let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
            resumeData = data
        }
        Task { @MainActor in
            self.progressContinuation?.resume(throwing: error)
            self.progressContinuation = nil
        }
    }
}

// MARK: - UI

struct IOSUpdaterSheet: View {
    @StateObject private var updater = IOSUpdater.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 22) {
            switch updater.phase {
            case .checking:
                ProgressView()
                Text("正在检查更新…").foregroundStyle(.secondary)

            case .upToDate:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 44)).foregroundStyle(.green)
                Text("已是最新版本").font(Theme.Typography.cardTitle)
                doneButton

            case .available(let release):
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 44)).foregroundStyle(Theme.accent)
                VStack(spacing: Theme.Spacing.tight) {
                    Text("发现新版本 \(release.version)\(release.build.map { "（构建 \($0)）" } ?? "")")
                        .font(Theme.Typography.cardTitle)
                    Text("当前版本 \(ReleaseChecker.currentVersion)（构建 \(ReleaseChecker.currentBuild)）")
                        .font(Theme.Typography.caption).foregroundStyle(.secondary)
                }
                if !release.notes.isEmpty {
                    ScrollView {
                        Text(release.notes)
                            .font(Theme.Typography.caption)
                            .lineSpacing(6)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 180)
                }
                if updater.certImported {
                    Text("证书已导入。点「立即更新」在本软件内自动下载、签名，最后点一下系统安装确认即可，不用跳别的软件，像 App Store 一样")
                        .font(Theme.Typography.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    primaryButton("立即更新") { updater.installViaUaenaSign(release) }
                } else {
                    Text("这台设备还没导入证书（证书按设备独立存储，iPhone 和 iPad 各导入一次）。在下面导入后点「立即更新」，全程在本软件内完成，不跳别的软件")
                        .font(Theme.Typography.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Form { UaenaCertImportSection() }
                        .frame(height: 280)
                        .onChange(of: UaenaCertStore.isImported) { _ in
                            updater.certImported = UaenaCertStore.isImported
                        }
                    primaryButton("导入后立即更新") {
                        updater.certImported = UaenaCertStore.isImported
                        if updater.certImported { updater.installViaUaenaSign(release) }
                    }
                }
                Button("下载 IPA") { updater.download(release) }
                    .buttonStyle(.plain)
                    .font(Theme.Typography.body.weight(.medium))
                    .foregroundStyle(Theme.accent)

            case .downloading(let progress):
                ProgressRing(progress: progress)
                Text("正在下载 \(Int(progress * 100))%")
                    .font(Theme.Typography.cardTitle).monospacedDigit()

            case .working(let stage):
                ProgressView().controlSize(.large)
                Text(stage).font(Theme.Typography.cardTitle)

            case .readyToInstall(let url):
                Image(systemName: "square.and.arrow.down.fill")
                    .font(.system(size: 40)).foregroundStyle(Theme.accent)
                Text("下载完成").font(Theme.Typography.cardTitle)
                Text("已保存到「文件」App ▸ 我的 iPhone ▸ Uaena。用下方按钮直接导入签名工具（全能签 / ESign 等），或在「文件」里手动打开。")
                    .font(Theme.Typography.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                primaryButton("导入到签名工具") { updater.share(url) }
                doneButton

            case .handedOff:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 44)).foregroundStyle(.green)
                Text("已自动签名").font(Theme.Typography.cardTitle)
                Text("已自动签名，Safari 安装页会弹出系统安装确认，点一下安装即可；25 秒没弹出会提示重试").font(Theme.Typography.caption).foregroundStyle(.secondary)
                doneButton

            case .failed(let message):
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 40)).foregroundStyle(.orange)
                Text("更新失败").font(Theme.Typography.cardTitle)
                Text(message).font(Theme.Typography.secondary)
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
                Text("检查网络后重试；暂时关闭后，下次打开 App 会再次提醒更新。")
                    .font(Theme.Typography.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if let release = updater.lastRelease {
                    primaryButton("重试更新") { updater.installViaUaenaSign(release) }
                    Button("换方式：下载 IPA") { updater.download(release) }
                        .buttonStyle(.plain)
                        .font(Theme.Typography.body.weight(.medium))
                        .foregroundStyle(Theme.accent)
                } else {
                    primaryButton("重新检查") { updater.check(interactive: true) }
                }
                Button("暂时关闭") { dismiss() }
                    .buttonStyle(.plain).font(Theme.Typography.secondary).foregroundStyle(.secondary)

            case .idle:
                EmptyView()
            }
        }
        .padding(Theme.Spacing.largeSection)
        .frame(maxWidth: .infinity)
        .presentationDetents([.medium, .large])
        // Forced update: no swipe-away while available/downloading.
        .interactiveDismissDisabled(updater.isDismissLocked)
    }

    private func primaryButton(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(Theme.Typography.body.weight(.semibold)).foregroundStyle(.white)
                .frame(maxWidth: .infinity).padding(.vertical, Theme.Spacing.control)
                .background(Theme.accentGradient, in: Capsule())
        }
        .buttonStyle(.pressable)
    }

    private var doneButton: some View {
        Button("完成") { dismiss() }.buttonStyle(.pressable)
    }
}

/// Circular download-progress ring.
struct ProgressRing: View {
    let progress: Double

    var body: some View {
        ZStack {
            Circle()
                .stroke(.primary.opacity(0.12), lineWidth: 8)
            Circle()
                .trim(from: 0, to: progress)
                .stroke(Theme.accentGradient,
                        style: StrokeStyle(lineWidth: 8, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeInOut(duration: 0.2), value: progress)
            Text("\(Int(progress * 100))")
                .font(Theme.Typography.sectionTitle.bold())
                .monospacedDigit()
        }
        .frame(width: 96, height: 96)
    }
}
#endif
