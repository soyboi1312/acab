import XCTest
@testable import Beacons

/// The Beacon tab's Uptime tile counts days from 24 hours up. Android twin: UptimeTextTest.
final class UptimeTextTests: XCTestCase {
    func testMinutesThenHoursThenDays() {
        XCTAssertEqual(DeviceView.uptimeText(seconds: 0), "0m")
        XCTAssertEqual(DeviceView.uptimeText(seconds: 3599), "59m")
        XCTAssertEqual(DeviceView.uptimeText(seconds: 3600), "1h 0m")
        XCTAssertEqual(DeviceView.uptimeText(seconds: 86399), "23h 59m")
        XCTAssertEqual(DeviceView.uptimeText(seconds: 86400), "1d 0h")
        XCTAssertEqual(DeviceView.uptimeText(seconds: 86400 + 3 * 3600 + 59 * 60), "1d 3h")
        XCTAssertEqual(DeviceView.uptimeText(seconds: 4294967), "49d 17h")   // the old 32-bit wrap point
        XCTAssertEqual(DeviceView.uptimeText(seconds: 120 * 86400), "120d 0h")
    }
}
