import Foundation

/// App installation for push. Native client spec, section 13 and the server contract.
///
/// `sdk.device.register` goes after every SETUP and binds the installation to the connection's visitor.
/// Without a socket the token is changed by `POST /public/sdk/device/update`; with `token: null` it also removes
/// the installation on logout. An installation belongs to one visitor: logout starts a new one, so its removal
/// never races the next person's registration, and the identifier does not connect the two.
///
/// The identifier is kept in the Keychain whatever the storage consent: it is what notifications the person
/// allowed need in order to be stopped again. Kept in memory only, every launch would leave one more installation
/// with the same token on the server, and every reply would arrive once per launch.
@MainActor
final class PushDevice {
    private enum Key {
        static let installationID = "installationId"
        /// What the server knows about the installation: the token; empty string — bound without a token, or
        /// registration went out and no response came; no value — no record.
        static let registered = "pushRegistered"
        /// Installations of visitors who logged out, not removed on the server yet: comma-separated.
        static let unbind = "pushUnbind"
        /// In `preferences`, which go away with the app while the Keychain stays: this install made the installation.
        static let installed = "pushInstalled"
    }

    private let appID: String
    private let api: PublicAPI
    private let secrets: any KeyValueStore
    private let preferences: any KeyValueStore
    private let log: Log
    private let bundleID: String
    private let locale: String?
    private let environment: String
    /// APNs token in hex. A property of the device, not the visitor: survives a visitor change. Before the first
    /// `setPushToken` of a launch — the one the server already knows: otherwise registration after SETUP would erase
    /// it. Lazy for a launch before the first unlock, when that one cannot be read yet.
    private lazy var token: String? = registered.flatMap { $0.isEmpty ? nil : $0 }
    /// Grows on visitor change: a response to the previous session's request does not touch the state.
    private(set) var epoch = 0
    /// From a visitor change until the previous person's sockets are closed: nothing is registered meanwhile, or a
    /// fresh installation would be bound to the person who is leaving.
    private var held = false
    private var flushing = false

    init(
        appID: String, api: PublicAPI, secrets: any KeyValueStore, preferences: any KeyValueStore, log: Log,
        bundleID: String, locale: String?, environment: String = APNsEnvironment.current
    ) {
        (self.appID, self.api, self.secrets, self.preferences, self.log) = (appID, api, secrets, preferences, log)
        (self.bundleID, self.locale, self.environment) = (bundleID, locale, environment)
        // Before the first unlock neither store can be read: the next launch decides.
        guard !secrets.isLocked else { return }
        // The Keychain survived app deletion: that installation belongs to the previous install. It is removed on the
        // server and this install starts its own, so the identifier does not outlive the app.
        if preferences.string(for: Key.installed) == nil, secrets.string(for: Key.installationID) != nil { visitorLeft() }
        _ = token
    }

    /// Installation UUID, made on first use. Never goes into URLs, the log or responses.
    private var installationID: String {
        if let known = secrets.string(for: Key.installationID) { return known }
        let fresh = UUID().uuidString.lowercased()
        secrets.set(fresh, for: Key.installationID)
        preferences.set("1", for: Key.installed)
        return fresh
    }

    private var registered: String? { secrets.string(for: Key.registered) }
    private var leaving: [String] { secrets.string(for: Key.unbind)?.split(separator: ",").map(String.init) ?? [] }
    var unbindPending: Bool { !leaving.isEmpty }

    func visitorChanged() {
        epoch += 1
        held = true
    }

    /// The previous person's sockets are closed: the next SETUP registers the device for whoever comes.
    func visitorArrived() { held = false }

    /// Logout, in the same step as the call: the installation the server may know goes to the removal list and the
    /// next visitor gets a new one. `flushUnbind` then removes it on the server.
    func visitorLeft() {
        // ponytail: the last 5 logouts that did not reach the server; older ones stay bound until their token dies.
        if registered != nil { secrets.set((leaving + [installationID]).suffix(5).joined(separator: ","), for: Key.unbind) }
        secrets.set(nil, for: Key.registered)
        secrets.set(nil, for: Key.installationID)
    }

