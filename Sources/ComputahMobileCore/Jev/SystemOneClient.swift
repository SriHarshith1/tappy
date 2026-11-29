import Foundation

/// Sends HTTP requests. `URLSession` conforms; tests supply a fake.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

extension URLSession: HTTPTransport {
    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ChoiceModelError.invalid("Non-HTTP response.") }
        return (data, http)
    }
}

/// Client for the System One API (`POST /v1/systemone`), served by TypeSafe Jev and by Kev (jaredpalmer/kev).
/// Wire format matches upstream Computah's `docs/JEV_REQUESTS.md`.
public struct SystemOneClient: ChoiceModel {
    /// Hosted TypeSafe Jev.
    public static func jev(apiKey: String, transport: any HTTPTransport = URLSession.shared) -> SystemOneClient {
        SystemOneClient(apiKey: apiKey, transport: transport)
    }

    /// A Kev server (`python -m kev.serve`), e.g. on your Mac over Wi-Fi or a Modal endpoint.
    /// Kev's validated context is 8,192 tokens, so lists are split smaller than for Jev.
    public static func kev(baseURL: URL, apiKey: String = "local", transport: any HTTPTransport = URLSession.shared) -> SystemOneClient {
        SystemOneClient(apiKey: apiKey, model: "kev-latest", endpoint: baseURL.appending(path: "v1/systemone"),
                        optionBudget: 32, transport: transport)
    }

    public static let noneID = "none_here"

    public let apiKey: String
    public var model: String
    public var endpoint: URL
    /// Options per question per request, excluding `none_here`. Larger lists are split, then finalists compared.
    public var optionBudget: Int
    public let transport: any HTTPTransport
    public var name: String { model }

    public init(apiKey: String, model: String = "jev-1.13.0",
                endpoint: URL = URL(string: "https://api.typesafe.ai/v1/systemone")!,
                optionBudget: Int = 64, transport: any HTTPTransport = URLSession.shared) {
        self.apiKey = apiKey
        self.model = model
        self.endpoint = endpoint
        self.optionBudget = optionBudget
        self.transport = transport
    }

    public func choose(state: [String: String], questions: [ChoiceQuestion]) async throws -> [String: ChoiceAnswer] {
        guard Set(questions.map(\.key)).count == questions.count else { throw ChoiceModelError.invalid("Duplicate question keys.") }
        for question in questions {
            guard !question.options.isEmpty, Set(question.options.map(\.id)).count == question.options.count,
                  !question.options.contains(where: { $0.id == Self.noneID }) else {
                throw ChoiceModelError.invalid("Invalid options for question \(question.key).")
            }
        }
        guard optionBudget >= 2 else { throw ChoiceModelError.invalid("Option budget must be at least 2.") }

        // Split oversized questions into parts; ask all parts in one request.
        var wire: [ChoiceQuestion] = []
        var parts: [String: [String]] = [:]
        for question in questions {
            if question.options.count <= optionBudget {
                wire.append(question)
                continue
            }
            for (index, start) in stride(from: 0, to: question.options.count, by: optionBudget).enumerated() {
                let key = "\(question.key)_part\(index)"
                parts[question.key, default: []].append(key)
                wire.append(ChoiceQuestion(key: key, instructions: question.instructions,
                    options: Array(question.options[start..<min(start + optionBudget, question.options.count)]),
                    noneDescription: question.noneDescription + " This question shows one subset of the options; the answer may be in another subset."))
            }
        }
        let first = try await send(state: state, questions: wire)
        guard !parts.isEmpty else { return first }

        var result: [String: ChoiceAnswer] = [:]
        var finals: [ChoiceQuestion] = []
        for question in questions {
            guard let keys = parts[question.key] else {
                result[question.key] = first[question.key]
                continue
            }
            let winners = Set(keys.compactMap { first[$0]?.choice })
            if winners.isEmpty {
                // Unanimous abstention stays an abstention; a second round must not manufacture an action.
                result[question.key] = ChoiceAnswer(choice: nil, confidence: keys.compactMap { first[$0]?.confidence }.min() ?? 0)
            } else if winners.count == 1, let only = winners.first {
                result[question.key] = keys.compactMap { first[$0] }.first { $0.choice == only }
            } else {
                finals.append(ChoiceQuestion(key: question.key, instructions: question.instructions,
                    options: question.options.filter { winners.contains($0.id) }, noneDescription: question.noneDescription))
            }
        }
        if !finals.isEmpty {
            try await send(state: state, questions: finals).forEach { result[$0.key] = $0.value }
        }
        return result
    }

