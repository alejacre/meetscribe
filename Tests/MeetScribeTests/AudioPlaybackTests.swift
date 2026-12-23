import AVFoundation
import XCTest
@testable import MeetScribe

@MainActor
final class AudioPlaybackTests: XCTestCase {
    func testSeekLoadsAudioAndStaysInsideIt() throws {
        let playback = AudioPlayback()
        playback.seek(to: 3)
        XCTAssertEqual(playback.currentTime, 0)

        playback.select(try silentAudio(seconds: 4), recordingID: "a")
        XCTAssertEqual(playback.duration, 4, accuracy: 0.2)
        playback.seek(to: 2)
        XCTAssertEqual(playback.currentTime, 2, accuracy: 0.1)
        playback.seek(to: 60)
        XCTAssertLessThan(playback.currentTime, 4.2)
        playback.seek(to: -5)
        XCTAssertEqual(playback.currentTime, 0, accuracy: 0.01)

        playback.seek(to: 2)
        playback.select(try silentAudio(seconds: 4), recordingID: "a")
        XCTAssertEqual(playback.currentTime, 2, accuracy: 0.1, "a rename keeps the position")
        playback.select(try silentAudio(seconds: 1), recordingID: "b")
        XCTAssertEqual(playback.currentTime, 0)
        XCTAssertEqual(playback.duration, 1, accuracy: 0.2)
    }

    func testUnreadableAudioReportsAnError() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("meetscribe-playback-\(UUID().uuidString).m4a")
        try Data("not audio".utf8).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let playback = AudioPlayback()
        playback.select(url, recordingID: "a")
        playback.toggle()

        XCTAssertNotNil(playback.error)
        XCTAssertFalse(playback.isPlaying)
        playback.select(nil, recordingID: nil)
        XCTAssertNil(playback.error)
    }

    private func silentAudio(seconds: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("meetscribe-playback-\(UUID().uuidString).caf")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = AVAudioFrameCount(16_000 * seconds)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        try file.write(from: buffer)
        return url
    }
}
