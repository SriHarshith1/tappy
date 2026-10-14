import Foundation
import Network
import ComputahMobileCore

/// Serves `HandsRouter` on 127.0.0.1 only. Runs inside the Hands UI-test runner.
public final class HandsServer: @unchecked Sendable {
    private let router: HandsRouter
    private let queue = DispatchQueue(label: "computah.hands.server")
    private var listener: NWListener?

    public init(router: HandsRouter) { self.router = router }

    public func start(port: UInt16 = HandsRouter.port) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
        self.listener = listener
    }

    public func stop() {
        listener?.cancel()
        listener = nil
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, error in
            guard let self else { return connection.cancel() }
            var buffer = buffer
            if let data { buffer.append(data) }
            switch HTTPMessage.parse(buffer) {
            case .incomplete where !done && error == nil:
                self.receive(connection, buffer: buffer)
            case .complete(let message):
                let router = self.router
                Task {
                    let response = await router.handle(method: message.method, path: message.path,
                                                       headers: message.headers, body: message.body)
                    connection.send(content: HTTPMessage.response(status: response.status, body: response.body),
                                    completion: .contentProcessed { _ in connection.cancel() })
                }
            default:
                connection.send(content: HTTPMessage.response(status: 400, body: Data(#"{"message":"Bad request."}"#.utf8)),
                                completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }
}
