import Foundation

/// One small-model decision (or a code decision used as a teacher), with what happened after it.
/// Local only: it holds the request and screen text, so it is never uploaded.
public struct DecisionTrace: Sendable, Equatable, Codable {
    public struct Option: Sendable, Equatable, Codable {
        public let id: String
        public let text: String
    }

    public var id = UUID()
    public var date = Date()
    public let app: String
    /// The state sent to the choice model (request, progress, scene).
    public let state: [String: String]
    public let instructions: String
    /// Options in the order sent (`none_here` is added by the model layer, not stored).
    public let options: [Option]
    /// The item taken, nil when the model abstained.
    public let chosen: String?
    public let summary: String?
    public let probabilities: [String: Double]
    /// "model": the model picked; "agreed": a close none_here yielded to code; "playbook": code decided (a teacher label).
    public let source: String
    /// "progress", "complete", "noEffect", "deadEnd", or "unknown" (abstained, stopped, cancelled).
    public var outcome: String = "unknown"
}

/// One planner run: the goal, each plan, and how each step went.
public struct PlanTrace: Sendable, Equatable, Codable {
    public struct StepResult: Sendable, Equatable, Codable {
        public let step: String
        public let outcome: String
        public let reason: String?
    }

    public var id = UUID()
    public var date = Date()
    public let goal: String
    public let planner: String
    public var plans: [[String]] = []
    public var steps: [StepResult] = []
    public var outcome = "unknown"
    public var seconds = 0.0
}

public enum TraceLine: Sendable, Equatable, Codable {
    case decision(DecisionTrace)
    case plan(PlanTrace)
}

public protocol TraceSink: Sendable {
    func record(_ line: TraceLine)
}

public final class MemoryTraceLog: TraceSink, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [TraceLine] = []
    public init() {}
    public var lines: [TraceLine] { lock.withLock { stored } }
    public func record(_ line: TraceLine) { lock.withLock { stored.append(line) } }
}

/// Appends one JSON line per trace; keeps the newest `limit` lines. Export with scripts/export-traces.py.
public final class TraceLog: TraceSink, @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    private let limit: Int
    private var writes = 0

    public init(url: URL, limit: Int = 50_000) {
        self.url = url
        self.limit = limit
    }

    public func record(_ line: TraceLine) {
        lock.withLock {
            guard let data = try? Self.encoder.encode(line) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            handle.seekToEndOfFile()
            handle.write(data + Data("\n".utf8))
            try? handle.close()
            writes += 1
            if writes % 500 == 0 { trim() }
        }
    }

    public func read() -> [TraceLine] {
        lock.withLock {
            ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n")
                .compactMap { try? Self.decoder.decode(TraceLine.self, from: Data($0.utf8)) }
        }
    }

    private func trim() {
        let lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n")
        guard lines.count > limit else { return }
        try? (lines.suffix(limit).joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = .sortedKeys; return e }()
    static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()
}
