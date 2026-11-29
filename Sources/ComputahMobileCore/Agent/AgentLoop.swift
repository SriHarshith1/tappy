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
    public var maxActionOptions: Int

    public init(model: any ChoiceModel, screen: any ScreenDriver, catalog: Catalog = .standard,
                gate: any ConfirmationGate = AlwaysDeny(), maxSteps: Int = 15, maxNoEffect: Int = 2,
                maxActionOptions: Int = 160) {
        self.model = model
        self.screen = screen
        self.catalog = catalog
        self.gate = gate
        self.maxSteps = maxSteps
        self.maxNoEffect = maxNoEffect
        self.maxActionOptions = maxActionOptions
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
                // The screen is evidence the model cannot overrule: an app that was asked for and is now in front is progress.
                if verdict != "complete" && verdict != "progress", case .openApp(let id) = action,
                   before.bundleID != id, after.bundleID == id {
                    verdict = "progress"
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

    func actionOptions(_ screen: ScreenSnapshot) -> [ChoiceOption] {
        var options: [ChoiceOption] = []
        for element in screen.elements where SafetyPolicy.isOffered(element) {
            if element.role == .staticText && element.label.isEmpty { continue }
            var detail = Self.name(element)
            if !element.value.isEmpty { detail += ", value “\(element.value.prefix(60))”" }
            if element.selected { detail += ", selected" }
            if element.acceptsText {
                options.append(ChoiceOption("\(element.id)_type", "Type text into the \(element.role.rawValue) \(detail)."))
                options.append(ChoiceOption("\(element.id)_submit", "Press Return in the \(element.role.rawValue) \(detail)."))
            } else {
                options.append(ChoiceOption("\(element.id)_tap", "Tap the \(element.role.rawValue) \(detail)."))
            }
            if options.count >= maxActionOptions { break }
        }
        options += [
            ChoiceOption("swipe_up", "Scroll down to reveal content below."),
            ChoiceOption("swipe_down", "Scroll up to reveal content above."),
            ChoiceOption("back", "Go back to the previous screen in this app."),
        ]
        return options
    }

    func decide(source: SourceTokens, screen: ScreenSnapshot, progress: [String]) async throws -> Step {
        let questions = [
            ChoiceQuestion(key: "route", instructions: "Choose how to advance the unfinished part of the request next.", options: [
                ChoiceOption("screen_action", "Act on an element of the current screen (tap, type, scroll, back)."),
                ChoiceOption("open_app", "Open an app from the app list."),
                ChoiceOption("open_link", "Use a shortcut link that jumps straight to a result inside an app."),
                ChoiceOption("done", "The verified progress already satisfies the whole request."),
            ]),
            ChoiceQuestion(key: "action", instructions: "If acting on the screen, choose the element action that advances the request.",
                           options: actionOptions(screen)),
            ChoiceQuestion(key: "app", instructions: "If opening an app, choose the app the request needs.",
                           options: catalog.apps.map { ChoiceOption($0.bundleID, ([$0.name] + $0.aliases).joined(separator: " / ")) }),
            ChoiceQuestion(key: "link", instructions: "If using a shortcut link, choose the one that jumps closest to the result.",
                           options: catalog.links.map { ChoiceOption($0.id, $0.summary + ($0.takesValue ? " Needs a value from the request." : "")) }),
            ChoiceQuestion(key: "value_start", instructions: "If the next step needs text or search words from the request, choose the first source token of that value.",
                           options: source.options),
            ChoiceQuestion(key: "value_end", instructions: "If the next step needs text or search words from the request, choose the last source token of that value.",
                           options: source.options),
        ]
        let state = [
            "original_request": source.source,
            "source_tokens": source.wire,
            "verified_progress": progress.isEmpty ? "none" : progress.joined(separator: "\n"),
            "observed_scene": screen.scene,
        ]
        let answers = try await model.choose(state: state, questions: questions)
        guard let route = answers["route"]?.choice ?? Self.impliedRoute(answers, on: screen) else {
            return .abstain("I wasn't sure what to do next.")
        }
        let value = answers["value_start"]?.choice.flatMap { start in
            answers["value_end"]?.choice.flatMap { source.span(from: start, to: $0) }
        }

        switch route {
        case "done":
            return .done
        case "open_app":
            guard let id = answers["app"]?.choice, let app = catalog.apps.first(where: { $0.bundleID == id }) else {
                return .abstain("I couldn't tell which app to open.")
            }
            return id == "com.apple.springboard" ? .act(.home, "go to the Home Screen", .home)
                : .act(.openApp(bundleID: id), "open \(app.name)", .openApp(bundleID: id))
        case "open_link":
            guard let id = answers["link"]?.choice, let link = catalog.links.first(where: { $0.id == id }) else {
                return .abstain("No shortcut link fits.")
            }
            guard let url = link.url(value: value) else { return .abstain("\(id) needs words from the request.") }
            return .act(.openURL(url), "open \(link.takesValue ? "\(id) for “\(value ?? "")”" : id)",
                        .openLink(id: id, value: link.takesValue ? value.map(RecipeText.literal) : nil))
        default:
            guard let choice = answers["action"]?.choice else { return .abstain("Nothing on this screen matches.") }
            switch choice {
            case "swipe_up": return .act(.swipe(.up), "scroll down", .swipe(.up))
            case "swipe_down": return .act(.swipe(.down), "scroll up", .swipe(.down))
            case "back": return .act(.back, "go back", .back)
            default: break
            }
            guard let cut = choice.lastIndex(of: "_") else { return .abstain("I got an action I don't recognize.") }
            let id = String(choice[..<cut]), op = choice[choice.index(after: cut)...]
            guard let element = screen.element(id), SafetyPolicy.isOffered(element) else { return .abstain("That control is gone.") }
            let name = Self.name(element)
            let match = ElementMatch(element)
            switch op {
            case "type":
                guard let value else { return .abstain("I couldn't find the text to type in your request.") }
                return .act(.type(elementID: id, text: value), "type “\(value)” into \(name)", .type(match, .literal(value)))
            case "submit":
                return .act(.submit(elementID: id), "press Return in \(name)", .submit(match))
            default:
                return .act(.tap(elementID: id), "tap \(name)", .tap(match))
            }
        }
    }

    /// Small models (Kev 0.8B) often abstain on the abstract route question while they answer the concrete ones well.
    /// Then the concrete answers decide: an app that is not open yet → open it (harmless); a chosen screen action →
    /// that action (risky ones still pass the confirmation gate). Links are not implied: their value spans are the
    /// weakest answers. With neither, the loop still abstains.
    static func impliedRoute(_ answers: [String: ChoiceAnswer], on screen: ScreenSnapshot) -> String? {
        if let app = answers["app"]?.choice, app != screen.bundleID { return "open_app" }
        if answers["action"]?.choice != nil { return "screen_action" }
        return nil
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
