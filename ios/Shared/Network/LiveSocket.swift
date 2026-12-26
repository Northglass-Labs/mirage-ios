import Foundation
import Synchronization

enum LiveEvent: Sendable {
    /// The connection works.
    case alive
    /// Something is waiting at the relay. It doesn't say what.
    case changed
}

private final class NoRedirection: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

enum LiveSocket {
    static let pingInterval = Duration.seconds(25)

    static func listen(_ request: URLRequest) -> AsyncThrowingStream<LiveEvent, Error> {
        AsyncThrowingStream { continuation in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.httpCookieStorage = nil
            configuration.urlCredentialStorage = nil
            let session = URLSession(configuration: configuration, delegate: NoRedirection(), delegateQueue: nil)
            let socket = session.webSocketTask(with: request)
            socket.maximumMessageSize = 1024
            let heard = Mutex(true)
            let reader = Task {
                do {
                    while true {
                        guard case .string(let text) = try await socket.receive() else { throw Relay.Failure.invalidResponse }
                        heard.withLock { $0 = true }
                        switch text {
                        case "pong": continuation.yield(.alive)
                        case "sync": continuation.yield(.changed)
                        default: throw Relay.Failure.invalidResponse
                        }
                    }
                } catch { continuation.finish(throwing: error) }
            }
            // A connection can die without a word, as when the phone changes networks.
            let pinger = Task {
                do {
                    while true {
                        guard heard.withLock({ heard in defer { heard = false }; return heard })
                        else { throw URLError(.timedOut) }
                        try await socket.send(.string("ping"))
                        try await Task.sleep(for: pingInterval)
                    }
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in
                reader.cancel()
                pinger.cancel()
                socket.cancel(with: .goingAway, reason: nil)
                session.invalidateAndCancel()
            }
            socket.resume()
        }
    }
}

extension Exchange {
    func live() async throws -> AsyncThrowingStream<LiveEvent, Error>? {
        try await relay.authenticated(vault.inspect { state, _ in try state.enrolled() }).live()
    }
}
