import Foundation
import Network
import os

/// A local HTTP server with canned answers that remembers what it was asked - each
/// instance has its own port and thereby its own origin.
final class StubHTTPServer: @unchecked Sendable {
    struct Request {
        let method: String
        let path: String
        let authorization: String?
    }

    struct Response {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()

        static func redirect(to url: String, status: Int = 302) -> Response {
            Response(status: status, headers: ["Location": url])
        }

        static func json(_ object: Any) -> Response {
            Response(
                headers: ["Content-Type": "application/json"],
                body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            )
        }
    }

    private struct State {
        var requests: [Request] = []
        var answer: @Sendable (Request) -> Response = { _ in Response(status: 404) }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "StubHTTPServer")
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    /// Every request received so far.
    var requests: [Request] { state.withLockUnchecked { $0.requests } }

    /// `127.0.0.1:<port>`
    var host: String { "127.0.0.1:\(listener.port?.rawValue ?? 0)" }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.receive(on: connection, buffer: Data())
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
    }

    func answer(_ answer: @escaping @Sendable (Request) -> Response) {
        state.withLockUnchecked { $0.answer = answer }
    }

    func stop() { listener.cancel() }

    /// Collects one request including its body, answers it and closes the connection.
    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            let received = buffer + (data ?? Data())
            guard let request = Self.parse(received) else {
                if isComplete || error != nil { connection.cancel() } else { self.receive(on: connection, buffer: received) }
                return
            }
            let answer = self.state.withLockUnchecked { state in
                state.requests.append(request)
                return state.answer
            }
            let response = answer(request)
            var head = "HTTP/1.1 \(response.status) Stub\r\nContent-Length: \(response.body.count)\r\nConnection: close\r\n"
            for (name, value) in response.headers { head += "\(name): \(value)\r\n" }
            connection.send(content: Data((head + "\r\n").utf8) + response.body, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }

    /// nil while the request is still incomplete.
    private static func parse(_ data: Data) -> Request? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let requestLine = lines[0].split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard data.count - end.upperBound >= Int(headers["content-length"] ?? "0") ?? 0 else { return nil }
        return Request(
            method: String(requestLine[0]), path: String(requestLine[1]), authorization: headers["authorization"]
        )
    }
}
