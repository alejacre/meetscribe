import AVFoundation
import XCTest
@testable import MeetScribe

final class RecordingTranscriptionServiceTests: XCTestCase {
    func testRunWritesTranscriptArtifactsAndMarksManifestReady() throws {
        let root = try temporaryDirectory("transcription-service")
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_777_003_200)
        let session = RecordingSession(
            root: root,
            start: start,
            appName: "teams",
            bundleID: "com.microsoft.teams2",
            trigger: .meetingPrompt)
        try session.createFolder()
        let configuration = RecordingTranscriptionConfiguration(
            mlxWhisperPath: "/unused",
            whisperModel: "test/model",
            agentConfiguration: .disabled)
        let tracks = RecordingTrackTranscriber { _, _ in
            TranscriptionTracks(
                mic: [WhisperSegment(start: 1, end: 2, text: "Hello")],
                system: [WhisperSegment(start: 3, end: 4, text: "Welcome")])
        }

        let result = try RecordingTranscriptionService.run(
            session: session,
            configuration: configuration,
            trackTranscriber: tracks)

        let markdown = try String(
            contentsOf: result.finalSession.noteURL,
            encoding: .utf8)
        let manifest = try RecordingManifestStore.load(
            from: result.finalSession.manifestURL)
        let raw = try JSONSerialization.jsonObject(
            with: Data(contentsOf: result.finalSession.transcriptJSON))
        XCTAssertTrue(markdown.contains("[00:00:01] **Me:** Hello"))
        XCTAssertTrue(markdown.contains("[00:00:03] **Them:** Welcome"))
        XCTAssertNotNil(raw as? [String: Any])
        XCTAssertEqual(manifest.lifecycle, .ready)
        XCTAssertEqual(manifest.transcript?.model, "test/model")
        XCTAssertNil(manifest.transcript?.processorID)
        XCTAssertNil(result.processingWarning)
    }

    func testRunClearsPreviousFailureOnRetry() throws {
        let root = try temporaryDirectory("transcription-retry-clears-failure")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = RecordingSession(root: root, start: Date(), appName: "zoom")
        try session.createFolder()
        try RecordingManifestStore.update(at: session.manifestURL) { manifest in
            manifest.lifecycle = .failed
            manifest.failure = RecordingFailureMetadata(
                occurredAt: Date(),
                stage: .transcription,
                message: "mlx_whisper exited with status 1")
        }

        let result = try RecordingTranscriptionService.run(
            session: session,
            configuration: RecordingTranscriptionConfiguration(
                mlxWhisperPath: "/unused",
                whisperModel: "test/model",
                agentConfiguration: .disabled),
            trackTranscriber: testTracks())

        let manifest = try RecordingManifestStore.load(
            from: result.finalSession.manifestURL)
        XCTAssertEqual(manifest.lifecycle, .ready)
        XCTAssertNil(manifest.failure)
    }

    func testRunAppliesOptInSourceTrackRetention() throws {
        let root = try temporaryDirectory("transcription-retention")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = RecordingSession(root: root, start: Date(), appName: "teams")
        try session.createFolder()
        try Data("mic".utf8).write(to: session.micURL)
        try Data("system".utf8).write(to: session.systemURL)
        try Data("mix".utf8).write(to: session.mixURL)
        let configuration = RecordingTranscriptionConfiguration(
            mlxWhisperPath: "/unused",
            whisperModel: "test/model",
            agentConfiguration: .disabled,
            retentionConfiguration: RetentionConfiguration(
                deleteSourceTracksAfterTranscription: true))

        let result = try RecordingTranscriptionService.run(
            session: session,
            configuration: configuration,
            trackTranscriber: testTracks())

        XCTAssertFalse(FileManager.default.fileExists(atPath: result.finalSession.micURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: result.finalSession.systemURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.finalSession.noteURL.path))
    }

    func testRunKeepsRawTranscriptWhenAgentFails() throws {
        let root = try temporaryDirectory("transcription-agent-failure")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = RecordingSession(
            root: root,
            start: Date(),
            appName: nil)
        try session.createFolder()
        let configuration = agentConfiguration()
        let tracks = RecordingTrackTranscriber { _, _ in
            TranscriptionTracks(
                mic: [WhisperSegment(start: 0, end: 1, text: "Raw words")],
                system: [])
        }
        let delays = RetryDelayRecorder()

        let result = try RecordingTranscriptionService.run(
            session: session,
            configuration: configuration,
            trackTranscriber: tracks,
            processorFactory: testProcessorFactory(
                executable: URL(fileURLWithPath: "/missing/transcript-agent")),
            retryController: testRetryController(delays))

        let markdown = try String(
            contentsOf: result.finalSession.noteURL,
            encoding: .utf8)
        let manifest = try RecordingManifestStore.load(
            from: result.finalSession.manifestURL)
        XCTAssertTrue(markdown.contains("Raw words"))
        XCTAssertEqual(
            result.processingWarning,
            TestCommandTranscriptProcessor.ProcessorError.missingExecutable.errorDescription)
        XCTAssertEqual(manifest.lifecycle, .ready)
        XCTAssertNil(manifest.transcript?.processorID)
        XCTAssertEqual(delays.values, [])
    }

    func testRunUsesSummaryTopicWhenAgentOmitsTopic() throws {
        let root = try temporaryDirectory("transcription-agent-missing-topic")
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("missing-topic-agent")
        let script = """
            #!/bin/sh
            /usr/bin/awk '
                {
                    print
                    if ($0 == "---") {
                        frontmatterMarkers++
                        if (frontmatterMarkers == 2) {
                            print ""
                            print "## Summary"
                            print ""
                            print "Greeting."
                        }
                    }
                }
            '
            """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o700))],
            ofItemAtPath: executable.path)
        let session = RecordingSession(
            root: root,
            start: Date(timeIntervalSince1970: 1_777_003_200),
            appName: "zoom")
        try session.createFolder()
        let configuration = agentConfiguration()
        let tracks = RecordingTrackTranscriber { _, _ in
            TranscriptionTracks(
                mic: [WhisperSegment(start: 0, end: 1, text: "Raw words")],
                system: [])
        }

        let result = try RecordingTranscriptionService.run(
            session: session,
            configuration: configuration,
            trackTranscriber: tracks,
            processorFactory: testProcessorFactory(executable: executable))

        let markdown = try String(
            contentsOf: result.finalSession.noteURL,
            encoding: .utf8)
        let manifest = try RecordingManifestStore.load(
            from: result.finalSession.manifestURL)
        XCTAssertEqual(result.finalSession.basename, "2026-04-24-greeting")
        XCTAssertNil(result.processingWarning)
        XCTAssertTrue(markdown.contains("Raw words"))
        XCTAssertTrue(markdown.contains("## Summary"))
        XCTAssertTrue(markdown.contains("cleaned=true, processor=test-command"))
        XCTAssertEqual(result.processorID, "test-command")
        XCTAssertEqual(manifest.transcript?.processorID, "test-command")
        XCTAssertEqual(manifest.transcript?.processing?.phase, .succeeded)
        XCTAssertEqual(manifest.transcript?.processing?.attempts, 1)
        XCTAssertNil(manifest.transcript?.processing?.lastError)
    }

    func testRunPersistsProcessedTranscriptWhenNoTopicCanBeDerived() throws {
        let root = try temporaryDirectory("transcription-agent-no-topics")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = RecordingSession(
            root: root,
            start: Date(timeIntervalSince1970: 1_777_003_200),
            appName: "zoom")
        try session.createFolder()

        let result = try RecordingTranscriptionService.run(
            session: session,
            configuration: agentConfiguration(),
            trackTranscriber: RecordingTrackTranscriber { _, _ in
                TranscriptionTracks(mic: [], system: [])
            },
            processorFactory: RecordingTranscriptProcessorFactory { _ in
                TopiclessTestTranscriptProcessor()
            })

        let markdown = try String(
            contentsOf: result.finalSession.noteURL,
            encoding: .utf8)
        let manifest = try RecordingManifestStore.load(
            from: result.finalSession.manifestURL)
        XCTAssertEqual(result.finalSession.noteURL, session.noteURL)
        XCTAssertTrue(markdown.contains("## Summary"))
        XCTAssertTrue(markdown.contains("cleaned=true, processor=topicless-test"))
        XCTAssertEqual(result.processorID, "topicless-test")
        XCTAssertNil(result.processingWarning)
        XCTAssertEqual(manifest.transcript?.processing?.phase, .succeeded)
        XCTAssertEqual(manifest.transcript?.processing?.attempts, 1)
    }

    func testRunNamesNoteFromSummaryWhenAgentOmitsTopic() throws {
        let root = try temporaryDirectory("transcription-agent-summary-topic")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = RecordingSession(
            root: root,
            start: Date(timeIntervalSince1970: 1_777_003_200),
            appName: "zoom")
        try session.createFolder()

        let result = try RecordingTranscriptionService.run(
            session: session,
            configuration: agentConfiguration(),
            trackTranscriber: RecordingTrackTranscriber { _, _ in
                TranscriptionTracks(mic: [], system: [
                    WhisperSegment(start: 0, end: 4, text: "Random chatter, random chatter again."),
                ])
            },
            processorFactory: RecordingTranscriptProcessorFactory { _ in
                TopiclessTestTranscriptProcessor(
                    summary: "The rate card changed. The rate card ships in March.")
            })

        XCTAssertEqual(result.finalSession.basename, "2026-04-24-rate-card")
    }

    func testRunRetriesContractFailureOnceAndPersistsSuccess() throws {
        let root = try temporaryDirectory("transcription-agent-auto-retry")
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("retrying-agent")
        let countFile = root.appendingPathComponent("attempts")
        let script = """
            #!/bin/sh
            count=0
            if [ -f "\(countFile.path)" ]; then count=$(cat "\(countFile.path)"); fi
            count=$((count + 1))
            printf '%s' "$count" > "\(countFile.path)"
            if [ "$count" -eq 1 ]; then
                cat
            else
                /usr/bin/awk '
                    BEGIN { print "<!-- topic: recovered-topic -->" }
                    {
                        print
                        if ($0 == "---") {
                            frontmatterMarkers++
                            if (frontmatterMarkers == 2) {
                                print ""
                                print "## Summary"
                                print ""
                                print "Raw words."
                            }
                        }
                    }
                '
            fi
            """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o700))],
            ofItemAtPath: executable.path)
        let session = RecordingSession(
            root: root,
            start: Date(timeIntervalSince1970: 1_777_003_200),
            appName: "zoom")
        try session.createFolder()

        let result = try RecordingTranscriptionService.run(
            session: session,
            configuration: agentConfiguration(),
            trackTranscriber: testTracks(),
            processorFactory: testProcessorFactory(executable: executable))

        let manifest = try RecordingManifestStore.load(
            from: result.finalSession.manifestURL)
        XCTAssertEqual(result.finalSession.basename, "2026-04-24-recovered-topic")
        XCTAssertEqual(result.processorID, "test-command")
        XCTAssertNil(result.processingWarning)
        XCTAssertEqual(manifest.transcript?.processing?.phase, .succeeded)
        XCTAssertEqual(manifest.transcript?.processing?.attempts, 2)
        XCTAssertNil(manifest.transcript?.processing?.lastError)
        XCTAssertEqual(try String(contentsOf: countFile, encoding: .utf8), "2")
    }

    func testRunRetriesTransientCapacityWithBackoffAndPersistsSuccess() throws {
        let root = try temporaryDirectory("transcription-capacity-retry")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = RecordingSession(
            root: root,
            start: Date(timeIntervalSince1970: 1_777_003_200),
            appName: "zoom")
        try session.createFolder()
        let processor = CapacityTestTranscriptProcessor(failuresBeforeSuccess: 2)
        let delays = RetryDelayRecorder()

        let result = try RecordingTranscriptionService.run(
            session: session,
            configuration: agentConfiguration(),
            trackTranscriber: testTracks(),
            processorFactory: RecordingTranscriptProcessorFactory { _ in processor },
            retryController: testRetryController(delays))

        let manifest = try RecordingManifestStore.load(
            from: result.finalSession.manifestURL)
        XCTAssertEqual(result.finalSession.basename, "2026-04-24-capacity-recovered")
        XCTAssertEqual(result.processorID, "capacity-test")
        XCTAssertNil(result.processingWarning)
        XCTAssertEqual(processor.attemptCount, 3)
        XCTAssertEqual(delays.values, [5, 20])
        XCTAssertEqual(manifest.transcript?.processing?.attempts, 3)
        XCTAssertEqual(manifest.transcript?.processing?.phase, .succeeded)
    }

    func testRunStopsAfterCapacityRetryBudgetIsExhausted() throws {
        let root = try temporaryDirectory("transcription-capacity-exhausted")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = RecordingSession(
            root: root,
            start: Date(timeIntervalSince1970: 1_777_003_200),
            appName: "zoom")
        try session.createFolder()
        let processor = CapacityTestTranscriptProcessor(failuresBeforeSuccess: 10)
        let delays = RetryDelayRecorder()

        let result = try RecordingTranscriptionService.run(
            session: session,
            configuration: agentConfiguration(),
            trackTranscriber: testTracks(),
            processorFactory: RecordingTranscriptProcessorFactory { _ in processor },
            retryController: testRetryController(delays))

        let manifest = try RecordingManifestStore.load(
            from: result.finalSession.manifestURL)
        XCTAssertNil(result.processorID)
        XCTAssertTrue(result.processingWarning?.contains(
            "Automatic capacity retries exhausted after 4 attempts.") == true)
        XCTAssertEqual(processor.attemptCount, 4)
        XCTAssertEqual(delays.values, [5, 20, 60])
        XCTAssertEqual(manifest.transcript?.processing?.attempts, 4)
        XCTAssertEqual(manifest.transcript?.processing?.phase, .failed)
    }

    func testRunRepairsContentLossWithoutRetryingAgent() throws {
        let root = try temporaryDirectory("transcription-agent-content-repair")
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("lossy-agent")
        let countFile = root.appendingPathComponent("attempts")
        let script = """
            #!/bin/sh
            count=0
            if [ -f "\(countFile.path)" ]; then count=$(cat "\(countFile.path)"); fi
            count=$((count + 1))
            printf '%s' "$count" > "\(countFile.path)"
            /usr/bin/awk '
                BEGIN { print "<!-- topic: recovered-content -->" }
                {
                    if (index($0, "[00:00:00] **Me:**") == 1) {
                        print "[00:00:00] **Me:** We reviewed the launch plan."
                        next
                    }
                    print
                    if ($0 == "---") {
                        frontmatterMarkers++
                        if (frontmatterMarkers == 2) {
                            print ""
                            print "## Summary"
                            print ""
                            print "The team reviewed the launch plan and operational readiness."
                        }
                    }
                }
            '
            """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o700))],
            ofItemAtPath: executable.path)
        let session = RecordingSession(
            root: root,
            start: Date(timeIntervalSince1970: 1_777_003_200),
            appName: "zoom")
        try session.createFolder()
        let originalTurn = "We reviewed the launch plan customer migration rollback monitoring "
            + "and ownership."
        let context = "The team confirmed testing documentation support staffing release timing "
            + "readiness dependencies risks customer communications approvals metrics dashboards "
            + "escalation training and operations."
        let tracks = RecordingTrackTranscriber { _, _ in
            TranscriptionTracks(
                mic: [WhisperSegment(start: 0, end: 1, text: originalTurn)],
                system: [WhisperSegment(start: 3, end: 4, text: context)])
        }

        let result = try RecordingTranscriptionService.run(
            session: session,
            configuration: agentConfiguration(),
            trackTranscriber: tracks,
            processorFactory: testProcessorFactory(executable: executable))

        let markdown = try String(
            contentsOf: result.finalSession.noteURL,
            encoding: .utf8)
        let manifest = try RecordingManifestStore.load(
            from: result.finalSession.manifestURL)
        XCTAssertEqual(result.finalSession.basename, "2026-04-24-recovered-content")
        XCTAssertEqual(result.processorID, "test-command")
        XCTAssertNil(result.processingWarning)
        XCTAssertTrue(markdown.contains("[00:00:00] **Me:** \(originalTurn)"))
        XCTAssertTrue(markdown.contains("## Summary"))
        XCTAssertEqual(manifest.transcript?.processing?.phase, .succeeded)
        XCTAssertEqual(manifest.transcript?.processing?.attempts, 1)
        XCTAssertEqual(try String(contentsOf: countFile, encoding: .utf8), "1")
    }

    func testRetryProcessingUsesExistingMarkdownWithoutRunningWhisper() throws {
        let root = try temporaryDirectory("transcript-processing-retry")
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("valid-agent")
        try makeValidAgent(at: executable)
        let session = RecordingSession(
            root: root,
            start: Date(timeIntervalSince1970: 1_777_003_200),
            appName: "zoom")
        try session.createFolder()
        let rawMarkdown = TranscriptFormatter.format(
            mic: [WhisperSegment(start: 0, end: 1, text: "Raw words")],
            system: [],
            header: .init(
                date: "2026-04-24",
                app: "zoom",
                duration: "00:00:01",
                model: "test/model"))
        try rawMarkdown.write(
            to: session.noteURL,
            atomically: true,
            encoding: .utf8)
        let rawJSON = Data("raw-transcript-sentinel".utf8)
        try rawJSON.write(to: session.transcriptJSON)
        try RecordingManifestStore.update(at: session.manifestURL) { manifest in
            manifest.lifecycle = .ready
            manifest.transcript = TranscriptRunMetadata(
                completedAt: Date(),
                model: "test/model",
                processing: TranscriptProcessingMetadata(
                    processorID: "test-command",
                    phase: .failed,
                    attempts: 2,
                    lastAttemptedAt: Date(),
                    lastError: "previous failure"))
        }

        let result = try RecordingTranscriptionService.retryProcessing(
            session: session,
            configuration: agentConfiguration(),
            processorFactory: testProcessorFactory(executable: executable))

        let manifest = try RecordingManifestStore.load(
            from: result.finalSession.manifestURL)
        XCTAssertEqual(result.finalSession.basename, "2026-04-24-planning")
        XCTAssertEqual(result.processorID, "test-command")
        XCTAssertEqual(manifest.transcript?.processing?.attempts, 3)
        XCTAssertEqual(manifest.transcript?.processing?.phase, .succeeded)
        XCTAssertEqual(try Data(contentsOf: result.finalSession.transcriptJSON), rawJSON)
    }

    func testRetryProcessingRecoversRunInterruptedBeforeManifestCompleted() throws {
        let root = try temporaryDirectory("transcript-processing-interrupted")
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("valid-agent")
        try makeValidAgent(at: executable)
        let session = RecordingSession(
            root: root,
            start: Date(timeIntervalSince1970: 1_777_003_200),
            appName: "zoom")
        try session.createFolder()
        let rawMarkdown = TranscriptFormatter.format(
            mic: [WhisperSegment(start: 0, end: 1, text: "Raw words")],
            system: [],
            header: .init(
                date: "2026-04-24",
                app: "zoom",
                duration: "00:00:01",
                model: "test/model"))
        try rawMarkdown.write(
            to: session.noteURL,
            atomically: true,
            encoding: .utf8)
        try RecordingManifestStore.update(at: session.manifestURL) { manifest in
            manifest.lifecycle = .transcribing
        }

        let result = try RecordingTranscriptionService.retryProcessing(
            session: session,
            configuration: agentConfiguration(),
            processorFactory: testProcessorFactory(executable: executable))

        let manifest = try RecordingManifestStore.load(
            from: result.finalSession.manifestURL)
        XCTAssertEqual(result.processorID, "test-command")
        XCTAssertEqual(manifest.lifecycle, .ready)
        XCTAssertEqual(manifest.transcript?.processorID, "test-command")
        XCTAssertEqual(manifest.transcript?.processing?.phase, .succeeded)
        XCTAssertEqual(manifest.transcript?.processing?.attempts, 1)
    }

    func testRetryProcessingWritesSafeTranscriptWithoutTopicNamedFromSummary() throws {
        let root = try temporaryDirectory("transcript-processing-retry-no-topic")
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("agent-without-topic")
        let script = """
            #!/bin/sh
            /usr/bin/awk '
                {
                    print
                    if ($0 == "---") {
                        frontmatterMarkers++
                        if (frontmatterMarkers == 2) {
                            print ""
                            print "## Summary"
                            print ""
                            print "Raw words."
                        }
                    }
                }
            '
            """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o700))],
            ofItemAtPath: executable.path)
        let session = RecordingSession(
            root: root,
            start: Date(timeIntervalSince1970: 1_777_003_200),
            appName: "zoom")
        try session.createFolder()
        let rawMarkdown = TranscriptFormatter.format(
            mic: [WhisperSegment(start: 0, end: 1, text: "Raw words")],
            system: [],
            header: .init(
                date: "2026-04-24",
                app: "zoom",
                duration: "00:00:01",
                model: "test/model"))
        try rawMarkdown.write(
            to: session.noteURL,
            atomically: true,
            encoding: .utf8)
        try RecordingManifestStore.update(at: session.manifestURL) { manifest in
            manifest.lifecycle = .ready
            manifest.transcript = TranscriptRunMetadata(
                completedAt: Date(),
                model: "test/model",
                processing: TranscriptProcessingMetadata(
                    processorID: "test-command",
                    phase: .failed,
                    attempts: 2,
                    lastAttemptedAt: Date(),
                    lastError: "previous failure"))
        }

        let result = try RecordingTranscriptionService.retryProcessing(
            session: session,
            configuration: agentConfiguration(),
            processorFactory: testProcessorFactory(executable: executable))

        let markdown = try String(contentsOf: result.finalSession.noteURL, encoding: .utf8)
        let manifest = try RecordingManifestStore.load(from: result.finalSession.manifestURL)
        XCTAssertEqual(result.finalSession.basename, "2026-04-24-raw-words")
        XCTAssertTrue(markdown.contains("## Summary"))
        XCTAssertTrue(markdown.contains("cleaned=true, processor=test-command"))
        XCTAssertEqual(result.processorID, "test-command")
        XCTAssertNil(result.processingWarning)
        XCTAssertEqual(manifest.transcript?.processing?.attempts, 3)
        XCTAssertEqual(manifest.transcript?.processing?.phase, .succeeded)
    }

    func testRunUsesLocalTopicWhenAgentIsDisabled() throws {
        let root = try temporaryDirectory("transcription-local-topic")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = RecordingSession(
            root: root,
            start: Date(timeIntervalSince1970: 1_777_003_200),
            appName: "zoom")
        try session.createFolder()
        let tracks = RecordingTrackTranscriber { _, _ in
            TranscriptionTracks(
                mic: [],
                system: [
                    WhisperSegment(start: 0, end: 1, text: "Review the fee cycle."),
                    WhisperSegment(start: 2, end: 3, text: "The fee cycle changed."),
                ])
        }

        let result = try RecordingTranscriptionService.run(
            session: session,
            configuration: RecordingTranscriptionConfiguration(
                mlxWhisperPath: "/unused",
                whisperModel: "test/model",
                agentConfiguration: .disabled),
            trackTranscriber: tracks)

        XCTAssertEqual(result.finalSession.basename, "2026-04-24-fee-cycle")
        XCTAssertNil(result.processorID)
    }

    func testRunFinalizesCrashSafeCaptureBeforeTranscribing() throws {
        let root = try temporaryDirectory("transcription-finalize-capture")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = RecordingSession(root: root, start: Date(), appName: "zoom")
        try session.createFolder()
        let format = try XCTUnwrap(
            AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        buffer.frameLength = buffer.frameCapacity
        let writer = CaptureTrackWriter(url: session.systemCaptureURL)
        try writer.append(buffer, presentationTime: 0, arrivalOffset: 0)
        writer.close()
        let sawFinalizedTrack = LockedFlag()
        let tracks = RecordingTrackTranscriber { session, _ in
            if CaptureTrackWriter.isReadableAudio(session.systemURL) {
                sawFinalizedTrack.set()
            }
            return TranscriptionTracks(mic: [], system: [])
        }

        _ = try RecordingTranscriptionService.run(
            session: session,
            configuration: RecordingTranscriptionConfiguration(
                mlxWhisperPath: "/unused",
                whisperModel: "test/model",
                agentConfiguration: .disabled),
            trackTranscriber: tracks)

        XCTAssertTrue(sawFinalizedTrack.value)
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.systemCaptureURL.path))
    }

    func testProcessorCleanupWarningKeepsSuccessfulResult() throws {
        let root = try temporaryDirectory("transcription-processor-warning")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = RecordingSession(
            root: root,
            start: Date(timeIntervalSince1970: 1_777_003_200),
            appName: "zoom")
        try session.createFolder()

        let result = try RecordingTranscriptionService.run(
            session: session,
            configuration: agentConfiguration(),
            trackTranscriber: testTracks(),
            processorFactory: RecordingTranscriptProcessorFactory { _ in
                WarningTestTranscriptProcessor()
            })

        let manifest = try RecordingManifestStore.load(from: result.finalSession.manifestURL)
        XCTAssertEqual(result.processorID, "warning-test")
        XCTAssertNil(result.processingWarning)
        XCTAssertEqual(manifest.transcript?.processing?.phase, .succeeded)
        XCTAssertEqual(manifest.transcript?.processing?.lastError, "session cleanup failed")
    }

    func testRunKeepsGenericNameForEmptyTranscript() throws {
        let root = try temporaryDirectory("transcription-empty-topic")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = RecordingSession(
            root: root,
            start: Date(timeIntervalSince1970: 1_777_003_200),
            appName: "zoom")
        try session.createFolder()

        let result = try RecordingTranscriptionService.run(
            session: session,
            configuration: RecordingTranscriptionConfiguration(
                mlxWhisperPath: "/unused",
                whisperModel: "test/model",
                agentConfiguration: .disabled),
            trackTranscriber: RecordingTrackTranscriber { _, _ in
                TranscriptionTracks(mic: [], system: [])
            })

        XCTAssertEqual(result.finalSession.basename, session.basename)
    }

    func testRunKeepsRawTranscriptWhenFinalRenameFails() throws {
        let root = try temporaryDirectory("transcription-agent-rename-failure")
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("valid-agent")
        try makeValidAgent(at: executable)
        let session = RecordingSession(
            root: root,
            start: Date(timeIntervalSince1970: 1_777_003_200),
            appName: "zoom")
        try session.createFolder()
        let configuration = agentConfiguration()
        let tracks = testTracks()
        let finalizer = RecordingFinalizerRunner { _, _ in
            throw TestError.renameFailed
        }

        let result = try RecordingTranscriptionService.run(
            session: session,
            configuration: configuration,
            trackTranscriber: tracks,
            processorFactory: testProcessorFactory(executable: executable),
            finalizer: finalizer)

        let markdown = try String(contentsOf: session.noteURL, encoding: .utf8)
        let manifest = try RecordingManifestStore.load(from: session.manifestURL)
        XCTAssertEqual(result.finalSession.basename, session.basename)
        XCTAssertEqual(result.processingWarning, TestError.renameFailed.errorDescription)
        XCTAssertTrue(markdown.contains("Raw words"))
        XCTAssertFalse(markdown.contains("## Summary"))
        XCTAssertNil(result.processorID)
        XCTAssertNil(manifest.transcript?.processorID)
    }

    func testRunRenamesBeforeCommittingProcessedTranscript() throws {
        let root = try temporaryDirectory("transcription-agent-success")
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("valid-agent")
        try makeValidAgent(at: executable)
        let session = RecordingSession(
            root: root,
            start: Date(timeIntervalSince1970: 1_777_003_200),
            appName: "zoom")
        try session.createFolder()

        let result = try RecordingTranscriptionService.run(
            session: session,
            configuration: agentConfiguration(),
            trackTranscriber: testTracks(),
            processorFactory: testProcessorFactory(executable: executable))

        let markdown = try String(
            contentsOf: result.finalSession.noteURL,
            encoding: .utf8)
        let manifest = try RecordingManifestStore.load(
            from: result.finalSession.manifestURL)
        XCTAssertEqual(result.finalSession.basename, "2026-04-24-planning")
        XCTAssertTrue(markdown.contains("## Summary"))
        XCTAssertTrue(markdown.contains("cleaned=true, processor=test-command"))
        XCTAssertEqual(result.processorID, "test-command")
        XCTAssertEqual(manifest.transcript?.processorID, "test-command")
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.noteURL.path))
    }

    func testRunKeepsTheRenamedTranscriptWhenTheProcessedNoteCannotBeWritten() throws {
        let root = try temporaryDirectory("transcription-write-after-rename")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = RecordingSession(root: root, start: Date(), appName: "zoom")
        try session.createFolder()
        let locked = LockedNote()
        defer { locked.unlock() }

        let result = try RecordingTranscriptionService.run(
            session: session,
            configuration: agentConfiguration(),
            trackTranscriber: testTracks(),
            processorFactory: .init { _ in SummaryProcessor() },
            finalizer: .init { session, slug in
                let note = try RecordingFinalizer.move(session, toTopicSlug: slug)
                try locked.lock(note)
                return note
            })

        XCTAssertNotEqual(result.finalSession.noteURL, session.noteURL)
        XCTAssertNotNil(result.processingWarning)
        let manifest = try RecordingManifestStore.load(from: result.finalSession.manifestURL)
        XCTAssertEqual(manifest.lifecycle, .ready)
        XCTAssertEqual(manifest.transcript?.processing?.phase, .failed)
        XCTAssertEqual(try RecordingRecovery.recover(root: root, excluding: []).queued, [])
    }

    func testRunWhoseLastStateIsNotSavedIsNotTranscribedAgainAfterRestart() throws {
        let root = try temporaryDirectory("transcription-manifest-after-rename")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = RecordingSession(root: root, start: Date(), appName: "zoom")
        try session.createFolder()
        let locked = LockedNote()
        defer { locked.unlock() }

        let result = try RecordingTranscriptionService.run(
            session: session,
            configuration: agentConfiguration(),
            trackTranscriber: testTracks(),
            processorFactory: .init { _ in SummaryProcessor() },
            finalizer: .init { session, slug in
                let note = try RecordingFinalizer.move(session, toTopicSlug: slug)
                // Atomic writes need to create a file next to the manifest.
                try locked.lock(RecordingSession(existingNote: note).assetDir)
                return note
            })
        locked.unlock()

        XCTAssertTrue(result.processingWarning?.contains("transcript is saved") == true)
        XCTAssertEqual(
            try RecordingManifestStore.load(from: result.finalSession.manifestURL).lifecycle,
            .transcribing)
        let outcome = try RecordingRecovery.recover(root: root, excluding: [])
        XCTAssertEqual(outcome.queued, [])
        XCTAssertEqual(outcome.completed.map(\.lastPathComponent), [result.finalSession.noteURL.lastPathComponent])
        let manifest = try RecordingManifestStore.load(from: result.finalSession.manifestURL)
        XCTAssertEqual(manifest.lifecycle, .ready)
        XCTAssertEqual(manifest.transcript?.model, "test/model")
        XCTAssertEqual(manifest.transcript?.processorID, "test-agent")
    }

    func testRetryDoesNotSendAFinishedNoteToTheAgentAgain() throws {
        let root = try temporaryDirectory("retry-finished-note")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = RecordingSession(root: root, start: Date(), appName: "zoom")
        try session.createFolder()
        let first = try RecordingTranscriptionService.run(
            session: session,
            configuration: agentConfiguration(),
            trackTranscriber: testTracks(),
            processorFactory: .init { _ in SummaryProcessor() })
        // The state of that run was never saved.
        try RecordingManifestStore.update(at: first.finalSession.manifestURL) { manifest in
            manifest.transcript?.processorID = nil
        }

        let retried = try RecordingTranscriptionService.retryProcessing(
            session: first.finalSession,
            configuration: agentConfiguration(),
            processorFactory: .init { _ in UnexpectedProcessor() })

        XCTAssertEqual(retried.processorID, "test-agent")
        XCTAssertNil(retried.processingWarning)
    }

    func testRetryReportsTheRenamedNoteWhenItsStateCannotBeSaved() throws {
        let root = try temporaryDirectory("retry-manifest-after-rename")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = RecordingSession(root: root, start: Date(), appName: "zoom")
        try session.createFolder()
        let note = TranscriptFormatter.format(
            mic: [WhisperSegment(start: 0, end: 1, text: "Hello")],
            system: [],
            header: .init(date: "2026-12-01", app: "zoom", duration: "00:00:01", model: "test/model"))
        try note.write(to: session.noteURL, atomically: true, encoding: .utf8)
        let locked = LockedNote()
        defer { locked.unlock() }

        let result = try RecordingTranscriptionService.retryProcessing(
            session: session,
            configuration: agentConfiguration(),
            processorFactory: .init { _ in SummaryProcessor() },
            finalizer: .init { session, slug in
                let note = try RecordingFinalizer.move(session, toTopicSlug: slug)
                try locked.lock(RecordingSession(existingNote: note).assetDir)
                return note
            })

        XCTAssertTrue(result.finalSession.basename.hasSuffix("release-plan"))
        XCTAssertTrue(result.processingWarning?.contains("transcript is saved") == true)
    }

    func testRunSaysWhenOnlyOneTrackCouldBeRead() throws {
        let root = try temporaryDirectory("transcription-one-track")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = RecordingSession(root: root, start: Date(), appName: "zoom")
        try session.createFolder()
        try Data("broken".utf8).write(to: session.micCaptureURL)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24_000))
        buffer.frameLength = 24_000
        let writer = CaptureTrackWriter(url: session.systemCaptureURL)
        try writer.append(buffer, presentationTime: 0, arrivalOffset: 0)
        writer.close()

        let result = try RecordingTranscriptionService.run(
            session: session,
            configuration: RecordingTranscriptionConfiguration(
                mlxWhisperPath: "/unused", whisperModel: "test/model", agentConfiguration: .disabled),
            trackTranscriber: testTracks())

        XCTAssertTrue(result.processingWarning?.contains("only one side") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.finalSession.micCaptureURL.path))
    }

    func testRunKeepsSourceTracksWhenThereIsNoCombinedAudio() throws {
        let root = try temporaryDirectory("transcription-retention-no-mix")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = RecordingSession(root: root, start: Date(), appName: "teams")
        try session.createFolder()
        try Data("mic".utf8).write(to: session.micURL)

        let result = try RecordingTranscriptionService.run(
            session: session,
            configuration: RecordingTranscriptionConfiguration(
                mlxWhisperPath: "/unused",
                whisperModel: "test/model",
                agentConfiguration: .disabled,
                retentionConfiguration: RetentionConfiguration(
                    deleteSourceTracksAfterTranscription: true)),
            trackTranscriber: testTracks())

        XCTAssertTrue(FileManager.default.fileExists(atPath: result.finalSession.micURL.path))
    }

    private struct SummaryProcessor: TranscriptProcessing {
        let id = "test-agent"
        func process(_ markdown: String, correction: String?) throws -> TranscriptProcessingResult? {
            TranscriptProcessingResult(markdown: markdown, topicSlug: "release-plan")
        }
    }

    private struct UnexpectedProcessor: TranscriptProcessing {
        let id = "test-agent"
        func process(_ markdown: String, correction: String?) throws -> TranscriptProcessingResult? {
            XCTFail("the note was already processed")
            return nil
        }
    }

    /// Makes one path refuse writes, like a disk that fails at that moment.
    private final class LockedNote: @unchecked Sendable {
        private var url: URL?
        func lock(_ url: URL) throws {
            try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: url.path)
            self.url = url
        }
        func unlock() {
            guard let url else { return }
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: url.path)
        }
    }

    private func agentConfiguration() -> RecordingTranscriptionConfiguration {
        RecordingTranscriptionConfiguration(
            mlxWhisperPath: "/unused",
            whisperModel: "test/model",
            agentConfiguration: .kiroCLI)
    }

    private func testProcessorFactory(
        executable: URL
    ) -> RecordingTranscriptProcessorFactory {
        RecordingTranscriptProcessorFactory { _ in
            TestCommandTranscriptProcessor(executable: executable)
        }
    }

    private func testRetryController(
        _ recorder: RetryDelayRecorder
    ) -> TranscriptProcessingRetryController {
        TranscriptProcessingRetryController(
            capacityDelays: [5, 20, 60],
            sleep: recorder.record)
    }

    private func testTracks() -> RecordingTrackTranscriber {
        RecordingTrackTranscriber { _, _ in
            TranscriptionTracks(
                mic: [WhisperSegment(start: 0, end: 1, text: "Raw words")],
                system: [])
        }
    }

    private func makeValidAgent(at executable: URL) throws {
        let script = """
            #!/bin/sh
            /usr/bin/awk '
                BEGIN { print "<!-- topic: planning -->" }
                {
                    print
                    if ($0 == "---") {
                        frontmatterMarkers++
                        if (frontmatterMarkers == 2) {
                            print ""
                            print "## Summary"
                            print ""
                            print "Raw words."
                        }
                    }
                }
            '
            """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o700))],
            ofItemAtPath: executable.path)
    }

    private func temporaryDirectory(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "meetscribe-\(label)-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true)
        return url
    }

    private enum TestError: Error, LocalizedError {
        case renameFailed

        var errorDescription: String? {
            "rename failed"
        }
    }
}

