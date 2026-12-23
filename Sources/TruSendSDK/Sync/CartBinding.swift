import Foundation

/// Binding a Shopify cart to a conversation: native client spec, section 14; contracts are `chat.cart.set`,
/// `chat.cart.refresh`, the cart interaction report and the Shopify cart part of `sendMessage`.
///
/// A pure rule: what the server holds, what to ask it and what to do with the answer. `SyncEngine` (below)
/// sends the requests.
///
/// The cart identifier is a secret: whoever holds it can read the cart. It lives here, in memory, and goes only into
/// the request body: not into the log, not to disk, not into a URL. So the value has its own description without it.
struct CartBinding: CustomStringConvertible {
    struct Anchor: Equatable {
        let chatID: Int64
        /// The visitor's own message the binding hangs on: its discussion window.
        let messageID: Int64
    }

    /// Reconciliation request.
    enum Ask: Equatable {
        case set(chatID: Int64, anchorMessageID: Int64, expectedRevision: Int64, cart: String?)
        case refresh(bindingID: String, revision: Int64)

        var route: String {
            switch self {
            case .set: "chat.cart.set"
            case .refresh: "chat.cart.refresh"
            }
        }

        var body: [String: Any] {
            switch self {
            case .set(let chatID, let anchor, let revision, let cart):
                ["chatId": chatID, "anchorMessageId": anchor, "expectedBindingRevision": revision, "cartId": cart.map { $0 as Any } ?? NSNull()]
            case .refresh(let bindingID, let revision):
                ["bindingId": bindingID, "bindingRevision": revision]
            }
        }
    }

    /// `CartBindingResult`: the response of `chat.cart.set`, `chat.cart.refresh` and the `shopifyCart` field
    /// of the `chat.send` response.
    struct Answer: Equatable {
        let status: String
        var bindingID: String?
        var revision: Int64?

        init?(_ json: Any?) {
            guard let fields = json as? [String: Any], let status = fields["status"] as? String else { return nil }
            (self.status, bindingID, revision) = (status, fields["bindingId"] as? String, (fields["bindingRevision"] as? NSNumber)?.int64Value)
        }

        var isBound: Bool { status == "PENDING" || status == "CLEARED" }
    }

    /// The app's cart, `setShopifyCart`. `nil`: there is no cart.
    var cart: String?
    private(set) var anchor: Anchor?
    /// The cart the server holds for this conversation.
    private(set) var bound: String?
    private(set) var bindingID: String?
    private(set) var revision: Int64 = 0
    /// The server answered `DISABLED`: do not ask until the next launch.
    private(set) var isDisabled = false
    /// A cart the server did not bind, and how many times in a row. The server rejects a cart taken by another
    /// conversation every time, so the 15 s reconciliation stays quiet about it.
    private var refusal: (cart: String?, times: Int)?

    var description: String { "CartBinding(anchor: \(anchor != nil), binding: \(bindingID != nil), revision: \(revision))" }

    /// The `shopifyCart` field for `chat.send`. Outer `nil`: no field; inner: `{"cartId": null}`, the cart
    /// no longer exists but the server still holds the previous one.
    var pointer: String?? {
        if isDisabled { return nil }
        if let cart { return .some(cart) }
        return bound == nil ? nil : .some(nil)
    }

    /// What to ask on reconciliation. Before the first message, nothing.
    var ask: Ask? {
        guard !isDisabled, let anchor else { return nil }
        if cart != bound {
            // One retry takes the moved version; a second refusal means the cart is taken, until the next message.
            if let refusal, refusal.cart == cart, refusal.times >= 2 { return nil }
            return .set(chatID: anchor.chatID, anchorMessageID: anchor.messageID, expectedRevision: revision, cart: cart)
        }
        if let bindingID, bound != nil { return .refresh(bindingID: bindingID, revision: revision) }
        return nil
    }

    /// Own message sent: the binding now hangs on it. `pointer` is what the send carried, `answer` what the server
    /// said.
    mutating func sent(chatID: Int64, messageID: Int64, pointer: String??, answer: Answer?) {
        // A message in another chat starts the binding from scratch.
        if anchor?.chatID != chatID { (bound, bindingID, revision, refusal) = (nil, nil, 0, nil) }
        anchor = Anchor(chatID: chatID, messageID: messageID)
        if let pointer, let answer { adopt(answer, cart: pointer) }
    }

    /// The server's answer about the `asked` cart.
    mutating func adopt(_ answer: Answer, cart asked: String?) {
        switch answer.status {
        case "DISABLED":
            isDisabled = true
        case "INVALID":
            // The anchor is gone (its discussion is closed): the next message creates a new one.
            forget()
        default:
            // `CONFLICT` and anything the spec does not name (`UNAVAILABLE`, an unknown status) is a refusal: not
            // bound.
            if answer.isBound {
                (bound, refusal) = (asked, nil)
            } else {
                refusal = (asked, refusal.map { $0.cart == asked ? $0.times + 1 : 1 } ?? 1)
            }
            // `CONFLICT` names the version the server has: the next attempt goes against it.
            (bindingID, revision) = (answer.bindingID ?? bindingID, answer.revision ?? revision)
        }
    }

