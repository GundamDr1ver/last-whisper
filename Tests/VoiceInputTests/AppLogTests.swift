import XCTest
@testable import VoiceInput

final class AppLogTests: XCTestCase {
    func testMaintenanceKeepsOnlyErrorLines() {
        let input = """
        2026-12-03T00:00:00Z [INFO] launch
        2026-12-03T00:00:01Z [ERROR] audio engine failed
        2026-12-03T00:00:02Z [INFO] F13 pressed
        2026-12-03T00:00:03Z [ERROR] request timeout
        """
        XCTAssertEqual(
            AppLog.errorOnly(input),
            "2026-12-03T00:00:01Z [ERROR] audio engine failed\n" +
            "2026-12-03T00:00:03Z [ERROR] request timeout\n"
        )
    }
}
