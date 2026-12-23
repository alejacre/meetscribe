import XCTest
@testable import MeetScribe

final class TranscriptDocumentTests: XCTestCase {
    func testParsesBrowserContentFromMeetScribeMarkdown() {
        let markdown = """
        ---
        date: 2026-08-20
        attendees: []
        tags: [meeting, transcript, product]
        ---

        ## Summary
        The team reviewed the desktop transcript browser.
        The local build is ready for validation.

        ## Decisions
        - Keep transcription local by default.
        - Replace promotional mockups with real screenshots.

        ## Transcript
        [00:00:03] **Me:** Let's review the release plan.
        [00:00:07] **Them:** The local build is green.

        <!-- meetscribe: app=zoom, duration=00:24:18, model=test, cleaned=true, processor=test -->
        """

        let document = TranscriptDocument.parse(
            markdown,
            filename: "2026-08-20-product-review")

        XCTAssertEqual(document.title, "Product review")
        XCTAssertEqual(document.date, "2026-08-20")
        XCTAssertEqual(document.tags, ["meeting", "transcript", "product"])
        XCTAssertEqual(
            document.summary,
            "The team reviewed the desktop transcript browser.\n"
                + "The local build is ready for validation.")
        XCTAssertEqual(document.decisions, [
            "Keep transcription local by default.",
            "Replace promotional mockups with real screenshots.",
        ])
        XCTAssertEqual(document.turns, [
            TranscriptTurn(
                timestamp: "00:00:03",
                speaker: "Me",
                text: "Let's review the release plan."),
            TranscriptTurn(
                timestamp: "00:00:07",
                speaker: "Them",
                text: "The local build is green."),
        ])
        XCTAssertEqual(document.sourceApp, "zoom")
        XCTAssertEqual(document.duration, "00:24:18")
        XCTAssertNil(document.unstructuredTranscript)
    }

    func testTitlesReadAsNames() {
        for (filename, title) in [
            ("2026-08-20-ai-release-plan", "AI release plan"),
            ("2026-08-20-planificación-q3", "Planificación Q3"),
            ("2026-08-20-manual-2", "Manual 2"),
            ("notes", "Notes"),
            ("2026-08-20-", "2026-08-20-"),
        ] {
            XCTAssertEqual(TranscriptDocument.title(from: filename), title)
        }
    }

    func testDurationsAndTimestamps() {
        XCTAssertEqual(TranscriptDocument.shortDuration("00:00:09"), "9 s")
        XCTAssertEqual(TranscriptDocument.shortDuration("00:28:59"), "29 min")
        XCTAssertEqual(TranscriptDocument.shortDuration("00:59:40"), "1 h 0 min")
        XCTAssertEqual(TranscriptDocument.shortDuration("01:04:30"), "1 h 5 min")
        XCTAssertNil(TranscriptDocument.shortDuration("soon"))
        XCTAssertEqual(TranscriptDocument.seconds(from: "01:02:03"), 3_723)
        XCTAssertNil(TranscriptDocument.seconds(from: "02:03"))
    }

    func testTranscriptTextIsTheStoredTranscriptOnly() {
        let turns = "[00:00:03] **Me:** Let's review ## Transcript names.\n\n[00:00:07] **Them:** Green."
        let document = TranscriptDocument.parse(
            "---\ndate: 2026-08-20\n---\n\n## Summary\n\nPlan.\n\n## Transcript\n\n\(turns)\n\n"
                + "<!-- meetscribe: app=zoom, duration=00:00:09 -->\n",
            filename: "a")
        XCTAssertEqual(document.transcriptText, turns)
        XCTAssertEqual(
            TranscriptDocument.parse("## Transcript\nLegacy text.", filename: "a").transcriptText,
            "Legacy text.")
        XCTAssertEqual(
            TranscriptDocument.parse(
                "##  transcript\n\(turns)\n\n## My notes\nPrivate.", filename: "a").transcriptText,
            turns)
        XCTAssertNil(TranscriptDocument.parse("## Summary\nOnly.", filename: "a").transcriptText)
        XCTAssertNil(TranscriptDocument.parse("## Transcript\n\n", filename: "a").transcriptText)
    }

    func testActionItemsAndShareText() {
        let document = TranscriptDocument.parse(
            """
            ## Summary
            Plan reviewed.

            ## Decisions
            - Ship on Thursday.

            ## Action items
            - Me: write the rollback steps
            • Dana: confirm the rota

            ## Transcript
            [00:00:03] **Me:** Welcome.
            """,
            filename: "2026-08-20-release-plan")

        XCTAssertEqual(
            document.actionItems,
            ["Me: write the rollback steps", "Dana: confirm the rota"])
        XCTAssertEqual(document.shareText, """
            Release plan

            Plan reviewed.

            Decisions
            - Ship on Thursday.

            Action items
            - Me: write the rollback steps
            - Dana: confirm the rota
            """)
        XCTAssertTrue(document.searchableText.contains("confirm the rota"))
        XCTAssertNil(TranscriptDocument.parse(
            "## Transcript\n[00:00:03] **Me:** Hi.", filename: "a").shareText)
    }

    func testSearchableTextIncludesTranscriptAndDecisions() {
        let document = TranscriptDocument.parse(
            """
            ## Decisions
            * Ship the recordings window.

            ## Transcript
            [00:00:02] **Them:** Search every local transcript.
            """,
            filename: "2026-08-20-release-planning")

        XCTAssertTrue(document.searchableText.contains("Ship the recordings window"))
        XCTAssertTrue(document.searchableText.contains("Search every local transcript"))
    }

    func testMissingOptionalSectionsProducesReadableDocument() {
        let document = TranscriptDocument.parse(
            "## Transcript\nA legacy transcript without timestamped turns.",
            filename: "manual")

        XCTAssertEqual(document.title, "Manual")
        XCTAssertNil(document.summary)
        XCTAssertTrue(document.decisions.isEmpty)
        XCTAssertTrue(document.turns.isEmpty)
        XCTAssertEqual(
            document.unstructuredTranscript,
            "A legacy transcript without timestamped turns.")
        XCTAssertTrue(document.searchableText.contains("legacy transcript"))
    }

    func testDuplicateMetadataKeysUseLastValueWithoutCrashing() {
        let document = TranscriptDocument.parse(
            """
            ## Transcript
            Legacy transcript.

            <!-- meetscribe: app=zoom, app=teams, duration=00:01:00 -->
            """,
            filename: "duplicate-metadata")

        XCTAssertEqual(document.sourceApp, "teams")
        XCTAssertEqual(document.duration, "00:01:00")
    }

    func testWrappedTranscriptLinesArePreservedOnPreviousTurn() {
        let document = TranscriptDocument.parse(
            """
            ## Transcript
            [00:00:02] **Them:** The first line wraps
            onto a second line with searchable details.
            [00:00:05] **Me:** A new turn starts here.
            """,
            filename: "wrapped")

        XCTAssertEqual(document.turns.count, 2)
        XCTAssertEqual(
            document.turns[0].text,
            "The first line wraps\nonto a second line with searchable details.")
        XCTAssertTrue(document.searchableText.contains("searchable details"))
    }
}
