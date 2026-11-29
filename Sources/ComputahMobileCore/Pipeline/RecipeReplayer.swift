import Foundation

/// Replays a recipe on the current screen with no model call. Risky steps still go through the gate.
public struct RecipeReplayer: Sendable {
    public enum Result: Sendable, Equatable {
        /// Every step ran. `done` holds the literal steps, `progress` their summaries.
        case finished(done: [RecipeStep], progress: [String])
        /// The screen no longer fits the recipe; the Kev loop continues from here.
        case diverged(done: [RecipeStep], progress: [String], reason: String)
        case declined(String)
        case cancelled
        case failed(String)
    }

    public let screen: any ScreenDriver
    public let gate: any ConfirmationGate
    public let catalog: Catalog

    public init(screen: any ScreenDriver, gate: any ConfirmationGate, catalog: Catalog = .standard) {
        self.screen = screen
        self.gate = gate
        self.catalog = catalog
    }

    public func replay(_ match: RecipeMatch, events: @Sendable (AgentEvent) -> Void = { _ in }) async -> Result {
        var done: [RecipeStep] = [], progress: [String] = []
        do {
            for step in match.recipe.steps {
                try Task.checkCancellation()
                let before = try await screen.snapshot()
                events(.observing(before.appName))
                guard let (action, summary, literal) = resolve(step, on: before, slots: match.slots) else {
                    return .diverged(done: done, progress: progress, reason: "the screen changed before I could \(describe(step))")
                }
                events(.decided(summary))
                if SafetyPolicy.needsConfirmation(action, on: before) {
                    events(.awaitingConfirmation(summary))
                    guard await gate.confirm(summary) else { return Task.isCancelled ? .cancelled : .declined(summary) }
                }
                try Task.checkCancellation()
                let receipt = try await screen.perform(action)
                guard receipt.dispatched else {
                    return .diverged(done: done, progress: progress, reason: "could not \(summary): \(receipt.detail)")
                }
                events(.acted(summary))
                done.append(literal)
                progress.append(summary)
            }
            return .finished(done: done, progress: progress)
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private func describe(_ step: RecipeStep) -> String {
        switch step {
        case .tap(let m), .submit(let m), .type(let m, _): "use “\(m.label)”"
        default: "continue"
        }
    }

    /// The concrete action for a step on this screen, or nil when the step no longer fits.
    func resolve(_ step: RecipeStep, on screen: ScreenSnapshot, slots: [String: String]) -> (ScreenAction, String, RecipeStep)? {
        func element(_ m: ElementMatch) -> ScreenElement? { m.find(in: screen) }
        switch step {
        case .openApp(let id):
            let name = catalog.apps.first { $0.bundleID == id }?.name ?? id
            return (.openApp(bundleID: id), "open \(name)", step)
        case .openLink(let id, let value):
            guard let link = catalog.links.first(where: { $0.id == id }) else { return nil }
            let text = value?.resolve(slots)
            if value != nil && text == nil { return nil }
            guard let url = link.url(value: text) else { return nil }
            return (.openURL(url), "open \(id)" + (text.map { " for “\($0)”" } ?? ""), .openLink(id: id, value: text.map(RecipeText.literal)))
        case .tap(let m):
            guard let e = element(m) else { return nil }
            return (.tap(elementID: e.id), "tap “\(m.label)”", step)
        case .type(let m, let value):
            guard let e = element(m), e.acceptsText, let text = value.resolve(slots) else { return nil }
            return (.type(elementID: e.id, text: text), "type “\(text)” into “\(m.label)”", .type(m, .literal(text)))
        case .submit(let m):
            guard let e = element(m) else { return nil }
            return (.submit(elementID: e.id), "press Return in “\(m.label)”", step)
        case .swipe(let d):
            return (.swipe(d), d == .up ? "scroll down" : "scroll", step)
        case .back:
            return (.back, "go back", step)
        case .home:
            return (.home, "go to the Home Screen", step)
        }
    }
}

/// The final "task done?" check after a replay. The Kev loop has its own per-step verify.
public struct TaskEvaluator: Sendable {
    public let model: any ChoiceModel
    public init(model: any ChoiceModel) { self.model = model }

    public func isDone(_ command: String, screen: ScreenSnapshot, progress: [String]) async -> Bool {
        let question = ChoiceQuestion(key: "done", instructions: "Decide whether the current screen shows the whole request done.", options: [
            ChoiceOption("done", "The whole request is visibly satisfied on this screen."),
            ChoiceOption("not_done", "Some part of the request is not visibly done yet."),
        ])
        let state = [
            "original_request": command,
            "verified_progress": progress.isEmpty ? "none" : progress.joined(separator: "\n"),
            "observed_scene": screen.scene,
        ]
        return (try? await model.choose(state: state, questions: [question]))?["done"]?.choice == "done"
    }
}
