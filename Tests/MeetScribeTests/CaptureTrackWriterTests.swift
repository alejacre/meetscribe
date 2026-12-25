import AVFoundation
import XCTest
@testable import MeetScribe

final class CaptureTrackWriterTests: XCTestCase {
    private let sampleRate = 48_000.0

    func testUnclosedCaptureFileStaysReadableAfterSimulatedCrash() throws {
        let root = try temporaryDirectory("capture-crash")
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = CaptureTrackWriter(url: root.appendingPathComponent("mic.caf"))
        for index in 0..<20 {
            try writer.append(
                try buffer(seconds: 0.1),
                presentationTime: Double(index) * 0.1,
                arrivalOffset: Double(index) * 0.1)
        }

        // Copy the file while the writer still holds it open: this is what a
        // crash, force quit, or power loss leaves on disk.
        let crashed = root.appendingPathComponent("crashed.caf")
        try FileManager.default.copyItem(at: writer.url, to: crashed)
        let file = try AVAudioFile(forReading: crashed)

        XCTAssertGreaterThan(Double(file.length), sampleRate * 1.5)
        writer.close()
    }

    func testTimestampGapIsPaddedWithSilence() throws {
        let root = try temporaryDirectory("capture-gap")
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = CaptureTrackWriter(url: root.appendingPathComponent("system.caf"))

        try writer.append(try buffer(seconds: 0.1), presentationTime: 100.0, arrivalOffset: 0)
        try writer.append(try buffer(seconds: 0.1), presentationTime: 100.5, arrivalOffset: 0.9)
        writer.close()

        let file = try AVAudioFile(forReading: writer.url)
        XCTAssertEqual(file.length, AVAudioFramePosition(sampleRate * 0.6))
    }

    func testLateStartingTrackIsAlignedToSharedRecordingStart() throws {
        let root = try temporaryDirectory("capture-align")
        defer { try? FileManager.default.removeItem(at: root) }
        let timeline = CaptureTimeline()
        let system = CaptureTrackWriter(url: root.appendingPathComponent("system.caf"))
        let mic = CaptureTrackWriter(url: root.appendingPathComponent("mic.caf"))

        // Clocks deliberately differ between tracks: alignment must come from
        // arrival on the shared timeline, gaps from each track's own clock.
        try system.append(
            try buffer(seconds: 0.1),
            presentationTime: 5_000,
            arrivalOffset: timeline.offset(at: 10.0))
        try mic.append(
            try buffer(seconds: 0.1),
            presentationTime: 7,
            arrivalOffset: timeline.offset(at: 10.25))
        try mic.append(
            try buffer(seconds: 0.1),
            presentationTime: 7.1,
            arrivalOffset: timeline.offset(at: 10.6))
        system.close()
        mic.close()

        XCTAssertEqual(
            try AVAudioFile(forReading: mic.url).length,
            AVAudioFramePosition(sampleRate * 0.45))
        XCTAssertEqual(
            try AVAudioFile(forReading: system.url).length,
            AVAudioFramePosition(sampleRate * 0.1))
    }

    func testPaddingIgnoresJitterOverlapAndImplausibleGaps() {
        XCTAssertEqual(
            CaptureTrackWriter.paddingFrames(
                timelinePosition: 1.01,
                framesWritten: 48_000,
                sampleRate: sampleRate),
            0)
        XCTAssertEqual(
            CaptureTrackWriter.paddingFrames(
                timelinePosition: 0.5,
                framesWritten: 48_000,
                sampleRate: sampleRate),
            0)
        XCTAssertEqual(
            CaptureTrackWriter.paddingFrames(
                timelinePosition: 2,
                framesWritten: 48_000,
                sampleRate: sampleRate),
            48_000)
        XCTAssertEqual(
            CaptureTrackWriter.paddingFrames(
                timelinePosition: 5 * 60 * 60,
                framesWritten: 0,
                sampleRate: sampleRate),
            0)
    }

