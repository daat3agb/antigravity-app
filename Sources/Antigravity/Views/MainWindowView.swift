import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct MainWindowView: View {
    @ObservedObject var controller: HubAppController

    private var chromeBackgroundColor: Color {
        if let custom = controller.webChromeColor {
            return Color(nsColor: custom)
        }
        return controller.webChromeIsDark
            ? Color(red: 0.08, green: 0.08, blue: 0.09)
            : Color(red: 0.98, green: 0.98, blue: 0.99)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                if controller.preferences.showCompactTopBar {
                    UnifiedTitleBar(controller: controller, backgroundColor: chromeBackgroundColor)
                    Divider().opacity(0.45)
                } else {
                    ImmersiveTopStrip(controller: controller, backgroundColor: chromeBackgroundColor)
                }

                if controller.missingStagedWebKitOnMacOS12 {
                    SafariUpdateWarningBanner()
                    Divider().opacity(0.45)
                }

                mainContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(chromeBackgroundColor)

            if let toast = controller.toastMessage {
                Text(toast)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.black.opacity(0.82))
                    )
                    .shadow(color: Color.black.opacity(0.24), radius: 10, y: 4)
                    .padding(.bottom, 18)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .frame(minWidth: 900, minHeight: 620)
        .edgesIgnoringSafeArea(.top)
        .onAppear {
            controller.bootstrapIfNeeded()
        }
        .sheet(isPresented: $controller.showSettingsSheet) {
            SettingsSheetView(controller: controller)
                .preferredColorScheme(controller.webIsDark.map { $0 ? .dark : .light })
        }
        .sheet(isPresented: $controller.showLogsSheet) {
            LogsSheetView(controller: controller)
                .preferredColorScheme(controller.webIsDark.map { $0 ? .dark : .light })
        }
    }

    @ViewBuilder
    private var mainContent: some View {
        switch controller.state {
        case .idle:
            BrandedSplashView(
                title: "Antigravity",
                subtitle: "正在初始化运行环境...",
                updateStage: nil,
                backgroundColor: chromeBackgroundColor,
                isDarkChrome: controller.webChromeIsDark
            )

        case .preparingBinary(let msg):
            BrandedSplashView(
                title: "Antigravity",
                subtitle: msg,
                updateStage: nil,
                backgroundColor: chromeBackgroundColor,
                isDarkChrome: controller.webChromeIsDark
            )

        case .starting:
            BrandedSplashView(
                title: "Antigravity",
                subtitle: "正在启动本地工作台...",
                updateStage: nil,
                backgroundColor: chromeBackgroundColor,
                isDarkChrome: controller.webChromeIsDark
            )

        case .updating(let msg):
            BrandedSplashView(
                title: controller.isApplyingAppUpdate ? "正在升级 Antigravity 客户端" : "正在更新内置 CLI & Hub",
                subtitle: msg,
                updateStage: controller.isApplyingAppUpdate ? nil : controller.updateStage,
                backgroundColor: chromeBackgroundColor,
                isDarkChrome: controller.webChromeIsDark
            )

        case .running(let url, _):
            ZStack(alignment: .topTrailing) {
                HubWebView(
                    url: url,
                    reloadToken: controller.webReloadToken,
                    restoreRoute: controller.routeToRestoreOnBoot,
                    commandEvent: controller.webCommandEvent,
                    onTitleChange: { title in
                        controller.webPageTitle = title
                    },
                    onToast: { msg in
                        controller.showToast(msg)
                    },
                    onContentReady: {
                        withAnimation(.easeOut(duration: 0.25)) {
                            controller.webContentReady = true
                        }
                    },
                    onThemeChange: { isDark, bg in
                        controller.applyWebTheme(isDark: isDark, backgroundHexOrRGB: bg)
                    },
                    onRouteChange: { route in
                        controller.recordWebRoute(route)
                    },
                    onFindResult: { found in
                        controller.findMatchStatus = found ? "" : "无匹配项"
                    }
                )
                .opacity(controller.webContentReady ? 1 : 0)

                if controller.showFindBar && controller.webContentReady {
                    FloatingFindBar(controller: controller)
                        .padding(.top, 10)
                        .padding(.trailing, 14)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                if !controller.webContentReady {
                    BrandedSplashView(
                        title: "Antigravity",
                        subtitle: "正在载入工作台界面...",
                        updateStage: nil,
                        backgroundColor: chromeBackgroundColor,
                        isDarkChrome: controller.webChromeIsDark
                    )
                    .transition(.opacity)
                }
            }

        case .failed(let message):
            ErrorRecoveryView(
                message: message,
                hasBinary: controller.activeBinaryURL != nil || AgyRuntimeManager.shared.hasManagedBinary,
                onRetry: {
                    Task { await controller.bootstrapAndStartHub() }
                },
                onInstallOfficial: {
                    controller.installOfficialCLIFromScratch()
                },
                onLogin: {
                    controller.openLoginInTerminal()
                },
                onViewLogs: {
                    controller.showLogsSheet = true
                }
            )
        }
    }
}

// MARK: - Native Window Drag Area (for Unified Titlebar)

private struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> DragNSView {
        DragNSView()
    }

    func updateNSView(_ nsView: DragNSView, context: Context) {}

    final class DragNSView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                window?.performZoom(nil)
            } else {
                window?.performDrag(with: event)
            }
        }
    }
}

// MARK: - Minimal Immersive Top Strip (keeps traffic lights & drag area clear of Web UI)

private struct ImmersiveTopStrip: View {
    @ObservedObject var controller: HubAppController
    let backgroundColor: Color
    @State private var hovering = false

