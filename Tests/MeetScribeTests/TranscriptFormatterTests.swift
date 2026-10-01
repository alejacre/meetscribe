import XCTest
@testable import MeetScribe

final class TranscriptFormatterTests: XCTestCase {
    func seg(_ start: Double, _ end: Double, _ text: String) -> WhisperSegment {
        WhisperSegment(start: start, end: end, text: text)
    }

    func testInterleavesByTimestampAndLabels() {
        let mic = [seg(5, 8, "Hola, ¿me oís?")]
        let system = [seg(0, 4, "Hi everyone."), seg(9, 12, "Yes, loud and clear.")]
        let md = TranscriptFormatter.format(mic: mic, system: system,
                                            header: .init(date: "2026-07-13 15:30", app: "zoom",
                                                          duration: "00:12", model: "turbo"))
        let lines = md.split(separator: "\n").map(String.init)
        let themFirst = lines.firstIndex { $0.contains("**Them:** Hi everyone.") }!
        let me = lines.firstIndex { $0.contains("**Me:** Hola, ¿me oís?") }!
        let themLast = lines.firstIndex { $0.contains("**Them:** Yes, loud and clear.") }!
        XCTAssertLessThan(themFirst, me)
        XCTAssertLessThan(me, themLast)
    }

    func testTimestampFormat() {
        let md = TranscriptFormatter.format(mic: [seg(3661, 3663, "one hour in")], system: [],
                                            header: .init(date: "d", app: "a", duration: "x", model: "m"))
        XCTAssertTrue(md.contains("[01:01:01] **Me:** one hour in"))
    }

    func testConsecutiveSameSpeakerSegmentsMergeWithinPause() {
        let mic = [seg(0, 2, "First part."), seg(2.5, 4, "same thought."), seg(10, 11, "New thought.")]
        let md = TranscriptFormatter.format(mic: mic, system: [],
                                            header: .init(date: "d", app: "a", duration: "x", model: "m"))
        XCTAssertTrue(md.contains("**Me:** First part. same thought."))
        XCTAssertTrue(md.contains("[00:00:10] **Me:** New thought."))
    }

    func testHeader() {
        let md = TranscriptFormatter.format(mic: [], system: [],
                                            header: .init(date: "2026-07-13", app: "zoom",
                                                          duration: "45:02", model: "turbo"))
        // YAML frontmatter matching the vault's meeting-note convention.
        XCTAssertTrue(md.hasPrefix("---\ndate: 2026-07-13\n"))
        XCTAssertTrue(md.contains("tags: [meeting, transcript]"))
        XCTAssertTrue(md.contains("attendees: []"))
        XCTAssertTrue(md.contains("## Transcript"))
        // Recording provenance lives in the trailing meta comment, not the frontmatter.
        XCTAssertTrue(md.contains(
            "<!-- meetscribe: app=zoom, duration=45:02, model=turbo, cleaned=false, processor=none -->"))
    }

    func testEchoSuppressionDropsMicDuplicatesOfSystem() {
        // Speaker echo: the mic picks up what the speakers play. Same words, same time.
        let system = [seg(10, 14, "We let people do it themselves.")]
        let mic = [seg(10.3, 14.2, "We let people do it themselves"),  // echo → drop
                   seg(20, 23, "Hola, esto lo digo yo.")]              // real → keep
        let filtered = TranscriptFormatter.suppressEcho(mic: mic, system: system)
        XCTAssertEqual(filtered, [mic[1]])
    }

    func testEchoSuppressionKeepsPartialOverlapDifferentText() {
        // Simultaneous speech: time overlaps but words differ → keep both.
        let system = [seg(10, 14, "and the quarterly numbers look fine")]
        let mic = [seg(11, 13, "perdona, ¿puedes repetir eso?")]
        let filtered = TranscriptFormatter.suppressEcho(mic: mic, system: system)
        XCTAssertEqual(filtered, mic)
    }

