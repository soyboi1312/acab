import XCTest
@testable import Beacons

/// Pins the sizes iPhone and iPad draw with. The Mac build has its own values (the Mac fences in
/// Theme.swift), and these tests run on an iPhone simulator, so a Mac tuning pass that moves a
/// phone value by accident fails here.
final class ThemeSizeTests: XCTestCase {
    func testPhoneSizes() {
        XCTAssertEqual(ACABTheme.hit, 44)
        XCTAssertEqual(ACABTheme.pad, 16)
        XCTAssertEqual(ACABTheme.radius, 12)
        XCTAssertEqual(mapControlSize, 44)
        XCTAssertEqual(ACABTheme.defaultSize(.body), 17)
        XCTAssertEqual(ACABTheme.defaultSize(.caption), 12)
    }
}
