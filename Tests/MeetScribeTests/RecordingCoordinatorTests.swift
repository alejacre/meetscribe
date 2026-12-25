import XCTest
@testable import MeetScribe

@MainActor
final class RecordingCoordinatorTests: XCTestCase {
    func testStopRequestedDuringStartupStopsAfterCaptureStarts() async throws {
        let recorder = SuspendedRecorder()
        let state = AppState()
        let coordinator = RecordingCoordinator(
            state: state,
            settings: try isolatedSettings(),
            recorderFactory: { recorder },
            mixer: { _ in throw TestError.expected },
            enableSystemIntegrations: false)

        let startTask = Task { await coordinator.startRecording() }
        while !recorder.startEntered { await Task.yield() }
        XCTAssertEqual(state.phase, .starting)

        await coordinator.stopRecording()
        recorder.finishStarting()
        await startTask.value

        XCTAssertEqual(recorder.stopCount, 1)
        XCTAssertEqual(state.phase, .idle)
    }

    func testSuccessfulTranscriptionDoesNotClearAnotherRecordingFailure() throws {
        let state = AppState()
        let coordinator = RecordingCoordinator(
            state: state,
            settings: try isolatedSettings(),
            enableSystemIntegrations: false)

        coordinator.recordTranscriptionFailure("temporary failure", for: "recording-a")
        coordinator.clearTranscriptionFailure(for: "recording-b")

        XCTAssertEqual(state.lastError, "Transcription failed: temporary failure")
    }

    func testSuccessfulRetryClearsMatchingTranscriptionFailure() throws {
        let state = AppState()
        let coordinator = RecordingCoordinator(
            state: state,
            settings: try isolatedSettings(),
            enableSystemIntegrations: false)

        coordinator.recordTranscriptionFailure("temporary failure", for: "recording-a")
        coordinator.clearTranscriptionFailure(for: "recording-a")

        XCTAssertNil(state.lastError)
    }

    func testSuccessfulRetryPreservesNewerUnrelatedWarning() throws {
        let state = AppState()
        let coordinator = RecordingCoordinator(
            state: state,
            settings: try isolatedSettings(),
            enableSystemIntegrations: false)

        coordinator.recordTranscriptionFailure("temporary failure", for: "recording-a")
        state.lastError = "Publishing failed: repository unavailable"
        coordinator.clearTranscriptionFailure(for: "recording-a")

        XCTAssertEqual(state.lastError, "Publishing failed: repository unavailable")
    }

    func testPromptRecordingTargetsSelectedMeetingApplication() async throws {
        let recorder = CapturingFailingRecorder()
        let coordinator = RecordingCoordinator(
            state: AppState(),
            settings: try isolatedSettings(),
            recorderFactory: { recorder },
            enableSystemIntegrations: false)
        let meeting = DetectedMeeting(
            bundleID: "com.microsoft.teams2",
            appName: "teams")

        await coordinator.startRecording(trigger: .meetingPrompt, meeting: meeting)

        XCTAssertEqual(recorder.targetBundleID, meeting.bundleID)
    }

    func testManualRecordingDoesNotInheritMeetingTarget() async throws {
        let recorder = CapturingFailingRecorder()
        let coordinator = RecordingCoordinator(
            state: AppState(),
            settings: try isolatedSettings(),
            recorderFactory: { recorder },
            enableSystemIntegrations: false)

        await coordinator.startRecording()

        XCTAssertNil(recorder.targetBundleID)
    }

    func testRecordingForwardsExplicitAudioMode() async throws {
        let recorder = CapturingFailingRecorder()
        let coordinator = RecordingCoordinator(
            state: AppState(),
            settings: try isolatedSettings(),
            recorderFactory: { recorder },
            enableSystemIntegrations: false)

        await coordinator.startRecording(audioMode: .systemOnly)

        XCTAssertEqual(recorder.audioMode, .systemOnly)
    }