    func testEchoSuppressionHandlesFragmentedEcho() {
        // Whisper often splits the echo differently: a mic fragment contained in a
        // longer system segment still counts as echo.
        let system = [seg(0, 8, "I think we all got involved with the task force because we wanted to be builders")]
        let mic = [seg(2.1, 5.0, "we all got involved with the task force")]
        let filtered = TranscriptFormatter.suppressEcho(mic: mic, system: system)
        XCTAssertEqual(filtered, [])
    }

    func testEchoSuppressionIgnoresPunctuationAndCase() {
        let system = [seg(0, 3, " Fair question. ")]
        let mic = [seg(0.2, 3.1, "fair question")]
        let filtered = TranscriptFormatter.suppressEcho(mic: mic, system: system)
        XCTAssertEqual(filtered, [])
    }

    func testEchoSuppressionHandlesSmallRecognitionDifferences() {
        let system = [seg(0, 5, "That's why we're saying we had to take two planes")]
        let mic = [seg(0.2, 4.8, "we had to take two planes, five")]
        let filtered = TranscriptFormatter.suppressEcho(mic: mic, system: system)
        XCTAssertEqual(filtered, [])
    }

    func testEchoSuppressionKeepsWeakLexicalOverlap() {
        let system = [seg(0, 5, "We need to review the quarterly business results")]
        let mic = [seg(0.2, 4.8, "Can we review this another day instead?")]
        let filtered = TranscriptFormatter.suppressEcho(mic: mic, system: system)
        XCTAssertEqual(filtered, mic)
    }

    func testEchoSuppressionHandlesEchoStraddlingTwoSystemSegments() {
        let system = [seg(57, 60, "Entonces, aquí te presentarán primero con este contexto."),
                      seg(60.3, 63.1, "Luego tendrás la oportunidad de hacer 5 preguntas.")]
        let mic = [seg(59, 61, "con este contexto, luego tendrás")]
        XCTAssertEqual(TranscriptFormatter.suppressEcho(mic: mic, system: system), [])
    }

    func testEchoSuppressionMatchesNumbersWrittenAsWords() {
        let system = [seg(236, 239, "más tirando a cinco o cuatro.")]
        let mic = [seg(237.1, 238.9, "Más tirando a 5 o 4.")]
        XCTAssertEqual(TranscriptFormatter.suppressEcho(mic: mic, system: system), [])
    }

    func testEchoSuppressionDropsMisheardEcho() {
        let system = [seg(452, 456, "Paula me ayuda y te pedirá disponibilidad."),
                      seg(456.5, 460, "Y ya lo siguiente es que te llegarán dos invites para estas dos entrevistas.")]
        let mic = [seg(454.2, 456.8, "y te pedirá pues disponibilidad"),
                   seg(458.7, 460.1, "dos impides para estas dos entrevistas")]
        XCTAssertEqual(TranscriptFormatter.suppressEcho(mic: mic, system: system), [])
    }

    func testEchoSuppressionKeepsOwnSentenceDuringShortInterjection() {
        let system = [seg(489.2, 489.6, "¿Qué?")]
        let mic = [seg(487.4, 492.3, "vale genial porque sí que para la primera que has descrito lo podría hacer mañana")]
        XCTAssertEqual(TranscriptFormatter.suppressEcho(mic: mic, system: system), mic)
    }

    func testEchoSuppressionMatchesWholeWordsOnly() {
        let system = [seg(10, 12, "así")]
        let mic = [seg(10.2, 11, "sí")]
        XCTAssertEqual(TranscriptFormatter.suppressEcho(mic: mic, system: system), mic)
    }

    func testMarkProcessedPatchesHeaderLine() {
        let md = TranscriptFormatter.format(mic: [], system: [],
                                            header: .init(date: "d", app: "a", duration: "x", model: "m"))
        let patched = TranscriptFormatter.markProcessed(md, by: "kiro-cli")
        XCTAssertTrue(patched.contains("cleaned=true, processor=kiro-cli -->"))
        XCTAssertFalse(patched.contains("cleaned=false"))
    }

