import Foundation
import AppKit
import Combine
import WebKit

struct HubPreferences: Codable, Equatable {
    var preferredPort: Int = 4400
    var workingDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    var recentWorkingDirectories: [String] = []
    var autoCheckUpdates: Bool = true
    var autoUpdateOnLaunch: Bool = false
    var preferSharedLocalCLI: Bool = false
    var keepRunningInMenuBar: Bool = true
    var showCompactTopBar: Bool = true
    var enableGlobalHotkey: Bool = true
    var lastKnownDarkTheme: Bool? = nil
    var lastKnownChromeRGB: String? = nil

    private static let storageKey = "Antigravity.Preferences.v1"
    private static let legacyStorageKey = "AntigravityHub.Preferences.v1"

    static func load() -> HubPreferences {
        let data = UserDefaults.standard.data(forKey: storageKey)
            ?? UserDefaults.standard.data(forKey: legacyStorageKey)
        guard let data = data,
              let decoded = try? JSONDecoder().decode(HubPreferences.self, from: data) else {
            return HubPreferences()
        }
        return decoded
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    mutating func recordWorkingDirectory(_ path: String) {
        let normalized = (path as NSString).standardizingPath
        workingDirectory = normalized
        var list = recentWorkingDirectories.filter { ($0 as NSString).standardizingPath != normalized }
        list.insert(normalized, at: 0)
        if list.count > 8 {
            list = Array(list.prefix(8))
        }
        recentWorkingDirectories = list
    }
}

enum UpdateStage: Int, Equatable {
    case stopping = 0
    case updating = 1
    case restarting = 2
}

enum WebViewCommand: Equatable {
    case reload
    case goBack
    case goForward
    case zoomIn
    case zoomOut
    case resetZoom
    case find(query: String, backwards: Bool)
    case clearFind
}

@MainActor
final class HubAppController: ObservableObject {
    static let shared = HubAppController()

    @Published var state: HubLifecycleState = .idle
    @Published var preferences: HubPreferences = HubPreferences.load() {
        didSet {
            preferences.save()
        }
    }
    @Published var activeBinaryURL: URL?
    @Published var installedVersion: String = ""
    @Published var hubServerVersion: String = ""
    @Published var currentPort: Int = 4400
    @Published var currentHubURL: URL?
    @Published var updateCheck: CLIUpdateCheckResult?
    @Published var isCheckingUpdate: Bool = false
    @Published var isUpdating: Bool = false
    @Published var dismissUpdateBanner: Bool = false
    @Published var logs: [String] = []
    @Published var showSettingsSheet: Bool = false
    @Published var showLogsSheet: Bool = false
    @Published var showFindBar: Bool = false
    @Published var findQuery: String = ""
    @Published var findMatchStatus: String = ""
    @Published var toastMessage: String?
    @Published var webCommandEvent: (id: UUID, command: WebViewCommand)?
    @Published var webPageTitle: String = "Antigravity"
    @Published var webReloadToken: UUID = UUID()
    @Published var webContentReady: Bool = false
    @Published var webIsDark: Bool? = nil
    @Published var webChromeColor: NSColor? = nil
    @Published var webChromeIsDark: Bool = false
    @Published var updateStage: UpdateStage = .stopping
    @Published var missingStagedWebKitOnMacOS12: Bool = false

    private let processManager = HubProcessManager()
    private var periodicUpdateTimer: Timer?
    private var toastDismissTask: Task<Void, Never>?
    private var hasBootstrapped = false
    private var pendingLaunchDirectory: String?

