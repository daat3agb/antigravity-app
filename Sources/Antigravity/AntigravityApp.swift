import SwiftUI
import AppKit
import CoreServices

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    static var isQuitting = false
    private var termSignalSource: DispatchSourceSignal?
    private var intSignalSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Single-instance guard: if another copy of this app is already running, activate it and exit cleanly
        if let bundleID = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            if let existing = others.first {
                existing.activate(options: [.activateIgnoringOtherApps])
                NSApp.terminate(nil)
                return
            }
        }

        NSApp.setActivationPolicy(.regular)
        claimAntigravityURLScheme()
        installSignalHandlers()
        Task { @MainActor in
            MenuBarController.shared.setup()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                self.attachWindowDelegate()
            }
        }
    }

    private func installSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSrc.setEventHandler {
            Self.isQuitting = true
            NSApp.terminate(nil)
        }
        termSrc.resume()
        termSignalSource = termSrc

        signal(SIGINT, SIG_IGN)
        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSrc.setEventHandler {
            Self.isQuitting = true
            NSApp.terminate(nil)
        }
        intSrc.resume()
        intSignalSource = intSrc
    }

    /// Claims `antigravity://` and `agy://` so browser OAuth callbacks return to this native macOS app
    /// instead of waking up Windows Antigravity via Parallels Desktop.
    private func claimAntigravityURLScheme() {
        guard let bundleID = Bundle.main.bundleIdentifier as CFString? else { return }
        _ = LSSetDefaultHandlerForURLScheme("antigravity" as CFString, bundleID)
        _ = LSSetDefaultHandlerForURLScheme("agy" as CFString, bundleID)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard !urls.isEmpty else { return }
        application.activate(ignoringOtherApps: true)
        if let win = application.windows.first(where: { $0.canBecomeMain }) {
            win.makeKeyAndOrderFront(nil)
            win.deminiaturize(nil)
        }

        let fileURLs = urls.filter { $0.isFileURL }
        let customSchemeURLs = urls.filter { !$0.isFileURL }

        Task { @MainActor in
            let controller = HubAppController.shared
            if let firstFile = fileURLs.first {
                controller.appendLog("通过拖拽/打开方式切换目录：\(firstFile.path)")
                controller.switchWorkingDirectory(to: firstFile.path)
            }
            if !customSchemeURLs.isEmpty {
                for url in customSchemeURLs {
                    let redacted = url.scheme.map { "\($0)://..." } ?? "callback"
                    controller.appendLog("收到系统回调链接：\(redacted)")
                }
                controller.sendWebCommand(.reload)
                controller.showToast("已返回 Antigravity，正在刷新登录状态...")
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            if let win = sender.windows.first(where: { $0.canBecomeMain }) {
                win.makeKeyAndOrderFront(nil)
            }
        }
        sender.activate(ignoringOtherApps: true)
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return !HubPreferences.load().keepRunningInMenuBar
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Self.isQuitting = true
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        GlobalHotkeyManager.shared.unregister()
        KeepAwakeManager.shared.disable()
        // Ensure child `agy --hub` process is always cleanly terminated on quit
        HubAppController.shared.shutdownSync()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if !Self.isQuitting && HubPreferences.load().keepRunningInMenuBar {
            sender.orderOut(nil)
            return false
        }
        return true
    }

    private func attachWindowDelegate() {
        for win in NSApp.windows where win.canBecomeMain {
            win.delegate = self
            win.title = "Antigravity"
            win.styleMask.insert(.fullSizeContentView)
            win.titlebarAppearsTransparent = true
            win.titleVisibility = .hidden
            win.setFrameAutosaveName("AntigravityMainWindow")
        }
    }
}

@main
struct AntigravityMainApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var controller = HubAppController.shared

    var body: some Scene {
        WindowGroup("Antigravity") {
            MainWindowView(controller: controller)
                .frame(minWidth: 960, idealWidth: 1280, minHeight: 640, idealHeight: 820)
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            // Prevent accidental Cmd+N duplicate windows sharing the same Hub state
            CommandGroup(replacing: .newItem) {}

            CommandGroup(replacing: .appSettings) {
                Button("设置...") {
                    controller.showSettingsSheet = true
                }
                .keyboardShortcut(",", modifiers: .command)
            }

            CommandGroup(after: .appInfo) {
                Button("检查客户端自身更新...") {
                    Task { await controller.checkForAppSelfUpdate(userInitiated: true) }
                }
                .keyboardShortcut("u", modifiers: [.command, .shift])

                Button("检查官方 CLI & Hub 更新...") {
                    Task { await controller.checkForCLIUpdate(userInitiated: true) }
                }
                .keyboardShortcut("u", modifiers: .command)

                Button("立即更新内置 CLI & Hub") {
                    Task { await controller.performCLIUpdate(restartHubAfter: true) }
                }
                .disabled(controller.isUpdating)

                Divider()

                Button("登录 Google 账号 (agy login)...") {
                    controller.openLoginInTerminal()
                }

                Button("将内置 CLI 链接到终端 (~/.local/bin/agy)") {
                    controller.linkCLIToUserLocal()
                }
            }

            CommandMenu("Hub") {
                Group {
                    Button("页内查找...") {
                        controller.openFindBar()
                    }
                    .keyboardShortcut("f", modifiers: .command)

                    Button("查找下一个") {
                        controller.performFind(backwards: false)
                    }
                    .keyboardShortcut("g", modifiers: .command)

                    Button("查找上一个") {
                        controller.performFind(backwards: true)
                    }
                    .keyboardShortcut("g", modifiers: [.command, .shift])

                    Divider()

                    Button("刷新页面") {
                        controller.sendWebCommand(.reload)
                    }
                    .keyboardShortcut("r", modifiers: .command)

                    Button("重启 agy --hub 服务") {
                        controller.restartHub()
                    }
                    .keyboardShortcut("r", modifiers: [.command, .shift])

                    Divider()

                    Button("后退") {
                        controller.sendWebCommand(.goBack)
                    }
                    .keyboardShortcut("[", modifiers: .command)

                    Button("前进") {
                        controller.sendWebCommand(.goForward)
                    }
                    .keyboardShortcut("]", modifiers: .command)

                    Divider()
                }

                Group {
                    Button("放大页面") {
                        controller.sendWebCommand(.zoomIn)
                    }
                    .keyboardShortcut("+", modifiers: .command)

                    Button("缩小页面") {
                        controller.sendWebCommand(.zoomOut)
                    }
                    .keyboardShortcut("-", modifiers: .command)

                    Button("重置缩放") {
                        controller.sendWebCommand(.resetZoom)
                    }
                    .keyboardShortcut("0", modifiers: .command)

                    Divider()

                    Button("切换工作目录...") {
                        controller.chooseWorkingDirectory()
                    }
                    .keyboardShortcut("o", modifiers: .command)

                    Button("在默认浏览器中打开") {
                        controller.openInDefaultBrowser()
                    }
                    .keyboardShortcut("o", modifiers: [.command, .shift])

                    Divider()

                    Button(controller.preferences.showCompactTopBar ? "隐藏顶部控制条" : "显示顶部控制条") {
                        controller.preferences.showCompactTopBar.toggle()
                    }
                    .keyboardShortcut("t", modifiers: [.command, .option])

                    Button("查看运行日志...") {
                        controller.showLogsSheet = true
                    }
                    .keyboardShortcut("l", modifiers: .command)
                }
            }
        }
    }
}