private struct TestCommandTranscriptProcessor: TranscriptProcessing {
    let id = "test-command"
    let executable: URL

    enum ProcessorError: Error, LocalizedError, Equatable, TranscriptProcessorRetryableError {
        case missingExecutable
        case invalidOutput(TranscriptValidationFailure)

        var errorDescription: String? {
            switch self {
            case .missingExecutable:
                "The test transcript processor is unavailable."
            case .invalidOutput(let failure):
                "The test transcript processor returned unsafe Markdown: \(failure.localizedDescription)."
            }
        }

        var retryInstruction: String {
            switch self {
            case .invalidOutput(let failure):
                "Correct this validation failure: \(failure.localizedDescription)."
            case .missingExecutable:
                ""
            }
        }
    }

    func process(
        _ markdown: String,
        correction: String?
    ) throws -> TranscriptProcessingResult? {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw ProcessorError.missingExecutable
        }
        let output = try Subprocess.run(
            executable.path,
            correction.map { [$0] } ?? [],
            stdin: markdown,
            timeout: TranscriptProcessorSupport.timeout(for: markdown),
            environment: Subprocess.restrictedEnvironment)
        let (slug, body) = TranscriptProcessorSupport.extractTopic(output)
        switch TranscriptProcessorSupport.safeProcessedTranscript(
            original: markdown,
            processed: body)
        {
        case .success(let repaired):
            return TranscriptProcessingResult(
                markdown: repaired,
                topicSlug: slug)
        case .failure(let failure):
            throw ProcessorError.invalidOutput(failure)
        }
    }
}

