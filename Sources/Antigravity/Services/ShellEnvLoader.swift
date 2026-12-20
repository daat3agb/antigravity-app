import Foundation

/// Semantic version helper for comparing `agy` versions (e.g., "1.6.1" vs "1.7.0").
struct SemVer: Comparable, Equatable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int
    let raw: String

    var description: String {
        "\(major).\(minor).\(patch)"
    }

    init?(parsing text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Match first X.Y.Z (optional leading v)
        let pattern = #"v?(\d+)\.(\d+)\.(\d+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
              match.numberOfRanges == 4,
              let r1 = Range(match.range(at: 1), in: trimmed),
              let r2 = Range(match.range(at: 2), in: trimmed),
              let r3 = Range(match.range(at: 3), in: trimmed),
              let maj = Int(trimmed[r1]),
              let min = Int(trimmed[r2]),
              let pat = Int(trimmed[r3]) else {
            return nil
        }
        self.major = maj
        self.minor = min
        self.patch = pat
        self.raw = "\(maj).\(min).\(pat)"
    }

    static func < (lhs: SemVer, rhs: SemVer) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

/// Captures the user's real macOS login shell environment so GUI-launched `agy` sees Homebrew, NVM, Python, proxies, etc.
final class ShellEnvLoader {
    static let shared = ShellEnvLoader()

    private let lock = NSLock()
    private var cachedEnv: [String: String]?

    private init() {}

    /// Returns a merged environment dictionary including login-shell PATH and user exports.
    func loadEnvironment(forceRefresh: Bool = false) -> [String: String] {
        lock.lock()
        if !forceRefresh, let cached = cachedEnv {
            lock.unlock()
            return cached
        }
        lock.unlock()

        var env = ProcessInfo.processInfo.environment
        // Do not leak the app's Staged WebKit DYLD_FRAMEWORK_PATH into child CLI/shell processes
        env.removeValue(forKey: "DYLD_FRAMEWORK_PATH")
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        env["HOME"] = env["HOME"] ?? home

        let userShell = env["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"

        if let loginEnv = captureLoginShellEnv(shellPath: userShell) {
            for (k, v) in loginEnv {
                // Avoid inheriting transient shell internals
                if k == "_" || k == "SHLVL" || k == "PWD" || k == "OLDPWD" { continue }
                env[k] = v
            }
        }

        // Guarantee standard tool paths exist even if shell startup timed out or omitted them
        let requiredPaths = [
            "\(home)/.local/bin",
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "/usr/local/sbin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin"
        ]
        var pathParts = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        for p in requiredPaths where !pathParts.contains(p) {
            pathParts.append(p)
        }
        env["PATH"] = pathParts.joined(separator: ":")
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["LC_ALL"] = env["LC_ALL"] ?? env["LANG"]

        lock.lock()
        cachedEnv = env
        lock.unlock()
        return env
    }

    private func captureLoginShellEnv(shellPath: String) -> [String: String]? {
        // First attempt: interactive login shell with prompts/themes suppressed so ~/.zshrc exports (nvm, pyenv, proxy, PATH) are captured
        if shellPath.hasSuffix("zsh") {
            if let interactiveEnv = runEnvCapture(
                shellPath: shellPath,
                arguments: ["-i", "-l", "-c", "env -0"],
                extraEnv: [
                    "TERM": "dumb",
                    "POWERLEVEL9K_INSTANT_PROMPT": "off",
                    "ZSH_DISABLE_COMPFIX": "true",
                    "DISABLE_AUTO_UPDATE": "true",
                    "DISABLE_UPDATE_PROMPT": "true"
                ],
                timeoutSeconds: 3.5
            ) {
                return interactiveEnv
            }
            // Fallback: non-interactive login shell reading ~/.zprofile
            return runEnvCapture(
                shellPath: shellPath,
                arguments: ["-l", "-c", "[[ -r ~/.zprofile ]] && source ~/.zprofile >/dev/null 2>&1; env -0"],
                extraEnv: ["TERM": "dumb"],
                timeoutSeconds: 3.0
            )
        }

        return runEnvCapture(
            shellPath: shellPath,
            arguments: ["-l", "-c", "env -0"],
            extraEnv: ["TERM": "dumb"],
            timeoutSeconds: 3.0
        )
    }

    private func runEnvCapture(
        shellPath: String,
        arguments: [String],
        extraEnv: [String: String],
        timeoutSeconds: TimeInterval
    ) -> [String: String]? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: shellPath)
        proc.arguments = arguments

        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "DYLD_FRAMEWORK_PATH")
        for (k, v) in extraEnv { env[k] = v }
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        proc.standardInput = FileHandle.nullDevice

        var outData = Data()
        let readGroup = DispatchGroup()
        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            readGroup.leave()
        }

        let doneSem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in doneSem.signal() }

        do {
            try proc.run()
        } catch {
            return nil
        }

        if doneSem.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            proc.terminate()
            _ = doneSem.wait(timeout: .now() + 1.0)
            return nil
        }
        _ = readGroup.wait(timeout: .now() + 1.0)
        guard !outData.isEmpty else { return nil }

        var result: [String: String] = [:]
        let chunks = outData.split(separator: 0)
        for chunk in chunks {
            guard let entry = String(data: chunk, encoding: .utf8),
                  let eqIndex = entry.firstIndex(of: "=") else { continue }
            let key = String(entry[..<eqIndex])
            let val = String(entry[entry.index(after: eqIndex)...])
            // Skip keys containing newlines or ANSI escapes from noisy rc files
            if !key.isEmpty && !key.contains("\n") && !key.contains("\u{001B}") && !key.contains(" ") {
                result[key] = val
            }
        }
        return result.isEmpty ? nil : result
    }
}

