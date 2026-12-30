import Foundation
#if canImport(UIKit)
import UIKit
import UserNotifications
#endif

/// The SDK entry point. Call everything from the main thread.
///
/// The SDK draws nothing over your app and keeps no connection open while the chat is off screen.
@MainActor
public enum TruSend {
    public struct Options: Sendable {
        /// Chat interface language, a BCP 47 tag. `nil` follows the language settings of the
        /// Portal: the device languages, unless a fixed one is chosen there.
        public var locale: String?
        public var theme: Theme

        public init(locale: String? = nil, theme: Theme = .system) {
            self.locale = locale
            self.theme = theme
        }
    }

    public enum Theme: Sendable { case system, light, dark }

    public enum LogLevel: Int, Comparable, Sendable {
        case off, error, info, debug

        public static func < (a: LogLevel, b: LogLevel) -> Bool { a.rawValue < b.rawValue }
    }

    /// A log record. It never contains tokens, message text or email addresses.
    public struct LogEntry: Sendable {
        public let date: Date
        public let level: LogLevel
        public let message: String
    }

    static let log = Log()
    static var core: Core?

    /// Call once at app launch. For a visitor who has not had a conversation on this device it makes no network
    /// requests until the chat is opened. When there already was a conversation and the visitor is known, launch,
    /// `identify` and return to the foreground (at most once every 5 minutes) update `unreadCount`: the SDK requests
    /// the organization config and a token (this calls your `identify` closure), opens a connection, asks for the
    /// unread count, registers the device for push and closes the connection. If the removal of the push installation
    /// did not reach the server at `logout`, it is also sent again at launch.
    public static func configure(appId: String, options: Options = .init()) {
        guard core?.appID != appId else { return }
        core?.shutdown()
        core = Core(appID: appId, options: options, log: log)
        core?.hideNotifications = hideNotifications
    }

    /// The user signed in to your app. The closure returns a token issued by your backend; the SDK calls it
    /// again before the token expires. `nil` or a thrown error means there is no token right now: the user
    /// stays signed in.
    public static func identify(_ token: @escaping @Sendable () async throws -> String?) {
        configured("identify")?.identify(token)
    }

    /// The user signed out. The next anonymous visitor will not see their conversations.
    public static func logout() {
        configured("logout")?.logout()
    }

    /// The app screen the visitor is writing from. The agent sees it next to the message.
    public static func setScreen(_ name: String?) { configured("setScreen")?.setScreen(name) }

    /// Consent to storage. Without it the visitor starts from scratch after every app relaunch.
    public static func setConsent(_ granted: Bool) { configured("setConsent")?.setConsent(granted) }

    public static var unreadCount: Int { core?.unreadCount ?? 0 }
    public static var onUnreadCountChange: (@MainActor @Sendable (Int) -> Void)?

    // MARK: Push

