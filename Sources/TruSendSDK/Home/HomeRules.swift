import Foundation

// Rules of Home, the conversation list and Help Center: native client spec, section 9. Pure Foundation, checked
// by `swift test`. Shapes follow the server contract.

/// Home starter: a row with a ready action (`widget.conversationStarters`).
struct Starter: Equatable {
    enum Action: Equatable {
        /// Chat with this text in the composer.
        case chat
        case article(String)
        case collection(String)
        case link(URL)
    }

    let text: String
    let action: Action
    /// App screens on which the starter is visible; empty means all.
    let pages: [String]

    /// Unknown `action.type` — no starter. An action without its target (article without `slug`, non-http link) is
    /// a chat with the starter text, as in the web widget.
    init?(_ json: JSON) {
        guard let text = json.string("text") else { return nil }
        let action = json.object("action") ?? [:]
        switch action.string("type") ?? "OPEN_CHAT" {
        case "OPEN_CHAT": self.action = .chat
        case "OPEN_ARTICLE": self.action = action.string("articleSlug").map(Action.article) ?? .chat
        case "OPEN_COLLECTION": self.action = action.string("collectionSlug").map(Action.collection) ?? .chat
        case "OPEN_URL":
            let url = action.string("url").flatMap(URL.init)
            self.action = url.flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? .link($0) : nil } ?? .chat
        default: return nil
        }
        // Only a link: any other starter goes to the composer as written.
        if case .link(let url) = self.action { self.text = LinkLabel.honest(text, url) } else { self.text = text }
        pages = json["pages"] as? [String] ?? []
    }

    /// `pages` is matched against the screen name from `setScreen`; `*` is any part of the name.
    /// ponytail: `fnmatch` also understands `?` and `[]` — we do not expect them in screen names.
    func isShown(on screen: String?) -> Bool {
        // A pattern of a sane length: matching backtracks on every `*`.
        pages.isEmpty || pages.contains { $0.count <= 255 && fnmatch($0, String((screen ?? "").prefix(255)), 0) == 0 }
    }

    /// The starter's article or collection was not found: the server refused (404, unpublished). Then the chat opens
    /// with the starter text instead of the target. Network failure, 429 and 5xx are not "not found": the target
    /// itself opens, it has its own error screen with "Retry".
    static func targetIsGone(_ error: Error) -> Bool {
        if case APIError.refused = error { return true }
        return false
    }
}

/// Conversation list row: a `chats.previews` snapshot (`ChatPreviewInfo`) and the tail of the chat journal.
struct ConversationRow: Equatable, Sendable {
    enum Preview: Equatable, Sendable {
        case text(String)
        case attachment
        /// Message without text and attachment: card, form.
        case message
        /// No messages.
        case hint
    }

    let chatID: Int64
    private(set) var preview = Preview.hint
    /// The last message is the visitor's: the preview starts with "You:".
    private(set) var isOwn = false
    /// The message the preview quotes: the row takes the translation from it when translation is on and already there.
    private(set) var messageID: Int64?
    private(set) var date: Date?
    let unread: Int
    private(set) var isResolved = false
    /// Waiting for the team: handoff without an assignee. Known only from the journal, the snapshot lacks it.
    private(set) var isWaiting = false

    /// - Parameters:
    ///   - snapshot: `chats.previews` row; `nil` — the chat appeared after the snapshot.
    ///   - tail: chat journal by ascending pts. The snapshot is not updated live: a newer message replaces it.
    init?(chatID: Int64, snapshot: Data?, unread: Int, tail: [UpdateEnvelope] = [], ownID: Int64? = nil) {
        (self.chatID, self.unread) = (chatID, unread)
        let json = snapshot.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? JSON }
        let last = json?.object("lastMessage")
        if let last {
            date = last.string("timestamp").flatMap(ChatConfig.date)
            isOwn = last.string("senderKind") == "HUMAN"
            messageID = last.int("messageId")
            preview = Self.preview(text: last.string("text"), hasMedia: last.string("mediaType") != nil)
        }
        isResolved = json?.string("dialogStatus") == "RESOLVED"