    private let maxLogEntries = 500
    private let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private init() {
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        if osVer.majorVersion == 12 {
            let stagedWK = "/Library/Apple/System/Library/StagedFrameworks/Safari/WebKit.framework"
            self.missingStagedWebKitOnMacOS12 = !FileManager.default.fileExists(atPath: stagedWK)
        }
        self.webIsDark = self.preferences.lastKnownDarkTheme
        if let savedDark = self.preferences.lastKnownDarkTheme {
            self.webChromeIsDark = savedDark
        } else {
            self.webChromeIsDark = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
        if let savedRGB = self.preferences.lastKnownChromeRGB,
           let parsed = Self.parseCSSColor(savedRGB) {
            self.webChromeColor = parsed
        }
        if self.preferences.recentWorkingDirectories.isEmpty {
            self.preferences.recordWorkingDirectory(self.preferences.workingDirectory)
        }

        processManager.onLog = { [weak self] line in
            Task { @MainActor in
                self?.appendLog(line)
            }
        }
        processManager.onServerVersion = { [weak self] ver in
            Task { @MainActor in
                self?.hubServerVersion = ver
                MenuBarController.shared.refreshMenu()
            }
        }
        processManager.onReady = { [weak self] url, port in
            Task { @MainActor in
                guard let self = self else { return }
                self.currentPort = port
                self.currentHubURL = url
                self.webContentReady = false
                self.state = .running(url: url, port: port)
                self.webReloadToken = UUID()
                MenuBarController.shared.refreshMenu()
                // Fallback reveal timer in case first-paint signal takes longer
                Task {
                    try? await Task.sleep(nanoseconds: 4_500_000_000)
                    if case .running = self.state, !self.webContentReady {
                        self.webContentReady = true
                    }
                }
            }
        }
        processManager.onUnexpectedExit = { [weak self] code, tail in
            Task { @MainActor in
                guard let self = self else { return }
                if self.isUpdating { return }
                let detail = tail.isEmpty
                    ? "agy --hub 意外退出（退出码 \(code)）。"
                    : "agy --hub 意外退出（退出码 \(code)）：\n\(tail)"
                self.state = .failed(detail)
                MenuBarController.shared.refreshMenu()
            }
        }
    }

    // MARK: - Lifecycle

    func bootstrapIfNeeded() {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true
        if let pendingDir = pendingLaunchDirectory {
            pendingLaunchDirectory = nil
            preferences.recordWorkingDirectory(pendingDir)
        }
        NativeNotificationManager.requestPermissionIfNeeded()
        applyGlobalHotkeyPreference()
        setupSleepWakeObserver()
        Task {
            await bootstrapAndStartHub()
        }
        setupPeriodicUpdateTimer()
    }

    func applyGlobalHotkeyPreference() {
        GlobalHotkeyManager.shared.setEnabled(preferences.enableGlobalHotkey) { [weak self] in
            Task { @MainActor in
                self?.toggleMainWindowVisibility()
            }
        }
    }

    func toggleMainWindowVisibility() {
        guard let win = NSApp.windows.first(where: { $0.canBecomeMain }) else {
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        if NSApp.isActive && win.isVisible && !win.isMiniaturized {
            win.orderOut(nil)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
            win.deminiaturize(nil)
        }
    }

    private func setupSleepWakeObserver() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.handleSystemWake()
            }
        }
    }

    private func handleSystemWake() async {
        guard !isUpdating else { return }
        if case .running = state {
            appendLog("系统从休眠中唤醒，正在检查本地 Hub 健康状态...")
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            let ok = await processManager.verifyAliveAndResponsive()
            if !ok {
                appendLog("休眠唤醒后检测到本地 Hub 无响应，正在自动重启恢复...")
                showToast("休眠唤醒，正在自动恢复本地服务...")
                restartHub()
            } else {
                appendLog("本地 Hub 健康检查正常。")
            }
        }
    }

    func bootstrapAndStartHub() async {
        state = .preparingBinary("正在准备内置 Antigravity CLI...")
        appendLog("正在初始化 Antigravity Hub 运行环境...")

        let prepResult = await AgyRuntimeManager.shared.prepareManagedBinary(
            preferSharedLocalPath: preferences.preferSharedLocalCLI,
            log: { [weak self] msg in
                Task { @MainActor in
                    self?.appendLog(msg)
                }
            }
        )

        switch prepResult {
        case .failure(let error):
            state = .failed(error.localizedDescription)
            appendLog("初始化失败：\(error.localizedDescription)")
            MenuBarController.shared.refreshMenu()
            return

        case .success(let info):
            activeBinaryURL = info.binaryURL
            installedVersion = info.version
            MenuBarController.shared.refreshMenu()

            // Optional: auto-update silently on launch before starting Hub
            if preferences.autoUpdateOnLaunch {
                state = .updating("正在检查官方 CLI & Hub 更新...")
                let check = await UpdateManager.shared.checkForUpdate(currentVersion: installedVersion)
                updateCheck = check
                if check.hasUpdate {
                    appendLog("启动自动更新：\(check.message)")
                    await performCLIUpdate(restartHubAfter: true)
                    return
                }
            }

            startHubProcess(binaryURL: info.binaryURL)

            // Non-blocking background update check after Hub starts
            if preferences.autoCheckUpdates {
                Task {
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    await checkForCLIUpdate(userInitiated: false)
                }
            }
        }
    }

