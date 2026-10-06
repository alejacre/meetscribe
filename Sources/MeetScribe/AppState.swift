import Foundation

enum AppPhase: Equatable {
    case idle
    case starting
    case recording
    case stopping
}

@MainActor
final class AppState: ObservableObject {
    @Published var phase: AppPhase = .idle
    @Published var elapsedSeconds: Int = 0
    /// Set during the last minute before a silent meeting recording auto-stops.
    @Published var silenceAutoStopDeadline: Date?
    @Published var transcribingCount: Int = 0
    @Published var publishingCount: Int = 0
    @Published var lastError: String?
    @Published var showPermissionHelp: Bool = false
    @Published var isQuitting: Bool = false
    @Published var recentRecordings: [RecordingRecord] = []
    @Published var pendingMeetingPrompts: [DetectedMeeting] = []
    @Published var recordingBrowserSelection: URL?
    @Published var recordingBrowserSearchRequested = false
}
