import Foundation

/// Sign-in refusal: retrying on a timer is useless (native client spec, section 3). The chat still opens,
/// with a line above the composer, and the token is requested again before the next send.
enum AuthRefusal: Error, Equatable, Sendable {
    /// The app host has not been added in the Portal.
    case domainNotAllowed
    /// The organization requires sign-in, and `identify` has not been called.
    case signInRequired
    /// Any other refusal: the generic "chat is unavailable" line.
    case unavailable
}

/// The app's closure from `identify`. `nil` or an error means no token right now: the visitor stays
/// signed in, the SDK will ask again.
typealias TokenProvider = @Sendable () async throws -> String?

/// Who the visitor is and which token opens the socket. The token lives in memory only;
/// only the anonymous `visitorId` goes to disk, and only with consent.
actor Authenticator {
    private enum Key {
        static let visitorID = "visitorId"
        static let consent = "consent"
    }

    private let appID: String
    private let api: PublicAPI
    /// Keychain: the anonymous `visitorId` and the push installation.
    let secrets: any KeyValueStore
    /// The consent decision and what is stored only with it: trigger impression record, "had a conversation" flag.
    let preferences: any KeyValueStore
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async -> Void

    /// How long the app's closure may think. A request in it ends by itself within 60 s, the `URLSession` default, and
    /// it may need two: its own session first, then the token. Beyond that the closure is considered stuck.
    static let providerLimit: TimeInterval = 120

    private var provider: TokenProvider?
    private var visitor: UUID?
    private var granted: Bool
    /// Launched before the first unlock (a push, a background task): the stored consent and `visitorId` are not
    /// readable yet. Holds what was decided meanwhile; `nil` once they are read.
    private var unread: (consent: Bool?, erased: Bool)?
    private var cached: (token: String, expiresAt: Date?)?
    /// Merge was already attempted in this launch and refused: retry on the next launch.
    private var mergeRefused = false
    /// Grows when the visitor changes. A token request started before that discards its result:
    /// otherwise the previous person's token would land in memory and open the socket for the next one.
    private var epoch = 0

    init(
        appID: String, api: PublicAPI,
        secrets: any KeyValueStore, preferences: any KeyValueStore,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: $0.nanoseconds) }
    ) {
        self.appID = appID
        self.api = api
        self.secrets = secrets
        self.preferences = preferences
        self.now = now
        self.sleep = sleep
        // The lock is checked first: consent read before the unlock is absent only because of the lock, and nothing is
        // erased on that ground.
        unread = secrets.isLocked ? (nil, false) : nil
        granted = unread == nil && preferences.string(for: Key.consent) == "granted"
        if unread != nil { return }
        if granted {
            visitor = secrets.string(for: Key.visitorID).flatMap(UUID.init)
        } else {
            // The Keychain survived app deletion, but consent did not: without consent the value is not stored.
            secrets.set(nil, for: Key.visitorID)
        }
    }

    /// This device's anonymous visitor. Needed by the consent record; `nil` means the visitor has no id yet.
    var visitorID: UUID? {
        readStored()
        return visitor
    }

    var consent: Bool {
        readStored()
        return granted
    }

    /// After a launch before the first unlock: reads what `init` could not, as soon as it can be read.
    private func readStored() {
        guard let decided = unread, !secrets.isLocked else { return }
        unread = nil
        granted = decided.consent ?? (preferences.string(for: Key.consent) == "granted")
        if decided.consent != nil { preferences.set(granted ? "granted" : "denied", for: Key.consent) }
        if decided.erased || decided.consent == false {
            secrets.set(nil, for: Key.visitorID)
        } else if granted {
            visitor = secrets.string(for: Key.visitorID).flatMap(UUID.init)
        }
    }

    var isIdentified: Bool { provider != nil }

    /// The consent decision as stored: readable without waiting for the actor.
    nonisolated var storedConsent: Bool { preferences.string(for: Key.consent) == "granted" }

    /// Logout, in the same step as the call: the stored `visitorId` does not wait for the command queue, so an app
    /// killed right after logout does not resume the previous person's conversation.
    nonisolated func eraseStoredVisitor() { secrets.set(nil, for: Key.visitorID) }

    /// The visitor is known without a network call: signed in, or anonymous with a `visitorId`.
    var isKnown: Bool { provider != nil || visitorID != nil }

    /// The visitor already answered the storage question: the consent banner is no longer needed.
    var consentDecided: Bool { preferences.string(for: Key.consent) != nil }

    /// Decline or withdrawal removes `visitorId` from disk; in memory it lives until the end of the launch.
    func setConsent(_ granted: Bool) {
        readStored()
        self.granted = granted
        preferences.set(granted ? "granted" : "denied", for: Key.consent)
        guard unread == nil else {
            unread?.consent = granted
            // Tried at once, the process may end before the unlock; repeated by `readStored`.
            if !granted { secrets.set(nil, for: Key.visitorID) }
            return
        }
        secrets.set(granted ? visitor?.uuidString.lowercased() : nil, for: Key.visitorID)
    }

    /// The caller closes the anonymous socket before this call: a message sent during the transfer
    /// would stay with the anonymous visitor. The merge itself happens on the next token request.
    func identify(_ provider: @escaping TokenProvider) {
        self.provider = provider
        cached = nil
        epoch += 1
    }

    /// The next anonymous visitor gets a new `visitorId`: otherwise their history would merge with the previous
    /// person.
    func logout() {
        provider = nil
        cached = nil
        epoch += 1
        mergeRefused = false
        forgetVisitor()
    }

    /// Token for the socket. `fresh` means do not take it from memory: renewal and gateway refusal.
    /// Throws `AuthRefusal` (final) or `APIError` (retry after a pause).
    func token(fresh: Bool = false) async throws -> String {
        // A minute of margin: the token must not expire between issue and SETUP.
        if !fresh, let cached, cached.expiresAt.map({ $0.timeIntervalSince(now()) > 60 }) ?? true { return cached.token }
        let started = epoch
        let token: String
        if let provider { token = try await identifiedToken(provider, started) } else { token = try await anonymousToken() }
        try stillCurrent(started)
        cached = (token, JWTClaims(token: token)?.expiresAt)
        return token
    }

    /// After every await: `identify` or `logout` may have run while the request was in flight.
    private func stillCurrent(_ started: Int) throws {
        guard started == epoch else { throw APIError.unavailable("visitor changed while the token request was in flight") }
    }

    // MARK: Anonymous

    private func anonymousToken() async throws -> String {
        readStored()
        // A new visitor here would replace the stored one.
        guard unread == nil else { throw APIError.unavailable("the device has not been unlocked yet") }
        let id = visitor ?? UUID()
        if visitor == nil {
            visitor = id
            if consent { secrets.set(id.uuidString.lowercased(), for: Key.visitorID) }
        }
        do {
            return try await api.anonToken(appID: appID, visitorID: id)
        } catch APIError.refused(_, _, let message) {
            switch message {
            case "Domain not allowed": throw AuthRefusal.domainNotAllowed
            case "Anonymous access is not available": throw AuthRefusal.signInRequired
            default: throw AuthRefusal.unavailable
            }
        }
    }

    // MARK: Signed in

    private func identifiedToken(_ provider: @escaping TokenProvider, _ started: Int) async throws -> String {
        var token = try await appToken(provider)
        try stillCurrent(started)
        guard consent, !mergeRefused, let anonymous = visitorID else { return token }

        // Sign-in over an anonymous visitor. The anonymous token is reissued with the same `visitorId`: the old one
        // may be stale.
        let anonToken: String
        do { anonToken = try await api.anonToken(appID: appID, visitorID: anonymous) } catch APIError.refused {
            try stillCurrent(started)
            mergeRefused = true // organization without anonymous access: nothing to merge
            return token
        }
        try stillCurrent(started)
        do {
            do {
                _ = try await api.mergeAnonymous(appID: appID, token: token, anonToken: anonToken)
            } catch APIError.refused(401, "token_stale", _) {
                token = try await appToken(provider)
                try stillCurrent(started)
                _ = try await api.mergeAnonymous(appID: appID, token: token, anonToken: anonToken)
            }
            // The merge happened on the server, whoever the visitor is now: this anonymous visitor no longer exists.
            // Otherwise the next signed-in user would get the same history a second time. A new anonymous visitor is
            // left alone.
            if visitorID == anonymous { forgetVisitor() }
            try stillCurrent(started)
        } catch APIError.refused {
            try stillCurrent(started)
            // Sign-in without merge does not block the socket: the gateway itself rejects a bad token.
            mergeRefused = true
        }
        return token
    }

    private func appToken(_ provider: @escaping TokenProvider) async throws -> String {
        // The closure may ignore cancellation or never return, so it is not awaited directly. The first of an answer, the
        // time limit and this task's cancellation ends the wait; a later answer has nobody to go to.
        let (answers, feed) = AsyncStream.makeStream(of: String?.self)
        let asking = Task {
            feed.yield(try? await provider())
            feed.finish()
        }
        let limit = Task { [sleep] in
            await sleep(Self.providerLimit)
            feed.finish()
        }
        defer {
            asking.cancel()
            limit.cancel()
        }
        var answer = answers.makeAsyncIterator()
        guard let token = await answer.next() ?? nil, !token.isEmpty else {
            throw APIError.unavailable("identify returned no token")
        }
        return token
    }

    private func forgetVisitor() {
        readStored()
        visitor = nil
        unread?.erased = true
        secrets.set(nil, for: Key.visitorID)
    }
}
