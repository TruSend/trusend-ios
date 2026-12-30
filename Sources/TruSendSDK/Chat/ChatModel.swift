import Foundation

// Feed model: chat log events turn into messages and rows. Pure Foundation, checked by `swift test`.
// Shapes follow the server contract (updates, send message, submit card). Unknown fields and types are skipped.

typealias JSON = [String: Any]

/// The values come from the wire and are drawn on the main thread, so they are bounded here, once for every reader:
/// a number outside the plausible range reads as absent, a text is cut at the longest the server contract allows
/// (an AI answer, 32 768 characters), a list at 200 items.
extension Dictionary where Key == String, Value == Any {
    func int(_ key: String) -> Int64? {
        (self[key] as? NSNumber).map(\.int64Value).flatMap { $0.magnitude <= 1 << 53 ? $0 : nil }
    }
    func string(_ key: String) -> String? { (self[key] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(32_768)) } }
    func bool(_ key: String) -> Bool? { self[key] as? Bool }
    func object(_ key: String) -> JSON? { self[key] as? JSON }
    func objects(_ key: String) -> [JSON] { Array((self[key] as? [JSON] ?? []).prefix(200)) }
}

extension UpdateEnvelope {
    /// Event fields: the envelope's `event` object.
    var fields: JSON { ((try? JSONSerialization.jsonObject(with: json)) as? JSON)?.object("event") ?? [:] }
    var date: Date { Date(timeIntervalSince1970: TimeInterval(timestamp) / 1000) }
}

struct ChatMessage: Equatable {
    struct Reply: Equatable {
        let messageID: Int64
        let pts: Int64
        let senderID: Int64
        let senderName: String?
        let text: String?
        let mediaType: String?
        let isDeleted: Bool
    }

    let id: Int64
    let pts: Int64
    let senderID: Int64
    let isOwn: Bool
    let date: Date
    var text: String
    var senderName: String
    /// `HUMAN`, `SUPPORT`, `AI_SYSTEM`, `SUPER_USER`: set by the server, AI label under Art. 50 AI Act.
    var senderKind: String
    var avatarVersion: Int?
    var mediaID: Int64?
    var reply: Reply?
    var sources: [Source] = []
    var cards: [ActionCard] = []
    /// Visitor message that is a card result (`CardSubmitMessageMetadata`): which card it closed.
    var submittedCardID: String?
    var isEdited = false
    var editVersion: Int64 = 0
    /// Emoji → who reacted.
    var reactions: [String: Set<Int64>] = [:]

    var isAI: Bool { senderKind == "AI_SYSTEM" }

    init?(_ event: UpdateEnvelope, ownID: Int64?) {
        let fields = event.fields
        guard event.type == "NEW_MESSAGE", let id = fields.int("messageId"), let pts = event.pts,
              let sender = fields.int("senderId") else { return nil }
        (self.id, self.pts, senderID, date) = (id, pts, sender, event.date)
        isOwn = sender == ownID
        let info = fields.object("sender") ?? [:]
        senderName = [info.string("firstName"), info.string("lastName")].compactMap { $0 }.joined(separator: " ")
        senderKind = info.string("senderKind") ?? "HUMAN"
        if let avatar = info.object("avatar"), avatar.bool("hasAvatar") == true { avatarVersion = Int(avatar.int("version") ?? 0) }
        mediaID = fields.int("mediaId")
        if let reply = fields.object("replyTo"), let parent = reply.int("messageId") {
            self.reply = Reply(
                messageID: parent, pts: reply.int("pts") ?? 0, senderID: reply.int("senderId") ?? 0,
                senderName: reply.string("senderName"), text: reply.string("text"), mediaType: reply.string("mediaType"),
                isDeleted: reply.bool("isDeleted") ?? false)
        }
        submittedCardID = fields.object("metadata")?.string("cardId")

        // Rich content of an AI turn: `SourceRef*` → `Text` → `ActionCard*`. An unknown block is silently skipped.
        var blockText: [String] = [], foundSources: [Source] = [], foundCards: [ActionCard] = []
        for block in fields.objects("content") {
            switch block.string("type") {
            case "Text": if let text = block.string("text") { blockText.append(text) }
            case "SourceRef": if let source = Source(block) { foundSources.append(source) }
            case "ActionCard": if let card = ActionCard(block) { foundCards.append(card) }
            default: break
            }
        }
        (sources, cards) = (foundSources, foundCards)
        text = fields.string("text") ?? blockText.joined(separator: "\n\n")
    }
}

