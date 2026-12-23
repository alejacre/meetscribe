import Foundation

struct WhisperSegment: Codable, Equatable, Sendable {
    let start: Double
    let end: Double
    let text: String
}

enum Speaker: String { case me = "Me", them = "Them" }

struct TranscriptHeader {
    let date: String
    let app: String
    let duration: String
    let model: String
}

enum TranscriptFormatter {
    static let pauseGap: Double = 2.0
    /// Echo tolerance: mic echo of speaker audio lags/leads the system track slightly.
    static let echoTimeSlack: Double = 1.5

    /// Removes mic segments that are acoustic echo of the system track (speakers
    /// picked up by the microphone when the user is not wearing headphones).
    /// A mic segment is echo when it overlaps a system segment in time (with slack)
    /// and its normalized text is contained in  -  or nearly identical to  -  that
    /// system segment's text. Whisper splits the two tracks at different points, so
    /// a mic fragment can straddle two system segments: it is also echo when it is
    /// contained in the joined text of all system segments it overlaps. The system
    /// track is authoritative for remote speech.
    static func suppressEcho(mic: [WhisperSegment], system: [WhisperSegment]) -> [WhisperSegment] {
        guard !system.isEmpty else { return mic }
        return mic.compactMap { segment in
            guard !echoNormalize(segment.text).isEmpty else { return segment }
            let overlapping = system
                .filter {
                    segment.start < $0.end + echoTimeSlack && segment.end > $0.start - echoTimeSlack
                }
                .map { echoNormalize($0.text) }
            let window = overlapping.joined(separator: " ")
            if isHeard(segment, in: window) { return nil }

            // Cut the remote words out first: the rules below drop a segment whole,
            // and what is left may be the user's own reply. Speech that starts
            // after the segment ends cannot be its echo.
            let heardSoFar = system
                .filter {
                    $0.start < segment.end && segment.start < $0.end + echoTimeSlack
                }
                .map { echoWords($0.text).map(\.normalized) }
                .filter { !$0.isEmpty }
            guard let own = removingEcho(heardSoFar, from: segment) else { return nil }
            guard own == segment || isOwnReply(own, in: window) else { return nil }

            let ownTokens = echoNormalize(own.text).split(separator: " ").map(String.init)
            let isMisheardCopy = overlapping.contains { sentence in
                let sentenceTokens = sentence.split(separator: " ").map(String.init)
                let overlap = tokenOverlap(ownTokens, sentenceTokens)
                let shorterCount = min(ownTokens.count, sentenceTokens.count)
                let longerCount = max(ownTokens.count, sentenceTokens.count)
                return shorterCount >= 3
                    && overlap >= 3
                    && Double(overlap) / Double(shorterCount) >= 0.75
                    && Double(overlap) / Double(longerCount) >= 0.45
            }
            return isMisheardCopy ? nil : own
        }
    }

    /// The whole segment is something the remote side said at that moment.
    private static func isHeard(_ segment: WhisperSegment, in window: String) -> Bool {
        let text = echoNormalize(segment.text)
        if containsWords(window, text) { return true }
        // Misheard echo ("empresaria" for "empresa de IA"): most mic words appear
        // in the same order in what the remote side said at that moment.
        let words = text.split(separator: " ").map(String.init)
        return words.count >= echoMinimumOrderedWords
            && orderedMatchCount(words, window.split(separator: " ").map(String.init)) * 100
                >= words.count * echoOrderedMatchPercent
    }

    /// What is left next to removed echo is kept unless it is the same echo
    /// misheard: most of its words, in order, within one short stretch of remote
    /// speech. Common words scattered over a long stretch prove nothing.
    private static func isOwnReply(_ rest: WhisperSegment, in window: String) -> Bool {
        let words = echoWords(rest.text).map(\.normalized)
        let heard = window.split(separator: " ").map(String.init)
        guard !words.isEmpty else { return false }
        if words.count < echoMinimumOrderedWords {
            return words.contains { !heard.contains($0) }
        }
        let stretch = words.count + words.count / 2
        let lastStart = max(0, heard.count - stretch)
        return !(0...lastStart).contains { start in
            let nearby = Array(heard[start..<min(heard.count, start + stretch)])
            return orderedMatchCount(words, nearby) * 100
                >= words.count * echoLeftoverMatchPercent
        }
    }