    private var iconFg: Color {
        controller.webChromeIsDark ? Color.white.opacity(0.75) : Color.black.opacity(0.6)
    }

    var body: some View {
        ZStack {
            WindowDragArea()
            HStack(spacing: 8) {
                Spacer()
                if let appUpdate = controller.availableAppUpdate,
                   !controller.dismissAppUpdateBanner,
                   !controller.isApplyingAppUpdate {
                    AppUpdateTitlebarPill(
                        info: appUpdate,
                        isDarkChrome: controller.webChromeIsDark,
                        onUpdateNow: { Task { await controller.applyAppSelfUpdate(appUpdate) } },
                        onDismiss: { controller.dismissAppUpdateBanner = true }
                    )
                }
                if hovering {
                    Button(action: {
                        controller.preferences.showCompactTopBar = true
                    }) {
                        HStack(spacing: 4) {
                            Image(systemName: "menubar.rectangle")
                                .font(.system(size: 10.5))
                            Text("显示顶栏")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundColor(iconFg)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(
                            Capsule()
                                .fill(controller.webChromeIsDark ? Color.white.opacity(0.12) : Color.black.opacity(0.07))
                        )
                    }
                    .buttonStyle(.plain)
                    .transition(.opacity)
                }
            }
            .padding(.trailing, 10)
        }
        .frame(height: 28)
        .background(backgroundColor)
        .onHover { isHovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                hovering = isHovering
            }
        }
    }
}

// MARK: - Floating In-Page Find Bar (⌘F)

private struct FloatingFindBar: View {
    @ObservedObject var controller: HubAppController
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5))
                .foregroundColor(.secondary)

            TextField("在页面中查找...", text: $controller.findQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .frame(width: 190)
                .focused($isFocused)
                .onSubmit {
                    controller.performFind(backwards: false)
                }
                .onChange(of: controller.findQuery) { _ in
                    controller.performFind(backwards: false)
                }

            if !controller.findMatchStatus.isEmpty {
                Text(controller.findMatchStatus)
                    .font(.system(size: 11))
                    .foregroundColor(.orange)
            }

            Divider().frame(height: 14)

            Button(action: { controller.performFind(backwards: true) }) {
                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .help("上一个 (⇧⌘G)")

            Button(action: { controller.performFind(backwards: false) }) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .help("下一个 (⌘G)")

            Button(action: { controller.closeFindBar() }) {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(.cancelAction)
            .help("关闭 (Esc)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color(NSColor.controlBackgroundColor))
                .shadow(color: Color.black.opacity(0.24), radius: 10, y: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(Color.primary.opacity(0.12), lineWidth: 1)
        )
        .onAppear {
            isFocused = true
        }
    }
}

// MARK: - Native Popup Menu Helper (prevents SwiftUI Menu/NSPopUpButton color shift on focus/sheet change)

private final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, actionHandler: @escaping () -> Void) {
        self.handler = actionHandler
        super.init(title: title, action: #selector(trigger), keyEquivalent: "")
        self.target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func trigger() {
        handler()
    }
}

private enum NativePopupHelper {
    static func showMenu(_ items: [NSMenuItem]) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in items {
            menu.addItem(item)
        }
        guard let event = NSApp.currentEvent,
              let contentView = event.window?.contentView else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
            return
        }
        let locInView = contentView.convert(event.locationInWindow, from: nil)
        let popupPoint = NSPoint(x: locInView.x - 4, y: locInView.y - 12)
        menu.popUp(positioning: nil, at: popupPoint, in: contentView)
    }
}

// MARK: - Unified Single Titlebar (Traffic Lights + Minimal Controls)

private struct UnifiedTitleBar: View {
    @ObservedObject var controller: HubAppController
    let backgroundColor: Color

    private var statusColor: Color {
        switch controller.state {
        case .running: return .green
        case .starting, .preparingBinary, .updating: return .orange
        case .failed: return .red
        case .idle: return .gray
        }
    }

    private var statusTooltip: String {
        switch controller.state {
        case .running(_, let port): return "运行中（本地端口 \(port)）"
        case .starting: return "正在启动服务..."
        case .preparingBinary: return "正在准备内置 CLI..."
        case .updating: return "正在更新 CLI & Hub..."
        case .failed: return "服务已停止"
        case .idle: return "空闲"
        }
    }

    private var isDarkChrome: Bool {
        controller.webChromeIsDark
    }

    private var primaryFg: Color {
        isDarkChrome ? Color.white.opacity(0.92) : Color.black.opacity(0.86)
    }

    private var iconFg: Color {
        isDarkChrome ? Color.white.opacity(0.76) : Color.black.opacity(0.62)
    }

    private var pillFill: Color {
        isDarkChrome ? Color.white.opacity(0.11) : Color.black.opacity(0.06)
    }

    private var currentFolderName: String {
        URL(fileURLWithPath: controller.preferences.workingDirectory).lastPathComponent
    }

    @State private var isDropTargeted: Bool = false

