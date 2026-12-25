import Foundation

struct RecordingTranscriptionConfiguration: Sendable {
    let mlxWhisperPath: String
    let whisperModel: String
    let agentConfiguration: AgentConfiguration
    let retentionConfiguration: RetentionConfiguration

    init(
        mlxWhisperPath: String,
        whisperModel: String,
        agentConfiguration: AgentConfiguration,
        retentionConfiguration: RetentionConfiguration = RetentionConfiguration()
    ) {
        self.mlxWhisperPath = mlxWhisperPath
        self.whisperModel = whisperModel
        self.agentConfiguration = agentConfiguration
        self.retentionConfiguration = retentionConfiguration
    }
}

struct RecordingTranscriptionResult: Sendable {
    let finalSession: RecordingSession
    let processingWarning: String?
    let processorID: String?
}

struct RecordingTrackTranscriber: Sendable {
    let transcribe: @Sendable (
        _ session: RecordingSession,
        _ configuration: RecordingTranscriptionConfiguration
    ) throws -> TranscriptionTracks

    static let live = RecordingTrackTranscriber { session, configuration in
        try Transcriber(
            mlxWhisperPath: configuration.mlxWhisperPath,
            model: configuration.whisperModel)
            .transcribe(mic: session.micURL, system: session.systemURL)
    }
}

struct RecordingTranscriptProcessorFactory: Sendable {
    let make: @Sendable (AgentConfiguration) -> (any TranscriptProcessing)?

    static let live = RecordingTranscriptProcessorFactory {
        TranscriptProcessorFactory.make(configuration: $0)
    }
}

struct TranscriptProcessingRetryController: Sendable {
    let capacityDelays: [TimeInterval]
    let sleep: @Sendable (TimeInterval) -> Void

    static let live = TranscriptProcessingRetryController(
        capacityDelays: [5, 20, 60],
        sleep: { Thread.sleep(forTimeInterval: $0) })
}

struct RecordingTranscriptionRunner: Sendable {
    let run: @Sendable (
        _ session: RecordingSession,
        _ configuration: RecordingTranscriptionConfiguration
    ) throws -> RecordingTranscriptionResult

    static let live = RecordingTranscriptionRunner {
        try RecordingTranscriptionService.run(session: $0, configuration: $1)
    }
}

struct RecordingTranscriptProcessingRunner: Sendable {
    let run: @Sendable (
        _ session: RecordingSession,
        _ configuration: RecordingTranscriptionConfiguration
    ) throws -> RecordingTranscriptionResult

    static let live = RecordingTranscriptProcessingRunner {
        try RecordingTranscriptionService.retryProcessing(
            session: $0,
            configuration: $1)
    }
}

struct RecordingFinalizerRunner: Sendable {
    let move: @Sendable (_ session: RecordingSession, _ topicSlug: String) throws -> URL

    static let live = RecordingFinalizerRunner {
        try RecordingFinalizer.move($0, toTopicSlug: $1)
    }
}

enum RecordingTranscriptionService {
    enum ProcessingError: Error, LocalizedError {
        case agentDisabled
        case alreadyProcessed
        case missingTranscriptMetadata

        var errorDescription: String? {
            switch self {
            case .agentDisabled:
                "Enable a transcript agent before retrying processing."
            case .alreadyProcessed:
                "This transcript has already been processed."
            case .missingTranscriptMetadata:
                "The transcript is missing recovery metadata."
            }
        }
    }

    private struct ProcessingOutcome {
        var markdown: String
        var topicSlug: String? = nil
        var processorID: String? = nil
        var metadata: TranscriptProcessingMetadata? = nil
        var warning: String? = nil
    }

