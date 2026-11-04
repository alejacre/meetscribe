import XCTest
@testable import MeetScribe

final class AutomaticProcessingRetryTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meetscribe-autoretry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        root = nil
    }

    func testSelectsOnlyFailedAgentRunsUnderTheAttemptCap() throws {
        let failed = try record("failed", processing: processing(.failed, attempts: 1))
        let exhausted = try record(
            "exhausted",
            processing: processing(.failed, attempts: RecordingLibrary.maxAutomaticProcessingAttempts))
        let processed = try record("processed", processorID: "kiro-cli")
        let neverTried = try record("never-tried", processing: nil)
        let missingNote = try record("missing-note", processing: processing(.failed, attempts: 1), writeNote: false)
        let retranscriptionFailed = try record(
            "retranscription-failed",
            processing: processing(.failed, attempts: 1),
            lifecycle: .failed)

        let selected = RecordingLibrary.automaticProcessingRetries(
            [failed, exhausted, processed, neverTried, missingNote, retranscriptionFailed])

        XCTAssertEqual(selected, [failed.noteURL])
    }

    func testSkipsRecordingsThatAreStillBusy() throws {
        let failed = try record("busy", processing: processing(.failed, attempts: 1))

        let selected = RecordingLibrary.automaticProcessingRetries(
            [failed],
            excluding: [failed.assetDir.standardizedFileURL.path])

        XCTAssertTrue(selected.isEmpty)
    }

    private func processing(
        _ phase: TranscriptProcessingPhase,
        attempts: Int
    ) -> TranscriptProcessingMetadata {
        TranscriptProcessingMetadata(
            processorID: "kiro-cli",
            phase: phase,
            attempts: attempts,
            lastAttemptedAt: Date(),
            lastError: phase == .failed ? "exit 1: boom" : nil)
    }

    private func record(
        _ name: String,
        processorID: String? = nil,
        processing: TranscriptProcessingMetadata? = nil,
        writeNote: Bool = true,
        lifecycle: RecordingLifecycle = .ready
    ) throws -> RecordingRecord {
        let note = root.appendingPathComponent("2026-11-03-\(name).md")
        let assets = root.appendingPathComponent(".assets/2026-11-03-\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        if writeNote { try Data("note".utf8).write(to: note) }
        var manifest = RecordingManifest.initial(
            id: UUID(),
            startedAt: Date(),
            appName: nil,
            bundleID: nil,
            trigger: .manual)
        manifest.lifecycle = lifecycle
        manifest.transcript = TranscriptRunMetadata(
            completedAt: Date(),
            model: "test/model",
            processorID: processorID,
            processing: processing)
        return RecordingRecord(
            noteURL: note,
            assetDir: assets,
            modifiedAt: Date(),
            manifest: manifest)
    }
}
