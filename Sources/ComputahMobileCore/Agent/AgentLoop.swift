import Foundation

public enum AgentOutcome: Sendable, Equatable, Codable {
    case completed(String)
    /// The model abstained (`none_here`) or bounded checks could not confirm progress.
    case uncertain(String)
    case declined(String)
    case cancelled
    case failed(String)

    public var spoken: String {
        switch self {
        case .completed(let s): "Done. \(s)."
        case .uncertain(let s): "I stopped. \(s)"
        case .declined(let s): "Okay, I didn't \(s)."
        case .cancelled: "Cancelled."
        case .failed(let s): "Something went wrong. \(s)"
        }
    }
}

public enum AgentEvent: Sendable, Equatable, Codable {
    case observing(String)
    case decided(String)
    case awaitingConfirmation(String)
    case acted(String)
    case verified(String)
    /// The pipeline sorted the request: `oneOff`, `safe` or `needsReview`.
    case classified(String)
    /// A saved recipe matched the request and is being replayed.
    case replaying(String)
    /// The replay stopped matching the screen; Kev takes over from here.
    case fellBack(String)
    /// Attempt number that is starting after a failed attempt.
    case retrying(Int)
    case finished(AgentOutcome)
}

/// Anything Hands can run for one spoken command.
public protocol AgentRunner: Sendable {
    func run(_ command: String, events: @escaping @Sendable (AgentEvent) -> Void) async -> AgentOutcome
}

/// Observe → decide → check → act → verify, bounded by `maxSteps`. Runs inside Hands.
public struct AgentLoop: AgentRunner {
    public let model: any ChoiceModel
    public let screen: any ScreenDriver
    public let catalog: Catalog
    public let gate: any ConfirmationGate
    public var maxSteps: Int
    public var maxNoEffect: Int
    /// Screen elements considered for the menu.
    public var maxActionOptions: Int
    /// Menu items the model chooses from (plus "done"). Small models choose better from short menus.
    public var maxMenuItems: Int

    public init(model: any ChoiceModel, screen: any ScreenDriver, catalog: Catalog = .standard,
                gate: any ConfirmationGate = AlwaysDeny(), maxSteps: Int = 15, maxNoEffect: Int = 2,
                maxActionOptions: Int = 160, maxMenuItems: Int = 8) {
        self.model = model
        self.screen = screen
        self.catalog = catalog
        self.gate = gate
        self.maxSteps = maxSteps
        self.maxNoEffect = maxNoEffect
        self.maxActionOptions = maxActionOptions
        self.maxMenuItems = maxMenuItems
    }

    public func run(_ command: String, events: @escaping @Sendable (AgentEvent) -> Void = { _ in }) async -> AgentOutcome {
        let outcome = await runTraced(command, events: events).outcome
        events(.finished(outcome))
        return outcome
    }

    /// The outcome plus every step that visibly worked, as recipe steps with literal values.
    /// `progress` is what earlier attempts or a replay already did, so the loop continues instead of restarting.
    public func runTraced(_ command: String, progress start: [String] = [],
                          events: @Sendable (AgentEvent) -> Void = { _ in })
        async -> (outcome: AgentOutcome, trace: [RecipeStep], progress: [String]) {
        var trace: [RecipeStep] = []
        var progress = start
        let outcome = await execute(command, progress: &progress, trace: &trace, events: events)
        return (outcome, trace, progress)
    }

