import SwiftUI
import WebKit
import AppKit

/// WKWebView subclass that ensures clicks immediately register even when activating
/// the window from another app or returning from a sheet/menu (fixes "first click ignored").
final class InteractiveWKWebView: WKWebView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        return true
    }

    override func mouseDown(with event: NSEvent) {
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        super.mouseDown(with: event)
    }
}

/// Hardened native WKWebView wrapper tailored for `agy --hub`:
/// - External & Google OAuth links automatically open in the user's default browser
/// - Native macOS Open Panel for `<input type="file">` uploads
/// - Native NSAlert dialogs for JS alert/confirm/prompt
/// - Native downloads to `~/Downloads`
/// - Zoom, reload, history navigation, and Web Inspector support
struct HubWebView: NSViewRepresentable {
    let url: URL
    let reloadToken: UUID
    let restoreRoute: String?
    let commandEvent: (id: UUID, command: WebViewCommand)?
    let onTitleChange: (String) -> Void
    let onToast: (String) -> Void
    let onContentReady: () -> Void
    let onThemeChange: (Bool, String?) -> Void
    let onRouteChange: (String) -> Void
    let onFindResult: (Bool) -> Void

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")
        config.preferences.javaScriptCanOpenWindowsAutomatically = true

        // Capture frontend JS errors, theme changes (dark/light + background), and first paint.
        // Performance-critical: NEVER keep a subtree MutationObserver on #root after first paint,
        // and always debounce theme style reads so we never force synchronous layout reflows.
        let bridgeJS = """
        (function() {
            window.addEventListener('error', function(e) {
                try {
                    window.webkit.messageHandlers.hubDiag.postMessage('JS Error: ' + (e.message || 'unknown') + (e.filename ? (' @ ' + e.filename + ':' + e.lineno) : ''));
                } catch(_) {}
            });
            window.addEventListener('unhandledrejection', function(e) {
                try {
                    window.webkit.messageHandlers.hubDiag.postMessage('JS Rejection: ' + String(e.reason));
                } catch(_) {}
            });

            function parseRGB(str) {
                if (!str) return null;
                var m = str.match(/rgba?\\(\\s*(\\d+)\\s*,\\s*(\\d+)\\s*,\\s*(\\d+)(?:\\s*,\\s*([0-9.]+))?\\s*\\)/);
                if (!m) return null;
                if (m[4] !== undefined && parseFloat(m[4]) < 0.5) return null;
                return [parseInt(m[1], 10), parseInt(m[2], 10), parseInt(m[3], 10)];
            }

            function pickEffectiveBg() {
                var candidates = [];
                var root = document.getElementById('root');
                if (root && root.firstElementChild) candidates.push(root.firstElementChild);
                if (root) candidates.push(root);
                if (document.body) candidates.push(document.body);
                if (document.documentElement) candidates.push(document.documentElement);
                for (var i = 0; i < candidates.length; i++) {
                    var bg = window.getComputedStyle(candidates[i]).backgroundColor;
                    if (parseRGB(bg)) return bg;
                }
                return null;
            }

            var lastThemeKey = '';
            var themeTimer = null;
            function reportThemeNow() {
                themeTimer = null;
                try {
                    var docEl = document.documentElement;
                    var cls = (docEl && docEl.className) ? String(docEl.className) : '';
                    var scheme = (docEl && docEl.style && docEl.style.colorScheme) ? String(docEl.style.colorScheme) : '';
                    var dataTheme = (docEl && docEl.getAttribute) ? (docEl.getAttribute('data-theme') || '') : '';
                    var bg = pickEffectiveBg();
                    var rgb = parseRGB(bg);
                    var isDark = false;
                    if (cls.indexOf('dark') >= 0 || scheme.indexOf('dark') >= 0 || dataTheme.indexOf('dark') >= 0) {
                        isDark = true;
                    } else if (cls.indexOf('light') >= 0 || scheme.indexOf('light') >= 0 || dataTheme.indexOf('light') >= 0) {
                        isDark = false;
                    } else if (rgb) {
                        var luma = 0.299 * rgb[0] + 0.587 * rgb[1] + 0.114 * rgb[2];
                        isDark = luma < 128;
                    } else if (window.matchMedia) {
                        isDark = window.matchMedia('(prefers-color-scheme: dark)').matches;
                    }
                    var key = (isDark ? '1' : '0') + '|' + (bg || '');
                    if (key !== lastThemeKey) {
                        lastThemeKey = key;
                        window.webkit.messageHandlers.hubTheme.postMessage({ isDark: isDark, bg: bg || '' });
                    }
                } catch(_) {}
            }

            function scheduleReportTheme() {
                if (themeTimer) return;
                themeTimer = setTimeout(function() {
                    if (window.requestAnimationFrame) {
                        window.requestAnimationFrame(reportThemeNow);
                    } else {
                        reportThemeNow();
                    }
                }, 120);
            }

            var signaledReady = false;
            var bootObserver = null;
            function checkFirstPaint() {
                if (signaledReady) return true;
                var root = document.getElementById('root');
                if (root && root.childElementCount > 0) {
                    signaledReady = true;
                    if (bootObserver) {
                        bootObserver.disconnect();
                        bootObserver = null;
                    }
                    scheduleReportTheme();
                    try { window.webkit.messageHandlers.hubReady.postMessage(true); } catch(_) {}
                    return true;
                }
                return false;
            }

            document.addEventListener('DOMContentLoaded', function() {
                scheduleReportTheme();
                if (!checkFirstPaint()) {
                    try {
                        var root = document.getElementById('root');
                        if (root) {
                            // Only observe direct children of #root until first paint, then immediately disconnect!
                            bootObserver = new MutationObserver(function() {
                                checkFirstPaint();
                            });
                            bootObserver.observe(root, { childList: true });
                        }
                    } catch(_) {}
                }
                try {
                    var to = new MutationObserver(function() { scheduleReportTheme(); });
                    to.observe(document.documentElement, { attributes: true, attributeFilter: ['class', 'style', 'data-theme'] });
                    if (document.body) {
                        to.observe(document.body, { attributes: true, attributeFilter: ['class', 'style', 'data-theme'] });
                    }
                } catch(_) {}
                setTimeout(scheduleReportTheme, 500);
                setTimeout(scheduleReportTheme, 1600);
            });
            if (window.matchMedia) {
                try {
                    window.matchMedia('(prefers-color-scheme: dark)').addEventListener('change', scheduleReportTheme);
                } catch(_) {}
            }

            // Lightweight SPA route reporter (only fires on navigation, zero per-frame cost)
            var lastReportedRoute = '';
            function reportRoute() {
                try {
                    var route = (location.pathname || '/') + (location.search || '');
                    if (route !== lastReportedRoute) {
                        lastReportedRoute = route;
                        window.webkit.messageHandlers.hubRoute.postMessage(route);
                    }
                } catch(_) {}
            }
            try {
                var origPush = history.pushState;
                history.pushState = function() {
                    var ret = origPush.apply(this, arguments);
                    reportRoute();
                    return ret;
                };
                var origReplace = history.replaceState;
                history.replaceState = function() {
                    var ret = origReplace.apply(this, arguments);
                    reportRoute();
                    return ret;
                };
                window.addEventListener('popstate', reportRoute);
            } catch(_) {}
        })();
        """
        let userScript = WKUserScript(source: bridgeJS, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        config.userContentController.addUserScript(userScript)
        config.userContentController.add(context.coordinator, name: "hubDiag")
        config.userContentController.add(context.coordinator, name: "hubTheme")
        config.userContentController.add(context.coordinator, name: "hubReady")
        config.userContentController.add(context.coordinator, name: "hubRoute")

        let webView = InteractiveWKWebView(frame: .zero, configuration: config)
        // Keep WKWebView opaque (do NOT disable drawsBackground) so WebKit uses the fast
        // hardware-accelerated CoreAnimation compositing path instead of full-screen alpha blending.
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        // Disable two-finger swipe navigation so horizontal code scrolling and sidebar clicks never misfire;
        // ⌘[ and ⌘] remain available for history navigation.
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsMagnification = true
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15 Antigravity/1.0"

        context.coordinator.observeTitle(of: webView)
        context.coordinator.webViewRef = webView
        context.coordinator.pendingRestoreRoute = restoreRoute
        context.coordinator.lastLoadedURL = url
        context.coordinator.lastReloadToken = reloadToken
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.webViewRef = webView
        context.coordinator.onTitleChange = onTitleChange
        context.coordinator.onToast = onToast
        context.coordinator.onContentReady = onContentReady
        context.coordinator.onThemeChange = onThemeChange
        context.coordinator.onRouteChange = onRouteChange
        context.coordinator.onFindResult = onFindResult

        if context.coordinator.lastLoadedURL != url || context.coordinator.lastReloadToken != reloadToken {
            context.coordinator.lastLoadedURL = url
            context.coordinator.lastReloadToken = reloadToken
            context.coordinator.provisionalRetryCount = 0
            context.coordinator.pendingRestoreRoute = restoreRoute
            context.coordinator.didAttemptRestore = false
            webView.load(URLRequest(url: url))
        }

        if let event = commandEvent, context.coordinator.lastCommandID != event.id {
            context.coordinator.lastCommandID = event.id
            switch event.command {
            case .reload:
                webView.reload()
            case .goBack:
                if webView.canGoBack { webView.goBack() }
            case .goForward:
                if webView.canGoForward { webView.goForward() }
            case .zoomIn:
                webView.pageZoom = min(2.5, webView.pageZoom + 0.1)
            case .zoomOut:
                webView.pageZoom = max(0.5, webView.pageZoom - 0.1)
            case .resetZoom:
                webView.pageZoom = 1.0
            case .find(let query, let backwards):
                let cfg = WKFindConfiguration()
                cfg.backwards = backwards
                cfg.caseSensitive = false
                cfg.wraps = true
                webView.find(query, configuration: cfg) { result in
                    DispatchQueue.main.async {
                        context.coordinator.onFindResult(result.matchFound)
                    }
                }
            case .clearFind:
                webView.evaluateJavaScript("window.getSelection && window.getSelection().removeAllRanges();", completionHandler: nil)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onTitleChange: onTitleChange,
            onToast: onToast,
            onContentReady: onContentReady,
            onThemeChange: onThemeChange,
            onRouteChange: onRouteChange,
            onFindResult: onFindResult
        )
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, WKScriptMessageHandler {
        weak var webViewRef: WKWebView?
        var lastLoadedURL: URL?
        var lastReloadToken: UUID?
        var lastCommandID: UUID?
        var pendingRestoreRoute: String?
        var didAttemptRestore: Bool = false
        var provisionalRetryCount: Int = 0
        var onTitleChange: (String) -> Void
        var onToast: (String) -> Void
        var onContentReady: () -> Void
        var onThemeChange: (Bool, String?) -> Void
        var onRouteChange: (String) -> Void
        var onFindResult: (Bool) -> Void
        private var titleObservation: NSKeyValueObservation?
        private var activeDownloads: [ObjectIdentifier: URL] = [:]

        init(
            onTitleChange: @escaping (String) -> Void,
            onToast: @escaping (String) -> Void,
            onContentReady: @escaping () -> Void,
            onThemeChange: @escaping (Bool, String?) -> Void,
            onRouteChange: @escaping (String) -> Void,
            onFindResult: @escaping (Bool) -> Void
        ) {
            self.onTitleChange = onTitleChange
            self.onToast = onToast
            self.onContentReady = onContentReady
            self.onThemeChange = onThemeChange
            self.onRouteChange = onRouteChange
            self.onFindResult = onFindResult
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            switch message.name {
            case "hubDiag":
                if let text = message.body as? String {
                    Task { @MainActor in
                        HubAppController.shared.appendLog("[WebView] \(text)")
                    }
                }
            case "hubReady":
                DispatchQueue.main.async {
                    self.onContentReady()
                    self.attemptRestoreRouteIfNeeded()
                }
            case "hubTheme":
                if let dict = message.body as? [String: Any], let isDark = dict["isDark"] as? Bool {
                    let bg = dict["bg"] as? String
                    DispatchQueue.main.async {
                        self.onThemeChange(isDark, bg)
                    }
                }
            case "hubRoute":
                if let route = message.body as? String {
                    DispatchQueue.main.async {
                        self.onRouteChange(route)
                    }
                }
            default:
                break
            }
        }

        private func attemptRestoreRouteIfNeeded() {
            guard !didAttemptRestore,
                  let route = pendingRestoreRoute,
                  route.hasPrefix("/c/"),
                  let webView = webViewRef else { return }
            didAttemptRestore = true
            pendingRestoreRoute = nil

            let pathOnly = route.components(separatedBy: "?").first ?? route
            guard let jsonRoute = try? JSONSerialization.data(withJSONObject: [route, pathOnly]),
                  let jsonStr = String(data: jsonRoute, encoding: .utf8) else { return }

            // Wait briefly for sidebar hydration, then prefer instant SPA link click with URL fallback
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                let js = """
                (function() {
                    if (location.pathname && location.pathname !== '/') return;
                    var pair = \(jsonStr);
                    var fullRoute = pair[0], pathOnly = pair[1];
                    var link = document.querySelector('a[href="' + pathOnly + '"], a[href^="' + pathOnly + '?"]');
                    if (link) {
                        link.click();
                    } else {
                        window.location.replace(fullRoute);
                    }
                })();
                """
                webView.evaluateJavaScript(js, completionHandler: nil)
            }
        }

        func observeTitle(of webView: WKWebView) {
            titleObservation = webView.observe(\.title, options: [.new]) { [weak self] _, change in
                guard let title = change.newValue ?? nil, !title.isEmpty else { return }
                DispatchQueue.main.async {
                    self?.onTitleChange(title)
                }
            }
        }

        private func isLocalHubURL(_ url: URL) -> Bool {
            guard let host = url.host?.lowercased() else {
                // Allow about:blank, data:, blob:
                let scheme = url.scheme?.lowercased() ?? ""
                return scheme == "about" || scheme == "blob" || scheme == "data"
            }
            return host == "127.0.0.1" || host == "localhost" || host == "::1"
        }

        // MARK: - WKNavigationDelegate

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let targetURL = navigationAction.request.url else {
                decisionHandler(.allow)
                return
            }

            // Route external links & Google OAuth to default system browser
            if !isLocalHubURL(targetURL) {
                if navigationAction.targetFrame == nil || navigationAction.targetFrame?.isMainFrame == true {
                    NSWorkspace.shared.open(targetURL)
                    decisionHandler(.cancel)
                    return
                }
            }

            if navigationAction.shouldPerformDownload {
                decisionHandler(.download)
                return
            }

            decisionHandler(.allow)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationResponse: WKNavigationResponse,
            decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
        ) {
            if navigationResponse.canShowMIMEType {
                decisionHandler(.allow)
            } else {
                decisionHandler(.download)
            }
        }

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
            download.delegate = self
        }

        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
            download.delegate = self
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            provisionalRetryCount = 0
            // Backup trigger in case DOM already painted before MutationObserver attached
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                self.onContentReady()
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                return
            }
            Task { @MainActor in
                HubAppController.shared.appendLog("[WebView] 页面加载失败：\(error.localizedDescription)")
            }
            if provisionalRetryCount < 2, let url = lastLoadedURL {
                provisionalRetryCount += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    webView.load(URLRequest(url: url))
                }
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            Task { @MainActor in
                HubAppController.shared.appendLog("[WebView] 渲染进程被系统回收，正在自动重载恢复...")
            }
            DispatchQueue.main.async {
                self.onToast("页面渲染进程已自动恢复")
                webView.reload()
            }
        }

        // MARK: - WKUIDelegate

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if let url = navigationAction.request.url {
                if isLocalHubURL(url) {
                    webView.load(navigationAction.request)
                } else {
                    NSWorkspace.shared.open(url)
                }
            }
            return nil
        }

        func webView(
            _ webView: WKWebView,
            runOpenPanelWith parameters: WKOpenPanelParameters,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping ([URL]?) -> Void
        ) {
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = parameters.allowsMultipleSelection
            panel.canChooseDirectories = parameters.allowsDirectories
            panel.canChooseFiles = true
            panel.canCreateDirectories = true
            panel.begin { response in
                completionHandler(response == .OK ? panel.urls : nil)
            }
        }

        func webView(
            _ webView: WKWebView,
            runJavaScriptAlertPanelWithMessage message: String,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping () -> Void
        ) {
            let alert = NSAlert()
            alert.messageText = "Antigravity"
            alert.informativeText = message
            alert.addButton(withTitle: "好")
            alert.runModal()
            completionHandler()
        }

        func webView(
            _ webView: WKWebView,
            runJavaScriptConfirmPanelWithMessage message: String,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping (Bool) -> Void
        ) {
            let alert = NSAlert()
            alert.messageText = "请确认"
            alert.informativeText = message
            alert.addButton(withTitle: "确定")
            alert.addButton(withTitle: "取消")
            completionHandler(alert.runModal() == .alertFirstButtonReturn)
        }

        func webView(
            _ webView: WKWebView,
            runJavaScriptTextInputPanelWithPrompt prompt: String,
            defaultText: String?,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping (String?) -> Void
        ) {
            let alert = NSAlert()
            alert.messageText = prompt
            alert.addButton(withTitle: "确定")
            alert.addButton(withTitle: "取消")
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
            field.stringValue = defaultText ?? ""
            alert.accessoryView = field
            if alert.runModal() == .alertFirstButtonReturn {
                completionHandler(field.stringValue)
            } else {
                completionHandler(nil)
            }
        }

        // MARK: - WKDownloadDelegate

        func download(
            _ download: WKDownload,
            decideDestinationUsing response: URLResponse,
            suggestedFilename: String,
            completionHandler: @escaping (URL?) -> Void
        ) {
            let fm = FileManager.default
            let downloadsDir = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first
                ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
            let safeName = suggestedFilename.isEmpty ? "download" : suggestedFilename
            var dest = downloadsDir.appendingPathComponent(safeName)

            let ext = dest.pathExtension
            let base = dest.deletingPathExtension().lastPathComponent
            var counter = 1
            while fm.fileExists(atPath: dest.path) {
                let candidate = ext.isEmpty ? "\(base) (\(counter))" : "\(base) (\(counter)).\(ext)"
                dest = downloadsDir.appendingPathComponent(candidate)
                counter += 1
            }

            activeDownloads[ObjectIdentifier(download)] = dest
            completionHandler(dest)
        }

        func downloadDidFinish(_ download: WKDownload) {
            let key = ObjectIdentifier(download)
            if let dest = activeDownloads.removeValue(forKey: key) {
                DispatchQueue.main.async {
                    self.onToast("已下载到 Downloads：\(dest.lastPathComponent)")
                }
            }
        }

        func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
            activeDownloads.removeValue(forKey: ObjectIdentifier(download))
            DispatchQueue.main.async {
                self.onToast("下载失败：\(error.localizedDescription)")
            }
        }
    }
}
