import XCTest
@testable import VoiceInput

final class AccessibilityPermissionTests: XCTestCase {
    func testManualPermissionFlowStartsAtMacOS273() {
        XCTAssertFalse(AccessibilityPermission.requiresManualApproval(on: .init(majorVersion: 27, minorVersion: 2, patchVersion: 0)))
        XCTAssertTrue(AccessibilityPermission.requiresManualApproval(on: .init(majorVersion: 27, minorVersion: 3, patchVersion: 0)))
        XCTAssertTrue(AccessibilityPermission.requiresManualApproval(on: .init(majorVersion: 27, minorVersion: 10, patchVersion: 0)))
        XCTAssertTrue(AccessibilityPermission.requiresManualApproval(on: .init(majorVersion: 28, minorVersion: 0, patchVersion: 0)))
        XCTAssertFalse(AccessibilityPermission.requiresManualApproval(on: .init(majorVersion: 26, minorVersion: 9, patchVersion: 0)))
    }

    func testSettingsLinkTargetsTheAccessibilityURLNowUsedByTheOverridePane() {
        XCTAssertEqual(
            AccessibilityPermission.settingsURL.absoluteString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        )
    }
}