    static func run(
        session: RecordingSession,
        configuration: RecordingTranscriptionConfiguration,
        trackTranscriber: RecordingTrackTranscriber = .live,
        processorFactory: RecordingTranscriptProcessorFactory = .live,
        retryController: TranscriptProcessingRetryController = .live,
        finalizer: RecordingFinalizerRunner = .live
    ) throws -> RecordingTranscriptionResult {
        try session.ensureManifest()
        try RecordingManifestStore.update(at: session.manifestURL) { manifest in
            manifest.lifecycle = .transcribing
            manifest.failure = nil
        }

        // Convert crash-safe capture files left by an interrupted stop. A
        // track that cannot be converted keeps its capture file for a later
        // retry; transcription continues when the other track is usable.
        var trackWarning: String?
        do {
            try session.finalizeCapturedTracks()
        } catch {
            guard session.hasReadableAudio else { throw error }
            trackWarning = "One audio track could not be read, so the transcript has only one side; "
                + "its capture file was kept. (\(error.localizedDescription))"
        }

        let tracks = try trackTranscriber.transcribe(session, configuration)
        let rawMic = tracks.mic
        let system = tracks.system

        let raw = try JSONEncoder().encode(["mic": rawMic, "system": system])
        try raw.write(to: session.transcriptJSON, options: .atomic)
        try session.secureFile(session.transcriptJSON)

        let mic = TranscriptFormatter.suppressEcho(mic: rawMic, system: system)
        let duration = max(mic.last?.end ?? 0, system.last?.end ?? 0)
        let appLabel = session.appName
            ?? String(session.basename.dropFirst(session.datePart.count + 1))
        let markdown = TranscriptFormatter.format(
            mic: mic,
            system: system,
            header: .init(
                date: RecordingSession.headerDateFormatter.string(from: session.start),
                app: appLabel.isEmpty ? "manual" : appLabel,
                duration: TranscriptFormatter.hms(duration),
                model: configuration.whisperModel))
        try markdown.write(
            to: session.transcriptMD,
            atomically: true,
            encoding: .utf8)
        try session.secureFile(session.transcriptMD)

        var finalNote = session.noteURL
        var finalMarkdown = markdown
        var topicSlug = TranscriptTopicSuggester.slug(
            mic: rawMic,
            system: system)
        var processingWarning = trackWarning
        var processorID: String?
        var processingMetadata: TranscriptProcessingMetadata?
        if let processor = processorFactory.make(configuration.agentConfiguration)
        {
            let outcome = process(
                markdown,
                with: processor,
                startingAttempts: 0,
                retryController: retryController)
            finalMarkdown = outcome.markdown
            topicSlug = outcome.topicSlug
                ?? summaryTopic(in: outcome.markdown, spokenTopic: topicSlug)
                ?? topicSlug
            processorID = outcome.processorID
            processingMetadata = outcome.metadata
            processingWarning = [trackWarning, outcome.warning]
                .compactMap { $0 }
                .reduce(nil) { joined, warning in joined.map { "\($0) \(warning)" } ?? warning }
        }

        if topicSlug != nil || processorID != nil {
            do {
                if let topicSlug {
                    finalNote = try finalizer.move(session, topicSlug)
                }
                try finalMarkdown.write(
                    to: finalNote,
                    atomically: true,
                    encoding: .utf8)
                try RecordingSession(
                    existingNote: finalNote,
                    start: session.start)
                    .secureFile(finalNote)
            } catch {
                processingWarning = [processingWarning, error.localizedDescription]
                    .compactMap { $0 }
                    .joined(separator: " ")
                // `finalNote` stays: a failed rename leaves the old name, and
                // after a good one the raw note already has the new name.
                processorID = nil
                if var metadata = processingMetadata {
                    metadata.phase = .failed
                    metadata.lastError = processingWarning
                    processingMetadata = metadata
                }
            }
        }

        let finalSession = RecordingSession(
            existingNote: finalNote,
            start: session.start)
        do {
            try RecordingManifestStore.update(at: finalSession.manifestURL) { manifest in
                manifest.lifecycle = .ready
                manifest.transcript = TranscriptRunMetadata(
                    completedAt: Date(),
                    model: configuration.whisperModel,
                    processorID: processorID,
                    processing: processingMetadata)
            }
        } catch {
            // The transcript is written. Failing here would transcribe the same
            // audio again; launch recovery completes the manifest instead.
            return RecordingTranscriptionResult(
                finalSession: finalSession,
                processingWarning: unsavedStateWarning(processingWarning, error),
                processorID: processorID)
        }
        do {
            try RetentionService.applyPostTranscription(
                session: finalSession,
                configuration: configuration.retentionConfiguration)
        } catch {
            let retentionWarning = "Retention cleanup failed: \(error.localizedDescription)"
            processingWarning = [processingWarning, retentionWarning]
                .compactMap { $0 }
                .joined(separator: " ")
        }
        return RecordingTranscriptionResult(
            finalSession: finalSession,
            processingWarning: processingWarning,
            processorID: processorID)
    }