    private func execute(_ command: String, progress: inout [String], trace: inout [RecipeStep],
                         events: @Sendable (AgentEvent) -> Void) async -> AgentOutcome {
        let source = SourceTokens(command)
        guard !source.tokens.isEmpty else { return .uncertain("The request was empty.") }
        var noEffect = 0
        do {
            for _ in 0..<maxSteps {
                try Task.checkCancellation()
                let before = try await screen.snapshot()
                events(.observing(before.appName))

                let step = try await decide(source: source, screen: before, progress: progress)
                try Task.checkCancellation()
                guard case .act(let action, let summary, let recorded) = step else {
                    if case .abstain(let reason) = step { return .uncertain(reason) }
                    return .completed(progress.last ?? "Nothing needed to change")
                }
                events(.decided(summary))
                if SafetyPolicy.needsConfirmation(action, on: before) {
                    events(.awaitingConfirmation(summary))
                    guard await gate.confirm(summary) else { return Task.isCancelled ? .cancelled : .declined(summary) }
                }
                try Task.checkCancellation()
                let receipt = try await screen.perform(action)
                guard receipt.dispatched else { return .failed("Could not \(summary): \(receipt.detail)") }
                events(.acted(summary))

                let after = try await screen.snapshot()
                var verdict = try await verify(source: source, before: before, after: after, summary: summary, progress: progress)
                // The screen is evidence the model cannot overrule: a visible change is progress, an unchanged screen is not.
                if verdict != "complete" && verdict != "progress" && after != before {
                    verdict = "progress"
                } else if verdict == "progress" && after == before {
                    verdict = "no_effect"
                }
                switch verdict {
                case "complete":
                    events(.verified("complete"))
                    trace.append(recorded)
                    return .completed(summary)
                case "progress":
                    events(.verified("progress"))
                    noEffect = 0
                    trace.append(recorded)
                    progress.append(summary)
                default:
                    events(.verified("no effect"))
                    noEffect += 1
                    // Uncertain input is never repeated blind; after repeated no-effect steps, stop.
                    if noEffect >= maxNoEffect { return .uncertain("Nothing changed after I tried to \(summary).") }
                    progress.append("\(summary) (no visible effect)")
                }
            }
            return .uncertain("I ran out of steps after \(maxSteps) tries.")
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // MARK: Decide

    enum Step {
        case done
        case abstain(String)
        case act(ScreenAction, String, RecipeStep)
    }

    static func name(_ element: ScreenElement) -> String {
        element.label.isEmpty ? element.role.rawValue : "“\(element.label)”"
    }

    /// The menu for this screen (also used by tests).
    func menu(for command: String, screen: ScreenSnapshot, progress: [String]) -> [MenuItem] {
        ActionMenu.build(ParsedRequest(command, catalog: catalog), screen: screen, catalog: catalog, progress: progress,
                         limit: maxMenuItems, maxElements: maxActionOptions)
    }

    /// Code builds the menu of concrete next steps; the model answers one question: which item.
    func decide(source: SourceTokens, screen: ScreenSnapshot, progress: [String]) async throws -> Step {
        let items = menu(for: source.source, screen: screen, progress: progress)
        let question = ChoiceQuestion(key: "next", instructions: "Choose the one next step that moves the request forward on this screen.",
                                      options: items.map { ChoiceOption($0.id, $0.text) })
        let state = [
            "original_request": source.source,
            "verified_progress": progress.isEmpty ? "none" : progress.joined(separator: "\n"),
            "observed_scene": screen.scene,
        ]
        let answer = try await model.choose(state: state, questions: [question])["next"]
        guard let id = answer?.choice ?? answer.flatMap({ Self.agreedPick($0, items: items) }) else {
            return .abstain("I wasn't sure what to do next.")
        }
        guard let item = items.first(where: { $0.id == id }) else { return .abstain("That option is not on the menu.") }
        guard let action = item.action, let recorded = item.recorded else { return .done }
        return .act(action, item.summary, recorded)
    }

    /// Small models over-pick `none_here`. When it wins by less than `closeCall`, and the model's best real item is the
    /// same item the code ranked first, code and model agree: take it. Risky items still go through the gate.
    static func agreedPick(_ answer: ChoiceAnswer, items: [MenuItem], closeCall: Double = 0.1) -> String? {
        guard let codeTop = items.first, codeTop.id != ActionMenu.doneID,
              let pNone = answer.probabilities[SystemOneClient.noneID] else { return nil }
        let real = answer.probabilities.filter { $0.key != SystemOneClient.noneID }
        guard let best = real.max(by: { $0.value < $1.value }), best.key == codeTop.id, pNone - best.value < closeCall else { return nil }
        return best.key
    }

    // MARK: Verify

    func verify(source: SourceTokens, before: ScreenSnapshot, after: ScreenSnapshot, summary: String, progress: [String]) async throws -> String {
        let state = [
            "original_request": source.source,
            "verified_progress": progress.isEmpty ? "none" : progress.joined(separator: "\n"),
            "dispatched_action": summary,
            "scene_before": before.scene,
            "scene_after": after.scene,
        ]
        let question = ChoiceQuestion(key: "outcome", instructions: "Compare the screen before and after the dispatched action.", options: [
            ChoiceOption("complete", "The whole request is now visibly satisfied."),
            ChoiceOption("progress", "The action visibly advanced the request, and work remains."),
            ChoiceOption("no_effect", "The screen shows no effect that advances the request."),
        ])
        return try await model.choose(state: state, questions: [question])["outcome"]?.choice ?? "no_effect"
    }
}
