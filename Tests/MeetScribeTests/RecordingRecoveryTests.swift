import AVFoundation
import XCTest
@testable import MeetScribe

final class RecordingRecoveryTests: XCTestCase {
    func testInterruptedRecordingWithCaptureAudioIsFinalizedAndQueued() throws {
        let root = try temporaryDirectory("recovery-capture")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try interruptedSession(root: root, lifecycle: .recording)
        let writer = CaptureTrackWriter(url: session.systemCaptureURL)
        try writer.append(try audibleBuffer(), presentationTime: 0, arrivalOffset: 0)
        // Simulated crash: the writer is never closed before recovery runs.

        let outcome = try RecordingRecovery.recover(root: root, excluding: [])

        XCTAssertEqual(outcome.queued, [session.noteURL])
        XCTAssertEqual(outcome.failed, [])
        let manifest = try RecordingManifestStore.load(from: session.manifestURL)
        XCTAssertEqual(manifest.lifecycle, .recorded)
        XCTAssertNotNil(manifest.endedAt)
        XCTAssertNil(manifest.failure)
        XCTAssertTrue(CaptureTrackWriter.isReadableAudio(session.systemURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.systemCaptureURL.path))
        writer.close()
    }

    func testInterruptedRecordingWithoutReadableAudioIsMarkedFailedWithReason() throws {
        let root = try temporaryDirectory("recovery-unreadable")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try interruptedSession(root: root, lifecycle: .recording)
        // An AAC file whose writer never closed has no readable container.
        try Data("truncated aac".utf8).write(to: session.micURL)

        let outcome = try RecordingRecovery.recover(root: root, excluding: [])

        XCTAssertEqual(outcome.queued, [])
        XCTAssertEqual(outcome.failed, [session.noteURL])
        let manifest = try RecordingManifestStore.load(from: session.manifestURL)
        XCTAssertEqual(manifest.lifecycle, .failed)
        XCTAssertEqual(manifest.failure?.stage, .capture)
        XCTAssertTrue(manifest.failure?.message.contains("interrupted") == true)
        XCTAssertNotNil(manifest.endedAt)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: session.micURL.path),
            "Recovery must never delete audio, even when it cannot read it")
    }

    func testInterruptedTranscriptionAndRecordedStatesAreRequeued() throws {
        let root = try temporaryDirectory("recovery-transcribing")
        defer { try? FileManager.default.removeItem(at: root) }
        let transcribing = try interruptedSession(
            root: root,
            lifecycle: .transcribing,
            appName: "zoom")
        try writeM4A(to: transcribing.micURL)
        let recorded = try interruptedSession(
            root: root,
            lifecycle: .recorded,
            appName: "teams")
        try writeM4A(to: recorded.systemURL)

        let outcome = try RecordingRecovery.recover(root: root, excluding: [])

        XCTAssertEqual(
            Set(outcome.queued),
            [transcribing.noteURL, recorded.noteURL])
        XCTAssertEqual(
            try RecordingManifestStore.load(from: transcribing.manifestURL).lifecycle,
            .recorded)
    }

    func testRecoverySkipsSettledAndActiveRecordings() throws {
        let root = try temporaryDirectory("recovery-skip")
        defer { try? FileManager.default.removeItem(at: root) }
        let ready = try interruptedSession(root: root, lifecycle: .ready, appName: "zoom")
        let failed = try interruptedSession(root: root, lifecycle: .failed, appName: "slack")
        let active = try interruptedSession(root: root, lifecycle: .recording, appName: "teams")
        let finished = try interruptedSession(root: root, lifecycle: .recorded, appName: "meet")
        try Data("# Transcript\n".utf8).write(to: finished.noteURL)

        let outcome = try RecordingRecovery.recover(
            root: root,
            excluding: [active.assetDir.standardizedFileURL.path])

        XCTAssertEqual(outcome, RecordingRecovery.Outcome())
        XCTAssertEqual(try RecordingManifestStore.load(from: ready.manifestURL).lifecycle, .ready)
        XCTAssertEqual(try RecordingManifestStore.load(from: failed.manifestURL).lifecycle, .failed)
        XCTAssertEqual(
            try RecordingManifestStore.load(from: active.manifestURL).lifecycle,
            .recording)
    }

    func testOneRecordingThatCannotBeUpdatedDoesNotStopTheOthers() throws {
        let root = try temporaryDirectory("recovery-isolated-failure")
        defer { try? FileManager.default.removeItem(at: root) }
        let broken = try interruptedSession(root: root, lifecycle: .recorded, appName: "zoom")
        let healthy = try interruptedSession(root: root, lifecycle: .recorded, appName: "teams")
        for session in [broken, healthy] { try writeM4A(to: session.micURL) }
        let files = FileManager.default
        try files.setAttributes([.immutable: true], ofItemAtPath: broken.assetDir.path)
        defer { try? files.setAttributes([.immutable: false], ofItemAtPath: broken.assetDir.path) }

        let outcome = try RecordingRecovery.recover(root: root, excluding: [])

        XCTAssertEqual(outcome.queued.map(\.lastPathComponent), [healthy.noteURL.lastPathComponent])
        XCTAssertEqual(outcome.failed.map(\.lastPathComponent), [broken.noteURL.lastPathComponent])
    }

    func testRunInterruptedDuringTheAgentKeepsItsTranscriptAndLetsTheAgentRetry() throws {
        let root = try temporaryDirectory("recovery-agent")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try interruptedSession(root: root, lifecycle: .transcribing)
        try writeM4A(to: session.micURL)
        let note = TranscriptFormatter.format(
            mic: [WhisperSegment(start: 0, end: 1, text: "Hello")],
            system: [],
            header: .init(date: "2026-12-01", app: "zoom", duration: "00:00:01", model: "test/model"))
        try note.write(to: session.noteURL, atomically: true, encoding: .utf8)

        let outcome = try RecordingRecovery.recover(root: root, excluding: [], processorID: "kiro-cli")

        XCTAssertEqual(outcome.queued, [])
        XCTAssertEqual(outcome.completed.count, 1)
        XCTAssertEqual(try String(contentsOf: session.noteURL, encoding: .utf8), note)
        let records = try RecordingLibrary.recordings(root: root, limit: nil)
        XCTAssertEqual(RecordingLibrary.automaticProcessingRetries(records).count, 1)
    }

    func testRecoveredTranscriptIsNotQueuedForAnAgentThatIsDisabled() throws {
        let root = try temporaryDirectory("recovery-no-agent")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try interruptedSession(root: root, lifecycle: .transcribing)
        try Data("## Transcript\n".utf8).write(to: session.noteURL)

        XCTAssertEqual(try RecordingRecovery.recover(root: root, excluding: []).completed.count, 1)

        let records = try RecordingLibrary.recordings(root: root, limit: nil)
        XCTAssertEqual(records.first?.manifest?.lifecycle, .ready)
        XCTAssertEqual(RecordingLibrary.automaticProcessingRetries(records), [])
    }

    private func interruptedSession(
        root: URL,
        lifecycle: RecordingLifecycle,
        appName: String = "zoom"
    ) throws -> RecordingSession {
        let session = RecordingSession(
            root: root,
            start: Date(timeIntervalSince1970: 1_790_000_000),
            appName: appName)
        try session.createFolder()
        try RecordingManifestStore.update(at: session.manifestURL) { manifest in
            manifest.lifecycle = lifecycle
        }
        return session
    }

    private func audibleBuffer() throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(
            AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24_000))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.floatChannelData?.pointee)
        for index in 0..<Int(buffer.frameLength) {
            samples[index] = sin(Float(index) * 0.05) * 0.2
        }
        return buffer
    }

    private func writeM4A(to url: URL) throws {
        let buffer = try audibleBuffer()
        let file = try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1,
            ],
            commonFormat: buffer.format.commonFormat,
            interleaved: buffer.format.isInterleaved)
        try file.write(from: buffer)
    }

    private func temporaryDirectory(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("meetscribe-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
