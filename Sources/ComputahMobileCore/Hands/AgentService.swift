import Foundation

/// Which decision model Hands uses.
public struct ModelSettings: Sendable, Equatable, Codable {
    public enum Primary: String, Sendable, Codable { case jev, kev, local }
    public var primary: Primary
    public var jevKey: String?
    public var kevURL: URL?
    /// Fall back to the on-device model when the primary cannot answer.
    public var localFallback: Bool

    public init(primary: Primary = .jev, jevKey: String? = nil, kevURL: URL? = nil, localFallback: Bool = true) {
        self.primary = primary
        self.jevKey = jevKey
        self.kevURL = kevURL
        self.localFallback = localFallback
    }
}

public struct AgentStatus: Sendable, Equatable, Codable {
    public var command: String?
    public var running: Bool
    public var events: [AgentEvent]
    public var outcome: AgentOutcome?
    public var pendingConfirmation: String?
    public var settings: ModelSettings.Primary

    public init(command: String? = nil, running: Bool = false, events: [AgentEvent] = [], outcome: AgentOutcome? = nil,
                pendingConfirmation: String? = nil, settings: ModelSettings.Primary = .jev) {
        self.command = command
        self.running = running
        self.events = events
        self.outcome = outcome
        self.pendingConfirmation = pendingConfirmation
        self.settings = settings
    }
}

/// Owns the running task inside Hands. A new command cancels the old one; no input is sent after cancellation.
public actor AgentService {
    public typealias LoopFactory = @Sendable (ModelSettings, any ConfirmationGate) throws -> any AgentRunner

    private let makeLoop: LoopFactory
    private let speak: @Sendable (String) -> Void
    private let confirmationTimeout: Duration
    private var settings: ModelSettings
    private var status = AgentStatus()
    private var task: Task<Void, Never>?
    private var generation = 0
    private var pending: CheckedContinuation<Bool, Never>?
    private var pendingGeneration = 0
    private let log = EventLog()

    public init(settings: ModelSettings, confirmationTimeout: Duration = .seconds(45),
                speak: @escaping @Sendable (String) -> Void = { _ in }, makeLoop: @escaping LoopFactory) {
        self.settings = settings
        self.status.settings = settings.primary
        self.confirmationTimeout = confirmationTimeout
        self.speak = speak
        self.makeLoop = makeLoop
    }

    public func configure(_ new: ModelSettings) {
        settings = new
        status.settings = new.primary
    }

    public func current() -> AgentStatus {
        var snapshot = status
        snapshot.events = log.events
        return snapshot
    }

    public func run(_ command: String) throws {
        cancel()
        generation += 1
        let mine = generation
        let loop = try makeLoop(settings, Gate(service: self, generation: mine))
        status = AgentStatus(command: command, running: true, settings: settings.primary)
        log.reset(generation: mine)
        let log = self.log
        task = Task { [weak self] in
            let outcome = await loop.run(command) { event in log.append(event, generation: mine) }
            await self?.finish(outcome, generation: mine)
        }
    }

    public func cancel() {
        task?.cancel()
        resolve(false)
    }

    /// Answers the pending confirmation. Returns whether one was pending.
    @discardableResult
    public func answer(_ approve: Bool) -> Bool {
        guard pending != nil else { return false }
        resolve(approve)
        return true
    }

    /// Waits for the task to finish (tests and the runner's keep-alive).
    public func wait() async { await task?.value }


    private func finish(_ outcome: AgentOutcome, generation mine: Int) {
        guard mine == generation else { return }
        status.running = false
        status.outcome = outcome
        status.pendingConfirmation = nil
        speak(outcome.spoken)
    }

    fileprivate func ask(_ summary: String, generation mine: Int) async -> Bool {
        guard mine == generation, !Task.isCancelled else { return false }
        resolve(false)
        status.pendingConfirmation = summary
        speak("Should I \(summary)? Say, Hey Siri, Computah yes.")
        let timeout = confirmationTimeout
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            await self?.expire(generation: mine)
        }
        let approved = await withCheckedContinuation { continuation in
            pending = continuation
            pendingGeneration = mine
        }
        timer.cancel()
        if status.pendingConfirmation == summary { status.pendingConfirmation = nil }
        return approved && mine == generation && !Task.isCancelled
    }

    private func expire(generation mine: Int) {
        if pendingGeneration == mine { resolve(false) }
    }

    private func resolve(_ value: Bool) {
        pending?.resume(returning: value)
        pending = nil
    }

    private struct Gate: ConfirmationGate {
        let service: AgentService
        let generation: Int
        func confirm(_ summary: String) async -> Bool { await service.ask(summary, generation: generation) }
    }
}

/// Events appended synchronously from the loop, in order. Only the current generation's events are kept.
final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = 0
    private var stored: [AgentEvent] = []

    var events: [AgentEvent] { lock.withLock { stored } }

    func reset(generation: Int) {
        lock.withLock { self.generation = generation; stored = [] }
    }

    func append(_ event: AgentEvent, generation: Int) {
        if case .finished = event { return }
        lock.withLock {
            guard generation == self.generation else { return }
            stored.append(event)
            if stored.count > 200 { stored.removeFirst(stored.count - 200) }
        }
    }
}