    func testAutomaticRetryReprocessesFailedAgentRun() async throws {
        let root = try temporaryDirectory("coordinator-auto-retry")
        defer { try? FileManager.default.removeItem(at: root) }
        let (baseSettings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        var settings = baseSettings
        settings.agentConfiguration = .kiroCLI
        let session = RecordingSession(root: root, start: Date(), appName: "zoom")
        try session.createFolder()
        try Data("note".utf8).write(to: session.noteURL)
        var manifest = RecordingManifest.initial(
            id: session.id, startedAt: Date(), appName: "zoom", bundleID: nil, trigger: .manual)
        manifest.lifecycle = .ready
        manifest.transcript = TranscriptRunMetadata(
            completedAt: Date(),
            model: "test/model",
            processing: TranscriptProcessingMetadata(
                processorID: "kiro-cli",
                phase: .failed,
                attempts: 1,
                lastAttemptedAt: Date(),
                lastError: "exit 1: boom"))
        try RecordingManifestStore.write(manifest, to: session.manifestURL)
        let runs = LockedCounter()
        let ran = expectation(description: "processing retried")
        let notifier = Notifier()
        notifier.isEnabled = false
        let state = AppState()
        let coordinator = RecordingCoordinator(
            state: state,
            settings: settings,
            notifier: notifier,
            processingRunner: .init { session, _ in
                runs.increment()
                ran.fulfill()
                return RecordingTranscriptionResult(
                    finalSession: session,
                    processingWarning: nil,
                    processorID: "kiro-cli")
            },
            enableSystemIntegrations: false)

        await coordinator.retryFailedTranscriptProcessing()
        await fulfillment(of: [ran], timeout: 5)

        try await waitUntil { state.transcribingCount == 0 }
        XCTAssertEqual(runs.value, 1)
    }

    func testAutomaticRetryStopsAfterThePerLaunchLimitEvenWhenRetriesThrow() async throws {
        let root = try temporaryDirectory("coordinator-auto-retry-limit")
        defer { try? FileManager.default.removeItem(at: root) }
        let (baseSettings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        var settings = baseSettings
        settings.agentConfiguration = .kiroCLI
        let session = RecordingSession(root: root, start: Date(), appName: "zoom")
        try session.createFolder()
        try Data("note".utf8).write(to: session.noteURL)
        var manifest = RecordingManifest.initial(
            id: session.id, startedAt: Date(), appName: "zoom", bundleID: nil, trigger: .manual)
        manifest.lifecycle = .ready
        manifest.transcript = TranscriptRunMetadata(
            completedAt: Date(),
            model: "test/model",
            processing: TranscriptProcessingMetadata(
                processorID: "kiro-cli",
                phase: .failed,
                attempts: 1,
                lastAttemptedAt: Date(),
                lastError: "exit 1: boom"))
        try RecordingManifestStore.write(manifest, to: session.manifestURL)
        let runs = LockedCounter()
        let notifier = Notifier()
        notifier.isEnabled = false
        let state = AppState()
        let coordinator = RecordingCoordinator(
            state: state,
            settings: settings,
            notifier: notifier,
            processingRunner: .init { _, _ in
                runs.increment()
                throw TestError.expected
            },
            enableSystemIntegrations: false)

        for _ in 0..<(RecordingCoordinator.maxAutomaticRetriesPerLaunch + 2) {
            await coordinator.retryFailedTranscriptProcessing()
            try await Task.sleep(for: .milliseconds(100))
        }

        try await waitUntil { state.transcribingCount == 0 }
        XCTAssertEqual(runs.value, RecordingCoordinator.maxAutomaticRetriesPerLaunch)
    }

    func testRecordingSurfacesStartupSourceWarningImmediately() async throws {
        let root = try temporaryDirectory("coordinator-source-warning")
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        let warning = "Microphone capture was skipped."
        let recorder = FolderCreatingRecorder()
        recorder.sourceWarning = warning
        let state = AppState()
        let coordinator = RecordingCoordinator(
            state: state,
            settings: settings,
            recorderFactory: { recorder },
            mixer: { _ in throw TestError.expected },
            enableSystemIntegrations: false)

        await coordinator.startRecording(audioMode: .microphoneAndSystem)

        XCTAssertEqual(state.phase, .recording)
        XCTAssertEqual(state.lastError, warning)
        await coordinator.stopRecording()
    }

    func testRecordingUsesConfiguredDefaultAudioMode() async throws {
        let root = try temporaryDirectory("coordinator-audio-mode")
        defer { try? FileManager.default.removeItem(at: root) }
        let (baseSettings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        var settings = baseSettings
        settings.recordingAudioMode = .systemOnly
        let recorder = CapturingFailingRecorder()
        let coordinator = RecordingCoordinator(
            state: AppState(),
            settings: settings,
            recorderFactory: { recorder },
            enableSystemIntegrations: false)

        await coordinator.startRecording(trigger: .meetingAutomatic)

        XCTAssertEqual(recorder.audioMode, .systemOnly)
    }

    func testMeetingNotificationForwardsSelectedAudioMode() async throws {
        let root = try temporaryDirectory("coordinator-notification-audio-mode")
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        let meeting = DetectedMeeting(
            bundleID: "com.microsoft.teams2",
            appName: "teams")
        let detector = MeetingDetector(appDefinitions: {
            [meeting.bundleID: meeting.appName]
        })
        let notifier = Notifier()
        let recorder = CapturingFailingRecorder()
        let coordinator = RecordingCoordinator(
            state: AppState(),
            settings: settings,
            notifier: notifier,
            detector: detector,
            recorderFactory: { recorder },
            enableSystemIntegrations: false)

        detector.onMeetingStart?(meeting)
        try await waitUntil {
            coordinator.state.pendingMeetingPrompts == [meeting]
        }
        notifier.onRecordAction?(meeting.bundleID, .systemOnly)
        try await waitUntil { recorder.audioMode != nil }

        XCTAssertEqual(recorder.targetBundleID, meeting.bundleID)
        XCTAssertEqual(recorder.audioMode, .systemOnly)
    }

    func testManualRecordingTargetsOneDetectedMeeting() async throws {
        let root = try temporaryDirectory("coordinator-manual-meeting")
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        let meeting = DetectedMeeting(
            bundleID: "com.microsoft.teams2",
            appName: "teams")
        let detector = MeetingDetector(appDefinitions: {
            [meeting.bundleID: meeting.appName]
        })
        let recorder = FolderCreatingRecorder()
        let coordinator = RecordingCoordinator(
            state: AppState(),
            settings: settings,
            detector: detector,
            recorderFactory: { recorder },
            mixer: { _ in throw TestError.expected },
            enableSystemIntegrations: false)

        detector.onMeetingStart?(meeting)
        try await waitUntil {
            coordinator.state.pendingMeetingPrompts == [meeting]
        }
        await coordinator.startRecording()

        XCTAssertEqual(recorder.targetBundleID, meeting.bundleID)
        XCTAssertEqual(recorder.session?.sourceBundleID, meeting.bundleID)
        XCTAssertEqual(recorder.session?.trigger, .manual)
        await coordinator.stopRecording()
    }

    func testManualRecordingDoesNotAssociateWhenMultipleMeetingsAreDetected() async throws {
        let root = try temporaryDirectory("coordinator-multiple-meetings")
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        let teams = DetectedMeeting(
            bundleID: "com.microsoft.teams2",
            appName: "teams")
        let slack = DetectedMeeting(
            bundleID: "com.tinyspeck.slackmacgap",
            appName: "slack")
        let detector = MeetingDetector(appDefinitions: { [
            teams.bundleID: teams.appName,
            slack.bundleID: slack.appName,
        ] })
        let recorder = FolderCreatingRecorder()
        let coordinator = RecordingCoordinator(
            state: AppState(),
            settings: settings,
            detector: detector,
            recorderFactory: { recorder },
            mixer: { _ in throw TestError.expected },
            enableSystemIntegrations: false)

        detector.onMeetingStart?(teams)
        detector.onMeetingStart?(slack)
        try await waitUntil {
            coordinator.state.pendingMeetingPrompts.count == 2
        }
        await coordinator.startRecording()

        XCTAssertNil(recorder.targetBundleID)
        XCTAssertNil(recorder.session?.sourceBundleID)
        XCTAssertEqual(recorder.session?.trigger, .manual)
        await coordinator.stopRecording()
    }

    func testManualRecordingDoesNotAssociateIgnoredMeeting() async throws {
        let root = try temporaryDirectory("coordinator-ignored-meeting")
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        let meeting = DetectedMeeting(
            bundleID: "com.microsoft.teams2",
            appName: "teams")
        var ignoredSettings = settings
        ignoredSettings.meetingRules = ignoredSettings.meetingRules.map { rule in
            var updated = rule
            if updated.bundleID == meeting.bundleID {
                updated.policy = .ignore
            }
            return updated
        }
        let detector = MeetingDetector(appDefinitions: {
            [meeting.bundleID: meeting.appName]
        })
        let recorder = FolderCreatingRecorder()
        let coordinator = RecordingCoordinator(
            state: AppState(),
            settings: ignoredSettings,
            detector: detector,
            recorderFactory: { recorder },
            mixer: { _ in throw TestError.expected },
            enableSystemIntegrations: false)

        detector.onMeetingStart?(meeting)
        try await Task.sleep(for: .milliseconds(10))
        await coordinator.startRecording()

        XCTAssertNil(recorder.targetBundleID)
        XCTAssertNil(recorder.session?.sourceBundleID)
        await coordinator.stopRecording()
    }

    func testHotKeyRecordingTargetsOneDetectedMeeting() async throws {
        let root = try temporaryDirectory("coordinator-hotkey-meeting")
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        let meeting = DetectedMeeting(
            bundleID: "com.microsoft.teams2",
            appName: "teams")
        let detector = MeetingDetector(appDefinitions: {
            [meeting.bundleID: meeting.appName]
        })
        let recorder = FolderCreatingRecorder()
        let coordinator = RecordingCoordinator(
            state: AppState(),
            settings: settings,
            detector: detector,
            recorderFactory: { recorder },
            mixer: { _ in throw TestError.expected },
            enableSystemIntegrations: false)

        detector.onMeetingStart?(meeting)
        try await waitUntil {
            coordinator.state.pendingMeetingPrompts == [meeting]
        }
        await coordinator.startRecording(trigger: .hotKey)

        XCTAssertEqual(recorder.targetBundleID, meeting.bundleID)
        XCTAssertEqual(recorder.session?.trigger, .hotKey)
        await coordinator.stopRecording()
    }

    func testMeetingRecordingStopsAfterSilenceTimeout() async throws {
        let root = try temporaryDirectory("coordinator-silence-stop")
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        let meeting = DetectedMeeting(
            bundleID: "com.microsoft.teams2",
            appName: "teams")
        let recorder = FolderCreatingRecorder()
        let state = AppState()
        let coordinator = RecordingCoordinator(
            state: state,
            settings: settings,
            recorderFactory: { recorder },
            mixer: { _ in throw TestError.expected },
            silenceAutoStopInterval: 300,
            enableSystemIntegrations: false)

        await coordinator.startRecording(
            trigger: .meetingPrompt,
            meeting: meeting)
        let activity = Date()
        recorder.lastMeetingAudioActivityAt = activity
        await coordinator.handleRecordingTimerTick(
            at: activity.addingTimeInterval(300))

        XCTAssertEqual(recorder.stopCount, 1)
        XCTAssertEqual(state.phase, .idle)
    }

    func testRecentActivityKeepsMeetingRecordingRunning() async throws {
        let root = try temporaryDirectory("coordinator-recent-activity")
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        let meeting = DetectedMeeting(
            bundleID: "com.microsoft.teams2",
            appName: "teams")
        let recorder = FolderCreatingRecorder()
        let state = AppState()
        let coordinator = RecordingCoordinator(
            state: state,
            settings: settings,
            recorderFactory: { recorder },
            mixer: { _ in throw TestError.expected },
            silenceAutoStopInterval: 300,
            enableSystemIntegrations: false)

        await coordinator.startRecording(
            trigger: .meetingPrompt,
            meeting: meeting)
        let activity = Date()
        recorder.lastMeetingAudioActivityAt = activity
        await coordinator.handleRecordingTimerTick(
            at: activity.addingTimeInterval(299))

        XCTAssertEqual(recorder.stopCount, 0)
        XCTAssertEqual(state.phase, .recording)
        await coordinator.stopRecording()
    }

    func testUnassociatedManualRecordingIgnoresSilenceTimeout() async throws {
        let root = try temporaryDirectory("coordinator-manual-silence")
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        let recorder = FolderCreatingRecorder()
        let state = AppState()
        let coordinator = RecordingCoordinator(
            state: state,
            settings: settings,
            recorderFactory: { recorder },
            mixer: { _ in throw TestError.expected },
            silenceAutoStopInterval: 1,
            enableSystemIntegrations: false)

        await coordinator.startRecording()
        let activity = Date()
        recorder.lastMeetingAudioActivityAt = activity
        await coordinator.handleRecordingTimerTick(
            at: activity.addingTimeInterval(10))

        XCTAssertEqual(recorder.stopCount, 0)
        XCTAssertEqual(state.phase, .recording)
        await coordinator.stopRecording()
    }

    func testAskPolicyKeepsActionablePromptUntilMeetingEnds() async throws {
        let root = try temporaryDirectory("coordinator-meeting-prompt")
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        let meeting = DetectedMeeting(
            bundleID: "com.microsoft.teams2",
            appName: "teams")
        let detector = MeetingDetector(appDefinitions: {
            [meeting.bundleID: meeting.appName]
        })
        let state = AppState()
        let coordinator = RecordingCoordinator(
            state: state,
            settings: settings,
            detector: detector,
            enableSystemIntegrations: false)

        detector.onMeetingStart?(meeting)
        try await waitUntil { state.pendingMeetingPrompts == [meeting] }

        detector.onMeetingEnd?(meeting)
        try await waitUntil { state.pendingMeetingPrompts.isEmpty }
        withExtendedLifetime(coordinator) {}
    }

    func testSuccessfulStopPersistsRecordedStateAndStartsBackgroundWork() async throws {
        let root = try temporaryDirectory("coordinator-stop")
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        let recorder = FolderCreatingRecorder()
        let state = AppState()
        let transcriptionCalls = LockedCounter()
        let coordinator = RecordingCoordinator(
            state: state,
            settings: settings,
            recorderFactory: { recorder },
            mixer: { _ in },
            transcriptionRunner: .init { session, _ in
                transcriptionCalls.increment()
                return RecordingTranscriptionResult(
                    finalSession: session,
                    processingWarning: nil,
                    processorID: nil)
            },
            enableSystemIntegrations: false)

        await coordinator.startRecording()
        XCTAssertEqual(state.phase, .recording)
        await coordinator.stopRecording()
        try await waitUntil {
            state.phase == .idle
                && state.transcribingCount == 0
                && transcriptionCalls.value == 1
        }

        let session = try XCTUnwrap(recorder.session)
        let manifest = try RecordingManifestStore.load(from: session.manifestURL)
        XCTAssertEqual(manifest.lifecycle, .recorded)
        XCTAssertNotNil(manifest.endedAt)
        XCTAssertEqual(recorder.stopCount, 1)
    }

    func testStopSurfacesManifestPersistenceFailure() async throws {
        let root = try temporaryDirectory("coordinator-manifest-failure")
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        let recorder = FolderCreatingRecorder()
        let state = AppState()
        let coordinator = RecordingCoordinator(
            state: state,
            settings: settings,
            recorderFactory: { recorder },
            mixer: { _ in },
            enableSystemIntegrations: false)

        await coordinator.startRecording()
        let session = try XCTUnwrap(recorder.session)
        try Data("not json".utf8).write(
            to: session.manifestURL,
            options: .atomic)
        await coordinator.stopRecording()

        XCTAssertEqual(state.phase, .idle)
        XCTAssertTrue(
            state.lastError?.contains(
                "Recovery state could not be saved") == true)
        XCTAssertEqual(state.transcribingCount, 0)
    }

    func testMoveToTrashIsBlockedWhileRecordingWorkIsActive() async throws {
        let root = try temporaryDirectory("coordinator-trash")
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        let session = RecordingSession(
            root: root,
            start: Date(),
            appName: "zoom")
        try session.createFolder()
        try Data("# Transcript\n".utf8).write(to: session.noteURL)
        let blocker = BlockingRunner(session: session)
        let state = AppState()
        let coordinator = RecordingCoordinator(
            state: state,
            settings: settings,
            transcriptionRunner: blocker.runner,
            enableSystemIntegrations: false)
        let record = RecordingRecord(
            noteURL: session.noteURL,
            assetDir: session.assetDir,
            modifiedAt: Date(),
            manifest: try RecordingManifestStore.load(from: session.manifestURL))

        coordinator.transcribeInBackground(session: session)
        try await waitUntil { blocker.callCount == 1 }
        coordinator.moveToTrash(record)

        XCTAssertTrue(
            state.lastError?.contains(
                "Wait for transcription or publishing") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: session.noteURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: session.assetDir.path))
        blocker.release()
        try await waitUntil { state.transcribingCount == 0 }
    }

    func testMixFailureDoesNotBlockTranscription() async throws {
        let root = try temporaryDirectory("coordinator-mix-failure")
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        let recorder = FolderCreatingRecorder()
        let state = AppState()
        let transcriptionCalls = LockedCounter()
        let coordinator = RecordingCoordinator(
            state: state,
            settings: settings,
            recorderFactory: { recorder },
            mixer: { _ in throw TestError.expected },
            transcriptionRunner: .init { session, _ in
                transcriptionCalls.increment()
                return RecordingTranscriptionResult(
                    finalSession: session,
                    processingWarning: nil,
                    processorID: nil)
            },
            enableSystemIntegrations: false)

        await coordinator.startRecording()
        await coordinator.stopRecording()
        try await waitUntil { transcriptionCalls.value == 1 }

        let session = try XCTUnwrap(recorder.session)
        let manifest = try RecordingManifestStore.load(from: session.manifestURL)
        XCTAssertEqual(manifest.lifecycle, .recorded)
        XCTAssertTrue(state.lastError?.contains("combined audio") == true)
    }

    func testDiedCaptureStreamIsRestartedWithoutStoppingRecording() async throws {
        let root = try temporaryDirectory("coordinator-stream-restart")
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        let recorder = FolderCreatingRecorder()
        recorder.restartFailures = 1
        let state = AppState()
        let coordinator = RecordingCoordinator(
            state: state,
            settings: settings,
            recorderFactory: { recorder },
            mixer: { _ in },
            captureRestartDelays: [0, 0, 0],
            enableSystemIntegrations: false)

        await coordinator.startRecording()
        recorder.onStreamDied?(TestError.expected)
        try await waitUntil { recorder.restartCount == 2 }
        try await Task.sleep(for: .milliseconds(20))

        XCTAssertEqual(state.phase, .recording)
        XCTAssertEqual(recorder.stopCount, 0)
        await coordinator.stopRecording()
    }

    func testCaptureStreamThatCannotRestartIsFinalizedAndTranscribed() async throws {
        let root = try temporaryDirectory("coordinator-stream-dead")
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        let recorder = FolderCreatingRecorder()
        recorder.restartFailures = 10
        let state = AppState()
        let transcriptionCalls = LockedCounter()
        let coordinator = RecordingCoordinator(
            state: state,
            settings: settings,
            recorderFactory: { recorder },
            mixer: { _ in },
            transcriptionRunner: .init { session, _ in
                transcriptionCalls.increment()
                return RecordingTranscriptionResult(
                    finalSession: session,
                    processingWarning: nil,
                    processorID: nil)
            },
            captureRestartDelays: [0, 0],
            enableSystemIntegrations: false)

        await coordinator.startRecording()
        recorder.onStreamDied?(TestError.expected)
        try await waitUntil { transcriptionCalls.value == 1 }

        XCTAssertEqual(recorder.restartCount, 2)
        XCTAssertEqual(recorder.stopCount, 1)
        XCTAssertEqual(state.phase, .idle)
        XCTAssertTrue(state.lastError?.contains("could not be restarted") == true)
    }

    func testOwnVoiceKeepsMeetingRecordingRunning() async throws {
        let root = try temporaryDirectory("coordinator-own-voice")
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        let recorder = FolderCreatingRecorder()
        let state = AppState()
        let coordinator = RecordingCoordinator(
            state: state,
            settings: settings,
            recorderFactory: { recorder },
            mixer: { _ in },
            silenceAutoStopInterval: 300,
            enableSystemIntegrations: false)

        await coordinator.startRecording(
            trigger: .meetingPrompt,
            meeting: DetectedMeeting(bundleID: "com.microsoft.teams2", appName: "teams"))
        let start = Date()
        recorder.lastMeetingAudioActivityAt = start
        recorder.captureHealth.lastMicrophoneActivityAt = start.addingTimeInterval(200)
        recorder.captureHealth.lastMicrophoneBufferAt = start.addingTimeInterval(320)
        await coordinator.handleRecordingTimerTick(at: start.addingTimeInterval(320))

        XCTAssertEqual(recorder.stopCount, 0)
        XCTAssertEqual(state.phase, .recording)
        await coordinator.stopRecording()
    }

    func testSilenceAutoStopWarnsAMinuteAheadAndKeepRecordingDefersIt() async throws {
        let root = try temporaryDirectory("coordinator-silence-warning")
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        let recorder = FolderCreatingRecorder()
        let state = AppState()
        let coordinator = RecordingCoordinator(
            state: state,
            settings: settings,
            recorderFactory: { recorder },
            mixer: { _ in },
            silenceAutoStopInterval: 300,
            enableSystemIntegrations: false)

        await coordinator.startRecording(
            trigger: .meetingPrompt,
            meeting: DetectedMeeting(bundleID: "com.microsoft.teams2", appName: "teams"))
        let start = Date()
        recorder.lastMeetingAudioActivityAt = start
        await coordinator.handleRecordingTimerTick(at: start.addingTimeInterval(230))
        XCTAssertNil(state.silenceAutoStopDeadline)

        await coordinator.handleRecordingTimerTick(at: start.addingTimeInterval(240))
        XCTAssertEqual(state.silenceAutoStopDeadline, start.addingTimeInterval(300))

        coordinator.keepRecording(at: start.addingTimeInterval(250))
        XCTAssertNil(state.silenceAutoStopDeadline)
        await coordinator.handleRecordingTimerTick(at: start.addingTimeInterval(290))
        await coordinator.handleRecordingTimerTick(at: start.addingTimeInterval(320))

        XCTAssertEqual(recorder.stopCount, 0)
        XCTAssertEqual(state.phase, .recording)
        await coordinator.stopRecording()
        XCTAssertNil(state.silenceAutoStopDeadline)
    }

    func testCaptureProblemsSurfaceWhileRecordingAndClearWhenResolved() async throws {
        let root = try temporaryDirectory("coordinator-capture-health")
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        let recorder = FolderCreatingRecorder()
        let state = AppState()
        let coordinator = RecordingCoordinator(
            state: state,
            settings: settings,
            recorderFactory: { recorder },
            mixer: { _ in },
            enableSystemIntegrations: false)

        await coordinator.startRecording()
        let start = Date()
        recorder.captureHealth.capturesMicrophone = true
        recorder.captureHealth.lastMicrophoneBufferAt = start
        await coordinator.handleRecordingTimerTick(at: start.addingTimeInterval(10))
        XCTAssertNil(state.captureWarning)

        await coordinator.handleRecordingTimerTick(at: start.addingTimeInterval(31))
        XCTAssertTrue(state.captureWarning?.contains("no microphone audio") == true)

        recorder.captureHealth.lastMicrophoneBufferAt = start.addingTimeInterval(32)
        await coordinator.handleRecordingTimerTick(at: start.addingTimeInterval(33))
        XCTAssertNil(state.captureWarning)

        recorder.captureHealth.lastWriteError = "disk full"
        recorder.captureHealth.lastWriteErrorAt = start.addingTimeInterval(34)
        await coordinator.handleRecordingTimerTick(at: start.addingTimeInterval(35))
        XCTAssertTrue(state.captureWarning?.contains("disk full") == true)

        // Dismissed until it clears, and never touching another failure.
        state.lastError = "Transcription failed: earlier recording"
        coordinator.dismissCaptureWarning()
        XCTAssertNil(state.captureWarning)
        await coordinator.handleRecordingTimerTick(at: start.addingTimeInterval(36))
        XCTAssertNil(state.captureWarning)
        XCTAssertEqual(state.lastError, "Transcription failed: earlier recording")
        // Another problem shows, then goes away while the dismissed one stays.
        recorder.captureHealth.lastWriteErrorAt = nil
        recorder.captureHealth.lastMicrophoneBufferAt = start
        await coordinator.handleRecordingTimerTick(at: start.addingTimeInterval(36))
        XCTAssertTrue(state.captureWarning?.contains("no microphone audio") == true)
        recorder.captureHealth.lastWriteErrorAt = start.addingTimeInterval(34)
        await coordinator.handleRecordingTimerTick(at: start.addingTimeInterval(36))
        XCTAssertNil(state.captureWarning)
        recorder.captureHealth.lastWriteErrorAt = nil
        recorder.captureHealth.lastMicrophoneBufferAt = start.addingTimeInterval(36)
        await coordinator.handleRecordingTimerTick(at: start.addingTimeInterval(37))
        recorder.captureHealth.lastWriteErrorAt = start.addingTimeInterval(38)
        await coordinator.handleRecordingTimerTick(at: start.addingTimeInterval(38))
        XCTAssertTrue(state.captureWarning?.contains("disk full") == true)
        await coordinator.stopRecording()
        XCTAssertNil(state.captureWarning)
    }

    func testCaptureProblemDetection() {
        let start = Date()
        var health = CaptureHealth()
        XCTAssertNil(RecordingCoordinator.captureProblem(
            health: health, recordingStart: start, now: start.addingTimeInterval(600)))

        health.capturesMicrophone = true
        XCTAssertNil(RecordingCoordinator.captureProblem(
            health: health, recordingStart: start, now: start.addingTimeInterval(29)))
        XCTAssertEqual(
            RecordingCoordinator.captureProblem(
                health: health, recordingStart: start, now: start.addingTimeInterval(30))?.kind,
            .microphoneStalled)

        health.lastMicrophoneBufferAt = start.addingTimeInterval(100)
        health.lastWriteError = "boom"
        health.lastWriteErrorAt = start.addingTimeInterval(50)
        XCTAssertNil(RecordingCoordinator.captureProblem(
            health: health, recordingStart: start, now: start.addingTimeInterval(110)))
        XCTAssertEqual(
            RecordingCoordinator.captureProblem(
                health: health, recordingStart: start, now: start.addingTimeInterval(60))?.kind,
            .writeFailed)
    }

    func testLowDiskIsAProblemUnderTwoGigabytes() {
        let start = Date()
        func kind(_ bytes: Int64?) -> RecordingCoordinator.CaptureProblem.Kind? {
            RecordingCoordinator.captureProblem(
                health: CaptureHealth(), recordingStart: start, now: start, freeBytes: bytes)?.kind
        }
        XCTAssertEqual(kind(1_900_000_000), .lowDisk)
        XCTAssertNil(kind(2_100_000_000))
        XCTAssertNil(kind(nil))
        XCTAssertNotNil(RecordingCoordinator.freeSpace(at: FileManager.default.temporaryDirectory))
    }

    func testTerminationFinalizesActiveRecording() async throws {
        let root = try temporaryDirectory("coordinator-termination")
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        let recorder = FolderCreatingRecorder()
        let state = AppState()
        let coordinator = RecordingCoordinator(
            state: state,
            settings: settings,
            recorderFactory: { recorder },
            mixer: { _ in },
            transcriptionRunner: .init { session, _ in
                RecordingTranscriptionResult(
                    finalSession: session,
                    processingWarning: nil,
                    processorID: nil)
            },
            enableSystemIntegrations: false)
        XCTAssertFalse(coordinator.hasActiveRecording)

        await coordinator.startRecording()
        XCTAssertTrue(coordinator.hasActiveRecording)
        await coordinator.finishRecordingForTermination()

        XCTAssertEqual(state.phase, .idle)
        XCTAssertEqual(recorder.stopCount, 1)
        let session = try XCTUnwrap(recorder.session)
        XCTAssertEqual(
            try RecordingManifestStore.load(from: session.manifestURL).lifecycle,
            .recorded)
    }

    func testLaunchRecoveryQueuesInterruptedRecordingAndRefreshesLibrary() async throws {
        let root = try temporaryDirectory("coordinator-recovery")
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        let interrupted = RecordingSession(root: root, start: Date(), appName: "zoom")
        try interrupted.createFolder()
        try Data("unreadable".utf8).write(to: interrupted.micURL)
        let state = AppState()
        let transcriptionCalls = LockedCounter()
        let coordinator = RecordingCoordinator(
            state: state,
            settings: settings,
            transcriptionRunner: .init { session, _ in
                transcriptionCalls.increment()
                return RecordingTranscriptionResult(
                    finalSession: session,
                    processingWarning: nil,
                    processorID: nil)
            },
            enableSystemIntegrations: false)

        await coordinator.recoverInterruptedRecordings()
        try await waitUntil { state.recentRecordings.count == 1 }

        XCTAssertEqual(transcriptionCalls.value, 0)
        XCTAssertEqual(state.recentRecordings.first?.manifest?.lifecycle, .failed)
        XCTAssertTrue(state.lastError?.contains("could not be recovered") == true)
    }

    func testRetryAndTrashAreRefusedForTheRecordingInProgress() async throws {
        let root = try temporaryDirectory("coordinator-active-retry")
        defer { try? FileManager.default.removeItem(at: root) }
        let (settings, suite) = try makeSettings(root: root)
        defer { TestDefaults.purge(suite) }
        let recorder = FolderCreatingRecorder()
        let state = AppState()
        let transcriptionCalls = LockedCounter()
        let coordinator = RecordingCoordinator(
            state: state,
            settings: settings,
            recorderFactory: { recorder },
            mixer: { _ in },
            transcriptionRunner: .init { session, _ in
                transcriptionCalls.increment()
                return RecordingTranscriptionResult(
                    finalSession: session,
                    processingWarning: nil,
                    processorID: nil)
            },
            enableSystemIntegrations: false)

        await coordinator.startRecording()
        let session = try XCTUnwrap(recorder.session)
        coordinator.retryTranscription(note: session.noteURL)
        var refusal: String?
        coordinator.moveToTrash(RecordingRecord(
            noteURL: session.noteURL,
            assetDir: session.assetDir,
            modifiedAt: Date(),
            manifest: nil), onFailure: { refusal = $0 })
        XCTAssertTrue(refusal?.contains("still being recorded") == true)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(transcriptionCalls.value, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: session.assetDir.path))
        XCTAssertTrue(state.lastError?.contains("still being recorded") == true)
        await coordinator.stopRecording()
        try await waitUntil { transcriptionCalls.value == 1 }
    }

    private enum TestError: Error { case expected }

    private final class SuspendedRecorder: AudioRecording, @unchecked Sendable {
        var sourceWarning: String?
        var onStreamDied: ((Error) -> Void)?
        private(set) var startEntered = false
        private(set) var stopCount = 0
        private var continuation: CheckedContinuation<Void, Never>?

        func start(
            session: RecordingSession,
            targetBundleID: String?,
            audioMode: RecordingAudioMode
        ) async throws {
            startEntered = true
            await withCheckedContinuation { continuation = $0 }
        }

        func finishStarting() {
            continuation?.resume()
            continuation = nil
        }

        func stop() async throws { stopCount += 1 }
    }

    private final class CapturingFailingRecorder: AudioRecording, @unchecked Sendable {
        var sourceWarning: String?
        var onStreamDied: ((Error) -> Void)?
        private(set) var targetBundleID: String?
        private(set) var audioMode: RecordingAudioMode?

        func start(
            session: RecordingSession,
            targetBundleID: String?,
            audioMode: RecordingAudioMode
        ) async throws {
            self.targetBundleID = targetBundleID
            self.audioMode = audioMode
            throw TestError.expected
        }

        func stop() async throws {}
    }

    private final class FolderCreatingRecorder: AudioRecording, @unchecked Sendable {
        var sourceWarning: String?
        var lastMeetingAudioActivityAt: Date?
        var captureHealth = CaptureHealth()
        var onStreamDied: ((Error) -> Void)?
        var restartFailures = 0
        private(set) var restartCount = 0
        private(set) var session: RecordingSession?
        private(set) var stopCount = 0
        private(set) var targetBundleID: String?
        private(set) var audioMode: RecordingAudioMode?

        func start(
            session: RecordingSession,
            targetBundleID: String?,
            audioMode: RecordingAudioMode
        ) async throws {
            self.session = session
            self.targetBundleID = targetBundleID
            self.audioMode = audioMode
            try session.createFolder()
        }

        func stop() async throws {
            stopCount += 1
        }

        func restart() async throws {
            restartCount += 1
            if restartCount <= restartFailures { throw TestError.expected }
        }
    }

    private final class LockedCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        func increment() {
            lock.withLock { count += 1 }
        }

        var value: Int {
            lock.withLock { count }
        }
    }