        let feed = ChatFeed(events: tail, ownID: ownID)
        // The snapshot is not updated live: a discussion event in the journal is newer than its status.
        if feed.discussionID != nil { isResolved = feed.isClosed }
        isWaiting = feed.isWaiting
        guard let message = feed.messages.last else {
            if json == nil { return nil }
            return
        }
        let isSame = message.id == last?.int("messageId")
        guard isSame || message.date >= date ?? .distantPast else { return }
        (isOwn, messageID, preview) = (message.isOwn, message.id, Self.preview(text: message.text, hasMedia: message.mediaID != nil))
        // Same message as in the snapshot: the journal knows only a text edit, the snapshot's conversation status is
        // more reliable.
        if !isSame { (date, isResolved) = (message.date, feed.isClosed) }
    }

    private static func preview(text: String?, hasMedia: Bool) -> Preview {
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .text(text) }
        return hasMedia ? .attachment : .message
    }

    /// Counter on the row: above 99 — "99+".
    var badge: String? { unread > 0 ? (unread > 99 ? "99+" : "\(unread)") : nil }

    /// Which conversation a question continues (section 9, "Which conversation to open"); `nil` — a new one. An
    /// unread reply opens by itself, even resolved or old; otherwise the latest one, if it is not resolved and either
    /// waits for the team or is less than a day old.
    static func toContinue(_ rows: [ConversationRow], now: Date = Date()) -> Int64? {
        let older = { (a: ConversationRow, b: ConversationRow) in (a.date ?? .distantPast, a.chatID) < (b.date ?? .distantPast, b.chatID) }
        if let unread = rows.filter({ $0.unread > 0 }).max(by: older) { return unread.chatID }
        guard let last = rows.max(by: older), !last.isResolved else { return nil }
        return last.isWaiting || last.date.map { now.timeIntervalSince($0) < 24 * 3600 } ?? true ? last.chatID : nil
    }

    /// Unresolved above resolved, newer first within each.
    static func sorted(_ rows: [ConversationRow]) -> [ConversationRow] {
        rows.sorted { a, b in
            if a.isResolved != b.isResolved { return !a.isResolved }
            return (a.date ?? .distantPast, a.chatID) > (b.date ?? .distantPast, b.chatID)
        }
    }

    /// How to show the row time: the older the message, the coarser.
    enum Age: Equatable { case justNow, time, yesterday, weekday, date }

    static func age(of date: Date, now: Date = Date(), calendar: Calendar = .current) -> Age {
        if now.timeIntervalSince(date) < 60 { return .justNow }
        if calendar.isDate(date, inSameDayAs: now) { return .time }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        return days == 1 ? .yesterday : days < 7 ? .weekday : .date
    }
}

/// The "we are away" line on Home is free agent text without translation. Shown only if written in the script
/// of the interface language; otherwise our translated line.
enum Script {
    private static let ranges: [String: [ClosedRange<UInt32>]] = [
        "latin": [0x41...0x5A, 0x61...0x7A, 0xC0...0x24F],
        "cyrillic": [0x400...0x52F],
        "greek": [0x370...0x3FF],
        "arabic": [0x600...0x6FF, 0x750...0x77F],
        "devanagari": [0x900...0x97F],
        "hangul": [0x1100...0x11FF, 0xAC00...0xD7AF],
        "kana": [0x3040...0x30FF],
        "han": [0x4E00...0x9FFF],
    ]
    private static let byLanguage: [String: [String]] = [
        "ru": ["cyrillic"], "uk": ["cyrillic"], "bg": ["cyrillic"], "el": ["greek"], "ar": ["arabic"], "hi": ["devanagari"],
        "ko": ["hangul"], "ja": ["kana", "han"], "zh-Hans": ["han"],
    ]

