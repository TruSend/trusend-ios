import Foundation

/// How a connection or a request ended.
enum RSocketError: Error, Equatable, Sendable {
    /// The SDK closed the connection itself. No reconnect is started.
    case closedLocally
    /// A drop: a read or write error. On iOS a close by the server after backgrounding looks the same,
    /// with no close frame and no code (verified).
    case dropped(String)
    /// `lifetime` without a single frame from the server.
    case keepaliveTimeout
    /// `ERROR` on stream 0: the server refused the connection.
    case connectionRejected(RemoteError)
    /// `ERROR` on a request stream.
    case remote(RemoteError)
    case timedOut
    /// A fragmented response larger than 1 MB.
    case responseTooLarge
}

struct RemoteError: Equatable, Sendable {
    let code: UInt32
    let message: String

    /// Gateway refusal: the message is JSON `{"code","message","retryable"}`. On a request stream it arrives
    /// with code `0x201`, a SETUP refusal on stream 0 with code `0x003` (verified against production),
    /// so the frame code is not checked here.
    var gateway: GatewayError? {
        try? JSONDecoder().decode(GatewayError.self, from: Data(message.utf8))
    }
}

struct GatewayError: Decodable, Equatable, Sendable {
    let code: String
    let message: String
    let retryable: Bool
}

