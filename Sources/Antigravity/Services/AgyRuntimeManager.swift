import Foundation

/// Manages the writable `agy` binary outside the signed `.app` bundle so in-app updates never break code signing.
final class AgyRuntimeManager {
    static let shared = AgyRuntimeManager()

    private let fm = FileManager.default

    private init() {}

    /// Writable directory for app-managed binaries: ~/Library/Application Support/Antigravity/bin
    var managedBinDirectory: URL {
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return appSupport
            .appendingPathComponent("Antigravity", isDirectory: true)
            .appendingPathComponent("bin", isDirectory: true)
    }

    /// Primary writable `agy` binary executed by this desktop client.
    var managedAgyURL: URL {
        managedBinDirectory.appendingPathComponent("agy")
    }

    /// Standard official CLI install path (~/.local/bin/agy).
    var userLocalAgyURL: URL {
        fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".local", isDirectory: true)
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent("agy")
    }

    /// Optional read-only seed embedded inside Antigravity Hub.app/Contents/Resources/seed/agy.
    var bundledSeedAgyURL: URL? {
        guard let resURL = Bundle.main.resourceURL else { return nil }
        let seed = resURL.appendingPathComponent("seed/agy")
        return fm.isExecutableFile(atPath: seed.path) ? seed : nil
    }

    var hasManagedBinary: Bool {
        fm.isExecutableFile(atPath: managedAgyURL.path)
    }

    var hasUserLocalBinary: Bool {
        fm.isExecutableFile(atPath: userLocalAgyURL.path)
    }

    /// Queries `<binary> --version` and returns a parsed SemVer + raw text.
    func readVersion(at binaryURL: URL) async -> (version: SemVer?, raw: String) {
        guard fm.isExecutableFile(atPath: binaryURL.path) else {
            return (nil, "")
        }
        let res = await SubprocessRunner.run(
            executable: binaryURL.path,
            arguments: ["--version"],
            timeoutSeconds: 10
        )
        let raw = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = raw.isEmpty ? res.stderr.trimmingCharacters(in: .whitespacesAndNewlines) : raw
        return (SemVer(parsing: fallback), fallback)
    }

    /// Ensures the managed writable binary exists and reflects the newest among managed, user-local, and bundled seed.
    /// Never writes inside `.app/Contents`.
    func prepareManagedBinary(
        preferSharedLocalPath: Bool,
        log: @escaping (String) -> Void
    ) async -> Result<(binaryURL: URL, version: String), Error> {
        do {
            try fm.createDirectory(at: managedBinDirectory, withIntermediateDirectories: true)
        } catch {
            return .failure(error)
        }

        // If user opted to share ~/.local/bin/agy directly and it exists, check if bundled seed is newer
        if preferSharedLocalPath && hasUserLocalBinary {
            let localVer = await readVersion(at: userLocalAgyURL)
            if let seedURL = bundledSeedAgyURL {
                let seedVer = await readVersion(at: seedURL)
                if let sv = seedVer.version, let lv = localVer.version, sv > lv {
                    log("检测到安装包内置版本 (\(sv)) 高于系统 CLI (\(lv))，正在同步至 \(userLocalAgyURL.path)...")
                    try? atomicCopyExecutable(from: seedURL, to: userLocalAgyURL)
                    let updated = await readVersion(at: userLocalAgyURL)
                    return .success((userLocalAgyURL, updated.version?.raw ?? updated.raw))
                }
            }
            let verStr = localVer.version?.raw ?? localVer.raw
            log("使用系统共享 CLI：\(userLocalAgyURL.path) (v\(verStr.isEmpty ? "unknown" : verStr))")
            return .success((userLocalAgyURL, verStr))
        }

        // Compare candidates: managed, ~/.local/bin/agy, bundled seed
        var bestURL: URL?
        var bestVer: SemVer?
        var bestRaw = ""

        var candidates: [(label: String, url: URL)] = []
        if hasManagedBinary {
            candidates.append(("托管目录", managedAgyURL))
        }
        if hasUserLocalBinary {
            candidates.append(("系统 ~/.local/bin", userLocalAgyURL))
        }
        if let seedURL = bundledSeedAgyURL {
            candidates.append(("安装包内置种子", seedURL))
        }

        for candidate in candidates {
            let info = await readVersion(at: candidate.url)
            if bestURL == nil {
                bestURL = candidate.url
                bestVer = info.version
                bestRaw = info.version?.raw ?? info.raw
            } else if let candVer = info.version {
                if bestVer == nil || candVer > bestVer! {
                    bestURL = candidate.url
                    bestVer = candVer
                    bestRaw = candVer.raw
                }
            }
        }

        guard let chosen = bestURL else {
            return .failure(NSError(
                domain: "Antigravity",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "未找到 agy CLI 二进制文件。点击「下载官方 CLI」自动安装。"]
            ))
        }

        // Copy chosen candidate into writable managed location if needed
        if chosen.standardizedFileURL != managedAgyURL.standardizedFileURL {
            log("正在初始化可更新的内置 CLI (v\(bestRaw.isEmpty ? "?" : bestRaw)) 到 \(managedAgyURL.path)...")
            do {
                try atomicCopyExecutable(from: chosen, to: managedAgyURL)
                log("内置 CLI 初始化完成。")
            } catch {
                return .failure(error)
            }
        } else {
            log("就绪：托管 CLI \(managedAgyURL.path) (v\(bestRaw.isEmpty ? "?" : bestRaw))")
        }

        return .success((managedAgyURL, bestRaw))
    }

    /// Atomically copies an executable file to destination and ensures +x permission.
    func atomicCopyExecutable(from source: URL, to destination: URL) throws {
        let dir = destination.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let tmp = dir.appendingPathComponent(".agy.tmp.\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }

        // Resolve symlinks on source so we copy the actual binary
        let resolvedSource = source.resolvingSymlinksInPath()
        try fm.copyItem(at: resolvedSource, to: tmp)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmp.path)

        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: tmp, backupItemName: nil, options: [])
        } else {
            try fm.moveItem(at: tmp, to: destination)
        }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path)
    }

    /// Links or syncs managed binary to ~/.local/bin/agy so Terminal `agy` uses the same version.
    func linkManagedToUserLocal() throws {
        guard hasManagedBinary else {
            throw NSError(
                domain: "Antigravity",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "托管目录中尚未初始化 agy 二进制。"]
            )
        }
        let localBinDir = userLocalAgyURL.deletingLastPathComponent()
        try fm.createDirectory(at: localBinDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: userLocalAgyURL.path) {
            try fm.removeItem(at: userLocalAgyURL)
        }
        try fm.createSymbolicLink(at: userLocalAgyURL, withDestinationURL: managedAgyURL)
    }

    /// Runs the official Antigravity CLI installer script (`https://antigravity.google/cli/install.sh`)
    /// and syncs the installed binary into the managed directory.
    func installFromOfficialScript(
        preferSharedLocalPath: Bool,
        log: @escaping (String) -> Void
    ) async -> Result<(binaryURL: URL, version: String), Error> {
        log("正在从官方渠道下载并安装最新 Antigravity CLI...")
        let res = await SubprocessRunner.run(
            executable: "/bin/bash",
            arguments: ["-c", "curl -fsSL https://antigravity.google/cli/install.sh | bash"],
            timeoutSeconds: 240
        )
        if !res.stdout.isEmpty {
            log(res.stdout)
        }
        if !res.stderr.isEmpty {
            log(res.stderr)
        }
        guard res.exitCode == 0 else {
            return .failure(NSError(
                domain: "Antigravity",
                code: Int(res.exitCode),
                userInfo: [NSLocalizedDescriptionKey: "官方安装脚本执行失败（退出码 \(res.exitCode)）。\n\(res.combined)"]
            ))
        }

        // Locate newly installed binary (normally ~/.local/bin/agy)
        guard hasUserLocalBinary else {
            return .failure(NSError(
                domain: "Antigravity",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "安装脚本完成，但未在 \(userLocalAgyURL.path) 找到 agy。"]
            ))
        }

        if preferSharedLocalPath {
            let info = await readVersion(at: userLocalAgyURL)
            return .success((userLocalAgyURL, info.version?.raw ?? info.raw))
        }

        do {
            try atomicCopyExecutable(from: userLocalAgyURL, to: managedAgyURL)
            let info = await readVersion(at: managedAgyURL)
            return .success((managedAgyURL, info.version?.raw ?? info.raw))
        } catch {
            return .failure(error)
        }
    }
}
