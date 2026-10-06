import Foundation

enum KiroCleaner {
    static let prompt = TranscriptProcessorSupport.defaultPrompt
    static let agentName = "meetscribe-transcript"

    struct Result {
        let markdown: String
        let topicSlug: String?
        var warning: String? = nil
    }

    enum CleanError: Error, LocalizedError, Equatable,
        TranscriptProcessorRetryableError, TranscriptProcessorTransientError
    {
        case unavailable
        case invalidOutput(TranscriptValidationFailure)
        case sessionCleanupFailed
        case transientCapacity(String)

        var errorDescription: String? {
            switch self {
            case .unavailable:
                "Kiro CLI is configured, but the `kiro-cli` executable is unavailable"
            case .invalidOutput(let reason):
                "Kiro returned an unsafe transcript: \(reason.localizedDescription)"
            case .sessionCleanupFailed:
                "Kiro processed the transcript, but its temporary local session could not be deleted"
            case .transientCapacity(let detail):
                "Kiro is temporarily unavailable: \(detail)"
            }
        }

        var retryInstruction: String {
            switch self {
            case .invalidOutput(let reason):
                "Correct this validation failure: \(reason.localizedDescription)."
            case .unavailable, .sessionCleanupFailed, .transientCapacity:
                ""
            }
        }

        var isTransientCapacityFailure: Bool {
            if case .transientCapacity = self { return true }
            return false
        }
    }

    static func clean(
        _ markdown: String,
        binary: String? = nil,
        correction: String? = nil
    ) throws -> Result? {
        guard let bin = binary ?? ToolFinder.findTool("kiro-cli"),
              FileManager.default.isExecutableFile(atPath: bin)
        else {
            throw CleanError.unavailable
        }
        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "meetscribe-kiro-\(UUID().uuidString.lowercased())",
                isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        try createAgent(in: workspace)

        var environment = Subprocess.restrictedEnvironment
        environment["NO_COLOR"] = "1"
        environment["TERM"] = "dumb"
        let effectivePrompt = correction.map {
            prompt + "\n\nYour previous output was rejected. \($0) Regenerate the complete Markdown."
        } ?? prompt
        let request = effectivePrompt + "\n\nTranscript follows:\n\n" + markdown
        let raw: String
        do {
            raw = try Subprocess.run(
                bin,
                [
                    "chat",
                    "--agent", agentName,
                    "--no-interactive",
                    "--wrap", "never",
                ],
                stdin: request,
                timeout: TranscriptProcessorSupport.timeout(for: markdown),
                environment: environment,
                currentDirectory: workspace)
        } catch {
            _ = try? deleteSessions(
                binary: bin,
                workspace: workspace,
                environment: environment)
            if let capacityError = capacityError(from: error) {
                throw capacityError
            }
            throw error
        }

        // The transcript is already produced; a leftover temporary session is
        // a privacy hygiene issue to report, not a reason to discard the result.
        var cleanupWarning: String?
        do {
            try deleteSessions(
                binary: bin,
                workspace: workspace,
                environment: environment)
        } catch {
            cleanupWarning = CleanError.sessionCleanupFailed.localizedDescription
            NSLog("MeetScribe: Kiro session cleanup failed: %@", error.localizedDescription)
        }

        let output = extractMarkdown(from: raw)
        let (slug, body) = TranscriptProcessorSupport.extractTopic(output)
        switch TranscriptProcessorSupport.safeProcessedTranscript(
            original: markdown,
            processed: body)
        {
        case .success(let repaired):
            return Result(markdown: repaired, topicSlug: slug, warning: cleanupWarning)
        case .failure(let failure):
            throw CleanError.invalidOutput(failure)
        }
    }

