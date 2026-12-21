import Foundation
import Darwin

enum HubLifecycleState: Equatable {
    case idle
    case preparingBinary(String)
    case starting(port: Int)
    case running(url: URL, port: Int)
    case updating(String)
    case failed(String)
}

/// Manages the lifecycle of the background `agy --hub` child process.
final class HubProcessManager {
    private let lock = NSLock()
    private var process: Process?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var detectedHubURL: URL?
    private var isIntentionallyStopping = false
    private var readinessTask: Task<Void, Never>?

    var onLog: ((String) -> Void)?
    var onReady: ((URL, Int) -> Void)?
    var onServerVersion: ((String) -> Void)?
    var onUnexpectedExit: ((Int32, String) -> Void)?

    private var activePort: Int?
    private var recentLogTail: [String] = []
    private let maxTailLines = 40

    private var pidFileURL: URL {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return appSupport
            .appendingPathComponent("Antigravity", isDirectory: true)
            .appendingPathComponent("hub.pid")
    }

    deinit {
        stopSync()
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return process?.isRunning ?? false
    }

    var currentPID: Int32? {
        lock.lock()
        defer { lock.unlock() }
        guard let p = process, p.isRunning else { return nil }
        return p.processIdentifier
    }

    /// Finds an available loopback port, preferring `preferredPort` if free.
    static func pickAvailablePort(preferred preferredPort: Int = 4400) -> Int {
        if preferredPort > 1024 && preferredPort < 65535 && isPortAvailable(preferredPort) {
            return preferredPort
        }
        if let ephemeral = allocateEphemeralPort() {
            return ephemeral
        }
        return preferredPort > 1024 ? preferredPort : 4400
    }

    private static func isPortAvailable(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }

