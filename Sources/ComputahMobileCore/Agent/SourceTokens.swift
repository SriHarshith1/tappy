import Foundation

/// Words and punctuation of the user's request with UTF-16 positions.
/// The model selects token IDs; code extracts the original text so the model never rewrites values.
public struct SourceTokens: Sendable, Equatable {
    public struct Token: Sendable, Equatable {
        public let id: String
        public let text: String
        public let start: Int
        public let end: Int
    }

    public let source: String
    public let tokens: [Token]

    public init(_ source: String) {
        self.source = source
        let units = Array(source.utf16)
        var tokens: [Token] = []
        var index = 0
        func isSpace(_ unit: UInt16) -> Bool { unit == 32 || unit == 9 || unit == 10 || unit == 13 }
        func isWordish(_ unit: UInt16) -> Bool {
            guard let scalar = Unicode.Scalar(unit) else { return true } // surrogate halves belong to words
            return CharacterSet.alphanumerics.contains(scalar) || "'@._-/:#%&+=?~".unicodeScalars.contains(scalar)
        }
        while index < units.count {
            if isSpace(units[index]) { index += 1; continue }
            let start = index
            if isWordish(units[index]) {
                while index < units.count, !isSpace(units[index]), isWordish(units[index]) { index += 1 }
            } else {
                index += 1
            }
            let text = String(decoding: units[start..<index], as: UTF16.self)
            tokens.append(Token(id: "t\(tokens.count)", text: text, start: start, end: index))
        }
        self.tokens = tokens
    }

    /// Model-facing list: `t0=Find t1=flights …`.
    public var wire: String { tokens.map { "\($0.id)=\($0.text)" }.joined(separator: " ") }

    var options: [ChoiceOption] { tokens.map { ChoiceOption($0.id, "Token \"\($0.text)\" at UTF-16 \($0.start)") } }

    /// Original text from the first token's start to the last token's end, with wrapping quotes removed.
    public func span(from startID: String, to endID: String) -> String? {
        guard let first = tokens.firstIndex(where: { $0.id == startID }),
              let last = tokens.firstIndex(where: { $0.id == endID }), first <= last else { return nil }
        let units = Array(source.utf16)[tokens[first].start..<tokens[last].end]
        var text = String(decoding: units, as: UTF16.self)
        let quotes: Set<Character> = ["\"", "'", "“", "”", "‘", "’"]
        while let f = text.first, let l = text.last, text.count >= 2, quotes.contains(f), quotes.contains(l) {
            text = String(text.dropFirst().dropLast())
        }
        return text.isEmpty ? nil : text
    }
}
