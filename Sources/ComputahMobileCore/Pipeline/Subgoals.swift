import Foundation

/// Splits a request into the parts it asks for, in order, with no model:
/// "open settings and then play lofi beats on youtube" → ["open settings", "play lofi beats on youtube"].
///
/// A split happens only at "and", "then", "and then", or a comma or semicolon, and only when the next part starts with
/// an action verb and both parts have at least two words. So "play rock and roll on spotify" and
/// "search for salt and pepper chicken" stay whole.
public enum Subgoals {
    static let verbs: Set<String> = [
        "play", "open", "launch", "start", "search", "find", "show", "watch", "listen", "type", "write", "add", "send",
        "call", "text", "message", "book", "turn", "set", "go", "take", "check", "look", "put", "plan", "research",
        "save", "copy", "paste", "share", "create", "make", "remind", "note", "ask", "tell", "close", "pause", "stop",
    ]
    /// Words that may sit between the connector and the verb: "and then also open …".
    static let fillers: Set<String> = ["and", "then", "also", "please", "after", "that", "next"]

    static func norm(_ word: String) -> String {
        word.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.symbols))
    }

    public static func split(_ command: String) -> [String] {
        let words = command.split(whereSeparator: \.isWhitespace).map(String.init)
        var parts: [[String]] = [[]]

        /// Whether a part starts with an action ("open …", "please play …"), not a feeling ("I'm bored").
        func isAction(_ part: [String]) -> Bool {
            guard let first = part.first(where: { !fillers.contains(norm($0)) && norm($0) != "please" }) else { return false }
            return verbs.contains(norm(first))
        }

        /// Index of the verb that starts a new part, when a split at `start` is allowed: both parts must be actions.
        func nextPart(from start: Int) -> Int? {
            var k = start
            while k < words.count, fillers.contains(norm(words[k])) { k += 1 }
            guard k < words.count, verbs.contains(norm(words[k])), parts[parts.count - 1].count >= 2,
                  isAction(parts[parts.count - 1]), words.count - k >= 2 else { return nil }
            return k
        }

        var i = 0
        while i < words.count {
            let word = words[i]
            if ["and", "then"].contains(norm(word)), let k = nextPart(from: i + 1) {
                parts.append([])
                i = k
                continue
            }
            parts[parts.count - 1].append(word)
            if word.hasSuffix(",") || word.hasSuffix(";"), let k = nextPart(from: i + 1) {
                parts[parts.count - 1][parts[parts.count - 1].count - 1] = String(word.dropLast())
                parts.append([])
                i = k
                continue
            }
            i += 1
        }
        return parts.map { $0.joined(separator: " ") }.filter { !$0.isEmpty }
    }

    /// A later part that names no app works in the app an earlier part named, for media and app verbs:
    /// ["open spotify", "play some pop songs"] → ["open spotify", "play some pop songs on Spotify"].
    public static func carryApp(_ parts: [String], catalog: Catalog) -> [String] {
        var last: AppEntry?
        return parts.map { part in
            let parsed = ParsedRequest(part, catalog: catalog)
            if let app = parsed.app { last = app; return part }
            guard let last, !parsed.words.isDisjoint(with: ["play", "listen", "watch", "search", "find"]) else { return part }
            return "\(part) on \(last.name)"
        }
    }
}