    static func retryProcessing(
        session: RecordingSession,
        configuration: RecordingTranscriptionConfiguration,
        processorFactory: RecordingTranscriptProcessorFactory = .live,
        retryController: TranscriptProcessingRetryController = .live,
        finalizer: RecordingFinalizerRunner = .live
    ) throws -> RecordingTranscriptionResult {
        guard let processor = processorFactory.make(configuration.agentConfiguration)
        else { throw ProcessingError.agentDisabled }
        let manifest = try RecordingManifestStore.load(from: session.manifestURL)
        let fm = FileManager.default
        // A run interrupted after Whisper wrote the note (quit, crash, reboot)
        // leaves the manifest in `transcribing` without transcript metadata.
        // The atomically written note is complete, so rebuild the metadata.
        guard let transcript = manifest.transcript
            ?? (fm.fileExists(atPath: session.noteURL.path)
                ? TranscriptRunMetadata(
                    completedAt: (try? fm.attributesOfItem(
                        atPath: session.noteURL.path)[.modificationDate] as? Date)
                        ?? Date(),
                    model: configuration.whisperModel)
                : nil)
        else {
            throw ProcessingError.missingTranscriptMetadata
        }
        guard transcript.processorID == nil else {
            throw ProcessingError.alreadyProcessed
        }
        let markdown = try String(contentsOf: session.noteURL, encoding: .utf8)
        // An earlier run saved its result but not its state: complete the state
        // instead of sending a finished note to the agent again.
        if let processorID = TranscriptDocument.processorID(in: markdown) {
            try RecordingManifestStore.update(at: session.manifestURL) { updated in
                updated.lifecycle = .ready
                var run = updated.transcript ?? transcript
                run.processorID = processorID
                run.processing = nil
                updated.transcript = run
            }
            return RecordingTranscriptionResult(
                finalSession: session, processingWarning: nil, processorID: processorID)
        }
        let outcome = process(
            markdown,
            with: processor,
            startingAttempts: transcript.processing?.attempts ?? 0,
            retryController: retryController)

        var finalNote = session.noteURL
        var finalProcessorID = outcome.processorID
        var processingMetadata = outcome.metadata
        var processingWarning = outcome.warning
        if outcome.processorID != nil {
            do {
                let topicSlug = outcome.topicSlug ?? summaryTopic(
                    in: outcome.markdown,
                    spokenTopic: TranscriptTopicSuggester.slug(
                        TranscriptDocument.parse(
                            markdown, filename: session.basename).turns
                            .map(\.text).joined(separator: " ")))
                if let topicSlug {
                    finalNote = try finalizer.move(session, topicSlug)
                }
                try outcome.markdown.write(
                    to: finalNote,
                    atomically: true,
                    encoding: .utf8)
                try RecordingSession(existingNote: finalNote, start: session.start)
                    .secureFile(finalNote)
            } catch {
                processingWarning = [processingWarning, error.localizedDescription]
                    .compactMap { $0 }
                    .joined(separator: " ")
                finalProcessorID = nil
                if var metadata = processingMetadata {
                    metadata.phase = .failed
                    metadata.lastError = processingWarning
                    processingMetadata = metadata
                }
            }
        }

        let finalSession = RecordingSession(existingNote: finalNote, start: session.start)
        do {
            try RecordingManifestStore.update(at: finalSession.manifestURL) { updated in
                updated.lifecycle = .ready
                var run = updated.transcript ?? transcript
                run.processorID = finalProcessorID
                run.processing = processingMetadata
                updated.transcript = run
            }
        } catch {
            // The note may already be processed and renamed: report where it is.
            processingWarning = unsavedStateWarning(processingWarning, error)
        }
        return RecordingTranscriptionResult(
            finalSession: finalSession,
            processingWarning: processingWarning,
            processorID: finalProcessorID)
    }

    private static func unsavedStateWarning(_ warning: String?, _ error: any Error) -> String {
        [warning, "The transcript is saved, but its state is not: \(error.localizedDescription)"]
            .compactMap { $0 }
            .joined(separator: " ")
    }

    /// Name for a note whose agent omitted the topic. The summary names the
    /// subject better than word counts over the whole conversation, but when
    /// nothing was said it only describes the silence.
    private static func summaryTopic(in markdown: String, spokenTopic: String?) -> String? {
        guard spokenTopic != nil else { return nil }
        return TranscriptFormatter.extractSummary(markdown)
            .flatMap { TranscriptTopicSuggester.slug($0) }
    }

