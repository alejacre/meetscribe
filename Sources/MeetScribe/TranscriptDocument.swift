import Foundation

struct TranscriptTurn: Equatable, Sendable {
    let timestamp: String
    let speaker: String
    let text: String
}

struct TranscriptDocument: Equatable, Sendable {
    let title: String
    let date: String?
    let tags: [String]
    let summary: String?
    let decisions: [String]
    let actionItems: [String]
    let turns: [TranscriptTurn]
    let unstructuredTranscript: String?
    let sourceApp: String?
    let duration: String?
    let rawMarkdown: String

    var searchableText: String {
        [
            title,
            date ?? "",
            tags.joined(separator: " "),
            summary ?? "",
            decisions.joined(separator: " "),
            actionItems.joined(separator: " "),
            turns.map { "\($0.speaker) \($0.text)" }.joined(separator: " "),
            unstructuredTranscript ?? "",
            rawMarkdown,
        ].joined(separator: " ")
    }

    static func load(from url: URL) throws -> TranscriptDocument {
        parse(
            try String(contentsOf: url, encoding: .utf8),
            filename: url.deletingPathExtension().lastPathComponent)
    }

    static func parse(_ markdown: String, filename: String) -> TranscriptDocument {
        let lines = markdown.components(separatedBy: .newlines)
        let frontmatter = parseFrontmatter(lines)
        let sections = parseSections(lines)
        let summary = cleanParagraphs(sections["summary"] ?? [])
        let decisions = (sections["decisions"] ?? []).compactMap(cleanListItem)
        let actionItems = (sections["action items"] ?? []).compactMap(cleanListItem)
        let transcript = parseTranscript(sections["transcript"] ?? [])
        let metadata = parseMetadata(lines)

        return TranscriptDocument(
            title: title(from: filename),
            date: frontmatter["date"],
            tags: parseTags(frontmatter["tags"]),
            summary: summary.isEmpty ? nil : summary,
            decisions: decisions,
            actionItems: actionItems,
            turns: transcript.turns,
            unstructuredTranscript: transcript.unstructured,
            sourceApp: metadata["app"],
            duration: metadata["duration"],
            rawMarkdown: markdown)
    }

