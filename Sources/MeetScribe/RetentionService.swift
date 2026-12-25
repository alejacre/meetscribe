import Foundation

enum RetentionService {
    static func applyPostTranscription(
        session: RecordingSession,
        configuration: RetentionConfiguration
    ) throws {
        guard configuration.deleteSourceTracksAfterTranscription else { return }
        // Mixing can fail; then the tracks are the only audio there is.
        guard FileManager.default.fileExists(atPath: session.mixURL.path) else { return }
        try removeExisting([session.micURL, session.systemURL])
    }

    /// Applies the policies to every recording, then throws the first failure, so one
    /// file that cannot be deleted does not stop the rest.
    static func applyAgePolicies(
        recordings: [RecordingRecord],
        configuration: RetentionConfiguration,
        destinationConfiguration: DestinationConfiguration = DestinationConfiguration(),
        now: Date = Date()
    ) throws {
        var firstError: Error?
        for recording in recordings {
            guard let manifest = recording.manifest,
                  manifest.lifecycle == .ready
            else { continue }
            let session = RecordingSession(existingNote: recording.noteURL)
            let completedAt = manifest.transcript?.completedAt
                ?? recording.modifiedAt
            if expired(
                completedAt: completedAt,
                afterDays: configuration.audioRetentionDays,
                now: now),
               !hasPendingAudioExport(
                manifest: manifest,
                destinationConfiguration: destinationConfiguration)
            {
                do {
                    try removeExisting([
                        session.mixURL,
                        session.micURL,
                        session.systemURL,
                    ])
                } catch {
                    firstError = firstError ?? error
                }
            }
            if expired(
                completedAt: completedAt,
                afterDays: configuration.rawTranscriptRetentionDays,
                now: now)
            {
                do {
                    try removeExisting([session.transcriptJSON])
                } catch {
                    firstError = firstError ?? error
                }
            }
        }
        if let firstError { throw firstError }
    }

    /// An export that includes audio and has not succeeded yet still needs the
    /// local files; deleting them would make the retry publish without audio.
    static func hasPendingAudioExport(
        manifest: RecordingManifest,
        destinationConfiguration: DestinationConfiguration
    ) -> Bool {
        guard manifest.publicationRequestedAt != nil else { return false }
        return PublicationService.configuredDestinations(destinationConfiguration)
            .contains { destination in
                destination.includeAudio
                    && manifest.destinations.first {
                        $0.destinationID == destination.id
                    }?.phase != .succeeded
            }
    }

    private static func expired(
        completedAt: Date,
        afterDays: Int?,
        now: Date
    ) -> Bool {
        guard let afterDays, afterDays > 0 else { return false }
        return now.timeIntervalSince(completedAt)
            >= TimeInterval(afterDays) * 24 * 60 * 60
    }

    private static func removeExisting(_ urls: [URL]) throws {
        let fileManager = FileManager.default
        for url in urls where fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
    }
}
