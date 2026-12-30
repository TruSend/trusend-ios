# Flutter

There is no ready-made Flutter plugin yet. The chat is a native screen, so a method channel is
enough: Dart calls the SDK through it, and the SDK asks Dart for a token, a cart result or a link
decision the same way. The files are in [Examples/Flutter](../Examples/Flutter):

| File                   | Where it goes                 |
| ---------------------- | ----------------------------- |
| `TruSendBridge.swift`  | `ios/Runner`, the Runner target |
| `trusend.dart`         | `lib/`                        |

This page covers iOS. On Android the same `trusend.dart` talks to a Kotlin class: its file and setup are
in the [Android repository](https://github.com/TruSend/trusend-android/blob/main/docs/flutter.md).
Until you add it, call `TruSend` only when `Platform.isIOS`.

## Setup

1. Open `ios/Runner.xcworkspace` in Xcode and add the package to the **Runner** target:
   **File → Add Package Dependencies…**, `https://github.com/TruSend/trusend-ios`.
2. Set the deployment target to iOS 15 or later: in Xcode for the Runner target and in
   `ios/Podfile` (`platform :ios, '15.0'`).
3. Add `TruSendBridge.swift` to the Runner target and attach it in `AppDelegate.swift`.

   A project created with Flutter 3.41 or later, or migrated to the UIScene lifecycle:

   ```swift
   @main
   @objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
     func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
       GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
       TruSendBridge.attach(engineBridge.applicationRegistrar.messenger())
     }
   }
   ```

   An older project:

   ```swift
   @main
   @objc class AppDelegate: FlutterAppDelegate {
     override func application(_ application: UIApplication,
                               didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
       GeneratedPluginRegistrant.register(with: self)
       if let controller = window?.rootViewController as? FlutterViewController {
         TruSendBridge.attach(controller.binaryMessenger)
       }
       return super.application(application, didFinishLaunchingWithOptions: launchOptions)
     }
   }
   ```
4. Copy `trusend.dart` into `lib/`.
5. Do the steps from [Before you start](../README.md#before-you-start): the App ID, the app's host
   in **Allowed Domains** and the `Info.plist` usage descriptions.

## Use

```dart
import 'trusend.dart';

// Once at app start, after WidgetsFlutterBinding.ensureInitialized().
await TruSend.configure('your-app-id');

// From a button.
ElevatedButton(onPressed: TruSend.present, child: const Text('Contact support'));
```

Signed-in users, see [Signed-in users](../README.md#signed-in-users) for what the token is:

```dart
await TruSend.identify(() async {
  final response = await http.get(Uri.parse('https://api.example.com/support-token'), headers: authHeaders());
  return response.statusCode == 200 ? jsonDecode(response.body)['token'] as String : null;
});

// When the user signs out:
await TruSend.logout();
```

Unread counter:

```dart
TruSend.onUnreadCountChange = (count) => setState(() => unread = count);
final current = await TruSend.unreadCount();
```

Cart and links:

```dart
// The item comes from a card in the conversation: look the variant up in your own catalog.
await TruSend.setOnAddToCart((item) => cart.add(item['variantId'] as String, item['quantity'] as int));

// The address comes from a message, not from your app: route only what you recognize.
await TruSend.setOnOpenURL((url) async {
  if (url.host != 'shop.example.com') return false; // the SDK opens the browser
  router.go(url.path);
  return true;
});
```

The rest maps one to one: `setScreen`, `setConsent`, `setShopifyCart`.

## Push notifications

Push stays in native code, exactly as in [Push notifications](../README.md#push-notifications):
`AppDelegate` passes the APNs device token to `TruSend.setPushToken` and the notification to
`TruSend.handlePushReceived` and `TruSend.handlePushTap`. `FlutterAppDelegate` already implements
the notification delegate methods for plugins, so override them and call `super` after the TruSend
call.

A tap on a notification may start the app before Dart runs, and then the SDK is not configured yet. Configure
it at the start of `application(_:didFinishLaunchingWithOptions:)` as well, with the same App ID:

```swift
TruSend.configure(appId: "your-app-id")
```

The call from Dart then changes nothing: pass the language and the theme here, in `options`.

If `firebase_messaging` or another push plugin is installed, keep it and add the TruSend calls
next to its own. TruSend needs the APNs token, not an FCM registration token.

## What is not bridged

`makeChatViewController()` (the chat inside your own navigation) needs a platform view and is not
part of this example. Logging (`TruSend.logLevel`, `TruSend.onLog`) is set in native code.
