import Foundation

/// Keeps the connection while it is needed: opens it, reconnects after a drop, renews the token.
/// Native client spec, section 2 "Lifecycle" and section 3 "Renewal".
actor ConnectionSupervisor {
    enum Status: Equatable, Sendable {
        /// No connection needed: the chat is closed or the app is in the background.
        case idle
        /// Requesting a token, then the WebSocket handshake.
        case connecting
        /// The handshake is over, SETUP sent. The protocol has no SETUP acknowledgement: success shows in the first
        /// response.
        case open
        /// Pause before a retry.
        case waiting
        /// Out of attempts. Next comes the `retry()` signal: app return, network, "Retry".
        case exhausted
        /// Authorization refusal: no retry.
        case refused(AuthRefusal)
    }

    enum Event: Sendable {
        case status(Status)
        /// A new connection. The receiver immediately subscribes to `updates` and catches up (section 4): the requests
        /// leave as soon as the handshake is over.
        case opened(RSocketConnection)
    }

    static let maxAttempts = 10

    nonisolated let events: AsyncStream<Event>
    private let eventFeed: AsyncStream<Event>.Continuation
    private let token: @Sendable (_ fresh: Bool) async throws -> String
    private let makeTransport: @Sendable () -> any WebSocketTransport
    private let sleep: @Sendable (TimeInterval) async -> Void
    private let stableAfter: TimeInterval

    private var wanted = false
    private var runner: Task<Void, Never>?
    private var needsFreshToken = false
    private(set) var connection: RSocketConnection?
    private(set) var status = Status.idle

    /// - Parameters:
    ///   - stableAfter: a connection that lived this many seconds counts as successful, the attempt count restarts.
    ///   - sleep: a pause that returns early when the task is cancelled. Replaced in tests.
    init(
        token: @escaping @Sendable (_ fresh: Bool) async throws -> String,
        makeTransport: @escaping @Sendable () -> any WebSocketTransport,
        stableAfter: TimeInterval = 30,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: $0.nanoseconds) }
    ) {
        self.token = token
        self.makeTransport = makeTransport
        self.sleep = sleep
        self.stableAfter = stableAfter
        (events, eventFeed) = AsyncStream.makeStream(of: Event.self)
    }

    /// Chat is open, app is on screen.
    func open() {
        guard !wanted else { return }
        wanted = true
        restart()
    }

    /// Chat closed or app moved to the background. Closing it ourselves does not trigger a reconnect.
    func close() async {
        wanted = false
        runner?.cancel()
        runner = nil
        let closing = connection
        connection = nil
        set(.idle)
        await closing?.close()
    }

    /// A "try now" signal: app return, network appearing, "Retry", a new send after a refusal.
    func retry() {
        guard wanted, connection == nil, status != .connecting else { return }
        restart()
    }

    /// The connection is alive but cannot be used further: the server closed the `updates` stream ("reconnect and
    /// catch up") or a request got `GATEWAY_AUTH_TOKEN_INVALID` (then `freshToken`).
    func reconnect(freshToken: Bool = false) async {
        needsFreshToken = needsFreshToken || freshToken
        await connection?.close()
    }

    // MARK: Loop

    private func restart() {
        runner?.cancel()
        runner = Task { await self.run() }
    }

    private func run() async {
        var attempt = 0
        while wanted, !Task.isCancelled {
            set(.connecting)
            let token: String
            do {
                token = try await self.token(needsFreshToken)
            } catch let refusal as AuthRefusal {
                if !Task.isCancelled { set(.refused(refusal)) }
                return
            } catch {
                // `close()` interrupted the wait: the status is no longer this loop's to set.
                if Task.isCancelled { return }
                var retryAfter: TimeInterval?
                if case APIError.rateLimited(let seconds) = error { retryAfter = seconds }
                guard await pause(&attempt, atLeast: retryAfter ?? 0) else { return }
                continue
            }
            guard wanted, !Task.isCancelled else { return }
            needsFreshToken = false

            let opened = RSocketConnection(transport: makeTransport(), token: token)
            connection = opened
            await opened.start()
            // `close()` came while the socket was opening: nobody needs a connection that is already closed.
            guard wanted, !Task.isCancelled, connection === opened else { return }
            let openedAt = Date()
            eventFeed.yield(.opened(opened))
            // Without network a socket is created on every attempt too, and an earlier "open" would blink.
            Task { if await opened.waitForSetup(), connection === opened { set(.open) } }
            let renewal = Task { await self.renew(opened, token) }
            let end = await opened.waitForEnd()
            renewal.cancel()

            // `close()` has already removed the connection and stopped the loop.
            guard wanted, !Task.isCancelled, connection === opened else { return }
            connection = nil
            if Date().timeIntervalSince(openedAt) >= stableAfter { attempt = 0 }
            if case .connectionRejected(let remote) = end, let gateway = remote.gateway {
                if gateway.code == "GATEWAY_AUTH_TOKEN_INVALID" { needsFreshToken = true }
                if gateway.code == "GATEWAY_ACCESS_DENIED", !gateway.retryable { return set(.refused(.unavailable)) }
            }
            guard await pause(&attempt) else { return }
        }
    }

    /// Retry after 1, 2, 4… s, no more than 30 s, ±25% jitter, up to 10 attempts.
    /// `false`: out of attempts or the loop is stopped.
    private func pause(_ attempt: inout Int, atLeast: TimeInterval = 0) async -> Bool {
        attempt += 1
        guard attempt <= Self.maxAttempts else {
            set(.exhausted)
            return false
        }
        set(.waiting)
        await sleep(max(Self.backoff(attempt) * Double.random(in: 0.75...1.25), atLeast))
        return wanted && !Task.isCancelled
    }

    static func backoff(_ attempt: Int) -> TimeInterval {
        min(30, pow(2, Double(attempt - 1)))
    }

    // MARK: Token renewal

    private func renew(_ connection: RSocketConnection, _ initial: String) async {
        var current = initial
        while !Task.isCancelled {
            guard let date = JWTClaims(token: current)?.renewalDate(now: Date()) else { return }
            // No more than once per 30 s: the app may return the same old token from `identify`.
            await sleep(max(date.timeIntervalSinceNow, 30))
            if Task.isCancelled { return }

            let fresh: String
            do { fresh = try await token(true) } catch is AuthRefusal {
                return // access revoked: the server closes the connection itself, the loop gets a refusal
            } catch {
                continue // a failed token request does not disable renewal
            }
            if Task.isCancelled { return }
            do {
                // A different visitor on a live socket is not allowed: only a new connection.
                guard JWTClaims(token: fresh)?.subject == JWTClaims(token: current)?.subject else { throw RSocketError.closedLocally }
                _ = try await connection.request(
                    "session.reauth", try JSONSerialization.data(withJSONObject: fresh, options: .fragmentsAllowed))
                current = fresh
            } catch {
                // Renewal refused: reopen. The fresh token is already in memory, no new request needed.
                return await connection.close()
            }
        }
    }

    private func set(_ new: Status) {
        guard status != new else { return }
        status = new
        eventFeed.yield(.status(new))
    }
}

extension TimeInterval {
    /// For `Task.sleep`. A pause may come from the wire (`Retry-After`, a token's `exp`): a negative, non-finite or
    /// absurdly long one must not trap the conversion.
    var nanoseconds: UInt64 { UInt64(Swift.min(Swift.max(isNaN ? 0 : self, 0), 86_400) * 1e9) }
}
