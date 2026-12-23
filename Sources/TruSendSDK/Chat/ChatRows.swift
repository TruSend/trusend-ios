import Foundation

/// Feed row. The value holds only what distinguishes the row from others: the screen takes content from state.
enum ChatRow: Hashable, Sendable {
    /// History loading at the top: indicator or "Retry".
    case loader
    /// Day by the device calendar: start of day.
    case date(Date)
    case unread
    case message(Int64)
    /// System row: assigned, handoff, return to AI, closed. Key is the event's pts.
    case note(Int64)
    case rating(Int64)
    /// Trigger's proactive message at the start of a new conversation.
    case opener
    case outgoing(String)
    case upload(UUID)
    /// Live AI answer.
    case stream
    case typing
    /// Offer to translate the chat: a row at the end of the feed, before form cards.
    case translation
    case collect, prechat, transcript
}

/// Order of feed rows from the chat log and screen state. A pure function: checked by `swift test`.
struct ChatRows: Equatable {
    struct Group: Equatable {
        /// First of consecutive messages from one sender: the name is above it.
        var starts = true
        /// Last one: it has the avatar and time.
        var ends = true
    }

    /// Messages from one sender closer than five minutes form one group.
    static let groupGap: TimeInterval = 5 * 60
    /// `media.group.send` creates one message per file; on screen it is one album (native client spec, section 9).
    /// ponytail: an album is recognized by adjacency: same sender, file without caption, no later than three seconds.
    /// `NEW_MESSAGE` has no group marker; once the event gets one, group by it.
    static let albumGap: TimeInterval = 3

    private(set) var rows: [ChatRow] = []
    private(set) var groups: [Int64: Group] = [:]
    /// First message of an album → all its messages in order.
    private(set) var albums: [Int64: [Int64]] = [:]

    init(
        feed: ChatFeed, outbox: [OutgoingMessage] = [], uploads: [UUID] = [], unreadAfter: Int64? = nil,
        showsLoader: Bool = false, hasOpener: Bool = false, hasStream: Bool = false, isTyping: Bool = false,
        forms: [ChatRow] = [], calendar: Calendar = .current
    ) {
        enum Item {
            case message(ChatMessage), note(SystemNote), rating(RatingRequest)
            var pts: Int64 {
                switch self {
                case .message(let message): message.pts
                case .note(let note): note.pts
                case .rating(let rating): rating.pts
                }
            }
            var date: Date {
                switch self {
                case .message(let message): message.date
                case .note(let note): note.date
                case .rating(let rating): rating.date
                }
            }
        }
        var items: [Item] = feed.messages.map(Item.message)
        items += feed.notes.map(Item.note)
        items += feed.ratings.map(Item.rating)
        items.sort { $0.pts < $1.pts }

        if showsLoader { rows.append(.loader) }
        var day: Date?
        var previous: ChatMessage?
        var albumLead: ChatMessage?
        var dividerPlaced = unreadAfter == nil
        func startDay(_ date: Date) {
            let start = calendar.startOfDay(for: date)
            // Only forward: times come from the server and from the device clock, and a step back over midnight
            // would repeat a day row.
            guard start > day ?? .distantPast else { return }
            day = start
            rows.append(.date(start))
            previous = nil
        }
        for item in items {
            startDay(item.date)
            guard case .message(let message) = item else {
                if case .note(let note) = item { rows.append(.note(note.pts)) }
                if case .rating(let rating) = item { rows.append(.rating(rating.discussionID)) }
                (previous, albumLead) = (nil, nil)
                continue
            }
            if !dividerPlaced, !message.isOwn, message.pts > unreadAfter ?? 0 {
                rows.append(.unread)
                dividerPlaced = true
                (previous, albumLead) = (nil, nil)
            }
            if let lead = albumLead, let last = previous, last.senderID == message.senderID, message.mediaID != nil,
               message.text.isEmpty, message.reply == nil, message.date.timeIntervalSince(last.date) <= Self.albumGap {
                albums[lead.id, default: [lead.id]].append(message.id)
                previous = message
                continue
            }
            let continues = previous.map {
                $0.senderID == message.senderID && message.date.timeIntervalSince($0.date) < Self.groupGap
            } ?? false
            if continues, let last = albumLead ?? previous { groups[last.id]?.ends = false }
            groups[message.id] = Group(starts: !continues, ends: true)
            rows.append(.message(message.id))
            previous = message
            albumLead = message.mediaID == nil ? nil : message
        }

        if hasOpener { rows.append(.opener) }
        // Own in-flight messages go after the log: the server will put them there too.
        if let first = outbox.first { startDay(first.queuedAt) }
        rows += outbox.map { .outgoing($0.id) }
        rows += uploads.map { .upload($0) }
        if hasStream { rows.append(.stream) } else if isTyping { rows.append(.typing) }
        rows += forms
        // The feed comes from the wire, and a repeated row crashes the table: a duplicate is dropped.
        var seen = Set<ChatRow>()
        rows = rows.filter { seen.insert($0).inserted }
    }
}
