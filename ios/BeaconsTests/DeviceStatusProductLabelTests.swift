import XCTest
@testable import Beacons

/// The Beacon tab and the checklist name a beacon board by product, never by board revision: a
/// rev-C slim board reports "A" like rev-A. FAILS IF a revision letter reaches the screen or a
/// non-beacon board loses its fw label. TWIN: Android DeviceStatusProductLabelTest.kt, same fixtures.
final class DeviceStatusProductLabelTests: XCTestCase {

    private func label(_ json: String) throws -> String {
        try JSONDecoder().decode(DeviceStatus.self, from: Data(json.utf8)).productLabel
    }

    func testBeaconBoardsReadAsTheirProduct() throws {
        XCTAssertEqual(try label(#"{"fw":"beacon board 2.2.5","rev":"A"}"#), "beacon slim")
        XCTAssertEqual(try label(#"{"fw":"beacon board rev-B 2.2.5","rev":"B"}"#), "beacon battery")
        XCTAssertEqual(try label(#"{"fw":"beacon board rev-B 2.0.9"}"#), "beacon battery")
    }

    func testOtherBoardsKeepTheirFwLabel() throws {
        XCTAssertEqual(try label(#"{"fw":"beacon board 1.7"}"#), "beacon board")
        XCTAssertEqual(try label(#"{"fw":"ACAB-ouispy 2.2.3"}"#), "ACAB-ouispy")
    }
}
