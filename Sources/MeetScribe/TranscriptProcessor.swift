import Foundation

struct TranscriptProcessingResult: Sendable {
    let markdown: String
    let topicSlug: String
}

protocol TranscriptProcessing: Sendable {
    var id: String { get }
    func process(
        _ markdown: String,
        correction: String?
    ) throws -> TranscriptProcessingResult?
}

extension TranscriptProcessing {
    func process(_ markdown: String) throws -> TranscriptProcessingResult? {
        try process(markdown, correction: nil)
    }
}

protocol TranscriptProcessorRetryableError: Error {
    var retryInstruction: String { get }
}

enum TranscriptValidationFailure: String, Error, LocalizedError, Sendable {
    case missingSections
    case frontmatterChanged
    case metadataChanged
    case turnMarkersChanged
    case excessiveExpansion
    case globalContentLoss
    case turnContentLoss

    var errorDescription: String? {
        switch self {
        case .missingSections:
            "the Summary and Transcript sections are missing or out of order"
        case .frontmatterChanged:
            "the YAML frontmatter changed"
        case .metadataChanged:
            "the MeetScribe metadata comment changed"
        case .turnMarkersChanged:
            "one or more timestamps or speaker labels changed"
        case .excessiveExpansion:
            "the transcript body expanded beyond the safety limit"
        case .globalContentLoss:
            "too much transcript content was omitted"
        case .turnContentLoss:
            "one or more transcript turns lost too much content"
        }
    }
}

enum TranscriptProcessorSupport {
    static let standardTimeout: TimeInterval = 300
    static let longTranscriptTimeout: TimeInterval = 900
    static let longTranscriptThreshold = 50_000
    static let minimumGlobalTokenRetentionPercent = 85
    static let minimumTurnTokenRetentionPercent = 50
    static let shortTurnTokenLimit = 6
    static let minimumShortTurnTokenOverlap = 2

    static let defaultPrompt = """
        You are a transcript editor. Clean up the meeting transcript below: fix punctuation and casing, \
        remove filler words and false starts, and merge fragments into coherent paragraphs. STRICT RULES: \
        keep every [hh:mm:ss] timestamp and every **Me:**/**Them:** label exactly as-is; keep each language \
        as spoken and do not translate; do not summarize, reorder, or omit content in the transcript body; \
        keep the YAML frontmatter and trailing <!-- meetscribe: ... --> comment exactly as-is.

        The first line must be exactly <!-- topic: <slug> -->, using 1-3 lowercase hyphen-separated words. \
        Insert a ## Summary section of 2-4 sentences after the frontmatter, followed by ## Transcript and \
        the complete cleaned transcript. Output only Markdown.
        """

    static func timeout(for markdown: String) -> TimeInterval {
        markdown.utf8.count >= longTranscriptThreshold
            ? longTranscriptTimeout
            : standardTimeout
    }

    static func extractTopic(_ text: String) -> (String?, String) {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard let first = lines.first?.trimmingCharacters(in: .whitespaces),
              first.hasPrefix("<!-- topic:"),
              first.hasSuffix("-->")
        else {
            return (nil, text)
        }
        let slug = RecordingSession.slug(
            first.dropFirst("<!-- topic:".count).dropLast("-->".count)
                .trimmingCharacters(in: .whitespaces))
        lines.removeFirst()
        let body = lines.joined(separator: "\n").trimmingCharacters(in: .newlines) + "\n"
        let words = slug.split(separator: "-", omittingEmptySubsequences: true)
        guard !slug.isEmpty, (1...3).contains(words.count), slug.utf8.count <= 64 else {
            return (nil, body)
        }
        return (String(slug), body)
    }

    static func structurallyValid(original: String, processed: String) -> Bool {
        validationFailure(original: original, processed: processed) == nil
    }

