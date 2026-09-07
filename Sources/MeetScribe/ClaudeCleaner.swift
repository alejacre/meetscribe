import Foundation

enum ClaudeCleaner {
    static let prompt = TranscriptProcessorSupport.defaultPrompt
    static let model = "haiku"

    struct Result {
        let markdown: String
        let topicSlug: String
    }

    enum CleanError: Error, LocalizedError, Equatable, TranscriptProcessorRetryableError {
        case unavailable
        case notLoggedIn
        case missingTopic
        case invalidOutput(TranscriptValidationFailure)
        var errorDescription: String? {
            switch self {
            case .unavailable:
                "Claude Code is configured, but the `claude` executable is unavailable"
            case .notLoggedIn:
                "claude CLI is not logged in  -  run `claude /login`"
            case .missingTopic:
                "Claude returned a transcript without the required topic name"
            case .invalidOutput(let reason):
                "Claude returned an unsafe transcript: \(reason.localizedDescription)"
            }
        }

        var retryInstruction: String {
            switch self {
            case .missingTopic:
                "The first line must be the required topic comment."
            case .invalidOutput(let reason):
                "Correct this validation failure: \(reason.localizedDescription)."
            case .unavailable, .notLoggedIn:
                ""
            }
        }
    }

    /// `claude -p` reports an expired/missing login as a normal-looking reply
    /// ("Not logged in · Please run /login") rather than a distinct exit code.
    static func isLoginFailure(_ text: String) -> Bool {
        text.contains("Not logged in") || text.contains("Please run /login")
    }

    /// Returns cleaned markdown + topic slug, or nil if claude is unavailable.
    static func clean(
        _ markdown: String,
        binary: String? = nil,
        correction: String? = nil
    ) throws -> Result? {
        guard let bin = binary ?? ToolFinder.findTool("claude"),
              FileManager.default.isExecutableFile(atPath: bin)
        else {
            throw CleanError.unavailable
        }
        let effectivePrompt = correction.map {
            prompt + "\n\nYour previous output was rejected. \($0) Regenerate the complete Markdown."
        } ?? prompt
        let raw = try Subprocess.run(
            bin,
            [
                "-p",
                "--model", model,
                "--tools", "",
                "--strict-mcp-config",
                "--no-session-persistence",
                effectivePrompt,
            ],
            stdin: markdown,
            timeout: TranscriptProcessorSupport.timeout(for: markdown),
            environment: Subprocess.restrictedEnvironment)
        if isLoginFailure(raw) { throw CleanError.notLoggedIn }
        let (slug, body) = extractTopic(raw)
        guard let slug else {
            throw CleanError.missingTopic
        }
        let safeBody: String
        switch TranscriptProcessorSupport.safeProcessedTranscript(
            original: markdown,
            processed: body)
        {
        case .success(let repaired):
            safeBody = repaired
        case .failure(let failure):
            throw CleanError.invalidOutput(failure)
        }
        return Result(markdown: safeBody, topicSlug: slug)
    }

    /// Parses the leading `<!-- topic: slug -->` line; returns (slug, markdown without that line).
    static func extractTopic(_ text: String) -> (String?, String) {
        TranscriptProcessorSupport.extractTopic(text)
    }

    static func structurallyValid(original: String, cleaned: String) -> Bool {
        TranscriptProcessorSupport.structurallyValid(original: original, processed: cleaned)
    }
}