    func startHubProcess(binaryURL: URL? = nil) {
        guard let bin = binaryURL ?? activeBinaryURL else {
            Task { await bootstrapAndStartHub() }
            return
        }
        let port = HubProcessManager.pickAvailablePort(preferred: preferences.preferredPort)
        currentPort = port
        webContentReady = false
        state = .starting(port: port)
        MenuBarController.shared.refreshMenu()
        processManager.start(
            binaryURL: bin,
            preferredPort: port,
            workingDirectory: preferences.workingDirectory
        )
    }

    func restartHub() {
        Task {
            appendLog("用户请求重启 Hub...")
            await processManager.stopAsync()
            startHubProcess()
        }
    }

    nonisolated func shutdownSync() {
        processManager.stopSync()
        Task { @MainActor in
            self.periodicUpdateTimer?.invalidate()
            self.periodicUpdateTimer = nil
        }
    }

    // MARK: - Updates

    func checkForCLIUpdate(userInitiated: Bool) async {
        guard !isCheckingUpdate && !isUpdating else { return }
        isCheckingUpdate = true
        defer {
            isCheckingUpdate = false
            MenuBarController.shared.refreshMenu()
        }

        if let bin = activeBinaryURL {
            let fresh = await AgyRuntimeManager.shared.readVersion(at: bin)
            if let v = fresh.version?.raw, !v.isEmpty {
                installedVersion = v
            }
        }

        appendLog("正在检查官方 CLI & Hub 更新（当前 v\(installedVersion.isEmpty ? "unknown" : installedVersion)）...")
        let result = await UpdateManager.shared.checkForUpdate(currentVersion: installedVersion)
        updateCheck = result
        appendLog(result.message)

        if result.hasUpdate {
            dismissUpdateBanner = false
            if userInitiated {
                showToast(result.message)
            } else if let latest = result.latestVersion, !NSApp.isActive {
                NativeNotificationManager.sendUpdateAvailableNotification(
                    latestVersion: latest,
                    currentVersion: result.currentVersion
                )
            }
        } else if userInitiated {
            showToast(result.message)
        }
    }

    func performCLIUpdate(restartHubAfter: Bool = true) async {
        guard !isUpdating else { return }
        isUpdating = true
        dismissUpdateBanner = true
        updateStage = .stopping
        state = .updating("正在停止当前 Hub 服务...")
        MenuBarController.shared.refreshMenu()

        await processManager.stopAsync()

        updateStage = .updating
        state = .updating("正在下载并更新官方 Antigravity CLI & Hub...")

        let expectedLatest = updateCheck?.latestVersion.flatMap { SemVer(parsing: $0) }

        let result: Result<(binaryURL: URL, oldVersion: String, newVersion: String), Error>
        if let bin = activeBinaryURL {
            result = await UpdateManager.shared.performUpdate(
                activeBinaryURL: bin,
                preferSharedLocalPath: preferences.preferSharedLocalCLI,
                expectedLatest: expectedLatest,
                log: { [weak self] msg in
                    Task { @MainActor in
                        self?.appendLog(msg)
                    }
                }
            )
        } else {
            let installRes = await AgyRuntimeManager.shared.installFromOfficialScript(
                preferSharedLocalPath: preferences.preferSharedLocalCLI,
                log: { [weak self] msg in
                    Task { @MainActor in
                        self?.appendLog(msg)
                    }
                }
            )
            result = installRes.map { ($0.binaryURL, "", $0.version) }
        }

        isUpdating = false

        switch result {
        case .success(let info):
            activeBinaryURL = info.binaryURL
            installedVersion = info.newVersion
            updateCheck = CLIUpdateCheckResult(
                currentVersion: info.newVersion,
                latestVersion: info.newVersion,
                latestHubVersion: hubServerVersion.isEmpty ? nil : hubServerVersion,
                highlights: [],
                hasUpdate: false,
                checkedAt: Date(),
                message: "已更新到最新版本 v\(info.newVersion)"
            )
            showToast("CLI & Hub 已更新至 v\(info.newVersion)")
            if restartHubAfter {
                updateStage = .restarting
                state = .updating("更新完成，正在启动新版 Hub...")
                startHubProcess(binaryURL: info.binaryURL)
            }

        case .failure(let error):
            appendLog("更新失败：\(error.localizedDescription)")
            state = .failed("更新失败：\(error.localizedDescription)")
            showToast("更新失败，请查看日志")
        }

        MenuBarController.shared.refreshMenu()
    }

