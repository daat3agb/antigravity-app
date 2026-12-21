import AppKit
import Foundation

/// Native macOS 12+ menu bar status item (`NSStatusBar`) for quick window toggle, Hub control, and CLI update checks.
@MainActor
final class MenuBarController: NSObject {
    static let shared = MenuBarController()

    private var statusItem: NSStatusItem?

    private override init() {
        super.init()
    }

    func setup() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            if let img = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Antigravity") {
                img.isTemplate = true
                button.image = img
            } else {
                button.title = "AG"
            }
            button.toolTip = "Antigravity"
        }
        statusItem = item
        refreshMenu()
    }

    func refreshMenu() {
        guard let item = statusItem else { return }
        let controller = HubAppController.shared
        let menu = NSMenu()

        let statusTitle: String
        switch controller.state {
        case .running(_, let port):
            statusTitle = "● Hub 运行中 (127.0.0.1:\(port))"
        case .starting:
            statusTitle = "◐ 正在启动 Hub..."
        case .preparingBinary:
            statusTitle = "◐ 正在准备 CLI..."
        case .updating:
            statusTitle = "↻ 正在更新 CLI & Hub..."
        case .failed:
            statusTitle = "✕ Hub 未运行"
        case .idle:
            statusTitle = "○ 空闲"
        }

        let statusMenuItem = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)

        let versionTitle: String
        if controller.installedVersion.isEmpty {
            versionTitle = "内置 CLI：检测中"
        } else if !controller.hubServerVersion.isEmpty {
            versionTitle = "CLI v\(controller.installedVersion) · Hub v\(controller.hubServerVersion)"
        } else {
            versionTitle = "内置 CLI：v\(controller.installedVersion)"
        }
        let versionItem = NSMenuItem(title: versionTitle, action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        menu.addItem(versionItem)

        if let quotaSummary = controller.quotaSnapshot?.primaryMenuSummary {
            let quotaItem = NSMenuItem(title: "额度：\(quotaSummary)", action: nil, keyEquivalent: "")
            quotaItem.isEnabled = false
            menu.addItem(quotaItem)
        }

        menu.addItem(.separator())

        let hotkeyHint = controller.preferences.enableGlobalHotkey
            ? " (\(controller.preferences.globalHotkeyPreset.displayLabel))"
            : ""
        let showItem = NSMenuItem(title: "显示 / 隐藏主窗口\(hotkeyHint)", action: #selector(showMainWindow), keyEquivalent: "")
        showItem.target = self
        menu.addItem(showItem)

        if let appUpdate = controller.availableAppUpdate {
            let appUpItem = NSMenuItem(
                title: "升级客户端至 v\(appUpdate.availableVersion) 并重启",
                action: #selector(performAppSelfUpdate),
                keyEquivalent: ""
            )
            appUpItem.target = self
            menu.addItem(appUpItem)
        }

        if controller.updateCheck?.hasUpdate == true, let latest = controller.updateCheck?.latestVersion {
            let updateNow = NSMenuItem(title: "立即更新至 v\(latest) 并重启 Hub", action: #selector(performUpdateNow), keyEquivalent: "")
            updateNow.target = self
            menu.addItem(updateNow)
        }

        let checkItem = NSMenuItem(title: "检查官方 CLI & Hub 更新", action: #selector(checkUpdates), keyEquivalent: "")
        checkItem.target = self
        menu.addItem(checkItem)

        let checkAppItem = NSMenuItem(title: "检查客户端自身更新", action: #selector(checkAppUpdates), keyEquivalent: "")
        checkAppItem.target = self
        menu.addItem(checkAppItem)

        let awakeItem = NSMenuItem(
            title: controller.preferences.keepComputerAwake ? "✓ 防止电脑休眠（已开启）" : "防止电脑休眠",
            action: #selector(toggleKeepAwake),
            keyEquivalent: ""
        )
        awakeItem.target = self
        menu.addItem(awakeItem)

        let refreshQuotaItem = NSMenuItem(title: "刷新模型额度", action: #selector(refreshQuota), keyEquivalent: "")
        refreshQuotaItem.target = self
        menu.addItem(refreshQuotaItem)

        let restartItem = NSMenuItem(title: "重启 Hub 服务", action: #selector(restartHub), keyEquivalent: "")
        restartItem.target = self
        menu.addItem(restartItem)

        let browserItem = NSMenuItem(title: "在浏览器中打开", action: #selector(openBrowser), keyEquivalent: "")
        browserItem.target = self
        browserItem.isEnabled = controller.currentHubURL != nil
        menu.addItem(browserItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "设置...", action: #selector(openSettings), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let quitItem = NSMenuItem(title: "退出 Antigravity", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
    }

    @objc private func showMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let win = NSApp.windows.first(where: { $0.canBecomeMain }) {
            win.makeKeyAndOrderFront(nil)
            win.deminiaturize(nil)
        }
    }

    @objc private func checkUpdates() {
        showMainWindow()
        Task {
            await HubAppController.shared.checkForCLIUpdate(userInitiated: true)
        }
    }

    @objc private func performUpdateNow() {
        showMainWindow()
        Task {
            await HubAppController.shared.performCLIUpdate(restartHubAfter: true)
        }
    }

    @objc private func checkAppUpdates() {
        showMainWindow()
        Task {
            await HubAppController.shared.checkForAppSelfUpdate(userInitiated: true)
        }
    }

    @objc private func performAppSelfUpdate() {
        showMainWindow()
        Task {
            await HubAppController.shared.applyAppSelfUpdate()
        }
    }

    @objc private func restartHub() {
        HubAppController.shared.restartHub()
    }

    @objc private func toggleKeepAwake() {
        HubAppController.shared.toggleKeepAwake()
    }

    @objc private func refreshQuota() {
        Task {
            await HubAppController.shared.refreshQuotaUsage(userInitiated: true)
        }
    }

    @objc private func openBrowser() {
        HubAppController.shared.openInDefaultBrowser()
    }

    @objc private func openSettings() {
        showMainWindow()
        HubAppController.shared.showSettingsSheet = true
    }

    @objc private func quitApp() {
        AppDelegate.isQuitting = true
        NSApp.terminate(nil)
    }
}
