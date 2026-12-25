import AVFoundation
import XCTest
@testable import MeetScribe

/// A meeting that starts while another one is recorded or closed is recorded
/// too, or the user is told by name that it is not.
@MainActor
final class OverlappingMeetingsTests: XCTestCase {
    private let zoom = DetectedMeeting(bundleID: "us.zoom.xos", appName: "zoom")
    private let teams = DetectedMeeting(bundleID: "com.microsoft.teams2", appName: "teams")
    private let teamsClassic = DetectedMeeting(bundleID: "com.microsoft.teams", appName: "teams")

    func testMeetingThatStartsWhileAnotherRecordsIsRecordedToo() async throws {
        let app = try makeApp()
        app.detector.onMeetingStart?(zoom)
        try await wait { app.isRecording(self.zoom) }

        app.detector.onMeetingStart?(teams)
        try await wait { app.isRecording(self.teams) }

        XCTAssertEqual(app.stops(zoom), 0)
        await app.coordinator.stopRecording()
    }

    func testMeetingThatStartsWhileAnotherIsClosingIsRecordedAtOnce() async throws {
        let gate = Gate()
        let app = try makeApp(mixer: { _ in await gate.wait() })
        app.detector.onMeetingStart?(zoom)
        try await wait { app.isRecording(self.zoom) }
        app.detector.onMeetingEnd?(zoom)
        try await wait { app.stops(self.zoom) == 1 && gate.isWaiting }

        app.detector.onMeetingStart?(teams)
        try await wait { app.isRecording(self.teams) }

        gate.open()
        try await wait { app.transcribed.count == 1 }
        XCTAssertTrue(app.isRecording(teams), "closing the first meeting must not touch the second")
        await app.coordinator.stopRecording()
    }

    func testMeetingThatRunsPastTheNextStartKeepsBothRecordings() async throws {
        let app = try makeApp()
        app.detector.onMeetingStart?(zoom)
        try await wait { app.isRecording(self.zoom) }
        app.detector.onMeetingStart?(teams)
        try await wait { app.isRecording(self.teams) }

        app.detector.onMeetingEnd?(zoom)
        try await wait { app.transcribed == ["zoom"] }
        XCTAssertTrue(app.isRecording(teams))

        app.detector.onMeetingEnd?(teams)
        try await wait { app.transcribed == ["zoom", "teams"] && app.state.phase == .idle }
    }

    func testMeetingsThatEndTogetherAreBothSaved() async throws {
        let app = try makeApp()
        app.detector.onMeetingStart?(zoom)
        app.detector.onMeetingStart?(teams)
        try await wait { app.isRecording(self.zoom) && app.isRecording(self.teams) }

        app.detector.onMeetingEnd?(teams)
        app.detector.onMeetingEnd?(zoom)

        try await wait { app.transcribed.count == 2 && app.state.phase == .idle }
        XCTAssertEqual(Set(app.transcribed), ["zoom", "teams"])
        for recorder in app.recorders {
            let session = try XCTUnwrap(recorder.session)
            let manifest = try RecordingManifestStore.load(from: session.manifestURL)
            XCTAssertEqual(manifest.lifecycle, .recorded)
        }
    }

    func testSecondMeetingThatEndsFirstIsSavedAndTheFirstContinues() async throws {
        let app = try makeApp()
        app.detector.onMeetingStart?(zoom)
        try await wait { app.isRecording(self.zoom) }
        app.detector.onMeetingStart?(teams)
        try await wait { app.isRecording(self.teams) }

        app.detector.onMeetingEnd?(teams)

        try await wait { app.transcribed == ["teams"] }
        XCTAssertTrue(app.isRecording(zoom))
        XCTAssertEqual(app.state.phase, .recording)
        await app.coordinator.stopRecording()
    }

