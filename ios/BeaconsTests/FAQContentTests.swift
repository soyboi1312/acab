import XCTest
@testable import Beacons

/// Pins FAQContent.Question's Mac wording: `qMac` / `aMac` in faq-content.json are optional, and
/// only the Mac Catalyst build reads them, so an iPhone or iPad keeps the shared `q` / `a`.
final class FAQContentTests: XCTestCase {
    private func decode(_ json: String) throws -> FAQContent.Question {
        try JSONDecoder().decode(FAQContent.Question.self, from: Data(json.utf8))
    }

    func testMacWordingIsOptionalAndOnlyTheMacReadsIt() throws {
        let shared = try decode(#"{"id":"q-x","q":"Shared?","a":"tap it"}"#)
        XCTAssertEqual(shared.q, "Shared?")
        XCTAssertEqual(shared.a, "tap it")

        let both = try decode(#"{"id":"q-x","q":"Shared?","a":"tap it","qMac":"Mac?","aMac":"click it"}"#)
        let answerOnly = try decode(#"{"id":"q-x","q":"Shared?","a":"tap it","aMac":"click it"}"#)
        #if targetEnvironment(macCatalyst)
        XCTAssertEqual(both.q, "Mac?")
        XCTAssertEqual(both.a, "click it")
        XCTAssertEqual(answerOnly.q, "Shared?")
        XCTAssertEqual(answerOnly.a, "click it")
        #else
        XCTAssertEqual(both.q, "Shared?")
        XCTAssertEqual(both.a, "tap it")
        XCTAssertEqual(answerOnly.q, "Shared?")
        XCTAssertEqual(answerOnly.a, "tap it")
        #endif
    }

    /// The bundled file, Mac keys and all, still decodes. FAQContent.shared turns a decode failure
    /// into an empty Help screen rather than a crash, so nothing else would notice.
    func testBundledFAQDecodes() {
        XCTAssertFalse(FAQContent.shared.allQuestions.isEmpty)
    }
}
