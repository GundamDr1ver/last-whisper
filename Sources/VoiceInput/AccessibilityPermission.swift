import AppKit
import ApplicationServices

enum AccessibilityPermissionStatus: Equatable {
    case denied
    case limited
    case allApplications
}

/// macOS 27.3 replaces the accessibility prompt with a per-application
/// approval list in System & App Protection Override. The pane keeps its old
/// system-preferences URL, but the app has to send the user there directly.
enum AccessibilityPermission {
    static let settingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    )!

    static func requiresManualApproval(on version: OperatingSystemVersion) -> Bool {
        version.majorVersion > 27 || (version.majorVersion == 27 && version.minorVersion >= 3)
    }

    static var requiresManualApproval: Bool {
        requiresManualApproval(on: ProcessInfo.processInfo.operatingSystemVersion)
    }

    static func status() -> AccessibilityPermissionStatus {
        guard AXIsProcessTrusted() else { return .denied }
        if #available(macOS 27.3, *) {
            let options = [
                kAXTrustedCheckOptionTargetBundleIdentifier as String: kAXTrustedCheckTargetAllApplications
            ] as CFDictionary
            return AXIsProcessTrustedWithOptions(options) ? .allApplications : .limited
        }
        return .allApplications
    }

    /// `AXIsProcessTrusted()` only says that at least one application is
    /// allowed on macOS 27.3. Check the focused target before recording.
    static func canControl(_ application: NSRunningApplication) -> Bool {
        if #available(macOS 27.3, *), let bundleIdentifier = application.bundleIdentifier {
            let options = [
                kAXTrustedCheckOptionTargetBundleIdentifier as String: bundleIdentifier
            ] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted()
    }

    @MainActor
    static func request() {
        if requiresManualApproval {
            openSettings()
        } else {
            _ = AXIsProcessTrustedWithOptions(
                [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            )
        }
    }

    @MainActor
    static func openSettings() {
        NSWorkspace.shared.open(settingsURL)
    }

    static func deniedMessage(for application: NSRunningApplication) -> String {
        if requiresManualApproval {
            let name = application.localizedName ?? application.bundleIdentifier ?? "目标 App"
            return "请在“系统设置 → 隐私与安全性 → 系统与 App 保护覆盖”中允许 speakeasy 访问 \(name) 后重试。"
        }
        return "请先授予辅助功能权限。"
    }
}