    var body: some View {
        ZStack {
            WindowDragArea()

            HStack(spacing: 10) {
                // Leading clearance for native macOS traffic lights (close / minimize / zoom)
                Spacer().frame(width: 72)

                statusDot
                workspaceMenu
                versionBadge

                Spacer(minLength: 16)

                if controller.preferences.showQuotaRingInTitleBar {
                    QuotaTitlebarPill(
                        controller: controller,
                        isDarkChrome: isDarkChrome,
                        iconFg: iconFg,
                        pillFill: pillFill
                    )
                }

                if let appUpdate = controller.availableAppUpdate,
                   !controller.dismissAppUpdateBanner,
                   !controller.isApplyingAppUpdate {
                    AppUpdateTitlebarPill(
                        info: appUpdate,
                        isDarkChrome: isDarkChrome,
                        onUpdateNow: { Task { await controller.applyAppSelfUpdate(appUpdate) } },
                        onDismiss: { controller.dismissAppUpdateBanner = true }
                    )
                    .transition(.opacity)
                }

                rightActions
            }
            .padding(.trailing, 12)
        }
        .frame(height: 38)
        .background(isDropTargeted ? Color.accentColor.opacity(0.18) : backgroundColor)
        .onDrop(of: [UTType.fileURL], isTargeted: $isDropTargeted) { providers in
            guard let provider = providers.first else { return false }
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                var droppedURL: URL?
                if let data = item as? Data {
                    droppedURL = URL(dataRepresentation: data, relativeTo: nil)
                } else if let url = item as? URL {
                    droppedURL = url
                }
                guard let url = droppedURL, url.isFileURL else { return }
                Task { @MainActor in
                    controller.switchWorkingDirectory(to: url.path)
                }
            }
            return true
        }
    }

    private var statusDot: some View {
        Circle()
            .fill(statusColor)
            .frame(width: 7.5, height: 7.5)
            .help(statusTooltip)
    }

    private var workspaceMenu: some View {
        Button(action: { showWorkspacePopup() }) {
            HStack(spacing: 5) {
                Image(systemName: "folder")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(iconFg)
                Text(currentFolderName)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(primaryFg)
                    .lineLimit(1)
                if !controller.preferences.additionalDirectories.isEmpty {
                    Text("+\(controller.preferences.additionalDirectories.count)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(.accentColor)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.accentColor.opacity(0.16)))
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundColor(iconFg.opacity(0.8))
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("切换主工作目录或附加额外目录：\(controller.preferences.workingDirectory)")
    }

    private func showWorkspacePopup() {
        var items: [NSMenuItem] = []

        let recentHeader = NSMenuItem(title: "主工作目录（最近使用）", action: nil, keyEquivalent: "")
        recentHeader.isEnabled = false
        items.append(recentHeader)

        for dir in controller.preferences.recentWorkingDirectories {
            let name = URL(fileURLWithPath: dir).lastPathComponent
            let title = (dir == controller.preferences.workingDirectory) ? "✓ \(name)" : "   \(name)"
            items.append(ActionMenuItem(title: title) {
                if dir != controller.preferences.workingDirectory {
                    controller.switchWorkingDirectory(to: dir)
                }
            })
        }

        items.append(.separator())
        items.append(ActionMenuItem(title: "切换主工作目录...") {
            controller.chooseWorkingDirectory()
        })
        items.append(ActionMenuItem(title: "附加额外目录到工作区 (--add-dir)...") {
            controller.chooseAdditionalDirectory()
        })

        if !controller.preferences.additionalDirectories.isEmpty {
            items.append(.separator())
            let extraHeader = NSMenuItem(title: "已附加目录（点击移除）", action: nil, keyEquivalent: "")
            extraHeader.isEnabled = false
            items.append(extraHeader)

            for extra in controller.preferences.additionalDirectories {
                let name = URL(fileURLWithPath: extra).lastPathComponent
                items.append(ActionMenuItem(title: "✕  \(name)") {
                    controller.removeAdditionalDirectory(extra)
                })
            }
        }

        NativePopupHelper.showMenu(items)
    }

    private var versionBadge: some View {
        let hasCLIUpdate = (controller.updateCheck?.hasUpdate == true) && !controller.dismissUpdateBanner && !controller.isUpdating
        return Button(action: {
            if hasCLIUpdate, let check = controller.updateCheck {
                showCLIUpdatePopup(check: check)
            } else {
                Task { await controller.checkForCLIUpdate(userInitiated: true) }
            }
        }) {
            HStack(spacing: 4) {
                if controller.isCheckingUpdate {
                    ProgressView()
                        .scaleEffect(0.48)
                        .frame(width: 10, height: 10)
                } else if hasCLIUpdate {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 10.5))
                        .foregroundColor(.accentColor)
                }
                Text(versionLabel(hasCLIUpdate: hasCLIUpdate))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundColor(hasCLIUpdate ? .accentColor : iconFg)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule()
                    .fill(
                        hasCLIUpdate
                            ? Color.accentColor.opacity(0.18)
                            : pillFill
                    )
            )
        }
        .buttonStyle(.plain)
        .help(hasCLIUpdate ? "官方 CLI & Hub 有新版本，点击查看并升级" : "点击检查官方 CLI & Hub 更新 (⌘U)")
    }

    private func versionLabel(hasCLIUpdate: Bool) -> String {
        if hasCLIUpdate, let latest = controller.updateCheck?.latestVersion {
            return "CLI 更新 v\(latest)"
        }
        return controller.installedVersion.isEmpty ? "CLI" : "v\(controller.installedVersion)"
    }

    private func showCLIUpdatePopup(check: CLIUpdateCheckResult) {
        let latest = check.latestVersion ?? ""
        let header = NSMenuItem(title: "官方 CLI & Hub 新版本 v\(latest)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        let sub = NSMenuItem(title: "当前版本：v\(check.currentVersion)", action: nil, keyEquivalent: "")
        sub.isEnabled = false

        let items: [NSMenuItem] = [
            header,
            sub,
            .separator(),
            ActionMenuItem(title: "立即更新并重启 Hub") {
                Task { await controller.performCLIUpdate(restartHubAfter: true) }
            },
            ActionMenuItem(title: "稍后提醒") {
                controller.dismissUpdateBanner = true
            }
        ]
        NativePopupHelper.showMenu(items)
    }

    private var rightActions: some View {
        HStack(spacing: 6) {
            Button(action: { controller.sendWebCommand(.reload) }) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(iconFg)
                    .frame(width: 26, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("刷新页面 (⌘R)")

            moreMenu

            Button(action: { controller.showSettingsSheet = true }) {
                Image(systemName: "gearshape")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(iconFg)
                    .frame(width: 26, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("设置与自动更新 (⌘,)")
        }
    }

    private var moreMenu: some View {
        Button(action: { showMorePopup() }) {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(iconFg)
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("更多操作")
    }

    private func showMorePopup() {
        let items: [NSMenuItem] = [
            ActionMenuItem(title: "页内查找... (⌘F)") { controller.openFindBar() },
            ActionMenuItem(title: "后退 (⌘[)") { controller.sendWebCommand(.goBack) },
            ActionMenuItem(title: "前进 (⌘])") { controller.sendWebCommand(.goForward) },
            .separator(),
            ActionMenuItem(title: "重启本地服务 (⇧⌘R)") { controller.restartHub() },
            ActionMenuItem(title: "在默认浏览器中打开 (⇧⌘O)") { controller.openInDefaultBrowser() },
            ActionMenuItem(title: "复制本地地址") { controller.copyHubURL() },
            .separator(),
            ActionMenuItem(title: "检查官方 CLI & Hub 更新 (⌘U)") {
                Task { await controller.checkForCLIUpdate(userInitiated: true) }
            },
            ActionMenuItem(title: "检查客户端自身更新 (⇧⌘U)") {
                Task { await controller.checkForAppSelfUpdate(userInitiated: true) }
            },
            ActionMenuItem(title: "登录 Google 账号 (agy login)") { controller.openLoginInTerminal() },
            ActionMenuItem(title: "查看运行日志 (⌘L)") { controller.showLogsSheet = true },
            .separator(),
            ActionMenuItem(title: "隐藏顶栏进入沉浸模式 (⌥⌘T)") {
                controller.preferences.showCompactTopBar = false
                controller.showToast("已隐藏顶栏，按 ⌥⌘T 可随时恢复")
            }
        ]
        NativePopupHelper.showMenu(items)
    }
}

// MARK: - Safari 17 Warning Banner (for macOS 12 machines without Safari update)

private struct SafariUpdateWarningBanner: View {
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
            Text("检测到当前 macOS 12 尚未安装 Safari 17 更新，内置页面可能无法正常渲染，建议前往「系统偏好设置 → 软件更新」升级 Safari。")
                .font(.system(size: 12))
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.12))
    }
}

// MARK: - Quota Circular Progress Ring Titlebar Pill & Popover Dashboard

private func quotaRingColor(percent: Int, isDark: Bool) -> Color {
    if percent >= 50 {
        return isDark
            ? Color(red: 0.25, green: 0.84, blue: 0.45)
            : Color(red: 0.14, green: 0.62, blue: 0.28)
    } else if percent >= 20 {
        return isDark
            ? Color(red: 1.0, green: 0.68, blue: 0.12)
            : Color(red: 0.84, green: 0.48, blue: 0.0)
    } else {
        return isDark
            ? Color(red: 1.0, green: 0.34, blue: 0.30)
            : Color(red: 0.84, green: 0.12, blue: 0.14)
    }
}

private struct MiniCircularProgressRing: View {
    let fraction: Double
    let color: Color
    let isDark: Bool

    var body: some View {
        ZStack {
            Circle()
                .stroke(
                    isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.12),
                    lineWidth: 2.2
                )
            Circle()
                .trim(from: 0, to: CGFloat(max(0.02, min(1.0, fraction))))
                .stroke(
                    color,
                    style: StrokeStyle(lineWidth: 2.2, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 13, height: 13)
    }
}

private struct QuotaTitlebarPill: View {
    @ObservedObject var controller: HubAppController
    let isDarkChrome: Bool
    let iconFg: Color
    let pillFill: Color

    var body: some View {
        Button(action: {
            controller.showQuotaPopover.toggle()
            if controller.showQuotaPopover && controller.quotaSnapshot == nil {
                Task { await controller.refreshQuotaUsage(userInitiated: false) }
            }
        }) {
            HStack(spacing: 7) {
                if let snap = controller.quotaSnapshot, !snap.items.isEmpty {
                    if let fh = snap.geminiFiveHour, let wk = snap.geminiWeekly {
                        miniMetric(prefix: "5h", item: fh)
                        Rectangle()
                            .fill(isDarkChrome ? Color.white.opacity(0.16) : Color.black.opacity(0.14))
                            .frame(width: 1, height: 10)
                        miniMetric(prefix: "周", item: wk)
                    } else if let first = snap.items.first {
                        miniMetric(prefix: first.windowName, item: first)
                    }
                } else if controller.isRefreshingQuota {
                    ProgressView()
                        .scaleEffect(0.48)
                        .frame(width: 12, height: 12)
                    Text("额度")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(iconFg)
                } else {
                    Image(systemName: "chart.pie")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(iconFg)
                    Text("额度")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(iconFg)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(Capsule().fill(pillFill))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("点击查看模型额度进度圆环详情")
        .popover(isPresented: $controller.showQuotaPopover, arrowEdge: .bottom) {
            QuotaRingsPopoverView(controller: controller, isDarkChrome: isDarkChrome)
                .preferredColorScheme(isDarkChrome ? .dark : .light)
        }
    }

    private func miniMetric(prefix: String, item: QuotaRingItem) -> some View {
        let color = quotaRingColor(percent: item.remainingPercent, isDark: isDarkChrome)
        return HStack(spacing: 4) {
            MiniCircularProgressRing(fraction: item.fraction, color: color, isDark: isDarkChrome)
            Text("\(prefix) \(item.remainingPercent)%")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundColor(item.remainingPercent < 50 ? color : iconFg)
        }
    }
}

private struct QuotaRingsPopoverView: View {
    @ObservedObject var controller: HubAppController
    let isDarkChrome: Bool

    private let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "gauge.medium")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.accentColor)
                    Text("模型额度余量")
                        .font(.system(size: 13.5, weight: .semibold))
                }
                Spacer()
                if let snap = controller.quotaSnapshot {
                    Text(timeFormatter.string(from: snap.fetchedAt))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                Button(action: {
                    Task { await controller.refreshQuotaUsage(userInitiated: true) }
                }) {
                    if controller.isRefreshingQuota {
                        ProgressView()
                            .scaleEffect(0.55)
                            .frame(width: 16, height: 16)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11.5, weight: .medium))
                            .frame(width: 20, height: 20)
                    }
                }
                .buttonStyle(.borderless)
                .disabled(controller.isRefreshingQuota)
                .help("立即刷新额度")
            }

            Divider()

            if let snap = controller.quotaSnapshot {
                if !snap.items.isEmpty {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(snap.items) { item in
                            QuotaRingCardView(item: item, isDark: isDarkChrome)
                        }
                    }
                } else if !snap.rawFallbackLines.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(snap.rawFallbackLines.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(8)
                } else if let err = snap.errorMessage {
                    Text(err)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 16)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.7)
                    Text("正在从 agy usage 读取额度...")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 24)
            }

            Divider()

            HStack {
                Text("每 5 分钟后台自动刷新")
                    .font(.system(size: 10.5))
                    .foregroundColor(.secondary)
                Spacer()
                HStack(spacing: 8) {
                    legendDot(color: quotaRingColor(percent: 80, isDark: isDarkChrome), label: "充足")
                    legendDot(color: quotaRingColor(percent: 35, isDark: isDarkChrome), label: "偏低")
                    legendDot(color: quotaRingColor(percent: 10, isDark: isDarkChrome), label: "告急")
                }
            }
        }
        .padding(14)
        .frame(width: 344)
    }

    private func legendDot(color: Color, label: String) -> some View {
        HStack(spacing: 3) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 10))
                .foregroundColor(.secondary)
        }
    }
}

