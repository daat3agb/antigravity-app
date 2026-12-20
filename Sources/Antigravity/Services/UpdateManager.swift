import Foundation

struct CLIUpdateCheckResult: Equatable {
    let currentVersion: String
    let latestVersion: String?
    let latestHubVersion: String?
    let highlights: [String]
    let hasUpdate: Bool
    let checkedAt: Date
    let message: String
}

/// Checks official Antigravity CLI releases and performs safe in-place updates of the managed `agy` binary.
final class UpdateManager {
    static let shared = UpdateManager()

    private let releasesEndpoint = URL(string: "https://antigravity.google/api/releases.json")!

    private init() {}

    /// Queries `https://antigravity.google/api/releases.json` and compares against `currentVersion`.
    func checkForUpdate(currentVersion: String) async -> CLIUpdateCheckResult {
        let now = Date()
        var request = URLRequest(url: releasesEndpoint)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 12
        request.setValue("Antigravity-macOS/1.2", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                return CLIUpdateCheckResult(
                    currentVersion: currentVersion,
                    latestVersion: nil,
                    latestHubVersion: nil,
                    highlights: [],
                    hasUpdate: false,
                    checkedAt: now,
                    message: "检查更新失败（HTTP \(code)）"
                )
            }

            guard let json = try? JSONSerialization.jsonObject(with: data),
                  let latestRaw = extractCLIVersion(from: json),
                  let latestSemVer = SemVer(parsing: latestRaw) else {
                return CLIUpdateCheckResult(
                    currentVersion: currentVersion,
                    latestVersion: nil,
                    latestHubVersion: nil,
                    highlights: [],
                    hasUpdate: false,
                    checkedAt: now,
                    message: "已连接官方源，但未解析出 CLI 版本号（仍可手动执行 agy update）。"
                )
            }

            let hubVer = extractHubVersion(from: json)
            let notes = extractCLIHighlights(from: json)

            if let curSemVer = SemVer(parsing: currentVersion) {
                let newer = latestSemVer > curSemVer
                return CLIUpdateCheckResult(
                    currentVersion: curSemVer.raw,
                    latestVersion: latestSemVer.raw,
                    latestHubVersion: hubVer,
                    highlights: notes,
                    hasUpdate: newer,
                    checkedAt: now,
                    message: newer
                        ? "发现官方新版本 v\(latestSemVer.raw)（当前 v\(curSemVer.raw)）"
                        : "当前已是最新（CLI v\(curSemVer.raw)）"
                )
            } else {
                return CLIUpdateCheckResult(
                    currentVersion: currentVersion,
                    latestVersion: latestSemVer.raw,
                    latestHubVersion: hubVer,
                    highlights: notes,
                    hasUpdate: false,
                    checkedAt: now,
                    message: "官方最新版本：v\(latestSemVer.raw)"
                )
            }
        } catch {
            return CLIUpdateCheckResult(
                currentVersion: currentVersion,
                latestVersion: nil,
                latestHubVersion: nil,
                highlights: [],
                hasUpdate: false,
                checkedAt: now,
                message: "无法连接官方更新服务器：\(error.localizedDescription)"
            )
        }
    }

    /// Executes `agy update` safely on the writable binary, syncing `~/.local/bin/agy` if `agy update` writes there,
    /// with optional fallback to the official installer script.
    func performUpdate(
        activeBinaryURL: URL,
        preferSharedLocalPath: Bool,
        expectedLatest: SemVer?,
        log: @escaping (String) -> Void
    ) async -> Result<(binaryURL: URL, oldVersion: String, newVersion: String), Error> {
        let runtime = AgyRuntimeManager.shared
        let preActive = await runtime.readVersion(at: activeBinaryURL)
        let preLocal = await runtime.readVersion(at: runtime.userLocalAgyURL)
        let oldVersionStr = preActive.version?.raw ?? preActive.raw

        log("开始更新内置 Antigravity CLI & Hub（当前版本：v\(oldVersionStr.isEmpty ? "unknown" : oldVersionStr)）...")
        log("执行：\(activeBinaryURL.path) update")

        let res = await SubprocessRunner.run(
            executable: activeBinaryURL.path,
            arguments: ["update"],
            timeoutSeconds: 240
        )

        if !res.stdout.isEmpty { log(res.stdout) }
        if !res.stderr.isEmpty { log(res.stderr) }

        let postActive = await runtime.readVersion(at: activeBinaryURL)
        let postLocal = await runtime.readVersion(at: runtime.userLocalAgyURL)

        // Case 1: `agy update` replaced activeBinaryURL in place and succeeded
        if res.exitCode == 0 {
            // Check if `agy update` instead updated ~/.local/bin/agy while activeBinaryURL is in Application Support
            if !preferSharedLocalPath,
               activeBinaryURL.standardizedFileURL != runtime.userLocalAgyURL.standardizedFileURL,
               let postLocalVer = postLocal.version {
                let activeVer = postActive.version
                let localGotNewer = (preLocal.version == nil || postLocalVer > preLocal.version!)
                let localBeatsActive = (activeVer == nil || postLocalVer > activeVer!)
                if localGotNewer || localBeatsActive {
                    log("检测到 `agy update` 已将新版本 v\(postLocalVer.raw) 写入 \(runtime.userLocalAgyURL.path)，正在同步到应用托管目录...")
                    do {
                        try runtime.atomicCopyExecutable(from: runtime.userLocalAgyURL, to: activeBinaryURL)
                        let synced = await runtime.readVersion(at: activeBinaryURL)
                        let newVer = synced.version?.raw ?? postLocalVer.raw
                        log("同步完成，当前内置版本：v\(newVer)")
                        await restartSharedServerIfRunning(binaryURL: activeBinaryURL, log: log)
                        return .success((activeBinaryURL, oldVersionStr, newVer))
                    } catch {
                        return .failure(error)
                    }
                }
            }

            // If we expected a strictly newer version and neither active nor local upgraded, fall back to official install script
            if let target = expectedLatest,
               let currentAfter = postActive.version,
               currentAfter < target {
                log("`agy update` 完成后版本仍为 v\(currentAfter.raw)（目标 v\(target.raw)），尝试通过官方安装脚本更新...")
                return await fallbackInstallScriptUpdate(
                    activeBinaryURL: activeBinaryURL,
                    preferSharedLocalPath: preferSharedLocalPath,
                    oldVersionStr: oldVersionStr,
                    log: log
                )
            }

            let finalVer = postActive.version?.raw ?? postActive.raw
            log("更新完成！当前内置 CLI & Hub 版本：v\(finalVer.isEmpty ? oldVersionStr : finalVer)")
            await restartSharedServerIfRunning(binaryURL: activeBinaryURL, log: log)
            return .success((activeBinaryURL, oldVersionStr, finalVer.isEmpty ? oldVersionStr : finalVer))
        }

        // Case 2: `agy update` failed -> try official install script fallback
        log("`agy update` 返回非零退出码 (\(res.exitCode))，尝试使用官方安装脚本兜底更新...")
        return await fallbackInstallScriptUpdate(
            activeBinaryURL: activeBinaryURL,
            preferSharedLocalPath: preferSharedLocalPath,
            oldVersionStr: oldVersionStr,
            log: log
        )
    }

    private func fallbackInstallScriptUpdate(
        activeBinaryURL: URL,
        preferSharedLocalPath: Bool,
        oldVersionStr: String,
        log: @escaping (String) -> Void
    ) async -> Result<(binaryURL: URL, oldVersion: String, newVersion: String), Error> {
        let runtime = AgyRuntimeManager.shared
        let installRes = await runtime.installFromOfficialScript(
            preferSharedLocalPath: preferSharedLocalPath,
            log: log
        )
        switch installRes {
        case .success(let info):
            await restartSharedServerIfRunning(binaryURL: info.binaryURL, log: log)
            return .success((info.binaryURL, oldVersionStr, info.version))
        case .failure(let err):
            return .failure(err)
        }
    }

    private func restartSharedServerIfRunning(binaryURL: URL, log: @escaping (String) -> Void) async {
        let status = await SubprocessRunner.run(
            executable: binaryURL.path,
            arguments: ["server", "status"],
            timeoutSeconds: 8
        )
        let lower = status.combined.lowercased()
        if status.exitCode == 0 && (lower.contains("running") || lower.contains("pid")) && !lower.contains("not running") {
            log("检测到后台共享 CLI Server 正在运行，正在重启以匹配新版本...")
            let restartRes = await SubprocessRunner.run(
                executable: binaryURL.path,
                arguments: ["server", "restart"],
                timeoutSeconds: 15
            )
            if !restartRes.combined.isEmpty {
                log(restartRes.combined)
            }
        }
    }

    // MARK: - Flexible releases.json Parser

    private func extractCLIVersion(from json: Any) -> String? {
        if let dict = json as? [String: Any] {
            // Direct key matches for CLI product
            let cliKeys = ["cli", "agy", "antigravity-cli", "antigravity_cli", "Antigravity CLI"]
            for key in cliKeys {
                if let val = dict[key] {
                    if let s = val as? String, SemVer(parsing: s) != nil {
                        return s
                    }
                    if let sub = val as? [String: Any], let v = extractVersionField(from: sub) {
                        return v
                    }
                    if let arr = val as? [[String: Any]], let first = arr.first, let v = extractVersionField(from: first) {
                        return v
                    }
                }
            }

            // Nested container keys like "products", "releases", "data", "items"
            for containerKey in ["products", "releases", "data", "items", "latest"] {
                if let nested = dict[containerKey], let v = extractCLIVersion(from: nested) {
                    return v
                }
            }

            // Case-insensitive fallback over dictionary keys
            for (k, val) in dict {
                let lk = k.lowercased()
                if lk == "cli" || lk.contains("antigravity-cli") || lk.contains("antigravity cli") {
                    if let s = val as? String, SemVer(parsing: s) != nil {
                        return s
                    }
                    if let sub = val as? [String: Any], let v = extractVersionField(from: sub) {
                        return v
                    }
                }
            }
        } else if let arr = json as? [Any] {
            for item in arr {
                guard let dict = item as? [String: Any] else { continue }
                let idFields = ["id", "product", "name", "slug", "key"].compactMap { (dict[$0] as? String)?.lowercased() }
                if idFields.contains(where: { $0 == "cli" || $0 == "agy" || $0.contains("cli") }) {
                    if let v = extractVersionField(from: dict) {
                        return v
                    }
                }
            }
        }
        return nil
    }

    private func extractHubVersion(from json: Any) -> String? {
        guard let dict = json as? [String: Any],
              let latest = dict["latest"] as? [String: Any],
              let hub = latest["hub"] as? [String: Any],
              let ver = hub["version"] as? String else {
            return nil
        }
        return SemVer(parsing: ver)?.raw ?? ver
    }

    private func extractCLIHighlights(from json: Any) -> [String] {
        guard let dict = json as? [String: Any],
              let latest = dict["latest"] as? [String: Any],
              let cli = latest["cli"] as? [String: Any],
              let highlights = cli["highlights"] as? [String] else {
            return []
        }
        return Array(highlights.prefix(4))
    }

    private func extractVersionField(from dict: [String: Any]) -> String? {
        for key in ["version", "latest", "latestVersion", "latest_version", "tag", "tagName", "release"] {
            if let s = dict[key] as? String, SemVer(parsing: s) != nil {
                return s
            }
            if let sub = dict[key] as? [String: Any], let v = extractVersionField(from: sub) {
                return v
            }
        }
        return nil
    }
}
