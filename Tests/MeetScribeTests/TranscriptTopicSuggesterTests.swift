import XCTest
@testable import MeetScribe

final class TranscriptTopicSuggesterTests: XCTestCase {
    func testRepeatedPhraseBecomesTopic() {
        XCTAssertEqual(
            TranscriptTopicSuggester.slug(
                "We reviewed the fee cycle. The fee cycle needs validation."),
            "fee-cycle")
    }

    func testStopwordsAndNumbersDoNotBecomeTopic() {
        XCTAssertEqual(
            TranscriptTopicSuggester.slug(
                "Okay, we should review the 2026 rate card and rate card changes."),
            "rate-card")
    }

    func testEmptyOrFillerOnlyTextHasNoTopic() {
        XCTAssertNil(TranscriptTopicSuggester.slug("okay yeah thank you"))
    }

    func testConversationalEnglishFragmentDoesNotBecomeTopic() {
        XCTAssertEqual(
            TranscriptTopicSuggester.slug(
                "Not all ideas are ready. Analytics operating model. "
                    + "Review the analytics operating model."),
            "analytics-operating")
    }

    func testFrequentConversationFillerDoesNotBecomeTopic() {
        XCTAssertEqual(
            TranscriptTopicSuggester.slug(
                "Let's say we wait. Let's say last week. Last week, let's say. "
                    + "I don't know. The pricing tier and the pricing tier rules."),
            "pricing-tier")
    }

    func testAcronymsCountButShortWordsDoNot() {
        XCTAssertEqual(
            TranscriptTopicSuggester.slug("We go to the AI roadmap. So the AI roadmap is up."),
            "ai-roadmap")
    }

    func testRepeatedSpanishFillerDoesNotBecomeTopic() {
        XCTAssertEqual(
            TranscriptTopicSuggester.slug(
                "Vale, más más. Revisamos el onboarding institucional. "
                    + "El onboarding institucional necesita pruebas."),
            "onboarding-institucional")
    }
}
