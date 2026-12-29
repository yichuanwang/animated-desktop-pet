import AppKit
import CryptoKit
import Foundation

/// Native zero-dependency GitHub Releases self-updater for PawMate & PawMateGuest.
///
/// Flow:
/// 1. Queries `https://api.github.com/repos/<owner>/<repo>/releases/latest` (public API, no token).
/// 2. Compares SemVer against `CFBundleShortVersionString` and picks the right `.zip` (or `.dmg`) asset
///    for the running variant (`PawMate` vs `PawMateGuest`).
/// 3. Downloads with a native floating progress panel (`URLSessionDownloadDelegate`, streamed to disk).
/// 4. Verifies streaming SHA-256 against `SHA256SUMS.txt` (when published in the release), extracts,
///    validates `CFBundleIdentifier` + `CFBundleShortVersionString` + `codesign --verify --deep --strict`.
/// 5. Atomically swaps the `.app` bundle (with automatic rollback on error) and relaunches.
final class AppUpdater: NSObject {
    static let shared = AppUpdater()

    static let defaultGitHubRepo = "yichuanwang/animated-desktop-pet"
    private static let lastCheckKey = "PawMateUpdaterLastCheckTimestamp"
    private static let skippedVersionKey = "PawMateUpdaterSkippedVersion"
    private static let autoCheckKey = "PawMateUpdaterAutoCheckEnabled"
    private static let autoCheckInterval: TimeInterval = 6 * 3600

    struct SemVer: Comparable, CustomStringConvertible {
        let major: Int
        let minor: Int
        let patch: Int
        let raw: String

        init?(parsing string: String) {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            let stripped = trimmed.hasPrefix("v") || trimmed.hasPrefix("V")
                ? String(trimmed.dropFirst())
                : trimmed
            let core = stripped.split(separator: "-", maxSplits: 1).first.map(String.init) ?? stripped
            let parts = core.split(separator: ".").compactMap { Int($0) }
            guard !parts.isEmpty else { return nil }
            self.major = parts[0]
            self.minor = parts.count > 1 ? parts[1] : 0
            self.patch = parts.count > 2 ? parts[2] : 0
            self.raw = stripped
        }

        var description: String { "\(major).\(minor).\(patch)" }

        static func < (lhs: SemVer, rhs: SemVer) -> Bool {
            if lhs.major != rhs.major { return lhs.major < rhs.major }
            if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
            return lhs.patch < rhs.patch
        }
    }