    func installOfficialCLIFromScratch() {
        Task {
            await performCLIUpdate(restartHubAfter: true)
        }
    }

    // MARK: - Actions & Helpers

    func chooseWorkingDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择默认工作目录"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: preferences.workingDirectory)
        if panel.runModal() == .OK, let url = panel.url {
            switchWorkingDirectory(to: url.path)
        }
    }

    func switchWorkingDirectory(to path: String) {
        let normalized = (path as NSString).standardizingPath
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: normalized, isDirectory: &isDir) else {
            showToast("目录不存在：\(normalized)")
            return
        }
        let targetDir = isDir.boolValue
            ? normalized
            : URL(fileURLWithPath: normalized).deletingLastPathComponent().path

        if !hasBootstrapped {
            pendingLaunchDirectory = targetDir
            preferences.recordWorkingDirectory(targetDir)
            return
        }

        if targetDir == (preferences.workingDirectory as NSString).standardizingPath, case .running = state {
            showToast("当前已在该工作目录：\(URL(fileURLWithPath: targetDir).lastPathComponent)")
            return
        }

        preferences.recordWorkingDirectory(targetDir)
        let folderName = URL(fileURLWithPath: targetDir).lastPathComponent
        showToast("已切换工作目录：\(folderName)")
        restartHub()
    }

    func clearWebCache(includeAllSiteData: Bool) {
        let store = WKWebsiteDataStore.default()
        let types: Set<String>
        if includeAllSiteData {
            types = WKWebsiteDataStore.allWebsiteDataTypes()
        } else {
            types = [
                WKWebsiteDataTypeDiskCache,
                WKWebsiteDataTypeMemoryCache,
                WKWebsiteDataTypeOfflineWebApplicationCache,
                WKWebsiteDataTypeFetchCache,
                WKWebsiteDataTypeServiceWorkerRegistrations
            ]
        }

        store.removeData(ofTypes: types, modifiedSince: .distantPast) { [weak self] in
            Task { @MainActor in
                guard let self = self else { return }
                if includeAllSiteData {
                    self.appendLog("已重置全部 WebView 数据（含缓存、LocalStorage 与 Cookie），正在重启本地服务...")
                    self.showToast("已重置全部网页数据，正在重启工作台...")
                    self.restartHub()
                } else {
                    self.appendLog("已清除 WebView 网页缓存，正在刷新页面...")
                    self.showToast("已清除网页缓存并刷新")
                    self.sendWebCommand(.reload)
                }
            }
        }
    }

    func applyWebTheme(isDark: Bool, backgroundHexOrRGB: String?) {
        if let parsed = Self.parseCSSColor(backgroundHexOrRGB) {
            webChromeColor = parsed
            // Derive actual luminance from the rendered background color so icons always have high contrast
            let rgb = parsed.usingColorSpace(.sRGB) ?? parsed
            let luma = 0.299 * rgb.redComponent + 0.587 * rgb.greenComponent + 0.114 * rgb.blueComponent
            let effectiveDark = luma < 0.5
            webIsDark = effectiveDark
            webChromeIsDark = effectiveDark
        } else {
            webChromeColor = nil
            webIsDark = isDark
            webChromeIsDark = isDark
        }

        let effectiveDark = webChromeIsDark
        if preferences.lastKnownDarkTheme != effectiveDark {
            preferences.lastKnownDarkTheme = effectiveDark
        }
        if let rawBg = backgroundHexOrRGB, !rawBg.isEmpty, preferences.lastKnownChromeRGB != rawBg {
            preferences.lastKnownChromeRGB = rawBg
        }

        // IMPORTANT: Do NOT override `NSApp.appearance` or `win.appearance` here!
        // Overriding window/app appearance forces WKWebView's `prefers-color-scheme` media query
        // to stay locked, which breaks the Web Hub's "Follow System" theme option.
        for win in NSApp.windows where win.canBecomeMain {
            if let bg = webChromeColor {
                win.backgroundColor = bg
            }
        }
    }

    private static func parseCSSColor(_ raw: String?) -> NSColor? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let pattern = #"rgba?\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)(?:\s*,\s*([0-9.]+))?\s*\)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
              match.numberOfRanges >= 4,
              let r1 = Range(match.range(at: 1), in: raw),
              let r2 = Range(match.range(at: 2), in: raw),
              let r3 = Range(match.range(at: 3), in: raw),
              let r = Double(raw[r1]),
              let g = Double(raw[r2]),
              let b = Double(raw[r3]) else {
            return nil
        }
        if match.numberOfRanges >= 5, let r4 = Range(match.range(at: 4), in: raw), let alpha = Double(raw[r4]), alpha < 0.5 {
            return nil
        }
        return NSColor(srgbRed: CGFloat(r / 255.0), green: CGFloat(g / 255.0), blue: CGFloat(b / 255.0), alpha: 1.0)
    }

    func copyHubURL() {
        guard let url = currentHubURL else { return }
        let cleanURL = URL(string: "http://localhost:\(currentPort)/")?.absoluteString ?? url.absoluteString
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cleanURL, forType: .string)
        showToast("已复制本地地址：\(cleanURL)")
    }

    func openInDefaultBrowser() {
        guard let url = currentHubURL else { return }
        NSWorkspace.shared.open(url)
    }

    func openLoginInTerminal() {
        let binPath = activeBinaryURL?.path ?? AgyRuntimeManager.shared.managedAgyURL.path
        let escaped = binPath.replacingOccurrences(of: "\"", with: "\\\"")
        let script = """
        tell application "Terminal"
            activate
            do script "\\"\(escaped)\\" login"
        end tell
        """
        if let appleScript = NSAppleScript(source: script) {
            var errDict: NSDictionary?
            appleScript.executeAndReturnError(&errDict)
            if errDict != nil {
                showToast("请在终端中运行：\(binPath) login")
            } else {
                showToast("已在终端中打开登录流程")
            }
        }
    }

    func linkCLIToUserLocal() {
        do {
            try AgyRuntimeManager.shared.linkManagedToUserLocal()
            appendLog("已创建符号链接 ~/.local/bin/agy -> \(AgyRuntimeManager.shared.managedAgyURL.path)")
            showToast("已将内置 CLI 链接到 ~/.local/bin/agy")
        } catch {
            appendLog("链接失败：\(error.localizedDescription)")
            showToast("链接失败：\(error.localizedDescription)")
        }
    }

    func sendWebCommand(_ command: WebViewCommand) {
        webCommandEvent = (UUID(), command)
    }

    func openFindBar() {
        showFindBar = true
    }

    func closeFindBar() {
        showFindBar = false
        findMatchStatus = ""
        sendWebCommand(.clearFind)
    }

    func performFind(backwards: Bool = false) {
        let q = findQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            findMatchStatus = ""
            sendWebCommand(.clearFind)
            return
        }
        sendWebCommand(.find(query: q, backwards: backwards))
    }

    func appendLog(_ message: String) {
        let stamp = timeFormatter.string(from: Date())
        let lines = message.components(separatedBy: .newlines)
        for line in lines where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            logs.append("[\(stamp)] \(line)")
        }
        if logs.count > maxLogEntries {
            logs.removeFirst(logs.count - maxLogEntries)
        }
    }

    func clearLogs() {
        logs.removeAll()
    }

    func showToast(_ message: String) {
        toastMessage = message
        toastDismissTask?.cancel()
        toastDismissTask = Task {
            try? await Task.sleep(nanoseconds: 3_600_000_000)
            if !Task.isCancelled {
                toastMessage = nil
            }
        }
    }

    private func setupPeriodicUpdateTimer() {
        periodicUpdateTimer?.invalidate()
        // Check every 6 hours while app stays open
        periodicUpdateTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, self.preferences.autoCheckUpdates else { return }
                await self.checkForCLIUpdate(userInitiated: false)
            }
        }
    }
}