    private struct EchoWord {
        let position: Int
        var text: String
        let normalized: String
    }

    /// Words with their comparable form. A lone symbol ("50 %") stays attached to
    /// the word before it, so it never breaks a match.
    private static func echoWords(_ text: String) -> [EchoWord] {
        text.split(whereSeparator: \.isWhitespace).reduce(into: []) { words, piece in
            let normalized = echoNormalize(String(piece))
            if normalized.isEmpty, !words.isEmpty {
                words[words.count - 1].text += " " + piece
            } else if !normalized.isEmpty {
                words.append(EchoWord(
                    position: words.count, text: String(piece), normalized: normalized))
            }
        }
    }

    /// Whisper joins remote speech picked up by the microphone and the user's own
    /// words into one segment. Removes complete remote sentences and the remote
    /// words at either end, and keeps what the user said. Nil when nothing is left.
    private static func removingEcho(
        _ sentences: [[String]],
        from segment: WhisperSegment
    ) -> WhisperSegment? {
        let all = echoWords(segment.text)
        guard !all.isEmpty else { return segment }
        var words = all
        let head = echoRun(at: .start, of: words.map(\.normalized), in: sentences)
        words.removeFirst(head)
        let tail = echoRun(at: .end, of: words.map(\.normalized), in: sentences)
        words.removeLast(tail)
        for sentence in sentences where sentence.count >= 3 && words.count >= sentence.count {
            let current = words.map(\.normalized)
            if let start = (0...(current.count - sentence.count)).first(where: {
                Array(current[$0..<($0 + sentence.count)]) == sentence
            }) {
                words.removeSubrange(start..<(start + sentence.count))
            }
        }
        guard words.count < all.count else { return segment }
        guard let first = words.first?.position, let last = words.last?.position
        else { return nil }
        let secondsPerWord = (segment.end - segment.start) / Double(all.count)
        return WhisperSegment(
            start: segment.start + Double(first) * secondsPerWord,
            end: segment.end - Double(all.count - 1 - last) * secondsPerWord,
            text: words.map(\.text).joined(separator: " "))
    }

    private enum EchoEdge { case start, end }

    /// Number of words at one edge of `words` that echo the remote side.
    ///
    /// Echo before a reply runs to the end of a remote sentence, and echo after
    /// the user's words begins at the start of one. A run that does neither must be
    /// longer, because two people often share a phrase like "I think we should".
    /// The first word or two may be misheard, but only in place of other remote
    /// words: anything beyond the remote sentence is the user's.
    private static func echoRun(
        at edge: EchoEdge,
        of words: [String],
        in sentences: [[String]]
    ) -> Int {
        let heard = sentences.flatMap { $0 }
        var boundary = 0
        // Index just past each sentence, counted from the edge being matched.
        var boundaries = Set(sentences.map { boundary += $0.count; return boundary })
        let own: [String], remote: [String]
        switch edge {
        case .start:
            (own, remote) = (words, heard)
        case .end:
            (own, remote) = (words.reversed(), heard.reversed())
            boundaries = Set(boundaries.map { heard.count - $0 }).union([heard.count])
        }
        for skipped in 0...maximumMisheardEdgeWords where skipped < own.count {
            var longest = 0
            for offset in remote.indices where offset >= skipped {
                var length = 0
                while skipped + length < own.count, offset + length < remote.count,
                      own[skipped + length] == remote[offset + length] { length += 1 }
                let minimum = boundaries.contains(offset + length)
                    ? echoMinimumEdgeWords : echoMinimumUnboundedWords
                if length >= minimum + skipped { longest = max(longest, length) }
            }
            if longest > 0 { return skipped + longest }
        }
        return 0
    }

    static let echoMinimumEdgeWords = 4
    static let echoMinimumUnboundedWords = 6
    static let maximumMisheardEdgeWords = 2
    static let echoLeftoverMatchPercent = 60

