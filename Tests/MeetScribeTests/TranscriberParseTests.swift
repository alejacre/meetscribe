import XCTest
@testable import MeetScribe

final class TranscriberParseTests: XCTestCase {
    func testParsesWhisperJSON() throws {
        let json = """
        {"text": " Hola. Adiós.", "language": "es",
         "segments": [
           {"id": 0, "start": 0.0, "end": 1.5, "text": " Hola.", "tokens": [1], "temperature": 0.0},
           {"id": 1, "start": 2.0, "end": 3.0, "text": " Adiós.", "tokens": [2], "temperature": 0.0}
         ]}
        """.data(using: .utf8)!
        let transcript = try Transcriber.parseTranscript(json)
        let segs = transcript.segments
        XCTAssertEqual(segs, [WhisperSegment(start: 0.0, end: 1.5, text: " Hola."),
                              WhisperSegment(start: 2.0, end: 3.0, text: " Adiós.")])
        XCTAssertEqual(transcript.language, "es")
    }

    func testParsesPythonStyleNonFiniteNumbers() throws {
        // Python's json module writes bare NaN/Infinity, which strict JSON parsers reject.
        let json = """
        {"language": "fr",
         "segments": [
           {"start": 0.0, "end": 1.0, "text": " NaN, Infinity and -Infinity stay in text",
            "avg_logprob": NaN, "compression_ratio": Infinity, "no_speech_prob": -Infinity},
           {"start": 2.0, "end": 3.0, "text": " quoted \\"NaN\\" too", "avg_logprob": -0.4}
         ]}
        """.data(using: .utf8)!

        let transcript = try Transcriber.parseTranscript(json)

        XCTAssertEqual(transcript.language, "fr")
        XCTAssertEqual(transcript.segments, [
            WhisperSegment(start: 0.0, end: 1.0, text: " NaN, Infinity and -Infinity stay in text"),
            WhisperSegment(start: 2.0, end: 3.0, text: " quoted \"NaN\" too"),
        ])
    }

    func testNormalizesSupportedLanguageNames() throws {
        let json = """
        {"language": "English",
         "segments": [{"start": 0.0, "end": 1.0, "text": " Hello."}]}
        """.data(using: .utf8)!

        XCTAssertEqual(try Transcriber.parseTranscript(json).language, "en")
    }
}
