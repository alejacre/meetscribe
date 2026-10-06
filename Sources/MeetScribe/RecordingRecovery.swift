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
        var failed: [URL] = []
    }

    static func recover(
        root: URL,
        excluding activeAssetDirectories: Set<String>,
        now: Date = Date()
    ) throws -> Outcome {
        var outcome = Outcome()
        for record in try RecordingLibrary.recordings(root: root, limit: nil) {
            guard let manifest = record.manifest,
                  needsRecovery(manifest.lifecycle, hasTranscript: record.hasTranscript),
                  !activeAssetDirectories.contains(record.assetDir.standardizedFileURL.path)
            else { continue }
            let session = RecordingSession(existingNote: record.noteURL)
            // Read before conversion rewrites the files.
            let endedAt = manifest.endedAt ?? lastAudioWrite(session) ?? now
            var conversionError: Error?
            do { try session.finalizeCapturedTracks() } catch { conversionError = error }
            if session.hasReadableAudio {
                try RecordingManifestStore.update(at: session.manifestURL) { updated in
                    updated.endedAt = endedAt
                    updated.lifecycle = .recorded
                    updated.failure = nil
                }
                outcome.queued.append(record.noteURL)
            } else {
                var message = manifest.lifecycle == .recording
                    ? "Recording was interrupted (MeetScribe quit or crashed) before any readable audio was saved."
                    : "Transcription was interrupted (MeetScribe quit or crashed) and the recording's audio is missing or unreadable."
                if let conversionError {
                    message += " \(conversionError.localizedDescription)"
                }
                try RecordingManifestStore.update(at: session.manifestURL) { updated in
                    updated.endedAt = endedAt
                    updated.lifecycle = .failed
                    updated.failure = RecordingFailureMetadata(
                        occurredAt: now,
                        stage: manifest.lifecycle == .recording ? .capture : .transcription,
                        message: message)
                }
                outcome.failed.append(record.noteURL)
            }
        }
        return outcome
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