    /// Half the letters or more are in the language's script. Text without letters (digits, emoji) claims nothing.
    static func isWritten(_ text: String, in language: String) -> Bool {
        let expected = (byLanguage[language] ?? ["latin"]).flatMap { ranges[$0] ?? [] }
        let all = ranges.values.flatMap { $0 }
        var (matching, total) = (0, 0)
        for scalar in text.unicodeScalars where all.contains(where: { $0.contains(scalar.value) }) {
            total += 1
            if expected.contains(where: { $0.contains(scalar.value) }) { matching += 1 }
        }
        return matching * 2 >= total
    }
}

// MARK: Help Center

/// Help Center main page from a pair of responses: `/collections` and the first page of `/articles`.
enum HelpHome: Equatable {
    case collections([HelpCollection])
    /// No collections: articles as a list. `next` is the next page cursor.
    case list([HelpArticle], next: String?)
    case failed

    /// If there are collections they are shown, otherwise the flat list, even an empty one. Error only when there is
    /// nothing to show: no collections or they did not arrive, and the list did not arrive. `nil` — request failed.
    init(collections: [HelpCollection]?, page: (articles: [HelpArticle], next: String?)?) {
        if let collections, !collections.isEmpty {
            self = .collections(collections)
        } else if let page {
            self = .list(page.articles, next: page.next)
        } else {
            self = .failed
        }
    }

    /// The next page cursor is stale: `success: false` with `INVALID_CURSOR`. Only then is the list requested once
    /// from the first page; any other error keeps what is shown and removes "Show more".
    static func isStaleCursor(_ error: Error) -> Bool {
        if case APIError.refused(_, _, "INVALID_CURSOR") = error { return true }
        return false
    }

    /// Pages are merged by `slug` without duplicates: a cursor is not a snapshot, an edited article comes twice.
    static func merged(_ shown: [HelpArticle], _ page: [HelpArticle]) -> [HelpArticle] {
        shown + page.filter { fresh in !shown.contains { $0.slug == fresh.slug } }
    }

    /// After `INVALID_CURSOR`: what is shown stays, the first page is merged into it, the cursor is that page's.
    /// If it did not arrive either, what is shown stays without "Show more".
    static func restarted(_ shown: [HelpArticle], first: (articles: [HelpArticle], next: String?)?) -> HelpHome {
        .list(merged(shown, first?.articles ?? []), next: first?.next)
    }
}

struct HelpArticle: Equatable, Sendable {
    let slug: String
    let title: String
    let summary: String?

    init?(_ json: JSON) {
        guard let slug = json.string("slug"), let title = json.string("title") else { return nil }
        (self.slug, self.title, summary) = (slug, title, json.string("description"))
    }
}

/// Collection: sections with articles. Empty sections and collections are not shown.
struct HelpCollection: Equatable, Sendable {
    struct Section: Equatable, Sendable {
        let name: String
        let articles: [HelpArticle]
    }

    let slug: String
    let name: String
    let summary: String?
    /// Emoji or a short sign, as sent by the Portal.
    let icon: String?
    let color: String?
    let sections: [Section]

    var articleCount: Int { sections.reduce(0) { $0 + $1.articles.count } }

    /// Articles for Home: the first ones from the collections in order (collection, section, article), no duplicates.
    static func firstArticles(_ collections: [HelpCollection], limit: Int) -> [HelpArticle] {
        var seen: Set<String> = []
        let all = collections.flatMap(\.sections).flatMap(\.articles).filter { seen.insert($0.slug).inserted }
        return Array(all.prefix(limit))
    }

    init?(_ json: JSON) {
        guard let slug = json.string("slug"), let name = json.string("name") else { return nil }
        (self.slug, self.name, summary) = (slug, name, json.string("description"))
        (icon, color) = (json.string("icon"), json.string("color"))
        sections = json.objects("sections").compactMap { section in
            let articles = section.objects("articles").compactMap(HelpArticle.init)
            return articles.isEmpty ? nil : Section(name: section.string("name") ?? "", articles: articles)
        }
        if sections.isEmpty { return nil }
    }
}

struct HelpArticleBody: Equatable, Sendable {
    let title: String
    let content: String
    /// `MARKDOWN`, `HTML` or `SLATE_JSON`.
    let format: String
    let updatedAt: Date?