/// Answer source: knowledge base article or catalog product.
struct Source: Equatable {
    let title: String
    let slug: String?
    let url: URL?
    let isProduct: Bool
    /// The title ends with the real address (`LinkLabel`): a short button cuts its middle.
    let showsAddress: Bool

    init?(_ block: JSON) {
        guard let title = block.string("title") else { return nil }
        slug = block.string("slug")
        url = block.string("url").flatMap(URL.web)
        self.title = LinkLabel.honest(title, url)
        showsAddress = self.title != LinkLabel.plain(title)
        isProduct = block.string("kind") == "product"
    }
}

struct ActionCard: Equatable {
    struct Field: Equatable {
        let name: String
        let label: String
        /// `TEXT`, `TEXTAREA`, `EMAIL`, `PHONE`, `NUMBER`, `SELECT`, `CHECKBOX`; unknown is treated as `TEXT`.
        let type: String
        let required: Bool
        let options: [(value: String, label: String)]

        static func == (a: Field, b: Field) -> Bool { a.name == b.name && a.type == b.type && a.label == b.label }
    }

    struct Button: Equatable {
        let actionID: String
        let label: String
        /// Has a URL: an external link, not a submit.
        let url: URL?
    }

    struct Slide: Equatable {
        let title: String?
        let body: String?
        let imageURL: URL?
        let buttons: [Button]
    }

    struct Product: Equatable {
        let productRef: String
        /// As in the store: this one goes to the app's cart.
        let title: String
        let imageURL: URL?
        let price: String?
        let currency: String?
        let available: Bool?
        let variantID: String?
        let variantTitle: String?
        let url: URL?

        /// The title on screen: it is the link to the product.
        var label: String { LinkLabel.honest(title, url) }
    }

    struct Order: Equatable {
        struct Item: Equatable {
            let title: String
            let variantTitle: String?
            let quantity: Int?
            let imageURL: URL?
        }

        struct Shipment: Equatable {
            let status: String?
            let carrier: String?
            let trackingNumber: String?
            let trackingURL: URL?
            let estimatedDeliveryAt: Date?
        }

        let number: String
        let financialStatus: String?
        let fulfillmentStatus: String?
        let cancelled: Bool
        let items: [Item]
        let shipments: [Shipment]
        let totalPrice: String?
        let currency: String?
    }

    let cardID: String
    let title: String?
    let body: String?
    let fields: [Field]
    let buttons: [Button]
    let carousel: [Slide]
    /// `PRODUCTS`, `ORDER`, `ORDER_ACTION`, `TEAMMATE_QUESTION`, `ORDER_VERIFICATION` or an unknown string.
    var kind: String?
    /// `WAITING_CUSTOMER`, `WAITING_TEAMMATE`, `IN_PROGRESS`, `COMPLETED`, `DECLINED`, `EXPIRED`, `FAILED`.
    var state: String?
    var stateVersion: Int64?
    var expiresAt: Date?
    let products: [Product]
    let order: Order?

    static let knownStates: Set<String> = [
        "WAITING_CUSTOMER", "WAITING_TEAMMATE", "IN_PROGRESS", "COMPLETED", "DECLINED", "EXPIRED", "FAILED",
    ]
    static let knownKinds: Set<String> = ["PRODUCTS", "ORDER", "ORDER_ACTION", "TEAMMATE_QUESTION", "ORDER_VERIFICATION"]

    /// Unknown `kind` or `state` value: the card stays, but without buttons and state label
    /// (native client spec, section 6).
    var isUnderstood: Bool {
        (kind.map(Self.knownKinds.contains) ?? true) && (state.map(Self.knownStates.contains) ?? true)
    }

