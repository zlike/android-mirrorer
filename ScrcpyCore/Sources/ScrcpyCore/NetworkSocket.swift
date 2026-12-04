import Foundation
import Network

public struct NetworkSocketFactory: ScrcpySocketFactory {
    public init() {}

    public func connect(port: UInt16) async throws -> any ScrcpySocket {
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else { throw ScrcpySessionError.invalidConfiguration }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let connection = NWConnection(host: "127.0.0.1", port: endpointPort, using: NWParameters(tls: nil, tcp: tcp))
        let socket = NetworkSocket(connection)
        try await socket.start()
        return socket
    }
}

private actor NetworkSocket: ScrcpySocket {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "ScrcpyCore.socket")
    private var receiving = false
    init(_ connection: NWConnection) { self.connection = connection }

    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let completion = ConnectionCompletion(continuation)
            connection.stateUpdateHandler = { [connection] state in
                switch state {
                case .ready:
                    completion.finish(.success(()))
                case .failed(let error), .waiting(let error):
                    connection.cancel()
                    completion.finish(.failure(error))
                case .cancelled:
                    completion.finish(.failure(ScrcpyProtocolError.unexpectedEOF))
                default: break
                }
            }
            connection.start(queue: queue)
        }
    }

    func receive(maximum: Int) async throws -> Data {
        guard !receiving else { throw ScrcpyProtocolError.concurrentRead }
        receiving = true
        defer { receiving = false }
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: data ?? Data()) }
            }
        }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }
    func close() { connection.cancel() }
}

// The lock protects the one-shot continuation across Network callbacks.
private final class ConnectionCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    init(_ continuation: CheckedContinuation<Void, Error>) { self.continuation = continuation }
    func finish(_ result: Result<Void, Error>) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}