    init?(_ json: JSON) {
        guard let title = json.string("title"), let content = json["content"] as? String else { return nil }
        format = (json.string("contentFormat") ?? "MARKDOWN").uppercased()
        (self.title, updatedAt) = (title, json.string("updatedAt").flatMap(ChatConfig.date))
        self.content = Self.strippingTitle(content, title: title, format: format)
    }

    /// The title already stands above the article: the first heading of the text that repeats it is removed.
    static func strippingTitle(_ content: String, title: String, format: String) -> String {
        func same(_ heading: String) -> Bool {
            let plain = heading.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            return plain.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(title.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
        }
        let pattern = format == "HTML" ? #"^\s*<h[12][^>]*>(.*?)</h[12]>\s*"# : format == "MARKDOWN" ? #"^\s*#{1,2}[ \t]+([^\n]*)\n*"# : nil
        guard let pattern, let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: content, range: NSRange(content.startIndex..., in: content)),
              let heading = Range(match.range(at: 1), in: content), let whole = Range(match.range, in: content),
              same(String(content[heading])) else { return content }
        return String(content[whole.upperBound...])
    }
}

/// A stream frame of `POST /public/knowledge/answer`. Unknown types are skipped.
enum AnswerFrame: Equatable, Sendable {
    case started
    case source(slug: String, title: String)
    case delta(String)
    case done(fallback: Bool)
    case error(code: String, retryable: Bool)

    init?(_ json: JSON) {
        switch json.string("type") {
        case "Started": self = .started
        // The document calls the frame `SourceRef`, the widget server sends `Source`: both are accepted.
        case "Source", "SourceRef":
            guard let slug = json.string("slug") else { return nil }
            self = .source(slug: slug, title: json.string("title") ?? slug)
        case "TextDelta": self = .delta(json["delta"] as? String ?? "")
        case "Done": self = .done(fallback: json.bool("fallback") ?? false)
        case "Error": self = .error(code: json.string("code") ?? "", retryable: json.bool("retryable") ?? false)
        // A refusal before the stream comes as a body without `type`.
        case nil where json["code"] is String: self = .error(code: json.string("code") ?? "", retryable: json.bool("retryable") ?? false)
        default: return nil
        }
    }

    /// An SSE stream line: a frame is a single `data: {…}` line. Comments, `event:` and empty lines are skipped.
    /// ponytail: multi-line `data:` is not joined — the server sends JSON on one line.
    init?(line: String) {
        guard line.hasPrefix("data:"),
              let json = (try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8))) as? JSON else { return nil }
        self.init(json)
    }
}

/// AI answer in search as frames arrive.
struct AnswerState: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case streaming
        case done
        /// Articles do not cover the question or the answer was withdrawn by policy: "Talk to a human" remains.
        case noAnswer
        case failed(retryable: Bool)
    }

    private(set) var text = ""
    private(set) var sources: [(slug: String, title: String)] = []
    private(set) var phase = Phase.streaming

    static func == (a: AnswerState, b: AnswerState) -> Bool {
        a.text == b.text && a.phase == b.phase && a.sources.map(\.slug) == b.sources.map(\.slug)
    }

    mutating func apply(_ frame: AnswerFrame) {
        guard phase == .streaming else { return }
        switch frame {
        case .started: break
        case .source(let slug, let title):
            if !sources.contains(where: { $0.slug == slug }) { sources.append((slug, title)) }
        case .delta(let delta): text += delta
        case .done(let fallback):
            phase = fallback || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .noAnswer : .done
        case .error(let code, let retryable):
            // Policy withdrew the answer: the text already shown is removed along with the sources.
            if code == "content_policy" { (text, sources, phase) = ("", [], .noAnswer) } else { phase = .failed(retryable: retryable) }
        }
    }

    /// The stream ended without `Done`: the answer is cut off.
    mutating func finish() {
        if phase == .streaming { phase = .failed(retryable: true) }
    }
}
