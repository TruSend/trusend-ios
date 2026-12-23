import Foundation

/// Binary WebSocket messages. Extracted into a protocol for testing the connection without a network.
protocol WebSocketTransport: Sendable {
    func send(_ data: Data) async throws
    /// Throws when the socket is closed or dropped.
    func receive() async throws -> Data
    func close()
}

/// A socket to the gateway on `URLSessionWebSocketTask`.
///
/// Verified against production: the `Origin` header is sent as set, handshake returns 101.
/// The system queues messages sent before the handshake completes; a handshake refusal arrives as an error
/// of the first `send` or `receive`.
struct URLSessionWebSocketTransport: WebSocketTransport {
    private let task: URLSessionWebSocketTask

    /// - Parameter origin: `https://<app host>`, native client spec, section 1. From it the backend records
    ///   the app's connection, including for a signed-in visitor, who has no mint.
    init(url: URL, origin: String, session: URLSession) {
        var request = URLRequest(url: url)
        request.setValue(origin, forHTTPHeaderField: "Origin")
        task = session.webSocketTask(with: request)
        // The 1 MB response limit is held by the connection; this is headroom for the frame header.
        task.maximumMessageSize = 2 << 20
        task.resume()
    }

    func send(_ data: Data) async throws {
        try await task.send(.data(data))
    }

    func receive() async throws -> Data {
        while true {
            // The protocol has no text messages: skip them, like an unknown frame.
            if case .data(let data) = try await task.receive() { return data }
        }
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
    }
}
