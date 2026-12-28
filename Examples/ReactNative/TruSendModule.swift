import Foundation
import React
import TruSendSDK
import UIKit

/// React Native bridge to the TruSend SDK. Copy this file and `TruSendModule.m` into your app target;
/// `trusend.ts` is the JavaScript side.
@objc(TruSendModule)
final class TruSendModule: RCTEventEmitter, @unchecked Sendable {
    /// Questions JavaScript has not answered yet: a token, a cart result, a link.
    @MainActor private var waiting: [String: CheckedContinuation<String?, Never>] = [:]

    override func supportedEvents() -> [String]! {
        ["TruSendUnread", "TruSendToken", "TruSendAddToCart", "TruSendOpenURL"]
    }

    /// React Native calls the methods off the main thread; the SDK is used on it.
    private func onMain(_ work: @escaping @MainActor () -> Void) {
        Task { @MainActor in work() }
    }

    @objc func configure(_ appId: String, options: NSDictionary) {
        let locale = options["locale"] as? String
        let theme: TruSend.Theme = options["theme"] as? String == "light" ? .light : options["theme"] as? String == "dark" ? .dark : .system
        onMain {
            TruSend.configure(appId: appId, options: .init(locale: locale, theme: theme))
            TruSend.onUnreadCountChange = { count in self.sendEvent(withName: "TruSendUnread", body: count) }
        }
    }

    @objc func identify() {
        onMain { TruSend.identify { await self.ask("TruSendToken") } }
    }

    @objc func logout() { onMain { TruSend.logout() } }

    @objc func present() {
        onMain {
            if let top = RCTPresentedViewController() { TruSend.present(from: top) }
        }
    }

    @objc func setScreen(_ name: String?) { onMain { TruSend.setScreen(name) } }
    @objc func setConsent(_ granted: Bool) { onMain { TruSend.setConsent(granted) } }
    @objc func setShopifyCart(_ cartId: String?) { onMain { TruSend.setShopifyCart(cartId) } }

    @objc func unreadCount(_ resolve: @escaping RCTPromiseResolveBlock, rejecter reject: @escaping RCTPromiseRejectBlock) {
        onMain { resolve(TruSend.unreadCount) }
    }

    /// Which handlers JavaScript has. The "Add to cart" button is shown only with a cart handler, and links
    /// open in the browser without a link handler.
    @objc func setHandlers(_ cart: Bool, links: Bool) {
        onMain {
            TruSend.onAddToCart = nil
            TruSend.onOpenURL = nil
            if cart {
                TruSend.onAddToCart = { item in
                    let answer = await self.ask("TruSendAddToCart", [
                        "productRef": item.productRef, "variantId": item.variantId, "title": item.title,
                        "url": item.url?.absoluteString ?? "", "quantity": String(item.quantity),
                    ])
                    return answer == "added" ? .added : .failed()
                }
            }
            if links {
                TruSend.onOpenURL = { url in await self.ask("TruSendOpenURL", ["url": url.absoluteString]) == "opened" }
            }
        }
    }

    /// The answer of JavaScript to a question sent as an event.
    @objc func answer(_ question: String, value: String?) {
        onMain { self.waiting.removeValue(forKey: question)?.resume(returning: value) }
    }

    @MainActor private func ask(_ event: String, _ body: [String: String] = [:]) async -> String? {
        let question = UUID().uuidString
        return await withCheckedContinuation { continuation in
            waiting[question] = continuation
            sendEvent(withName: event, body: body.merging(["id": question]) { $1 })
            // JavaScript that never answers must not keep the chat waiting.
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                self.waiting.removeValue(forKey: question)?.resume(returning: nil)
            }
        }
    }
}