    /// The previous person's delivered notifications do not stay in Notification Center for the next one.
    static func hideNotifications() {
        #if canImport(UIKit)
        UNUserNotificationCenter.current().getDeliveredNotifications { delivered in
            let own = delivered.filter { isTruSendPush($0.request.content.userInfo) }.map(\.request.identifier)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: own)
        }
        #endif
    }

    /// The device token from `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`. Your app asks
    /// for the notification permission. `nil` means there is no token anymore: this device stops receiving
    /// notifications.
    public static func setPushToken(_ deviceToken: Data?) {
        configured("setPushToken")?.setPushToken(deviceToken.map { $0.map { String(format: "%02x", $0) }.joined() })
    }

    /// The notification was sent by TruSend. The SDK does not touch your app's other notifications.
    public nonisolated static func isTruSendPush(_ userInfo: [AnyHashable: Any]) -> Bool {
        PushPayload(userInfo) != nil
    }

    /// A notification arrived while the app is in the foreground (`userNotificationCenter(_:willPresent:)`):
    /// updates `unreadCount`. Whether to show it as a banner is your app's decision. Notifications that are
    /// not from TruSend are ignored.
    public static func handlePushReceived(_ userInfo: [AnyHashable: Any]) {
        guard let payload = PushPayload(userInfo) else { return }
        configured("handlePushReceived")?.pushReceived(payload)
    }

    /// A link tapped in the chat. Return `true` if your app opened it; otherwise the SDK opens the browser.
    public static var onOpenURL: (@Sendable (URL) async -> Bool)?

    // MARK: Cart

    /// A product from a card in the chat that the visitor adds to the cart.
    public struct CartItem: Sendable {
        public let productRef: String
        /// The product variant. Today it is a Shopify GID, but the SDK passes it through as is: do not
        /// validate its format.
        public let variantId: String
        public let title: String
        public let url: URL?
        public let quantity: Int
    }

    public enum CartResult: Sendable {
        case added
        /// The product was not added. The text is shown under the product; without it the SDK shows its own
        /// generic text in the chat language.
        case failed(String? = nil)
    }

    /// The "Add to cart" button on products in the chat: your app adds the product, the SDK does not know your
    /// cart. The button is busy while the handler runs. Without a handler the product shows an "Open" button.
    public static var onAddToCart: (@Sendable (CartItem) async -> CartResult)?

    /// Your app's cart, when it is a Shopify cart of the store connected to the organization: pass its
    /// identifier (`gid://shopify/Cart/…?key=…`) after every cart change; `nil` means there is no cart. The AI
    /// agent and human agents answer from its actual contents. The identifier is a secret: the SDK keeps it in
    /// memory and never writes it to the log or to disk.
    public static func setShopifyCart(_ cartId: String?) { configured("setShopifyCart")?.setShopifyCart(cartId) }

    public static var logLevel: LogLevel {
        get { log.level }
        set { log.level = newValue }
    }

    public static var onLog: (@Sendable (LogEntry) -> Void)? {
        get { log.sink }
        set { log.sink = newValue }
    }

    #if canImport(UIKit)
    /// The chat screen for your own navigation or SwiftUI. `nil` means `configure` was not called or the server
    /// has already refused this client (the SDK version is disabled, or the SDK is not on the plan). A refusal
    /// is known only after the config response: the first screen after launch is created without the check,
    /// `present` waits for it.
    public static func makeChatViewController() -> UIViewController? {
        guard let core = configured("makeChatViewController") else { return nil }
        if let reason = core.clientRefusal {
            log(.error, "makeChatViewController: chat not opened, the server refused this client (\(Optional(reason).loggedCode))")
            return nil
        }
        return ChatViewController(core)
    }

    /// Shows the chat over `viewController`. If the server refused this client, the chat does not open and the
    /// reason goes to the log. Opens Home: a new conversation, the conversation list and the Help Center. A visitor
    /// who closed it in a conversation less than 30 minutes ago returns to the chat, with Home one step back.
    /// `makeChatViewController` goes straight to the chat.
    public static func present(from viewController: UIViewController) {
        guard let core = configured("present") else { return }
        Task { @MainActor in
            guard await core.chatAllowed() else {
                return log(.error, "present: chat not opened, the server refused this client (\(core.clientRefusal.loggedCode))")
            }
            viewController.present(sheet(core, chat: core.returnsToChat ? ChatViewController(core) : nil), animated: true)
        }
    }

    /// Home, and over it the conversation if there is one to open: "back" leads to the conversation list and the Help
    /// Center.
    @MainActor static func sheet(_ core: Core, chat: ChatViewController?) -> UINavigationController {
        let home = HomeViewController(core)
        let navigation = UINavigationController(rootViewController: home)
        if let chat {
            home.loadViewIfNeeded()
            navigation.viewControllers = [home, chat]
        }
        navigation.modalPresentationStyle = .pageSheet
        return navigation
    }

    /// The visitor tapped a notification (`userNotificationCenter(_:didReceive:)`). A reply in a conversation
    /// opens that conversation over `viewController`; a test notification from the Portal or a notification
    /// that is not from TruSend opens nothing. The SDK does not trust the notification payload: the
    /// conversation opens only if the server returns it for the current visitor.
    public static func handlePushTap(_ userInfo: [AnyHashable: Any], from viewController: UIViewController) {
        guard let payload = PushPayload(userInfo), let core = configured("handlePushTap"), let chatID = core.pushTapped(payload) else { return }
        Task { @MainActor in
            guard await core.chatAllowed() else {
                return log(.error, "handlePushTap: chat not opened, the server refused this client (\(core.clientRefusal.loggedCode))")
            }
            var top = viewController
            while let presented = top.presentedViewController { top = presented }
            let chat = ChatViewController(core)
            chat.pushedChatID = chatID
            // The SDK is already on screen: the conversation goes into its navigation, not into a second sheet.
            if let navigation = top as? UINavigationController, navigation.viewControllers.first is HomeScreen || navigation.viewControllers.first is ChatViewController {
                if (navigation.topViewController as? ChatViewController)?.chatID != chatID { navigation.pushViewController(chat, animated: true) }
                return
            }
            top.present(sheet(core, chat: chat), animated: true)
        }
    }
    #endif

    private static func configured(_ call: String) -> Core? {
        if core == nil { log(.error, "\(call): call TruSend.configure(appId:) first") }
        return core
    }
}
