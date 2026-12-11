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
        XCTAssertEqual(ACABTheme.defaultSize(.largeTitle), 34)
        XCTAssertEqual(ACABTheme.defaultSize(.title), 28)
        XCTAssertEqual(ACABTheme.defaultSize(.title2), 22)
        XCTAssertEqual(ACABTheme.defaultSize(.title3), 20)
        XCTAssertEqual(ACABTheme.defaultSize(.headline), 17)
        XCTAssertEqual(ACABTheme.defaultSize(.callout), 16)
        XCTAssertEqual(ACABTheme.defaultSize(.subheadline), 15)
        XCTAssertEqual(ACABTheme.defaultSize(.footnote), 13)
        XCTAssertEqual(ACABTheme.defaultSize(.caption2), 11)
    }
}