    static func validationFailure(
        original: String,
        processed: String
    ) -> TranscriptValidationFailure? {
        guard let summary = processed.range(of: "## Summary"),
              let transcript = processed.range(of: "## Transcript"),
              summary.lowerBound < transcript.lowerBound
        else { return .missingSections }
        guard frontmatter(in: original) == frontmatter(in: processed) else {
            return .frontmatterChanged
        }
        guard metadataComment(in: original) == metadataComment(in: processed) else {
            return .metadataChanged
        }
        let originalTurns = transcriptTurns(in: original)
        let processedTurns = transcriptTurns(in: processed)
        guard originalTurns.map(\.marker) == processedTurns.map(\.marker) else {
            return .turnMarkersChanged
        }

        let originalTokens = originalTurns.flatMap(\.tokens)
        let processedTokens = processedTurns.flatMap(\.tokens)
        guard !originalTokens.isEmpty else {
            return processedTokens.isEmpty ? nil : .excessiveExpansion
        }
        guard processedTokens.count <= Int(Double(originalTokens.count) * 1.25) + 8 else {
            return .excessiveExpansion
        }
        guard tokenOverlap(originalTokens, processedTokens) * 100
            >= originalTokens.count * minimumGlobalTokenRetentionPercent
        else {
            return .globalContentLoss
        }
        let turnsAreSafe = zip(originalTurns, processedTurns).allSatisfy {
            originalTurn, processedTurn in
            guard !originalTurn.tokens.isEmpty else {
                return processedTurn.tokens.isEmpty
            }
            let overlap = tokenOverlap(originalTurn.tokens, processedTurn.tokens)
            if originalTurn.tokens.count <= shortTurnTokenLimit {
                let halfRoundedUp = (originalTurn.tokens.count + 1) / 2
                return overlap >= min(
                    halfRoundedUp,
                    minimumShortTurnTokenOverlap)
            }
            return overlap * 100
                >= originalTurn.tokens.count * minimumTurnTokenRetentionPercent
        }
        return turnsAreSafe ? nil : .turnContentLoss
    }

    private static func frontmatter(in markdown: String) -> String? {
        let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.first == "---",
              let closing = lines.dropFirst().firstIndex(of: "---")
        else {
            return nil
        }
        return lines[...closing].joined(separator: "\n")
    }

    private static func metadataComment(in markdown: String) -> String? {
        markdown.split(separator: "\n").map(String.init)
            .first { $0.hasPrefix("<!-- meetscribe:") && $0.hasSuffix("-->") }
    }

    private struct TranscriptTurn {
        let marker: String
        let tokens: [String]
    }

    private static func transcriptTurns(in markdown: String) -> [TranscriptTurn] {
        let pattern = #"\[\d{2}:\d{2}:\d{2}\] \*\*(?:Me|Them):\*\*"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let contentEnd = metadataCommentRange(in: markdown)?.lowerBound ?? markdown.endIndex
        let content = String(markdown[..<contentEnd])
        let range = NSRange(content.startIndex..., in: content)
        let matches = regex.matches(in: content, range: range)
        return matches.enumerated().compactMap { index, match in
            guard let markerRange = Range(match.range, in: content) else { return nil }
            let textStart = markerRange.upperBound
            let textEnd: String.Index
            if index + 1 < matches.count,
               let nextRange = Range(matches[index + 1].range, in: content)
            {
                textEnd = nextRange.lowerBound
            } else {
                textEnd = content.endIndex
            }
            return TranscriptTurn(
                marker: String(content[markerRange]),
                tokens: tokens(in: String(content[textStart..<textEnd])))
        }
    }

    private static func metadataCommentRange(in markdown: String) -> Range<String.Index>? {
        markdown.range(of: "<!-- meetscribe:")
    }

    private static func tokens(in text: String) -> [String] {
        let removableFillers: Set<String> = ["ah", "eh", "erm", "hmm", "uh", "um"]
        return text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty && !removableFillers.contains($0) }
    }

    private static func tokenOverlap(_ left: [String], _ right: [String]) -> Int {
        var remaining = Dictionary(right.map { ($0, 1) }, uniquingKeysWith: +)
        var overlap = 0
        for token in left where remaining[token, default: 0] > 0 {
            overlap += 1
            remaining[token, default: 0] -= 1
        }
        return overlap
    }
}