private struct QuotaRingCardView: View {
    let item: QuotaRingItem
    let isDark: Bool

    private var ringColor: Color {
        quotaRingColor(percent: item.remainingPercent, isDark: isDark)
    }

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle()
                    .stroke(
                        isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.09),
                        lineWidth: 6
                    )
                Circle()
                    .trim(from: 0, to: CGFloat(max(0.015, item.fraction)))
                    .stroke(
                        ringColor,
                        style: StrokeStyle(lineWidth: 6, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut(duration: 0.45), value: item.remainingPercent)

                VStack(spacing: 0) {
                    Text("\(item.remainingPercent)%")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundColor(.primary)
                    Text("剩余")
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                }
            }
            .frame(width: 64, height: 64)

            VStack(spacing: 2) {
                Text("\(item.familyName) · \(item.windowName)")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                Text(item.shortResetText)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isDark ? Color.white.opacity(0.05) : Color.black.opacity(0.035))
        )
    }
}

// MARK: - Compact Titlebar App Self-Update Pill (Plan A: Click to open confirmation menu)

private struct AppUpdateTitlebarPill: View {
    let info: AppSelfUpdateInfo
    let isDarkChrome: Bool
    let onUpdateNow: () -> Void
    let onDismiss: () -> Void

    private var pillText: String {
        switch info.source {
        case .localBuild:
            return "更新 v\(info.availableVersion)"
        case .gitHubRelease:
            return "新版 v\(info.availableVersion)"
        }
    }