    /// Whole-word containment, so "sí" is not found inside "así".
    private static func containsWords(_ text: String, _ words: String) -> Bool {
        !words.isEmpty && " \(text) ".contains(" \(words) ")
    }

    /// Whisper writes the same number as a digit on one track and as a word on the
    /// other ("5" / "cinco"), so echo matching compares numbers as digits.
    private static let numberWords: [String: String] = [
        "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4", "five": "5",
        "six": "6", "seven": "7", "eight": "8", "nine": "9", "ten": "10",
        "cero": "0", "uno": "1", "dos": "2", "tres": "3", "cuatro": "4", "cinco": "5",
        "seis": "6", "siete": "7", "ocho": "8", "nueve": "9", "diez": "10",
    ]

    static let echoMinimumOrderedWords = 4
    static let echoOrderedMatchPercent = 80

    /// Longest common subsequence length of two word lists.
    private static func orderedMatchCount(_ left: [String], _ right: [String]) -> Int {
        guard !left.isEmpty, !right.isEmpty else { return 0 }
        var previous = [Int](repeating: 0, count: right.count + 1)
        for word in left {
            var current = [Int](repeating: 0, count: right.count + 1)
            for (index, other) in right.enumerated() {
                current[index + 1] = word == other
                    ? previous[index] + 1
                    : max(previous[index + 1], current[index])
            }
            previous = current
        }
        return previous[right.count]
    }

    private static func echoNormalize(_ text: String) -> String {
        normalize(text.folding(options: .diacriticInsensitive, locale: nil)).split(separator: " ")
            .map { numberWords[String($0)] ?? String($0) }
            .joined(separator: " ")
    }

    private static func tokenOverlap(_ left: [String], _ right: [String]) -> Int {
        var remaining = Dictionary(right.map { ($0, 1) }, uniquingKeysWith: +)
        return left.reduce(into: 0) { overlap, token in
            guard remaining[token, default: 0] > 0 else { return }
            overlap += 1
            remaining[token, default: 0] -= 1
        }
    }

    /// Whisper hallucinations that survive the decoder flags: sparse filler phrases,
    /// known phrases repeated while the remote speaker is talking, and single-token
    /// decoder loops. This runs before turn grouping so those artifacts never reach
    /// the output.
    static let repeatedHallucinationPhrases: Set<String> = [
        "thank you",
        "thanks",
        "thank you for watching",
        "thanks for watching",
        "gracias",
        "gracias por ver el video",
    ]
    static let fillerPhrases: Set<String> = repeatedHallucinationPhrases.union([
        "you",
        "bye",
        "okay",
        "yeah",
        "yes",
        "yep",
    ])
    static let repeatedHallucinationMinimumCount = 5
    static let repeatedTokenMinimumCount = 12
    /// A segment whose seconds-per-word exceeds this is too sparse to be real speech.
    static let maxSecondsPerWord: Double = 4.0

    static func dropHallucinations(
        _ segments: [WhisperSegment],
        overlapping otherSegments: [WhisperSegment] = []
    ) -> [WhisperSegment] {
        let grouped = Dictionary(grouping: segments) { normalize($0.text) }
        let repeatedOverlappingPhrases: Set<String> = Set(
            grouped.compactMap { phrase, matches -> String? in
                guard repeatedHallucinationPhrases.contains(phrase),
                      matches.count >= repeatedHallucinationMinimumCount
                else {
                    return nil
                }
                let overlappingCount = matches.filter { segment in
                    otherSegments.contains { other in
                        segment.start < other.end + echoTimeSlack
                            && segment.end > other.start - echoTimeSlack
                    }
                }.count
                return overlappingCount * 2 >= matches.count ? phrase : nil
            })

        var out: [WhisperSegment] = []
        for seg in segments {
            let norm = normalize(seg.text)
            let words = norm.split(separator: " ")
            guard !words.isEmpty else { continue }
            if repeatedOverlappingPhrases.contains(norm) { continue }
            if isRepeatedTokenLoop(words) { continue }

            // Filler phrase stretched over a long, sparse segment => silence hallucination.
            if fillerPhrases.contains(norm) {
                let secondsPerWord = (seg.end - seg.start) / Double(words.count)
                if secondsPerWord > maxSecondsPerWord { continue }
            }

            // Consecutive identical tiny phrase => decoder repetition loop; keep first only.
            if let last = out.last, normalize(last.text) == norm, words.count <= 2 { continue }

            out.append(seg)
        }
        return out
    }

