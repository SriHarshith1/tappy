import Foundation

/// Asks the user a question and waits for the answer. Hands speaks it; the next "Hey Siri, ask Tappy …" answers it.
/// Returns nil when nobody answers in time.
public protocol Asker: Sendable {
    func ask(_ question: String, choices: [String]) async -> String?
}

public struct NoAsker: Asker {
    public init() {}
    public func ask(_ question: String, choices: [String]) async -> String? { nil }
}

/// A missing piece of a request, found by code.
public struct Clarification: Sendable {
    public let question: String
    /// Offered answers; empty for free text.
    public let choices: [String]
    /// Used when nobody answers. nil: there is no safe guess, so the task stops.
    public let fallback: String?
    /// The request rewritten with the answer.
    public let fill: @Sendable (String) -> String

    /// The answer as one of `choices` when it names one ("youtube please" → "YouTube"), else the text itself.
    public func normalize(_ answer: String) -> String {
        let lower = answer.lowercased()
        return choices.first { lower.contains($0.lowercased()) } ?? answer.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Slot checks, code only. At most one question is asked per request (the pipeline enforces it).
public enum Clarifier {
    static let mediaApps = ["Spotify", "YouTube", "Apple Music"]
    static let mediaVerbs: Set<String> = ["play", "listen", "watch"]

    /// Whether `check` could ask anything for this request, from the words alone (so the screen is read only then).
    public static func mightAsk(_ request: String, catalog: Catalog) -> Bool {
        let parsed = ParsedRequest(request, catalog: catalog)
        guard !parsed.words.isDisjoint(with: mediaVerbs) else { return false }
        let namedMediaApp = parsed.app.map { PlayMediaPlaybook.links[$0.bundleID] != nil } ?? false
        let vague = parsed.query.map { ["music", "something", "some music", "a song", "songs"].contains($0.lowercased()) } ?? true
        return !namedMediaApp || vague
    }

    public static func check(_ request: String, screen: ScreenSnapshot, catalog: Catalog) -> Clarification? {
        let parsed = ParsedRequest(request, catalog: catalog)
        guard !parsed.words.isDisjoint(with: mediaVerbs) else { return nil }
        let mediaInFront = PlayMediaPlaybook.links[screen.bundleID] != nil
        let namedMediaApp = parsed.app.map { PlayMediaPlaybook.links[$0.bundleID] != nil } ?? false
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)

        // What to play is missing: "play on spotify", "play some music".
        if parsed.query == nil || ["music", "something", "some music", "a song", "songs"].contains(parsed.query!.lowercased()) {
            guard namedMediaApp || mediaInFront else { return nil }
            let app = parsed.app?.name ?? catalog.apps.first { $0.bundleID == screen.bundleID }?.name ?? "Spotify"
            let verb = parsed.words.contains("watch") ? "watch" : "play"
            return Clarification(question: "What should I \(verb)?", choices: [], fallback: nil) { answer in "\(verb) \(answer) on \(app)" }
        }
        // Which app is missing: "play lofi beats".
        if !namedMediaApp && !mediaInFront {
            let guess = parsed.words.contains("watch") ? "YouTube" : "Spotify"
            return Clarification(question: "Which app should I use: Spotify, YouTube or Apple Music?", choices: mediaApps,
                                 fallback: guess) { answer in "\(trimmed) on \(answer)" }
        }
        return nil
    }
}