    func testMissingTimestampAppendsWithoutPadding() throws {
        let root = try temporaryDirectory("capture-no-timestamp")
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = CaptureTrackWriter(url: root.appendingPathComponent("mic.caf"))

        try writer.append(try buffer(seconds: 0.1), presentationTime: nil, arrivalOffset: 3)
        try writer.append(try buffer(seconds: 0.1), presentationTime: .nan, arrivalOffset: 9)
        writer.close()

        XCTAssertEqual(
            try AVAudioFile(forReading: writer.url).length,
            AVAudioFramePosition(sampleRate * 0.2))
    }

    func testFinalizeConvertsCaptureToPrivateM4AAndRemovesCapture() throws {
        let root = try temporaryDirectory("capture-finalize")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = RecordingSession(root: root, start: Date(), appName: "zoom")
        try session.createFolder()
        let writer = CaptureTrackWriter(url: session.micCaptureURL)
        try writer.append(try buffer(seconds: 0.5), presentationTime: 0, arrivalOffset: 0)
        // Not closed: finalize must also handle a capture left by a crash.

        try session.finalizeCapturedTracks()

        let fm = FileManager.default
        XCTAssertFalse(fm.fileExists(atPath: session.micCaptureURL.path))
        XCTAssertFalse(fm.fileExists(atPath: session.systemURL.path))
        let converted = try AVAudioFile(forReading: session.micURL)
        XCTAssertGreaterThan(Double(converted.length), sampleRate * 0.4)
        let mode = try XCTUnwrap(
            fm.attributesOfItem(atPath: session.micURL.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(mode.intValue & 0o777, 0o600)
        XCTAssertTrue(CaptureTrackWriter.isReadableAudio(session.micURL))
        writer.close()
    }

    func testFinalizeKeepsCompletedM4AAndIsIdempotent() throws {
        let root = try temporaryDirectory("capture-finalize-existing")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = RecordingSession(root: root, start: Date(), appName: "zoom")
        try session.createFolder()
        try Data("completed".utf8).write(to: session.systemURL)
        try Data("leftover".utf8).write(to: session.systemCaptureURL)

        try session.finalizeCapturedTracks()
        try session.finalizeCapturedTracks()

        XCTAssertFalse(FileManager.default.fileExists(atPath: session.systemCaptureURL.path))
        XCTAssertEqual(try Data(contentsOf: session.systemURL), Data("completed".utf8))
    }

    func testFinalizeReportsUnreadableCaptureAndPreservesIt() throws {
        let root = try temporaryDirectory("capture-finalize-corrupt")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = RecordingSession(root: root, start: Date(), appName: "zoom")
        try session.createFolder()
        try Data("not audio".utf8).write(to: session.micCaptureURL)

        XCTAssertThrowsError(try session.finalizeCapturedTracks())

        XCTAssertTrue(FileManager.default.fileExists(atPath: session.micCaptureURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.micURL.path))
        XCTAssertFalse(CaptureTrackWriter.isReadableAudio(session.micCaptureURL))
    }

    func testBuffersFromAnotherMicrophoneKeepTheirSpeed() throws {
        let root = try temporaryDirectory("track-format")
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = CaptureTrackWriter(url: root.appendingPathComponent("mic.caf"))
        try writer.append(try buffer(seconds: 1), presentationTime: 0, arrivalOffset: 0)
        let headset = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 2))
        for index in 0..<10 {
            let chunk = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: headset, frameCapacity: 1_600))
            chunk.frameLength = 1_600
            try writer.append(chunk, presentationTime: 1 + Double(index) / 10, arrivalOffset: 1)
        }
        writer.close()

        let file = try AVAudioFile(forReading: root.appendingPathComponent("mic.caf"))
        XCTAssertEqual(file.processingFormat.sampleRate, 48_000)
        XCTAssertEqual(Double(file.length) / 48_000, 2, accuracy: 0.06)
    }

    private func buffer(seconds: Double) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(
            AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
        let buffer = try XCTUnwrap(
            AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(sampleRate * seconds)))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.floatChannelData?.pointee)
        for index in 0..<Int(buffer.frameLength) {
            samples[index] = sin(Float(index) * 0.05) * 0.2
        }
        return buffer
    }

    private func temporaryDirectory(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("meetscribe-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
