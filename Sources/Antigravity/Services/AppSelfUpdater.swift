import Foundation
import AppKit

enum AppUpdateSource: Equatable {
    case localBuild(appURL: URL, builtAt: Date)
    case gitHubRelease(downloadURL: URL, releasePageURL: URL, assetName: String, isZip: Bool)
}

struct AppSelfUpdateInfo: Equatable {
    let currentVersion: String
    let currentBuild: Int
    let availableVersion: String
    let availableBuild: Int
    let source: AppUpdateSource
    let releaseNotes: String
    let summary: String
}

/// Checks for newer versions of the native `Antigravity.app` shell itself (both local `./build_app.sh` builds
/// and GitHub Releases) and performs atomic self-replacement + automatic relaunch without manual DMG install.
final class AppSelfUpdater {
    static let shared = AppSelfUpdater()

    private let gitHubLatestAPI = URL(string: "https://api.github.com/repos/daat3agb/antigravity-app/releases/latest")!
    private let fm = FileManager.default

    private init() {}

    var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
    }

    var currentBuild: Int {
        Int((Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "1") ?? 1
    }

    var currentBundleID: String {
        Bundle.main.bundleIdentifier ?? "com.local.antigravity-app"
    }

    var currentAppBundleURL: URL {
        Bundle.main.bundleURL
    }

    var currentArch: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    private func assetMatchesCurrentArch(_ lowerName: String) -> Bool {
        if lowerName.contains("universal") { return true }
        let hasArm = lowerName.contains("arm64") || lowerName.contains("aarch64")
        let hasX86 = lowerName.contains("x86_64") || lowerName.contains("amd64") || lowerName.contains("intel")
        if currentArch == "arm64" {
            return hasArm || !hasX86
        } else {
            return hasX86 || !hasArm
        }
    }

    var isRunningFromAppBundle: Bool {
        currentAppBundleURL.pathExtension.lowercased() == "app"
    }

    private var currentMainBinaryModDate: Date? {
        let bin = currentAppBundleURL
            .appendingPathComponent("Contents/MacOS/AntigravityApp")
        let fallback = currentAppBundleURL
            .appendingPathComponent("Contents/MacOS/Antigravity")
        let target = fm.fileExists(atPath: bin.path) ? bin : fallback
        let attrs = try? fm.attributesOfItem(atPath: target.path)
        return attrs?[.modificationDate] as? Date
    }

    // MARK: - Local Build Detection

    /// Inspects `<projectPath>/dist/Antigravity.app` and returns update info if it is newer than the running app.
    func checkLocalBuild(projectPath: String, forceIncludeEvenIfSameVersion: Bool = false) -> AppSelfUpdateInfo? {
        let trimmed = projectPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let projectURL = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath)
        // Skip while `./release.sh` or packaging script holds `.build/.building` lock
        let buildLock = projectURL.appendingPathComponent(".build/.building")
        if fm.fileExists(atPath: buildLock.path) {
            return nil
        }

        let candidateApp = projectURL
            .appendingPathComponent("dist/Antigravity.app")
            .standardizedFileURL

        // Do not offer to overwrite ourselves with the exact same path
        if candidateApp.path == currentAppBundleURL.standardizedFileURL.path {
            return nil
        }

        let plistURL = candidateApp.appendingPathComponent("Contents/Info.plist")
        guard let plistData = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let bundleID = plist["CFBundleIdentifier"] as? String,
              bundleID == currentBundleID else {
            return nil
        }

        let candidateBin = candidateApp.appendingPathComponent("Contents/MacOS/AntigravityApp")
        guard fm.isExecutableFile(atPath: candidateBin.path) else { return nil }

        let candVersion = (plist["CFBundleShortVersionString"] as? String) ?? "0.0.0"
        let candBuild = Int((plist["CFBundleVersion"] as? String) ?? "0") ?? 0
        let candAttrs = try? fm.attributesOfItem(atPath: candidateBin.path)
        let candDate = (candAttrs?[.modificationDate] as? Date) ?? Date.distantPast

        let isNewerSemVer: Bool = {
            if let cv = SemVer(parsing: candVersion), let cur = SemVer(parsing: currentVersion) {
                return cv > cur
            }
            return false
        }()
        let isSameSemVerNewerBuild: Bool = {
            if let cv = SemVer(parsing: candVersion), let cur = SemVer(parsing: currentVersion) {
                return cv == cur && candBuild > currentBuild
            }
            return candBuild > currentBuild
        }()
        let isNewerTimestamp: Bool = {
            guard let curDate = currentMainBinaryModDate else { return true }
            return candDate.timeIntervalSince(curDate) > 5.0
        }()

        guard forceIncludeEvenIfSameVersion || isNewerSemVer || isSameSemVerNewerBuild || isNewerTimestamp else {
            return nil
        }

        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        let summary = "检测到本地新构建 v\(candVersion)（Build \(candBuild)，编译于 \(fmt.string(from: candDate))）"
        return AppSelfUpdateInfo(
            currentVersion: currentVersion,
            currentBuild: currentBuild,
            availableVersion: candVersion,
            availableBuild: candBuild,
            source: .localBuild(appURL: candidateApp, builtAt: candDate),
            releaseNotes: "来源：\(candidateApp.path)",
            summary: summary
        )
    }

    // MARK: - GitHub Releases Check

    func checkGitHubRelease() async -> Result<AppSelfUpdateInfo?, Error> {
        var req = URLRequest(url: gitHubLatestAPI)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 12
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Antigravity-macOS/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                return .failure(NSError(
                    domain: "Antigravity",
                    code: code,
                    userInfo: [NSLocalizedDescriptionKey: "查询 GitHub Release 失败（HTTP \(code)）"]
                ))
            }

            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tagName = root["tag_name"] as? String,
                  let remoteVer = SemVer(parsing: tagName),
                  let localVer = SemVer(parsing: currentVersion) else {
                return .success(nil)
            }

            guard remoteVer > localVer else {
                return .success(nil)
            }

            let htmlURLStr = (root["html_url"] as? String) ?? "https://github.com/daat3agb/antigravity-app/releases/latest"
            let releasePageURL = URL(string: htmlURLStr) ?? URL(string: "https://github.com/daat3agb/antigravity-app/releases/latest")!
            let body = (root["body"] as? String) ?? ""
            let assets = (root["assets"] as? [[String: Any]]) ?? []

            // Prefer lightweight shell-only .zip asset (~1.2 MB) matching current CPU arch for instant in-app update
            var chosenURL: URL?
            var chosenName = ""
            var chosenIsZip = false

            for asset in assets {
                guard let name = asset["name"] as? String,
                      let dlStr = asset["browser_download_url"] as? String,
                      let dlURL = URL(string: dlStr) else { continue }
                let lower = name.lowercased()
                if lower.hasSuffix(".zip") && lower.contains("update") && assetMatchesCurrentArch(lower) {
                    chosenURL = dlURL
                    chosenName = name
                    chosenIsZip = true
                    break
                }
            }

            // Fallback to any arch-compatible .zip or .dmg asset
            if chosenURL == nil {
                for asset in assets {
                    guard let name = asset["name"] as? String,
                          let dlStr = asset["browser_download_url"] as? String,
                          let dlURL = URL(string: dlStr) else { continue }
                    let lower = name.lowercased()
                    guard assetMatchesCurrentArch(lower) else { continue }
                    if lower.hasSuffix(".zip") {
                        chosenURL = dlURL
                        chosenName = name
                        chosenIsZip = true
                        break
                    } else if lower.hasSuffix(".dmg") && chosenURL == nil {
                        chosenURL = dlURL
                        chosenName = name
                        chosenIsZip = false
                    }
                }
            }

            guard let dlURL = chosenURL else {
                return .success(nil)
            }

            let info = AppSelfUpdateInfo(
                currentVersion: currentVersion,
                currentBuild: currentBuild,
                availableVersion: remoteVer.raw,
                availableBuild: 0,
                source: .gitHubRelease(
                    downloadURL: dlURL,
                    releasePageURL: releasePageURL,
                    assetName: chosenName,
                    isZip: chosenIsZip
                ),
                releaseNotes: body,
                summary: "GitHub 已发布客户端新版本 v\(remoteVer.raw)（当前 v\(currentVersion)）"
            )
            return .success(info)
        } catch {
            return .failure(error)
        }
    }

    // MARK: - Download, Verify & Atomic Self-Replace + Relaunch

    func applyUpdate(
        _ info: AppSelfUpdateInfo,
        progress: @escaping (String) -> Void
    ) async -> Result<Void, Error> {
        guard isRunningFromAppBundle else {
            return .failure(NSError(
                domain: "Antigravity",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "当前不是以 .app 包方式运行，无法原地替换。"]
            ))
        }

        let workDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("AntigravitySelfUpdate-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        } catch {
            return .failure(error)
        }

        let stagedAppURL: URL
        switch info.source {
        case .localBuild(let appURL, _):
            progress("正在校验并暂存本地构建 \(appURL.lastPathComponent)...")
            let dest = workDir.appendingPathComponent("Antigravity.app")
            let copyRes = await SubprocessRunner.run(
                executable: "/usr/bin/ditto",
                arguments: [appURL.path, dest.path],
                timeoutSeconds: 60
            )
            guard copyRes.exitCode == 0 else {
                try? fm.removeItem(at: workDir)
                return .failure(NSError(
                    domain: "Antigravity",
                    code: Int(copyRes.exitCode),
                    userInfo: [NSLocalizedDescriptionKey: "复制本地构建失败：\(copyRes.combined)"]
                ))
            }
            stagedAppURL = dest

        case .gitHubRelease(let downloadURL, _, let assetName, let isZip):
            progress("正在下载客户端更新包 \(assetName)...")
            let downloadedFile = workDir.appendingPathComponent(assetName)
            do {
                let (tmpURL, response) = try await URLSession.shared.download(from: downloadURL)
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    throw NSError(
                        domain: "Antigravity",
                        code: (response as? HTTPURLResponse)?.statusCode ?? -1,
                        userInfo: [NSLocalizedDescriptionKey: "下载更新包失败（HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)）"]
                    )
                }
                try fm.moveItem(at: tmpURL, to: downloadedFile)
            } catch {
                try? fm.removeItem(at: workDir)
                return .failure(error)
            }

            if isZip {
                progress("正在解压更新包...")
                let extractDir = workDir.appendingPathComponent("extracted", isDirectory: true)
                try? fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
                let unzipRes = await SubprocessRunner.run(
                    executable: "/usr/bin/ditto",
                    arguments: ["-xk", downloadedFile.path, extractDir.path],
                    timeoutSeconds: 60
                )
                guard unzipRes.exitCode == 0 else {
                    try? fm.removeItem(at: workDir)
                    return .failure(NSError(
                        domain: "Antigravity",
                        code: Int(unzipRes.exitCode),
                        userInfo: [NSLocalizedDescriptionKey: "解压更新包失败：\(unzipRes.combined)"]
                    ))
                }
                guard let foundApp = findAppBundle(in: extractDir) else {
                    try? fm.removeItem(at: workDir)
                    return .failure(NSError(
                        domain: "Antigravity",
                        code: 404,
                        userInfo: [NSLocalizedDescriptionKey: "更新包内未找到 Antigravity.app。"]
                    ))
                }
                stagedAppURL = foundApp
            } else {
                // Mount .dmg, copy Antigravity.app out, detach .dmg
                progress("正在挂载 DMG 镜像并提取 Antigravity.app...")
                let mountDir = workDir.appendingPathComponent("mnt", isDirectory: true)
                try? fm.createDirectory(at: mountDir, withIntermediateDirectories: true)
                let attachRes = await SubprocessRunner.run(
                    executable: "/usr/bin/hdiutil",
                    arguments: ["attach", "-nobrowse", "-readonly", "-mountpoint", mountDir.path, downloadedFile.path],
                    timeoutSeconds: 60
                )
                guard attachRes.exitCode == 0 else {
                    try? fm.removeItem(at: workDir)
                    return .failure(NSError(
                        domain: "Antigravity",
                        code: Int(attachRes.exitCode),
                        userInfo: [NSLocalizedDescriptionKey: "挂载 DMG 失败：\(attachRes.combined)"]
                    ))
                }
                defer {
                    _ = SubprocessRunner.runSync(
                        executable: "/usr/bin/hdiutil",
                        arguments: ["detach", mountDir.path, "-quiet"],
                        timeoutSeconds: 15
                    )
                }
                guard let foundApp = findAppBundle(in: mountDir) else {
                    try? fm.removeItem(at: workDir)
                    return .failure(NSError(
                        domain: "Antigravity",
                        code: 404,
                        userInfo: [NSLocalizedDescriptionKey: "DMG 中未找到 Antigravity.app。"]
                    ))
                }
                let dest = workDir.appendingPathComponent("Antigravity.app")
                let copyRes = await SubprocessRunner.run(
                    executable: "/usr/bin/ditto",
                    arguments: [foundApp.path, dest.path],
                    timeoutSeconds: 120
                )
                guard copyRes.exitCode == 0 else {
                    try? fm.removeItem(at: workDir)
                    return .failure(NSError(
                        domain: "Antigravity",
                        code: Int(copyRes.exitCode),
                        userInfo: [NSLocalizedDescriptionKey: "从 DMG 提取应用失败：\(copyRes.combined)"]
                    ))
                }
                stagedAppURL = dest
            }
        }

        // Verify staged app bundle integrity before touching the installed app
        progress("正在校验新版应用完整性与代码签名...")
        let verifyPlist = stagedAppURL.appendingPathComponent("Contents/Info.plist")
        guard let pData = try? Data(contentsOf: verifyPlist),
              let pDict = try? PropertyListSerialization.propertyList(from: pData, format: nil) as? [String: Any],
              (pDict["CFBundleIdentifier"] as? String) == currentBundleID else {
            try? fm.removeItem(at: workDir)
            return .failure(NSError(
                domain: "Antigravity",
                code: 403,
                userInfo: [NSLocalizedDescriptionKey: "新版应用 Bundle Identifier 不匹配，已中止更新。"]
            ))
        }

        let signRes = await SubprocessRunner.run(
            executable: "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", stagedAppURL.path],
            timeoutSeconds: 30
        )
        guard signRes.exitCode == 0 else {
            try? fm.removeItem(at: workDir)
            return .failure(NSError(
                domain: "Antigravity",
                code: Int(signRes.exitCode),
                userInfo: [NSLocalizedDescriptionKey: "新版应用签名校验失败，已中止更新：\n\(signRes.combined)"]
            ))
        }

        // Launch detached swap-and-relaunch script, then terminate current app cleanly
        progress("校验通过，正在切换至新版并自动重启...")
        do {
            try launchDetachedSwapScript(
                stagedAppURL: stagedAppURL,
                targetAppURL: currentAppBundleURL,
                workDir: workDir
            )
        } catch {
            try? fm.removeItem(at: workDir)
            return .failure(error)
        }

        return .success(())
    }

    private func findAppBundle(in dir: URL) -> URL? {
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return nil
        }
        if let exact = items.first(where: { $0.lastPathComponent == "Antigravity.app" }) {
            return exact
        }
        return items.first(where: { $0.pathExtension.lowercased() == "app" })
    }

    private func launchDetachedSwapScript(
        stagedAppURL: URL,
        targetAppURL: URL,
        workDir: URL
    ) throws {
        let scriptURL = workDir.appendingPathComponent("apply_update.sh")
        let pid = ProcessInfo.processInfo.processIdentifier
        let logFile = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("antigravity-self-update.log").path

        let script = """
        #!/bin/zsh
        set -u
        OLD_PID="\(pid)"
        STAGED_APP="\(escapeForDoubleQuotes(stagedAppURL.path))"
        TARGET_APP="\(escapeForDoubleQuotes(targetAppURL.path))"
        WORK_DIR="\(escapeForDoubleQuotes(workDir.path))"
        LOG_FILE="\(escapeForDoubleQuotes(logFile))"

        exec >> "$LOG_FILE" 2>&1
        echo "=== [$(date '+%H:%M:%S')] Antigravity self-update started ==="
        echo "OLD_PID=$OLD_PID TARGET_APP=$TARGET_APP"

        # 1. Wait for current Antigravity instance to exit cleanly (up to 15s)
        for i in $(seq 1 75); do
            if ! kill -0 "$OLD_PID" 2>/dev/null; then
                break
            fi
            sleep 0.2
        done
        sleep 0.3

        TARGET_DIR="$(dirname "$TARGET_APP")"
        BACKUP_APP="${TARGET_APP}.backup.$$"

        swap_direct() {
            rm -rf "$BACKUP_APP"
            if [[ -d "$TARGET_APP" ]]; then
                mv "$TARGET_APP" "$BACKUP_APP" || return 1
            fi
            if /usr/bin/ditto "$STAGED_APP" "$TARGET_APP"; then
                /usr/bin/xattr -dr com.apple.quarantine "$TARGET_APP" 2>/dev/null || true
                rm -rf "$BACKUP_APP"
                return 0
            else
                echo "Copy failed, rolling back..."
                rm -rf "$TARGET_APP"
                [[ -d "$BACKUP_APP" ]] && mv "$BACKUP_APP" "$TARGET_APP"
                return 1
            fi
        }

        if [[ -w "$TARGET_DIR" ]] && { [[ ! -e "$TARGET_APP" ]] || [[ -w "$TARGET_APP" ]]; }; then
            if ! swap_direct; then
                echo "Direct swap failed."
                exit 1
            fi
        else
            echo "Requesting administrator privileges to update $TARGET_APP..."
            /usr/bin/osascript -e "do shell script \\"rm -rf '$BACKUP_APP' && mv '$TARGET_APP' '$BACKUP_APP' && /usr/bin/ditto '$STAGED_APP' '$TARGET_APP' && (/usr/bin/xattr -dr com.apple.quarantine '$TARGET_APP' || true) && rm -rf '$BACKUP_APP'\\" with administrator privileges" || {
                echo "Admin swap failed or cancelled."
                exit 1
            }
        fi

        echo "Swap succeeded. Relaunching $TARGET_APP..."
        sleep 0.4
        /usr/bin/open -n "$TARGET_APP"
        rm -rf "$WORK_DIR"
        echo "=== Self-update complete ==="
        """

        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        // Detach completely via `nohup /bin/zsh <script> >/dev/null 2>&1 &` so termination of parent app does not kill it
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/zsh")
        launcher.arguments = ["-c", "nohup \"\(escapeForDoubleQuotes(scriptURL.path))\" >/dev/null 2>&1 &"]
        launcher.standardInput = FileHandle.nullDevice
        launcher.standardOutput = FileHandle.nullDevice
        launcher.standardError = FileHandle.nullDevice
        try launcher.run()
        launcher.waitUntilExit()
    }

    private func escapeForDoubleQuotes(_ input: String) -> String {
        input
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "$", with: "\\$")
            .replacingOccurrences(of: "`", with: "\\`")
    }
}
