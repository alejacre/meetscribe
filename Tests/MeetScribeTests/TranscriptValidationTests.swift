import XCTest
@testable import MeetScribe

final class TranscriptValidationTests: XCTestCase {
    func testExtractTopic() {
        let (slug, body) = TranscriptProcessorSupport.extractTopic(
            "<!-- topic: q3-budget-review -->\n# Meeting transcript\nrest")
        XCTAssertEqual(slug, "q3-budget-review")
        XCTAssertTrue(body.hasPrefix("# Meeting transcript"))
    }

    func testExtractTopicSanitizesAndRejectsUnboundedNames() {
        XCTAssertEqual(
            TranscriptProcessorSupport.extractTopic("<!-- topic: Q3 Budget! Review -->\nbody").0,
            "q3-budget-review")
        XCTAssertEqual(
            TranscriptProcessorSupport.extractTopic(
                "<!-- topic: review-of-the-q3-budget-forecast -->\nbody").0,
            "review-q3-budget")
        XCTAssertNil(TranscriptProcessorSupport.extractTopic(
            "<!-- topic: this-is-about-that -->\nbody").0)
        XCTAssertNil(TranscriptProcessorSupport.extractTopic("<!-- topic: -- -->\nbody").0)
        XCTAssertNil(TranscriptProcessorSupport.extractTopic(
            "<!-- topic: \(String(repeating: "a", count: 65)) -->\nbody").0)
    }

    func testNoTopicLine() {
        let (slug, body) = TranscriptProcessorSupport.extractTopic("# Meeting transcript\nrest\n")
        XCTAssertNil(slug)
        XCTAssertTrue(body.hasPrefix("# Meeting transcript"))
    }

    func testStructuralValidationAcceptsSummaryAndCleanedBody() {
        XCTAssertTrue(TranscriptProcessorSupport.structurallyValid(
            original: transcript("[00:00:01] **Me:** um hello"),
            processed: processedTranscript("[00:00:01] **Me:** Hello.")))
    }

    func testStructuralValidationAcceptsRecognizableShortTurnCleanup() {
        let context = "We reviewed launch migration rollback monitoring ownership testing "
            + "documentation staffing timing support readiness dependencies risks customer "
            + "communications approvals metrics dashboards escalation training and operations."
        let original = transcript("""
        [00:00:01] **Me:** if you get an AMRA and
        [00:00:02] **Them:** \(context)
        """)
        let processed = processedTranscript("""
        [00:00:01] **Me:** with Amra, and
        [00:00:02] **Them:** \(context)
        """)

        XCTAssertTrue(TranscriptProcessorSupport.structurallyValid(
            original: original,
            processed: processed))
    }

    func testStructuralValidationRejectsUnsafeShortTurnRewrite() {
        let context = "We reviewed launch migration rollback monitoring ownership testing "
            + "documentation staffing timing support readiness dependencies risks customer "
            + "communications approvals metrics dashboards escalation training and operations."
        let original = transcript("""
        [00:00:01] **Me:** Yeah, not the deal.
        [00:00:02] **Them:** \(context)
        """)
        let processed = processedTranscript("""
        [00:00:01] **Me:** Yeah, ideal.
        [00:00:02] **Them:** \(context)
        """)

        XCTAssertEqual(
            TranscriptProcessorSupport.validationFailure(
                original: original,
                processed: processed),
            .turnContentLoss)
    }

    func testStructuralValidationRejectsDroppedTurn() {
        let original = transcript("""
        [00:00:01] **Me:** Hello.
        [00:00:02] **Them:** Hi.
        """)
        let processed = processedTranscript("[00:00:01] **Me:** Hello.")

        XCTAssertEqual(
            TranscriptProcessorSupport.validationFailure(
                original: original,
                processed: processed),
            .turnMarkersChanged)
    }

    func testStructuralValidationRejectsChangedMetadata() {
        let original = transcript("[00:00:01] **Me:** Hello.")
        let processed = processedTranscript("[00:00:01] **Me:** Hello.")
            .replacingOccurrences(of: "model=test", with: "model=other")

        XCTAssertEqual(
            TranscriptProcessorSupport.validationFailure(
                original: original,
                processed: processed),
            .metadataChanged)
    }

    func testStructuralValidationRejectsInventedTranscript() {
        let original = transcript("""
        [00:00:01] **Me:** We approved the launch for Friday.
        [00:00:02] **Them:** I will prepare the customer migration.
        """)
        let processed = processedTranscript("""
        [00:00:01] **Me:** Completely unrelated invented sentence.
        [00:00:02] **Them:** Another fabricated response appears here.
        """)

        XCTAssertNotNil(TranscriptProcessorSupport.validationFailure(
            original: original,
            processed: processed))
    }

    func testStructuralValidationRejectsPartialTranscriptLoss() {
        let original = transcript("""
        [00:00:01] **Me:** We reviewed the launch plan customer migration rollback monitoring and ownership.
        [00:00:02] **Them:** The team confirmed testing documentation support staffing and release timing.
        """)
        let processed = processedTranscript("""
        [00:00:01] **Me:** We reviewed the launch plan.
        [00:00:02] **Them:** The team confirmed testing documentation.
        """)

        XCTAssertNotNil(TranscriptProcessorSupport.validationFailure(
            original: original,
            processed: processed))
    }

    private func transcript(_ body: String) -> String {
        """
        ---
        date: 2026-07-28
        attendees: []
        tags: [meeting, transcript]
        ---

        ## Transcript

        \(body)

        <!-- meetscribe: app=manual, duration=00:00:02, model=test, cleaned=false, processor=none -->
        """
    }

    private func processedTranscript(_ body: String) -> String {
        """
        ---
        date: 2026-07-28
        attendees: []
        tags: [meeting, transcript]
        ---

        ## Summary

        Greeting.

        ## Transcript

        \(body)

        <!-- meetscribe: app=manual, duration=00:00:02, model=test, cleaned=false, processor=none -->
        """
    }
}