/// One RSocket connection over WebSocket: SETUP, requests, stream, keepalive.
/// Lives from `start()` to the first end; reconnecting means a new connection, handled by the layer above.
actor RSocketConnection {
    static let maxResponseSize = 1 << 20
    /// The contract has no `requestN` number. The maximum is verified against production: the `updates` stream
    /// runs without `REQUEST_N`.
    static let unboundedRequestN: UInt32 = 0x7FFF_FFFF

    private struct PendingRequest {
        let continuation: CheckedContinuation<Data, Error>
        let timeout: Task<Void, Never>
        var buffer = Data()
    }

    private struct OpenStream {
        let continuation: AsyncThrowingStream<Data, Error>.Continuation
        var buffer = Data()
    }

    private let transport: any WebSocketTransport
    private let token: String
    private let keepaliveInterval: TimeInterval
    private let lifetime: TimeInterval

    private let outbox: AsyncStream<Data>
    private let outboxFeed: AsyncStream<Data>.Continuation
    private var tasks: [Task<Void, Never>] = []
    private var nextStreamID: UInt32 = 1
    private var requests: [UInt32: PendingRequest] = [:]
    private var streams: [UInt32: OpenStream] = [:]
    private var lastReceived = RSocketConnection.now()
    private var endWaiters: [CheckedContinuation<RSocketError, Never>] = []
    private var isSetUp = false
    private var setupWaiters: [CheckedContinuation<Bool, Never>] = []
    private(set) var end: RSocketError?

    init(
        transport: any WebSocketTransport,
        token: String,
        keepaliveInterval: TimeInterval = TimeInterval(Frame.keepaliveInterval) / 1000,
        lifetime: TimeInterval = TimeInterval(Frame.lifetime) / 1000
    ) {
        self.transport = transport
        self.token = token
        self.keepaliveInterval = keepaliveInterval
        self.lifetime = lifetime
        (outbox, outboxFeed) = AsyncStream.makeStream(of: Data.self)
    }

    /// Sends SETUP and starts reading, writing and keepalive. The protocol has no SETUP acknowledgement:
    /// a refusal arrives as an `ERROR` frame on stream 0, success shows in the first response.
    func start() {
        guard tasks.isEmpty, end == nil else { return }
        send(.setup(token: token))
        lastReceived = Self.now()

        // A single writer: frames leave in the order they were queued, stream numbers increase.
        tasks.append(Task { [transport, outbox] in
            for await data in outbox {
                do { try await transport.send(data) } catch {
                    self.finish(.dropped(Self.describe(error)))
                    return
                }
                self.setupSent()
            }
        })
        tasks.append(Task { [transport] in
            while true {
                do { self.handle(try await transport.receive()) } catch {
                    self.finish(.dropped(Self.describe(error)))
                    return
                }
            }
        })
        tasks.append(Task { [keepaliveInterval] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(keepaliveInterval * 1_000_000_000))
                self.keepaliveTick()
            }
        })
    }

    /// A request with one response. An empty response means empty data (that is how `session.reauth` replies).
    func request(_ route: String, _ data: Data = Data("{}".utf8), timeout: TimeInterval = 15) async throws -> Data {
        if let end { throw end }
        let id = takeStreamID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let deadline = Task {
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    if !Task.isCancelled { self.abandon(id, RSocketError.timedOut) }
                }
                requests[id] = PendingRequest(continuation: continuation, timeout: deadline)
                send(.requestResponse(streamID: id, route: route, data: data))
            }
        } onCancel: {
            Task { await self.abandon(id, CancellationError()) }
        }
    }

    /// A request without a response: `chat.typing.*`.
    func fire(_ route: String, _ data: Data) {
        guard end == nil else { return }
        send(.requestFireAndForget(streamID: takeStreamID(), route: route, data: data))
    }

    /// A stream of items. Completion without an error means the server closed the stream (`COMPLETE`): for `updates`
    /// it is the normal "reconnect and catch up" signal. Cancelling iteration sends `CANCEL` to the server.
    func stream(_ route: String, _ data: Data = Data("{}".utf8)) -> AsyncThrowingStream<Data, Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        if let end {
            continuation.finish(throwing: end)
            return stream
        }
        let id = takeStreamID()
        streams[id] = OpenStream(continuation: continuation)
        continuation.onTermination = { termination in
            guard case .cancelled = termination else { return }
            Task { await self.cancelStream(id) }
        }
        send(.requestStream(streamID: id, initialRequestN: Self.unboundedRequestN, route: route, data: data))
        return stream
    }

    /// Closing it ourselves. Differs from a drop by the `closedLocally` reason.
    func close() {
        finish(.closedLocally)
    }

    /// Waits for the connection to end and returns the reason.
    func waitForEnd() async -> RSocketError {
        if let end { return end }
        return await withCheckedContinuation { endWaiters.append($0) }
    }

    /// Waits for SETUP to leave. The system holds messages back until the WebSocket handshake completes, so this is
    /// also the end of the handshake. `false`: the connection ended first.
    func waitForSetup() async -> Bool {
        if isSetUp || end != nil { return isSetUp }
        return await withCheckedContinuation { setupWaiters.append($0) }
    }

    private func setupSent() {
        guard !isSetUp, end == nil else { return }
        isSetUp = true
        setupWaiters.forEach { $0.resume(returning: true) }
        setupWaiters = []
    }

    // MARK: Incoming frames

    private func handle(_ raw: Data) {
        guard end == nil else { return }
        lastReceived = Self.now()
        switch Frame.decode(raw) {
        case .keepalive(let respond):
            if respond { send(.keepalive(respond: false)) }
        case .payload(let id, let flags, let data):
            if requests[id] != nil {
                receiveResponse(id, flags, data)
            } else if streams[id] != nil {
                receiveElement(id, flags, data)
            }
        case .error(let id, let code, let message):
            let remote = RemoteError(code: code, message: message)
            if id == 0 {
                finish(.connectionRejected(remote))
            } else if requests[id] != nil {
                resolve(id, .failure(RSocketError.remote(remote)))
            } else if let stream = streams.removeValue(forKey: id) {
                stream.continuation.finish(throwing: RSocketError.remote(remote))
            }
        default:
            break // an unknown frame is skipped
        }
    }

    /// A response ends in one of three ways: `NEXT|COMPLETE`; `NEXT`, then `COMPLETE`;
    /// `NEXT|FOLLOWS` fragments and a final `NEXT|COMPLETE`.
    private func receiveResponse(_ id: UInt32, _ flags: Frame.PayloadFlags, _ data: Data) {
        requests[id]?.buffer.append(data)
        guard let request = requests[id] else { return }
        if request.buffer.count > Self.maxResponseSize {
            abandon(id, RSocketError.responseTooLarge)
        } else if flags.contains(.complete), !flags.contains(.follows) {
            resolve(id, .success(request.buffer))
        }
    }

    private func receiveElement(_ id: UInt32, _ flags: Frame.PayloadFlags, _ data: Data) {
        streams[id]?.buffer.append(data)
        guard let stream = streams[id] else { return }
        if stream.buffer.count > Self.maxResponseSize {
            streams[id] = nil
            send(.cancel(streamID: id))
            stream.continuation.finish(throwing: RSocketError.responseTooLarge)
            return
        }
        if !flags.contains(.follows), flags.contains(.next) || !stream.buffer.isEmpty {
            stream.continuation.yield(stream.buffer)
            streams[id]?.buffer = Data()
        }
        if flags.contains(.complete), !flags.contains(.follows) {
            streams[id] = nil
            stream.continuation.finish()
        }
    }

    // MARK: State

    private func takeStreamID() -> UInt32 {
        defer { nextStreamID += 2 }
        return nextStreamID
    }

    private func send(_ frame: Frame) {
        outboxFeed.yield(frame.encoded())
    }

    private func resolve(_ id: UInt32, _ result: Result<Data, Error>) {
        guard let request = requests.removeValue(forKey: id) else { return }
        request.timeout.cancel()
        request.continuation.resume(with: result)
    }

    /// The client no longer waits for the response: timeout, task cancellation or a response that is too large.
    private func abandon(_ id: UInt32, _ error: Error) {
        guard requests[id] != nil else { return }
        send(.cancel(streamID: id))
        resolve(id, .failure(error))
    }

    private func cancelStream(_ id: UInt32) {
        guard streams.removeValue(forKey: id) != nil else { return }
        send(.cancel(streamID: id))
    }

    private func keepaliveTick() {
        guard end == nil else { return }
        // After the process was frozen in the background, the same calculation immediately shows a dead connection.
        if Self.now() - lastReceived > lifetime {
            finish(.keepaliveTimeout)
        } else {
            send(.keepalive(respond: true))
        }
    }

    private func finish(_ reason: RSocketError) {
        guard end == nil else { return }
        end = reason
        outboxFeed.finish()
        tasks.forEach { $0.cancel() }
        transport.close()
        for id in Array(requests.keys) { resolve(id, .failure(reason)) }
        for stream in streams.values { stream.continuation.finish(throwing: reason) }
        streams = [:]
        endWaiters.forEach { $0.resume(returning: reason) }
        endWaiters = []
        setupWaiters.forEach { $0.resume(returning: false) }
        setupWaiters = []
    }

    /// Monotonic time that keeps running while the device sleeps: otherwise the connection would look alive after
    /// sleep.
    private static func now() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000
    }

    /// Domain and code without text: system error texts can contain addresses.
    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.domain) \(ns.code)"
    }
}