    struct GitHubAsset: Decodable {
        let name: String
        let browserDownloadURL: URL
        let size: Int64

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
            case size
        }
    }

    struct GitHubRelease: Decodable {
        let tagName: String
        let name: String?
        let body: String?
        let htmlURL: URL
        let draft: Bool
        let prerelease: Bool
        let assets: [GitHubAsset]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case name
            case body
            case htmlURL = "html_url"
            case draft
            case prerelease
            case assets
        }
    }

    struct UpdateCandidate {
        let version: SemVer
        let tagName: String
        let releaseName: String
        let releaseNotes: String
        let htmlURL: URL
        let packageAsset: GitHubAsset
        let checksumAsset: GitHubAsset?
    }

    enum State {
        case idle
        case checking
        case available(UpdateCandidate)
        case downloading(UpdateCandidate, progress: Double)
        case installing(UpdateCandidate, stage: String)
    }

    private(set) var state: State = .idle {
        didSet {
            DispatchQueue.main.async { [weak self] in
                self?.onStateChanged?()
            }
        }
    }

    var onStateChanged: (() -> Void)?
    var onToast: ((String, TimeInterval) -> Void)?

    private var isGuestOnlyMode: Bool = false
    private var downloadSession: URLSession?
    private var activeDownloadTask: URLSessionDownloadTask?
    private var activeCandidate: UpdateCandidate?
    private var activeWorkDir: URL?
    private var progressPanel: UpdateProgressPanel?
    private var hasScheduledAutoCheck = false

    private override init() {
        super.init()
    }

    // MARK: - Configuration & Identity

    var githubRepo: String {
        if let custom = Bundle.main.object(forInfoDictionaryKey: "PawMateUpdateRepo") as? String,
           !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return custom.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return Self.defaultGitHubRepo
    }

    var currentVersionString: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "1.6.0"
    }

    var currentVersion: SemVer {
        SemVer(parsing: currentVersionString) ?? SemVer(parsing: "1.6.0")!
    }

    var appDisplayName: String {
        isGuestOnlyMode ? "萌爪串门版" : "萌爪桌宠"
    }

    var expectedAppBundleName: String {
        isGuestOnlyMode ? "PawMateGuest.app" : "PawMate.app"
    }

    var autoCheckEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.autoCheckKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: Self.autoCheckKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.autoCheckKey)
            onStateChanged?()
        }
    }

    func configure(isGuestOnlyMode: Bool) {
        self.isGuestOnlyMode = isGuestOnlyMode
    }

    func menuItemTitle() -> String {
        switch state {
        case .idle:
            return "🔄 检查更新…"
        case .checking:
            return "🔄 正在检查更新…"
        case .available(let c):
            return "✨ 更新到 v\(c.version)…"
        case .downloading(_, let p):
            let pct = Int(round(max(0, min(1, p)) * 100))
            return "⏳ 正在下载更新（\(pct)%）…"
        case .installing(_, let stage):
            return "⏳ \(stage)"
        }
    }

    func menuItemTooltip() -> String {
        "当前版本 v\(currentVersion)（来源：GitHub Releases · \(githubRepo)）"
    }

    // MARK: - Public Entry Points

    func scheduleAutomaticCheckIfNeeded() {
        guard !hasScheduledAutoCheck else { return }
        hasScheduledAutoCheck = true
        guard autoCheckEnabled else { return }

        let now = Date().timeIntervalSince1970
        let last = UserDefaults.standard.double(forKey: Self.lastCheckKey)
        guard now - last >= Self.autoCheckInterval else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) { [weak self] in
            self?.checkForUpdates(userInitiated: false)
        }
    }

    func handleMenuAction() {
        switch state {
        case .downloading, .installing:
            progressPanel?.bringToFront()
        case .available(let candidate):
            presentUpdateAvailableAlert(for: candidate)
        case .checking:
            break
        case .idle:
            checkForUpdates(userInitiated: true)
        }
    }

    func checkForUpdates(userInitiated: Bool) {
        switch state {
        case .checking, .downloading, .installing:
            if userInitiated { progressPanel?.bringToFront() }
            return
        case .idle, .available:
            break
        }

        let previousCandidate: UpdateCandidate? = {
            if case .available(let c) = state { return c }
            return nil
        }()
        state = .checking

        guard let apiURL = URL(string: "https://api.github.com/repos/\(githubRepo)/releases/latest") else {
            state = previousCandidate.map(State.available) ?? .idle
            return
        }

        var req = URLRequest(url: apiURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("PawMate/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            guard let self else { return }
            DispatchQueue.main.async {
                if let error {
                    NSLog("[AppUpdater] Release check failed: \(error.localizedDescription)")
                    self.state = previousCandidate.map(State.available) ?? .idle
                    if userInitiated {
                        self.presentCheckErrorAlert(detail: "无法连接 GitHub：\(error.localizedDescription)")
                    }
                    return
                }

                let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard statusCode == 200, let data else {
                    NSLog("[AppUpdater] Unexpected GitHub API status: \(statusCode)")
                    self.state = previousCandidate.map(State.available) ?? .idle
                    if userInitiated {
                        self.presentCheckErrorAlert(detail: "GitHub 返回状态码 \(statusCode)，请稍后再试。")
                    }
                    return
                }

                do {
                    let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
                    UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastCheckKey)
                    self.handleFetchedRelease(release, userInitiated: userInitiated)
                } catch {
                    NSLog("[AppUpdater] JSON decode failed: \(error)")
                    self.state = previousCandidate.map(State.available) ?? .idle
                    if userInitiated {
                        self.presentCheckErrorAlert(detail: "解析发布信息失败：\(error.localizedDescription)")
                    }
                }
            }
        }.resume()
    }

    // MARK: - Release Parsing & Asset Matching

    static func selectCandidate(
        from release: GitHubRelease,
        currentVersion: SemVer,
        isGuestOnlyMode: Bool
    ) -> UpdateCandidate? {
        guard !release.draft, !release.prerelease else { return nil }
        guard let remoteVer = SemVer(parsing: release.tagName), remoteVer > currentVersion else { return nil }

        let packageAsset = pickPackageAsset(from: release.assets, isGuestOnlyMode: isGuestOnlyMode)
        guard let packageAsset else { return nil }

        let checksumAsset = release.assets.first {
            $0.name.lowercased() == "sha256sums.txt"
        }
        return UpdateCandidate(
            version: remoteVer,
            tagName: release.tagName,
            releaseName: release.name ?? release.tagName,
            releaseNotes: (release.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            htmlURL: release.htmlURL,
            packageAsset: packageAsset,
            checksumAsset: checksumAsset
        )
    }

    static func pickPackageAsset(from assets: [GitHubAsset], isGuestOnlyMode: Bool) -> GitHubAsset? {
        let lowerAssets = assets.map { ($0, $0.name.lowercased()) }
        if isGuestOnlyMode {
            if let zip = lowerAssets.first(where: { $0.1.hasPrefix("pawmateguest") && $0.1.hasSuffix(".zip") }) {
                return zip.0
            }
            if let dmg = lowerAssets.first(where: { $0.1.hasPrefix("pawmateguest") && $0.1.hasSuffix(".dmg") }) {
                return dmg.0
            }
            return nil
        } else {
            if let zip = lowerAssets.first(where: {
                $0.1.hasPrefix("pawmate") && !$0.1.hasPrefix("pawmateguest") && $0.1.hasSuffix(".zip")
            }) {
                return zip.0
            }
            if let dmg = lowerAssets.first(where: {
                $0.1.hasPrefix("pawmate") && !$0.1.hasPrefix("pawmateguest") && $0.1.hasSuffix(".dmg")
            }) {
                return dmg.0
            }
            return nil
        }
    }

    private func handleFetchedRelease(_ release: GitHubRelease, userInitiated: Bool) {
        guard let candidate = Self.selectCandidate(
            from: release,
            currentVersion: currentVersion,
            isGuestOnlyMode: isGuestOnlyMode
        ) else {
            state = .idle
            if userInitiated {
                presentUpToDateAlert(latestTag: release.tagName)
            }
            return
        }

        state = .available(candidate)

        if userInitiated {
            presentUpdateAvailableAlert(for: candidate)
        } else {
            let skipped = UserDefaults.standard.string(forKey: Self.skippedVersionKey)
            if skipped != candidate.version.description {
                onToast?("✨ 发现新版本 v\(candidate.version)，点右上角爪印即可一键更新", 5.2)
            }
        }
    }

    // MARK: - User Dialogs

    private func presentUpToDateAlert(latestTag: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "✅ 当前已是最新版本"
        alert.informativeText = "\(appDisplayName) v\(currentVersion) 已是最新（GitHub 最新版本：\(latestTag)）。"
        alert.addButton(withTitle: "好")
        alert.addButton(withTitle: "打开 GitHub 发布页")
        if alert.runModal() == .alertSecondButtonReturn {
            if let url = URL(string: "https://github.com/\(githubRepo)/releases") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    private func presentCheckErrorAlert(detail: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "检查更新失败"
        alert.informativeText = detail
        alert.addButton(withTitle: "好")
        alert.addButton(withTitle: "手动打开 GitHub")
        if alert.runModal() == .alertSecondButtonReturn {
            if let url = URL(string: "https://github.com/\(githubRepo)/releases/latest") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    private func presentUpdateAvailableAlert(for candidate: UpdateCandidate) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "✨ 发现新版本 v\(candidate.version)"

        let sizeMB = Double(candidate.packageAsset.size) / (1024.0 * 1024.0)
        var lines: [String] = [
            "当前版本：v\(currentVersion)  →  最新版本：v\(candidate.version)",
            String(format: "安装包：%@（%.1f MB）", candidate.packageAsset.name, sizeMB)
        ]
        if !candidate.releaseNotes.isEmpty {
            let trimmedNotes = Self.summarizeReleaseNotes(candidate.releaseNotes, maxChars: 420)
            lines.append("")
            lines.append("更新内容：")
            lines.append(trimmedNotes)
        }
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: "立即更新")
        alert.addButton(withTitle: "稍后提醒")
        alert.addButton(withTitle: "跳过此版本")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            UserDefaults.standard.removeObject(forKey: Self.skippedVersionKey)
            startDownload(for: candidate)
        case .alertThirdButtonReturn:
            UserDefaults.standard.set(candidate.version.description, forKey: Self.skippedVersionKey)
        default:
            break
        }
    }

    private static func summarizeReleaseNotes(_ raw: String, maxChars: Int) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("<!--") }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count <= maxChars { return cleaned }
        let idx = cleaned.index(cleaned.startIndex, offsetBy: maxChars)
        return String(cleaned[..<idx]) + "…"
    }

    // MARK: - Download & Verification Pipeline

    private func startDownload(for candidate: UpdateCandidate) {
        cancelActiveDownload(resetState: false)

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PawMateUpdate-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        } catch {
            presentInstallError("创建临时目录失败：\(error.localizedDescription)", candidate: candidate)
            return
        }

        activeCandidate = candidate
        activeWorkDir = workDir
        state = .downloading(candidate, progress: 0)

        let panel = UpdateProgressPanel(
            title: "正在更新 \(appDisplayName)",
            subtitle: "正在下载 v\(candidate.version)…",
            onCancel: { [weak self] in
                self?.cancelActiveDownload(resetState: true)
            }
        )
        progressPanel = panel
        panel.show()

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 1800
        cfg.httpAdditionalHeaders = ["User-Agent": "PawMate/\(currentVersion)"]
        let session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        downloadSession = session

        let task = session.downloadTask(with: candidate.packageAsset.browserDownloadURL)
        activeDownloadTask = task
        task.resume()
    }

    private func cancelActiveDownload(resetState: Bool) {
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
        downloadSession?.invalidateAndCancel()
        downloadSession = nil
        progressPanel?.close()
        progressPanel = nil
        if let dir = activeWorkDir {
            try? FileManager.default.removeItem(at: dir)
            activeWorkDir = nil
        }
        let prev = activeCandidate
        activeCandidate = nil
        if resetState {
            state = prev.map(State.available) ?? .idle
        }
    }

    private func finishWithDownloadedPackage(at packageURL: URL, candidate: UpdateCandidate, workDir: URL) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                // 1. Optional SHA-256 verification against SHA256SUMS.txt
                if let checksumAsset = candidate.checksumAsset {
                    self.updateInstallStage(candidate, stage: "正在校验 SHA-256…")
                    let sumsData = try self.fetchSmallDataSync(url: checksumAsset.browserDownloadURL)
                    if let sumsText = String(data: sumsData, encoding: .utf8),
                       let expectedHash = Self.parseExpectedSHA256(from: sumsText, assetName: candidate.packageAsset.name) {
                        let actualHash = try Self.computeStreamingSHA256(fileURL: packageURL)
                        guard actualHash.lowercased() == expectedHash.lowercased() else {
                            throw UpdaterError.checksumMismatch(expected: expectedHash, actual: actualHash)
                        }
                        NSLog("[AppUpdater] SHA-256 verified OK (\(actualHash.prefix(12))…)")
                    }
                }

                // 2. Extract `.app` from `.zip` or `.dmg`
                self.updateInstallStage(candidate, stage: "正在解压安装包…")
                let extractDir = workDir.appendingPathComponent("extracted", isDirectory: true)
                try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
                let extractedApp = try Self.extractAppBundle(
                    from: packageURL,
                    to: extractDir,
                    expectedAppName: self.expectedAppBundleName
                )

                // 3. Verify Bundle ID, version, and ad-hoc / Developer ID code signature
                self.updateInstallStage(candidate, stage: "正在校验应用完整性…")
                try Self.validateExtractedApp(
                    at: extractedApp,
                    expectedBundleID: Bundle.main.bundleIdentifier,
                    minimumVersion: candidate.version
                )

                // 4. Hand off to atomic swap & relaunch on main thread
                DispatchQueue.main.async {
                    self.applyVerifiedUpdate(extractedApp: extractedApp, candidate: candidate, workDir: workDir)
                }
            } catch {
                DispatchQueue.main.async {
                    try? FileManager.default.removeItem(at: workDir)
                    self.cleanupProgressAndSession()
                    self.state = .available(candidate)
                    self.presentInstallError(error.localizedDescription, candidate: candidate)
                }
            }
        }
    }

    private func updateInstallStage(_ candidate: UpdateCandidate, stage: String) {
        DispatchQueue.main.async { [weak self] in
            self?.state = .installing(candidate, stage: stage)
            self?.progressPanel?.setIndeterminate(status: stage)
        }
    }

    private func cleanupProgressAndSession() {
        activeDownloadTask = nil
        downloadSession?.finishTasksAndInvalidate()
        downloadSession = nil
        progressPanel?.close()
        progressPanel = nil
        activeCandidate = nil
        activeWorkDir = nil
    }

    // MARK: - Atomic Self-Replace & Relaunch

    private func applyVerifiedUpdate(extractedApp: URL, candidate: UpdateCandidate, workDir: URL) {
        let runningBundle = Bundle.main.bundleURL
        guard runningBundle.pathExtension.lowercased() == "app" else {
            // Running raw `swift run` binary during development — reveal extracted app in Finder instead.
            cleanupProgressAndSession()
            state = .available(candidate)
            NSWorkspace.shared.activateFileViewerSelecting([extractedApp])
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "开发模式：已下载并校验 v\(candidate.version)"
            alert.informativeText = "当前是从命令行二进制启动而非 `.app` 包，已在 Finder 中为你定位解压好的 \(extractedApp.lastPathComponent)。"
            alert.addButton(withTitle: "好")
            alert.runModal()
            return
        }

        let targetApp = Self.resolveInstallTarget(
            runningBundle: runningBundle,
            expectedAppName: expectedAppBundleName
        )
        let targetParent = targetApp.deletingLastPathComponent()
        let fm = FileManager.default
        let canWriteDirectly = fm.isWritableFile(atPath: targetParent.path)
            && (!fm.fileExists(atPath: targetApp.path) || fm.isWritableFile(atPath: targetApp.path))

        state = .installing(candidate, stage: "正在安装并重启…")
        progressPanel?.setIndeterminate(status: "正在替换并重启 \(appDisplayName)…")

        if canWriteDirectly {
            do {
                let scriptURL = try Self.writeSwapScript(
                    workDir: workDir,
                    oldPID: ProcessInfo.processInfo.processIdentifier,
                    newApp: extractedApp,
                    targetApp: targetApp,
                    waitForOldPID: true,
                    relaunch: true
                )
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/bin/sh")
                proc.arguments = [scriptURL.path]
                proc.standardInput = FileHandle.nullDevice
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                try proc.run()

                cleanupProgressAndSession()
                NSApp.terminate(nil)
            } catch {
                try? fm.removeItem(at: workDir)
                cleanupProgressAndSession()
                state = .available(candidate)
                presentInstallError("启动替换脚本失败：\(error.localizedDescription)", candidate: candidate)
            }
        } else {
            // Target (e.g. /Applications owned by root) requires macOS admin authorization.
            // Swap atomically while alive so if the user cancels the password prompt, current app keeps running!
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                do {
                    let scriptURL = try Self.writeSwapScript(
                        workDir: workDir,
                        oldPID: ProcessInfo.processInfo.processIdentifier,
                        newApp: extractedApp,
                        targetApp: targetApp,
                        waitForOldPID: false,
                        relaunch: false
                    )
                    try Self.runScriptWithAdminPrivileges(scriptURL: scriptURL)

                    // Launch the freshly swapped app and exit current process cleanly
                    let openProc = Process()
                    openProc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                    openProc.arguments = ["-n", targetApp.path]
                    try openProc.run()

                    DispatchQueue.main.async {
                        self.cleanupProgressAndSession()
                        NSApp.terminate(nil)
                    }
                } catch {
                    DispatchQueue.main.async {
                        try? fm.removeItem(at: workDir)
                        self.cleanupProgressAndSession()
                        self.state = .available(candidate)
                        self.presentInstallError(error.localizedDescription, candidate: candidate)
                    }
                }
            }
        }
    }

    private func presentInstallError(_ message: String, candidate: UpdateCandidate) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "更新未能完成"
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        alert.addButton(withTitle: "打开 GitHub 下载页")
        if alert.runModal() == .alertSecondButtonReturn {
            NSWorkspace.shared.open(candidate.htmlURL)
        }
    }

    // MARK: - Testable Core Helpers

    enum UpdaterError: LocalizedError {
        case checksumMismatch(expected: String, actual: String)
        case extractionFailed(String)
        case validationFailed(String)
        case networkError(String)
        case adminCancelled

        var errorDescription: String? {
            switch self {
            case .checksumMismatch:
                return "安装包 SHA-256 校验不匹配，已中止更新以保障安全。"
            case .extractionFailed(let msg):
                return "解压安装包失败：\(msg)"
            case .validationFailed(let msg):
                return "新版本应用校验未通过：\(msg)"
            case .networkError(let msg):
                return "网络请求失败：\(msg)"
            case .adminCancelled:
                return "未获得管理员权限，已取消安装。"
            }
        }
    }

    static func resolveInstallTarget(runningBundle: URL, expectedAppName: String) -> URL {
        let path = runningBundle.path
        // Never attempt to overwrite inside a mounted DMG volume or macOS App Translocation sandbox
        if path.hasPrefix("/Volumes/") || path.contains("/AppTranslocation/") {
            return URL(fileURLWithPath: "/Applications/\(expectedAppName)")
        }
        return runningBundle
    }

    static func parseExpectedSHA256(from sumsText: String, assetName: String) -> String? {
        let targetLower = assetName.lowercased()
        for rawLine in sumsText.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 2 else { continue }
            let hash = String(parts[0]).trimmingCharacters(in: .whitespaces)
            var file = String(parts[1]).trimmingCharacters(in: .whitespaces)
            if file.hasPrefix("*") { file.removeFirst() }
            if file.lowercased() == targetLower && hash.count == 64 {
                return hash
            }
        }
        return nil
    }

    static func computeStreamingSHA256(fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1_048_576) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func extractAppBundle(from packageURL: URL, to extractDir: URL, expectedAppName: String) throws -> URL {
        let fm = FileManager.default
        let ext = packageURL.pathExtension.lowercased()

        if ext == "zip" {
            let res = try runSync("/usr/bin/ditto", ["-x", "-k", packageURL.path, extractDir.path])
            guard res.status == 0 else {
                throw UpdaterError.extractionFailed(res.stderr.isEmpty ? "ditto exit \(res.status)" : res.stderr)
            }
        } else if ext == "dmg" {
            let mountDir = extractDir.appendingPathComponent("dmg_mount", isDirectory: true)
            try fm.createDirectory(at: mountDir, withIntermediateDirectories: true)
            let attach = try runSync("/usr/bin/hdiutil", [
                "attach", "-nobrowse", "-readonly", "-mountpoint", mountDir.path, packageURL.path
            ])
            guard attach.status == 0 else {
                throw UpdaterError.extractionFailed(attach.stderr.isEmpty ? "hdiutil attach failed" : attach.stderr)
            }
            defer {
                _ = try? runSync("/usr/bin/hdiutil", ["detach", "-force", mountDir.path])
            }
            let mountedApps = ((try? fm.contentsOfDirectory(at: mountDir, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension.lowercased() == "app" }
            guard let srcApp = mountedApps.first(where: { $0.lastPathComponent == expectedAppName }) ?? mountedApps.first else {
                throw UpdaterError.extractionFailed("DMG 中未找到 .app 应用包")
            }
            let dstApp = extractDir.appendingPathComponent(srcApp.lastPathComponent, isDirectory: true)
            let copyRes = try runSync("/usr/bin/ditto", [srcApp.path, dstApp.path])
            guard copyRes.status == 0 else {
                throw UpdaterError.extractionFailed(copyRes.stderr)
            }
        } else {
            throw UpdaterError.extractionFailed("不支持的安装包格式：.\(ext)")
        }

        let items = (try? fm.contentsOfDirectory(at: extractDir, includingPropertiesForKeys: nil)) ?? []
        let apps = items.filter { $0.pathExtension.lowercased() == "app" }
        guard let found = apps.first(where: { $0.lastPathComponent == expectedAppName }) ?? apps.first else {
            throw UpdaterError.extractionFailed("解压后未找到 \(expectedAppName)")
        }
        return found
    }

    static func validateExtractedApp(at appURL: URL, expectedBundleID: String?, minimumVersion: SemVer) throws {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let plistData = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any] else {
            throw UpdaterError.validationFailed("缺少或无法读取 Contents/Info.plist")
        }
        if let expectedBundleID, !expectedBundleID.isEmpty {
            let actualID = (dict["CFBundleIdentifier"] as? String) ?? ""
            guard actualID == expectedBundleID else {
                throw UpdaterError.validationFailed("Bundle ID 不匹配（期望 \(expectedBundleID)，实际 \(actualID)）")
            }
        }
        if let verStr = dict["CFBundleShortVersionString"] as? String,
           let actualVer = SemVer(parsing: verStr) {
            guard actualVer >= minimumVersion else {
                throw UpdaterError.validationFailed("安装包版本（v\(actualVer)）低于目标版本（v\(minimumVersion)）")
            }
        }

        // Clear quarantine before verifying so Gatekeeper doesn't interfere with local verification
        _ = try? runSync("/usr/bin/xattr", ["-dr", "com.apple.quarantine", appURL.path])

        let sign = try runSync("/usr/bin/codesign", ["--verify", "--deep", "--strict", appURL.path])
        guard sign.status == 0 else {
            throw UpdaterError.validationFailed("应用签名校验失败：\(sign.stderr)")
        }
    }

    static func shellQuote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func writeSwapScript(
        workDir: URL,
        oldPID: Int32,
        newApp: URL,
        targetApp: URL,
        waitForOldPID: Bool,
        relaunch: Bool
    ) throws -> URL {
        let backupApp = workDir.appendingPathComponent("backup-\(targetApp.lastPathComponent)")
        let scriptURL = workDir.appendingPathComponent("apply_update.sh")
        var lines: [String] = [
            "#!/bin/sh",
            "set -eu",
            "OLD_PID=\(oldPID)",
            "NEW_APP=\(shellQuote(newApp.path))",
            "TARGET_APP=\(shellQuote(targetApp.path))",
            "BACKUP_APP=\(shellQuote(backupApp.path))",
            "WORK_DIR=\(shellQuote(workDir.path))"
        ]
        if waitForOldPID {
            lines += [
                "i=0",
                "while kill -0 \"$OLD_PID\" 2>/dev/null; do",
                "  i=$((i + 1))",
                "  if [ \"$i\" -ge 150 ]; then break; fi",
                "  sleep 0.1",
                "done"
            ]
        }
        lines += [
            "xattr -dr com.apple.quarantine \"$NEW_APP\" 2>/dev/null || true",
            "HAS_BACKUP=0",
            "if [ -e \"$TARGET_APP\" ]; then",
            "  mv \"$TARGET_APP\" \"$BACKUP_APP\"",
            "  HAS_BACKUP=1",
            "fi",
            "if ! mv \"$NEW_APP\" \"$TARGET_APP\"; then",
            "  if [ \"$HAS_BACKUP\" -eq 1 ]; then mv \"$BACKUP_APP\" \"$TARGET_APP\" || true; fi",
            "  exit 1",
            "fi",
            "rm -rf \"$BACKUP_APP\" 2>/dev/null || true"
        ]
        if relaunch {
            lines += [
                "/usr/bin/open -n \"$TARGET_APP\"",
                "sleep 1",
                "rm -rf \"$WORK_DIR\" 2>/dev/null || true"
            ]
        } else {
            lines += [
                "rm -rf \"$WORK_DIR\" 2>/dev/null || true"
            ]
        }
        let body = lines.joined(separator: "\n") + "\n"
        try body.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        return scriptURL
    }

    private static func runScriptWithAdminPrivileges(scriptURL: URL) throws {
        let escapedPath = scriptURL.path
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let appleScript = "do shell script \"/bin/sh \" & quoted form of \"\(escapedPath)\" with administrator privileges"
        let res = try runSync("/usr/bin/osascript", ["-e", appleScript])
        if res.status != 0 {
            if res.stderr.contains("-128") || res.stderr.lowercased().contains("canceled") {
                throw UpdaterError.adminCancelled
            }
            throw UpdaterError.validationFailed(res.stderr.isEmpty ? "授权安装失败" : res.stderr)
        }
    }

    private func fetchSmallDataSync(url: URL) throws -> Data {
        var resultData: Data?
        var resultError: Error?
        let sem = DispatchSemaphore(value: 0)
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.setValue("PawMate/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, response, error in
            if let error {
                resultError = error
            } else if ((response as? HTTPURLResponse)?.statusCode ?? 0) != 200 {
                resultError = UpdaterError.networkError("校验文件下载状态异常")
            } else {
                resultData = data
            }
            sem.signal()
        }.resume()
        sem.wait()
        if let resultError { throw resultError }
        guard let resultData else { throw UpdaterError.networkError("空响应") }
        return resultData
    }

    private static func runSync(_ launchPath: String, _ arguments: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: launchPath)
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        let outStr = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let errStr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (proc.terminationStatus, outStr.trimmingCharacters(in: .whitespacesAndNewlines), errStr.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

// MARK: - URLSessionDownloadDelegate

extension AppUpdater: URLSessionDownloadDelegate {
    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let candidate = activeCandidate else { return }
        let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : candidate.packageAsset.size
        let frac = expected > 0 ? Double(totalBytesWritten) / Double(expected) : 0
        let clamped = max(0, min(1, frac))
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let newPct = Int(round(clamped * 100))
            let prevPct: Int = {
                if case .downloading(_, let prev) = self.state { return Int(round(prev * 100)) }
                return -1
            }()
            if newPct != prevPct {
                self.state = .downloading(candidate, progress: clamped)
            }
            self.progressPanel?.updateProgress(
                fraction: clamped,
                downloadedBytes: totalBytesWritten,
                totalBytes: expected
            )
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let candidate = activeCandidate, let workDir = activeWorkDir else { return }
        let dstURL = workDir.appendingPathComponent(candidate.packageAsset.name)
        do {
            try? FileManager.default.removeItem(at: dstURL)
            try FileManager.default.moveItem(at: location, to: dstURL)
            finishWithDownloadedPackage(at: dstURL, candidate: candidate, workDir: workDir)
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                try? FileManager.default.removeItem(at: workDir)
                self.cleanupProgressAndSession()
                self.state = .available(candidate)
                self.presentInstallError("保存安装包失败：\(error.localizedDescription)", candidate: candidate)
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, let candidate = self.activeCandidate else { return }
            if let dir = self.activeWorkDir {
                try? FileManager.default.removeItem(at: dir)
            }
            self.cleanupProgressAndSession()
            self.state = .available(candidate)
            self.presentInstallError("下载失败：\(error.localizedDescription)", candidate: candidate)
        }
    }
}

// MARK: - Minimal Native Floating Progress Panel

private final class UpdateProgressPanel {
    private let panel: NSPanel
    private let statusLabel: NSTextField
    private let detailLabel: NSTextField
    private let progressBar: NSProgressIndicator
    private let cancelButton: NSButton
    private let onCancel: () -> Void

    init(title: String, subtitle: String, onCancel: @escaping () -> Void) {
        self.onCancel = onCancel

        let rect = NSRect(x: 0, y: 0, width: 390, height: 136)
        panel = NSPanel(
            contentRect: rect,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        panel.title = title
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.center()

        let content = NSView(frame: rect)
        panel.contentView = content

        statusLabel = NSTextField(labelWithString: subtitle)
        statusLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        statusLabel.frame = NSRect(x: 20, y: 98, width: 350, height: 20)
        content.addSubview(statusLabel)

        progressBar = NSProgressIndicator(frame: NSRect(x: 20, y: 70, width: 350, height: 16))
        progressBar.style = .bar
        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 1
        progressBar.doubleValue = 0
        content.addSubview(progressBar)

        detailLabel = NSTextField(labelWithString: "正在连接 GitHub…")
        detailLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.frame = NSRect(x: 20, y: 44, width: 350, height: 16)
        content.addSubview(detailLabel)

        cancelButton = NSButton(title: "取消", target: nil, action: nil)
        cancelButton.bezelStyle = .rounded
        cancelButton.frame = NSRect(x: 298, y: 12, width: 72, height: 28)
        content.addSubview(cancelButton)

        cancelButton.target = self
        cancelButton.action = #selector(cancelTapped)
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }

    func bringToFront() {
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func updateProgress(fraction: Double, downloadedBytes: Int64, totalBytes: Int64) {
        progressBar.isIndeterminate = false
        progressBar.doubleValue = fraction
        let dlMB = Double(downloadedBytes) / (1024.0 * 1024.0)
        if totalBytes > 0 {
            let totMB = Double(totalBytes) / (1024.0 * 1024.0)
            let pct = Int(round(fraction * 100))
            detailLabel.stringValue = String(format: "%.1f MB / %.1f MB（%d%%）", dlMB, totMB, pct)
        } else {
            detailLabel.stringValue = String(format: "已下载 %.1f MB…", dlMB)
        }
    }

    func setIndeterminate(status: String) {
        statusLabel.stringValue = status
        detailLabel.stringValue = "请稍候，完成后将自动重启应用…"
        progressBar.isIndeterminate = true
        progressBar.startAnimation(nil)
        cancelButton.isEnabled = false
    }

    func close() {
        progressBar.stopAnimation(nil)
        panel.orderOut(nil)
        panel.close()
    }

    @objc private func cancelTapped() {
        onCancel()
    }
}