    // MARK: Wire

    /// Writes the body with options in the caller's order and `none_here` last. Small models are sensitive to option
    /// order (a live Kev 0.8B run picked `none_here` when sorted keys put it second), so the order is never alphabetical.
    func encode(state: [String: String], questions: [ChoiceQuestion]) throws -> Data {
        func string(_ s: String) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: s, options: [.fragmentsAllowed]), as: UTF8.self)
        }
        func object(_ pairs: [(String, String)]) throws -> String {
            "{" + (try pairs.map { "\(try string($0.0)):\($0.1)" }).joined(separator: ",") + "}"
        }
        // The goal first, then what happened, then the screen: Kev 0.8B answered "none" when the scene came first.
        let priority = ["original_request", "request", "verified_progress", "dispatched_action", "observed_scene", "scene_before", "scene_after"]
        let rank = { (key: String) in priority.firstIndex(of: key) ?? priority.count }
        let stateJSON = try object(state.sorted { (rank($0.key), $0.key) < (rank($1.key), $1.key) }.map { ($0.key, try string($0.value)) })
        let questionsJSON = try object(questions.map { question in
            let criteria = try object(question.options.map { ($0.id, try string($0.description)) }
                                      + [(Self.noneID, try string(question.noneDescription))])
            return (question.key, try object([("type", try string("choice")), ("instructions", try string(question.instructions)),
                                              ("criteria", criteria)]))
        })
        let body = try object([("model", try string(model)), ("state", stateJSON), ("questions", questionsJSON)])
        return Data(body.utf8)
    }

    static func decode(_ data: Data, questions: [ChoiceQuestion]) throws -> [String: ChoiceAnswer] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let answers = root["answers"] as? [String: Any] else {
            throw ChoiceModelError.invalid("Jev response has no answers object.")
        }
        var result: [String: ChoiceAnswer] = [:]
        for question in questions {
            guard let answer = answers[question.key] as? [String: Any], let choice = answer["choice"] as? String else {
                throw ChoiceModelError.invalid("Jev response is missing answer \(question.key).")
            }
            let confidence = (answer["confidence"] as? Double) ?? 0
            guard (0...1).contains(confidence) else { throw ChoiceModelError.invalid("Confidence out of range for \(question.key).") }
            let probabilities = ((answer["probabilities"] as? [String: Any]) ?? [:]).compactMapValues { ($0 as? NSNumber)?.doubleValue }
            if choice == noneID {
                result[question.key] = ChoiceAnswer(choice: nil, confidence: confidence, probabilities: probabilities)
            } else if question.options.contains(where: { $0.id == choice }) {
                result[question.key] = ChoiceAnswer(choice: choice, confidence: confidence, probabilities: probabilities)
            } else {
                // Code accepts only offered IDs; anything else is a protocol violation, not an action.
                throw ChoiceModelError.invalid("Jev answered \(question.key) with an unoffered ID.")
            }
        }
        return result
    }

    private func send(state: [String: String], questions: [ChoiceQuestion]) async throws -> [String: ChoiceAnswer] {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 20
        request.httpBody = try encode(state: state, questions: questions)
        let (data, response) = try await transport.send(request)
        if response.statusCode == 413 || (response.statusCode == 400 &&
            String(decoding: data, as: UTF8.self).contains("max_tokens_exceeded")) {
            throw ChoiceModelError.contextLimit
        }
        guard (200..<300).contains(response.statusCode) else { throw ChoiceModelError.service(response.statusCode) }
        return try Self.decode(data, questions: questions)
    }
}
