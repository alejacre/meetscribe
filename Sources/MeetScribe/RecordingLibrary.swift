import Foundation

struct RecordingRecord: Identifiable, Equatable, Sendable {
    /// Stored because standardizing a path depends on whether it still exists.
    let id: String
    let noteURL: URL
    let assetDir: URL
    let modifiedAt: Date
    let manifest: RecordingManifest?
    let manifestError: String?
    /// Read once per scan, so a listed recording does not change under an open menu.
    let hasTranscript: Bool
    /// Lets a scan notice an edited note whose recording folder did not change.
    let noteModifiedAt: Date?

    init(
        noteURL: URL,
        assetDir: URL,
        modifiedAt: Date,
        manifest: RecordingManifest?,
        manifestError: String? = nil
    ) {
        id = assetDir.standardizedFileURL.path
        self.noteURL = noteURL
        self.assetDir = assetDir
        self.modifiedAt = modifiedAt
        self.manifest = manifest
        self.manifestError = manifestError
        hasTranscript = FileManager.default.fileExists(atPath: noteURL.path)
        noteModifiedAt = try? FileManager.default
            .attributesOfItem(atPath: noteURL.path)[.modificationDate] as? Date
    }

    var basename: String { assetDir.lastPathComponent }
    var needsTranscriptProcessing: Bool {
        hasTranscript && manifest?.transcript?.processorID == nil
    }
    var hasPublicationFailure: Bool {
        manifest?.destinations.contains { $0.phase == .failed } == true
    }
}

enum RecordingLibrary {
    /// Upper bound on recorded agent attempts (each capacity backoff counts
    /// as one) beyond which a recording is never retried automatically, so one
    /// the agent can never process does not retry forever across launches.
    static let maxAutomaticProcessingAttempts = 25

    /// Notes whose transcript agent run failed and that should be retried
    /// without the user asking: the transcript is ready, no agent result was
    /// accepted, the attempt bound is not reached, and nothing else is
    /// working on the recording.
    static func automaticProcessingRetries(
        _ records: [RecordingRecord],
        excluding busy: Set<String> = []
    ) -> [URL] {
        records.compactMap { record in
            guard record.needsTranscriptProcessing,
                  record.manifest?.lifecycle == .ready,
                  !busy.contains(record.assetDir.standardizedFileURL.path),
                  let processing = record.manifest?.transcript?.processing,
                  processing.phase == .failed,
                  processing.attempts < maxAutomaticProcessingAttempts
            else { return nil }
            return record.noteURL
        }
    }

    static let automaticTranscriptionRetryWindow: TimeInterval = 7 * 24 * 60 * 60

    /// Recent recordings whose transcription failed and that were not retried
    /// on their own yet: once each, so a bad file does not run at every launch.
    static func automaticTranscriptionRetries(
        _ records: [RecordingRecord],
        excluding busy: Set<String> = [],
        now: Date = Date()
    ) -> [URL] {
        records.compactMap { record in
            guard let manifest = record.manifest,
                  manifest.lifecycle == .failed,
                  let failure = manifest.failure,
                  failure.stage == .transcription,
                  now.timeIntervalSince(failure.occurredAt) < automaticTranscriptionRetryWindow,
                  manifest.automaticTranscriptionRetryAt == nil,
                  !record.hasTranscript,
                  !busy.contains(record.assetDir.standardizedFileURL.path),
                  RecordingSession(existingNote: record.noteURL).hasReadableAudio
            else { return nil }
            return record.noteURL
        }
    }

    static func recordings(root: URL, limit: Int? = 5) throws -> [RecordingRecord] {
        let conflicts = try RecordingFinalizer.recoverPendingMoves(root: root)
        let fm = FileManager.default
        let assetsRoot = root.appendingPathComponent(".assets", isDirectory: true)
        guard fm.fileExists(atPath: assetsRoot.path) else { return [] }
        let dirs = try fm.contentsOfDirectory(
            at: assetsRoot,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles])

        return try dirs.compactMap { dir in
            let values = try dir.resourceValues(
                forKeys: [.contentModificationDateKey, .isDirectoryKey])
            guard values.isDirectory == true else { return nil }
            let note = root.appendingPathComponent(dir.lastPathComponent + ".md")
            let manifestURL = dir.appendingPathComponent("manifest.json")
            let manifest: RecordingManifest?
            let manifestError: String?
            if fm.fileExists(atPath: manifestURL.path) {
                do {
                    manifest = try RecordingManifestStore.load(from: manifestURL)
                    manifestError = nil
                } catch {
                    manifest = nil
                    manifestError = error.localizedDescription
                }
            } else {
                manifest = nil
                manifestError = nil
            }
            return RecordingRecord(
                noteURL: note,
                assetDir: dir,
                modifiedAt: values.contentModificationDate ?? .distantPast,
                manifest: manifest,
                manifestError: conflicts[dir.lastPathComponent] ?? manifestError)
        }
        .sorted {
            if $0.modifiedAt != $1.modifiedAt { return $0.modifiedAt > $1.modifiedAt }
            return $0.basename > $1.basename
        }
        .withLimit(limit)
    }
}

