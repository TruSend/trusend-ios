import Foundation

/// App installation for push. Native client spec, section 13 and the server contract.
///
/// `sdk.device.register` goes after every SETUP and binds the installation to the connection's visitor.
/// Without a socket the token is changed by `POST /public/sdk/device/update`; with `token: null` it also removes
/// the installation on logout.
@MainActor
final class PushDevice {
    private enum Key {
        static let installationID = "installationId"
        /// What the server knows about the installation: the token; empty string — bound without a token, or
        /// registration went out and no response came; no value — no record.
        static let registered = "pushRegistered"
        /// Logout did not reach the server: the installation is still bound to the previous visitor.
        static let unbind = "pushUnbind"
    }

    private let appID: String
    private let api: PublicAPI
    private let secrets: any KeyValueStore
    private let log: Log
    private let bundleID: String
    private let locale: String?
    private let environment: String
    /// APNs token in hex. A property of the device, not the visitor: survives a visitor change. Before the first
    /// `setPushToken` of a launch — the one the server already knows: otherwise registration after SETUP would erase
    /// it.
    private var token: String?
    /// Grows on visitor change: a response to the previous session's request does not touch the state.
    private var epoch = 0
    /// Installation UUID. Kept in Keychain; never goes into URLs, the log or responses.
    private lazy var installationID: String = {
        if let known = secrets.string(for: Key.installationID) { return known }
        let fresh = UUID().uuidString.lowercased()
        secrets.set(fresh, for: Key.installationID)
        return fresh
    }()

    init(
        appID: String, api: PublicAPI, secrets: any KeyValueStore, log: Log,
        bundleID: String, locale: String?, environment: String = APNsEnvironment.current
    ) {
        (self.appID, self.api, self.secrets, self.log) = (appID, api, secrets, log)
        (self.bundleID, self.locale, self.environment) = (bundleID, locale, environment)
        token = secrets.string(for: Key.registered).flatMap { $0.isEmpty ? nil : $0 }
    }

    private var registered: String? { secrets.string(for: Key.registered) }
    var unbindPending: Bool { secrets.string(for: Key.unbind) != nil }

    func visitorChanged() { epoch += 1 }

    /// A new token from the app. With a live socket — registration on it; without a socket — `device/update`, and only
    /// if the installation already exists on the server: this request cannot create it, the token will go with the
    /// next SETUP. Until logout reaches the server the installation is still the previous visitor's: they do not get
    /// the new token.
    func setToken(_ new: String?, live connection: RSocketConnection?) {
        guard new != token else { return }
        token = new
        if let connection {
            Task { await register(on: connection) }
        } else if registered != nil, !unbindPending {
            Task { await update(new) }
        }
    }

    /// After SETUP: the installation is bound to this connection's visitor. `token` may be `null`:
    /// the binding is needed even before notification permission.
    func register(on connection: RSocketConnection) async {
        guard !bundleID.isEmpty else { return }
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
            guard fields["success"] as? Bool == true else {
                return log(.error, "push device not registered: \(fields["message"] as? String ?? "refused")")
            }
        } catch {
            return log(.info, "push device not registered: request failed")
        }
        guard started == epoch else { return }
        secrets.set(sent ?? "", for: Key.registered)
        // The installation moved to this connection's visitor: unbinding the previous one is no longer needed.
        secrets.set(nil, for: Key.unbind)
        log(.info, "push device registered, token \(sent == nil ? "not sent" : "sent"), \(environment)")
    }

    /// Logout: the installation is removed on the server. The caller waits for the request to end and only then opens
    /// the socket: otherwise the removal could arrive after the next visitor's registration.
    func unbind() async {
        guard registered != nil || unbindPending else { return }
        secrets.set("1", for: Key.unbind)
        await flushUnbind()
    }

    /// Retry of a logout that did not reach the server: at the next launch.
    func flushUnbind() async {
        guard unbindPending else { return }
        guard await post(nil) else { return log(.info, "push device not unlinked: request failed, will retry on next launch") }
        secrets.set(nil, for: Key.registered)
        secrets.set(nil, for: Key.unbind)
        log(.info, "push device unlinked")
    }

    private func update(_ new: String?) async {
        let started = epoch
        guard await post(new), started == epoch else { return }
        // `token: null` removes the installation entirely.
        secrets.set(new, for: Key.registered)
        log(.info, new == nil ? "push device removed: no token anymore" : "device token updated")
    }

    private func post(_ token: String?) async -> Bool {
        (try? await api.deviceUpdate(appID: appID, installationID: installationID, token: token)) != nil
    }
}