    private final class BlockingRunner: @unchecked Sendable {
        private let lock = NSLock()
        private let semaphore = DispatchSemaphore(value: 0)
        private let session: RecordingSession
        private var calls = 0

        init(session: RecordingSession) {
            self.session = session
        }

        var runner: RecordingTranscriptionRunner {
            RecordingTranscriptionRunner { [self] _, _ in
                lock.withLock { calls += 1 }
                semaphore.wait()
                return RecordingTranscriptionResult(
                    finalSession: session,
                    processingWarning: nil,
                    processorID: nil)
            }
        }

        var callCount: Int {
            lock.withLock { calls }
        }

        func release() {
            semaphore.signal()
        }
    }

    /// For tests that need no folder of their own: never the user's recordings.
    private func isolatedSettings() throws -> Settings {
        let root = try temporaryDirectory("coordinator-isolated")
        let (settings, suite) = try makeSettings(root: root)
        addTeardownBlock {
            TestDefaults.purge(suite)
            try? FileManager.default.removeItem(at: root)
        }
        return settings
    }

    private func makeSettings(root: URL) throws -> (Settings, String) {
        let (defaults, suite) = try TestDefaults.make("coordinator")
        var settings = Settings(defaults: defaults)
        settings.outputFolder = root
        return (settings, suite)
    }

    private func temporaryDirectory(_ label: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "meetscribe-\(label)-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true)
        return root
    }

    private func waitUntil(
        timeout: TimeInterval = 2,
        _ condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "condition was not met before timeout")
    }
}