    static func extractMarkdown(from output: String) -> String {
        var plain = output.replacingOccurrences(
            of: #"\u001B\[[0-?]*[ -/]*[@-~]"#,
            with: "",
            options: .regularExpression)
        plain = plain.replacingOccurrences(of: "\r\n", with: "\n")
        plain = plain.replacingOccurrences(of: "\r", with: "\n")
        // Kiro prefixes the first rendered Markdown line with its terminal
        // prompt. Remove it only before a topic marker or frontmatter rule.
        plain = plain.replacingOccurrences(
            of: #"(?m)^>\s+(?=(?:<!-- topic:|[━─]{3,}\s*$))"#,
            with: "",
            options: .regularExpression)
        // Kiro's non-interactive terminal renderer consumes Markdown syntax:
        // horizontal rules become box-drawing lines and bold speaker labels lose
        // their asterisks. Restore the constrained syntax required by the shared
        // structural validator before accepting any output.
        plain = plain.replacingOccurrences(
            of: #"(?m)^[━─]{3,}\s*$"#,
            with: "---",
            options: .regularExpression)
        plain = plain.replacingOccurrences(
            of: #"(?m)^(\[\d{2}:\d{2}:\d{2}\])\s+(Me|Them):"#,
            with: "$1 **$2:**",
            options: .regularExpression)
        let start = plain.range(
                of: #"(?m)^[ \t]*<!-- topic:[^\n]*-->[ \t]*$"#,
                options: .regularExpression)
            ?? plain.range(
                of: #"(?m)^---[ \t]*$"#,
                options: .regularExpression)
        guard let start else { return plain }
        var markdown = String(plain[start.lowerBound...])
        if let credits = markdown.range(
            of: #"\n\s*▸ Credits:"#,
            options: .regularExpression)
        {
            markdown = String(markdown[..<credits.lowerBound])
        }
        return markdown.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
    }

    static func capacityError(from error: Error) -> CleanError? {
        guard case SubprocessError.nonZeroExit(_, let stderr) = error else {
            return nil
        }
        let text = stderr.lowercased()
        let phrases = [
            "429",
            "at capacity",
            "insufficient capacity",
            "service capacity",
            "overloaded",
            "internal server error",
            "internalserverexception",
            "rate exceeded",
            "rate limit",
            "retry-after",
            "service unavailable",
            "serviceunavailable",
            "temporarily unavailable",
            "throttl",
            "too many requests",
            "toomanyrequests",
            "try again later",
            "modelnotready",
            "model not ready",
            "request limit exceeded",
            "requestlimitexceeded",
        ]
        let serverCodes = ["500", "502", "503", "504"].contains { code in
            text.contains("http \(code)")
                || text.contains("status \(code)")
                || text.contains("status code \(code)")
        }
        guard serverCodes || phrases.contains(where: text.contains) else {
            return nil
        }
        return .transientCapacity(error.localizedDescription)
    }

    private static func createAgent(in workspace: URL) throws {
        let agents = workspace
            .appendingPathComponent(".kiro", isDirectory: true)
            .appendingPathComponent("agents", isDirectory: true)
        try FileManager.default.createDirectory(
            at: agents,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))])
        let config = """
            {
              "name": "\(agentName)",
              "description": "Processes a MeetScribe transcript without tools or MCP servers.",
              "model": "auto",
              "includeMcpJson": false,
              "prompt": "Follow the user request exactly. Do not use tools.",
              "tools": [],
              "allowedTools": [],
              "mcpServers": {}
            }
            """
        let url = agents.appendingPathComponent("\(agentName).json")
        try Data(config.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o600))],
            ofItemAtPath: url.path)
    }

    private struct SessionEnvelope: Decodable {
        let sessions: [Session]
    }

    private struct Session: Decodable {
        let sessionId: String
    }

    private static func deleteSessions(
        binary: String,
        workspace: URL,
        environment: [String: String]
    ) throws {
        let listing = try Subprocess.run(
            binary,
            ["chat", "--list-sessions", "--format", "json"],
            timeout: 30,
            environment: environment,
            currentDirectory: workspace)
        let envelopes = try JSONDecoder().decode(
            [SessionEnvelope].self,
            from: Data(listing.utf8))
        for session in envelopes.flatMap(\.sessions) {
            _ = try Subprocess.run(
                binary,
                ["chat", "--delete-session", session.sessionId],
                timeout: 30,
                environment: environment,
                currentDirectory: workspace)
        }
    }
}
