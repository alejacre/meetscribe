import Foundation
import AppKit

@MainActor
final class RecordingCoordinator: ObservableObject {
    static let meetingSilenceAutoStopMinutes = 5
    static let meetingSilenceAutoStopInterval =
        TimeInterval(meetingSilenceAutoStopMinutes * 60)
    /// How long before a silence auto-stop the "Still recording?" prompt appears.
    static let silenceWarningLeadTime: TimeInterval = 60
    /// A capture problem lasting this long is surfaced during the recording.
    static let captureStallInterval: TimeInterval = 30
    /// A recording with no linked meeting that hears nothing for this long is
    /// probably capturing the wrong source.
    static let silentCaptureInterval: TimeInterval = 180
    static let defaultCaptureRestartDelays: [TimeInterval] = [1, 3, 10]

    struct CaptureProblem: Equatable {
        enum Kind: Hashable { case writeFailed, microphoneStalled, silent }
        let kind: Kind
        let message: String
    }

    let state: AppState
    let notifier: Notifier
    let detector: MeetingDetector
    private var recorder: (any AudioRecording)?
    private var session: RecordingSession?
    private var detectedMeetings: [String: DetectedMeeting] = [:]
    private var settings: Settings
    private var elapsedTimer: Timer?
    private var processingRetryTimer: Timer?
    /// Automatic agent retries started per recording since launch. Counted
    /// here, not in the manifest, so retries that throw before writing the
    /// manifest are bounded too.
    private var automaticRetryCounts: [String: Int] = [:]
    private var sleepActivity: NSObjectProtocol?
    private var hotKey: HotKey?
    private var stopRequestedDuringStart = false
    private let recorderFactory: () -> any AudioRecording
    private let mixer: (RecordingSession) async throws -> Void
    private let backgroundWork: RecordingBackgroundWorkController
    private let silenceAutoStopInterval: TimeInterval
    private let captureRestartDelays: [TimeInterval]
    private var keepRecordingRequestedAt: Date?
    private var notifiedCaptureProblems: Set<CaptureProblem.Kind> = []
    private var currentCaptureProblem: CaptureProblem.Kind?
    /// Dismissed by the user; shown again only if it clears and comes back.
    private var dismissedCaptureProblem: CaptureProblem.Kind?
    private var scannedRecordings: [RecordingRecord]?
    /// Serializes library scans, retention, and launch recovery off the main thread.
    private let libraryQueue = DispatchQueue(label: "meetscribe.library", qos: .utility)
    private var refreshGeneration = 0
    private var folderWatcher: LibraryFolderWatcher?
    private var menuObservers: [any NSObjectProtocol] = []

    static let hotKeySettingChanged = Notification.Name("meetscribe.hotKeySettingChanged")
    /// How often failed transcript agent runs are retried without the user asking.
    static let automaticProcessingRetryInterval: TimeInterval = 60 * 60
    static let maxAutomaticRetriesPerLaunch = 5

