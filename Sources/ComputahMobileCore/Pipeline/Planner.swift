import Foundation

/// A plan: Tappy commands in order, each one a request the executor already knows how to run
/// ("open notes", "play lofi beats on spotify", "search the web for trains to mumbai").
public struct Plan: Sendable, Equatable, Codable {
    public var steps: [String]
    public init(steps: [String]) { self.steps = steps }
}

/// What the planner knows when it plans or replans.
public struct PlanContext: Sendable, Equatable {
    public var apps: [String]
    /// Steps that already finished.
    public var done: [String] = []
    /// The step that failed and why, when replanning.
    public var failed: (step: String, reason: String)?
    /// The app in front now.
    public var screen: String = ""

    public init(apps: [String], done: [String] = [], failed: (step: String, reason: String)? = nil, screen: String = "") {
        self.apps = apps
        self.done = done
        self.failed = failed
        self.screen = screen
    }

    public static func == (a: PlanContext, b: PlanContext) -> Bool {
        a.apps == b.apps && a.done == b.done && a.failed?.step == b.failed?.step && a.failed?.reason == b.failed?.reason && a.screen == b.screen
    }
}

/// Turns a goal into steps. A generative model (a local 4B), separate from the small choice model.
public protocol Planner: Sendable {
    var name: String { get }
    func plan(goal: String, context: PlanContext) async throws -> Plan
}

/// Which requests go to the planner: open-ended ones only. Code-owned tasks stay fast and model-free.
public enum PlanRouter {
    static let planWords: Set<String> = ["plan", "research", "compare", "find", "best", "organize", "prepare", "help",
                                         "figure", "decide", "something", "bored", "recommend", "suggest", "trip", "travel"]

    public static func shouldPlan(_ request: String, screen: ScreenSnapshot, playbooks: [any Playbook], catalog: Catalog) -> Bool {
        let parsed = ParsedRequest(request, catalog: catalog)
        if playbooks.owner(of: parsed, screen: screen, catalog: catalog) != nil { return false }
        if Clarifier.check(request, screen: screen, catalog: catalog) != nil { return false }   // a question settles it
        return !parsed.words.isDisjoint(with: planWords) || parsed.words.count >= 7
    }
}

/// A planner behind an OpenAI-compatible chat endpoint, e.g. `mlx_lm.server` running Qwen3.5-4B on this Mac.
public struct ChatPlanner: Planner {
    public let endpoint: URL
    public let model: String
    public let transport: any HTTPTransport
    public var maxSteps: Int
    public var name: String { model }

    public init(baseURL: URL, model: String, transport: any HTTPTransport = URLSession.shared, maxSteps: Int = 6) {
        self.endpoint = baseURL.appending(path: "v1/chat/completions")
        self.model = model
        self.transport = transport
        self.maxSteps = maxSteps
    }

    static let system = """
    You plan tasks for Tappy, an assistant that operates apps on the user's device one step at a time.
    Write the plan as JSON only: {"steps": ["...", "..."]}. No other text.
    Each step is one short command Tappy can do in one app:
    "open <app>", "play <what> on <app>", "search the web for <words>", "search youtube for <words>",
    "type <text> into <field>", "tap <button or item>", "ask the user to confirm <what>".
    Use only these apps: {apps}.
    Rules:
    - Music, songs, an artist, a mood or a podcast: ONE step, "play <what> on Spotify". Videos: "play <what> on YouTube".
      Turn a mood into what to play ("focus" → "instrumental focus music", "relax" → "lofi beats").
    - "play <what> on <app>" already opens the app and searches: never add "open <app>" or "tap" before or after it.
    - Information (trains, prices, news, how-to): "search the web for <specific words>".
    - Never pay, book, send, post or delete: end with "ask the user to confirm <what>".
    - Use at most {max} steps, and as few as possible. Keep the user's names, places and dates.
    Examples:
    Goal: put on something chill for my evening walk
    {"steps": ["play chill evening walk playlist on Spotify"]}
    Goal: I miss Arijit Singh
    {"steps": ["play Arijit Singh on Spotify"]}
    Goal: show me how to fold a paper crane
    {"steps": ["play how to fold a paper crane on YouTube"]}
    Goal: help me plan a weekend in Goa from Pune
    {"steps": ["search the web for trains from Pune to Goa this weekend", "search the web for hotels in Goa this weekend", "ask the user to confirm which train and hotel to book"]}
    """

    public func prompt(goal: String, context: PlanContext) -> [[String: String]] {
        var user = "Goal: \(goal)"
        if !context.screen.isEmpty { user += "\nApp in front now: \(context.screen)" }
        if !context.done.isEmpty { user += "\nAlready done: " + context.done.map { "“\($0)”" }.joined(separator: ", ") }
        if let failed = context.failed {
            user += "\nThis step failed: “\(failed.step)” (\(failed.reason))."
            user += "\nWrite only the remaining steps, and use a different way for the failed part."
        }
        let system = Self.system.replacingOccurrences(of: "{apps}", with: context.apps.joined(separator: ", "))
            .replacingOccurrences(of: "{max}", with: String(maxSteps))
        return [["role": "system", "content": system], ["role": "user", "content": user]]
    }

    public func plan(goal: String, context: PlanContext) async throws -> Plan {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 60
        let body: [String: Any] = [
            "model": model, "messages": prompt(goal: goal, context: context), "temperature": 0, "max_tokens": 400,
            "chat_template_kwargs": ["enable_thinking": false],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await transport.send(request)
        guard (200..<300).contains(response.statusCode) else { throw ChoiceModelError.service(response.statusCode) }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = (root["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any],
              let content = message["content"] as? String else { throw ChoiceModelError.invalid("Planner reply has no message.") }
        return try Self.parse(content, maxSteps: maxSteps)
    }

    /// The JSON plan inside a reply that may also hold thinking or code fences.
    static func parse(_ content: String, maxSteps: Int) throws -> Plan {
        var text = content
        if let end = text.range(of: "</think>") { text = String(text[end.upperBound...]) }
        guard let start = text.firstIndex(of: "{"), let stop = text.lastIndex(of: "}"), start < stop,
              let json = try? JSONSerialization.jsonObject(with: Data(text[start...stop].utf8)) as? [String: Any],
              let steps = json["steps"] as? [String] else { throw ChoiceModelError.invalid("Planner did not return a JSON plan.") }
        let clean = steps.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !clean.isEmpty else { throw ChoiceModelError.invalid("Planner returned an empty plan.") }
        return Plan(steps: Array(clean.prefix(maxSteps)))
    }
}
