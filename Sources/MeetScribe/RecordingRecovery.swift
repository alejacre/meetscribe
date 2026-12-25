import Foundation

/// Launch-time recovery for recordings left mid-flight by a crash, force quit,
/// power loss, or an update that replaced the running app.
///
/// Recordings whose audio can be read are finalized and returned for
/// transcription; the rest are marked failed with a reason instead of staying
/// "recording" forever. Recovery never deletes audio.
enum RecordingRecovery {
    struct Outcome: Equatable, Sendable {
        var queued: [URL] = []
        /// Already transcribed; only the state was missing.
        var completed: [URL] = []
        var failed: [URL] = []
    }

    static func recover(
        root: URL,
        // Evaluated per recording: one that starts during the scan counts too.
        excluding activeAssetDirectories: @autoclosure () -> Set<String>,
        /// The agent that would have run; nil when none is enabled.
        processorID: String? = nil,
        now: Date = Date()
    ) throws -> Outcome {
        var outcome = Outcome()
        for record in try RecordingLibrary.recordings(root: root, limit: nil) {
            guard let manifest = record.manifest,
                  needsRecovery(manifest.lifecycle, hasTranscript: record.hasTranscript),
                  !activeAssetDirectories().contains(record.assetDir.standardizedFileURL.path)
            else { continue }
            let session = RecordingSession(existingNote: record.noteURL)
            if manifest.lifecycle == .transcribing, record.hasTranscript {
                // The note is written in one step once Whisper has finished.
                do {
                    try completeTranscript(session, processorID: processorID, now: now)
                    outcome.completed.append(record.noteURL)
                } catch {
                    // Kept as it is for the next launch, and reported now.
                    outcome.failed.append(record.noteURL)
                }
                continue
            }
            // Read before conversion rewrites the files.
            let endedAt = manifest.endedAt ?? lastAudioWrite(session) ?? now
            var conversionError: Error?
            do { try session.finalizeCapturedTracks() } catch { conversionError = error }
            if session.hasReadableAudio {
                do {
                    try RecordingManifestStore.update(at: session.manifestURL) { updated in
                        updated.endedAt = endedAt
                        updated.lifecycle = .recorded
                        updated.failure = nil
                    }
                    outcome.queued.append(record.noteURL)
                } catch {
                    // One recording must not keep the others from recovering.
                    outcome.failed.append(record.noteURL)
                }
            } else {
                var message = manifest.lifecycle == .recording
                    ? "Recording was interrupted (MeetScribe quit or crashed) before any readable audio was saved."
                    : "Transcription was interrupted (MeetScribe quit or crashed) and the recording's audio is missing or unreadable."
                if let conversionError {
                    message += " \(conversionError.localizedDescription)"
                }
                do {
                    try RecordingManifestStore.update(at: session.manifestURL) { updated in
                        updated.endedAt = endedAt
                        updated.lifecycle = .failed
                        updated.failure = RecordingFailureMetadata(
                            occurredAt: now,
                            stage: manifest.lifecycle == .recording ? .capture : .transcription,
                            message: message)
                    }
                } catch {
                    NSLog("MeetScribe: could not save a recovery failure: %@", error.localizedDescription)
                }
                outcome.failed.append(record.noteURL)
            }
        }
        return outcome
    }

    /// Rebuilds what the interrupted run did not save. The note says whether the
    /// agent finished; if not, the automatic retry runs it without Whisper.
    private static func completeTranscript(
        _ session: RecordingSession,
        processorID: String?,
        now: Date
    ) throws {
        let note = try String(contentsOf: session.noteURL, encoding: .utf8)
        let metadata = TranscriptDocument.parse(note, filename: session.basename).metadata
        let finishedBy = TranscriptDocument.processorID(in: note)
        try RecordingManifestStore.update(at: session.manifestURL) { updated in
            updated.lifecycle = .ready
            updated.failure = nil
            updated.transcript = TranscriptRunMetadata(
                completedAt: now,
                model: metadata["model"] ?? "unknown",
                processorID: finishedBy,
                processing: finishedBy != nil ? nil : processorID.map { TranscriptProcessingMetadata(
                    processorID: $0,
                    phase: .failed,
                    attempts: 0,
                    lastAttemptedAt: now,
                    lastError: "MeetScribe quit before the transcript agent finished.") })
        }
    }

    private static func needsRecovery(
        _ lifecycle: RecordingLifecycle,
        hasTranscript: Bool
    ) -> Bool {
        switch lifecycle {
        case .recording, .transcribing: true
        case .recorded: !hasTranscript
        case .ready, .failed: false
        }
    }

    private static func lastAudioWrite(_ session: RecordingSession) -> Date? {
        [session.micCaptureURL, session.systemCaptureURL, session.micURL, session.systemURL]
            .compactMap {
                try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date
            }
            .max()
    }
}