struct RecordingMoveTransaction: Codable, Equatable, Sendable {
    let id: UUID
    let sourceBasename: String
    let destinationBasename: String

    init(
        id: UUID = UUID(),
        sourceBasename: String,
        destinationBasename: String
    ) {
        self.id = id
        self.sourceBasename = sourceBasename
        self.destinationBasename = destinationBasename
    }
}

enum RecordingFinalizerError: Error, LocalizedError {
    case invalidTransaction
    case conflictingTransactionState(String)
    case operationAndRollbackFailed(operation: String, rollback: String)

    var errorDescription: String? {
        switch self {
        case .invalidTransaction:
            "A pending recording rename contains invalid paths."
        case .conflictingTransactionState(let id):
            "Its rename (\(id)) stopped halfway and left duplicate files. Nothing was deleted."
        case .operationAndRollbackFailed(let operation, let rollback):
            "Recording rename failed: \(operation). Rollback also failed: \(rollback)"
        }
    }
}

enum RecordingFinalizer {
    private static let transactionLock = NSRecursiveLock()

    static func move(_ session: RecordingSession, toTopicSlug slug: String) throws -> URL {
        try withTransactionLock {
            try moveUnlocked(session, toTopicSlug: slug)
        }
    }

    private static func moveUnlocked(
        _ session: RecordingSession,
        toTopicSlug slug: String
    ) throws -> URL {
        let fm = FileManager.default
        let root = session.noteURL.deletingLastPathComponent()
        let assetsRoot = session.assetDir.deletingLastPathComponent()
        try recoverPendingMovesUnlocked(root: root)
        let base = "\(session.datePart)-\(RecordingSession.slug(slug))"

        var candidate = base
        var suffix = 2
        while candidate != session.basename,
              (fm.fileExists(atPath: root.appendingPathComponent(candidate + ".md").path)
               || fm.fileExists(atPath: assetsRoot.appendingPathComponent(candidate).path)) {
            candidate = "\(base)-\(suffix)"
            suffix += 1
        }

        guard candidate != session.basename else { return session.noteURL }
        let noteDestination = root.appendingPathComponent(candidate + ".md")
        let assetDestination = assetsRoot.appendingPathComponent(candidate, isDirectory: true)
        let transaction = RecordingMoveTransaction(
            sourceBasename: session.basename,
            destinationBasename: candidate)
        let journal = try persist(transaction, root: root)

        do {
            try fm.moveItem(at: session.assetDir, to: assetDestination)
            try fm.moveItem(at: session.noteURL, to: noteDestination)
            try fm.removeItem(at: journal)
        } catch {
            do {
                try rollback(transaction, root: root, journal: journal)
            } catch let rollbackError {
                throw RecordingFinalizerError.operationAndRollbackFailed(
                    operation: error.localizedDescription,
                    rollback: rollbackError.localizedDescription)
            }
            throw error
        }
        return noteDestination
    }

    /// Returns what could not be completed, by recording folder name: it concerns
    /// only those recordings and must not hide the others.
    @discardableResult
    static func recoverPendingMoves(root: URL) throws -> [String: String] {
        try withTransactionLock {
            try recoverPendingMovesUnlocked(root: root)
        }
    }

