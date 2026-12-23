import Foundation

enum TranscriptTopicSuggester {
    private static let stopwords: Set<String> = [
        "about", "actually", "all", "also", "and", "are", "because", "been", "being",
        "but", "can", "could", "data", "did", "does", "doing", "for", "from",
        "going", "good", "have", "here", "how", "into", "issue", "just", "know",
        "like", "make", "maybe", "meeting", "need", "now", "okay", "one", "our",
        "not", "problem", "really", "right", "see", "should", "some", "than", "thank",
        "that", "the", "their", "them", "then", "there", "these", "they", "thing",
        "things", "think", "this", "those", "three", "two", "use", "used", "using",
        "very", "want", "was", "we", "were", "what", "when", "where", "which",
        "will", "with", "would", "yeah", "yes", "you", "your",
        // Conversation filler that used to win on frequency ("let-say", "last-week").
        "after", "again", "any", "before", "come", "didn", "different", "doesn", "don",
        "even", "every", "get", "give", "got", "had", "has", "him", "her", "his", "isn",
        "last", "let", "lot", "many", "mean", "more", "most", "much", "new", "next",
        "only", "other", "out", "over", "part", "people", "point", "put", "said", "same",
        "say", "saying", "she", "show", "something", "still", "such", "sure", "take",
        "talk", "tell", "time", "today", "tomorrow", "try", "wasn", "way", "week", "well",
        "who", "why", "won", "work", "yesterday",
        // Verbs every summary uses.
        "agree", "agreed", "discuss", "discussed", "discusses", "discussing",
        "discussion", "speaker", "speakers", "team", "aligned", "asked", "between",
        "call", "confirmed", "conversation", "covered", "covers", "decided", "during",
        "explained", "focus", "focused", "group", "include", "includes", "including",
        "needed", "needs", "noted", "participant", "participants", "plan", "plans",
        "proposed", "reviewed", "session", "shared", "steps", "suggested", "through",
        "update", "updates", "walked", "while",
        "como", "con", "cuando", "datos", "del", "desde", "entonces", "esta",
        "este", "esto", "gracias", "hay", "los", "para", "pero", "por", "porque",
        "que", "sin", "son", "una", "vale", "vamos", "más",
        "ahora", "algo", "así", "aquí", "bien", "bueno", "claro", "cosa", "cosas",
        "creo", "decir", "digo", "donde", "ella", "ellos", "eso", "esa", "ese", "está",
        "están", "estamos", "hacer", "hace", "las", "luego", "mañana", "mismo", "muy",
        "nada", "nos", "otra", "otro", "pues", "puede", "semana", "ser", "sobre",
        "también", "tema", "tiene", "todo", "todos", "unos", "ver", "verdad",
        "acordaron", "equipo", "explicó", "hablaron", "participantes", "reunión",
        "revisaron",
        // Joining words an agent may leave in a long topic.
        "a", "an", "as", "at", "by", "in", "is", "it", "of", "on", "or", "to",
        "al", "de", "el", "en", "la", "un", "y",
    ]

    static func isFiller(_ word: String) -> Bool { stopwords.contains(word.lowercased()) }

    static func slug(mic: [WhisperSegment], system: [WhisperSegment]) -> String? {
        let text = (mic + system)
            .sorted { $0.start < $1.start }
            .map(\.text)
            .joined(separator: " ")
        return slug(text)
    }

    static func slug(_ text: String) -> String? {
        let tokens = text
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { word in
                // Two letters only as an acronym: "AI" and "Q3", not "we".
                (word.count >= 3 || (word.count == 2 && word == word.uppercased() && word != "OK"))
                    && !word.allSatisfy(\.isNumber)
                    && !isFiller(word)
            }
            .map { $0.lowercased() }
        guard !tokens.isEmpty else { return nil }

        let counts = Dictionary(tokens.map { ($0, 1) }, uniquingKeysWith: +)
        let firstIndex = Dictionary(
            tokens.enumerated().reversed().map { ($0.element, $0.offset) },
            uniquingKeysWith: { latest, _ in latest })
        let pairs = zip(tokens, tokens.dropFirst())
            .filter { $0 != $1 }
            .map { "\($0)-\($1)" }
        let pairCounts = Dictionary(pairs.map { ($0, 1) }, uniquingKeysWith: +)
        if let pair = pairCounts.keys.max(by: { left, right in
            let leftWords = left.split(separator: "-").map(String.init)
            let rightWords = right.split(separator: "-").map(String.init)
            let leftScore = pairCounts[left, default: 0] * 4
                + leftWords.reduce(0) { $0 + counts[$1, default: 0] }
            let rightScore = pairCounts[right, default: 0] * 4
                + rightWords.reduce(0) { $0 + counts[$1, default: 0] }
            if leftScore != rightScore { return leftScore < rightScore }
            return (firstIndex[leftWords[0]] ?? .max)
                > (firstIndex[rightWords[0]] ?? .max)
        }) {
            return RecordingSession.slug(pair)
        }

        let token = tokens.max {
            let left = counts[$0, default: 0]
            let right = counts[$1, default: 0]
            if left != right { return left < right }
            return (firstIndex[$0] ?? .max) > (firstIndex[$1] ?? .max)
        }
        return token.map(RecordingSession.slug)
    }
}