    private static func isRepeatedTokenLoop(_ words: [Substring]) -> Bool {
        guard words.count >= repeatedTokenMinimumCount else { return false }
        let counts = Dictionary(words.map { (String($0), 1) }, uniquingKeysWith: +)
        guard counts.count <= 2, let dominantCount = counts.values.max() else {
            return false
        }
        return dominantCount * 100 >= words.count * 80
    }

    private static func normalize(_ text: String) -> String {
        text.lowercased()
            .filter { $0.isLetter || $0.isNumber || $0.isWhitespace }
            .split(separator: " ").joined(separator: " ")
    }

    static func format(mic: [WhisperSegment], system: [WhisperSegment], header: TranscriptHeader) -> String {
        struct Tagged { let speaker: Speaker; let seg: WhisperSegment }
        let cleanMic = dropHallucinations(mic, overlapping: system)
        let cleanSystem = dropHallucinations(system)
        let all = (cleanMic.map { Tagged(speaker: .me, seg: $0) } + cleanSystem.map { Tagged(speaker: .them, seg: $0) })
            .sorted { $0.seg.start < $1.seg.start }

        var turns: [(speaker: Speaker, start: Double, texts: [String])] = []
        var prevEnd: Double = -.infinity
        var prevSpeaker: Speaker? = nil
        for t in all {
            let text = t.seg.text.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            if prevSpeaker == t.speaker, t.seg.start - prevEnd < pauseGap, !turns.isEmpty {
                turns[turns.count - 1].texts.append(text)
            } else {
                turns.append((t.speaker, t.seg.start, [text]))
            }
            prevEnd = t.seg.end
            prevSpeaker = t.speaker
        }

        // Obsidian-style meeting note: YAML frontmatter matching the vault convention,
        // then a raw "## Transcript" body. A transcript agent may insert "## Summary"
        // above the transcript. Recording metadata (model/duration/cleanup) lives in a
        // trailing HTML comment so it stays out of the rendered note and the graph.
        var out = """
        ---
        date: \(header.date)
        attendees: []
        tags: [meeting, transcript]
        ---

        ## Transcript

        """
        for turn in turns {
            out += "\n[\(hms(turn.start))] **\(turn.speaker.rawValue):** \(turn.texts.joined(separator: " "))\n"
        }
        out += "\n\(metaComment(header))\n"
        return out
    }

    /// Trailing provenance line: `<!-- meetscribe: app=…, duration=…, model=…, cleaned=… -->`.
    static func metaComment(_ header: TranscriptHeader) -> String {
        "<!-- meetscribe: app=\(header.app), duration=\(header.duration), "
            + "model=\(header.model), cleaned=false, processor=none -->"
    }

    /// Records the processor after a validated cleanup pass. The prompt forbids the
    /// processor itself from editing frontmatter or the metadata comment.
    static func markProcessed(_ markdown: String, by processorID: String) -> String {
        markdown.replacingOccurrences(
            of: "cleaned=false, processor=none -->",
            with: "cleaned=true, processor=\(RecordingSession.slug(processorID)) -->")
    }

    /// Extracts the body of the optional "## Summary" section,
    /// or nil if the transcript has none.
    static func extractSummary(_ markdown: String) -> String? {
        guard let range = markdown.range(of: "## Summary") else { return nil }
        let after = markdown[range.upperBound...]
        let body = after.range(of: "\n## ").map { after[..<$0.lowerBound] } ?? after
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    static func hms(_ seconds: Double) -> String {
        let s = Int(seconds)
        return String(format: "%02d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
    }
}
