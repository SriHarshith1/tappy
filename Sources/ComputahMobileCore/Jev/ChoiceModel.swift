import Foundation

/// One allowed answer for a choice question.
public struct ChoiceOption: Sendable, Equatable {
    public let id: String
    public let description: String
    public init(_ id: String, _ description: String) {
        self.id = id
        self.description = description
    }
}

/// A named choice question. `none_here` is always added by the model layer.
public struct ChoiceQuestion: Sendable, Equatable {
    public let key: String
    public let instructions: String
    public let options: [ChoiceOption]
    public var noneDescription: String
    public init(key: String, instructions: String, options: [ChoiceOption],
                noneDescription: String = "No offered answer applies, or the evidence is insufficient.") {
        self.key = key
        self.instructions = instructions
        self.options = options
        self.noneDescription = noneDescription
    }
}

public struct ChoiceAnswer: Sendable, Equatable {
    /// The selected option ID, or `nil` when the model chose `none_here`.
    public let choice: String?
    public let confidence: Double
    /// Probability per option ID (`none_here` included) when the model reports them.
    public let probabilities: [String: Double]
    public init(choice: String?, confidence: Double, probabilities: [String: Double] = [:]) {
        self.choice = choice
        self.confidence = confidence
        self.probabilities = probabilities
    }

    /// How clearly the answer won: top probability minus the runner-up, or `confidence` when no probabilities came back.
    /// Small models report low absolute numbers, so a relative lead is the fair test of "sure".
    public var margin: Double {
        let sorted = probabilities.values.sorted(by: >)
        guard sorted.count >= 2 else { return confidence }
        return sorted[0] - sorted[1]
    }
}

public enum ChoiceModelError: Error, Equatable, LocalizedError {
    case invalid(String)
    case service(Int)
    case unavailable(String)
    case contextLimit

    public var errorDescription: String? {
        switch self {
        case .invalid(let detail): detail
        case .service(let code): "Model service returned HTTP \(code)."
        case .unavailable(let detail): detail
        case .contextLimit: "Request still exceeds the model's context limit after splitting."
        }
    }
}

/// Anything that answers named choice questions over shared state: Jev remotely, Apple Foundation Models locally.
public protocol ChoiceModel: Sendable {
    var name: String { get }
    /// Independent questions share `state`; no question sees another's answer.
    func choose(state: [String: String], questions: [ChoiceQuestion]) async throws -> [String: ChoiceAnswer]
}

/// Uses `primary`, and `fallback` only when the primary fails to answer (network, quota, outage).
/// A `none_here` answer is a real answer and does not trigger the fallback.
public struct FallbackChoiceModel: ChoiceModel {
    public let primary: any ChoiceModel
    public let fallback: any ChoiceModel
    public var name: String { "\(primary.name)→\(fallback.name)" }
    public init(primary: any ChoiceModel, fallback: any ChoiceModel) {
        self.primary = primary
        self.fallback = fallback
    }

    public func choose(state: [String: String], questions: [ChoiceQuestion]) async throws -> [String: ChoiceAnswer] {
        do {
            return try await primary.choose(state: state, questions: questions)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return try await fallback.choose(state: state, questions: questions)
        }
    }
}
