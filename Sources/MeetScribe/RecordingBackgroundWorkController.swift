import Foundation

@MainActor
final class RecordingBackgroundWorkController {
    private let state: AppState
    private let notifier: Notifier
    private let transcriptionRunner: RecordingTranscriptionRunner
    private let processingRunner: RecordingTranscriptProcessingRunner
    private let publicationRunner: RecordingPublicationRunner
    private var activeTranscriptions: Set<String> = []
    private var activePublications: Set<String> = []
    private var lastTranscriptionFailure: (key: String, message: String)?
    private var lastPublicationFailure: (key: String, message: String)?
    private var processingWarnings: [String: String] = [:]
    /// Whisper and the transcript agent saturate the GPU and memory, so jobs
    /// run one at a time. The runners block (subprocesses, capacity backoff),
    /// so they run on GCD threads instead of the Swift cooperative pool.
    private let transcriptionQueue = DispatchQueue(
        label: "meetscribe.transcription",
        qos: .utility)
    private let publicationQueue = DispatchQueue(
        label: "meetscribe.publication",
        qos: .utility,
        attributes: .concurrent)

    var onRecordingsChanged: (() -> Void)?

    init(
        state: AppState,
        notifier: Notifier,
        transcriptionRunner: RecordingTranscriptionRunner,
        processingRunner: RecordingTranscriptProcessingRunner = .live,
        publicationRunner: RecordingPublicationRunner
    ) {
        self.state = state
        self.notifier = notifier
        self.transcriptionRunner = transcriptionRunner
        self.processingRunner = processingRunner
        self.publicationRunner = publicationRunner
    }

    func processTranscript(
        session: RecordingSession,
        configuration: RecordingTranscriptionConfiguration,
        destinationConfiguration: DestinationConfiguration
    ) {
        let key = session.assetDir.standardizedFileURL.path
        guard activeTranscriptions.insert(key).inserted else { return }
        state.transcribingCount = activeTranscriptions.count
        let runner = processingRunner
        transcriptionQueue.async { [weak self] in
            do {
                let result = try runner.run(session, configuration)
                Task { @MainActor [weak self] in
                    self?.finishProcessing(
                        result: result,
                        key: key,
                        destinationConfiguration: destinationConfiguration)
                }
            } catch {
                let description = error.localizedDescription
                Task { @MainActor [weak self] in
                    self?.finishProcessingFailure(
                        description,
                        session: session,
                        key: key,
                        destinationConfiguration: destinationConfiguration)
                }
            }
        }
    }

    func transcribe(
        session: RecordingSession,
        configuration: RecordingTranscriptionConfiguration,
        destinationConfiguration: DestinationConfiguration
    ) {
        let key = session.assetDir.standardizedFileURL.path
        guard activeTranscriptions.insert(key).inserted else { return }
        state.transcribingCount = activeTranscriptions.count
        let runner = transcriptionRunner
        transcriptionQueue.async { [weak self] in
            do {
                let result = try runner.run(session, configuration)
                Task { @MainActor [weak self] in
                    self?.finishTranscription(
                        result: result,
                        key: key,
                        destinationConfiguration: destinationConfiguration)
                }
            } catch {
                let description = Self.failureDescription(
                    error,
                    session: session)
                Task { @MainActor [weak self] in
                    self?.finishTranscriptionFailure(
                        description,
                        session: session,
                        key: key)
                }
            }
        }
    }

    func publish(
        session: RecordingSession,
        configuration: DestinationConfiguration
    ) {
        guard configuration.hasEnabledDestination else { return }
        let key = session.assetDir.standardizedFileURL.path
        guard activePublications.insert(key).inserted else { return }
        state.publishingCount = activePublications.count
        let runner = publicationRunner
        publicationQueue.async { [weak self] in
            let results = runner.run(session, configuration)
            Task { @MainActor [weak self] in
                self?.finishPublication(
                    results: results,
                    session: session,
                    key: key)
            }
        }
    }

    var activeAssetPaths: Set<String> {
        activeTranscriptions.union(activePublications)
    }

    func isWorking(on assetDirectory: URL) -> Bool {
        let key = assetDirectory.standardizedFileURL.path
        return activeTranscriptions.contains(key)
            || activePublications.contains(key)
    }

    func clearError() {
        state.lastError = nil
        lastTranscriptionFailure = nil
        lastPublicationFailure = nil
    }

    func recordTranscriptionFailure(_ description: String, for key: String) {
        let message = "Transcription failed: \(description)"
        lastTranscriptionFailure = (key, message)
        state.lastError = message
    }

    func clearTranscriptionFailure(for key: String) {
        guard let failure = lastTranscriptionFailure, failure.key == key else { return }
        lastTranscriptionFailure = nil
        if state.lastError == failure.message {
            state.lastError = nil
        }
    }

    nonisolated static func failureDescription(
        _ error: Error,
        session: RecordingSession,
        endedAt: Date? = nil,
        stage: RecordingFailureMetadata.Stage = .transcription
    ) -> String {
        let message = error.localizedDescription
        do {
            try RecordingManifestStore.update(at: session.manifestURL) { manifest in
                if let endedAt { manifest.endedAt = endedAt }
                manifest.lifecycle = .failed
                manifest.failure = RecordingFailureMetadata(
                    occurredAt: Date(),
                    stage: stage,
                    message: message)
            }
            return message
        } catch let persistenceError {
            return error.localizedDescription
                + " Recovery state could not be saved: "
                + persistenceError.localizedDescription
        }
    }