    /// Buttons and fields work while the server waits for the visitor or there is no state at all.
    var acceptsInput: Bool { isUnderstood && (state == nil || state == "WAITING_CUSTOMER") }

    init?(_ block: JSON) {
        guard let id = block.string("cardId") else { return nil }
        func buttons(_ list: [JSON]) -> [Button] {
            list.compactMap { button in
                // A button with `actor: TEAMMATE` is pressed by staff: the visitor is not shown it.
                guard button.string("actor") != "TEAMMATE", let action = button.string("actionId"), let label = button.string("label") else { return nil }
                // A non-http(s) link gets no button: without a URL it would become an action and go to the server.
                let link = button.string("url").flatMap { $0.isEmpty ? nil : $0 }
                guard link == nil || link.flatMap(URL.web) != nil else { return nil }
                let url = link.flatMap(URL.web)
                return Button(actionID: action, label: LinkLabel.honest(label, url), url: url)
            }
        }
        cardID = id
        title = block.string("title")
        body = block.string("body")
        fields = block.objects("fields").compactMap { field in
            guard let name = field.string("name") else { return nil }
            return Field(
                name: name, label: field.string("label") ?? name, type: field.string("type") ?? "TEXT",
                required: field.bool("required") ?? false,
                options: field.objects("options").compactMap { option in
                    option.string("value").map { ($0, option.string("label") ?? $0) }
                })
        }
        self.buttons = buttons(block.objects("buttons"))
        carousel = block.objects("carousel").map { slide in
            Slide(
                title: slide.string("title"), body: slide.string("body"), imageURL: slide.string("imageUrl").flatMap(URL.web),
                buttons: buttons(slide.objects("buttons")))
        }
        kind = block.string("kind")
        state = block.string("state")
        stateVersion = block.int("stateVersion")
        expiresAt = block.string("expiresAt").flatMap(ChatConfig.date)
        products = block.objects("products").compactMap { product in
            guard let ref = product.string("productRef"), let title = product.string("title") else { return nil }
            return Product(
                productRef: ref, title: title, imageURL: product.string("imageUrl").flatMap(URL.web),
                price: product.string("price"), currency: product.string("currency"), available: product.bool("available"),
                variantID: product.string("variantId"), variantTitle: product.string("variantTitle"),
                url: product.string("url").flatMap(URL.web))
        }
        order = block.object("order").flatMap { order -> Order? in
            guard let number = order.string("number") else { return nil }
            return Order(
                number: number, financialStatus: order.string("financialStatus"),
                fulfillmentStatus: order.string("fulfillmentStatus"), cancelled: order.bool("cancelled") ?? false,
                items: order.objects("lineItems").compactMap { item in
                    item.string("title").map {
                        Order.Item(
                            title: $0, variantTitle: item.string("variantTitle"), quantity: item.int("quantity").map(Int.init),
                            imageURL: item.string("imageUrl").flatMap(URL.web))
                    }
                },
                shipments: order.objects("shipments").map { shipment in
                    let url = shipment.string("trackingUrl").flatMap(URL.web)
                    // Either one names the tracking button.
                    func label(_ key: String) -> String? { shipment.string(key).map { LinkLabel.honest($0, url) } }
                    return Order.Shipment(
                        status: shipment.string("status"), carrier: label("carrier"), trackingNumber: label("trackingNumber"), trackingURL: url,
                        estimatedDeliveryAt: shipment.string("estimatedDeliveryAt").flatMap(ChatConfig.date))
                },
                totalPrice: order.string("totalPrice"), currency: order.string("currency"))
        }
    }
}

/// Feed row between messages: assignment, handoff to the team, return to AI, closing.
struct SystemNote: Equatable {
    enum Kind: Equatable {
        /// The name in the event may be empty: then the feed knows it if the assignee has already written
        /// (`ChatFeed.senders`).
        case assigned(id: Int64?, name: String?)
        case handoff
        case aiResumed
        /// Conversation resolved and closed: the row says the same as the header.
        case resolved, closed
    }

