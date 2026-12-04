import Foundation
import LocalAgentCore
import Network
import Observation

/// Runs the OpenAI-compatible server on 127.0.0.1 only (Network.framework listener).
///
/// The listener is bound to the loopback interface, so other machines cannot connect. Requests
/// are additionally checked by `OpenAIRequestHandler.securityCheck` (Host and Origin headers,
/// optional API key).
@MainActor
@Observable
final class LocalServerController {
    enum State: Equatable {
        case stopped
        case starting
        case running(port: Int)
        case failed(String)
    }

    private(set) var state: State = .stopped
    private(set) var requestCount = 0
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "LocalAgent.server")
    private var handler: OpenAIRequestHandler?
    private var openConnections = 0
    private let maxConnections = 16

    func start(engine: any InferenceEngine, configuration: ServerConfiguration, options: GenerationOptions) {
        stop()
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: configuration.port)), configuration.port > 0 else {
            state = .failed("Invalid port \(configuration.port)")
            return
        }
        handler = OpenAIRequestHandler(engine: engine, configuration: configuration, defaultOptions: options)
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        do {
            let listener = try NWListener(using: parameters)
            listener.stateUpdateHandler = { [weak self] newState in
                Task { @MainActor in self?.listenerChanged(newState, port: configuration.port) }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.accept(connection) }
            }
            state = .starting
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        handler = nil
        state = .stopped
    }

    private func listenerChanged(_ newState: NWListener.State, port: Int) {
        switch newState {
        case .ready: state = .running(port: port)
        case .failed(let error): state = .failed(error.localizedDescription)
        case .cancelled: if case .running = state { state = .stopped }
        default: break
        }
    }

    private func accept(_ connection: NWConnection) {
        guard let handler, openConnections < maxConnections, Self.isLoopback(connection.endpoint) else {
            connection.cancel()
            return
        }
        openConnections += 1
        requestCount += 1
        let session = ServerConnection(connection: connection, handler: handler, queue: queue) { [weak self] in
            Task { @MainActor in self?.openConnections -= 1 }
        }
        session.start()
    }

    nonisolated static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address): return address.isLoopback
        case .ipv6(let address):
            // ::1, or an IPv4-mapped loopback address (::ffff:127.x.x.x).
            return address.isLoopback || (address.isIPv4Mapped && address.asIPv4?.isLoopback == true)
        case .name(let name, _): return name == "localhost"
        @unknown default: return false
        }
    }
}

/// One HTTP connection: read a request (with limits and a timeout), hand it to the handler, close.
final class ServerConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let handler: OpenAIRequestHandler
    private let queue: DispatchQueue
    private let onClose: @Sendable () -> Void
    private var parser = HTTPRequestParser()  // only touched on `queue`
    private var closed = false  // only touched on `queue`
    private var task: Task<Void, Never>?

    init(connection: NWConnection, handler: OpenAIRequestHandler, queue: DispatchQueue, onClose: @escaping @Sendable () -> Void) {
        self.connection = connection
        self.handler = handler
        self.queue = queue
        self.onClose = onClose
    }

    func start() {
        connection.stateUpdateHandler = { [self] state in
            switch state {
            case .failed, .cancelled: self.close()
            default: break
            }
        }
        connection.start(queue: queue)
        // Clients must send a complete request within 30 seconds.
        queue.asyncAfter(deadline: .now() + 30) { [self] in
            if self.task == nil { self.close() }
        }
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
            if let data, !data.isEmpty {
                switch self.parser.feed(data) {
                case .needMore:
                    self.receive()
                case .error(let status, let message):
                    self.send(HTTPResponseBuilder.error(status: status, message: message)) { self.close() }
                case .request(let request):
                    let sink = ConnectionSink(connection: self.connection)
                    self.task = Task {
                        await self.handler.handle(request, sink: sink)
                        self.queue.async { self.close() }
                    }
                }
            } else if isComplete || error != nil {
                self.close()
            } else {
                self.receive()
            }
        }
    }

    private func send(_ data: Data, then: @escaping () -> Void) {
        connection.send(content: data, completion: .contentProcessed { _ in then() })
    }

    private func close() {
        queue.async { [self] in
            guard !self.closed else { return }
            self.closed = true
            self.task?.cancel()
            self.connection.stateUpdateHandler = nil  // breaks the connection ↔ session retain cycle
            self.connection.cancel()
            self.onClose()
        }
    }
}

/// Writes response bytes to an NWConnection; throws once the client is gone.
struct ConnectionSink: HTTPResponseSink {
    let connection: NWConnection

    func send(_ data: Data) async throws {
        if case .cancelled = connection.state { throw CancellationError() }
        if case .failed = connection.state { throw CancellationError() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(
                content: data,
                completion: .contentProcessed { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                })
        }
    }
}
