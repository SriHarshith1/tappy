import Foundation

/// Hands' localhost API. Every request must carry the pairing token, because any app on the phone can reach localhost.
///
///     POST /run        {"command": "..."}     start a task (cancels the current one)
///     GET  /status                            AgentStatus JSON
///     POST /confirm    {"approve": true}      answer a pending confirmation
///     POST /cancel
///     POST /configure  ModelSettings JSON
public struct HandsRouter: Sendable {
    public static let port: UInt16 = 8100
    public static let tokenHeader = "x-computah-token"

    public struct Response: Sendable, Equatable {
        public let status: Int
        public let body: Data
        init(_ status: Int, json: some Encodable) {
            self.status = status
            self.body = (try? JSONEncoder().encode(json)) ?? Data()
        }
        init(_ status: Int, message: String) { self.init(status, json: ["message": message]) }
    }

    public let service: AgentService
    public let token: String

    public init(service: AgentService, token: String) {
        precondition(token.count >= 16, "Pairing token is too short")
        self.service = service
        self.token = token
    }

    public func handle(method: String, path: String, headers: [String: String], body: Data) async -> Response {
        let given = headers.first { $0.key.lowercased() == Self.tokenHeader }?.value ?? ""
        guard Self.constantTimeEqual(given, token) else { return Response(401, message: "Missing or wrong pairing token.") }
        switch (method.uppercased(), path) {
        case ("POST", "/run"):
            struct Run: Decodable { let command: String }
            guard let run = try? JSONDecoder().decode(Run.self, from: body),
                  !run.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return Response(400, message: "Send {\"command\": \"...\"}.")
            }
            do {
                try await service.run(run.command)
                return Response(202, json: await service.current())
            } catch {
                return Response(503, message: error.localizedDescription)
            }
        case ("GET", "/status"):
            return Response(200, json: await service.current())
        case ("POST", "/confirm"):
            struct Confirm: Decodable { let approve: Bool }
            guard let confirm = try? JSONDecoder().decode(Confirm.self, from: body) else {
                return Response(400, message: "Send {\"approve\": true|false}.")
            }
            return await service.answer(confirm.approve) ? Response(200, json: await service.current())
                                                         : Response(409, message: "Nothing is waiting for confirmation.")
        case ("POST", "/cancel"):
            await service.cancel()
            return Response(200, json: await service.current())
        case ("POST", "/configure"):
            guard let settings = try? JSONDecoder().decode(ModelSettings.self, from: body) else {
                return Response(400, message: "Send ModelSettings JSON.")
            }
            await service.configure(settings)
            return Response(200, json: await service.current())
        default:
            return Response(404, message: "Unknown route \(method) \(path).")
        }
    }

    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

/// Talks to Hands from the Computah app and its Siri intents.
public struct HandsClient: Sendable {
    public var baseURL: URL
    public var token: String
    public let transport: any HTTPTransport

    public init(token: String, baseURL: URL = URL(string: "http://127.0.0.1:\(HandsRouter.port)")!,
                transport: any HTTPTransport = URLSession.shared) {
        self.token = token
        self.baseURL = baseURL
        self.transport = transport
    }

    public func run(_ command: String) async throws -> AgentStatus { try await send("POST", "/run", ["command": command]) }
    public func status() async throws -> AgentStatus { try await send("GET", "/status", Optional<String>.none) }
    public func confirm(_ approve: Bool) async throws -> AgentStatus { try await send("POST", "/confirm", ["approve": approve]) }
    public func cancel() async throws -> AgentStatus { try await send("POST", "/cancel", Optional<String>.none) }
    public func configure(_ settings: ModelSettings) async throws -> AgentStatus { try await send("POST", "/configure", settings) }

    public enum Failure: Error, LocalizedError {
        case hands(Int, String)
        public var errorDescription: String? {
            switch self { case .hands(let code, let message): "Hands returned \(code): \(message)" }
        }
    }

    private func send(_ method: String, _ path: String, _ body: (some Encodable)?) async throws -> AgentStatus {
        var request = URLRequest(url: baseURL.appending(path: String(path.dropFirst())))
        request.httpMethod = method
        request.timeoutInterval = 5
        request.setValue(token, forHTTPHeaderField: HandsRouter.tokenHeader)
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await transport.send(request)
        guard (200..<300).contains(response.statusCode) else {
            let message = (try? JSONDecoder().decode([String: String].self, from: data))?["message"] ?? ""
            throw Failure.hands(response.statusCode, message)
        }
        return try JSONDecoder().decode(AgentStatus.self, from: data)
    }
}
