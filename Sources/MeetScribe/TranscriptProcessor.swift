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
        You are a transcript editor. Clean up the meeting transcript below with minimal edits: fix \
        punctuation and casing, and remove filler words and false starts only when meaning is preserved. \
        Never paraphrase, condense, combine, or rewrite a turn; if a turn is unclear, keep its original \
        words verbatim. STRICT RULES: \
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

    /// Returns validated agent Markdown, restoring only transcript turns whose
    /// recognizable source content fell below the safety thresholds. Structural
    /// changes remain fatal because they cannot be repaired without guessing.
    static func safeProcessedTranscript(
        original: String,
        processed: String
    ) -> Result<String, TranscriptValidationFailure> {
        guard let failure = validationFailure(
            original: original,
            processed: processed)
        else { return .success(processed) }
        guard failure == .globalContentLoss || failure == .turnContentLoss,
              let repaired = repairContentLoss(
                  original: original,
                  processed: processed)
        else { return .failure(failure) }
        return .success(repaired)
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
            turnRetainsEnoughContent($0.0, $0.1)
        }
        return turnsAreSafe ? nil : .turnContentLoss
    }

    private static func repairContentLoss(
        original: String,
        processed: String
    ) -> String? {
        let originalTurns = transcriptTurns(in: original)
        let processedTurns = transcriptTurns(in: processed)
        guard originalTurns.map(\.marker) == processedTurns.map(\.marker) else {
            return nil
        }

        var restored = Set(zip(originalTurns, processedTurns).enumerated().compactMap {
            index, turns in
            turnRetainsEnoughContent(turns.0, turns.1) ? nil : index
        })
        var retainedTokens = originalTurns.indices.reduce(into: 0) { total, index in
            total += restored.contains(index)
                ? originalTurns[index].tokens.count
                : tokenOverlap(originalTurns[index].tokens, processedTurns[index].tokens)
        }
        let originalTokenCount = originalTurns.reduce(0) { $0 + $1.tokens.count }
        if retainedTokens * 100
            < originalTokenCount * minimumGlobalTokenRetentionPercent
        {
            let candidates = originalTurns.indices
                .filter { !restored.contains($0) }
                .sorted { left, right in
                    let leftGain = contentRecoveryGain(
                        original: originalTurns[left],
                        processed: processedTurns[left])
                    let rightGain = contentRecoveryGain(
                        original: originalTurns[right],
                        processed: processedTurns[right])
                    return leftGain == rightGain ? left < right : leftGain > rightGain
                }
            for index in candidates {
                restored.insert(index)
                retainedTokens += contentRecoveryGain(
                    original: originalTurns[index],
                    processed: processedTurns[index])
                if retainedTokens * 100
                    >= originalTokenCount * minimumGlobalTokenRetentionPercent
                {
                    break
                }
            }
        }

        let repaired = replacingTurnBodies(
            in: processed,
            with: original,
            originalTurns: originalTurns,
            processedTurns: processedTurns,
            at: restored)
        return validationFailure(original: original, processed: repaired) == nil
            ? repaired
            : nil
    }

    private static func replacingTurnBodies(
        in processed: String,
        with original: String,
        originalTurns: [TranscriptTurn],
        processedTurns: [TranscriptTurn],
        at restored: Set<Int>
    ) -> String {
        var result = ""
        var cursor = processed.startIndex
        for index in processedTurns.indices {
            let processedRange = processedTurns[index].bodyRange
            result.append(contentsOf: processed[cursor..<processedRange.lowerBound])
            if restored.contains(index) {
                result.append(contentsOf: original[originalTurns[index].bodyRange])
            } else {
                result.append(contentsOf: processed[processedRange])
            }
            cursor = processedRange.upperBound
        }
        result.append(contentsOf: processed[cursor...])
        return result
    }

    private static func turnRetainsEnoughContent(
        _ original: TranscriptTurn,
        _ processed: TranscriptTurn
    ) -> Bool {
        guard !original.tokens.isEmpty else {
            return processed.tokens.isEmpty
        }
        let overlap = tokenOverlap(original.tokens, processed.tokens)
        if original.tokens.count <= shortTurnTokenLimit {
            let halfRoundedUp = (original.tokens.count + 1) / 2
            return overlap >= min(
                halfRoundedUp,
                minimumShortTurnTokenOverlap)
        }
        return overlap * 100
            >= original.tokens.count * minimumTurnTokenRetentionPercent
    }

    private static func contentRecoveryGain(
        original: TranscriptTurn,
        processed: TranscriptTurn
    ) -> Int {
        original.tokens.count - tokenOverlap(original.tokens, processed.tokens)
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
        let bodyRange: Range<String.Index>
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
                tokens: tokens(in: String(content[textStart..<textEnd])),
                bodyRange: textStart..<textEnd)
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
        let safeBody: String
        switch TranscriptProcessorSupport.safeProcessedTranscript(
            original: markdown,
            processed: body)
        {
        case .success(let repaired):
            safeBody = repaired
        case .failure(let failure):
            throw ProcessorError.invalidOutput(failure)
        }
        return TranscriptProcessingResult(markdown: safeBody, topicSlug: slug)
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
