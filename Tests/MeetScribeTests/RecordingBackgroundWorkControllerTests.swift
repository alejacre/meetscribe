import XCTest
@testable import MeetScribe

@MainActor
final class RecordingBackgroundWorkControllerTests: XCTestCase {
    func testDuplicateTranscriptionIsCoalescedAndCompletionRefreshes() async throws {
        let root = try temporaryDirectory("background-coalesce")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try populatedSession(root: root)
        let blocker = BlockingTranscription(result: RecordingTranscriptionResult(
            finalSession: session,
            processingWarning: nil,
            processorID: nil))
        let state = AppState()
        let notifier = Notifier()
        notifier.isEnabled = false
        let controller = RecordingBackgroundWorkController(
            state: state,
            notifier: notifier,
            transcriptionRunner: blocker.runner,
            publicationRunner: .init { _, _ in [] })
        var refreshCount = 0
        controller.onRecordingsChanged = { refreshCount += 1 }
        let configuration = RecordingTranscriptionConfiguration(
            mlxWhisperPath: "/unused",
            whisperModel: "test/model",
            agentConfiguration: .disabled)

        controller.transcribe(
            session: session,
            configuration: configuration,
            destinationConfiguration: DestinationConfiguration())
        controller.transcribe(
            session: session,
            configuration: configuration,
            destinationConfiguration: DestinationConfiguration())

        try await waitUntil { blocker.callCount == 1 }
        XCTAssertEqual(state.transcribingCount, 1)
        XCTAssertTrue(controller.isWorking(on: session.assetDir))
        blocker.release()
        try await waitUntil { state.transcribingCount == 0 }
        XCTAssertEqual(refreshCount, 1)
        XCTAssertFalse(controller.isWorking(on: session.assetDir))
    }

    func testTranscriptionFailureReportsManifestPersistenceFailure() async throws {
        let root = try temporaryDirectory("background-manifest-failure")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try populatedSession(root: root)
        try Data("not json".utf8).write(
            to: session.manifestURL,
            options: .atomic)
        let state = AppState()
        let notifier = Notifier()
        notifier.isEnabled = false
        let controller = RecordingBackgroundWorkController(
            state: state,
            notifier: notifier,
            transcriptionRunner: .init { _, _ in throw TestError.transcription },
            publicationRunner: .init { _, _ in [] })

        controller.transcribe(
            session: session,
            configuration: .init(
                mlxWhisperPath: "/unused",
                whisperModel: "test/model",
                agentConfiguration: .disabled),
            destinationConfiguration: DestinationConfiguration())

        try await waitUntil { state.transcribingCount == 0 }
        XCTAssertTrue(state.lastError?.contains("transcription failed") == true)
        XCTAssertTrue(
            state.lastError?.contains(
                "Recovery state could not be saved") == true)
    }

    func testTranscriptionFailurePersistsReasonInManifest() async throws {
        let root = try temporaryDirectory("background-failure-reason")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try populatedSession(root: root)
        let state = AppState()
        let notifier = Notifier()
        notifier.isEnabled = false
        let controller = RecordingBackgroundWorkController(
            state: state,
            notifier: notifier,
            transcriptionRunner: .init { _, _ in throw TestError.transcription },
            publicationRunner: .init { _, _ in [] })

        controller.transcribe(
            session: session,
            configuration: .init(
                mlxWhisperPath: "/unused",
                whisperModel: "test/model",
                agentConfiguration: .disabled),
            destinationConfiguration: DestinationConfiguration())

        try await waitUntil { state.transcribingCount == 0 }
        let manifest = try RecordingManifestStore.load(from: session.manifestURL)
        XCTAssertEqual(manifest.lifecycle, .failed)
        XCTAssertEqual(manifest.failure?.stage, .transcription)
        XCTAssertEqual(manifest.failure?.message, "transcription failed")
        XCTAssertNotNil(manifest.failure?.occurredAt)
    }

    func testSuccessfulTranscriptionStartsConfiguredPublication() async throws {
        let root = try temporaryDirectory("background-publication")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try populatedSession(root: root)
        let publication = LockedCounter()
        let state = AppState()
        let notifier = Notifier()
        notifier.isEnabled = false
        let controller = RecordingBackgroundWorkController(
            state: state,
            notifier: notifier,
            transcriptionRunner: .init { _, _ in
                RecordingTranscriptionResult(
                    finalSession: session,
                    processingWarning: nil,
                    processorID: "test-agent")
            },
            publicationRunner: .init { _, _ in
                publication.increment()
                return [PublicationResult(
                    destinationID: "test",
                    errorDescription: nil)]
            })
        var destinations = DestinationConfiguration()
        destinations.sftp.enabled = true

        controller.transcribe(
            session: session,
            configuration: .init(
                mlxWhisperPath: "/unused",
                whisperModel: "test/model",
                agentConfiguration: .disabled),
            destinationConfiguration: destinations)

        try await waitUntil {
            state.transcribingCount == 0
                && state.publishingCount == 0
                && publication.value == 1
        }
        XCTAssertNil(state.lastError)
    }

