import XCTest
@testable import MeetScribe

final class KiroCleanerTests: XCTestCase {
    func testExtractMarkdownStripsKiroFraming() {
        let output = """
            \u{001B}[mWARNING: ignored
            ------

            \u{001B}[m> \u{001B}[0m<!-- topic: planning -->
            ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
            date: 2026-08-20
            ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

            \u{001B}[m\u{001B}[1m## Summary\u{001B}[0m
            Summary.

            \u{001B}[m\u{001B}[1m## Transcript\u{001B}[0m
            [00:00:01] \u{001B}[1mMe:\u{001B}[22m Hello.

            <!-- meetscribe: app=manual, duration=00:00:02, model=test, cleaned=false, processor=none -->

             ▸ Credits: 1.0
            """

        let markdown = KiroCleaner.extractMarkdown(from: output)

        XCTAssertTrue(markdown.hasPrefix("<!-- topic: planning -->"))
        XCTAssertTrue(markdown.contains("---\ndate: 2026-08-20\n---"))
        XCTAssertTrue(markdown.contains("## Summary"))
        XCTAssertTrue(markdown.contains("[00:00:01] **Me:** Hello."))
        XCTAssertFalse(markdown.contains("Credits:"))
        XCTAssertFalse(markdown.contains("\u{001B}"))
    }

    func testExtractMarkdownFindsFrontmatterWhenKiroOmitsTopic() {
        let output = """
            \u{001B}[mWARNING: ignored
            ------

            \u{001B}[m> \u{001B}[0m━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
            date: 2026-08-20
            ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

            \u{001B}[m\u{001B}[1m## Summary\u{001B}[0m
            Greeting.

            \u{001B}[m\u{001B}[1m## Transcript\u{001B}[0m
            [00:00:01] \u{001B}[1mMe:\u{001B}[22m Hello.

            <!-- meetscribe: app=manual, duration=00:00:02, model=test, cleaned=false, processor=none -->

             ▸ Credits: 1.0
            """

        let markdown = KiroCleaner.extractMarkdown(from: output)

        XCTAssertTrue(markdown.hasPrefix("---\ndate: 2026-08-20\n---"))
        XCTAssertTrue(markdown.contains("## Summary"))
        XCTAssertTrue(markdown.contains("[00:00:01] **Me:** Hello."))
        XCTAssertFalse(markdown.contains("WARNING:"))
        XCTAssertFalse(markdown.contains("Credits:"))
    }

    func testLiveKiroSmokeWhenRequested() throws {
        guard ProcessInfo.processInfo.environment["MEETSCRIBE_LIVE_KIRO"] == "1" else {
            throw XCTSkip("Set MEETSCRIBE_LIVE_KIRO=1 to run the authenticated Kiro smoke test.")
        }

        let result = try XCTUnwrap(KiroCleaner.clean(
            originalTranscript(),
            binary: ProcessInfo.processInfo.environment["MEETSCRIBE_LIVE_KIRO_BINARY"]))

        XCTAssertFalse(try XCTUnwrap(result.topicSlug).isEmpty)
        XCTAssertTrue(result.markdown.contains("## Summary"))
        XCTAssertTrue(result.markdown.contains("[00:00:01] **Me:**"))
    }