    /// `logout`: the anchor and binding are erased. The app's cart stays: it belongs to the app, not the visitor.
    mutating func forget() {
        (anchor, bound, bindingID, revision, refusal) = (nil, nil, nil, 0, nil)
    }

    /// Body of `chat.cart.interaction.report`; `nil`: no binding in this conversation, the server will not accept it.
    func report(_ add: CartAdd) -> [String: Any]? {
        guard !isDisabled, let anchor, anchor.chatID == add.chatID, let bindingID else { return nil }
        return [
            "chatId": add.chatID, "eventId": add.eventID, "sourceMessageId": add.sourceMessageID, "productRef": add.productRef,
            "variantRef": add.variantID, "addQuantity": 1, "bindingId": bindingID, "bindingRevision": revision,
        ]
    }
}

/// A product was added from a card. `eventID` is one per tap: a report retry carries the same one.
struct CartAdd: Equatable, Sendable {
    var eventID = UUID().uuidString.lowercased()
    let chatID: Int64
    /// The message with the card.
    let sourceMessageID: Int64
    let productRef: String
    let variantID: String
}

/// The binding and its requests in `SyncEngine`.
struct CartSync {
    var binding = CartBinding()
    /// Adds made during a run: their reports need the binding it ends with.
    var added: [CartAdd] = []
    /// Add reports not delivered yet: request bodies as built, with the same `eventId`.
    var reports: [Data] = []
    var run: Task<Void, Never>?
    var again = false
    /// Core log. Entries contain no cart identifier.
    var log: (@Sendable (String) -> Void)?

    /// The visitor changed: the anchor, binding and undelivered reports belong to the previous one.
    mutating func forget() {
        binding.forget()
        (added, reports) = ([], [])
    }
}

extension SyncEngine {
    func setCartLog(_ log: @escaping @Sendable (String) -> Void) { cart.log = log }

    func setCart(_ id: String?) { cart.binding.cart = id }

    /// Reconciliation: bring the server's pointer to the app's cart or ask it to re-read the cart. Triggers: every 15
    /// s, `setShopifyCart`, adding from a card; the core calls it while the chat is on screen.
    ///
    /// No more than one request at a time: two `chat.cart.set` against one version, and the second returns `CONFLICT`
    /// (seen with the web widget on a dev store). A trigger arriving during a request yields one run after it.
    @discardableResult
    func syncCart() -> Task<Void, Never> {
        if let run = cart.run {
            cart.again = true
            return run
        }
        let run = Task {
            repeat {
                cart.again = false
                await runCartSync()
                // Only when no other run is due: that one may still bind a new cart.
                if !cart.again, !cart.added.isEmpty {
                    queueAddReports()
                    cart.again = true
                }
            } while cart.again
            cart.run = nil
        }
        cart.run = run
        return run
    }

    /// The app's handler added a product from a card. The report goes as the first step of reconciliation,
    /// which follows right after.
    func cartAdded(_ add: CartAdd) {
        cart.added.append(add)
        // The app could have named a new cart right from the handler: its binding is already in flight, and the report
        // needs it. The run takes the add when it is done; waiting for it here would hold the core's command queue.
        guard cart.run == nil else { return }
        queueAddReports()
        syncCart()
    }

    private func queueAddReports() {
        for add in cart.added {
            if let body = cart.binding.report(add), let data = try? JSONSerialization.data(withJSONObject: body) {
                cart.reports.append(data)
            }
        }
        cart.added = []
    }

    private func runCartSync() async {
        // ponytail: a report lost to a drop waits for the next reconciliation trigger, not its own timer;
        // if the chat is closed, it waits for the next open. Add its own retry if agents miss reports in the feed.
        while let report = cart.reports.first {
            do {
                _ = try await request("chat.cart.interaction.report", report)
            } catch SyncError.refused(_, let code) {
                cart.log?("cart: add report rejected (\(code.loggedCode))")
            } catch SyncError.malformed {
                cart.log?("cart: add report rejected")
            } catch RSocketError.remote(let remote) where remote.gateway?.retryable != true {
                cart.log?("cart: add report rejected (\(remote.gateway?.code ?? "no code"))")
            } catch {
                cart.log?("cart: add report not delivered, will retry on next sync")
                break
            }
            if cart.reports.first == report { cart.reports.removeFirst() }
        }
        // `CONFLICT` on `set`: the version from the response and one retry; a second refusal for the same cart closes
        // `ask`.
        while let ask = cart.binding.ask {
            // The answer relates to the anchor under which it was asked. A send takes seconds, and a re-read issued
            // in that window returns `INVALID` after the send's answer; it would erase the binding the send created.
            let asked = cart.binding.anchor
            guard let body = try? JSONSerialization.data(withJSONObject: ask.body), let data = try? await request(ask.route, body),
                  let answer = CartBinding.Answer(try? JSONSerialization.jsonObject(with: data)) else {
                cart.log?("cart: \(ask.route) failed")
                return
            }
            guard cart.binding.anchor == asked else { return }
            var cartID = cart.binding.bound
            if case .set(_, _, _, let wanted) = ask { cartID = wanted }
            cart.binding.adopt(answer, cart: cartID)
            if !answer.isBound { cart.log?("cart: \(ask.route) — \(answer.status)") }
            guard case .set = ask, answer.status == "CONFLICT" else { return }
        }
    }
}
