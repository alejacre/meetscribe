import XCTest
@testable import MeetScribe

final class TranscriptProcessorTests: XCTestCase {
    func testLongTranscriptsReceiveExtendedProcessingTimeout() {
        XCTAssertEqual(
            TranscriptProcessorSupport.timeout(for: String(repeating: "a", count: 1_000)),
            300)
        XCTAssertEqual(
            TranscriptProcessorSupport.timeout(for: String(repeating: "a", count: 50_000)),
            900)
    }

    func testSafeProcessingRestoresOnlyTurnThatLostTooMuchContent() {
        let context = "We confirmed staffing timing support readiness dependencies risks customer "
            + "communications approvals metrics dashboards escalation training operations ownership "
            + "launch migration rollback monitoring testing documentation release planning review cadence."
        let original = transcript("""
        [00:00:01] **Me:** Um, we reviewed the launch plan and approved the release.
        [00:00:02] **Them:** The customer migration rollback monitoring owner
        will confirm testing documentation readiness.
        [00:00:03] **Me:** \(context)
        """)
        let processed = TranscriptProcessorSupport.extractTopic(processedTranscript("""
        [00:00:01] **Me:** We reviewed the launch plan and approved the release.
        [00:00:02] **Them:** The customer migration owner.
        [00:00:03] **Me:** \(context)
        """)).1

        XCTAssertEqual(
            TranscriptProcessorSupport.validationFailure(
                original: original,
                processed: processed),
            .turnContentLoss)
        guard case .success(let repaired) = TranscriptProcessorSupport.safeProcessedTranscript(
            original: original,
            processed: processed)
        else {
            return XCTFail("expected recoverable content loss")
        }

        XCTAssertTrue(repaired.contains(
            "[00:00:01] **Me:** We reviewed the launch plan and approved the release."))
        XCTAssertFalse(repaired.contains("Um, we reviewed"))
        XCTAssertTrue(repaired.contains(
            "[00:00:02] **Them:** The customer migration rollback monitoring owner\n"
                + "will confirm testing documentation readiness."))
        XCTAssertTrue(TranscriptProcessorSupport.structurallyValid(
            original: original,
            processed: repaired))
    }

    func testSafeProcessingRestoresMinimumTurnsNeededForGlobalRetention() {
        let original = transcript("""
        [00:00:01] **Me:** alpha bravo charlie delta echo foxtrot golf hotel india juliet
        [00:00:02] **Them:** kilo lima mike november oscar papa quebec romeo sierra tango
        [00:00:03] **Me:** uniform victor whiskey xray yankee zulu one two three four
        """)
        let processed = TranscriptProcessorSupport.extractTopic(processedTranscript("""
        [00:00:01] **Me:** alpha bravo charlie delta echo foxtrot golf hotel
        [00:00:02] **Them:** kilo lima mike november oscar papa quebec romeo
        [00:00:03] **Me:** uniform victor whiskey xray yankee zulu one two
        """)).1

        XCTAssertEqual(
            TranscriptProcessorSupport.validationFailure(
                original: original,
                processed: processed),
            .globalContentLoss)
        guard case .success(let repaired) = TranscriptProcessorSupport.safeProcessedTranscript(
            original: original,
            processed: processed)
        else {
            return XCTFail("expected recoverable global content loss")
        }

        XCTAssertTrue(repaired.contains("hotel india juliet"))
        XCTAssertFalse(repaired.contains("romeo sierra tango"))
        XCTAssertFalse(repaired.contains("two three four"))
        XCTAssertTrue(TranscriptProcessorSupport.structurallyValid(
            original: original,
            processed: repaired))
    }

    func testSafeProcessingDoesNotRepairStructuralChanges() {
        let original = originalTranscript()
        let processed = TranscriptProcessorSupport.extractTopic(processedTranscript()).1
            .replacingOccurrences(of: "[00:00:01] **Me:**", with: "[00:00:02] **Me:**")

        XCTAssertEqual(
            TranscriptProcessorSupport.safeProcessedTranscript(
                original: original,
                processed: processed),
            .failure(.turnMarkersChanged))
    }