struct ClaudeCodeTranscriptProcessor: TranscriptProcessing {
    let id = "claude-code"

    func process(
        _ markdown: String,
        correction: String?
    ) throws -> TranscriptProcessingResult? {
        guard let result = try ClaudeCleaner.clean(
            markdown,
            correction: correction)
        else { return nil }
        return TranscriptProcessingResult(
            markdown: result.markdown,
            topicSlug: result.topicSlug)
    }
}

struct KiroCLITranscriptProcessor: TranscriptProcessing {
    let id = "kiro-cli"

    func process(
        _ markdown: String,
        correction: String?
    ) throws -> TranscriptProcessingResult? {
        guard let result = try KiroCleaner.clean(
            markdown,
            correction: correction)
        else { return nil }
        return TranscriptProcessingResult(
            markdown: result.markdown,
            topicSlug: result.topicSlug)
    }
}

struct CommandTranscriptProcessor: TranscriptProcessing {
    let id = "custom-command"
    let configuration: AgentConfiguration

    enum ProcessorError: Error, LocalizedError, Equatable, TranscriptProcessorRetryableError {
        case missingExecutable
        case missingTopic
        case invalidOutput(TranscriptValidationFailure)

        var errorDescription: String? {
            switch self {
            case .missingExecutable:
                "Choose an executable for the custom transcript agent."
            case .missingTopic:
                "The custom transcript agent returned a transcript without the required topic name."
            case .invalidOutput(let reason):
                "The custom transcript agent returned unsafe Markdown: \(reason.localizedDescription)."
            }
        }

        var retryInstruction: String {
            switch self {
            case .missingTopic:
                "The first line must be the required topic comment."
            case .invalidOutput(let reason):
                "Correct this validation failure: \(reason.localizedDescription)."
            case .missingExecutable:
                ""
            }
        }
    }

    func process(
        _ markdown: String,
        correction: String?
    ) throws -> TranscriptProcessingResult? {
        let executable = (configuration.customExecutable as NSString).expandingTildeInPath
        guard executable.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: executable)
        else {
            throw ProcessorError.missingExecutable
        }

        var replacedPrompt = false
        var arguments = configuration.customArguments.map { argument in
            guard argument.contains("{prompt}") else { return argument }
            replacedPrompt = true
            return argument.replacingOccurrences(
                of: "{prompt}",
                with: configuration.customPrompt)
        }
        if !replacedPrompt {
            arguments.append(configuration.customPrompt)
        }
        if let correction {
            arguments.append(
                "Your previous output was rejected. \(correction) Regenerate the complete Markdown.")
        }

        let output = try Subprocess.run(
            executable,
            arguments,
            stdin: markdown,
            timeout: TranscriptProcessorSupport.timeout(for: markdown),
            environment: configuration.inheritEnvironment
                ? ProcessInfo.processInfo.environment
                : Subprocess.restrictedEnvironment)
        let (slug, body) = TranscriptProcessorSupport.extractTopic(output)
        guard let slug else {
            throw ProcessorError.missingTopic
        }
        if let failure = TranscriptProcessorSupport.validationFailure(
            original: markdown,
            processed: body)
        {
            throw ProcessorError.invalidOutput(failure)
        }
        return TranscriptProcessingResult(markdown: body, topicSlug: slug)
    }
}

enum TranscriptProcessorFactory {
    static func make(configuration: AgentConfiguration) -> (any TranscriptProcessing)? {
        switch configuration.provider {
        case .disabled:
            nil
        case .claudeCode:
            ClaudeCodeTranscriptProcessor()
        case .kiroCLI:
            KiroCLITranscriptProcessor()
        case .customCommand:
            CommandTranscriptProcessor(configuration: configuration)
        }
    }
}
