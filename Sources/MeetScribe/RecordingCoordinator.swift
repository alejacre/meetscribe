import Foundation
import AppKit
import Synchronization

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
    /// A longer pause between two one-second ticks means the Mac was asleep.
    static let sleepGap: TimeInterval = 60
    static let defaultCaptureRestartDelays: [TimeInterval] = [1, 3, 10]
    /// Waits before starting again a meeting recording that could not start.
    static let defaultStartRetryDelays: [TimeInterval] = [3, 10, 30]
    static let lowDiskBytes: Int64 = 2_000_000_000
    static let diskCheckInterval: TimeInterval = 30

    struct CaptureProblem: Equatable {
        enum Kind: Hashable { case writeFailed, microphoneStalled, lowDisk, silent }
        let kind: Kind
        let message: String
    }

    /// One recording from its start until its files are closed. Each has its own
    /// capture stream and folder, so overlapping meetings do not affect each other.
    @MainActor
    private final class ActiveRecording {
        let recorder: any AudioRecording
        let session: RecordingSession
        let meeting: DetectedMeeting?
        let name: String
        var phase = AppPhase.starting
        var stopRequestedDuringStart = false
        /// Until its stream is closed macOS may refuse another one.
        var holdsCapture = true
        var elapsedSeconds = 0
        var lastTickAt: Date?
        var keepRequestedAt: Date?
        var silenceDeadline: Date?
        var captureWarning: String?
        var notifiedProblems: Set<CaptureProblem.Kind> = []
        var currentProblem: CaptureProblem.Kind?
        /// Dismissed by the user; shown again only if it clears and comes back.
        var dismissedProblem: CaptureProblem.Kind?
        var isRestarting = false
        /// The stream died while no restart could be launched for it yet.
        var unhandledStreamError: Error?

        init(
            recorder: any AudioRecording,
            session: RecordingSession,
            meeting: DetectedMeeting?,
            name: String
        ) {
            self.recorder = recorder
            self.session = session
            self.meeting = meeting
            self.name = name
        }

        /// Recording, or about to: false once it is on its way to stop.
        var isCapturing: Bool {
            phase == .recording || (phase == .starting && !stopRequestedDuringStart)
        }
    }

    /// A meeting whose capture could not start next to another recording.
    private struct WaitingMeeting {
        let meeting: DetectedMeeting
        let trigger: RecordingTriggerKind
        let audioMode: RecordingAudioMode
    }

    /// Folders of every recording started by this process. Launch recovery reads
    /// it from its own queue and must never touch them.
    private final class StartedRecordings: Sendable {
        private let storage = Mutex<Set<String>>([])
        var paths: Set<String> { storage.withLock { $0 } }
        func insert(_ session: RecordingSession) {
            let path = session.assetDir.standardizedFileURL.path
            storage.withLock { _ = $0.insert(path) }
        }
    }

    let state: AppState
    let notifier: Notifier
    let detector: MeetingDetector
    /// Oldest first.
    private var active: [ActiveRecording] = []
    private var waiting: [String: WaitingMeeting] = [:]
    /// Meetings whose recording could not start and will be tried again.
    private var startRetries: [String: UUID] = [:]
    private var freeBytes: Int64?
    private var diskCheckedAt: Date?
    private let startedRecordings = StartedRecordings()
    private var isTerminating = false
    private var startError: String?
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
    private let recorderFactory: () -> any AudioRecording
    private let mixer: (RecordingSession) async throws -> Void
    private let backgroundWork: RecordingBackgroundWorkController
    private let silenceAutoStopInterval: TimeInterval
    private let captureRestartDelays: [TimeInterval]
    private let startRetryDelays: [TimeInterval]
    private let freeSpace: (URL) -> Int64?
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
        settings: Settings,
        notifier: Notifier = Notifier(),
        detector: MeetingDetector? = nil,
        recorderFactory: @escaping () -> any AudioRecording = { AudioRecorder() },
        mixer: @escaping (RecordingSession) async throws -> Void = { try await AudioRecorder.mix(session: $0) },
        transcriptionRunner: RecordingTranscriptionRunner = .live,
        processingRunner: RecordingTranscriptProcessingRunner = .live,
        publicationRunner: RecordingPublicationRunner = .live,
        silenceAutoStopInterval: TimeInterval = RecordingCoordinator.meetingSilenceAutoStopInterval,
        captureRestartDelays: [TimeInterval] = RecordingCoordinator.defaultCaptureRestartDelays,
        startRetryDelays: [TimeInterval] = RecordingCoordinator.defaultStartRetryDelays,
        freeSpace: @escaping (URL) -> Int64? = RecordingCoordinator.freeSpace,
        enableSystemIntegrations: Bool = true
    ) {
        self.state = state
        self.settings = settings
        self.notifier = notifier
        self.recorderFactory = recorderFactory
        self.mixer = mixer
        self.silenceAutoStopInterval = silenceAutoStopInterval
        self.captureRestartDelays = captureRestartDelays
        self.startRetryDelays = startRetryDelays
        self.freeSpace = freeSpace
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
                guard let self, let bundleID else { return }
                guard let meeting = self.detectedMeetings[bundleID] else {
                    self.reportNotRecorded(self.displayName(bundleID: bundleID))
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
            Task { @MainActor in await self?.meetingStarted(meeting) }
        }
        self.detector.onMeetingEnd = { [weak self] meeting in
            Task { @MainActor in await self?.meetingEnded(meeting) }
        }
        if enableSystemIntegrations {
            self.detector.startPolling()
            hotKey = HotKey { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    switch self.state.phase {
                    case .idle, .stopping: await self.startRecording(trigger: .hotKey)
                    case .starting, .recording: await self.stopRecording()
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
                await self?.retryFailedTranscriptions()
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

    // MARK: Meetings

    private func rule(for bundleID: String) -> MeetingRule? {
        settings.meetingRules.first { $0.bundleID == bundleID }
    }

    private func displayName(bundleID: String) -> String {
        rule(for: bundleID)?.displayName
            ?? detectedMeetings[bundleID]?.appName.capitalized
            ?? bundleID
    }

    private func isCapturing(_ bundleID: String) -> Bool {
        active.contains { $0.isCapturing && $0.meeting?.bundleID == bundleID }
    }

    /// The app's rule decides, whatever else is being recorded or closed.
    private func meetingStarted(_ meeting: DetectedMeeting) async {
        detectedMeetings[meeting.bundleID] = meeting
        guard !isCapturing(meeting.bundleID) else { return }
        let name = displayName(bundleID: meeting.bundleID)
        let policy = rule(for: meeting.bundleID)?.policy ?? .ignore
        if isTerminating, policy != .ignore {
            notifier.notify(
                title: "\(name) is not being recorded",
                body: "MeetScribe is closing. Open it again to record this meeting.",
                category: "INFO")
            return
        }
        switch policy {
        case .ignore:
            break
        case .ask:
            offer(
                meeting,
                title: "Meeting detected: \(name)",
                body: "Choose which audio sources to record."
                    + (active.contains(where: \.isCapturing)
                        ? " The current recording continues." : ""))
        case .automatic:
            notifier.notify(
                title: "Meeting detected: \(name)",
                body: "Starting automatic recording.",
                category: "INFO")
            await startRecording(trigger: .meetingAutomatic, meeting: meeting)
        }
    }

    private func meetingEnded(_ meeting: DetectedMeeting) async {
        let name = displayName(bundleID: meeting.bundleID)
        detectedMeetings.removeValue(forKey: meeting.bundleID)
        state.pendingMeetingPrompts.removeAll { $0.bundleID == meeting.bundleID }
        let wasRetrying = startRetries.removeValue(forKey: meeting.bundleID) != nil
        if waiting.removeValue(forKey: meeting.bundleID) != nil || wasRetrying {
            reportNotRecorded(name)
        }
        for recording in active
        where recording.isCapturing && recording.meeting?.bundleID == meeting.bundleID {
            notifier.notify(
                title: "Meeting ended: \(name)",
                body: "Recording stopped  -  transcribing in background.",
                category: "INFO")
            await stop(recording)
        }
    }

    /// Asks with the record actions, and keeps the meeting in the menu until it
    /// ends or is recorded.
    private func offer(_ meeting: DetectedMeeting, title: String, body: String) {
        addPrompt(meeting)
        notifier.notify(
            title: title,
            body: body,
            category: "MEETING_START",
            userInfo: ["meetingBundleID": meeting.bundleID])
    }

    private func addPrompt(_ meeting: DetectedMeeting) {
        guard !state.pendingMeetingPrompts.contains(meeting) else { return }
        state.pendingMeetingPrompts.append(meeting)
    }

    private func reportNotRecorded(_ name: String) {
        let message = "\(name) was not recorded: the meeting ended before its recording could start."
        appendError(message)
        notifier.notify(title: "Meeting not recorded", body: message, category: "INFO")
    }

    private func appendError(_ message: String) {
        guard state.lastError?.contains(message) != true else { return }
        state.lastError = [state.lastError, message].compactMap { $0 }.joined(separator: " ")
    }

    /// The meeting of a recording that stopped on its own, if it is still on.
    private func stillOn(_ recording: ActiveRecording) -> DetectedMeeting? {
        guard let meeting = recording.meeting,
              detectedMeetings[meeting.bundleID] != nil,
              !isCapturing(meeting.bundleID)
        else { return nil }
        return meeting
    }

    // MARK: Start

    func startRecording(
        trigger: RecordingTriggerKind = .manual,
        meeting: DetectedMeeting? = nil,
        audioMode: RecordingAudioMode? = nil,
        startAttempt: Int = 0
    ) async {
        guard !isTerminating else { return }
        let selectedAudioMode = audioMode ?? settings.recordingAudioMode
        let associatedMeeting = meeting ?? inferredMeeting(for: trigger)
        if let associatedMeeting {
            guard !isCapturing(associatedMeeting.bundleID) else { return }
            waiting.removeValue(forKey: associatedMeeting.bundleID)
            startRetries.removeValue(forKey: associatedMeeting.bundleID)
            state.pendingMeetingPrompts.removeAll {
                $0.bundleID == associatedMeeting.bundleID
            }
        } else {
            // It captures all computer audio; a second one would add nothing.
            guard !active.contains(where: { $0.phase != .stopping }) else { return }
        }
        let s = RecordingSession(
            root: settings.outputFolder,
            start: Date(),
            appName: associatedMeeting?.appName,
            bundleID: associatedMeeting?.bundleID,
            trigger: trigger)
        let r = recorderFactory()
        let recording = ActiveRecording(
            recorder: r,
            session: s,
            meeting: associatedMeeting,
            name: associatedMeeting.map { displayName(bundleID: $0.bundleID) } ?? "manual recording")
        startedRecordings.insert(s)
        active.append(recording)
        syncState()
        r.onStreamDied = { [weak self, weak recording] error in
            Task { @MainActor in
                guard let self, let recording else { return }
                await self.restartCapture(recording, after: error)
            }
        }
        // Remembered: that stream can close before this start reports its refusal.
        let startedNextToCapture = active.contains {
            $0 !== recording && $0.holdsCapture && $0.phase != .starting
        }
        do {
            // Takes the folder name before another recording can choose it.
            try s.createFolder()
            try await r.start(
                session: s,
                targetBundleID: associatedMeeting?.bundleID,
                audioMode: selectedAudioMode)
        } catch {
            active.removeAll { $0 === recording }
            syncState()
            s.removeAssetDirectoryIfEmpty()
            reportStartFailure(
                error,
                recording: recording,
                trigger: trigger,
                audioMode: selectedAudioMode,
                startedNextToCapture: startedNextToCapture,
                startAttempt: startAttempt)
            // Nothing is left whose stop would start them.
            if !active.contains(where: \.holdsCapture) { startWaitingMeetings() }
            return
        }
        recording.phase = .recording
        syncState()
        if recording.stopRequestedDuringStart {
            await stop(recording)
            return
        }
        if let startError, let current = state.lastError {
            let rest = current.replacingOccurrences(of: startError, with: "")
                .trimmingCharacters(in: .whitespaces)
            state.lastError = rest.isEmpty ? nil : rest
        }
        startError = nil
        if let warning = r.sourceWarning { appendError(warning) }
        state.showPermissionHelp = false
        notifier.notify(title: "Recording started: \(recording.name)",
                        body: r.sourceWarning
                            ?? recordingStartedMessage(
                                meeting: associatedMeeting,
                                audioMode: selectedAudioMode),
                        category: "INFO",
                        userInfo: ["recording": s.basename])
        if let error = recording.unhandledStreamError {
            await restartCapture(recording, after: error)
        }
    }

    private func reportStartFailure(
        _ error: Error,
        recording: ActiveRecording,
        trigger: RecordingTriggerKind,
        audioMode: RecordingAudioMode,
        startedNextToCapture: Bool,
        startAttempt: Int
    ) {
        let reason = error.localizedDescription
        // SCShareableContent fails without the Screen Recording grant; surface
        // a deep link to the right Privacy pane instead of a dead-end error.
        let needsPermission = (error as NSError).domain == "com.apple.ScreenCaptureKit.SCStreamErrorDomain"
            || reason.localizedCaseInsensitiveContains("permission")
            || reason.contains("No display found")
        if let meeting = stillOn(recording), !recording.stopRequestedDuringStart {
            if startedNextToCapture || active.contains(where: \.holdsCapture) {
                waiting[meeting.bundleID] = WaitingMeeting(
                    meeting: meeting, trigger: trigger, audioMode: audioMode)
                addPrompt(meeting)
                notifier.notify(
                    title: "\(recording.name) is not being recorded yet",
                    body: "Its recording starts when the current one stops. (\(reason))",
                    category: "INFO")
                return
            }
            // Without the permission every try would only ask for it again.
            let retries = !needsPermission && startAttempt < startRetryDelays.count
            if retries {
                retryStart(
                    meeting, trigger: trigger, audioMode: audioMode, attempt: startAttempt)
            }
            if startAttempt == 0 || !retries {
                offer(
                    meeting,
                    title: "\(recording.name) is not being recorded",
                    body: "The recording could not start: \(reason)"
                        + (retries ? " Trying again." : ""))
            } else {
                addPrompt(meeting)
            }
        } else {
            notifier.notify(title: "Recording failed to start: \(recording.name)",
                            body: reason, category: "INFO")
        }
        let message = "Could not start recording: \(reason)"
        startError = message
        state.lastError = message
        state.showPermissionHelp = needsPermission
    }

    /// Tries again while the meeting is on. Stopping, or a start by any other
    /// way, drops it.
    private func retryStart(
        _ meeting: DetectedMeeting,
        trigger: RecordingTriggerKind,
        audioMode: RecordingAudioMode,
        attempt: Int
    ) {
        let token = UUID()
        startRetries[meeting.bundleID] = token
        let delay = startRetryDelays[attempt]
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, self.startRetries[meeting.bundleID] == token else { return }
            await self.startRecording(
                trigger: trigger, meeting: meeting, audioMode: audioMode, startAttempt: attempt + 1)
        }
    }

    /// The capture that kept these meetings out is gone.
    private func startWaitingMeetings() {
        for bundleID in waiting.keys.sorted() {
            Task {
                // Claimed here, not before: a stop or the end of the meeting that
                // comes first finds it still waiting and reports it.
                guard let item = waiting.removeValue(forKey: bundleID) else { return }
                await startRecording(
                    trigger: item.trigger, meeting: item.meeting, audioMode: item.audioMode)
            }
        }
    }

    /// Publishes what the menu shows and keeps the timer and the sleep
    /// assertion running only while something is being recorded.
    private func syncState() {
        let phase: AppPhase = if active.contains(where: { $0.phase == .recording }) {
            .recording
        } else if active.contains(where: { $0.phase == .starting }) {
            .starting
        } else {
            active.isEmpty ? .idle : .stopping
        }
        if state.phase != phase { state.phase = phase }
        let recordings = active.map {
            RecordingStatus(
                id: $0.session.id,
                name: $0.name,
                phase: $0.phase,
                elapsedSeconds: $0.elapsedSeconds)
        }
        if state.activeRecordings != recordings { state.activeRecordings = recordings }
        let deadline = active.compactMap(\.silenceDeadline).min()
        if state.silenceAutoStopDeadline != deadline { state.silenceAutoStopDeadline = deadline }
        let warnings = active.compactMap { recording in
            recording.captureWarning.map {
                active.count > 1 ? "\(recording.name): \($0)" : $0
            }
        }
        let warning = warnings.isEmpty ? nil : warnings.joined(separator: " ")
        if state.captureWarning != warning { state.captureWarning = warning }

        if phase == .recording, elapsedTimer == nil {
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
        } else if phase != .recording, let timer = elapsedTimer {
            timer.invalidate()
            elapsedTimer = nil
            if let activity = sleepActivity {
                ProcessInfo.processInfo.endActivity(activity)
                sleepActivity = nil
            }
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
    private func restartCapture(_ recording: ActiveRecording, after error: Error) async {
        guard recording.phase == .recording, !recording.isRestarting else {
            // Still starting, or a restart is under way: that code handles it.
            recording.unhandledStreamError = error
            return
        }
        recording.isRestarting = true
        defer { recording.isRestarting = false }
        var lastError = error
        for delay in captureRestartDelays {
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard recording.phase == .recording else { return }
            recording.unhandledStreamError = nil
            do {
                try await recording.recorder.restart()
                // Stopped meanwhile: there is nothing left to resume.
                guard recording.phase == .recording else { return }
                if let error = recording.unhandledStreamError {
                    lastError = error
                    continue
                }
                notifier.notify(
                    title: "Recording resumed: \(recording.name)",
                    body: "Audio capture was interrupted and restarted. "
                        + "The gap is kept as silence.",
                    category: "INFO",
                    userInfo: ["recording": recording.session.basename])
                return
            } catch {
                lastError = error
            }
        }
        guard recording.phase == .recording else { return }
        notifier.notify(
            title: "Recording interrupted: \(recording.name)",
            body: "Capture could not be restarted. Audio saved up to this point "
                + "is being transcribed.",
            category: "INFO",
            userInfo: ["recording": recording.session.basename])
        await stop(recording)
        appendError("Recording interrupted and could not be restarted: "
            + lastError.localizedDescription)
        if let meeting = stillOn(recording) {
            offer(
                meeting,
                title: "\(recording.name) is not being recorded",
                body: "The recording was interrupted and the meeting is still on. Record it again?")
        }
    }

    /// "Keep recording" from the silence warning: treat now as activity.
    func keepRecording(at now: Date = Date()) {
        for recording in active where recording.phase == .recording {
            recording.keepRequestedAt = now
            recording.silenceDeadline = nil
        }
        syncState()
    }

    static func captureProblem(
        health: CaptureHealth,
        recordingStart: Date,
        now: Date,
        warnsWhenSilent: Bool = false,
        freeBytes: Int64? = nil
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
        if let freeBytes, freeBytes < lowDiskBytes {
            return CaptureProblem(
                kind: .lowDisk,
                message: "Recording problem: less than 2 GB free on the disk. "
                    + "An hour of recording needs about 0.7 GB; free some space.")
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

    nonisolated static func freeSpace(at folder: URL) -> Int64? {
        try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }

    private func surfaceCaptureProblems(_ recording: ActiveRecording, now: Date) {
        guard let problem = Self.captureProblem(
            health: recording.recorder.captureHealth,
            recordingStart: recording.session.start,
            now: now,
            // Meeting-linked recordings already warn and stop on silence.
            warnsWhenSilent: recording.meeting == nil,
            freeBytes: freeBytes)
        else {
            recording.captureWarning = nil
            recording.dismissedProblem = nil
            return
        }
        recording.captureWarning = recording.dismissedProblem == problem.kind ? nil : problem.message
        recording.currentProblem = problem.kind
        // One notification per kind per recording; the menu keeps showing it.
        if recording.notifiedProblems.insert(problem.kind).inserted {
            notifier.notify(
                title: "Recording problem: \(recording.name)",
                body: problem.message,
                category: "INFO",
                userInfo: ["recording": recording.session.basename])
        }
    }

    func dismissCaptureWarning() {
        for recording in active where recording.captureWarning != nil {
            recording.dismissedProblem = recording.currentProblem
            recording.captureWarning = nil
        }
        syncState()
    }

    func handleRecordingTimerTick(at now: Date) async {
        if diskCheckedAt.map({ now.timeIntervalSince($0) >= Self.diskCheckInterval }) ?? true {
            diskCheckedAt = now
            freeBytes = freeSpace(settings.outputFolder)
        }
        var silent: [ActiveRecording] = []
        for recording in active where recording.phase == .recording {
            // The timer does not fire while the Mac sleeps, and those minutes are
            // not silence of the meeting.
            if let last = recording.lastTickAt, now.timeIntervalSince(last) > Self.sleepGap {
                recording.keepRequestedAt = now
            }
            recording.lastTickAt = now
            recording.elapsedSeconds = Int(now.timeIntervalSince(recording.session.start))
            surfaceCaptureProblems(recording, now: now)
            if hasGoneSilent(recording, now: now) { silent.append(recording) }
        }
        syncState()
        // Together: saving one can take minutes and must not keep another listening.
        let stops = silent.map { recording in Task { await stopSilent(recording) } }
        for stop in stops { await stop.value }
    }

    private func stopSilent(_ recording: ActiveRecording) async {
        guard recording.phase == .recording else { return }
        await stop(recording)
        let body = "No meeting audio for \(Self.meetingSilenceAutoStopMinutes) minutes. "
            + "Recording stopped."
        if let meeting = stillOn(recording) {
            offer(
                meeting,
                title: "Recording stopped: \(recording.name)",
                body: body + " If the meeting goes on, record it again.")
        } else {
            notifier.notify(
                title: "Meeting appears to have ended: \(recording.name)",
                body: body,
                category: "INFO")
        }
    }

    /// Warns a minute ahead; true when the meeting has been silent for too long.
    private func hasGoneSilent(_ recording: ActiveRecording, now: Date) -> Bool {
        guard recording.meeting != nil else { return false }
        let start = recording.session.start
        // Your own voice counts: a meeting where only you are talking is not over.
        let lastActivity = [
            recording.recorder.lastMeetingAudioActivityAt,
            recording.recorder.captureHealth.lastMicrophoneActivityAt,
            recording.keepRequestedAt,
        ].compactMap { $0 }.reduce(start, max)
        let silence = now.timeIntervalSince(lastActivity)
        guard silence < silenceAutoStopInterval else { return true }
        let warnAt = silenceAutoStopInterval - Self.silenceWarningLeadTime
        guard warnAt > 0, silence >= warnAt else {
            recording.silenceDeadline = nil
            return false
        }
        let deadline = lastActivity.addingTimeInterval(silenceAutoStopInterval)
        if recording.silenceDeadline != deadline {
            recording.silenceDeadline = deadline
            notifier.notify(
                title: "Still recording \(recording.name)?",
                body: "No meeting audio for \(Int(silence / 60)) minutes. "
                    + "Recording stops in \(Int(Self.silenceWarningLeadTime)) seconds.",
                category: Notifier.stillRecordingCategory,
                userInfo: ["recording": recording.session.basename])
        }
        return false
    }

    // MARK: Stop

    /// Stops everything being recorded: after "stop", nothing listens.
    func stopRecording() async {
        for item in waiting.values {
            notifier.notify(
                title: "\(displayName(bundleID: item.meeting.bundleID)) is not being recorded",
                body: "You stopped recording. The menu can still record it.",
                category: "INFO")
        }
        waiting = [:]
        startRetries = [:]
        let stops = active.map { recording in Task { await stop(recording) } }
        for stop in stops { await stop.value }
    }

    func stopRecording(id: UUID) async {
        guard let recording = active.first(where: { $0.session.id == id }) else { return }
        await stop(recording)
    }

    private func stop(_ recording: ActiveRecording) async {
        if recording.phase == .starting {
            recording.stopRequestedDuringStart = true
            return
        }
        guard recording.phase == .recording else { return }
        let r = recording.recorder
        let s = recording.session
        recording.phase = .stopping
        recording.silenceDeadline = nil
        recording.captureWarning = nil
        syncState()
        var stopError: Error?
        do { try await r.stop() } catch { stopError = error }
        recording.holdsCapture = false
        startWaitingMeetings()
        do {
            try await r.finishFiles()
            if let stopError {
                // The tracks are closed and converted: an unclean stop of the
                // stream is no reason to leave them without a transcript.
                guard s.hasReadableAudio else { throw stopError }
                appendError("Audio capture of \(recording.name) did not stop cleanly "
                    + "(\(stopError.localizedDescription)); its audio was saved.")
            }
            if let warning = r.sourceWarning { appendError(warning) }
            // The combined file is only for playback; transcription reads the
            // separate tracks, so a mix failure must not block it.
            do {
                try await mixer(s)
            } catch {
                appendError("Could not create the combined audio file "
                    + "(\(error.localizedDescription)); transcribing the separate tracks.")
            }
            try RecordingManifestStore.update(at: s.manifestURL) { manifest in
                manifest.endedAt = Date()
                manifest.lifecycle = .recorded
            }
            notifier.notify(title: "Recording saved: \(recording.name)",
                            body: "Transcribing in background…",
                            category: "INFO", userInfo: ["notePath": s.noteURL.path])
            transcribeInBackground(session: s)
        } catch {
            appendError(RecordingBackgroundWorkController.failureDescription(
                error,
                session: s,
                endedAt: Date(),
                stage: .capture))
            notifier.notify(title: "Recording failed: \(recording.name)",
                            body: "Audio may be recoverable in Recent recordings.",
                            category: "TRANSCRIBE_FAILED", userInfo: ["notePath": s.noteURL.path])
        }
        active.removeAll { $0 === recording }
        // Stopped by hand: the menu can record the rest of the meeting.
        if let meeting = stillOn(recording) { addPrompt(meeting) }
        syncState()
        refreshRecent()
    }

    private func inferredMeeting(
        for trigger: RecordingTriggerKind
    ) -> DetectedMeeting? {
        switch trigger {
        case .manual, .hotKey:
            let eligibleMeetings = detectedMeetings.values.filter { meeting in
                rule(for: meeting.bundleID)?.policy != .ignore && !isCapturing(meeting.bundleID)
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
        busy.formUnion(active.map { $0.session.assetDir.standardizedFileURL.path })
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

    /// Gives a transcription that failed (Whisper killed, disk full) one more
    /// try at launch, without waiting for the button.
    func retryFailedTranscriptions() async {
        let root = settings.outputFolder
        let busyBefore = backgroundWork.activeAssetPaths
        guard let notes = try? await onLibraryQueue({
            RecordingLibrary.automaticTranscriptionRetries(
                try RecordingLibrary.recordings(root: root, limit: nil), excluding: busyBefore)
        }) else { return } // The launch scan already reported an unreadable library.
        for note in notes {
            let session = RecordingSession(existingNote: note)
            guard !backgroundWork.isWorking(on: session.assetDir) else { continue }
            do {
                // Saved first: a crash during the retry must not repeat it forever.
                try RecordingManifestStore.update(at: session.manifestURL) {
                    $0.automaticTranscriptionRetryAt = Date()
                }
            } catch { continue }
            transcribeInBackground(session: session)
        }
    }

    /// Launch recovery: finalize recordings a crash or forced quit left in
    /// `recording`/`transcribing`, queue the ones with usable audio, and mark
    /// the rest failed with a reason.
    func recoverInterruptedRecordings() async {
        let root = settings.outputFolder
        let started = startedRecordings
        let processorID = TranscriptProcessorFactory.make(configuration: settings.agentConfiguration)?.id
        let outcome: RecordingRecovery.Outcome
        do {
            outcome = try await onLibraryQueue {
                try RecordingRecovery.recover(root: root, excluding: started.paths, processorID: processorID)
            }
        } catch {
            state.lastError = "Could not recover recordings: \(error.localizedDescription)"
            return
        }
        for note in outcome.completed {
            let recovered = RecordingSession(existingNote: note)
            do {
                try RetentionService.applyPostTranscription(
                    session: recovered, configuration: settings.retentionConfiguration)
            } catch {
                appendError("Retention cleanup failed: \(error.localizedDescription)")
            }
            let manifest = RecordingManifestStore.loadIfPresent(from: recovered.manifestURL)
            // An agent run that is still to be retried publishes its own result.
            if settings.agentConfiguration.provider == .disabled
                || manifest?.transcript?.processorID != nil
            {
                publishInBackground(session: recovered)
            }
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

    var hasActiveRecording: Bool { !active.isEmpty }

    /// System-initiated quit (logout, restart, update): close the capture
    /// files and convert them so the recording is complete. Transcription is
    /// resumed by launch recovery.
    func finishRecordingForTermination(timeout: TimeInterval = 30) async {
        isTerminating = true
        let deadline = Date().addingTimeInterval(timeout)
        // Not awaited: a conversion that hangs must not outlive the deadline.
        Task { await stopRecording() }
        while hasActiveRecording, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Quit path: stop a live recording, then wait for in-flight transcriptions
    /// (bounded courtesy wait) before terminating.
    func quitAfterPendingWork() async {
        isTerminating = true
        Task { await stopRecording() }
        let stopDeadline = Date().addingTimeInterval(30)
        while hasActiveRecording, Date() < stopDeadline {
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
        guard active.contains(where: {
            $0.session.assetDir.standardizedFileURL == assetDirectory.standardizedFileURL
        }) else { return false }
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