    let pts: Int64
    let date: Date
    let kind: Kind
}

/// Conversation rating request and what became of it.
struct RatingRequest: Equatable {
    let discussionID: Int64
    let pts: Int64
    let date: Date
    var expiresAt: Date?
    var rating: Int?
    var isExpired = false
}

/// Everything the screen knows about a chat from its log.
struct ChatFeed: Equatable {
    private(set) var messages: [ChatMessage] = []
    private(set) var notes: [SystemNote] = []
    private(set) var ratings: [RatingRequest] = []
    private(set) var pinnedMessageID: Int64?
    /// Current discussion by the latest events: it is rated, and gets the "issue resolved" signal.
    private(set) var discussionID: Int64?
    /// Assignee of the current discussion; `nil` means AI or the queue is answering.
    private(set) var assigneeID: Int64?
    /// There was a handoff to the team, and AI has not taken the conversation back since.
    private(set) var handedOff = false
    /// How the current discussion ended; `nil` means it is ongoing. A visitor message opens the next one.
    enum Ending: Equatable { case resolved, closed }
    private(set) var ending: Ending?
    var isClosed: Bool { ending != nil }
    /// Names and types of senders seen in the feed: for the typing line and system rows.
    private(set) var senders: [Int64: (name: String, kind: String, avatarVersion: Int?)] = [:]

    static func == (a: ChatFeed, b: ChatFeed) -> Bool {
        a.messages == b.messages && a.notes == b.notes && a.ratings == b.ratings && a.pinnedMessageID == b.pinnedMessageID
            && a.discussionID == b.discussionID && a.assigneeID == b.assigneeID && a.handedOff == b.handedOff
            && a.ending == b.ending
    }

    /// New messages from the other side. The server writes the trigger's message into the log before the first reply to
    /// it: the visitor has already seen it.
    func arrived(after pts: Int64, opener: String?) -> [ChatMessage] {
        messages.filter { $0.pts > pts && !$0.isOwn && $0.text != opener }
    }

