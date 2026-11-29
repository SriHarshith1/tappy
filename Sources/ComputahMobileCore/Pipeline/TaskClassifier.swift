import Foundation

/// How the pipeline treats a request.
public enum TaskClass: String, Sendable, Codable, CaseIterable, Comparable {
    /// Research or a one-time job: never cached, always the Kev loop.
    case oneOff
    /// Repeatable and harmless: runs without asking, may be cached.
    case safe
    /// Money, bookings, messages, deletion: the user approves the plan first.
    case needsReview

    var risk: Int { self == .needsReview ? 2 : self == .safe ? 1 : 0 }
    public static func < (a: TaskClass, b: TaskClass) -> Bool { a.risk < b.risk }
}

/// Rules first, then Kev. Rules set a floor that Kev can never lower.
public struct TaskClassifier: Sendable {
    public let model: (any ChoiceModel)?
    /// The answer must lead the runner-up by this much (see `ChoiceAnswer.margin`), else the model counts as unsure.
    public var minMargin: Double

    public init(model: (any ChoiceModel)? = nil, minMargin: Double = 0.1) {
        self.model = model
        self.minMargin = minMargin
    }

    static let reviewWords = SafetyPolicy.riskyWords + [
        "booking", "ticket", "tickets", "flight", "flights", "train", "trains", "bus", "hotel", "cab", "uber", "ola",
        "payment", "upi", "money", "message", "messages", "email", "mail", "dm", "whatsapp", "tweet", "unsubscribe",
    ]
    static let oneOffWords = [
        "research", "find out", "look up", "explain", "summarize", "summarise", "compare", "write", "draft",
        "brainstorm", "learn", "conversation", "ask claude", "ask chatgpt",
    ]

    /// Word rules alone.
    public static func rules(_ command: String) -> TaskClass {
        // A web search only reads: "search the web for train tickets" books nothing.
        if WebSearchPlaybook.query(command) != nil { return .safe }
        let text = command.lowercased()
        func has(_ words: [String]) -> Bool {
            words.contains { text.range(of: "\\b\(NSRegularExpression.escapedPattern(for: $0))\\b", options: .regularExpression) != nil }
        }
        if has(reviewWords) { return .needsReview }
        if has(oneOffWords) { return .oneOff }
        return .safe
    }

    public func classify(_ command: String) async -> TaskClass {
        let floor = Self.rules(command)
        if WebSearchPlaybook.query(command) != nil { return .safe }   // read-only: no model needed
        guard floor != .needsReview, let model else { return floor }
        let question = ChoiceQuestion(key: "class", instructions: "Choose how the phone agent should treat this spoken request.", options: [
            ChoiceOption("one_off", "Research, writing, or a one-time job whose steps will not repeat."),
            ChoiceOption("safe", "A repeatable, harmless phone task such as opening, playing, searching, or adding a note."),
            ChoiceOption("needs_review", "Spends money, books, sends or posts something, deletes data, or contacts a person."),
        ])
        guard let answer = try? await model.choose(state: ["request": command], questions: [question])["class"],
              let choice = answer.choice else { return floor }
        switch choice {
        case "needs_review": return .needsReview
        case "one_off": return floor == .safe && answer.margin >= minMargin ? .oneOff : floor
        default: return answer.margin < minMargin ? .needsReview : floor
        }
    }
}