    private func finishTranscription(
        result: RecordingTranscriptionResult,
        key: String,
        destinationConfiguration: DestinationConfiguration
    ) {
        let finalNote = result.finalSession.noteURL
        if let processingWarning = result.processingWarning {
            notifier.notify(
                title: "Transcript needs attention",
                body: processingWarning,
                category: "INFO",
                userInfo: ["notePath": finalNote.path])
            recordProcessingWarning(processingWarning, session: result.finalSession)
        } else {
            clearTranscriptionFailure(for: key)
        }
        notifier.notify(
            title: "Transcript ready",
            body: TranscriptDocument.title(from: result.finalSession.basename),
            category: "INFO",
            userInfo: ["notePath": finalNote.path])
        if destinationConfiguration.hasEnabledDestination {
            publish(
                session: result.finalSession,
                configuration: destinationConfiguration)
        }
        finishTranscriptionWork(key: key)
    }

    /// A note recovered at launch waits for the agent before its export. If the
    /// agent fails, the raw transcript is exported, as after a normal run.
    private func publishIfNeverRequested(
        _ session: RecordingSession,
        configuration: DestinationConfiguration
    ) {
        guard RecordingManifestStore.loadIfPresent(from: session.manifestURL)?
            .publicationRequestedAt == nil
        else { return }
        publish(session: session, configuration: configuration)
    }

    /// Keyed by the final folder: a retry starts from the renamed note.
    private func recordProcessingWarning(_ warning: String, session: RecordingSession) {
        processingWarnings[session.assetDir.standardizedFileURL.path] = warning
        state.lastError = warning
    }

    private func finishTranscriptionFailure(
        _ description: String,
        session: RecordingSession,
        key: String
    ) {
        notifier.notify(
            title: "Transcription failed",
            body: "Audio is safe. Retry from Recent recordings.",
            category: "TRANSCRIBE_FAILED",
            userInfo: ["notePath": session.noteURL.path])
        recordTranscriptionFailure(description, for: key)
        finishTranscriptionWork(key: key)
    }

    private func finishProcessing(
        result: RecordingTranscriptionResult,
        key: String,
        destinationConfiguration: DestinationConfiguration
    ) {
        let finalNote = result.finalSession.noteURL
        if let warning = result.processingWarning {
            notifier.notify(
                title: "Transcript agent skipped",
                body: warning,
                category: "INFO",
                userInfo: ["notePath": finalNote.path])
            recordProcessingWarning(warning, session: result.finalSession)
            publishIfNeverRequested(result.finalSession, configuration: destinationConfiguration)
        } else if let processorID = result.processorID {
            // Only this note's own warning: another failure is still true.
            if let warning = processingWarnings.removeValue(forKey: key), state.lastError == warning {
                state.lastError = nil
            }
            notifier.notify(
                title: "Transcript processed",
                body: "Completed with \(processorID).",
                category: "INFO",
                userInfo: ["notePath": finalNote.path])
            if destinationConfiguration.hasEnabledDestination {
                publish(
                    session: result.finalSession,
                    configuration: destinationConfiguration)
            }
        }
        finishTranscriptionWork(key: key)
    }

    private func finishProcessingFailure(
        _ description: String,
        session: RecordingSession,
        key: String,
        destinationConfiguration: DestinationConfiguration
    ) {
        publishIfNeverRequested(session, configuration: destinationConfiguration)
        recordProcessingWarning("Transcript processing failed: \(description)", session: session)
        notifier.notify(
            title: "Transcript processing failed",
            body: "The local transcript is unchanged.",
            category: "INFO",
            userInfo: ["notePath": session.noteURL.path])
        finishTranscriptionWork(key: key)
    }

    private func finishTranscriptionWork(key: String) {
        activeTranscriptions.remove(key)
        state.transcribingCount = activeTranscriptions.count
        onRecordingsChanged?()
    }

    private func finishPublication(
        results: [PublicationResult],
        session: RecordingSession,
        key: String
    ) {
        let failures = results.compactMap { result in
            result.errorDescription.map { "\(result.destinationID): \($0)" }
        }
        if failures.isEmpty {
            if let failure = lastPublicationFailure, failure.key == key {
                lastPublicationFailure = nil
                if state.lastError == failure.message {
                    state.lastError = nil
                }
            }
            notifier.notify(
                title: "Recording published",
                body: "Configured destinations are up to date.",
                category: "INFO",
                userInfo: ["notePath": session.noteURL.path])
        } else {
            let warning = "Publishing failed: \(failures.joined(separator: "; "))"
            notifier.notify(
                title: "Publishing failed",
                body: "The local recording is safe. Retry from Recent recordings.",
                category: "INFO",
                userInfo: ["notePath": session.noteURL.path])
            state.lastError = warning
            lastPublicationFailure = (key, warning)
        }
        activePublications.remove(key)
        state.publishingCount = activePublications.count
        onRecordingsChanged?()
    }
}
