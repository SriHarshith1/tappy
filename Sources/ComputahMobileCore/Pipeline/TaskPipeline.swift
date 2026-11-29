import Foundation

/// classify → (review plan) → recipe cache → replay or Kev loop (max attempts) → evals → save recipe → telemetry.
/// See docs/specs/2026-11-29-task-pipeline-design.md.
public struct TaskPipeline: AgentRunner {
    public static let capabilityMessage = "That is not in my current capabilities yet."

    public let loop: AgentLoop
    public let classifier: TaskClassifier
    public let store: (any RecipeStore)?
    public let telemetry: any TelemetrySink
    public let installID: String
    public var maxAttempts: Int
    /// Asks the user for a missing detail (one question per request).
    public let asker: any Asker

    public init(loop: AgentLoop, classifier: TaskClassifier? = nil, store: (any RecipeStore)? = nil,
                telemetry: any TelemetrySink = NoTelemetry(), installID: String = "", maxAttempts: Int = 3,
                asker: any Asker = NoAsker()) {
        self.loop = loop
        self.asker = asker
        self.classifier = classifier ?? TaskClassifier(model: loop.model)
        self.store = store
        self.telemetry = telemetry
        self.installID = installID
        self.maxAttempts = maxAttempts
    }

    public func run(_ command: String, events: @escaping @Sendable (AgentEvent) -> Void = { _ in }) async -> AgentOutcome {
        let started = Date()
        let confirmations = Counter()
        let counted: @Sendable (AgentEvent) -> Void = { event in
            if case .awaitingConfirmation = event { confirmations.add() }
            events(event)
        }
        var run = Run()
        var outcome = await execute(command, run: &run, events: counted)
        if case .completed(let summary) = outcome, !run.guesses.isEmpty {
            outcome = .completed("\(summary) (nobody answered, so I used \(run.guesses.joined(separator: " and ")))")
        }
        events(.finished(outcome))
        telemetry.record(TelemetryRecord(installID: installID, taskClass: run.taskClass, path: run.pathText, attempts: run.attempts,
                                         outcome: outcome, seconds: Date().timeIntervalSince(started), model: loop.model.name,
                                         confirmations: confirmations.value, steps: run.steps))
        return outcome
    }

    struct Run {
        var taskClass = TaskClass.oneOff
        var paths: [String] = []
        var attempts = 0
        var steps: [RecipeStep] = []
        /// One clarifying question per request, across all parts.
        var asked = false
        /// Answers Tappy guessed because nobody answered.
        var guesses: [String] = []
        /// "kev", "cache", "cache+kev"; parts of a multi-part request are joined with " > ".
        var pathText: String { paths.isEmpty ? "kev" : paths.joined(separator: " > ") }
    }

    /// One part of the request per run of `executePart`, in order. A part that does not finish stops the rest, and the
    /// outcome says what was done and where it stopped, so a multi-part request never reports a false "Done".
    private func execute(_ command: String, run: inout Run, events: @escaping @Sendable (AgentEvent) -> Void) async -> AgentOutcome {
        let parts = Subgoals.carryApp(Subgoals.split(command), catalog: loop.catalog)
        guard parts.count > 1 else { return await executePart(command, run: &run, events: events) }
        var finished: [String] = []
        for (index, part) in parts.enumerated() {
            events(.subgoal("\(index + 1)/\(parts.count): \(part)"))
            let outcome = await executePart(part, run: &run, events: events)
            switch outcome {
            case .completed:
                finished.append(part)
            case .uncertain(let reason):
                let done = finished.isEmpty ? "" : "I did “\(finished.joined(separator: "” and “"))”, but "
                return .uncertain("\(done)I stopped at “\(part)”. \(reason)")
            case .declined, .cancelled, .failed:
                return outcome
            }
        }
        return .completed("all \(parts.count) parts: “\(parts.joined(separator: "”, then “"))”")
    }

