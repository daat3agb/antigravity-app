import Foundation
import AppKit
import Carbon
import UserNotifications
import IOKit.pwr_mgt

// MARK: - Global Hotkey Manager (Customizable Presets)

enum GlobalHotkeyPreset: String, Codable, CaseIterable, Identifiable {
    case optionCommandA
    case optionSpace
    case controlCommandA
    case controlSpace

    var id: String { rawValue }

    var displayLabel: String {
        switch self {
        case .optionCommandA: return "⌥⌘A"
        case .optionSpace: return "⌥Space"
        case .controlCommandA: return "⌃⌘A"
        case .controlSpace: return "⌃Space"
        }
    }

    var keyCode: UInt32 {
        switch self {
        case .optionCommandA, .controlCommandA: return UInt32(kVK_ANSI_A)
        case .optionSpace, .controlSpace: return UInt32(kVK_Space)
        }
    }

    var modifiers: UInt32 {
        switch self {
        case .optionCommandA: return UInt32(cmdKey | optionKey)
        case .optionSpace: return UInt32(optionKey)
        case .controlCommandA: return UInt32(cmdKey | controlKey)
        case .controlSpace: return UInt32(controlKey)
        }
    }
}

/// Registers a system-wide macOS hotkey via Carbon `RegisterEventHotKey` (requires NO Accessibility permissions).
final class GlobalHotkeyManager {
    static let shared = GlobalHotkeyManager()

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var activePreset: GlobalHotkeyPreset?
    private var onTrigger: (() -> Void)?

    private init() {}

    func setEnabled(_ enabled: Bool, preset: GlobalHotkeyPreset, onTrigger: @escaping () -> Void) {
        self.onTrigger = onTrigger
        if !enabled {
            unregister()
            return
        }
        if activePreset != preset || hotKeyRef == nil {
            unregister()
            register(preset: preset)
        }
    }

    private func register(preset: GlobalHotkeyPreset) {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let callback: EventHandlerUPP = { _, eventRef, _ in
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            if status == noErr && hotKeyID.id == 1 {
                DispatchQueue.main.async {
                    GlobalHotkeyManager.shared.onTrigger?()
                }
            }
            return noErr
        }

        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            nil,
            &eventHandlerRef
        )

        let hotKeyID = EventHotKeyID(signature: OSType(0x41475948), id: 1) // 'AGYH'
        RegisterEventHotKey(
            preset.keyCode,
            preset.modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        activePreset = preset
    }

    func unregister() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
        activePreset = nil
    }
}

// MARK: - Launch at Login (macOS 12 LaunchAgent)

enum LaunchAtLoginManager {
    private static let label = "com.local.antigravity-app.launcher"

    private static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(label).plist")
    }

    static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    @discardableResult
    static func setEnabled(_ enabled: Bool) -> Bool {
        let fm = FileManager.default
        if !enabled {
            try? fm.removeItem(at: plistURL)
            return true
        }

        let bundlePath = Bundle.main.bundlePath
        guard bundlePath.hasSuffix(".app") else { return false }

        let dir = plistURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": ["/usr/bin/open", "-a", bundlePath],
            "RunAtLoad": true,
            "KeepAlive": false
        ]
        do {
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: plistURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}

// MARK: - Keep Computer Awake (IOKit IOPMAssertion)

/// Prevents idle macOS system sleep while enabled (for long-running Agent tasks / `/goal`).
/// Automatically releases the power assertion on disable or process termination.
final class KeepAwakeManager {
    static let shared = KeepAwakeManager()

    private var assertionID: IOPMAssertionID = 0
    private var isActive = false

    private init() {}

    func setEnabled(_ enabled: Bool) {
        if enabled {
            enable()
        } else {
            disable()
        }
    }

    private func enable() {
        guard !isActive else { return }
        let reason = "Antigravity keeping system awake for active agent tasks" as CFString
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason,
            &assertionID
        )
        if status == kIOReturnSuccess {
            isActive = true
        }
    }

    func disable() {
        guard isActive else { return }
        IOPMAssertionRelease(assertionID)
        assertionID = 0
        isActive = false
    }
}

// MARK: - Native macOS Notifications

enum NativeNotificationManager {
    static func requestPermissionIfNeeded() {
        guard Bundle.main.bundlePath.hasSuffix(".app") else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func sendUpdateAvailableNotification(latestVersion: String, currentVersion: String) {
        guard Bundle.main.bundlePath.hasSuffix(".app") else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized else { return }
            let content = UNMutableNotificationContent()
            content.title = "Antigravity 发现官方新版本"
            content.body = "CLI & Hub 新版本 v\(latestVersion) 已发布（当前 v\(currentVersion)），打开窗口即可一键更新。"
            content.sound = .default
            let request = UNNotificationRequest(
                identifier: "antigravity.cli.update.\(latestVersion)",
                content: content,
                trigger: nil
            )
            center.add(request)
        }
    }
}
