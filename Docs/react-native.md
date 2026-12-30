# React Native

There is no ready-made React Native package yet. The chat is a native screen, so a small native
module is enough: it calls the SDK and passes a few events to JavaScript. The files are in
[Examples/ReactNative](../Examples/ReactNative):

| File                   | Where it goes            |
| ---------------------- | ------------------------ |
| `TruSendModule.swift`  | your iOS app target      |
| `TruSendModule.m`      | your iOS app target      |
| `trusend.ts`           | your JavaScript sources  |

This page covers iOS. On Android the same `trusend.ts` talks to a Kotlin module: its file and setup are
in the [Android repository](https://github.com/TruSend/trusend-android/blob/main/docs/react-native.md).
Until you add it, call the module only when `Platform.OS === 'ios'`.

## Setup

1. Open `ios/<YourApp>.xcworkspace` in Xcode and add the package to the app target:
   **File → Add Package Dependencies…**, `https://github.com/TruSend/trusend-ios`.
2. Set the deployment target of the app to iOS 15 or later, in Xcode and in the `Podfile`
   (`platform :ios, '15.0'`).
3. Add `TruSendModule.swift` and `TruSendModule.m` to the app target. If Xcode offers to create a
   bridging header, accept. If `import React` does not compile in the Swift file, remove that line
   and put these into the bridging header instead:

   ```objc
   #import <React/RCTBridgeModule.h>
   #import <React/RCTEventEmitter.h>
   #import <React/RCTUtils.h>
   ```
4. Copy `trusend.ts` into your JavaScript sources.
5. Do the steps from [Before you start](../README.md#before-you-start): the App ID, the app's host
   in **Allowed Domains** and the `Info.plist` usage descriptions.

**Expo.** The SDK is native code, so Expo Go cannot run it. Use a development build
(`npx expo prebuild`, then `npx expo run:ios`) and add the package and the two files to the
generated `ios` project. `prebuild --clean` recreates that folder, so keep the files outside it and
add them again, or wrap the steps in a config plugin.

**New Architecture.** The module uses the classic native module API, which the New Architecture
runs through its interop layer. Keep the signatures in `TruSendModule.m` and `TruSendModule.swift`
identical: a mismatch is reported only at run time.

## Use

```ts
import { TruSend } from './trusend';

// Once at app start.
TruSend.configure('your-app-id');

// From a button.
<Button title="Contact support" onPress={() => TruSend.present()} />
```

Signed-in users, see [Signed-in users](../README.md#signed-in-users) for what the token is:

```ts
TruSend.identify(async () => {
  const response = await fetch('https://api.example.com/support-token', { headers: authHeaders() });
  return response.ok ? (await response.json()).token : null;
});

// When the user signs out:
TruSend.logout();
```

Unread counter:

```ts
useEffect(() => {
  TruSend.unreadCount().then(setUnread);
  const subscription = TruSend.onUnreadCountChange(setUnread);
  return () => subscription.remove();
}, []);
```

Cart and links. Both handlers answer through a promise; the chat waits for the answer for up to
30 seconds, then treats it as "no":

```ts
// The item comes from a card in the conversation: look the variant up in your own catalog.
TruSend.setOnAddToCart(async (item) => cart.add(item.variantId, item.quantity));

// The address comes from a message, not from your app: route only what you recognize.
TruSend.setOnOpenURL(async (url) => {
  if (!url.startsWith('https://shop.example.com/')) return false; // the SDK opens the browser
  navigation.navigate(routeFor(url));
  return true;
});
```

The rest maps one to one: `setScreen`, `setConsent`, `setShopifyCart`.

## Push notifications

Push stays in native code, exactly as in [Push notifications](../README.md#push-notifications):
your `AppDelegate` passes the APNs device token to `TruSend.setPushToken` and the notification to
`TruSend.handlePushReceived` and `TruSend.handlePushTap`. In `handlePushTap` pass
`RCTPresentedViewController()` as the view controller.

A tap on a notification may start the app before JavaScript runs, and then the SDK is not configured yet. Configure
it at the start of `application(_:didFinishLaunchingWithOptions:)` as well, with the same App ID:

```swift
TruSend.configure(appId: "your-app-id")
```

The call from JavaScript then changes nothing: pass the language and the theme here, in `options`.

If a push library owns those delegate methods (`@react-native-firebase/messaging`, Notifee,
`expo-notifications`), keep it and add the TruSend calls next to its own. TruSend needs the APNs
token, not an FCM registration token.

## What is not bridged

`makeChatViewController()` (the chat inside your own navigation) needs a native view component and
is not part of this example. Logging (`TruSend.logLevel`, `TruSend.onLog`) is set in native code.