    /// Readable name for a note: `2026-08-20-ai-release-plan` is "AI release plan".
    static func title(from filename: String) -> String {
        let withoutDate = filename.replacing(#/^\d{4}-\d{2}-\d{2}-/#, with: "")
        let words = withoutDate.split(separator: "-").map { word in
            acronyms.contains(String(word)) ? word.uppercased() : String(word)
        }
        guard let first = words.first else { return filename }
        return ([first.prefix(1).uppercased() + first.dropFirst()] + words.dropFirst())
            .joined(separator: " ")
    }

    /// Slugs are lowercase; these read wrong that way.
    private static let acronyms: Set<String> = [
        "ai", "api", "aws", "bi", "eu", "faq", "hr", "kpi", "pr", "q1", "q2", "q3", "q4",
        "qa", "sql", "ui", "uk", "ux",
    ]

    /// `00:28:59` is "29 min"; `01:04:30` is "1 h 5 min".
    static func shortDuration(_ duration: String) -> String? {
        guard let seconds = seconds(from: duration) else { return nil }
        guard seconds >= 60 else { return "\(Int(seconds)) s" }
        let minutes = Int((seconds / 60).rounded())
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
    }

    static func seconds(from timestamp: String) -> TimeInterval? {
        let parts = timestamp.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) }
        guard parts.count == 3, let hours = parts[0], let minutes = parts[1], let seconds = parts[2]
        else { return nil }
        return TimeInterval(hours * 3600 + minutes * 60 + seconds)
    }

    /// The transcript exactly as the note stores it, with timestamps and speakers
    /// but without the summary, frontmatter, or metadata comment. Nil when empty.
    var transcriptText: String? {
        guard let heading = rawMarkdown.range(
            of: #"(?mi)^## [ \t]*Transcript[ \t]*$"#, options: .regularExpression)
        else { return nil }
        let body = rawMarkdown[heading.upperBound...]
        // A section added below the transcript is not part of it.
        let end = body.range(
            of: #"(?m)^(## |[ \t]*<!-- meetscribe:)"#, options: .regularExpression)?.lowerBound
            ?? body.endIndex
        let text = body[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Summary, decisions, and action items, ready to paste into a message.
    /// Nil when the note has none of them.
    var shareText: String? {
        func list(_ heading: String, _ items: [String]) -> String? {
            items.isEmpty ? nil : heading + "\n" + items.map { "- \($0)" }.joined(separator: "\n")
        }
        let parts = [
            summary,
            list("Decisions", decisions),
            list("Action items", actionItems),
        ].compactMap { $0 }
        return parts.isEmpty ? nil : ([title] + parts).joined(separator: "\n\n")
    }

    private static func parseFrontmatter(_ lines: [String]) -> [String: String] {
        guard lines.first == "---" else { return [:] }
        var values: [String: String] = [:]
        for line in lines.dropFirst() {
            if line == "---" { break }
            guard let separator = line.firstIndex(of: ":") else { continue }
            let key = line[..<separator].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: separator)...]
                .trimmingCharacters(in: .whitespaces)
            values[key] = value
        }
        return values
    }

    private static func parseSections(_ lines: [String]) -> [String: [String]] {
        var sections: [String: [String]] = [:]
        var current: String?
        for line in lines {
            if line.hasPrefix("## ") {
                current = String(line.dropFirst(3))
                    .trimmingCharacters(in: .whitespaces)
                    .lowercased()
                continue
            }
            guard let current else { continue }
            sections[current, default: []].append(line)
        }
        return sections
    }

    private static func cleanParagraphs(_ lines: [String]) -> String {
        lines
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .drop(while: \.isEmpty)
            .reversed()
            .drop(while: \.isEmpty)
            .reversed()
            .joined(separator: "\n")
    }

    private static func cleanListItem(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let prefixes = ["- ", "* ", "• "]
        guard let prefix = prefixes.first(where: trimmed.hasPrefix) else { return nil }
        let item = String(trimmed.dropFirst(prefix.count))
            .trimmingCharacters(in: .whitespaces)
        return item.isEmpty ? nil : item
    }

    private static func parseTurn(_ line: String) -> TranscriptTurn? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("["),
              let timeEnd = trimmed.firstIndex(of: "]")
        else {
            return nil
        }
        let timestamp = String(trimmed[trimmed.index(after: trimmed.startIndex)..<timeEnd])
        let remainder = trimmed[trimmed.index(after: timeEnd)...]
            .trimmingCharacters(in: .whitespaces)
        guard remainder.hasPrefix("**"),
              let speakerEnd = remainder.range(of: ":**")
        else {
            return nil
        }
        let speaker = String(remainder.dropFirst(2)[..<speakerEnd.lowerBound])
        let text = remainder[speakerEnd.upperBound...]
            .trimmingCharacters(in: .whitespaces)
        guard !speaker.isEmpty, !text.isEmpty else { return nil }
        return TranscriptTurn(timestamp: timestamp, speaker: speaker, text: text)
    }

    private static func parseTranscript(
        _ lines: [String]
    ) -> (turns: [TranscriptTurn], unstructured: String?) {
        var turns: [TranscriptTurn] = []
        var unstructured: [String] = []

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.contains("<!-- meetscribe:") else { continue }
            if let turn = parseTurn(line) {
                turns.append(turn)
            } else if !trimmed.isEmpty, let previous = turns.popLast() {
                turns.append(TranscriptTurn(
                    timestamp: previous.timestamp,
                    speaker: previous.speaker,
                    text: previous.text + "\n" + trimmed))
            } else {
                unstructured.append(line)
            }
        }

        let fallback = cleanParagraphs(unstructured)
        return (turns, fallback.isEmpty ? nil : fallback)
    }

    private static func parseTags(_ value: String?) -> [String] {
        guard let value else { return [] }
        return value
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private static func parseMetadata(_ lines: [String]) -> [String: String] {
        guard let line = lines.last(where: { $0.contains("<!-- meetscribe:") }),
              let start = line.range(of: "<!-- meetscribe:"),
              let end = line.range(of: "-->", options: .backwards),
              start.upperBound <= end.lowerBound
        else {
            return [:]
        }
        let body = line[start.upperBound..<end.lowerBound]
        return body.split(separator: ",").reduce(into: [:]) { values, part in
            let pair = part.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { return }
            let key = pair[0].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { return }
            values[key] = pair[1].trimmingCharacters(in: .whitespaces)
        }
    }
}
