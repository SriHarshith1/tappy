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
    /// A multi-part request started its next part, e.g. "2/2: play lofi beats on youtube".
    case subgoal(String)
    /// Tappy asked the user for a missing detail.
    case asking(String)
    /// The planner wrote (or rewrote) a plan: steps joined with " → ".
    case planned(String)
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
    /// Known paths for common tasks, asked before the general menu.
    public var playbooks: [any Playbook]
    /// Taps that failed before (dead ends, no effect), per app. They rank lower or drop out of menus.
    public let lessons: (any LessonStore)?
    /// Local training traces (decisions with their outcomes). nil: nothing is logged.
    public let traces: (any TraceSink)?

    public init(model: any ChoiceModel, screen: any ScreenDriver, catalog: Catalog = .standard,
                gate: any ConfirmationGate = AlwaysDeny(), maxSteps: Int = 15, maxNoEffect: Int = 2,
                maxActionOptions: Int = 160, maxMenuItems: Int = 5, playbooks: [any Playbook] = Playbooks.standard,
                lessons: (any LessonStore)? = nil, traces: (any TraceSink)? = nil) {
        self.lessons = lessons
        self.traces = traces
        self.model = model
        self.screen = screen
        self.catalog = catalog
        self.gate = gate
        self.maxSteps = maxSteps
        self.maxNoEffect = maxNoEffect
        self.maxActionOptions = maxActionOptions
        self.maxMenuItems = maxMenuItems
        self.playbooks = playbooks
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
        let recorder = DecisionRecorder()
        let outcome = await execute(command, progress: &progress, trace: &trace, recorder: recorder, events: events)
        for decision in recorder.flush() { traces?.record(.decision(decision)) }
        return (outcome, trace, progress)
    }

    private func execute(_ command: String, progress: inout [String], trace: inout [RecipeStep], recorder: DecisionRecorder,
                         events: @Sendable (AgentEvent) -> Void) async -> AgentOutcome {
        let source = SourceTokens(command)
        guard !source.tokens.isEmpty else { return .uncertain("The request was empty.") }
        var noEffect = 0
        var tapped: [(app: String, summary: String)] = []   // taps that worked in this run, for lessons
        do {
            for _ in 0..<maxSteps {
                try Task.checkCancellation()
                let before = try await screen.snapshot()
                events(.observing(before.appName))

                let step = try await decide(source: source, screen: before, progress: progress, recorder: recorder)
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
                // A playbook that owns this task decides "done" from the screen; the model is asked only otherwise.
                let request = ParsedRequest(source.source, catalog: catalog)
                var verdict: String
                if let owner = playbooks.owner(of: request, screen: after, catalog: catalog) {
                    verdict = owner.next(request, screen: after, progress: progress + [summary], catalog: catalog) == .done ? "complete" : "not_yet"
                } else {
                    verdict = try await verify(source: source, before: before, after: after, summary: summary, progress: progress)
                }
                // The screen is evidence the model cannot overrule: a visible change is progress, an unchanged screen is not.
                if verdict != "complete" && verdict != "progress" && after != before {
                    verdict = "progress"
                } else if verdict == "progress" && after == before {
                    verdict = "no_effect"
                }
                let isElementStep = switch action { case .tap, .type, .submit: true; default: false }
                switch verdict {
                case "complete":
                    events(.verified("complete"))
                    recorder.settle("complete")
                    if !Recovery.isDismiss(summary) { trace.append(recorded) }
                    if isElementStep { tapped.append((before.bundleID, summary)) }
                    for t in tapped { lessons?.forgive(app: t.app, summary: t.summary) }   // they worked: forget old failures
                    return .completed(summary)
                case "progress":
                    events(.verified("progress"))
                    noEffect = 0
                    progress.append(summary)
                    recorder.settle("progress")
                    if action == .back, let deadEnd = tapped.popLast() {
                        recorder.markDeadEnd(deadEnd.summary)
                        // Going back after a tap: that tap was a dead end. Remember it, and keep the detour out of the recipe.
                        lessons?.record(app: deadEnd.app, summary: deadEnd.summary, .deadEnd)
                        while case .swipe = trace.last { trace.removeLast() }
                        if let last = trace.last, case .tap = last { trace.removeLast() }
                        continue
                    }
                    if isElementStep { tapped.append((before.bundleID, summary)) }
                    if !Recovery.isDismiss(summary) { trace.append(recorded) }   // pop-ups are temporary: not in recipes
                default:
                    events(.verified("no effect"))
                    recorder.settle("noEffect")
                    lessons?.record(app: before.bundleID, summary: summary, .noEffect)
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

    /// A playbook first: it may know the step (no model), narrow it to a few items, or see that the task is done.
    /// Otherwise code builds the general menu. Either way the model answers at most one small question.
    func decide(source: SourceTokens, screen: ScreenSnapshot, progress: [String], recorder: DecisionRecorder? = nil) async throws -> Step {
        let request = ParsedRequest(source.source, catalog: catalog)
        if let step = playbooks.lazy.compactMap({ $0.next(request, screen: screen, progress: progress, catalog: self.catalog) }).first {
            switch step {
            case .done: return .done
            case .act(let item):
                guard let action = item.action, let recorded = item.recorded else { return .done }
                // Code knew the step: when the general menu holds it, that is a teacher label for the small model.
                if let recorder, traces != nil {
                    let general = menu(for: source.source, screen: screen, progress: progress)
                    if let match = general.first(where: { $0.id == item.id || $0.summary == item.summary }) {
                        recorder.pending = trace(general, chosen: match.id, summary: item.summary, answer: nil,
                                                 source: "playbook", request: source, screen: screen, progress: progress)
                    }
                }
                return .act(action, item.summary, recorded)
            case .choose(let items):
                return try await pick(from: items, narrowed: true, source: source, screen: screen, progress: progress, recorder: recorder)
            }
        }
        // Recovery ladder: when the last step had no effect, or a playbook owns the task but has no step for this screen.
        let owned = playbooks.owner(of: request, screen: screen, catalog: catalog) != nil
        if owned || progress.last?.hasSuffix("(no visible effect)") == true {
            if let item = Recovery.next(request, screen: screen, progress: progress, catalog: catalog),
               let action = item.action, let recorded = item.recorded {
                return .act(action, item.summary, recorded)
            }
            if owned { return .abstain("I got stuck in \(screen.appName), and closing, scrolling and going back did not help.") }
        }
        return try await pick(from: menu(for: source.source, screen: screen, progress: progress), narrowed: false,
                              source: source, screen: screen, progress: progress, recorder: recorder)
    }

    /// One question: which of these items. `narrowed`: a playbook already kept only code-approved candidates.
    func pick(from menu: [MenuItem], narrowed: Bool, source: SourceTokens, screen: ScreenSnapshot, progress: [String],
              recorder: DecisionRecorder? = nil) async throws -> Step {
        let items = menu.ranked(by: lessons, app: screen.bundleID)   // failed taps move down or drop out
        guard !items.isEmpty else { return .abstain("Nothing on this screen fits the request.") }
        let question = ChoiceQuestion(key: "next", instructions: "Choose the one next step that moves the request forward on this screen.",
                                      options: items.map { ChoiceOption($0.id, $0.text) })
        let state = [
            "original_request": source.source,
            "verified_progress": progress.isEmpty ? "none" : progress.joined(separator: "\n"),
            "observed_scene": screen.scene,
        ]
        let answer = try await model.choose(state: state, questions: [question])["next"]
        let agreed = answer?.choice == nil ? answer.flatMap({ Self.agreedPick($0, items: items, narrowed: narrowed) }) : nil
        let id = answer?.choice ?? agreed
        if let recorder, traces != nil {
            recorder.pending = trace(items, chosen: id, summary: items.first { $0.id == id }?.summary, answer: answer,
                                     source: agreed != nil ? "agreed" : "model", request: source, screen: screen, progress: progress)
        }
        guard let id else { return .abstain("I wasn't sure what to do next.") }
        guard let item = items.first(where: { $0.id == id }) else { return .abstain("That option is not on the menu.") }
        guard let action = item.action, let recorded = item.recorded else { return .done }
        return .act(action, item.summary, recorded)
    }

    /// A decision trace in the same shape the choice model saw.
    func trace(_ items: [MenuItem], chosen: String?, summary: String?, answer: ChoiceAnswer?, source: String,
               request: SourceTokens, screen: ScreenSnapshot, progress: [String]) -> DecisionTrace {
        DecisionTrace(app: screen.bundleID, state: [
            "original_request": request.source,
            "verified_progress": progress.isEmpty ? "none" : progress.joined(separator: "\n"),
            "observed_scene": screen.scene,
        ], instructions: "Choose the one next step that moves the request forward on this screen.",
           options: items.map { DecisionTrace.Option(id: $0.id, text: $0.text) }, chosen: chosen, summary: summary,
           probabilities: answer?.probabilities ?? [:], source: source)
    }

    /// Small models over-pick `none_here`. When it wins by a small margin, take the model's best real item if code agrees:
    /// - general menu: the item must be the one code ranked first (margin under `closeCall`);
    /// - a playbook's narrowed list (all items code-approved): margin under `closeCall`, or under `strongAgreement`
    ///   when code also ranked that item first (two independent signals agree). Risky items still go through the gate.
    static func agreedPick(_ answer: ChoiceAnswer, items: [MenuItem], narrowed: Bool = false,
                           closeCall: Double = 0.1, strongAgreement: Double = 0.2) -> String? {
        guard let codeTop = items.first, let pNone = answer.probabilities[SystemOneClient.noneID] else { return nil }
        let real = answer.probabilities.filter { $0.key != SystemOneClient.noneID && $0.key != ActionMenu.doneID }
        guard let best = real.max(by: { $0.value < $1.value }) else { return nil }
        let lead = pNone - best.value
        if best.key == codeTop.id { return lead < (narrowed ? strongAgreement : closeCall) ? best.key : nil }
        return narrowed && lead < closeCall && items.contains(where: { $0.id == best.key }) ? best.key : nil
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
        // One yes/no question. Whether anything changed is code's call (the screen comparison in `execute`).
        let question = ChoiceQuestion(key: "outcome", instructions: "Is the whole request now done on this screen?", options: [
            ChoiceOption("complete", "Yes. The screen shows the whole request is done."),
            ChoiceOption("not_yet", "No. Some of the request is still not done."),
        ])
        return try await model.choose(state: state, questions: [question])["outcome"]?.choice ?? "not_yet"
    }
}

/// Collects one run's decisions; each is labelled when its step's verdict is known.
final class DecisionRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: DecisionTrace?
    private var finished: [DecisionTrace] = []

    var pending: DecisionTrace? {
        get { lock.withLock { waiting } }
        set { lock.withLock { if let old = waiting { finished.append(old) }; waiting = newValue } }
    }

    func settle(_ outcome: String) {
        lock.withLock {
            guard var decision = waiting else { return }
            decision.outcome = outcome
            finished.append(decision)
            waiting = nil
        }
    }

    /// A later "go back" showed this tap was a dead end.
    func markDeadEnd(_ summary: String) {
        lock.withLock {
            if let i = finished.lastIndex(where: { $0.summary == summary }) { finished[i].outcome = "deadEnd" }
        }
    }

    func flush() -> [DecisionTrace] {
        lock.withLock {
            if let last = waiting { finished.append(last); waiting = nil }
            defer { finished = [] }
            return finished
        }
    }
}