    @discardableResult
    private static func recoverPendingMovesUnlocked(root: URL) throws -> [String: String] {
        let assetsRoot = root.appendingPathComponent(".assets", isDirectory: true)
        guard FileManager.default.fileExists(atPath: assetsRoot.path) else { return [:] }
        let journals = try FileManager.default.contentsOfDirectory(
            at: assetsRoot,
            includingPropertiesForKeys: nil)
            .filter {
                $0.lastPathComponent.hasPrefix(".meetscribe-move-")
                    && $0.pathExtension == "json"
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var problems: [String: String] = [:]
        for journal in journals {
            do {
                let transaction = try JSONDecoder().decode(
                    RecordingMoveTransaction.self,
                    from: Data(contentsOf: journal))
                do {
                    try recover(transaction, root: root, journal: journal)
                } catch {
                    problems[transaction.sourceBasename] = error.localizedDescription
                    problems[transaction.destinationBasename] = error.localizedDescription
                }
            } catch {
                NSLog("MeetScribe: unreadable rename record %@: %@",
                      journal.lastPathComponent, error.localizedDescription)
            }
        }
        return problems
    }

    private static func withTransactionLock<T>(
        _ operation: () throws -> T
    ) rethrows -> T {
        transactionLock.lock()
        defer { transactionLock.unlock() }
        return try operation()
    }

    @discardableResult
    static func persist(
        _ transaction: RecordingMoveTransaction,
        root: URL
    ) throws -> URL {
        try validate(transaction)
        let assetsRoot = root.appendingPathComponent(".assets", isDirectory: true)
        try FileManager.default.createDirectory(
            at: assetsRoot,
            withIntermediateDirectories: true)
        let journal = assetsRoot.appendingPathComponent(
            ".meetscribe-move-\(transaction.id.uuidString.lowercased()).json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(transaction).write(to: journal, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o600))],
            ofItemAtPath: journal.path)
        return journal
    }

    private static func recover(
        _ transaction: RecordingMoveTransaction,
        root: URL,
        journal: URL
    ) throws {
        try validate(transaction)
        let paths = transactionPaths(transaction, root: root)
        let fm = FileManager.default
        let sourceAssetExists = fm.fileExists(atPath: paths.sourceAsset.path)
        let destinationAssetExists = fm.fileExists(atPath: paths.destinationAsset.path)
        let sourceNoteExists = fm.fileExists(atPath: paths.sourceNote.path)
        let destinationNoteExists = fm.fileExists(atPath: paths.destinationNote.path)

        switch (
            sourceAssetExists,
            destinationAssetExists,
            sourceNoteExists,
            destinationNoteExists
        ) {
        case (true, false, true, false):
            try fm.removeItem(at: journal)
        case (false, true, true, false):
            try fm.moveItem(at: paths.sourceNote, to: paths.destinationNote)
            try fm.removeItem(at: journal)
        case (true, false, false, true):
            try fm.moveItem(at: paths.sourceAsset, to: paths.destinationAsset)
            try fm.removeItem(at: journal)
        case (false, true, false, true):
            try fm.removeItem(at: journal)
        case (true, false, false, false):
            try fm.removeItem(at: journal)
        case (false, true, false, false):
            try fm.moveItem(at: paths.destinationAsset, to: paths.sourceAsset)
            try fm.removeItem(at: journal)
        default:
            throw RecordingFinalizerError.conflictingTransactionState(
                transaction.id.uuidString.lowercased())
        }
    }

    private static func rollback(
        _ transaction: RecordingMoveTransaction,
        root: URL,
        journal: URL
    ) throws {
        let paths = transactionPaths(transaction, root: root)
        let fm = FileManager.default
        if fm.fileExists(atPath: paths.destinationNote.path),
           !fm.fileExists(atPath: paths.sourceNote.path)
        {
            try fm.moveItem(at: paths.destinationNote, to: paths.sourceNote)
        }
        if fm.fileExists(atPath: paths.destinationAsset.path),
           !fm.fileExists(atPath: paths.sourceAsset.path)
        {
            try fm.moveItem(at: paths.destinationAsset, to: paths.sourceAsset)
        }
        try fm.removeItem(at: journal)
    }

    private static func transactionPaths(
        _ transaction: RecordingMoveTransaction,
        root: URL
    ) -> (
        sourceNote: URL,
        destinationNote: URL,
        sourceAsset: URL,
        destinationAsset: URL
    ) {
        let assetsRoot = root.appendingPathComponent(".assets", isDirectory: true)
        return (
            sourceNote: root.appendingPathComponent(transaction.sourceBasename + ".md"),
            destinationNote: root.appendingPathComponent(transaction.destinationBasename + ".md"),
            sourceAsset: assetsRoot.appendingPathComponent(
                transaction.sourceBasename,
                isDirectory: true),
            destinationAsset: assetsRoot.appendingPathComponent(
                transaction.destinationBasename,
                isDirectory: true))
    }

    private static func validate(_ transaction: RecordingMoveTransaction) throws {
        guard validBasename(transaction.sourceBasename),
              validBasename(transaction.destinationBasename),
              transaction.sourceBasename != transaction.destinationBasename
        else {
            throw RecordingFinalizerError.invalidTransaction
        }
    }

    private static func validBasename(_ value: String) -> Bool {
        !value.isEmpty
            && value != "."
            && value != ".."
            && value == URL(fileURLWithPath: value).lastPathComponent
            && !value.contains("/")
            && !value.contains("\0")
            && !value.contains("\n")
            && !value.contains("\r")
    }
}

private extension Array {
    func withLimit(_ limit: Int?) -> [Element] {
        guard let limit else { return self }
        return Array(prefix(limit))
    }
}