/// Lightweight synchronous/async subprocess runner with timeout and full login environment.
struct ProcessOutput {
    let exitCode: Int32
    let stdout: String
    let stderr: String

    var combined: String {
        [stdout, stderr]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }
}

enum SubprocessRunner {
    static func run(
        executable: String,
        arguments: [String],
        workingDirectory: String? = nil,
        extraEnv: [String: String] = [:],
        timeoutSeconds: TimeInterval = 30
    ) async -> ProcessOutput {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let output = runSync(
                    executable: executable,
                    arguments: arguments,
                    workingDirectory: workingDirectory,
                    extraEnv: extraEnv,
                    timeoutSeconds: timeoutSeconds
                )
                continuation.resume(returning: output)
            }
        }
    }

    static func runSync(
        executable: String,
        arguments: [String],
        workingDirectory: String? = nil,
        extraEnv: [String: String] = [:],
        timeoutSeconds: TimeInterval = 30
    ) -> ProcessOutput {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments

        var env = ShellEnvLoader.shared.loadEnvironment()
        for (k, v) in extraEnv {
            env[k] = v
        }
        proc.environment = env

        if let cwd = workingDirectory, FileManager.default.fileExists(atPath: cwd) {
            proc.currentDirectoryURL = URL(fileURLWithPath: cwd)
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        proc.standardInput = FileHandle.nullDevice

        var outData = Data()
        var errData = Data()
        let readGroup = DispatchGroup()

        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            readGroup.leave()
        }

        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            readGroup.leave()
        }

        let sem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in sem.signal() }

        do {
            try proc.run()
        } catch {
            return ProcessOutput(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }

        let timedOut = sem.wait(timeout: .now() + timeoutSeconds) == .timedOut
        if timedOut {
            proc.terminate()
            _ = sem.wait(timeout: .now() + 2.0)
        }
        _ = readGroup.wait(timeout: .now() + 2.0)

        let stdout = String(data: outData, encoding: .utf8) ?? ""
        var stderr = String(data: errData, encoding: .utf8) ?? ""
        if timedOut {
            stderr += (stderr.isEmpty ? "" : "\n") + "Command timed out after \(Int(timeoutSeconds))s."
        }
        return ProcessOutput(exitCode: timedOut ? 124 : proc.terminationStatus, stdout: stdout, stderr: stderr)
    }
}