    private func executePart(_ request: String, run: inout Run, events: @escaping @Sendable (AgentEvent) -> Void) async -> AgentOutcome {
        // A missing detail: ask once per request; with no answer use the safe guess, or stop when there is none.
        var command = request
        let screen = Clarifier.mightAsk(command, catalog: loop.catalog) ? (try? await loop.screen.snapshot()) ?? .home : nil
        if let screen, let need = Clarifier.check(command, screen: screen, catalog: loop.catalog) {
            if !run.asked {
                run.asked = true
                events(.asking(need.question))
                if let answer = await asker.ask(need.question, choices: need.choices),
                   !answer.trimmingCharacters(in: .whitespaces).isEmpty {
                    command = need.fill(need.normalize(answer))
                } else if let guess = need.fallback {
                    command = need.fill(guess)
                    run.guesses.append(guess)
                    events(.verified("no answer, so I used \(guess)"))
                } else {
                    return Task.isCancelled ? .cancelled : .uncertain("\(need.question) Nobody answered, so I stopped.")
                }
            } else if let guess = need.fallback {
                command = need.fill(guess)
                run.guesses.append(guess)
            } else {
                return .uncertain("I need one more detail (\(need.question.lowercased())), and I ask only once per request.")
            }
        }
        var part = Run()
        defer {
            run.taskClass = max(run.taskClass, part.taskClass)
            run.paths.append(part.pathText)
            run.attempts += part.attempts
            run.steps += part.steps
        }
        return await executeOne(command, run: &part, events: events)
    }

    private func executeOne(_ command: String, run: inout Run, events: @escaping @Sendable (AgentEvent) -> Void) async -> AgentOutcome {
        let taskClass = await classifier.classify(command)
        run.taskClass = taskClass
        events(.classified(taskClass.rawValue))
        if Task.isCancelled { return .cancelled }

        let cached = taskClass == .oneOff ? nil : store?.lookup(command)

        // Needs review: the user approves the plan before anything is touched.
        if taskClass == .needsReview {
            let plan = cached.map { "follow this plan: \($0.recipe.plan(slots: $0.slots, catalog: loop.catalog))" }
                ?? "start on “\(command)”. I will ask again before I pay, book or send"
            events(.awaitingConfirmation(plan))
            guard await loop.gate.confirm(plan) else { return Task.isCancelled ? .cancelled : .declined("start that task") }
        }

        var progress: [String] = []

        // Cache hit: replay with no model call, then one eval.
        if let cached {
            run.paths = ["cache"]
            events(.replaying(cached.recipe.template))
            switch await RecipeReplayer(screen: loop.screen, gate: loop.gate, catalog: loop.catalog).replay(cached, events: events) {
            case .finished(let done, let summaries):
                run.steps = done
                progress = summaries
                let screen = (try? await loop.screen.snapshot()) ?? .home
                // A playbook that owns the task decides from the screen; the model evaluates only the rest.
                let request = ParsedRequest(command, catalog: loop.catalog)
                let finished = if let owner = loop.playbooks.owner(of: request, screen: screen, catalog: loop.catalog) {
                    owner.next(request, screen: screen, progress: summaries, catalog: loop.catalog) == .done
                } else {
                    await TaskEvaluator(model: loop.model).isDone(command, screen: screen, progress: summaries)
                }
                if finished {
                    events(.verified("complete"))
                    store?.save(Recipe.make(command: command, steps: done, taskClass: taskClass))
                    return .completed(summaries.last ?? "Nothing needed to change")
                }
                events(.fellBack("the replay did not finish the task"))
            case .diverged(let done, let summaries, let reason):
                run.steps = done
                progress = summaries
                events(.fellBack(reason))
            case .declined(let summary):
                return .declined(summary)
            case .cancelled:
                return .cancelled
            case .failed(let detail):
                return .failed(detail)
            }
            run.paths = ["cache+kev"]
        }

        // Kev loop, at most `maxAttempts`, each continuing from the current screen and the steps that worked.
        for attempt in 1...max(1, maxAttempts) {
            if attempt > 1 { events(.retrying(attempt)) }
            run.attempts = attempt
            let (outcome, trace, after) = await loop.runTraced(command, progress: progress, events: events)
            run.steps += trace
            progress = after
            switch outcome {
            case .completed:
                if taskClass != .oneOff, !run.steps.isEmpty {
                    store?.save(Recipe.make(command: command, steps: run.steps, taskClass: taskClass))
                }
                return outcome
            case .uncertain(let reason):
                if Task.isCancelled { return .cancelled }
                events(.verified("unsure: \(reason)"))
                continue
            case .declined, .cancelled, .failed:
                return outcome
            }
        }
        return .uncertain(Self.capabilityMessage)
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}