    private static func process(
        _ markdown: String,
        with processor: any TranscriptProcessing,
        startingAttempts: Int,
        retryController: TranscriptProcessingRetryController
    ) -> ProcessingOutcome {
        var attempts = startingAttempts
        var attemptedAt = Date()
        let firstAttempt = performProcessingAttempt(
            markdown,
            correction: nil,
            with: processor,
            attempts: &attempts,
            attemptedAt: &attemptedAt,
            retryController: retryController)
        switch firstAttempt {
        case .success(let result?):
            return successOutcome(
                result,
                processor: processor,
                attempts: attempts,
                attemptedAt: attemptedAt)
        case .success(nil):
            return ProcessingOutcome(
                markdown: markdown,
                metadata: TranscriptProcessingMetadata(
                    processorID: processor.id,
                    phase: .failed,
                    attempts: attempts,
                    lastAttemptedAt: attemptedAt,
                    lastError: "The transcript agent returned no output."),
                warning: "The transcript agent returned no output.")
        case .failure(let firstError, let firstCapacityRetries):
            guard let retryable = firstError as? any TranscriptProcessorRetryableError,
                  !retryable.retryInstruction.isEmpty
            else {
                return failureOutcome(
                    markdown: markdown,
                    processor: processor,
                    attempts: attempts,
                    attemptedAt: attemptedAt,
                    warning: failureWarning(
                        firstError,
                        capacityRetries: firstCapacityRetries))
            }

            let correctionAttempt = performProcessingAttempt(
                markdown,
                correction: retryable.retryInstruction,
                with: processor,
                attempts: &attempts,
                attemptedAt: &attemptedAt,
                retryController: retryController)
            switch correctionAttempt {
            case .success(let result?):
                return successOutcome(
                    result,
                    processor: processor,
                    attempts: attempts,
                    attemptedAt: attemptedAt)
            case .success(nil):
                return failureOutcome(
                    markdown: markdown,
                    processor: processor,
                    attempts: attempts,
                    attemptedAt: attemptedAt,
                    warning: "The transcript agent returned no output after an automatic retry.")
            case .failure(let error, let capacityRetries):
                return failureOutcome(
                    markdown: markdown,
                    processor: processor,
                    attempts: attempts,
                    attemptedAt: attemptedAt,
                    warning: firstError.localizedDescription
                        + " Automatic retry failed: "
                        + failureWarning(
                            error,
                            capacityRetries: capacityRetries))
            }
        }
    }

    private enum ProcessorAttemptOutcome {
        case success(TranscriptProcessingResult?)
        case failure(any Error, capacityRetries: Int)
    }

    private static func performProcessingAttempt(
        _ markdown: String,
        correction: String?,
        with processor: any TranscriptProcessing,
        attempts: inout Int,
        attemptedAt: inout Date,
        retryController: TranscriptProcessingRetryController
    ) -> ProcessorAttemptOutcome {
        var capacityRetries = 0
        while true {
            attempts += 1
            attemptedAt = Date()
            do {
                return .success(try processor.process(
                    markdown,
                    correction: correction))
            } catch {
                guard isTransientCapacityFailure(error),
                      capacityRetries < retryController.capacityDelays.count
                else {
                    return .failure(error, capacityRetries: capacityRetries)
                }
                retryController.sleep(retryController.capacityDelays[capacityRetries])
                capacityRetries += 1
            }
        }
    }

    private static func isTransientCapacityFailure(_ error: any Error) -> Bool {
        (error as? any TranscriptProcessorTransientError)?.isTransientCapacityFailure == true
    }

    private static func failureWarning(
        _ error: any Error,
        capacityRetries: Int
    ) -> String {
        guard capacityRetries > 0, isTransientCapacityFailure(error) else {
            return error.localizedDescription
        }
        return error.localizedDescription
            + " Automatic capacity retries exhausted after \(capacityRetries + 1) attempts."
    }

    private static func successOutcome(
        _ result: TranscriptProcessingResult,
        processor: any TranscriptProcessing,
        attempts: Int,
        attemptedAt: Date
    ) -> ProcessingOutcome {
        ProcessingOutcome(
            markdown: TranscriptFormatter.markProcessed(
                result.markdown,
                by: processor.id),
            topicSlug: result.topicSlug,
            processorID: processor.id,
            metadata: TranscriptProcessingMetadata(
                processorID: processor.id,
                phase: .succeeded,
                attempts: attempts,
                lastAttemptedAt: attemptedAt,
                lastError: result.warning),
            warning: nil)
    }

    private static func failureOutcome(
        markdown: String,
        processor: any TranscriptProcessing,
        attempts: Int,
        attemptedAt: Date,
        warning: String
    ) -> ProcessingOutcome {
        ProcessingOutcome(
            markdown: markdown,
            metadata: TranscriptProcessingMetadata(
                processorID: processor.id,
                phase: .failed,
                attempts: attempts,
                lastAttemptedAt: attemptedAt,
                lastError: warning),
            warning: warning)
    }
}
