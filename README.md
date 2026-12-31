# TruSend iOS SDK

Native customer support chat for iOS apps: the TruSend AI agent and your team in one conversation,
with a Help Center, attachments and push notifications. The interface is native UIKit, not a web
view.

- iOS 15 or later
- Xcode 16 or later (Swift 6 toolchain)
- No third-party dependencies
- 30 interface languages, light and dark themes
- Ships a privacy manifest (`PrivacyInfo.xcprivacy`); the SDK does no tracking

## Installation

In Xcode choose **File → Add Package Dependencies…** and enter:

```
https://github.com/TruSend/trusend-ios
```

Or in `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/TruSend/trusend-ios", from: "0.1.7"),
],
targets: [
    .target(name: "YourApp", dependencies: [.product(name: "TruSendSDK", package: "trusend-ios")]),
]
```

## Before you start

1. Take your **App ID** from the TruSend Portal: **Settings → Messenger Nerv → Install**.
2. Allow your app: on the same page choose **Mobile app** and add your bundle ID, for example
   `com.acme.Shop`, under **Mobile apps**.
3. Add usage descriptions to your `Info.plist`:
   - `NSCameraUsageDescription` — without it the attachment menu has no Camera item
   - `NSPhotoLibraryAddUsageDescription` — needed for "Save Image" in the image viewer

   Picking photos uses the system picker and asks for no permission.