    private static func allocateEphemeralPort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else { return nil }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard nameRes == 0 else { return nil }
        return Int(UInt16(bigEndian: boundAddr.sin_port))
    }

    /// Cleans up a stale `agy --hub` process left behind if the app previously crashed or was force-quit.
    func cleanupStaleOrphanIfAny() {
        guard let raw = try? String(contentsOf: pidFileURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let pid = Int32(raw), pid > 1 else {
            return
        }
        defer { try? FileManager.default.removeItem(at: pidFileURL) }

        // Check if process is alive and truly our `agy --hub` binary before touching it
        guard kill(pid, 0) == 0 else { return }
        let psOut = SubprocessRunner.runSync(
            executable: "/bin/ps",
            arguments: ["-p", "\(pid)", "-o", "args="],
            timeoutSeconds: 3
        )
        let cmdline = psOut.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cmdline.contains("agy") && cmdline.contains("--hub") else { return }

        emitLog("检测到上次异常退出残留的 agy --hub (PID \(pid))，正在自动清理...")
        kill(pid, SIGTERM)
        let deadline = Date().addingTimeInterval(2.5)
        while kill(pid, 0) == 0 && Date() < deadline {
            usleep(50_000)
        }
        if kill(pid, 0) == 0 {
            kill(pid, SIGKILL)
        }
    }

    /// Verifies that the managed `agy --hub` process is still running and answering HTTP requests (e.g. after Mac wake).
    func verifyAliveAndResponsive() async -> Bool {
        lock.lock()
        let alive = process?.isRunning ?? false
        let port = activePort
        lock.unlock()
        guard alive, let port = port else { return false }

        guard let url = URL(string: "http://localhost:\(port)/") else { return false }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2.5
        config.timeoutIntervalForResource = 3.0
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if let (_, response) = try? await session.data(for: req),
           let http = response as? HTTPURLResponse,
           (200...499).contains(http.statusCode) {
            return true
        }
        return false
    }

    /// Starts `agy --hub --hub-port <port>` (with optional `--add-dir` folders) and waits for HTTP readiness.
    func start(
        binaryURL: URL,
        preferredPort: Int,
        workingDirectory: String,
        additionalDirectories: [String] = []
    ) {
        stopSync()
        cleanupStaleOrphanIfAny()

        let port = Self.pickAvailablePort(preferred: preferredPort)
        let fallbackURL = URL(string: "http://localhost:\(port)/")!

        lock.lock()
        isIntentionallyStopping = false
        detectedHubURL = nil
        activePort = port
        recentLogTail.removeAll()
        lock.unlock()

        let proc = Process()
        proc.executableURL = binaryURL
        var args = ["--hub", "--hub-port", "\(port)"]
        let fm = FileManager.default
        let primaryStd = (workingDirectory as NSString).standardizingPath
        for extra in additionalDirectories {
            let extraStd = (extra as NSString).standardizingPath
            if !extraStd.isEmpty && extraStd != primaryStd && fm.fileExists(atPath: extraStd) {
                args.append(contentsOf: ["--add-dir", extraStd])
            }
        }
        proc.arguments = args

        var env = ShellEnvLoader.shared.loadEnvironment()
        // Prevent CLI from auto-opening the external browser on launch if respected
        env["BROWSER"] = "true"
        env["NO_BROWSER"] = "1"
        // Ensure the managed bin directory is on PATH too
        let binDir = binaryURL.deletingLastPathComponent().path
        if let currentPath = env["PATH"], !currentPath.split(separator: ":").contains(Substring(binDir)) {
            env["PATH"] = "\(binDir):\(currentPath)"
        }
        proc.environment = env

        if !workingDirectory.isEmpty && fm.fileExists(atPath: workingDirectory) {
            proc.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
        } else {
            proc.currentDirectoryURL = fm.homeDirectoryForCurrentUser
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        proc.standardInput = FileHandle.nullDevice

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            self?.handlePipeData(data, prefix: nil)
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            self?.handlePipeData(data, prefix: nil)
        }

        proc.terminationHandler = { [weak self] finishedProc in
            guard let self = self else { return }
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil

            self.lock.lock()
            let intentional = self.isIntentionallyStopping
            let tail = self.recentLogTail.suffix(12).joined(separator: "\n")
            if self.process === finishedProc {
                self.process = nil
            }
            self.lock.unlock()

            self.emitLog("agy --hub 进程已退出（code=\(finishedProc.terminationStatus)）。")
            if !intentional {
                DispatchQueue.main.async {
                    self.onUnexpectedExit?(finishedProc.terminationStatus, tail)
                }
            }
        }

        do {
            emitLog("启动命令：\(binaryURL.path) \(args.joined(separator: " "))")
            try proc.run()
        } catch {
            emitLog("启动 agy --hub 失败：\(error.localizedDescription)")
            DispatchQueue.main.async { [weak self] in
                self?.onUnexpectedExit?(-1, error.localizedDescription)
            }
            return
        }

        lock.lock()
        self.process = proc
        self.stdoutPipe = outPipe
        self.stderrPipe = errPipe
        lock.unlock()

        try? FileManager.default.createDirectory(at: pidFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? "\(proc.processIdentifier)".write(to: pidFileURL, atomically: true, encoding: .utf8)

        // Poll until Hub prints its tokenized `#t=...` URL (or fallback after 12s) and HTTP responds
        readinessTask?.cancel()
        readinessTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self = self else { return }
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 1.5
            config.timeoutIntervalForResource = 2.0
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }

            let startTime = Date()
            let tokenWaitDeadline = startTime.addingTimeInterval(12.0)
            let totalDeadline = startTime.addingTimeInterval(30.0)

            while Date() < totalDeadline && !Task.isCancelled {
                guard self.isRunning else { return }

                let detected = self.currentDetectedURL()
                let hasToken = (detected?.fragment?.contains("t=") == true) || (detected?.query?.contains("t=") == true)

                // Wait for the tokenized URL (e.g. http://localhost:4400/#t=...) before opening WebView
                if !hasToken && Date() < tokenWaitDeadline {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    continue
                }

                let targetURL = detected ?? fallbackURL
                let probeURL = URL(string: "http://localhost:\(port)/") ?? targetURL
                var req = URLRequest(url: probeURL)
                req.httpMethod = "GET"
                req.cachePolicy = .reloadIgnoringLocalCacheData

                if let (_, response) = try? await session.data(for: req),
                   let http = response as? HTTPURLResponse,
                   (200...499).contains(http.statusCode) {
                    let finalURL = self.currentDetectedURL() ?? targetURL
                    self.emitLog("Web Hub 已就绪：\(self.redactedURLDescription(finalURL)) (HTTP \(http.statusCode))")
                    await MainActor.run {
                        self.onReady?(finalURL, port)
                    }
                    return
                }

                try? await Task.sleep(nanoseconds: 250_000_000)
            }

            if !Task.isCancelled && self.isRunning {
                let finalURL = self.currentDetectedURL() ?? fallbackURL
                self.emitLog("健康检查超时，尝试直接加载：\(self.redactedURLDescription(finalURL))")
                await MainActor.run {
                    self.onReady?(finalURL, port)
                }
            }
        }
    }

    /// Gracefully stops the running `agy --hub` process asynchronously.
    func stopAsync() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                self.stopSync()
                continuation.resume()
            }
        }
    }

    /// Synchronously stops `agy --hub` (safe to call from `applicationWillTerminate`).
    func stopSync() {
        readinessTask?.cancel()
        readinessTask = nil

        lock.lock()
        isIntentionallyStopping = true
        let proc = process
        let outP = stdoutPipe
        let errP = stderrPipe
        process = nil
        stdoutPipe = nil
        stderrPipe = nil
        activePort = nil
        lock.unlock()

        try? FileManager.default.removeItem(at: pidFileURL)

        outP?.fileHandleForReading.readabilityHandler = nil
        errP?.fileHandleForReading.readabilityHandler = nil

        guard let proc = proc, proc.isRunning else { return }
        let pid = proc.processIdentifier
        emitLog("正在停止 agy --hub (PID \(pid))...")

        proc.terminate() // SIGTERM
        let deadline = Date().addingTimeInterval(3.5)
        while proc.isRunning && Date() < deadline {
            usleep(50_000)
        }
        if proc.isRunning {
            emitLog("进程未在 3.5 秒内退出，强制结束 PID \(pid)。")
            kill(pid, SIGKILL)
            usleep(100_000)
        }
    }

    private func currentDetectedURL() -> URL? {
        lock.lock()
        defer { lock.unlock() }
        return detectedHubURL
    }

    private func redactedURLDescription(_ url: URL) -> String {
        if let frag = url.fragment, frag.contains("t=") {
            var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            comps?.fragment = "t=***"
            return comps?.string ?? url.absoluteString
        }
        return url.absoluteString
    }

    private func handlePipeData(_ data: Data, prefix: String?) {
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { return }
        let lines = text.components(separatedBy: .newlines)
        for rawLine in lines {
            let clean = stripANSI(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            let formatted = prefix != nil ? "[\(prefix!)] \(clean)" : clean

            // Parse Hub server version (e.g. "Server version:  2.42.0")
            if let range = clean.range(of: "Server version:", options: .caseInsensitive) {
                let tail = String(clean[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if let sv = SemVer(parsing: tail) {
                    DispatchQueue.main.async { [weak self] in
                        self?.onServerVersion?(sv.raw)
                    }
                }
            }

            // Check if agy printed an explicit local Hub URL (including `#t=<token>` fragment!)
            if let url = extractLocalURL(from: clean) {
                let incomingHasToken = (url.fragment?.contains("t=") == true) || (url.query?.contains("t=") == true)
                lock.lock()
                let existingHasToken = (detectedHubURL?.fragment?.contains("t=") == true) || (detectedHubURL?.query?.contains("t=") == true)
                if detectedHubURL == nil || (incomingHasToken && !existingHasToken) {
                    detectedHubURL = url
                }
                lock.unlock()
            }

            // Redact raw auth token when emitting to visible logs
            let safeLogLine = formatted.replacingOccurrences(
                of: #"#t=[A-Za-z0-9_-]+"#,
                with: "#t=***",
                options: .regularExpression
            )

            lock.lock()
            recentLogTail.append(safeLogLine)
            if recentLogTail.count > maxTailLines {
                recentLogTail.removeFirst(recentLogTail.count - maxTailLines)
            }
            lock.unlock()

            emitLog(safeLogLine)
        }
    }

    private func emitLog(_ line: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onLog?(line)
        }
    }

    private func stripANSI(_ input: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"\u{001B}\[[0-9;]*[A-Za-z]"#) else {
            return input
        }
        return regex.stringByReplacingMatches(in: input, range: NSRange(input.startIndex..., in: input), withTemplate: "")
    }

    private func extractLocalURL(from line: String) -> URL? {
        let pattern = #"https?://(127\.0\.0\.1|localhost):\d+[^\s"'<>]*"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let range = Range(match.range, in: line) else {
            return nil
        }
        var urlStr = String(line[range])
        while urlStr.hasSuffix(".") || urlStr.hasSuffix(",") || urlStr.hasSuffix(")") {
            urlStr.removeLast()
        }
        return URL(string: urlStr)
    }
}