    func testCleanUsesToolFreeAgentAndDeletesTemporarySession() throws {
        let root = try temporaryDirectory("kiro-cleaner")
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("fake-kiro")
        let argumentsLog = root.appendingPathComponent("arguments.log")
        let stdinLog = root.appendingPathComponent("stdin.log")
        let environmentLog = root.appendingPathComponent("environment.log")
        let workspaceLog = root.appendingPathComponent("workspace.log")
        let agentLog = root.appendingPathComponent("agent.json")
        let deletionLog = root.appendingPathComponent("deletion.log")
        let processed = processedTranscript()
        let script = """
            #!/bin/sh
            case " $* " in
              *" --list-sessions "*)
                printf '[{"sessions":[{"sessionId":"temporary-session"}]}]'
                exit 0
                ;;
              *" --delete-session "*)
                printf '%s' "$3" > "\(deletionLog.path)"
                exit 0
                ;;
            esac
            printf '<%s>\\n' "$@" > "\(argumentsLog.path)"
            cat > "\(stdinLog.path)"
            printf '%s' "${AWS_SECRET_ACCESS_KEY-unset}" > "\(environmentLog.path)"
            pwd > "\(workspaceLog.path)"
            cp "$PWD/.kiro/agents/\(KiroCleaner.agentName).json" "\(agentLog.path)"
            printf '\\033[m> \\033[0m'
            cat <<'MEETSCRIBE_OUTPUT'
            \(processed)
            MEETSCRIBE_OUTPUT
            printf '\\n ▸ Credits: 0.1 • Time: 1s\\n'
            """
        try makeExecutable(script, at: executable)
        setenv("AWS_SECRET_ACCESS_KEY", "must-not-leak", 1)
        defer { unsetenv("AWS_SECRET_ACCESS_KEY") }

        let result = try XCTUnwrap(
            KiroCleaner.clean(originalTranscript(), binary: executable.path))

        XCTAssertEqual(result.topicSlug, "planning")
        XCTAssertTrue(result.markdown.contains("## Summary"))
        let arguments = try String(contentsOf: argumentsLog, encoding: .utf8)
        XCTAssertTrue(arguments.contains("<chat>"))
        XCTAssertTrue(arguments.contains("<--agent>"))
        XCTAssertTrue(arguments.contains("<\(KiroCleaner.agentName)>"))
        XCTAssertTrue(arguments.contains("<--no-interactive>"))
        XCTAssertTrue(arguments.contains("<--wrap>"))
        XCTAssertTrue(arguments.contains("<never>"))
        XCTAssertFalse(arguments.contains("Transcript follows:"))
        XCTAssertTrue(
            try String(contentsOf: stdinLog, encoding: .utf8)
                .contains("Transcript follows:"))
        XCTAssertEqual(
            try String(contentsOf: environmentLog, encoding: .utf8),
            "unset")
        XCTAssertTrue(
            try String(contentsOf: agentLog, encoding: .utf8)
                .contains(#""tools": []"#))
        XCTAssertEqual(
            try String(contentsOf: deletionLog, encoding: .utf8),
            "temporary-session")
        let workspace = try String(contentsOf: workspaceLog, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace))
    }

    func testCleanRestoresSourceTurnWhenKiroDropsContent() throws {
        let root = try temporaryDirectory("kiro-content-repair")
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("fake-kiro")
        let context = "We confirmed staffing timing support readiness dependencies risks customer "
            + "communications approvals metrics dashboards escalation training operations ownership "
            + "launch migration rollback monitoring testing documentation release planning review cadence."
        let originalTurn = "We reviewed the launch plan customer migration rollback monitoring "
            + "and ownership."
        let processed = processedTranscript("""
        [00:00:01] **Me:** We reviewed the launch plan.
        [00:00:02] **Them:** \(context)
        """)
        let script = """
            #!/bin/sh
            case " $* " in
              *" --list-sessions "*)
                printf '[{"sessions":[{"sessionId":"temporary-session"}]}]'
                exit 0
                ;;
              *" --delete-session "*)
                exit 0
                ;;
            esac
            cat <<'MEETSCRIBE_OUTPUT'
            \(processed)
            MEETSCRIBE_OUTPUT
            """
        try makeExecutable(script, at: executable)

        let result = try XCTUnwrap(KiroCleaner.clean(
            originalTranscript("""
            [00:00:01] **Me:** \(originalTurn)
            [00:00:02] **Them:** \(context)
            """),
            binary: executable.path))

        XCTAssertEqual(result.topicSlug, "planning")
        XCTAssertTrue(result.markdown.contains("[00:00:01] **Me:** \(originalTurn)"))
        XCTAssertTrue(result.markdown.contains("## Summary"))
    }

    func testCleanAcceptsSafeTranscriptWhenKiroOmitsTopic() throws {
        let root = try temporaryDirectory("kiro-missing-topic")
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("fake-kiro")
        let script = """
            #!/bin/sh
            case " $* " in
              *" --list-sessions "*)
                printf '[{"sessions":[{"sessionId":"temporary-session"}]}]'
                exit 0
                ;;
              *" --delete-session "*)
                exit 0
                ;;
            esac
            cat <<'MEETSCRIBE_OUTPUT'
            ---
            date: 2026-08-20
            attendees: []
            tags: [meeting, transcript]
            ---

            ## Summary

            Greeting.

            ## Transcript

            [00:00:01] **Me:** Hello.

            <!-- meetscribe: app=manual, duration=00:00:02, model=test, cleaned=false, processor=none -->
            MEETSCRIBE_OUTPUT
            """
        try makeExecutable(script, at: executable)

        let result = try XCTUnwrap(
            KiroCleaner.clean(originalTranscript(), binary: executable.path))

        XCTAssertNil(result.topicSlug)
        XCTAssertTrue(result.markdown.contains("## Summary"))
        XCTAssertTrue(result.markdown.contains("[00:00:01] **Me:** Hello."))
    }

    func testConfiguredMissingBinaryFailsExplicitly() {
        XCTAssertThrowsError(
            try KiroCleaner.clean(originalTranscript(), binary: "/missing/kiro-cli")
        ) { error in
            XCTAssertEqual(error as? KiroCleaner.CleanError, .unavailable)
        }
    }

    func testClassifiesCapacityAndServiceFailuresAsTransient() throws {
        let messages = [
            "429 Too Many Requests",
            "ThrottlingException: rate exceeded",
            "Model is overloaded; try again later",
            "HTTP 503 Service Unavailable",
            "insufficient capacity",
        ]

        for message in messages {
            let error = try XCTUnwrap(KiroCleaner.capacityError(
                from: SubprocessError.nonZeroExit(1, stderr: message)))
            XCTAssertTrue(error.isTransientCapacityFailure, message)
        }
    }

    func testDoesNotClassifyPermanentOrGenericTimeoutFailuresAsCapacity() {
        XCTAssertNil(KiroCleaner.capacityError(
            from: SubprocessError.nonZeroExit(
                1,
                stderr: "Authentication failed: invalid profile")))
        XCTAssertNil(KiroCleaner.capacityError(
            from: SubprocessError.timeout(300)))
    }

    func testCleanKeepsValidResultWhenTemporarySessionCannotBeDeleted() throws {
        let root = try temporaryDirectory("kiro-cleanup-failure")
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("fake-kiro")
        let script = """
            #!/bin/sh
            case " $* " in
              *" --list-sessions "*)
                printf '[{"sessions":[{"sessionId":"temporary-session"}]}]'
                exit 0
                ;;
              *" --delete-session "*)
                printf 'cannot delete session' >&2
                exit 1
                ;;
            esac
            cat <<'MEETSCRIBE_OUTPUT'
            \(processedTranscript())
            MEETSCRIBE_OUTPUT
            """
        try makeExecutable(script, at: executable)

        let result = try XCTUnwrap(
            KiroCleaner.clean(originalTranscript(), binary: executable.path))

        XCTAssertFalse(result.markdown.isEmpty)
        XCTAssertEqual(
            result.warning,
            KiroCleaner.CleanError.sessionCleanupFailed.localizedDescription)
    }

    private func originalTranscript() -> String {
        originalTranscript("[00:00:01] **Me:** um hello")
    }

    private func originalTranscript(_ body: String) -> String {
        """
        ---
        date: 2026-08-20
        attendees: []
        tags: [meeting, transcript]
        ---

        ## Transcript

        \(body)

        <!-- meetscribe: app=manual, duration=00:00:02, model=test, cleaned=false, processor=none -->
        """
    }

    private func processedTranscript() -> String {
        processedTranscript("[00:00:01] **Me:** Hello.")
    }

    private func processedTranscript(_ body: String) -> String {
        """
        <!-- topic: planning -->
        ---
        date: 2026-08-20
        attendees: []
        tags: [meeting, transcript]
        ---

        ## Summary

        Greeting.

        ## Transcript

        \(body)

        <!-- meetscribe: app=manual, duration=00:00:02, model=test, cleaned=false, processor=none -->
        """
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

    private func makeExecutable(_ script: String, at url: URL) throws {
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o700))],
            ofItemAtPath: url.path)
    }
}
