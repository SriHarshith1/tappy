import Foundation

/// The shape of one step, with no user data: no labels, no typed text, no values.
public struct TelemetryStep: Sendable, Equatable, Codable {
    /// `openApp`, `openLink`, `tap`, `type`, `submit`, `swipe`, `back`, `home`.
    public let action: String
    /// Element role for element steps.
    public let role: String?
    /// App bundle ID or link ID for open steps. These name apps, not people.
    public let target: String?

    public init(_ step: RecipeStep) {
        switch step {
        case .openApp(let id): (action, role, target) = ("openApp", nil, id)
        case .openLink(let id, _): (action, role, target) = ("openLink", nil, id)
        case .tap(let m): (action, role, target) = ("tap", m.role.rawValue, nil)
        case .type(let m, _): (action, role, target) = ("type", m.role.rawValue, nil)
        case .submit(let m): (action, role, target) = ("submit", m.role.rawValue, nil)
        case .swipe(let d): (action, role, target) = ("swipe", nil, d.rawValue)
        case .back: (action, role, target) = ("back", nil, nil)
        case .home: (action, role, target) = ("home", nil, nil)
        }
    }
}

/// One run, anonymous. Never holds the request, typed text, slot values, element labels or screen text.
public struct TelemetryRecord: Sendable, Equatable, Codable {
    public let id: UUID
    /// Random per install, made on first run. Not linked to the Apple ID or the device.
    public let installID: String
    public let date: Date
    public let taskClass: TaskClass
    /// `cache`, `kev` or `cache+kev`.
    public let path: String
    public let attempts: Int
    /// `completed`, `uncertain`, `declined`, `cancelled`, `failed`.
    public let outcome: String
    public let seconds: Double
    public let model: String
    public let confirmations: Int
    public let steps: [TelemetryStep]

    public init(id: UUID = UUID(), installID: String, date: Date = Date(), taskClass: TaskClass, path: String, attempts: Int,
                outcome: AgentOutcome, seconds: Double, model: String, confirmations: Int, steps: [RecipeStep]) {
        self.id = id
        self.installID = installID
        self.date = date
        self.taskClass = taskClass
        self.path = path
        self.attempts = attempts
        self.outcome = Self.kind(outcome)
        self.seconds = (seconds * 10).rounded() / 10
        self.model = model
        self.confirmations = confirmations
        self.steps = steps.map(TelemetryStep.init)
    }

    static func kind(_ outcome: AgentOutcome) -> String {
        switch outcome {
        case .completed: "completed"
        case .uncertain: "uncertain"
        case .declined: "declined"
        case .cancelled: "cancelled"
        case .failed: "failed"
        }
    }

    /// Runs the agent could not finish: these become new eval cases.
    public var isFailure: Bool { outcome == "uncertain" || outcome == "failed" }
}

public protocol TelemetrySink: Sendable {
    func record(_ record: TelemetryRecord)
}

public struct NoTelemetry: TelemetrySink {
    public init() {}
    public func record(_ record: TelemetryRecord) {}
}

/// Local queue: one JSON line per run. The uploader drains it.
public final class TelemetryQueue: TelemetrySink, @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    private let limit: Int

    public init(url: URL, limit: Int = 2_000) {
        self.url = url
        self.limit = limit
    }

    public func record(_ record: TelemetryRecord) {
        lock.withLock {
            var lines = readLines()
            guard let data = try? Self.encoder.encode(record), let line = String(data: data, encoding: .utf8) else { return }
            lines.append(line)
            if lines.count > limit { lines.removeFirst(lines.count - limit) }
            write(lines)
        }
    }

    public func pending() -> [TelemetryRecord] {
        lock.withLock { readLines().compactMap { try? Self.decoder.decode(TelemetryRecord.self, from: Data($0.utf8)) } }
    }

    public func remove(_ ids: Set<UUID>) {
        lock.withLock {
            write(readLines().filter { line in
                guard let r = try? Self.decoder.decode(TelemetryRecord.self, from: Data(line.utf8)) else { return false }
                return !ids.contains(r.id)
            })
        }
    }

    private func readLines() -> [String] {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private func write(_ lines: [String]) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? (lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")).write(to: url, atomically: true, encoding: .utf8)
    }

    static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = .sortedKeys; return e }()
    static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()
}

/// Sends queued records to the collection endpoint (any HTTPS endpoint that takes a JSON array). Off until opted in.
public struct TelemetryUploader: Sendable {
    public let queue: TelemetryQueue
    public let endpoint: URL
    public let apiKey: String?
    public let transport: any HTTPTransport
    public var batchSize: Int

    public init(queue: TelemetryQueue, endpoint: URL, apiKey: String? = nil, transport: any HTTPTransport = URLSession.shared,
                batchSize: Int = 200) {
        self.queue = queue
        self.endpoint = endpoint
        self.apiKey = apiKey
        self.transport = transport
        self.batchSize = batchSize
    }

    /// Sends one batch and removes it from the queue when the server accepts it. Returns how many were sent.
    @discardableResult
    public func flush() async throws -> Int {
        let batch = Array(queue.pending().prefix(batchSize))
        guard !batch.isEmpty else { return 0 }
        guard endpoint.scheme == "https" || endpoint.host == "127.0.0.1" || endpoint.host == "localhost" else {
            throw ChoiceModelError.invalid("Telemetry endpoint must use HTTPS.")
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try TelemetryQueue.encoder.encode(batch)
        let (_, response) = try await transport.send(request)
        guard (200..<300).contains(response.statusCode) else { throw ChoiceModelError.service(response.statusCode) }
        queue.remove(Set(batch.map(\.id)))
        return batch.count
    }
}

public enum InstallID {
    /// Reads the random install ID, or makes and saves one.
    public static func load(at url: URL) -> String {
        if let id = try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
            return id
        }
        let id = UUID().uuidString
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? id.write(to: url, atomically: true, encoding: .utf8)
        return id
    }
}
