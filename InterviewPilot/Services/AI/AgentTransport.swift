import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

nonisolated enum AgentTransportMessage: Equatable, Sendable {
    case text(String)
    case data(Data)
}

/// The WebSocket the agent service talks through. Production uses
/// `URLSessionAgentTransport`; tests substitute a scripted transport so drops,
/// stalls and long sessions can be exercised deterministically.
@MainActor
protocol AgentTransport: AnyObject, Sendable {
    /// HTTP status of the upgrade response, when one was received.
    var httpStatusCode: Int? { get }
    func resume()
    func send(_ message: AgentTransportMessage) async throws
    func receive() async throws -> AgentTransportMessage
    /// `completion` receives nil when the pong arrives.
    func sendPing(_ completion: @escaping @Sendable (Error?) -> Void)
    func close()
}

/// Creates a transport for an authenticated request.
typealias AgentTransportFactory = @MainActor (URLRequest) -> AgentTransport

@MainActor
final class URLSessionAgentTransport: AgentTransport {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    init(request: URLRequest) {
        let configuration = URLSessionConfiguration.ephemeral
        #if canImport(Darwin)
        configuration.waitsForConnectivity = false
        #endif
        // The handshake deadline is enforced by the service. This value must stay
        // well above the ping interval: on Apple platforms it also bounds how long
        // a WebSocket may go without receiving anything.
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 4 * 60 * 60
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        session = URLSession(configuration: configuration)
        task = session.webSocketTask(with: request)
        task.maximumMessageSize = 1_048_576
    }

    var httpStatusCode: Int? { (task.response as? HTTPURLResponse)?.statusCode }

    func resume() { task.resume() }

    func send(_ message: AgentTransportMessage) async throws {
        switch message {
        case .text(let text): try await task.send(.string(text))
        case .data(let data): try await task.send(.data(data))
        }
    }

    func receive() async throws -> AgentTransportMessage {
        switch try await task.receive() {
        case .string(let text): return .text(text)
        case .data(let data): return .data(data)
        @unknown default: return .data(Data())
        }
    }

    func sendPing(_ completion: @escaping @Sendable (Error?) -> Void) {
        task.sendPing(pongReceiveHandler: completion)
    }

    func close() {
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    deinit {
        // Owners call close(); this only guards against a leaked socket.
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }
}