    /// - Parameter events: chat log in ascending pts order.
    init(events: [UpdateEnvelope] = [], ownID: Int64? = nil) {
        var index: [Int64: Int] = [:]
        /// pts from which the current discussion starts.
        var discussionStart: Int64 = 0
        for event in events {
            let fields = event.fields
            let pts = event.pts ?? 0
            func message(_ change: (inout ChatMessage) -> Void) {
                guard let id = fields.int("messageId"), let at = index[id] else { return }
                change(&messages[at])
            }
            switch event.type {
            case "NEW_MESSAGE":
                guard let new = ChatMessage(event, ownID: ownID), index[new.id] == nil else { continue }
                index[new.id] = messages.count
                messages.append(new)
                senders[new.senderID] = (new.senderName, new.senderKind, new.avatarVersion)
            case "MESSAGE_EDITED":
                // A late edit does not bring back the old text.
                let version = fields.int("editVersion") ?? .max
                message { edited in
                    guard version >= edited.editVersion else { return }
                    edited.text = fields.string("newText") ?? ""
                    if fields["newMediaId"] != nil { edited.mediaID = fields.int("newMediaId") }
                    edited.isEdited = true
                    edited.editVersion = version == .max ? edited.editVersion : version
                }
            case "MESSAGE_DELETED":
                guard let id = fields.int("messageId"), let at = index[id] else { continue }
                messages.remove(at: at)
                index = Dictionary(uniqueKeysWithValues: messages.enumerated().map { ($1.id, $0) })
                if pinnedMessageID == id { pinnedMessageID = nil }
            case "MESSAGE_REACTION_ADDED":
                // An emoji, not a text, and no more kinds than a row can show.
                guard let user = fields.int("userId"), let emoji = fields.string("emoji"), emoji.count <= 8 else { continue }
                message { if $0.reactions[emoji] != nil || $0.reactions.count < 30 { $0.reactions[emoji, default: []].insert(user) } }
            case "MESSAGE_REACTION_REMOVED":
                guard let user = fields.int("userId"), let emoji = fields.string("emoji") else { continue }
                message { reacted in
                    reacted.reactions[emoji]?.remove(user)
                    if reacted.reactions[emoji]?.isEmpty == true { reacted.reactions[emoji] = nil }
                }
            case "MESSAGE_PINNED":
                pinnedMessageID = fields.int("messageId")
            case "MESSAGE_UNPINNED":
                if pinnedMessageID == fields.int("messageId") { pinnedMessageID = nil }
            case "CARD_STATE_CHANGED":
                guard let cardID = fields.string("cardId"), let state = fields.string("state") else { continue }
                let version = fields.int("stateVersion") ?? 0
                message { carrier in
                    guard let at = carrier.cards.firstIndex(where: { $0.cardID == cardID }),
                          version >= carrier.cards[at].stateVersion ?? 0 else { return }
                    carrier.cards[at].state = state
                    carrier.cards[at].stateVersion = version
                    carrier.cards[at].kind = fields.string("kind") ?? carrier.cards[at].kind
                    carrier.cards[at].expiresAt = fields.string("expiresAt").flatMap(ChatConfig.date)
                }
            case "DISCUSSION_CREATED":
                discussionID = fields.int("discussionId")
                (assigneeID, handedOff, ending, discussionStart) = (nil, false, nil, pts)
            case "DISCUSSION_ASSIGNED", "DISCUSSION_REASSIGNED":
                discussionID = fields.int("discussionId") ?? discussionID
                assigneeID = fields.int("assigneeId") ?? fields.int("newAssigneeId")
                let agent = fields.object("discussion")?.object("assignee")
                let name = [agent?.string("firstName"), agent?.string("lastName")].compactMap { $0 }.joined(separator: " ")
                // The server also assigns an agent on their first reply: the event lands in the log below that reply.
                // A "connecting you with the team" row below a human's answer is untrue, so there is none.
                let answered = messages.contains { $0.senderID == assigneeID && $0.pts > discussionStart }
                if !answered { notes.append(SystemNote(pts: pts, date: event.date, kind: .assigned(id: assigneeID, name: name.isEmpty ? nil : name))) }
            case "DISCUSSION_HANDOFF":
                discussionID = fields.int("discussionId") ?? discussionID
                handedOff = true
                assigneeID = fields.int("assigneeId") ?? assigneeID
                notes.append(SystemNote(pts: pts, date: event.date, kind: .handoff))
            case "DISCUSSION_AI_RESUMED":
                (handedOff, assigneeID) = (false, nil)
                notes.append(SystemNote(pts: pts, date: event.date, kind: .aiResumed))
            case "DISCUSSION_STATUS_CHANGED":
                let status = fields.string("newStatus") ?? ""
                let ended = Self.endedStatuses.contains(status)
                // Closing a finished discussion again is not news: the chat may already be on the next one.
                if ended, Self.endedStatuses.contains(fields.string("previousStatus") ?? "") { continue }
                discussionID = fields.int("discussionId") ?? discussionID
                if ended, !isClosed { notes.append(SystemNote(pts: pts, date: event.date, kind: status == "RESOLVED" ? .resolved : .closed)) }
                ending = ended ? (status == "RESOLVED" ? .resolved : .closed) : nil
            case "DISCUSSION_AUTO_CLOSED":
                // The scheduler closes a resolved discussion after a week: the same repeated closing.
                if fields.string("reason") == "resolved_timeout" { continue }
                discussionID = fields.int("discussionId") ?? discussionID
                if !isClosed { notes.append(SystemNote(pts: pts, date: event.date, kind: .closed)) }
                ending = .closed
            case "DISCUSSION_RATING_REQUEST":
                guard let id = fields.int("discussionId") else { continue }
                // A rating is asked for a finished discussion: the log may have started after its status event.
                (discussionID, ending) = (id, ending ?? .resolved)
                ratings.removeAll { $0.discussionID == id }
                ratings.append(RatingRequest(
                    discussionID: id, pts: pts, date: event.date, expiresAt: fields.string("expiresAt").flatMap(ChatConfig.date)))
            case "DISCUSSION_RATED", "DISCUSSION_RATING_UPDATED":
                guard let at = ratings.firstIndex(where: { $0.discussionID == fields.int("discussionId") }) else { continue }
                ratings[at].rating = fields.int("rating").map(Int.init)
            case "DISCUSSION_RATING_EXPIRED":
                guard let at = ratings.firstIndex(where: { $0.discussionID == fields.int("discussionId") }) else { continue }
                ratings[at].isExpired = true
            default:
                break // `SKIPPED` and anything unknown: pts advances, nothing to show
            }
        }
    }