    private var iconName: String {
        switch info.source {
        case .localBuild: return "arrow.up.circle.fill"
        case .gitHubRelease: return "arrow.down.circle.fill"
        }
    }

    private var tintColor: Color {
        isDarkChrome
            ? Color(red: 0.30, green: 0.85, blue: 0.45)
            : Color(red: 0.12, green: 0.58, blue: 0.24)
    }

    var body: some View {
        Button(action: { showConfirmationMenu() }) {
            HStack(spacing: 4.5) {
                Image(systemName: iconName)
                    .font(.system(size: 11, weight: .semibold))
                Text(pillText)
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundColor(tintColor)
            .padding(.horizontal, 8.5)
            .padding(.vertical, 3.5)
            .background(
                Capsule()
                    .fill(Color.green.opacity(isDarkChrome ? 0.18 : 0.12))
            )
            .overlay(
                Capsule()
                    .stroke(Color.green.opacity(isDarkChrome ? 0.35 : 0.28), lineWidth: 0.75)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("\(info.summary) — 点击查看并升级")
    }

    private func showConfirmationMenu() {
        let titleItem = NSMenuItem(title: info.summary, action: nil, keyEquivalent: "")
        titleItem.isEnabled = false

        let curItem = NSMenuItem(
            title: "当前运行：v\(info.currentVersion) (Build \(info.currentBuild))",
            action: nil,
            keyEquivalent: ""
        )
        curItem.isEnabled = false

        let items: [NSMenuItem] = [
            titleItem,
            curItem,
            .separator(),
            ActionMenuItem(title: "一键升级并重启") {
                onUpdateNow()
            },
            ActionMenuItem(title: "稍后提醒（隐藏胶囊）") {
                onDismiss()
            }
        ]
        NativePopupHelper.showMenu(items)
    }
}

// MARK: - Branded Splash & Update Progress View

private struct BrandedSplashView: View {
    let title: String
    let subtitle: String
    let updateStage: UpdateStage?
    let backgroundColor: Color
    let isDarkChrome: Bool

    @State private var showDetails: Bool = false

    private var primaryFg: Color {
        isDarkChrome ? Color.white.opacity(0.92) : Color.black.opacity(0.86)
    }

    private var secondaryFg: Color {
        isDarkChrome ? Color.white.opacity(0.66) : Color.black.opacity(0.55)
    }

    var body: some View {
        VStack(spacing: 16) {
            Spacer()

            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 76, height: 76)
                .shadow(color: Color.black.opacity(0.16), radius: 14, y: 6)

            Text(title)
                .font(.system(size: 19, weight: .semibold))
                .foregroundColor(primaryFg)

            HStack(spacing: 8) {
                ProgressView()
                    .scaleEffect(0.65)
                    .frame(width: 14, height: 14)
                    .environment(\.colorScheme, isDarkChrome ? .dark : .light)
                Text(subtitle)
                    .font(.system(size: 13))
                    .foregroundColor(secondaryFg)
            }

            if let stage = updateStage {
                UpdateStageBar(currentStage: stage, isDarkChrome: isDarkChrome)
                    .padding(.top, 4)
            }

            VStack(spacing: 8) {
                Button(action: {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showDetails.toggle()
                    }
                }) {
                    HStack(spacing: 4) {
                        Text(showDetails ? "隐藏运行详情" : "查看运行详情")
                            .font(.system(size: 11.5))
                        Image(systemName: showDetails ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10))
                    }
                    .foregroundColor(secondaryFg)
                }
                .buttonStyle(.plain)

                if showDetails {
                    SplashLogTailView(secondaryFg: secondaryFg, isDarkChrome: isDarkChrome)
                }
            }
            .padding(.top, 4)

            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(backgroundColor)
    }
}

private struct SplashLogTailView: View {
    @ObservedObject private var logStore = HubLogStore.shared
    let secondaryFg: Color
    let isDarkChrome: Bool

