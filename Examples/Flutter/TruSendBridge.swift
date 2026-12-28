import Flutter
import TruSendSDK
import UIKit

/// Flutter bridge to the TruSend SDK. Copy this file into `ios/Runner` and call `TruSendBridge.attach(_:)`
/// from your AppDelegate; `trusend.dart` is the Dart side.
@MainActor
enum TruSendBridge {
    static func attach(_ messenger: FlutterBinaryMessenger) {
        let channel = FlutterMethodChannel(name: "trusend", binaryMessenger: messenger)
        channel.setMethodCallHandler { call, result in
            let args = call.arguments as? [String: Any] ?? [:]
            switch call.method {
            case "configure":
                guard let appId = args["appId"] as? String else {
                    return result(FlutterError(code: "arguments", message: "appId is required", details: nil))
                }
                let theme: TruSend.Theme = args["theme"] as? String == "light" ? .light : args["theme"] as? String == "dark" ? .dark : .system
                TruSend.configure(appId: appId, options: .init(locale: args["locale"] as? String, theme: theme))
                TruSend.onUnreadCountChange = { count in channel.invokeMethod("unread", arguments: count) }
            case "identify":
                TruSend.identify { @MainActor in await ask(channel, "token") as? String }
            case "logout":
                TruSend.logout()
            case "present":
                if let top { TruSend.present(from: top) }
            case "setScreen":
                TruSend.setScreen(args["name"] as? String)
            case "setConsent":
                TruSend.setConsent(args["granted"] as? Bool ?? false)
            case "setShopifyCart":
                TruSend.setShopifyCart(args["cartId"] as? String)
            case "unreadCount":
                return result(TruSend.unreadCount)
            case "setHandlers":
                // The "Add to cart" button is shown only with a cart handler; links open in the browser
                // without a link handler.
                TruSend.onAddToCart = nil
                TruSend.onOpenURL = nil
                if args["cart"] as? Bool == true {
                    TruSend.onAddToCart = { @MainActor item in
                        let added = await ask(channel, "addToCart", [
                            "productRef": item.productRef, "variantId": item.variantId, "title": item.title,
                            "url": item.url?.absoluteString ?? NSNull(), "quantity": item.quantity,
                        ] as [String: Any])
                        return added as? Bool == true ? .added : .failed()
                    }
                }
                if args["links"] as? Bool == true {
                    TruSend.onOpenURL = { @MainActor url in await ask(channel, "openURL", url.absoluteString) as? Bool == true }
                }
            default:
                return result(FlutterMethodNotImplemented)
            }
            result(nil)
        }
    }

    /// Asks Dart and waits for its answer. An error, or no handler on the Dart side, is no answer.
    private static func ask(_ channel: FlutterMethodChannel, _ method: String, _ arguments: Any? = nil) async -> Any? {
        await withCheckedContinuation { continuation in
            channel.invokeMethod(method, arguments: arguments) { answer in
                let failed = answer is FlutterError || (answer as AnyObject?) === FlutterMethodNotImplemented
                continuation.resume(returning: failed ? nil : answer)
            }
        }
    }

    private static var top: UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        var top = (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.keyWindow?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
}