    private static let endedStatuses: Set<String> = ["RESOLVED", "CLOSED", "AUTO_CLOSED"]

    /// A human is answering: an assignee is set or there was a handoff.
    var teamIsAnswering: Bool { assigneeID != nil || handedOff }

    /// Waiting for the team: there was a handoff without an assignee, nobody has taken it since and AI has not taken
    /// it back.
    var isWaiting: Bool { handedOff && assigneeID == nil && !isClosed }

    /// AI answer that "Talk to a human" attaches to: the discussion is known and not finished.
    var answerToEscalateID: Int64? { isClosed || discussionID == nil ? nil : messages.last(where: { $0.isAI })?.id }

    /// AI answer under which 👍 and 👎 make sense: it is the last in the feed, without a pending card, while there is no
    /// agent in the conversation and the conversation is not finished (the server rejects a signal for a finished
    /// discussion). After a visitor message there are no buttons, as in the web widget: otherwise a question into a
    /// finished conversation would leave them under the previous discussion's answer while the new one is unanswered.
    var rateableAnswerID: Int64? {
        guard !isClosed, !teamIsAnswering, let last = messages.last, !last.isOwn, last.isAI,
              !last.cards.contains(where: { $0.acceptsInput && $0.buttons.contains { $0.url == nil } }) else { return nil }
        return last.id
    }
}

/// Live AI answer from `AI_STREAM_CHUNK`: not in the log, the finished message arrives as a separate `NEW_MESSAGE`.
struct LiveAnswer: Equatable {
    enum Phase: Equatable {
        /// `Started` arrived, no text yet.
        case thinking
        case writing
        /// `Done`: the answer is recorded, waiting for its `NEW_MESSAGE`.
        case done
        /// `Error` except `content_policy`. `retrying`: the platform will retry itself.
        case failed(retrying: Bool)
    }

    let answerID: String
    let senderID: Int64
    var text = ""
    var sources: [Source] = []
    var phase = Phase.thinking

    /// Applies a frame. `nil` means the answer is no longer on screen: policy withdrawal, handoff to a human.
    static func apply(_ event: UpdateEnvelope, to current: LiveAnswer?) -> LiveAnswer? {
        let fields = event.fields
        guard let block = fields.object("block"), let answerID = fields.string("answerId") else { return current }
        var answer = current?.answerID == answerID ? current : nil
        switch block.string("type") {
        case "Started":
            return LiveAnswer(answerID: answerID, senderID: fields.int("senderId") ?? 0)
        case "SourceRef":
            if answer == nil { answer = LiveAnswer(answerID: answerID, senderID: fields.int("senderId") ?? 0) }
            if let source = Source(block) { answer?.sources.append(source) }
        case "TextDelta":
            if answer == nil { answer = LiveAnswer(answerID: answerID, senderID: fields.int("senderId") ?? 0) }
            answer?.text += block["delta"] as? String ?? ""
            answer?.phase = .writing
        case "Done":
            answer?.phase = .done
        case "Error":
            // A policy withdrawal erases the shown text; other errors are displayed.
            if block.string("code") == "content_policy" { return nil }
            if answer == nil { answer = LiveAnswer(answerID: answerID, senderID: fields.int("senderId") ?? 0) }
            answer?.text = ""
            answer?.phase = .failed(retrying: block.bool("retryable") ?? false)
        case "Handoff":
            return nil
        default:
            return current
        }
        return answer
    }
}