    var body: some View {
        let tail = Array(logStore.entries.suffix(10))
        if !tail.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(tail.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(secondaryFg)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding(10)
            .frame(maxWidth: 540, alignment: .leading)
            .background(isDarkChrome ? Color.white.opacity(0.07) : Color.black.opacity(0.05))
            .cornerRadius(8)
        }
    }
}

private struct UpdateStageBar: View {
    let currentStage: UpdateStage
    let isDarkChrome: Bool
    private let titles = ["1. 停止服务", "2. 更新 CLI & Hub", "3. 重启工作台"]

    var body: some View {
        HStack(spacing: 16) {
            ForEach(0..<titles.count, id: \.self) { idx in
                let isDone = idx < currentStage.rawValue
                let isActive = idx == currentStage.rawValue
                HStack(spacing: 5) {
                    Image(systemName: isDone ? "checkmark.circle.fill" : (isActive ? "circle.inset.filled" : "circle"))
                        .font(.system(size: 11.5))
                        .foregroundColor(isDone ? .green : (isActive ? .accentColor : (isDarkChrome ? Color.white.opacity(0.4) : Color.black.opacity(0.35))))
                    Text(titles[idx])
                        .font(.system(size: 11.5, weight: isActive ? .semibold : .regular))
                        .foregroundColor(
                            (isActive || isDone)
                                ? (isDarkChrome ? Color.white.opacity(0.92) : Color.black.opacity(0.86))
                                : (isDarkChrome ? Color.white.opacity(0.55) : Color.black.opacity(0.5))
                        )
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(isDarkChrome ? Color.white.opacity(0.08) : Color.black.opacity(0.05))
        .cornerRadius(8)
    }
}

// MARK: - Error Recovery View

private struct ErrorRecoveryView: View {
    let message: String
    let hasBinary: Bool
    let onRetry: () -> Void
    let onInstallOfficial: () -> Void
    let onLogin: () -> Void
    let onViewLogs: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 38))
                .foregroundColor(.orange)

            Text("Antigravity 未能启动")
                .font(.system(size: 18, weight: .semibold))

            ScrollView {
                Text(message)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: 580, maxHeight: 150)
            .padding(12)
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(8)

            HStack(spacing: 10) {
                if hasBinary {
                    Button("重试启动", action: onRetry)
                        .buttonStyle(.borderedProminent)
                }
                Button(hasBinary ? "强制更新官方 CLI" : "下载官方 CLI", action: onInstallOfficial)
                    .buttonStyle(.bordered)
                Button("终端登录 (agy login)", action: onLogin)
                    .buttonStyle(.bordered)
                Button("查看完整日志", action: onViewLogs)
                    .buttonStyle(.bordered)
            }
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(NSColor.windowBackgroundColor))
    }
}

// MARK: - Settings Sheet (Native macOS Tabbed Panels)

private enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "通用"
    case updates = "更新"
    case advanced = "高级"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .updates: return "arrow.triangle.2.circlepath.circle"
        case .advanced: return "wrench.and.screwdriver"
        }
    }
}

struct SettingsSheetView: View {
    @ObservedObject var controller: HubAppController
    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab: SettingsTab = .general
    @State private var portText: String = ""
    @State private var launchAtLogin: Bool = LaunchAtLoginManager.isEnabled
    @State private var showResetDataConfirm: Bool = false