    func testExtractSummary() {
        let md = """
        ---
        date: 2026-07-13
        tags: [meeting, transcript]
        ---

        ## Summary
        We discussed the Q3 budget.
        Decision: ship in August.

        ## Transcript
        [00:00:01] **Me:** hi
        """
        XCTAssertEqual(TranscriptFormatter.extractSummary(md),
                       "We discussed the Q3 budget.\nDecision: ship in August.")
    }

    func testExtractSummaryMissingReturnsNil() {
        XCTAssertNil(TranscriptFormatter.extractSummary("---\ndate: d\n---\n\n## Transcript\nno summary here"))
    }

    func testDropsRepeatedFillerLoop() {
        // The observed bug: mic track collapsed to "Yes." repeated for the whole meeting.
        let mic = (0..<10).map { seg(Double($0 * 2), Double($0 * 2 + 1), "Yes.") }
            + [seg(30, 33, "is there anything we can do")]
        let filtered = TranscriptFormatter.dropHallucinations(mic)
        XCTAssertEqual(filtered.filter { $0.text == "Yes." }.count, 1)
        XCTAssertTrue(filtered.contains(seg(30, 33, "is there anything we can do")))
    }

    func testDropsFillerOnLongSilentSegment() {
        // "Thank you." stretched over a dead 30s block is a silence hallucination.
        let mic = [seg(0, 30, "Thank you."), seg(31, 33, "okay sounds good to me")]
        let filtered = TranscriptFormatter.dropHallucinations(mic)
        XCTAssertEqual(filtered, [seg(31, 33, "okay sounds good to me")])
    }

    func testDropsTranslatedVideoFillerOnLongSilentSegment() {
        let mic = [
            seg(0, 30, "Gracias por ver el video."),
            seg(31, 33, "Necesito revisar los datos."),
        ]

        XCTAssertEqual(
            TranscriptFormatter.dropHallucinations(mic),
            [mic[1]])
    }

    func testDropsRepeatedMicHallucinationsOverRemoteSpeech() {
        let mic = (0..<6).map { index in
            seg(Double(index * 10), Double(index * 10 + 1), "Thank you.")
        } + [seg(70, 72, "I can take that action.")]
        let system = (0..<6).map { index in
            seg(Double(index * 10), Double(index * 10 + 4), "Remote speaker continues.")
        }

        let filtered = TranscriptFormatter.dropHallucinations(
            mic,
            overlapping: system)

        XCTAssertEqual(filtered, [seg(70, 72, "I can take that action.")])
    }

    func testKeepsOneRepeatedPhraseWithoutRemoteSpeechOverlap() {
        let mic = (0..<6).map { index in
            seg(Double(index * 10), Double(index * 10 + 1), "Thank you.")
        }

        XCTAssertEqual(
            TranscriptFormatter.dropHallucinations(mic),
            [mic[0]])
    }

    func testDropsSingleSegmentRepeatedTokenLoop() {
        let loop = seg(
            0,
            3,
            "no no no no no no no no no no no no no no")
        let real = seg(5, 7, "No, that result is not correct.")

        XCTAssertEqual(
            TranscriptFormatter.dropHallucinations([loop, real]),
            [real])
    }

    func testKeepsShortRealFiller() {
        // A genuine quick "Yes." over 1s is real speech, not a hallucination.
        let mic = [seg(0, 1, "Yes."), seg(5, 8, "let us proceed then")]
        let filtered = TranscriptFormatter.dropHallucinations(mic)
        XCTAssertEqual(filtered, mic)
    }

    func testEmptySegmentsSkipped() {
        let mic = [seg(0, 1, "   "), seg(2, 3, "real")]
        let md = TranscriptFormatter.format(mic: mic, system: [],
                                            header: .init(date: "d", app: "a", duration: "x", model: "m"))
        XCTAssertFalse(md.contains("[00:00:00]"))
        XCTAssertTrue(md.contains("**Me:** real"))
    }
}
