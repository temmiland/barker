import Foundation
import Network
import os

/// A local TCP server that accepts connections and never answers until told to drop
/// them - for holding a request in flight while a test changes state around it.
final class StallingServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "StallingServer")
    private var connections: [NWConnection] = []
    private var refusesNew = false
    private var connectionWaiters: [CheckedContinuation<Void, Never>] = []

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    /// Starts listening and returns `127.0.0.1:<port>`.
    func start() async throws -> String {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.queue.async {
                if self.refusesNew { connection.cancel(); return }
                self.connections.append(connection)
                connection.start(queue: self.queue)
                self.drain(connection)
                self.connectionWaiters.forEach { $0.resume() }
                self.connectionWaiters.removeAll()
            }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            @Sendable func resumeOnce(_ result: Result<Void, Error>) {
                guard resumed.withLock({ done in defer { done = true }; return !done }) else { return }
                continuation.resume(with: result)
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: resumeOnce(.success(()))
                case .failed(let error): resumeOnce(.failure(error))
                default: break
                }
            }
            listener.start(queue: queue)
        }
        return "127.0.0.1:\(listener.port?.rawValue ?? 0)"
    }

    /// Returns once at least one request is being held.
    func waitForConnection() async {
        await withCheckedContinuation { continuation in
            queue.async {
                if self.connections.isEmpty { self.connectionWaiters.append(continuation) } else { continuation.resume() }
            }
        }
    }

    /// Closes every held connection (the client sees a network error) and refuses new ones.
    func dropAll() {
        queue.sync {
            refusesNew = true
            connections.forEach { $0.cancel() }
            connections.removeAll()
        }
    }

    func stop() {
        dropAll()
        listener.cancel()
    }

    private func drain(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] _, _, isComplete, error in
            guard !isComplete, error == nil else { return }
            self?.drain(connection)
        }
    }
}