Two things that stop the chat from opening, both reported in the [log](#options-and-logging):

- **Plan.** The mobile SDK is part of the paid plans. On an organization without one the chat does
  not open and the log says `the server refused this client (PLAN)`.
- **Another bundle ID.** A debug or test build with its own bundle ID (`com.acme.Shop.debug`) is a
  different app. Add it the same way, or allow it under **Apps where the chat was refused**, where
  it appears after the first attempt.

## Quick start

```swift
import TruSendSDK

// Once at app launch. For a new visitor makes no network requests until the chat is opened.
TruSend.configure(appId: "your-app-id")

// From a button in your app.
TruSend.present(from: viewController)
```

`present` opens Home: a new conversation, the list of conversations and the Help Center. To embed
the chat screen into your own navigation, use `TruSend.makeChatViewController()`.

In SwiftUI:

```swift
Button("Contact support") {
    let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    if let root = scene?.keyWindow?.rootViewController { TruSend.present(from: root) }
}
```

All calls are made from the main thread.

When a known visitor already had a conversation, the SDK updates the unread counter without the
chat: at launch (this needs storage consent), after `identify` and when the app returns to the
foreground, at most once in 5 minutes. It loads the organization settings, gets a token (your
`identify` closure is called), opens a short connection and registers the installation. If the
removal of a signed-out visitor's installation did not reach the server, it is sent again at launch,
on return to the foreground and when the network appears. `setConsent`, and `setPushToken` with a
new token for a registered installation, also send a request without waiting for the chat.

## Signed-in users

Without `identify` the visitor is anonymous. When a user signs in to your app, pass a closure that
returns a token issued by **your backend**. The SDK calls it again before the token expires.

```swift
TruSend.identify {
    try await yourBackend.fetchSupportToken()
}

// When the user signs out:
TruSend.logout()
```

The token is the same JWT your backend issues for the TruSend web widget: HS256, signed with your
organization secret, with the claims `app_id`, `sub` (your user ID), `exp` (at most 24 hours ahead)
and `iat` (not older than an hour). Never sign tokens in the app: the secret must stay on your
server.

With storage consent given, conversations started anonymously are attached to the user at the first
`identify`.

When one person signs out and another signs in, call `logout()` before the second `identify`:
without it the SDK treats both as the same person changing accounts. `logout()` closes the chat's
own sheets, removes the visitor's files and delivered notifications, and stops push notifications
for that person. The storage consent decision and the Shopify cart passed with `setShopifyCart`
belong to the device and the app, so they stay: pass `nil` if the cart is the user's.

## Unread counter

```swift
TruSend.onUnreadCountChange = { count in
    supportButton.badge = count
}
let current = TruSend.unreadCount
```

## Push notifications

The SDK works with APNs device tokens directly. Your app stays in control: it asks for the
notification permission, registers for remote notifications and owns the
`UNUserNotificationCenter` delegate.

```swift
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        TruSend.configure(appId: "your-app-id")
        // Before launch finishes, or the tap that launched the app is lost.
        UNUserNotificationCenter.current().delegate = self
        application.registerForRemoteNotifications()
        return true
    }

    func application(_ application: UIApplication,
                     didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        TruSend.setPushToken(deviceToken)
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let userInfo = notification.request.content.userInfo
        if TruSend.isTruSendPush(userInfo) { TruSend.handlePushReceived(userInfo) }
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let userInfo = response.notification.request.content.userInfo
        DispatchQueue.main.async {
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            if TruSend.isTruSendPush(userInfo), let root = scene?.keyWindow?.rootViewController {
                TruSend.handlePushTap(userInfo, from: root)
            }
        }
        completionHandler()
    }
}
```

In the Swift 6 language mode declare the conformance as
`@preconcurrency UNUserNotificationCenterDelegate`.

What you need:

- The **Push Notifications** capability on your app target
- An APNs key (`.p8`) with its Key ID and Team ID, uploaded in the TruSend Portal: **Settings →
  Messenger Nerv → Install → Mobile app**, then **Set up push** next to your app. **Send test push**
  checks it

Notifications that are not from TruSend are never touched by the SDK. No notification extension is
required.

Things to know:

- **Token.** Call `setPushToken` on every launch, the same way you call
  `registerForRemoteNotifications`: an unchanged token makes no request. Pass `nil` only when your
  app turns notifications off itself (`unregisterForRemoteNotifications`): the device stops
  receiving them. Do not pass `nil` from `didFailToRegisterForRemoteNotificationsWithError`: the
  previous token is still valid.
- **Tap that launches the app.** `handlePushTap` presents the conversation as a sheet over the
  view controller you pass, with Home under it. If your root screen appears later (a splash
  screen, a sign-in), keep `userInfo` and call `handlePushTap` once the screen is there.
- **Unread counter.** `unreadCount` and `onUnreadCountChange` also change while the chat is
  closed: from a notification passed to `handlePushReceived` or `handlePushTap`, at launch and on
  return to the foreground. The app icon badge is yours: TruSend never sets it. If you keep your
  own number there, add `TruSend.unreadCount` to it.
- **In the foreground.** What `willPresent` returns is your decision. While the visitor is
  connected, that is while an SDK screen is open, TruSend holds the notification back, and it is
  not sent at all if the reply is read meanwhile.
- **Text and language.** By default a notification does not carry the reply text, only a short
  line such as "You have a new message": showing the text is a setting of your TruSend
  organization. The line is in the language from `Options.locale` or, without it, the first
  preferred language of the device, when it is English, German, Spanish, French or Russian;
  otherwise in your organization's fallback language or in English.
- **Environment.** The SDK tells TruSend which APNs environment the build uses: sandbox for a
  build run from Xcode, production for TestFlight, App Store and Ad Hoc. There is nothing to set
  in the app.
- **Firebase Messaging, OneSignal and similar SDKs.** TruSend needs the APNs token, the `Data`
  from `didRegisterForRemoteNotificationsWithDeviceToken`, not an FCM registration token. Give it
  to both: `Messaging.messaging().apnsToken = deviceToken` and `TruSend.setPushToken(deviceToken)`.
  If such an SDK replaces the delegate methods, make sure your `willPresent` and `didReceive` are
  still called.
- **Other TruSend notifications.** A test notification opens only the app. A notification of a
  type this SDK version does not know is still recognised by `isTruSendPush`, and the SDK does
  nothing with it.

Each time the SDK connects, it registers the app installation under a random identifier, also when
your app does not use push notifications: a token you pass later then works without waiting for the
chat. The identifier is kept in the Keychain whatever the storage consent: it is what lets the SDK
stop the notifications again. A new one is made for every visitor and after the app is reinstalled,
so it does not connect the person who signed out with the next one, and it is not tied to the device.

## What opens

`present` opens Home: the greeting, Help Center search, the latest conversations and conversation
starters. The chat, the list of all conversations and the articles open from it. A visitor who closed
it in a conversation less than 30 minutes ago returns to the chat; after a restart of the app, only
with storage consent.

The TruSend Portal decides whether the Help Center and the search are shown. An article written in
HTML is shown without scripts, and its links go to `TruSend.onOpenURL` like any other.

## Look and language

Colors, the light or dark theme, the greeting and the working hours come from the TruSend Portal and
change without a release of your app. The language follows the Portal too. To choose either in the
app, pass `locale` or `theme` to `configure`, see [Options and logging](#options-and-logging).

## Attachments

Visitors send photos, videos and documents up to 50 MB. Location and other metadata are removed from
photos, and the location from videos.

## Proactive messages

Triggers you set up in the TruSend Portal work in the app too, with storage consent only: without it
the SDK does not even ask for them. The SDK draws nothing over your app, so a trigger is chosen when
the visitor opens the chat, one per opening: a message in an empty conversation or a contact form.

| In the Portal | In an app |
| ------------- | --------- |
| First visit, returning visit | the first launch of the app and the next ones |
| Time on site | how long the app has been on screen since its launch |
| Business hours | whether your team is available |
| Conditions | device type, operating system (`iOS`), device language and region, number of visits, whether the visitor has written before or is signed in, day of the week |

A trigger of another type, with another condition or another action, such as a banner, never fires in
an app. With `TruSend.logLevel = .debug` the log lists the ones that were skipped and why.

## App context

Tell the agent which screen the visitor is writing from:

```swift
TruSend.setScreen("Checkout")
```

## Links

By default links from the chat open in the browser. To route them inside your app:

```swift
TruSend.onOpenURL = { url in
    // The address comes from a message, not from your app: route only what you recognize.
    guard url.host == "shop.example.com" else { return false }   // false: the SDK opens it in the browser
    return await router.open(url)
}
```

The handler receives `http`, `https`, `mailto` and `tel` addresses; anything else is dropped before
it. A link is written by an agent, the AI or your Help Center, and may quote text a visitor sent:
do not hand it to a router that runs actions (payments, account changes, deep links with
parameters) without checking where it leads. When the text of a link names one site and its address
leads to another, or to a phone number or a mailbox elsewhere, the chat shows the real address next
to the text.

## Cart

Product cards in the chat show an "Add to cart" button when you provide a handler:

```swift
TruSend.onAddToCart = { item in
    await cart.add(variant: item.variantId, quantity: item.quantity) ? .added : .failed()
}
```

The item comes from a card in the conversation. Look the variant up in your own catalog and take
the price from there, as you would for any request from outside the app.

If your app uses a Shopify cart of the store connected to your organization, pass its identifier
after every cart change so that answers reflect its real contents:

```swift
TruSend.setShopifyCart(cart.id)   // nil when there is no cart
```

## Storage consent

Until consent is given, the SDK keeps the visitor only in memory: after an app relaunch an
anonymous visitor starts from scratch. If consent is enabled for your organization, the SDK asks
for it in the chat. If your app has already collected consent, pass it on:

```swift
TruSend.setConsent(true)
```

## Options and logging

```swift
TruSend.configure(appId: "your-app-id", options: .init(locale: "de", theme: .dark))

TruSend.logLevel = .debug          // .off, .error (default), .info, .debug
TruSend.onLog = { entry in print(entry.level, entry.message) }
```

Log records never contain tokens, message text or email addresses.

## Data the SDK handles

The support conversation, an anonymous visitor ID or your user ID, the screen name from `setScreen`,
the OS version, app version and device model sent along with a message, and a random installation
ID, sent with the bundle ID, app version and language each time the SDK connects. If you call
`setPushToken`, the APNs device token goes with it. The SDK also sends what the visitor enters in
forms (email, phone and other fields your organization asks for), Help Center searches and questions
to the AI, article views and ratings, and events of the proactive messages shown.

The anonymous visitor ID is stored in the Keychain, and only with consent. Also only with consent,
`UserDefaults` keeps the choice of the message sound and of translation, the record of proactive
messages shown, the fact that the visitor had a conversation, when it was last open, and which AI
answers were rated. The
consent decision itself is always kept. The installation ID is stored in the Keychain in any case, see
[Push notifications](#push-notifications). The Keychain also holds a mark with no data about the
visitor, which the SDK never erases: it tells a device that is still locked from an empty Keychain. What the SDK keeps is kept per `appId`, except the sound choice. This is declared
in the bundled privacy manifest.

Photos from the gallery and the camera, and JPEG, HEIC and TIFF photos picked in Files, are sent
without their metadata (location, camera, date). Videos are sent without the location. Other files
are sent as they are.

When something fails inside the SDK or its server answers with an error, the SDK sends TruSend a
short report: what failed (an internal name, an HTTP status or an error code), the SDK version, the
OS version, the device model, your App ID and whether the app is a debug build. It names no visitor
and no installation, carries nothing the visitor wrote, and neither the IP address nor a location is
stored with it. A lost connection is not reported, crashes are not caught, and your app's own crash
reporting is not touched. If consent is enabled for your organization, reports wait for the visitor's
answer; after a refusal, by the visitor or by `setConsent(false)`, none are sent. The reports are kept
by Sentry in the EU, one of the [subprocessors](https://trusend.ai/subprocessors) of TruSend. To turn
them off, switch off **Send widget error reports** in the TruSend Portal: it covers the web widget and
the apps.

Images, files and Help Center articles are loaded without cookies and without a disk cache. A file the
visitor opened or picked to send stays in the app's temporary folder until the visitor changes, the
next `configure`, or the system cleans it. An article may embed pictures from other sites, and those sites then see the request.

## React Native and Flutter

There are no ready-made packages for them yet. A small bridge is enough, and working examples are
in the repository:

- [React Native](Docs/react-native.md)
- [Flutter](Docs/flutter.md)

## App Store privacy answers

What to declare under **App Privacy** in App Store Connect and what to mention in your privacy
policy: [Docs/app-privacy.md](Docs/app-privacy.md).

## Versions

The package follows semantic versioning; until 1.0 a minor version may change the API. An update
reaches your users only when you ship a new version of your app, so [CHANGELOG.md](CHANGELOG.md)
marks the fixes worth taking soon. Fixes come out in the newest version only.

## Help

Questions and problems: open an issue here or write to [support@trusend.ai](mailto:support@trusend.ai).
Do not put App IDs, tokens or conversations of your customers into an issue. For a vulnerability see
[SECURITY.md](SECURITY.md).

## License

MIT, see [LICENSE](LICENSE).