    func testRestartHalfwayRecoversBothRecordingsAndKeepsRecordingWhatIsStillOn() async throws {
        let root = try temporaryDirectory()
        for meeting in [zoom, teams] {
            let session = RecordingSession(
                root: root, start: Date(), appName: meeting.appName,
                bundleID: meeting.bundleID, trigger: .meetingAutomatic)
            try session.createFolder()
            try writeCapture(to: session.systemCaptureURL)
        }
        let app = try makeApp(root: root)
        // The live meeting is detected before the launch scan reads the folder.
        app.detector.onMeetingStart?(teams)
        try await wait { app.isRecording(self.teams) }
        let live = try XCTUnwrap(app.recorders.first?.session)
        try writeCapture(to: live.systemCaptureURL)

        await app.coordinator.recoverInterruptedRecordings()

        try await wait { app.transcribed.count == 2 }
        XCTAssertEqual(Set(app.transcribed), ["zoom", "teams"])
        XCTAssertTrue(app.isRecording(teams))
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.systemCaptureURL.path))
        await app.coordinator.stopRecording()
    }

    func testAskRulePromptsByNameDuringAnotherRecordingAndTheAnswerRecordsIt() async throws {
        let app = try makeApp(policy: .ask)
        await app.coordinator.startRecording(trigger: .meetingPrompt, meeting: zoom)
        app.detector.onMeetingStart?(teams)

        try await wait { app.state.menuMeetingPrompts == [self.teams] }
        XCTAssertTrue(app.wasTold("Teams", category: "MEETING_START"))
        app.notifier.onRecordAction?(teams.bundleID, .systemOnly)
        try await wait { app.isRecording(self.teams) }

        XCTAssertTrue(app.isRecording(zoom))
        await app.coordinator.stopRecording()
    }

    func testIgnoreRuleStillAppliesDuringAnotherRecording() async throws {
        let app = try makeApp(policy: .ignore)
        await app.coordinator.startRecording(trigger: .meetingPrompt, meeting: zoom)
        app.detector.onMeetingStart?(teams)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(app.recorders.count, 1)
        XCTAssertFalse(app.wasTold("Teams"))
        await app.coordinator.stopRecording()
    }

    func testMeetingThatCannotBeCapturedYetIsNamedAndStartsWhenTheOtherStops() async throws {
        let gate = Gate()
        let app = try makeApp(mixer: { _ in await gate.wait() })
        app.detector.onMeetingStart?(zoom)
        try await wait { app.isRecording(self.zoom) }
        app.failsToStart = { $0.targetBundleID == self.teams.bundleID && app.isRecording(self.zoom) }
        app.detector.onMeetingStart?(teams)
        try await wait { app.wasTold("Teams", saying: "not being recorded yet") }

        app.detector.onMeetingEnd?(zoom)

        // As soon as the capture is free, not after the files are converted.
        try await wait { gate.isWaiting && app.isRecording(self.teams) }
        gate.open()
        await app.coordinator.stopRecording()
    }

    func testMeetingThatEndsBeforeItCouldBeRecordedIsReportedByName() async throws {
        let app = try makeApp()
        app.detector.onMeetingStart?(zoom)
        try await wait { app.isRecording(self.zoom) }
        app.failsToStart = { $0.targetBundleID == self.teams.bundleID }
        app.detector.onMeetingStart?(teams)
        try await wait { app.wasTold("Teams", saying: "not being recorded yet") }

        app.detector.onMeetingEnd?(teams)

        try await wait { app.wasTold("Teams", saying: "was not recorded") }
        XCTAssertTrue(app.state.lastError?.contains("Teams") == true)
        XCTAssertTrue(app.isRecording(zoom))
        await app.coordinator.stopRecording()
    }

    func testTwoStartsThatFailTogetherLeaveNoMeetingWaiting() async throws {
        let app = try makeApp()
        let gates = [zoom.bundleID: Gate(), teams.bundleID: Gate()]
        app.onStart = { await gates[$0.targetBundleID ?? ""]?.wait() }
        app.failsToStart = { _ in true }
        app.detector.onMeetingStart?(zoom)
        app.detector.onMeetingStart?(teams)
        try await wait { gates.values.allSatisfy(\.isWaiting) }

        gates[zoom.bundleID]?.open()
        try await wait { app.wasTold("Zoom", saying: "not being recorded yet") }
        gates[teams.bundleID]?.open()

        try await wait { app.wasTold("Zoom", category: "MEETING_START") }
        try await wait { app.wasTold("Teams", category: "MEETING_START") }
        XCTAssertFalse(app.coordinator.hasActiveRecording)
    }

    func testMeetingWaitsWhileTheOtherStreamIsStillClosing() async throws {
        let app = try makeApp()
        app.detector.onMeetingStart?(zoom)
        try await wait { app.isRecording(self.zoom) }
        let gate = Gate()
        app.recorders.first?.onStop = { await gate.wait() }
        app.detector.onMeetingEnd?(zoom)
        try await wait { gate.isWaiting }
        app.failsToStart = { _ in gate.isWaiting }
        app.detector.onMeetingStart?(teams)
        try await wait { app.wasTold("Teams", saying: "not being recorded yet") }

        gate.open()

        try await wait { app.isRecording(self.teams) }
        await app.coordinator.stopRecording()
    }

    func testRefusalThatArrivesAfterTheOtherStreamClosedStillStartsTheMeeting() async throws {
        let app = try makeApp()
        app.detector.onMeetingStart?(zoom)
        try await wait { app.isRecording(self.zoom) }
        let closing = Gate(), starting = Gate()
        app.recorders.first?.onStop = { await closing.wait() }
        app.detector.onMeetingEnd?(zoom)
        try await wait { closing.isWaiting }
        app.onStart = { _ in await starting.wait() }
        app.failsToStart = { $0 === app.recorders[1] }
        app.detector.onMeetingStart?(teams)
        try await wait { starting.isWaiting }

        closing.open()
        try await wait { app.transcribed == ["zoom"] }
        starting.open()

        try await wait { app.isRecording(self.teams) }
        await app.coordinator.stopRecording()
    }

    func testStopAlsoStopsMeetingsThatWait() async throws {
        let app = try makeApp()
        app.detector.onMeetingStart?(zoom)
        try await wait { app.isRecording(self.zoom) }
        app.failsToStart = { _ in app.isRecording(self.zoom) }
        app.detector.onMeetingStart?(teams)
        try await wait { app.wasTold("Teams", saying: "not being recorded yet") }

        await app.coordinator.stopRecording()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertFalse(app.coordinator.hasActiveRecording)
        XCTAssertEqual(app.recorders.count, 2)
        XCTAssertTrue(app.wasTold("Teams", saying: "You stopped recording"))
        XCTAssertTrue(app.state.pendingMeetingPrompts.contains(teams))
    }

    func testSilentMeetingsStopTogether() async throws {
        let gate = Gate()
        let app = try makeApp(mixer: { _ in await gate.wait() })
        app.detector.onMeetingStart?(zoom)
        app.detector.onMeetingStart?(teams)
        try await wait { app.isRecording(self.zoom) && app.isRecording(self.teams) }

        let tick = Task {
            await app.coordinator.handleRecordingTimerTick(at: Date().addingTimeInterval(301))
        }
        try await wait { app.stops(self.zoom) == 1 && app.stops(self.teams) == 1 }

        gate.open()
        await tick.value
    }

    func testTwoAppsWithTheSameLabelNeverShareAFolder() async throws {
        let app = try makeApp()
        app.detector.onMeetingStart?(teams)
        app.detector.onMeetingStart?(teamsClassic)
        try await wait { app.isRecording(self.teams) && app.isRecording(self.teamsClassic) }

        let folders = Set(app.recorders.compactMap { $0.session?.assetDir.path })
        XCTAssertEqual(folders.count, 2)
        await app.coordinator.stopRecording()
    }

    func testStoppingDuringACaptureRestartDoesNotAnnounceTheRecordingAsResumed() async throws {
        let app = try makeApp()
        app.detector.onMeetingStart?(zoom)
        try await wait { app.isRecording(self.zoom) }
        let recorder = try XCTUnwrap(app.recorders.first)
        let gate = Gate()
        recorder.onRestart = { await gate.wait() }
        recorder.onStreamDied?(TestError.expected)
        try await wait { gate.isWaiting }

        await app.coordinator.stopRecording()
        gate.open()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertFalse(app.wasTold("resumed"))
        XCTAssertEqual(app.state.phase, .idle)
    }

    func testAnswerToAnOldPromptSaysTheMeetingIsNotRecorded() async throws {
        let app = try makeApp(policy: .ask)
        app.notifier.onRecordAction?(teams.bundleID, .systemOnly)
        try await wait { app.wasTold("Teams", saying: "was not recorded") }
        XCTAssertTrue(app.recorders.isEmpty)
    }

    func testMeetingStoppedForSilenceIsOfferedAgainWhileItIsStillOn() async throws {
        let app = try makeApp()
        app.detector.onMeetingStart?(zoom)
        try await wait { app.isRecording(self.zoom) }

        await app.coordinator.handleRecordingTimerTick(at: Date().addingTimeInterval(301))

        XCTAssertEqual(app.stops(zoom), 1)
        XCTAssertTrue(app.wasTold("Zoom", category: "MEETING_START"))
        XCTAssertEqual(app.state.pendingMeetingPrompts, [zoom])
    }

    func testAudioIsTranscribedWhenTheCaptureStreamStopsWithAnError() async throws {
        let app = try makeApp()
        app.detector.onMeetingStart?(zoom)
        try await wait { app.isRecording(self.zoom) }
        let recorder = try XCTUnwrap(app.recorders.first)
        try writeCapture(to: try XCTUnwrap(recorder.session).systemCaptureURL)
        recorder.failsToStop = true

        await app.coordinator.stopRecording()

        try await wait { app.transcribed == ["zoom"] }
        XCTAssertTrue(app.state.lastError?.contains("did not stop cleanly") == true)
    }

    func testStreamThatDiesTwiceDuringOneRestartIsRestartedAgain() async throws {
        let app = try makeApp()
        app.detector.onMeetingStart?(zoom)
        try await wait { app.isRecording(self.zoom) }
        let recorder = try XCTUnwrap(app.recorders.first)
        var restarts = 0
        let gate = Gate()
        recorder.onRestart = {
            restarts += 1
            guard restarts == 1 else { return }
            recorder.onStreamDied?(TestError.expected)
            await gate.wait()
        }
        recorder.onStreamDied?(TestError.expected)
        try await wait { gate.isWaiting }
        try await Task.sleep(for: .milliseconds(30))
        gate.open()

        try await wait { app.wasTold("resumed") }
        XCTAssertEqual(restarts, 2)
        XCTAssertTrue(app.isRecording(zoom))
        await app.coordinator.stopRecording()
    }

    func testTimeAsleepIsNotSilence() async throws {
        let app = try makeApp()
        app.detector.onMeetingStart?(zoom)
        try await wait { app.isRecording(self.zoom) }
        let start = Date()
        await app.coordinator.handleRecordingTimerTick(at: start.addingTimeInterval(1))
        await app.coordinator.handleRecordingTimerTick(at: start.addingTimeInterval(900))

        XCTAssertEqual(app.stops(zoom), 0)
        await app.coordinator.stopRecording()
    }

    func testRecordingThatCouldNotStartIsTriedAgainWhileTheMeetingIsOn() async throws {
        let app = try makeApp()
        app.failsToStart = { _ in app.recorders.count < 3 }
        app.detector.onMeetingStart?(zoom)

        try await wait { app.isRecording(self.zoom) }

        XCTAssertEqual(app.recorders.count, 3)
        XCTAssertTrue(app.wasTold("Zoom", saying: "Trying again"))
        XCTAssertNil(app.state.lastError)
        XCTAssertTrue(app.state.pendingMeetingPrompts.isEmpty)
        await app.coordinator.stopRecording()
    }

    func testStartIsNotTriedForeverNorAfterTheMeetingOrAStop() async throws {
        for ending in ["none", "meeting", "stop"] {
            let app = try makeApp()
            app.failsToStart = { _ in true }
            app.detector.onMeetingStart?(zoom)
            try await wait { app.wasTold("Zoom", saying: "Trying again") }
            if ending == "meeting" { app.detector.onMeetingEnd?(zoom) }
            if ending == "stop" { await app.coordinator.stopRecording() }
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertLessThanOrEqual(app.recorders.count, ending == "none" ? 3 : 2, ending)
            if ending == "none" { XCTAssertEqual(app.recorders.count, 3) }
        }
    }

    func testMissingPermissionIsNotAskedForAgainAndAgain() async throws {
        let app = try makeApp()
        app.startError = NSError(domain: "com.apple.ScreenCaptureKit.SCStreamErrorDomain", code: -3801)
        app.failsToStart = { _ in true }
        app.detector.onMeetingStart?(zoom)
        try await wait { app.state.showPermissionHelp }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(app.recorders.count, 1)
    }

    func testLowDiskIsReportedDuringTheRecording() async throws {
        let app = try makeApp()
        app.freeBytes = 1_000_000_000
        app.detector.onMeetingStart?(zoom)
        try await wait { app.isRecording(self.zoom) && app.state.phase == .recording }
        await app.coordinator.handleRecordingTimerTick(at: Date().addingTimeInterval(31))
        XCTAssertTrue(app.wasTold("Zoom", saying: "less than 2 GB"))
        XCTAssertTrue(app.state.captureWarning?.contains("2 GB") == true)
        await app.coordinator.stopRecording()
    }

    func testFailedTranscriptionIsRetriedOnceAtLaunch() async throws {
        let root = try temporaryDirectory()
        func failed(_ name: String, daysAgo: Double, stage: RecordingFailureMetadata.Stage) throws -> RecordingSession {
            let session = RecordingSession(root: root, start: Date(), appName: name, trigger: .manual)
            try session.createFolder()
            try writeCapture(to: session.systemCaptureURL)
            try session.finalizeCapturedTracks()
            try RecordingManifestStore.update(at: session.manifestURL) {
                $0.lifecycle = .failed
                $0.failure = RecordingFailureMetadata(
                    occurredAt: Date().addingTimeInterval(-daysAgo * 86_400), stage: stage, message: "x")
            }
            return session
        }
        _ = try failed("recent", daysAgo: 1, stage: .transcription)
        _ = try failed("old", daysAgo: 30, stage: .transcription)
        _ = try failed("capture", daysAgo: 1, stage: .capture)
        let app = try makeApp(root: root)

        await app.coordinator.retryFailedTranscriptions()
        try await wait { app.transcribed == ["recent"] && app.state.transcribingCount == 0 }
        await app.coordinator.retryFailedTranscriptions()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(app.transcribed, ["recent"])
    }

    func testNothingStartsWhileTheAppIsBeingClosed() async throws {
        let app = try makeApp()
        app.detector.onMeetingStart?(zoom)
        try await wait { app.isRecording(self.zoom) }
        await app.coordinator.finishRecordingForTermination()
        app.detector.onMeetingStart?(teams)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(app.recorders.count, 1)
        XCTAssertFalse(app.coordinator.hasActiveRecording)
        XCTAssertTrue(app.wasTold("Teams", saying: "MeetScribe is closing"))
    }

    // MARK: Fixture

    private enum TestError: Error { case expected }

    @MainActor
    private final class App {
        let state = AppState()
        let notifier = Notifier()
        let detector = MeetingDetector(appDefinitions: { [:] })
        var recorders: [FakeRecorder] = []
        var transcribed: [String] { log.values }
        var freeBytes: Int64? = 50_000_000_000
        var startError: Error = TestError.expected
        var failsToStart: (FakeRecorder) -> Bool = { _ in false }
        var onStart: (FakeRecorder) async -> Void = { _ in }
        let log = Log()
        private var told: [(title: String, body: String, category: String)] = []
        private(set) var coordinator: RecordingCoordinator!

        init(settings: MeetScribe.Settings, mixer: @escaping (RecordingSession) async throws -> Void) {
            notifier.onNotify = { [weak self] title, body, category in
                MainActor.assumeIsolated { self?.told.append((title, body, category)) }
            }
            let log = log
            coordinator = RecordingCoordinator(
                state: state,
                settings: settings,
                notifier: notifier,
                detector: detector,
                recorderFactory: { [weak self] in
                    let recorder = FakeRecorder()
                    recorder.failsToStart = { [weak self] in self?.failsToStart($0) ?? false }
                    recorder.startError = { [weak self] in self?.startError ?? TestError.expected }
                    recorder.onStart = { [weak self] in await self?.onStart($0) }
                    self?.recorders.append(recorder)
                    return recorder
                },
                mixer: mixer,
                transcriptionRunner: .init { session, _ in
                    log.append(session.appName ?? "manual")
                    return RecordingTranscriptionResult(
                        finalSession: session, processingWarning: nil, processorID: nil)
                },
                captureRestartDelays: [0, 0],
                startRetryDelays: [0.02, 0.02],
                freeSpace: { [weak self] _ in self?.freeBytes },
                enableSystemIntegrations: false)
        }

        func isRecording(_ meeting: DetectedMeeting) -> Bool {
            recorders.contains {
                $0.targetBundleID == meeting.bundleID && $0.isStarted && $0.stopCount == 0
            }
        }

        func stops(_ meeting: DetectedMeeting) -> Int {
            recorders.filter { $0.targetBundleID == meeting.bundleID }.map(\.stopCount).reduce(0, +)
        }

        func wasTold(_ name: String, saying text: String = "", category: String? = nil) -> Bool {
            told.contains { entry in
                let message = entry.title + " " + entry.body
                return message.contains(name)
                    && (text.isEmpty || message.contains(text))
                    && (category == nil || entry.category == category)
            }
        }
    }

    @MainActor
    private final class FakeRecorder: AudioRecording, @unchecked Sendable {
        nonisolated(unsafe) var sourceWarning: String?
        nonisolated(unsafe) var onStreamDied: ((Error) -> Void)?
        var failsToStart: (FakeRecorder) -> Bool = { _ in false }
        var startError: () -> Error = { TestError.expected }
        var failsToStop = false
        var onStart: (FakeRecorder) async -> Void = { _ in }
        var onStop: () async -> Void = {}
        var onRestart: () async -> Void = {}
        private(set) var session: RecordingSession?
        private(set) var targetBundleID: String?
        private(set) var isStarted = false
        private(set) var stopCount = 0

        func start(
            session: RecordingSession, targetBundleID: String?, audioMode: RecordingAudioMode
        ) async throws {
            self.session = session
            self.targetBundleID = targetBundleID
            // The real recorder leaves the main actor before it creates its files.
            await Task.yield()
            await onStart(self)
            if failsToStart(self) { throw startError() }
            try session.createFolder()
            isStarted = true
        }

        func restart() async throws { await onRestart() }

        func stop() async throws {
            stopCount += 1
            await onStop()
            if failsToStop { throw TestError.expected }
        }

        func finishFiles() async throws { try session?.finalizeCapturedTracks() }
    }

    @MainActor
    private final class Gate {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false
        var isWaiting: Bool { !waiters.isEmpty }

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func open() {
            isOpen = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        func append(_ entry: String) { lock.withLock { entries.append(entry) } }
        var values: [String] { lock.withLock { entries } }
    }

    private func makeApp(
        policy: RecordingStartPolicy = .automatic,
        root: URL? = nil,
        mixer: @escaping (RecordingSession) async throws -> Void = { _ in }
    ) throws -> App {
        let (defaults, suite) = try TestDefaults.make("overlap")
        addTeardownBlock { TestDefaults.purge(suite) }
        var settings = MeetScribe.Settings(defaults: defaults)
        settings.outputFolder = try root ?? temporaryDirectory()
        settings.meetingRules = settings.meetingRules.map { rule in
            var rule = rule
            rule.policy = policy
            return rule
        }
        return App(settings: settings, mixer: mixer)
    }

    private func writeCapture(to url: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24_000))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.floatChannelData?.pointee)
        for index in 0..<Int(buffer.frameLength) { samples[index] = sin(Float(index) * 0.05) * 0.2 }
        let writer = CaptureTrackWriter(url: url)
        try writer.append(buffer, presentationTime: 0, arrivalOffset: 0)
        writer.close()
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meetscribe-overlap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func wait(
        timeout: TimeInterval = 2,
        file: StaticString = #filePath,
        line: UInt = #line,
        until condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("condition was not met before timeout", file: file, line: line)
                throw TestError.expected
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
