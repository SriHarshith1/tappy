import Foundation
import FoundationModels
import ComputahMobileCore

/// `ChoiceModel` over Apple's on-device Foundation Model. Offline and private; slower and less precise than Jev,
/// so it is the fallback. Output is constrained to the offered IDs by a dynamic enum schema.
public struct LocalChoiceModel: ChoiceModel {
    public var name: String { "apple-on-device" }
    /// The on-device context is small; state is trimmed to fit.
    public var stateBudget = 6_000

    public init() {}

    public static var isAvailable: Bool { SystemLanguageModel.default.isAvailable }

    public func choose(state: [String: String], questions: [ChoiceQuestion]) async throws -> [String: ChoiceAnswer] {
        guard Self.isAvailable else { throw ChoiceModelError.unavailable("Apple Intelligence is not available on this device.") }
        let context = state.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
        var result: [String: ChoiceAnswer] = [:]
        // One session per question keeps questions independent, as with Jev.
        for question in questions {
            let ids = question.options.map(\.id) + [SystemOneClient.noneID]
            let schema = try GenerationSchema(root: DynamicGenerationSchema(name: "Answer", description: "One offered answer ID.", anyOf: ids),
                                              dependencies: [])
            let session = LanguageModelSession(instructions: """
                You control a phone for the user. Read the state and answer the question by returning exactly one \
                offered answer ID. Return none_here when the evidence is insufficient or no answer applies.
                """)
            let options = question.options.map { "\($0.id): \($0.description)" }.joined(separator: "\n")
            let prompt = """
                STATE
                \(context.prefix(stateBudget))

                QUESTION
                \(question.instructions)

                ANSWERS
                \(options)
                none_here: \(question.noneDescription)
                """
            let response = try await session.respond(to: prompt, schema: schema, options: GenerationOptions(temperature: 0))
            let choice = try response.content.value(String.self)
            guard ids.contains(choice) else { throw ChoiceModelError.invalid("Local model answered with an unoffered ID.") }
            result[question.key] = ChoiceAnswer(choice: choice == SystemOneClient.noneID ? nil : choice, confidence: 0.5)
        }
        return result
    }
}
