#if os(iOS)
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
        case readyToInstall(URL)        // local .ipa (non-TrollStore)
        case handedOff                  // passed to TrollStore
        case failed(String)
    }

    @Published var phase: Phase = .idle
    @Published var showSheet = false
    /// Last release found, kept so a failed download can retry in place.
    private(set) var lastRelease: ReleaseChecker.Release?
    private var lastCheckAt: Date?

    /// Forced update: there is no "later". The sheet cannot be swiped away
    /// while an update is available or downloading; the only exits are
    /// updating, or — after a failure — closing until the next automatic
    /// re-check (launch / foreground / hourly) prompts again.
    var isDismissLocked: Bool {
        switch phase {
        case .available, .downloading: return true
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

    func check(interactive: Bool) {
        // Keep a network update sheet from stealing input during transition UI tests.
        if !interactive && ProcessInfo.processInfo.environment["UAENA_PLAYER_TRANSITION_DIAGNOSTICS"] == "1" { return }
        lastCheckAt = Date()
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

    /// TrollStore path (Dopamine-style): hand the remote IPA URL straight to
    /// TrollStore via its `apple-magnifier://install` scheme. We do **not**
    /// detect TrollStore first — detection via `canOpenURL` /
    /// `LSApplicationProxy` is unreliable and produced false negatives (present
    /// but reported "not detected"). `UIApplication.open` does not require the
    /// scheme to be whitelisted, so we always fire it: if TrollStore is
    /// installed it fetches and installs the IPA with its own privileges and
    /// relaunches; if it is not, `open` fails and we point the user at the
    /// manual download.
    /// Uaena签名 path (机主 2026-12-14 定版): hand the IPA URL to our own
    /// signer app, which downloads it, signs with the owner's imported
    /// certificate automatically, and pops the system install prompt.
    /// One tap here, one tap on the system prompt — like the App Store.
    /// If Uaena签名 is not installed yet, fall back to download + share.
    func installViaUaenaSign(_ release: ReleaseChecker.Release) {
        guard let ipaURL = release.ipaURL else {
            openReleasePage(release)
            return
        }
        let encoded = ipaURL.absoluteString
            .addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ipaURL.absoluteString
        guard let url = URL(string: "uaenasign://install?url=\(encoded)") else {
            download(release)
            return
        }
        UIApplication.shared.open(url) { [weak self] success in
            Task { @MainActor in
                if success {
                    self?.phase = .handedOff
                } else {
                    // Uaena签名 not installed yet: old manual path.
                    self?.download(release)
                }
            }
        }
    }

    func installViaTrollStore(_ release: ReleaseChecker.Release) {
        guard let ipaURL = release.ipaURL else {
            openReleasePage(release)
            return
        }
        // Percent-encode the whole URL as the `url` query value so TrollStore's
        // parser reconstructs it exactly (GitHub asset URLs are otherwise safe,
        // but this is robust against any reserved characters).
        let encoded = ipaURL.absoluteString
            .addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ipaURL.absoluteString
        guard let url = URL(string: "apple-magnifier://install?url=\(encoded)") else {
            phase = .failed(String(localized: "无法构造安装链接"))
            return
        }
        UIApplication.shared.open(url) { [weak self] success in
            Task { @MainActor in
                self?.phase = success
                    ? .handedOff
                    : .failed(String(localized: "无法唤起 TrollStore，请改用「下载 IPA」手动侧载"))
            }
        }
    }

    /// Non-TrollStore path: download the IPA into Documents (findable in the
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
                let localURL = try await downloadIPA(from: ipaURL)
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

    private func downloadIPA(from url: URL) async throws -> URL {
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        return try await withCheckedThrowingContinuation { continuation in
            progressContinuation = continuation
            let task = session.downloadTask(with: url)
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
        let moved = (try? { try FileManager.default.moveItem(at: location, to: dest); return true }()) ?? false
        let result = moved ? dest : location
        Task { @MainActor in
            self.progressContinuation?.resume(returning: result)
            self.progressContinuation = nil
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                didCompleteWithError error: Error?) {
        guard let error else { return }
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
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 180)
                }
                Text("这是强制更新，更新后才能继续使用。点「立即更新」会自动交给 Uaena签名下载、签名，最后点一下系统安装确认即可，像 App Store 一样")
                    .font(Theme.Typography.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                primaryButton("立即更新") { updater.installViaUaenaSign(release) }
                Button("下载 IPA 手动签名") { updater.download(release) }
                    .buttonStyle(.plain)
                    .font(Theme.Typography.body.weight(.medium))
                    .foregroundStyle(Theme.accent)
                Button("自动安装（TrollStore）") { updater.installViaTrollStore(release) }
                    .buttonStyle(.plain)
                    .font(Theme.Typography.body.weight(.medium))
                    .foregroundStyle(Theme.accent)

            case .downloading(let progress):
                ProgressRing(progress: progress)
                Text("正在下载 \(Int(progress * 100))%")
                    .font(Theme.Typography.cardTitle).monospacedDigit()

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
                Text("已交给 Uaena签名").font(Theme.Typography.cardTitle)
                Text("它会自动下载、签名，弹出系统安装确认时点一下安装即可").font(Theme.Typography.caption).foregroundStyle(.secondary)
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