    private var versionSummary: String {
        let cli = controller.installedVersion.isEmpty ? "未安装" : "CLI v\(controller.installedVersion)"
        if !controller.hubServerVersion.isEmpty {
            return "\(cli) · Hub v\(controller.hubServerVersion)"
        }
        return cli
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header + macOS Preferences-style top tabs
            HStack {
                Text("Antigravity 设置")
                    .font(.system(size: 15.5, weight: .semibold))
                Spacer()
                HStack(spacing: 4) {
                    ForEach(SettingsTab.allCases) { tab in
                        Button(action: { selectedTab = tab }) {
                            HStack(spacing: 5) {
                                Image(systemName: tab.icon)
                                    .font(.system(size: 11.5))
                                Text(tab.rawValue)
                                    .font(.system(size: 12, weight: selectedTab == tab ? .semibold : .regular))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(selectedTab == tab ? Color.accentColor.opacity(0.16) : Color.clear)
                            )
                            .foregroundColor(selectedTab == tab ? .accentColor : .secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                Spacer()
                Button("完成") {
                    applyPortIfValid()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 11)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch selectedTab {
                    case .general:
                        generalTabContent
                    case .updates:
                        updatesTabContent
                    case .advanced:
                        advancedTabContent
                    }
                }
                .padding(18)
            }
        }
        .frame(width: 580, height: 550)
        .onAppear {
            portText = "\(controller.preferences.preferredPort)"
            launchAtLogin = LaunchAtLoginManager.isEnabled
        }
        .alert("确认重置全部网页数据？", isPresented: $showResetDataConfirm) {
            Button("取消", role: .cancel) {}
            Button("确认重置", role: .destructive) {
                dismiss()
                controller.clearWebCache(includeAllSiteData: true)
            }
        } message: {
            Text("将清除内置浏览器的所有缓存、本地存储与 Cookie 并重启工作台（不影响本地代码文件与 CLI 配置）。")
        }
    }

    private var generalTabContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox(label: Text("工作区目录（支持多目录 --add-dir）").font(.system(size: 13, weight: .semibold))) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("主目录：")
                            .foregroundColor(.secondary)
                        Text(controller.preferences.workingDirectory)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("更改...") {
                            controller.chooseWorkingDirectory()
                        }
                    }

                    Divider()

                    HStack {
                        Text("附加目录（\(controller.preferences.additionalDirectories.count)）：")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                        Spacer()
                        Button("添加目录...") {
                            controller.chooseAdditionalDirectory()
                        }
                    }

                    if controller.preferences.additionalDirectories.isEmpty {
                        Text("未附加额外目录。添加后，Agent 可在同一工作台内同时访问多个项目仓库。")
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(controller.preferences.additionalDirectories, id: \.self) { dir in
                                HStack(spacing: 8) {
                                    Image(systemName: "folder.badge.plus")
                                        .font(.system(size: 11))
                                        .foregroundColor(.accentColor)
                                    Text(dir)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer()
                                    Button(action: { controller.removeAdditionalDirectory(dir) }) {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.system(size: 12))
                                            .foregroundColor(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("移除此附加目录")
                                }
                            }
                        }
                    }
                }
                .padding(8)
            }

            GroupBox(label: Text("窗口、快捷键与启动").font(.system(size: 13, weight: .semibold))) {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("关闭主窗口时隐藏到顶部菜单栏后台运行", isOn: $controller.preferences.keepRunningInMenuBar)
                    Toggle("重启或自更新后自动回到上次打开的对话", isOn: $controller.preferences.restoreLastConversation)
                    Toggle("防止电脑自动休眠（适合运行长耗时 Agent 任务）", isOn: $controller.preferences.keepComputerAwake)
                        .onChange(of: controller.preferences.keepComputerAwake) { _ in
                            controller.applyKeepAwakePreference()
                        }
                    Toggle("显示顶部融合标题栏（隐藏后按 ⌥⌘T 可恢复）", isOn: $controller.preferences.showCompactTopBar)
                    Toggle("在顶部标题栏显示模型额度进度圆环", isOn: $controller.preferences.showQuotaRingInTitleBar)
                        .onChange(of: controller.preferences.showQuotaRingInTitleBar) { enabled in
                            if enabled && controller.quotaSnapshot == nil {
                                Task { await controller.refreshQuotaUsage(userInitiated: false) }
                            }
                        }

                    HStack(spacing: 10) {
                        Toggle("启用全局呼出 / 隐藏快捷键", isOn: $controller.preferences.enableGlobalHotkey)
                            .onChange(of: controller.preferences.enableGlobalHotkey) { _ in
                                controller.applyGlobalHotkeyPreference()
                            }
                        Spacer()
                        Picker("", selection: $controller.preferences.globalHotkeyPreset) {
                            ForEach(GlobalHotkeyPreset.allCases) { preset in
                                Text(preset.displayLabel).tag(preset)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 110)
                        .disabled(!controller.preferences.enableGlobalHotkey)
                        .onChange(of: controller.preferences.globalHotkeyPreset) { _ in
                            controller.applyGlobalHotkeyPreference()
                        }
                    }

                    Toggle("登录 macOS 时自动启动 Antigravity", isOn: $launchAtLogin)
                        .onChange(of: launchAtLogin) { newValue in
                            if !LaunchAtLoginManager.setEnabled(newValue) {
                                launchAtLogin = LaunchAtLoginManager.isEnabled
                                controller.showToast("请先将 Antigravity.app 安装到「应用程序」再开启自启")
                            }
                        }
                }
                .padding(8)
            }
        }
    }

    private var updatesTabContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox(label: Text("客户端外壳自动更新（Antigravity.app）").font(.system(size: 13, weight: .semibold))) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("客户端版本：")
                            .foregroundColor(.secondary)
                        Text("v\(AppSelfUpdater.shared.currentVersion) (Build \(AppSelfUpdater.shared.currentBuild))")
                            .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        Spacer()
                        Button(controller.isCheckingAppUpdate ? "检查中..." : "检查更新") {
                            Task { await controller.checkForAppSelfUpdate(userInitiated: true) }
                        }
                        .disabled(controller.isCheckingAppUpdate || controller.isApplyingAppUpdate)

                        if let appUpdate = controller.availableAppUpdate {
                            Button("升级至 v\(appUpdate.availableVersion)") {
                                Task { await controller.applyAppSelfUpdate(appUpdate) }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.green)
                            .disabled(controller.isApplyingAppUpdate)
                        } else if controller.findLocalBuildUpdate(forceIncludeEvenIfSameVersion: true) != nil {
                            Button("从本地构建重装") {
                                Task { await controller.applyAppSelfUpdate(nil) }
                            }
                            .disabled(controller.isApplyingAppUpdate)
                        }
                    }

                    if !controller.appUpdateStatusMessage.isEmpty {
                        Text(controller.appUpdateStatusMessage)
                            .font(.system(size: 11.5))
                            .foregroundColor(controller.availableAppUpdate != nil ? .green : .secondary)
                    }

                    HStack {
                        Text("源码目录：")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                        Text(controller.preferences.localSourceProjectPath)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("选择...") {
                            controller.chooseLocalSourceProjectDirectory()
                        }
                        Button("自更新日志") {
                            controller.openSelfUpdateLogIfPresent()
                        }
                    }

                    Toggle("自动检测本地新构建（./build_app.sh）与 GitHub 客户端新版", isOn: $controller.preferences.autoCheckAppUpdates)
                }
                .padding(8)
            }

            GroupBox(label: Text("内置 CLI & Hub 自动更新").font(.system(size: 13, weight: .semibold))) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("当前版本：")
                            .foregroundColor(.secondary)
                        Text(versionSummary)
                            .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        Spacer()
                        Button(controller.isCheckingUpdate ? "检查中..." : "检查更新") {
                            Task { await controller.checkForCLIUpdate(userInitiated: true) }
                        }
                        .disabled(controller.isCheckingUpdate || controller.isUpdating)

                        Button("立即更新") {
                            dismiss()
                            Task { await controller.performCLIUpdate(restartHubAfter: true) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(controller.isUpdating)
                    }

                    if let check = controller.updateCheck {
                        Text(check.message)
                            .font(.system(size: 11.5))
                            .foregroundColor(check.hasUpdate ? .accentColor : .secondary)
                    }

                    if let bin = controller.activeBinaryURL {
                        Text("运行路径：\(bin.path)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.secondary)
                            .textSelection(.enabled)
                    }

                    Divider()

                    Toggle("启动及后台定期自动检查官方 CLI & Hub 更新", isOn: $controller.preferences.autoCheckUpdates)
                    Toggle("启动应用时若有新版自动静默更新后再进入", isOn: $controller.preferences.autoUpdateOnLaunch)
                    Toggle("优先共享系统 ~/.local/bin/agy（否则使用应用独立托管目录）", isOn: $controller.preferences.preferSharedLocalCLI)
                }
                .padding(8)
            }
        }
    }

    private var advancedTabContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox(label: Text("本地服务与终端集成").font(.system(size: 13, weight: .semibold))) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("首选本地端口：")
                        TextField("4400", text: $portText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 90)
                        Text("（被占用时自动分配空闲端口）")
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                        Spacer()
                    }

                    Text("安装位置：\(AppSelfUpdater.shared.currentAppBundleURL.path)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)

                    HStack(spacing: 10) {
                        Button("将内置 CLI 软链到终端 (~/.local/bin/agy)") {
                            controller.linkCLIToUserLocal()
                        }
                        Button("登录 Google 账号 (agy login)") {
                            controller.openLoginInTerminal()
                        }
                    }
                    .padding(.top, 2)
                }
                .padding(8)
            }

            GroupBox(label: Text("缓存清理与运行诊断").font(.system(size: 13, weight: .semibold))) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("若网页端样式异常、缓存卡顿或授权状态错乱，可在此快速清理。")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)

                    HStack(spacing: 10) {
                        Button("清除网页缓存") {
                            controller.clearWebCache(includeAllSiteData: false)
                        }
                        .help("清理前端缓存并刷新页面，保留登录状态")

                        Button("重置全部网页数据...") {
                            showResetDataConfirm = true
                        }
                        .help("清除所有网页缓存、LocalStorage 与登录 Cookie 并重启工作台")

                        Spacer()

                        Button("查看运行日志 (⌘L)") {
                            dismiss()
                            controller.showLogsSheet = true
                        }
                    }
                }
                .padding(8)
            }
        }
    }

    private func applyPortIfValid() {
        if let parsed = Int(portText.trimmingCharacters(in: .whitespaces)), parsed > 1024, parsed < 65535 {
            if parsed != controller.preferences.preferredPort {
                controller.preferences.preferredPort = parsed
            }
        }
    }
}

// MARK: - Logs Sheet

struct LogsSheetView: View {
    @ObservedObject var controller: HubAppController
    @ObservedObject private var logStore = HubLogStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("运行日志 (`agy --hub` & 更新器)")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Button("复制全部") {
                    let text = logStore.entries.joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    controller.showToast("已复制日志到剪贴板")
                }
                Button("清空") {
                    controller.clearLogs()
                }
                Button("关闭") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(logStore.entries.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 11.5, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(12)
            }
            .background(Color(NSColor.textBackgroundColor))
        }
        .frame(width: 680, height: 440)
    }
}
