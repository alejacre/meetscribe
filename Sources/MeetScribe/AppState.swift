import Foundation

enum AppPhase: Equatable {
    case idle
    case starting
    case recording
    case stopping
}

/// One of the recordings in progress, as the menu shows it.
struct RecordingStatus: Identifiable, Equatable {
    let id: UUID
    let name: String
    let phase: AppPhase
    let elapsedSeconds: Int
}

@MainActor
final class AppState: ObservableObject {
    @Published var phase: AppPhase = .idle
    /// Oldest first. `phase` sums them up.
    @Published var activeRecordings: [RecordingStatus] = []
    /// Set during the last minute before a silent meeting recording auto-stops.
    @Published var silenceAutoStopDeadline: Date?
    @Published var transcribingCount: Int = 0
    @Published var publishingCount: Int = 0
    @Published var lastError: String?
    /// Problem with the recording in progress. Separate from `lastError` so it
    /// neither hides nor clears an unrelated failure.
    @Published var captureWarning: String?
    @Published var showPermissionHelp: Bool = false
    @Published var isQuitting: Bool = false
    @Published var recentRecordings: [RecordingRecord] = [] { didSet { syncMenuContent() } }
    @Published var pendingMeetingPrompts: [DetectedMeeting] = [] { didSet { syncMenuContent() } }
    /// Bumped when a library scan finds a change, so open windows can reload.
    @Published var libraryRevision = 0
    @Published var recordingBrowserSelection: URL?
    @Published var recordingBrowserSearchRequested = false

    /// What the menu's submenus show. Frozen while a menu is open: replacing a
    /// submenu's items under the pointer (a transcription finishing renames its
    /// recording) tears down the open submenu and can leave it on screen.
    @Published private(set) var menuRecordings: [RecordingRecord] = []
    @Published private(set) var menuMeetingPrompts: [DetectedMeeting] = []
    var isMenuOpen = false { didSet { syncMenuContent() } }

    /// The recording as it is now. An open menu keeps listing a recording that a
    /// finished transcription has renamed; nil when it no longer exists.
    func currentRecording(_ record: RecordingRecord) -> RecordingRecord? {
        if let known = recentRecordings.first(where: { $0.id == record.id }) { return known }
        if let id = record.manifest?.id,
           let renamed = recentRecordings.first(where: { $0.manifest?.id == id })
        {
            return renamed
        }
        return FileManager.default.fileExists(atPath: record.assetDir.path) ? record : nil
    }

    private func syncMenuContent() {
        guard !isMenuOpen else { return }
        if menuRecordings != recentRecordings { menuRecordings = recentRecordings }
        if menuMeetingPrompts != pendingMeetingPrompts { menuMeetingPrompts = pendingMeetingPrompts }
    }
}