    func testEditedFrontmatterAndMetadataAreRestored() throws {
        let original = originalTranscript()
        let processed = TranscriptProcessorSupport.extractTopic(processedTranscript()).1
        let edited = processed
            .replacingOccurrences(of: "tags: [meeting", with: "tags: [hiring, meeting")
            .replacingOccurrences(of: "cleaned=false", with: "cleaned=true")
        XCTAssertNotEqual(edited, processed)
        XCTAssertNotNil(TranscriptProcessorSupport.validationFailure(
            original: original, processed: edited))

        let repaired = try TranscriptProcessorSupport.safeProcessedTranscript(
            original: original, processed: edited).get()

        XCTAssertNil(TranscriptProcessorSupport.validationFailure(
            original: original, processed: repaired))
        XCTAssertFalse(repaired.contains("hiring"))
        XCTAssertEqual(repaired.components(separatedBy: "<!-- meetscribe:").count, 2)
        XCTAssertTrue(repaired.contains("## Summary"))

        XCTAssertEqual(
            TranscriptProcessorSupport.safeProcessedTranscript(
                original: original,
                processed: edited.replacingOccurrences(
                    of: "## Summary", with: "## Decisions\n- Ship.\n\n## Summary")),
            .failure(.frontmatterChanged))

        // Text after the comment is the agent's, and a missing comment means
        // the output was cut off.
        let chatty = try TranscriptProcessorSupport.safeProcessedTranscript(
            original: original, processed: edited + "\nI fixed the punctuation.\n").get()
        XCTAssertEqual(chatty, repaired)
        let cut = try XCTUnwrap(edited.range(of: "<!-- meetscribe:"))
        XCTAssertEqual(
            TranscriptProcessorSupport.safeProcessedTranscript(
                original: original, processed: String(edited[..<cut.lowerBound])),
            .failure(.frontmatterChanged))
    }

    func testDecisionsAndActionItemsBeforeTranscriptAreAccepted() {
        let processed = TranscriptProcessorSupport.extractTopic(processedTranscript()).1
            .replacingOccurrences(
                of: "## Transcript",
                with: "## Decisions\n\n- Ship it.\n\n## Action items\n\n- Me: write it down\n\n## Transcript")
        XCTAssertTrue(processed.contains("## Action items"))
        XCTAssertNil(TranscriptProcessorSupport.validationFailure(
            original: originalTranscript(),
            processed: processed))
    }

    func testFactoryBuildsOnlyKiroProvider() {
        XCTAssertNil(TranscriptProcessorFactory.make(configuration: .disabled))
        XCTAssertEqual(
            TranscriptProcessorFactory.make(configuration: .kiroCLI)?.id,
            "kiro-cli")
    }

    func testInvalidTopicIsDiscardedWithoutRejectingSafeBody() {
        let output = processedTranscript().replacingOccurrences(
            of: "<!-- topic: planning -->",
            with: "<!-- topic: pricing-tier-launch-review -->")

        let (topic, body) = TranscriptProcessorSupport.extractTopic(output)

        XCTAssertEqual(topic, "pricing-tier-launch")
        XCTAssertTrue(TranscriptProcessorSupport.structurallyValid(
            original: originalTranscript(),
            processed: body))
        XCTAssertFalse(body.contains("<!-- topic:"))
    }

    private func originalTranscript() -> String {
        transcript("[00:00:01] **Me:** um hello")
    }

    private func transcript(_ body: String) -> String {
        """
        ---
        date: 2026-08-20
        attendees: []
        tags: [meeting, transcript]
        ---

        ## Transcript

        \(body)

        <!-- meetscribe: app=manual, duration=00:00:02, model=test, cleaned=false, processor=none -->
        """
    }

    private func processedTranscript() -> String {
        processedTranscript("[00:00:01] **Me:** Hello.")
    }

    private func processedTranscript(_ body: String) -> String {
        """
        <!-- topic: planning -->
        ---
        date: 2026-08-20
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
