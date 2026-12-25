import Darwin
import SwiftUI

@main
struct MeetScribeApp: App {
    private static let singleInstanceGuard = SingleInstanceGuard()
    @NSApplicationDelegateAdaptor(MeetScribeAppDelegate.self) private var appDelegate

    @StateObject private var state: AppState
    @StateObject private var coordinator: RecordingCoordinator
    @Environment(\.openWindow) private var openWindow
    private let firstRun: Bool

    init() {
        let bundleIdentifier = Bundle.main.bundleIdentifier
            ?? "dev.alejacre.meetscribe"
        guard Self.singleInstanceGuard.acquire(
            identifier: bundleIdentifier) == .acquired
        else {
            let currentProcessIdentifier =
                ProcessInfo.processInfo.processIdentifier
            NSRunningApplication
                .runningApplications(withBundleIdentifier: bundleIdentifier)
                .first {
                    $0.processIdentifier != currentProcessIdentifier
                }?
                .activate()
            Darwin.exit(0)
        }
        SensitiveFilePermissions.install()
        let s = AppState()
        let coordinator = RecordingCoordinator(state: s, settings: Settings())
        MeetScribeAppDelegate.coordinator = coordinator
        _state = StateObject(wrappedValue: s)
        _coordinator = StateObject(wrappedValue: coordinator)
        firstRun = !Settings().setupCompleted
        // LSUIElement apps can fall back to the generic icon in windows and
        // dialogs; pin the bundled icon explicitly.
        if let icns = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: icns) {
            NSApplication.shared.applicationIconImage = icon
        }
    }

    init(
        state: AppState,
        coordinator: RecordingCoordinator,
        firstRun: Bool = false
    ) {
        _state = StateObject(wrappedValue: state)
        _coordinator = StateObject(wrappedValue: coordinator)
        self.firstRun = firstRun
    }

    var body: some Scene {
        MenuBarExtra {
            if state.phase == .idle || state.phase == .stopping {
                Button("Record computer + microphone") {
                    Task {
                        await coordinator.startRecording(
                            audioMode: .microphoneAndSystem)
                    }
                }
                Button("Record computer audio only") {
                    Task {
                        await coordinator.startRecording(
                            audioMode: .systemOnly)
                    }
                }
            }
            ForEach(state.activeRecordings) { recording in
                switch recording.phase {
                case .idle:
                    EmptyView()
                case .starting:
                    Button("Cancel recording startup: \(recording.name)") {
                        Task { await coordinator.stopRecording(id: recording.id) }
                    }
                case .recording:
                    let elapsed = TranscriptFormatter.hms(Double(recording.elapsedSeconds))
                    Button("Stop recording \(recording.name) (\(elapsed))") {
                        Task { await coordinator.stopRecording(id: recording.id) }
                    }
                case .stopping:
                    Text("Saving \(recording.name)…")
                }
            }
            if state.silenceAutoStopDeadline != nil {
                Button("Keep recording (no meeting audio, stopping soon)") {
                    coordinator.keepRecording()
                }
            }
            if state.transcribingCount > 0 {
                Text(state.transcribingCount == 1 ? "Transcribing 1 recording…"
                                                  : "Transcribing \(state.transcribingCount) recordings…")
            }
            if state.publishingCount > 0 {
                Text(state.publishingCount == 1 ? "Publishing 1 recording…"
                                                : "Publishing \(state.publishingCount) recordings…")
            }
            if let warning = state.captureWarning {
                Divider()
                Text("Warning: \(warning)").font(.caption)
                Button("Dismiss recording warning") { coordinator.dismissCaptureWarning() }
            }
            if let err = state.lastError {
                Divider()
                Text("Warning: \(err)").font(.caption)
                Button("Clear warning") { coordinator.clearError() }
                if state.showPermissionHelp {
                    Button("Open Screen Recording settings") {
                        openPrivacyPane("Privacy_ScreenCapture")
                    }
                    Button("Open Microphone settings") {
                        openPrivacyPane("Privacy_Microphone")
                    }
                }
            }
            if !state.menuMeetingPrompts.isEmpty {
                Divider()
                Menu("Detected meetings") {
                    ForEach(state.menuMeetingPrompts) { meeting in
                        Menu("Record \(meeting.appName.capitalized)") {
                            ForEach(RecordingAudioMode.allCases) { mode in
                                Button(mode.displayName) {
                                    Task {
                                        await coordinator.startRecording(
                                            trigger: .meetingPrompt,
                                            meeting: meeting,
                                            audioMode: mode)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            Divider()
            if !state.menuRecordings.isEmpty {
                Menu("Recent recordings") {
                    ForEach(state.menuRecordings) { record in
                        // From the record: the menu redraws every second while
                        // recording, and a session would read the manifest again.
                        let audio = record.assetDir.appendingPathComponent("audio.m4a")
                        Menu(menuTitle(record)) {
                            Button("Open transcript") {
                                withCurrent(record) {
                                    state.recordingBrowserSelection = $0.noteURL
                                    openRecordingBrowser()
                                }
                            }
                                .disabled(!record.hasTranscript)
                            Button("Copy summary") {
                                withCurrent(record) { copy($0, \.shareText) }
                            }
                                .disabled(!record.hasTranscript)
                            Button("Copy transcript") {
                                withCurrent(record) { copy($0, \.transcriptText) }
                            }
                                .disabled(!record.hasTranscript)
                            if !record.hasTranscript {
                                Button("Retry transcription") {
                                    withCurrent(record) {
                                        guard !$0.hasTranscript else { return }
                                        coordinator.retryTranscription(note: $0.noteURL)
                                    }
                                }
                            }
                            if record.needsTranscriptProcessing,
                               Settings().agentConfiguration.provider != .disabled
                            {
                                Button("Retry transcript agent") {
                                    withCurrent(record) {
                                        guard $0.needsTranscriptProcessing else { return }
                                        coordinator.retryTranscriptProcessing(note: $0.noteURL)
                                    }
                                }
                            }
                            if record.hasTranscript,
                               Settings().destinationConfiguration.hasEnabledDestination
                            {
                                Button(record.hasPublicationFailure ? "Retry failed exports" : "Publish again") {
                                    withCurrent(record) {
                                        coordinator.retryPublication(note: $0.noteURL)
                                    }
                                }
                            }
                            Button("Play audio") {
                                withCurrent(record) {
                                    NSWorkspace.shared.open(
                                        RecordingSession(existingNote: $0.noteURL).mixURL)
                                }
                            }
                                .disabled(!FileManager.default.fileExists(atPath: audio.path))
                            Button("Show in Finder") {
                                withCurrent(record) {
                                    NSWorkspace.shared.activateFileViewerSelecting([
                                        $0.hasTranscript ? $0.noteURL : $0.assetDir
                                    ])
                                }
                            }
                            Divider()
                            Button("Move recording to Trash") {
                                withCurrent(record) { coordinator.moveToTrash($0) }
                            }
                        }
                    }
                }
            }
            Button("Browse recordings…") {
                state.recordingBrowserSelection = nil
                openRecordingBrowser()
            }
            Button("Search transcripts…") {
                state.recordingBrowserSearchRequested = true
                openRecordingBrowser()
            }
            Button("Open recordings folder") { NSWorkspace.shared.open(Settings().outputFolder) }
            Divider()
            Button("Setup assistant…") {
                openWindow(id: "setup")
                NSApp.activate(ignoringOtherApps: true)
            }
            SettingsLink { Text("Settings…") }
            if state.isQuitting {
                Text("Quitting  -  waiting for background work…")
            } else {
                Button(quitLabel) {
                    // Don't lose an in-flight recording or transcription: stop,
                    // wait for pending work (bounded), then exit.
                    state.isQuitting = true
                    Task { await coordinator.quitAfterPendingWork() }
                }.keyboardShortcut("q")
            }
        } label: {
            Image(systemName: iconName)
                .accessibilityLabel(menuBarAccessibilityLabel)
        }
        SwiftUI.Settings { SettingsView() }
        Window("Recordings", id: "recordings") {
            RecordingsView(
                state: state,
                onRetryTranscription: coordinator.retryTranscription,
                onRetryProcessing: coordinator.retryTranscriptProcessing,
                onRetryPublication: coordinator.retryPublication,
                onMoveToTrash: { record, onFailure in
                    withCurrent(record) { coordinator.moveToTrash($0, onFailure: onFailure) }
                })
        }
            .defaultSize(width: 1080, height: 720)
        Window("MeetScribe Setup", id: "setup") { SetupView() }
            .windowResizability(.contentSize)
            .defaultLaunchBehavior(firstRun ? .presented : .suppressed)
            .restorationBehavior(.disabled)
    }

    private var quitLabel: String {
        state.transcribingCount > 0 || state.publishingCount > 0
            ? "Quit (will wait for background work)"
            : "Quit MeetScribe"
    }

    private func withCurrent(_ record: RecordingRecord, _ action: (RecordingRecord) -> Void) {
        guard let current = state.currentRecording(record) else {
            coordinator.refreshRecent()
            return
        }
        action(current)
    }

    private func copy(_ record: RecordingRecord, _ text: KeyPath<TranscriptDocument, String?>) {
        guard let document = try? TranscriptDocument.load(from: record.noteURL),
              let text = document[keyPath: text]
        else {
            // Nothing to copy: the clipboard still holds its previous content.
            NSSound.beep()
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func menuTitle(_ record: RecordingRecord) -> String {
        let title = TranscriptDocument.title(from: record.basename)
        guard let date = record.manifest?.startedAt else { return title }
        return title + ", " + date.formatted(.dateTime.day().month(.abbreviated))
    }

    private func openRecordingBrowser() {
        openWindow(id: "recordings")
        NSApp.activate(ignoringOtherApps: true)
    }

    private func openPrivacyPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    private var iconName: String {
        switch state.phase {
        case .recording:
            return state.captureWarning == nil ? "record.circle.fill" : "exclamationmark.triangle.fill"
        case .starting, .stopping: return "hourglass"
        case .idle:
            if state.transcribingCount > 0 || state.publishingCount > 0 { return "hourglass" }
            // Visible even when notifications are off or were missed.
            return state.lastError == nil ? "waveform" : "exclamationmark.triangle"
        }
    }

    private var menuBarAccessibilityLabel: String {
        switch state.phase {
        case .idle:
            if state.transcribingCount > 0 { "MeetScribe transcribing" }
            else if state.publishingCount > 0 { "MeetScribe publishing" }
            else if state.lastError != nil { "MeetScribe idle, with a warning" }
            else { "MeetScribe idle" }
        case .starting: "MeetScribe starting recording"
        case .recording:
            state.captureWarning == nil
                ? "MeetScribe recording" : "MeetScribe recording, with a problem"
        case .stopping: "MeetScribe stopping recording"
        }
    }

}

/// Finalizes an in-progress recording when macOS asks the app to quit (logout,
/// restart, shutdown, an installer). The menu's Quit item already stops first;
/// this covers every other termination path.
@MainActor
final class MeetScribeAppDelegate: NSObject, NSApplicationDelegate {
    static weak var coordinator: RecordingCoordinator?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let coordinator = Self.coordinator, coordinator.hasActiveRecording else {
            return .terminateNow
        }
        Task { @MainActor in
            await coordinator.finishRecordingForTermination()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
