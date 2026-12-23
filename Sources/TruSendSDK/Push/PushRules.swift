import Foundation

/// TruSend notification: payload version 1 from the server contract. Native client spec, section 13.
/// On iOS the identifiers and `unread` are numbers, and the system shows the notification from `aps.alert`.
enum PushPayload: Equatable, Sendable {
    /// A reply in a conversation. `unread` is the unread count of this chat, not the total.
    case message(id: String, chatID: Int64, unread: Int?)
    /// A test from the Portal: there is no conversation behind it.
    case test(id: String)
    /// Ours but unfamiliar: a different `type` or `version`, a required field missing. Nothing is done with it.
    case unknown

    /// `nil`: the notification is not ours, the app handles it.
    init?(_ userInfo: [AnyHashable: Any]) {
        guard userInfo["source"] as? String == "TruSend" else { return nil }
        guard userInfo["version"] as? String == "1", let id = userInfo["notificationId"] as? String, !id.isEmpty else {
            self = .unknown
            return
        }
        switch userInfo["type"] as? String {
        case "test":
            self = .test(id: id)
        case "message":
            guard let chatID = (userInfo["chatId"] as? NSNumber)?.int64Value else {
                self = .unknown
                return
            }
            let unread = (userInfo["unread"] as? NSNumber)?.intValue
            self = .message(id: id, chatID: chatID, unread: unread.flatMap { $0 >= 0 ? $0 : nil })
        default:
            self = .unknown
        }
    }
}

/// The latest `notificationId`s. Single delivery is not guaranteed: a repeat is not processed a second time.
/// Kept in memory: after a restart the counts come from reconciliation anyway, not from the notification.
struct PushLedger {
    static let capacity = 100
    private var recent: [String] = []

    /// `true`: this notification has not been seen before.
    mutating func insert(_ id: String) -> Bool {
        guard !recent.contains(id) else { return false }
        recent.append(id)
        if recent.count > Self.capacity { recent.removeFirst() }
        return true
    }
}

/// `apnsEnvironment` for `sdk.device.register`: the SDK determines it from the build's `aps-environment` entitlement.
enum APNsEnvironment {
    static let current: String = {
        #if targetEnvironment(simulator)
        let simulator = true
        #else
        let simulator = false
        #endif
        let provision = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision").flatMap { try? Data(contentsOf: $0) }
        return resolve(provision: provision, simulator: simulator)
    }()

    /// A build from Xcode carries a development profile with `aps-environment = development`: that is `SANDBOX`.
    /// TestFlight and App Store have no profile in the bundle, Ad Hoc has the entitlement set to `production`:
    /// that is `PRODUCTION`.
    /// The simulator receives push only from the sandbox.
    static func resolve(provision: Data?, simulator: Bool) -> String {
        if simulator { return "SANDBOX" }
        // The profile is a signed envelope with a plist inside in plain text.
        guard let provision, let start = provision.range(of: Data("<?xml".utf8)),
              let end = provision.range(of: Data("</plist>".utf8), in: start.lowerBound..<provision.endIndex),
              let profile = try? PropertyListSerialization.propertyList(from: provision[start.lowerBound..<end.upperBound], format: nil) as? [String: Any],
              let entitlements = profile["Entitlements"] as? [String: Any]
        else { return "PRODUCTION" }
        return entitlements["aps-environment"] as? String == "development" ? "SANDBOX" : "PRODUCTION"
    }
}