    init(
        state: AppState,
        settings: Settings = Settings(),
        notifier: Notifier = Notifier(),
        detector: MeetingDetector? = nil,
        recorderFactory: @escaping () -> any AudioRecording = { AudioRecorder() },
        mixer: @escaping (RecordingSession) async throws -> Void = { try await AudioRecorder.mix(session: $0) },
        transcriptionRunner: RecordingTranscriptionRunner = .live,
        processingRunner: RecordingTranscriptProcessingRunner = .live,
        publicationRunner: RecordingPublicationRunner = .live,
        silenceAutoStopInterval: TimeInterval = RecordingCoordinator.meetingSilenceAutoStopInterval,
        captureRestartDelays: [TimeInterval] = RecordingCoordinator.defaultCaptureRestartDelays,
        enableSystemIntegrations: Bool = true
    ) {
        self.state = state
        self.settings = settings
        self.notifier = notifier
        self.recorderFactory = recorderFactory
        self.mixer = mixer
        self.silenceAutoStopInterval = silenceAutoStopInterval
        self.captureRestartDelays = captureRestartDelays
        self.backgroundWork = RecordingBackgroundWorkController(
            state: state,
            notifier: notifier,
            transcriptionRunner: transcriptionRunner,
            processingRunner: processingRunner,
            publicationRunner: publicationRunner)
        self.detector = detector ?? MeetingDetector(appDefinitions: {
            Dictionary(uniqueKeysWithValues: settings.meetingRules.map {
                ($0.bundleID, $0.appName)
            })
        })
        backgroundWork.onRecordingsChanged = { [weak self] in
            self?.refreshRecent()
        }
        notifier.isEnabled = enableSystemIntegrations
        if enableSystemIntegrations { notifier.configure() }
        // First-run users grant notifications in the wizard; only ask here once setup
        // is done (and the wizard has had its chance to sequence the prompt).
        if enableSystemIntegrations, settings.setupCompleted {
            Task { await Permissions.requestNotifications() }
        }
        notifier.onRecordAction = { [weak self] bundleID, audioMode in
            Task { @MainActor in
                guard let self,
                      let bundleID,
                      let meeting = self.detectedMeetings[bundleID]
                else {
                    return
                }
                await self.startRecording(
                    trigger: .meetingPrompt,
                    meeting: meeting,
                    audioMode: audioMode)
            }
        }
        notifier.onKeepRecordingAction = { [weak self] in
            Task { @MainActor in self?.keepRecording() }
        }
        notifier.onRetryAction = { [weak self] note in
            Task { @MainActor in self?.retryTranscription(note: note) }
        }
        self.detector.onMeetingStart = { [weak self] meeting in
            Task { @MainActor in
                guard let self else { return }
                self.detectedMeetings[meeting.bundleID] = meeting
                guard case .idle = self.state.phase else { return }
                let policy = self.settings.meetingRules
                    .first { $0.bundleID == meeting.bundleID }?.policy ?? .ignore
                guard policy != .ignore else { return }
                switch policy {
                case .ignore:
                    break
                case .ask:
                    if !self.state.pendingMeetingPrompts.contains(meeting) {
                        self.state.pendingMeetingPrompts.append(meeting)
                    }
                    self.notifier.notify(
                        title: "Meeting detected: \(meeting.appName)",
                        body: "Choose which audio sources to record.",
                        category: "MEETING_START",
                        userInfo: ["meetingBundleID": meeting.bundleID])
                case .automatic:
                    self.notifier.notify(
                        title: "Meeting detected: \(meeting.appName)",
                        body: "Starting automatic recording.",
                        category: "INFO")
                    await self.startRecording(trigger: .meetingAutomatic, meeting: meeting)
                }
            }
        }
        self.detector.onMeetingEnd = { [weak self] meeting in
            Task { @MainActor in
                guard let self else { return }
                self.detectedMeetings.removeValue(forKey: meeting.bundleID)
                self.state.pendingMeetingPrompts.removeAll { $0.bundleID == meeting.bundleID }
                guard self.session?.sourceBundleID == meeting.bundleID,
                      self.state.phase == .starting || self.state.phase == .recording
                else { return }
                self.notifier.notify(title: "Meeting ended",
                                     body: "Recording stopped  -  transcribing in background.",
                                     category: "INFO")
                await self.stopRecording()
            }
        }
        if enableSystemIntegrations {
            self.detector.startPolling()
            hotKey = HotKey { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    switch self.state.phase {
                    case .idle: await self.startRecording(trigger: .hotKey)
                    case .starting, .recording: await self.stopRecording()
                    case .stopping: break
                    }
                }
            }
            startLibraryAndMenuObservers()
            applyHotKeySetting()
            NotificationCenter.default.addObserver(forName: Self.hotKeySettingChanged,
                                                   object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.applyHotKeySetting() }
            }
        }
        refreshRecent()
        if enableSystemIntegrations {
            Task { @MainActor [weak self] in
                await self?.recoverInterruptedRecordings()
                await self?.resumePendingPublications()
                await self?.retryFailedTranscriptProcessing()
            }
            let retryTimer = Timer(
                timeInterval: Self.automaticProcessingRetryInterval,
                repeats: true
            ) { [weak self] _ in
                Task { @MainActor in await self?.retryFailedTranscriptProcessing() }
            }
            RunLoop.main.add(retryTimer, forMode: .common)
            processingRetryTimer = retryTimer
        }
    }

    private func startLibraryAndMenuObservers() {
        let watcher = LibraryFolderWatcher { [weak self] in self?.refreshRecent() }
        watcher.watch(root: settings.outputFolder)
        folderWatcher = watcher
        let center = NotificationCenter.default
        menuObservers = [
            center.addObserver(
                forName: Settings.outputFolderChanged, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.folderWatcher?.watch(root: self.settings.outputFolder)
                    self.refreshRecent()
                }
            },
            // Delivered synchronously on the main thread: the menu must be
            // frozen before its next update.
            center.addObserver(
                forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.state.isMenuOpen = true }
            },
            center.addObserver(
                forName: NSMenu.didEndTrackingNotification, object: nil, queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.state.isMenuOpen = false }
            },
        ]
    }

    private func applyHotKeySetting() {
        if settings.hotKeyEnabled {
            do { try hotKey?.register() }
            catch { state.lastError = error.localizedDescription }
        } else {
            hotKey?.unregister()
        }
    }

    func startRecording(
        trigger: RecordingTriggerKind = .manual,
        meeting: DetectedMeeting? = nil,
        audioMode: RecordingAudioMode? = nil
    ) async {
        guard case .idle = state.phase else { return }
        let selectedAudioMode = audioMode ?? settings.recordingAudioMode
        let associatedMeeting = meeting ?? inferredMeeting(for: trigger)
        if let associatedMeeting {
            state.pendingMeetingPrompts.removeAll {
                $0.bundleID == associatedMeeting.bundleID
            }
        }
        state.phase = .starting
        stopRequestedDuringStart = false
        let s = RecordingSession(
            root: settings.outputFolder,
            start: Date(),
            appName: associatedMeeting?.appName,
            bundleID: associatedMeeting?.bundleID,
            trigger: trigger)
        let r = recorderFactory()
        recorder = r
        session = s
        r.onStreamDied = { [weak self, weak r] error in
            Task { @MainActor in
                guard let self, let r, case .recording = self.state.phase, self.recorder === r else { return }
                await self.restartCapture(r, session: s, after: error)
            }
        }
        do {
            try await r.start(
                session: s,
                targetBundleID: associatedMeeting?.bundleID,
                audioMode: selectedAudioMode)
            state.phase = .recording
            if stopRequestedDuringStart {
                await stopRecording()
                return
            }
            state.elapsedSeconds = 0
            state.silenceAutoStopDeadline = nil
            keepRecordingRequestedAt = nil
            notifiedCaptureProblems = []
            currentCaptureProblem = nil
            dismissedCaptureProblem = nil
            state.captureWarning = nil
            state.lastError = r.sourceWarning
            state.showPermissionHelp = false
            // .common mode: keep ticking while the menu is open (menu tracking pauses default-mode timers)
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    await self?.handleRecordingTimerTick(at: Date())
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            elapsedTimer = timer
            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled],
                reason: "MeetScribe is recording a meeting")
            notifier.notify(title: "Recording started",
                            body: r.sourceWarning
                                ?? recordingStartedMessage(
                                    meeting: associatedMeeting,
                                    audioMode: selectedAudioMode),
                            category: "INFO",
                            userInfo: ["recording": s.basename])
        } catch {
            recorder = nil
            session = nil
            stopRequestedDuringStart = false
            state.phase = .idle
            s.removeAssetDirectoryIfEmpty()
            state.lastError = "Could not start recording: \(error.localizedDescription)"
            // SCShareableContent fails without the Screen Recording grant; surface
            // a deep link to the right Privacy pane instead of a dead-end error.
            state.showPermissionHelp = (error as NSError).domain == "com.apple.ScreenCaptureKit.SCStreamErrorDomain"
                || error.localizedDescription.localizedCaseInsensitiveContains("permission")
                || error.localizedDescription.contains("No display found")
            notifier.notify(title: "Recording failed to start",
                            body: error.localizedDescription, category: "INFO")
        }
    }

    private func recordingStartedMessage(
        meeting: DetectedMeeting?,
        audioMode: RecordingAudioMode
    ) -> String {
        let source = audioMode == .systemOnly
            ? "Computer audio only."
            : "Computer and microphone audio."
        guard meeting != nil else { return source }
        return source + " Recording stops after "
            + "\(Self.meetingSilenceAutoStopMinutes) minutes without meeting audio."
    }

    /// The capture stream died (display sleep, device change, permission
    /// hiccup). Try a fresh stream that keeps writing to the same tracks; the
    /// gap is filled with silence. Give up after a bounded number of attempts,
    /// then finalize what was captured and transcribe it.
    private func restartCapture(
        _ r: any AudioRecording,
        session s: RecordingSession,
        after error: Error
    ) async {
        var lastError = error
        for delay in captureRestartDelays {
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard state.phase == .recording, recorder === r else { return }
            do {
                try await r.restart()
                notifier.notify(
                    title: "Recording resumed",
                    body: "Audio capture was interrupted and restarted. "
                        + "The gap is kept as silence.",
                    category: "INFO",
                    userInfo: ["recording": s.basename])
                return
            } catch {
                lastError = error
            }
        }
        guard state.phase == .recording, recorder === r else { return }
        notifier.notify(
            title: "Recording interrupted",
            body: "Capture could not be restarted. Audio saved up to this point "
                + "is being transcribed.",
            category: "INFO",
            userInfo: ["recording": s.basename])
        await stopRecording()
        let message = "Recording interrupted and could not be restarted: "
            + lastError.localizedDescription
        state.lastError = [state.lastError, message].compactMap { $0 }.joined(separator: " ")
    }

    /// "Keep recording" from the silence warning: treat now as activity.
    func keepRecording(at now: Date = Date()) {
        guard state.phase == .recording else { return }
        keepRecordingRequestedAt = now
        state.silenceAutoStopDeadline = nil
    }

    static func captureProblem(
        health: CaptureHealth,
        recordingStart: Date,
        now: Date,
        warnsWhenSilent: Bool = false
    ) -> CaptureProblem? {
        if let error = health.lastWriteError,
           let at = health.lastWriteErrorAt,
           now.timeIntervalSince(at) < captureStallInterval
        {
            return CaptureProblem(
                kind: .writeFailed,
                message: "Recording problem: audio could not be saved (\(error)).")
        }
        if health.capturesMicrophone,
           now.timeIntervalSince(health.lastMicrophoneBufferAt ?? recordingStart)
            >= captureStallInterval
        {
            return CaptureProblem(
                kind: .microphoneStalled,
                message: "Recording problem: no microphone audio received for "
                    + "\(Int(captureStallInterval)) seconds. Check the input device; "
                    + "computer audio is still being recorded.")
        }
        if warnsWhenSilent,
           now.timeIntervalSince(health.lastSoundAt ?? recordingStart) >= silentCaptureInterval
        {
            return CaptureProblem(
                kind: .silent,
                message: "Recording problem: nothing heard for "
                    + "\(Int(silentCaptureInterval / 60)) minutes. "
                    + (health.capturesMicrophone
                        ? "Check the microphone and that the meeting plays on this Mac."
                        : "The microphone is off and this Mac is playing no audio."))
        }
        return nil
    }

    private func surfaceCaptureProblems(
        _ recorder: any AudioRecording,
        session: RecordingSession,
        now: Date
    ) {
        guard let problem = Self.captureProblem(
            health: recorder.captureHealth,
            recordingStart: session.start,
            now: now,
            // Meeting-linked recordings already warn and stop on silence.
            warnsWhenSilent: session.sourceBundleID == nil)
        else {
            if state.captureWarning != nil { state.captureWarning = nil }
            dismissedCaptureProblem = nil
            return
        }
        let warning = dismissedCaptureProblem == problem.kind ? nil : problem.message
        if state.captureWarning != warning { state.captureWarning = warning }
        currentCaptureProblem = problem.kind
        // One notification per kind per recording; the menu keeps showing it.
        if notifiedCaptureProblems.insert(problem.kind).inserted {
            notifier.notify(
                title: "Recording problem",
                body: problem.message,
                category: "INFO",
                userInfo: ["recording": session.basename])
        }
    }

    func dismissCaptureWarning() {
        dismissedCaptureProblem = currentCaptureProblem
        state.captureWarning = nil
    }

    func handleRecordingTimerTick(at now: Date) async {
        guard state.phase == .recording,
              let recorder,
              let session
        else {
            return
        }
        state.elapsedSeconds = Int(now.timeIntervalSince(session.start))
        surfaceCaptureProblems(recorder, session: session, now: now)
        guard session.sourceBundleID != nil else { return }
        // Your own voice counts: a meeting where only you are talking is not over.
        let lastActivity = [
            recorder.lastMeetingAudioActivityAt,
            recorder.captureHealth.lastMicrophoneActivityAt,
            keepRecordingRequestedAt,
            session.start,
        ].compactMap { $0 }.max() ?? session.start
        let silence = now.timeIntervalSince(lastActivity)
        guard silence >= silenceAutoStopInterval else {
            let warnAt = silenceAutoStopInterval - Self.silenceWarningLeadTime
            if warnAt > 0, silence >= warnAt {
                let deadline = lastActivity.addingTimeInterval(silenceAutoStopInterval)
                if state.silenceAutoStopDeadline != deadline {
                    state.silenceAutoStopDeadline = deadline
                    notifier.notify(
                        title: "Still recording?",
                        body: "No meeting audio for \(Int(silence / 60)) minutes. "
                            + "Recording stops in \(Int(Self.silenceWarningLeadTime)) seconds.",
                        category: Notifier.stillRecordingCategory,
                        userInfo: ["recording": session.basename])
                }
            } else {
                state.silenceAutoStopDeadline = nil
            }
            return
        }
        await stopRecording()
        notifier.notify(
            title: "Meeting appears to have ended",
            body: "No meeting audio for "
                + "\(Self.meetingSilenceAutoStopMinutes) minutes. Recording stopped.",
            category: "INFO")
    }

    func stopRecording() async {
        if case .starting = state.phase {
            stopRequestedDuringStart = true
            return
        }
        guard case .recording = state.phase, let r = recorder, let s = session else { return }
        state.phase = .stopping
        state.silenceAutoStopDeadline = nil
        state.captureWarning = nil
        keepRecordingRequestedAt = nil
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        if let activity = sleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
            sleepActivity = nil
        }
        do {
            try await r.stop()
            if let warning = r.sourceWarning { state.lastError = warning }
            // The combined file is only for playback; transcription reads the
            // separate tracks, so a mix failure must not block it.
            do {
                try await mixer(s)
            } catch {
                let warning = "Could not create the combined audio file "
                    + "(\(error.localizedDescription)); transcribing the separate tracks."
                state.lastError = [state.lastError, warning].compactMap { $0 }
                    .joined(separator: " ")
            }
            try RecordingManifestStore.update(at: s.manifestURL) { manifest in
                manifest.endedAt = Date()
                manifest.lifecycle = .recorded
            }
            notifier.notify(title: "Recording saved",
                            body: "Transcribing in background…",
                            category: "INFO", userInfo: ["notePath": s.noteURL.path])
            transcribeInBackground(session: s)
        } catch {
            state.lastError = RecordingBackgroundWorkController.failureDescription(
                error,
                session: s,
                endedAt: Date(),
                stage: .capture)
            notifier.notify(title: "Recording failed", body: "Audio may be recoverable in Recent recordings.",
                            category: "TRANSCRIBE_FAILED", userInfo: ["notePath": s.noteURL.path])
        }
        recorder = nil
        session = nil
        stopRequestedDuringStart = false
        state.phase = .idle
        refreshRecent()
    }

    private func inferredMeeting(
        for trigger: RecordingTriggerKind
    ) -> DetectedMeeting? {
        switch trigger {
        case .manual, .hotKey:
            let eligibleMeetings = detectedMeetings.values.filter { meeting in
                settings.meetingRules
                    .first { $0.bundleID == meeting.bundleID }?
                    .policy != .ignore
            }
            guard eligibleMeetings.count == 1 else { return nil }
            return eligibleMeetings.first
        case .meetingPrompt, .meetingAutomatic:
            return nil
        }
    }

    /// Runs Whisper and optional transcript processing off the main actor; the app stays usable
    /// (and can record again) while transcription runs.
    func transcribeInBackground(session s: RecordingSession) {
        backgroundWork.transcribe(
            session: s,
            configuration: RecordingTranscriptionConfiguration(
                mlxWhisperPath: settings.mlxWhisperPath,
                whisperModel: settings.whisperModel,
                agentConfiguration: settings.agentConfiguration,
                retentionConfiguration: settings.retentionConfiguration),
            destinationConfiguration: settings.destinationConfiguration)
    }

    func publishInBackground(
        session s: RecordingSession,
        configuration: DestinationConfiguration? = nil
    ) {
        let selectedConfiguration = configuration ?? settings.destinationConfiguration
        backgroundWork.publish(
            session: s,
            configuration: selectedConfiguration)
    }

    func retryPublication(note: URL) {
        publishInBackground(session: RecordingSession(existingNote: note))
    }

    private func resumePendingPublications() async {
        let configuration = settings.destinationConfiguration
        guard configuration.hasEnabledDestination else { return }
        let root = settings.outputFolder
        let pending: [URL]
        do {
            pending = try await onLibraryQueue {
                try RecordingLibrary.recordings(root: root, limit: nil)
                    .filter { recording in
                        recording.hasTranscript
                            && PublicationService.needsResume(
                                session: RecordingSession(existingNote: recording.noteURL),
                                configuration: configuration)
                    }
                    .map(\.noteURL)
            }
        } catch {
            state.lastError = "Could not recover recordings: \(error.localizedDescription)"
            return
        }
        for note in pending {
            publishInBackground(
                session: RecordingSession(existingNote: note),
                configuration: configuration)
        }
    }

    /// Retries transcript agent runs that failed (an expired login, a
    /// temporary outage) at launch and every hour, up to the library's
    /// attempt cap, so a failure does not wait for a manual retry.
    func retryFailedTranscriptProcessing() async {
        guard settings.agentConfiguration.provider != .disabled else { return }
        let root = settings.outputFolder
        let busyBefore = backgroundWork.activeAssetPaths
        let records: [RecordingRecord]
        do {
            records = try await onLibraryQueue {
                try RecordingLibrary.recordings(root: root, limit: nil)
            }
        } catch {
            state.lastError = "Could not recover recordings: \(error.localizedDescription)"
            return
        }
        // A job that finished during the scan was seen with its old manifest,
        // so recordings busy before or after the scan are both skipped.
        var busy = busyBefore.union(backgroundWork.activeAssetPaths)
        if let active = session?.assetDir.standardizedFileURL.path { busy.insert(active) }
        for note in RecordingLibrary.automaticProcessingRetries(records, excluding: busy) {
            let key = RecordingSession(existingNote: note).assetDir.standardizedFileURL.path
            let count = automaticRetryCounts[key, default: 0]
            guard count < Self.maxAutomaticRetriesPerLaunch,
                  FileManager.default.fileExists(atPath: note.path)
            else { continue }
            automaticRetryCounts[key] = count + 1
            retryTranscriptProcessing(note: note)
        }
    }

    /// Launch recovery: finalize recordings a crash or forced quit left in
    /// `recording`/`transcribing`, queue the ones with usable audio, and mark
    /// the rest failed with a reason.
    func recoverInterruptedRecordings() async {
        let root = settings.outputFolder
        let active = Set([session?.assetDir.standardizedFileURL.path].compactMap { $0 })
        let outcome: RecordingRecovery.Outcome
        do {
            outcome = try await onLibraryQueue {
                try RecordingRecovery.recover(root: root, excluding: active)
            }
        } catch {
            state.lastError = "Could not recover recordings: \(error.localizedDescription)"
            return
        }
        for note in outcome.queued {
            let recovered = RecordingSession(existingNote: note)
            guard !backgroundWork.isWorking(on: recovered.assetDir) else { continue }
            do { try await mixer(recovered) } catch {
                NSLog("MeetScribe: could not mix recovered recording: %@", error.localizedDescription)
            }
            transcribeInBackground(session: recovered)
        }
        if !outcome.queued.isEmpty {
            notifier.notify(
                title: "Recovered interrupted recording",
                body: outcome.queued.count == 1
                    ? "Transcribing 1 recording that was interrupted."
                    : "Transcribing \(outcome.queued.count) recordings that were interrupted.",
                category: "INFO")
        }
        if !outcome.failed.isEmpty {
            let message = outcome.failed.count == 1
                ? "1 interrupted recording could not be recovered; see Recent recordings."
                : "\(outcome.failed.count) interrupted recordings could not be recovered; see Recent recordings."
            state.lastError = [state.lastError, message].compactMap { $0 }.joined(separator: " ")
            notifier.notify(
                title: "Recording could not be recovered",
                body: message,
                category: "INFO")
        }
        refreshRecent()
    }

    var hasActiveRecording: Bool {
        state.phase == .starting || state.phase == .recording || state.phase == .stopping
    }

    /// System-initiated quit (logout, restart, update): close the capture
    /// files and convert them so the recording is complete. Transcription is
    /// resumed by launch recovery.
    func finishRecordingForTermination(timeout: TimeInterval = 30) async {
        if state.phase == .starting || state.phase == .recording { await stopRecording() }
        let deadline = Date().addingTimeInterval(timeout)
        while state.phase != .idle, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Quit path: stop a live recording, then wait for in-flight transcriptions
    /// (bounded courtesy wait) before terminating.
    func quitAfterPendingWork() async {
        if state.phase == .starting || state.phase == .recording { await stopRecording() }
        let stopDeadline = Date().addingTimeInterval(30)
        while state.phase != .idle, Date() < stopDeadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let deadline = Date().addingTimeInterval(300)
        while state.transcribingCount > 0 || state.publishingCount > 0, Date() < deadline {
            try? await Task.sleep(for: .seconds(1))
        }
        NSApplication.shared.terminate(nil)
    }

    func retryTranscription(note: URL) {
        let retry = RecordingSession(existingNote: note)
        guard !isRecordingInProgress(retry.assetDir) else { return }
        transcribeInBackground(session: retry)
    }

    /// The live capture files belong to the recorder until stop finalizes
    /// them; transcribing or trashing them early would lose audio.
    private func isRecordingInProgress(_ assetDirectory: URL) -> Bool {
        guard state.phase != .idle,
              let active = session,
              active.assetDir.standardizedFileURL == assetDirectory.standardizedFileURL
        else { return false }
        state.lastError = "This meeting is still being recorded. Stop the recording first."
        return true
    }

    func retryTranscriptProcessing(note: URL) {
        let session = RecordingSession(existingNote: note)
        backgroundWork.processTranscript(
            session: session,
            configuration: RecordingTranscriptionConfiguration(
                mlxWhisperPath: settings.mlxWhisperPath,
                whisperModel: settings.whisperModel,
                agentConfiguration: settings.agentConfiguration,
                retentionConfiguration: settings.retentionConfiguration),
            destinationConfiguration: settings.destinationConfiguration)
    }

    func moveToTrash(
        _ recording: RecordingRecord,
        onFailure: @escaping @MainActor (String) -> Void = { _ in }
    ) {
        func fail(_ reason: String) {
            state.lastError = reason
            onFailure(reason)
        }
        guard !isRecordingInProgress(recording.assetDir) else {
            if let reason = state.lastError { onFailure(reason) }
            return
        }
        guard !backgroundWork.isWorking(on: recording.assetDir) else {
            fail("Wait for transcription or publishing to finish before moving this recording to Trash.")
            return
        }
        var items = [recording.assetDir]
        if recording.hasTranscript { items.append(recording.noteURL) }
        NSWorkspace.shared.recycle(items) { [weak self] _, error in
            Task { @MainActor in
                if let error {
                    let reason = "Could not move recording to Trash: \(error.localizedDescription)"
                    self?.state.lastError = reason
                    onFailure(reason)
                }
                self?.refreshRecent()
            }
        }
    }

    func clearError() {
        backgroundWork.clearError()
        state.showPermissionHelp = false
    }

    func recordTranscriptionFailure(_ description: String, for key: String) {
        backgroundWork.recordTranscriptionFailure(description, for: key)
    }

    func clearTranscriptionFailure(for key: String) {
        backgroundWork.clearTranscriptionFailure(for: key)
    }

    /// Scans the library and applies age-based retention off the main thread;
    /// results from an older scan never overwrite a newer one.
    func refreshRecent() {
        refreshGeneration += 1
        let generation = refreshGeneration
        let root = settings.outputFolder
        let retention = settings.retentionConfiguration
        let destinations = settings.destinationConfiguration
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let (recordings, retentionError) = try await self.onLibraryQueue {
                    let recordings = try RecordingLibrary.recordings(root: root, limit: nil)
                    var retentionError: String?
                    do {
                        try RetentionService.applyAgePolicies(
                            recordings: recordings,
                            configuration: retention,
                            destinationConfiguration: destinations)
                    } catch {
                        retentionError = "Retention cleanup failed: \(error.localizedDescription)"
                    }
                    return (recordings, retentionError)
                }
                guard generation == self.refreshGeneration else { return }
                if let retentionError, self.state.lastError?.contains(retentionError) != true {
                    self.state.lastError = [self.state.lastError, retentionError]
                        .compactMap { $0 }.joined(separator: " ")
                }
                self.folderWatcher?.rearmIfNeeded()
                guard recordings != self.scannedRecordings else { return }
                self.scannedRecordings = recordings
                self.state.recentRecordings = Array(recordings.prefix(5))
                self.state.libraryRevision += 1
            } catch {
                let recoveryError = "Could not recover recordings: \(error.localizedDescription)"
                if let currentError = self.state.lastError,
                   !currentError.contains(recoveryError)
                {
                    self.state.lastError = "\(currentError) \(recoveryError)"
                } else {
                    self.state.lastError = recoveryError
                }
            }
        }
    }

    private func onLibraryQueue<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            libraryQueue.async {
                continuation.resume(with: Result { try work() })
            }
        }
    }

}