    func testSuccessfulProcessingRetryRefreshesAndPublishes() async throws {
        let root = try temporaryDirectory("background-processing-success")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try populatedSession(root: root)
        let publication = LockedCounter()
        let state = AppState()
        let notifier = Notifier()
        notifier.isEnabled = false
        let controller = RecordingBackgroundWorkController(
            state: state,
            notifier: notifier,
            transcriptionRunner: .init { _, _ in throw TestError.transcription },
            processingRunner: .init { _, _ in
                RecordingTranscriptionResult(
                    finalSession: session,
                    processingWarning: nil,
                    processorID: "test-agent")
            },
            publicationRunner: .init { _, _ in
                publication.increment()
                return [PublicationResult(
                    destinationID: "archive",
                    errorDescription: nil)]
            })
        var refreshCount = 0
        controller.onRecordingsChanged = { refreshCount += 1 }
        var destinations = DestinationConfiguration()
        destinations.sftp.enabled = true
        state.lastError = "Zoom was not recorded"

        controller.processTranscript(
            session: session,
            configuration: .init(
                mlxWhisperPath: "/unused",
                whisperModel: "test/model",
                agentConfiguration: .disabled),
            destinationConfiguration: destinations)

        try await waitUntil {
            state.transcribingCount == 0
                && state.publishingCount == 0
                && publication.value == 1
        }
        XCTAssertEqual(state.lastError, "Zoom was not recorded", "another failure is still true")
        XCTAssertEqual(refreshCount, 2)
    }