    /// A new token from the app. With a live socket — registration on it; without a socket — `device/update`, and only
    /// if the installation already exists on the server: this request cannot create it, the token will go with the
    /// next SETUP. In the middle of a visitor change the token is only remembered.
    func setToken(_ new: String?, live connection: RSocketConnection?) {
        guard new != token else { return }
        token = new
        guard !held else { return }
        if let connection {
            Task { await register(on: connection) }
        } else if registered != nil {
            Task { await update(new) }
        }
    }

    /// After SETUP: the installation is bound to this connection's visitor. `token` may be `null`:
    /// the binding is needed even before notification permission. `visitor` is the `epoch` the connection was
    /// opened under, when the caller knows it: a connection of the previous person registers nothing.
    func register(on connection: RSocketConnection, visitor: Int? = nil) async {
        // A locked device cannot tell its installation yet: a new one would stay on the server unknown to anybody.
        guard !bundleID.isEmpty, !held, !secrets.isLocked, visitor ?? epoch == epoch else { return }
        let (started, sent) = (epoch, token)
        var body: [String: Any] = [
            "installationId": installationID, "platform": "IOS", "bundleId": String(bundleID.prefix(255)),
            "token": sent ?? NSNull(), "apnsEnvironment": environment,
        ]
        if let locale, !locale.isEmpty, locale.count <= 35 { body["locale"] = locale }
        if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String, !version.isEmpty {
            body["appVersion"] = String(version.prefix(100))
        }
        // Before the response: the server may have bound the installation even if the response is lost, and logout
        // must unbind it.
        if registered == nil { secrets.set("", for: Key.registered) }
        do {
            let reply = try await connection.request("sdk.device.register", JSONSerialization.data(withJSONObject: body))
            let fields = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any] ?? [:]
            // The server's free text does not go to the log.
            guard fields["success"] as? Bool == true else { return log(.error, "push device not registered: refused") }
        } catch {
            return log(.info, "push device not registered: request failed")
        }
        guard started == epoch else { return }
        secrets.set(sent ?? "", for: Key.registered)
        log(.info, "push device registered, token \(sent == nil ? "not sent" : "sent"), \(environment)")
    }

    /// Removes on the server the installations of visitors who logged out. Runs after logout, and again at launch,
    /// when the app returns to the screen and when the network appears: until it succeeds the previous visitor's
    /// notifications keep arriving.
    func flushUnbind() async {
        guard !flushing else { return }
        flushing = true
        defer { flushing = false }
        // The list is read again at every step: a logout during a request adds to it, and its own call returned above.
        while let installation = leaving.first {
            let sent = await post(nil, installation)
            // No answer: the rest would wait just as long, the next occasion retries them all.
            if sent == .later { return log(.info, "push device not unlinked: request failed, will retry") }
            let rest = leaving.filter { $0 != installation }
            secrets.set(rest.isEmpty ? nil : rest.joined(separator: ","), for: Key.unbind)
            // A request the server refuses for good is not repeated: it would hold the list forever.
            log(sent == .done ? .info : .error, sent == .done ? "push device unlinked" : "push device not unlinked: refused")
        }
    }

    private func update(_ new: String?) async {
        let (started, installation) = (epoch, installationID)
        guard await post(new, installation) == .done, started == epoch else { return }
        // `token: null` removes the installation entirely.
        secrets.set(new, for: Key.registered)
        log(.info, new == nil ? "push device removed: no token anymore" : "device token updated")
    }

    private enum Sent { case done, later, refused }

    private func post(_ token: String?, _ installation: String) async -> Sent {
        do {
            try await api.deviceUpdate(appID: appID, installationID: installation, token: token)
            return .done
        } catch APIError.refused(status: 400, reason: _, message: _) {
            // The contract's only final answer: the request itself is malformed. Any other 4xx comes from the edge
            // in front of the server and says nothing about the installation, so it is retried.
            // ponytail: an edge that refuses for good keeps the entry and the counter from notifications off; cap
            // the retries if that is ever seen.
            return .refused
        } catch {
            return .later
        }
    }
}