private final class CapacityTestTranscriptProcessor: TranscriptProcessing, @unchecked Sendable {
    let id = "capacity-test"
    private let lock = NSLock()
    private var failuresRemaining: Int
    private var attempts = 0

    init(failuresBeforeSuccess: Int) {
        failuresRemaining = failuresBeforeSuccess
    }

    var attemptCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return attempts
    }

    func process(
        _ markdown: String,
        correction: String?
    ) throws -> TranscriptProcessingResult? {
        lock.lock()
        attempts += 1
        let shouldFail = failuresRemaining > 0
        if shouldFail { failuresRemaining -= 1 }
        lock.unlock()
        if shouldFail {
            throw KiroCleaner.CleanError.transientCapacity("simulated capacity limit")
        }
        return TranscriptProcessingResult(
            markdown: markdown.replacingOccurrences(
                of: "## Transcript",
                with: "## Summary\n\nRecovered after capacity.\n\n## Transcript"),
            topicSlug: "capacity-recovered")
    }
}

private struct TopiclessTestTranscriptProcessor: TranscriptProcessing {
    let id = "topicless-test"
    var summary = "No speech was detected."

    func process(
        _ markdown: String,
        correction: String?
    ) throws -> TranscriptProcessingResult? {
        TranscriptProcessingResult(
            markdown: markdown.replacingOccurrences(
                of: "## Transcript",
                with: "## Summary\n\n\(summary)\n\n## Transcript"),
            topicSlug: nil)
    }
}

private struct WarningTestTranscriptProcessor: TranscriptProcessing {
    let id = "warning-test"

    func process(
        _ markdown: String,
        correction: String?
    ) throws -> TranscriptProcessingResult? {
        TranscriptProcessingResult(
            markdown: markdown.replacingOccurrences(
                of: "## Transcript",
                with: "## Summary\n\nRaw words.\n\n## Transcript"),
            topicSlug: "warning-topic",
            warning: "session cleanup failed")
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func set() { lock.withLock { flag = true } }
    var value: Bool { lock.withLock { flag } }
}

private final class RetryDelayRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [TimeInterval] = []

    var values: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func record(_ delay: TimeInterval) {
        lock.lock()
        recorded.append(delay)
        lock.unlock()
    }
}
