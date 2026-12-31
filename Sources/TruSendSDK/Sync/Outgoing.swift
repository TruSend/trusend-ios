import Foundation

/// A visitor's message that is not yet in the chat log. Native client spec, section 5.
struct OutgoingMessage: Equatable, Sendable {
    enum Destination: Hashable, Sendable {
        case chat(Int64)
        /// The visitor's first conversation: `chat.start`, idempotent.
        case first
        /// A new conversation: `chats.create`. The key is the new conversation screen: all its messages go to one
        /// chat.
        case new(UUID)
    }

    enum State: Equatable, Sendable {
        /// Queued or in flight. Without a connection it waits for one rather than failing.
        case sending
        /// The server accepted it; its event has not reached the log yet.
        case sent(pts: Int64)
        case failed(Failure)
    }

    enum Failure: Equatable, Sendable {
        /// The server refused. The code, if it named one: `SENSITIVE_DATA_DETECTED` and others.
        case refused(String?)
        /// `OPEN_DIALOGS_LIMIT_REACHED`: the open conversations limit.
        case conversationLimit
        /// Not sent while the server remembers `clientMessageId`: further retries only on a person's command.
        case expired

        /// Caused by the visitor or the network, not by the SDK or its server.
        var isExpected: Bool {
            if case .refused(let code) = self { code == "SENSITIVE_DATA_DETECTED" } else { true }
        }

        /// For the log.
        var logged: String {
            switch self {
            case .refused(let code): "refused, \(code.loggedCode)"
            case .conversationLimit: "conversation limit"
            case .expired: "expired"
            }
        }
    }

    /// `clientMessageId`: UUID v4, one per message, unchanged across retries.
    let id: String
    let destination: Destination
    /// The real chat. For the first message it appears after `chat.start` or `chats.create`.
    var chatID: Int64?
    let text: String
    var queuedAt: Date
    var state: State
    /// `replyToMessageId`: a reply to a message.
    var replyTo: Int64?
    /// `mediaId` of an uploaded and confirmed file.
    var mediaID: Int64?
    /// The trigger's proactive message the visitor is replying to: `proactiveTriggerId`, actions and context.
    var proactive: ProactiveSend?
}

/// The `app` object in `chat.send`: a snapshot of the host app. Sent in full with every send:
/// the received object replaces the snapshot on the server entirely.
struct AppContext: Encodable, Equatable, Sendable {
    var platform = "IOS"
    var osVersion: String?
    var appVersion: String?
    var sdkVersion: String? = SDKVersion.current
    var bundleId: String?
    var deviceModel: String?
    /// From `setScreen`.
    var screen: String?

    /// No UIKit: works in app extensions too.
    static func current(bundle: Bundle = .main) -> AppContext {
        var system = utsname()
        uname(&system)
        let model = withUnsafeBytes(of: &system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return AppContext(
            osVersion: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            appVersion: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            bundleId: bundle.bundleIdentifier, deviceModel: model)
    }

    /// The server rejects a field over the limit together with the whole message, so the excess is trimmed here.
    var wire: AppContext {
        func cut(_ value: String?, _ limit: Int) -> String? {
            guard var value else { return nil }
            while value.utf16.count > limit { value.removeLast() }
            return value
        }
        return AppContext(
            platform: platform, osVersion: cut(osVersion, 64), appVersion: cut(appVersion, 64), sdkVersion: cut(sdkVersion, 64),
            bundleId: cut(bundleId, 255), deviceModel: cut(deviceModel, 128), screen: cut(screen, 512))
    }
}

extension Optional where Wrapped == String {
    /// For the log: a refusal code as it came. Some routes put the code in `message`, others put free text there,
    /// and free text may echo what the visitor wrote: it never reaches the log.
    var loggedCode: String {
        guard let code = self, !code.isEmpty, code.count <= 64,
              code.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber || $0 == "_") }) else { return "no code" }
        return code
    }
}