    func testProcessingRetryWarningPreservesTranscriptAndRefreshes() async throws {
        let root = try temporaryDirectory("background-processing-warning")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try populatedSession(root: root)
        let state = AppState()
        let notifier = Notifier()
        notifier.isEnabled = false
        let controller = RecordingBackgroundWorkController(
            state: state,
            notifier: notifier,
            transcriptionRunner: .init { _, _ in throw TestError.transcription },
            processingRunner: .init { _, _ in
                RecordingTranscriptionResult(
                    finalSession: session,
                    processingWarning: "timestamps changed",
                    processorID: nil)
            },
            publicationRunner: .init { _, _ in [] })
        var refreshCount = 0
        controller.onRecordingsChanged = { refreshCount += 1 }

        controller.processTranscript(
            session: session,
            configuration: .init(
                mlxWhisperPath: "/unused",
                whisperModel: "test/model",
                agentConfiguration: .disabled),
            destinationConfiguration: DestinationConfiguration())

        try await waitUntil { state.transcribingCount == 0 }
        XCTAssertEqual(state.lastError, "timestamps changed")
        XCTAssertEqual(refreshCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: session.noteURL.path))
    }

    func testSuccessfulRetryClearsItsOwnEarlierWarning() async throws {
        let root = try temporaryDirectory("background-processing-clears")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try populatedSession(root: root)
        let state = AppState()
        let notifier = Notifier()
        notifier.isEnabled = false
        let runs = LockedCounter()
        let publication = LockedCounter()
        let controller = RecordingBackgroundWorkController(
            state: state,
            notifier: notifier,
            transcriptionRunner: .init { _, _ in throw TestError.transcription },
            processingRunner: .init { _, _ in
                runs.increment()
                return RecordingTranscriptionResult(
                    finalSession: session,
                    processingWarning: runs.value == 1 ? "timestamps changed" : nil,
                    processorID: runs.value == 1 ? nil : "test-agent")
            },
            publicationRunner: .init { _, _ in
                publication.increment()
                return [PublicationResult(destinationID: "archive", errorDescription: nil)]
            })
        var destinations = DestinationConfiguration()
        destinations.sftp.enabled = true
        func retry() async throws {
            controller.processTranscript(
                session: session,
                configuration: .init(
                    mlxWhisperPath: "/unused",
                    whisperModel: "test/model",
                    agentConfiguration: .disabled),
                destinationConfiguration: destinations)
            try await waitUntil { state.transcribingCount == 0 && state.publishingCount == 0 }
        }

        try await retry()
        XCTAssertEqual(state.lastError, "timestamps changed")
        XCTAssertEqual(publication.value, 1, "a note never exported is exported without the agent")
        try await retry()
        XCTAssertNil(state.lastError)
    }

    func testProcessingRetryExecutionFailureIsActionable() async throws {
        let root = try temporaryDirectory("background-processing-failure")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try populatedSession(root: root)
        let state = AppState()
        let notifier = Notifier()
        notifier.isEnabled = false
        let controller = RecordingBackgroundWorkController(
            state: state,
            notifier: notifier,
            transcriptionRunner: .init { _, _ in throw TestError.transcription },
            processingRunner: .init { _, _ in throw TestError.processing },
            publicationRunner: .init { _, _ in [] })

        controller.processTranscript(
            session: session,
            configuration: .init(
                mlxWhisperPath: "/unused",
                whisperModel: "test/model",
                agentConfiguration: .disabled),
            destinationConfiguration: DestinationConfiguration())

        try await waitUntil { state.transcribingCount == 0 }
        XCTAssertEqual(
            state.lastError,
            "Transcript processing failed: processing failed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: session.noteURL.path))
    }

    func testPublicationFailureSetsWarningAndClearErrorRemovesIt() async throws {
        let root = try temporaryDirectory("background-publication-failure")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try populatedSession(root: root)
        let state = AppState()
        let notifier = Notifier()
        notifier.isEnabled = false
        let controller = RecordingBackgroundWorkController(
            state: state,
            notifier: notifier,
            transcriptionRunner: .init { _, _ in
                throw TestError.transcription
            },
            publicationRunner: .init { _, _ in
                [PublicationResult(
                    destinationID: "archive",
                    errorDescription: "offline")]
            })
        var destinations = DestinationConfiguration()
        destinations.sftp.enabled = true

        controller.publish(session: session, configuration: destinations)

        try await waitUntil { state.publishingCount == 0 }
        XCTAssertEqual(
            state.lastError,
            "Publishing failed: archive: offline")
        controller.clearError()
        XCTAssertNil(state.lastError)
    }

    func testSuccessfulPublicationRetryClearsMatchingFailure() async throws {
        let root = try temporaryDirectory("background-publication-retry")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try populatedSession(root: root)
        let attempts = LockedCounter()
        let state = AppState()
        let notifier = Notifier()
        notifier.isEnabled = false
        let controller = RecordingBackgroundWorkController(
            state: state,
            notifier: notifier,
            transcriptionRunner: .init { _, _ in
                throw TestError.transcription
            },
            publicationRunner: .init { _, _ in
                attempts.increment()
                return [PublicationResult(
                    destinationID: "archive",
                    errorDescription: attempts.value == 1 ? "offline" : nil)]
            })
        var destinations = DestinationConfiguration()
        destinations.sftp.enabled = true

        controller.publish(session: session, configuration: destinations)
        try await waitUntil { state.publishingCount == 0 && attempts.value == 1 }
        XCTAssertNotNil(state.lastError)

        controller.publish(session: session, configuration: destinations)
        try await waitUntil { state.publishingCount == 0 && attempts.value == 2 }
        XCTAssertNil(state.lastError)
    }

    func testTranscriptionsRunOneAtATime() async throws {
        let root = try temporaryDirectory("background-serial")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try populatedSession(root: root)
        let second = try populatedSession(root: root)
        let blocker = BlockingTranscription(result: RecordingTranscriptionResult(
            finalSession: first,
            processingWarning: nil,
            processorID: nil))
        let state = AppState()
        let notifier = Notifier()
        notifier.isEnabled = false
        let controller = RecordingBackgroundWorkController(
            state: state,
            notifier: notifier,
            transcriptionRunner: blocker.runner,
            publicationRunner: .init { _, _ in [] })
        let configuration = RecordingTranscriptionConfiguration(
            mlxWhisperPath: "/unused",
            whisperModel: "test/model",
            agentConfiguration: .disabled)

        for session in [first, second] {
            controller.transcribe(
                session: session,
                configuration: configuration,
                destinationConfiguration: DestinationConfiguration())
        }

        try await waitUntil { blocker.callCount == 1 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(blocker.callCount, 1, "a second Whisper run started concurrently")
        XCTAssertEqual(state.transcribingCount, 2)
        blocker.release()
        try await waitUntil { blocker.callCount == 2 }
        blocker.release()
        try await waitUntil { state.transcribingCount == 0 }
    }

    private func populatedSession(root: URL) throws -> RecordingSession {
        let session = RecordingSession(
            root: root,
            start: Date(),
            appName: "zoom")
        try session.createFolder()
        try Data("# Transcript\n".utf8).write(to: session.noteURL)
        return session
    }

    private func temporaryDirectory(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "meetscribe-\(label)-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true)
        return url
    }

    private func waitUntil(
        timeout: TimeInterval = 2,
        _ condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "condition was not met before timeout")
    }

    private enum TestError: Error, LocalizedError {
        case transcription
        case processing

        var errorDescription: String? {
            switch self {
            case .transcription:
                "transcription failed"
            case .processing:
                "processing failed"
            }
        }
    }

    private final class BlockingTranscription: @unchecked Sendable {
        private let lock = NSLock()
        private let semaphore = DispatchSemaphore(value: 0)
        private let result: RecordingTranscriptionResult
        private var calls = 0

        init(result: RecordingTranscriptionResult) {
            self.result = result
        }

        var runner: RecordingTranscriptionRunner {
            RecordingTranscriptionRunner { [self] _, _ in
                lock.withLock { calls += 1 }
                semaphore.wait()
                return result
            }
        }

        var callCount: Int {
            lock.withLock { calls }
        }

        func release() {
            semaphore.signal()
        }
    }

    private final class LockedCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        func increment() {
            lock.withLock { count += 1 }
        }

        var value: Int {
            lock.withLock { count }
        }
    }
}
