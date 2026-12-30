import Foundation
import NaturalLanguage

// Chat screen numbers and rules checked without a screen: native client spec, sections 5, 6 and 9.

/// What the server accepts as an attachment. A copy of the server's media settings; the upload URL doc is outdated.
enum UploadRules {
    static let maxCount = 10
    static let maxSize: Int64 = 50 << 20
    /// Executables and scripts: their own refusal line, clearer than "type not supported".
    static let blocked: Set<String> = [
        "exe", "bat", "cmd", "com", "scr", "msi", "sh", "js", "jar", "apk", "app", "dmg", "vbs", "ps1", "dll", "ipa",
    ]
    /// The type is taken from the extension, not from the system: the server checks both the extension and the
    /// declared type, and the system names some types differently. HEIC is not listed: a gallery photo is sent as
    /// JPEG. The server accepts `.svg`, but it is executable markup, so it is intentionally absent here.
    static let types: [String: String] = [
        "jpg": "image/jpeg", "jpeg": "image/jpeg", "png": "image/png", "gif": "image/gif", "webp": "image/webp", "bmp": "image/bmp",
        "mp4": "video/mp4", "mov": "video/quicktime", "avi": "video/x-msvideo", "mkv": "video/x-matroska", "wmv": "video/x-ms-wmv",
        "mp3": "audio/mpeg", "wav": "audio/wav", "ogg": "audio/ogg", "m4a": "audio/mp4",
        "pdf": "application/pdf", "doc": "application/msword", "txt": "text/plain", "rtf": "text/rtf", "csv": "text/csv",
        "xls": "application/vnd.ms-excel",
        "docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        "xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        "zip": "application/zip", "rar": "application/x-rar-compressed", "7z": "application/x-7z-compressed",
        "tar": "application/x-tar", "gz": "application/gzip",
    ]

    static func type(forExtension ext: String) -> String? { types[ext.lowercased()] }

    /// What the built-in preview opens: the types above and what an agent may send besides. The preview renders
    /// whatever it is given, so markup that runs (HTML, SVG, a web archive) is not here: it is offered for saving.
    static let previewable = Set(types.keys).union(["heic", "heif", "tif", "tiff", "m4v", "aac", "ppt", "pptx", "key", "pages", "numbers"])

    /// Refusal string key, or `nil` if the file is fine. Refused before upload: the server would answer the same, but
    /// later.
    static func problem(extension ext: String, size: Int64, alreadyChosen: Int) -> String? {
        if alreadyChosen >= maxCount { return "attachment.error.tooMany" }
        if blocked.contains(ext.lowercased()) { return "attachment.error.blockedType" }
        if size > maxSize { return "attachment.error.tooLarge" }
        return type(forExtension: ext) == nil ? "attachment.error.unsupportedType" : nil
    }
}

/// When an incoming message counts as read.
enum ReadRule {
    /// How long a message must stay on screen.
    static let dwell: TimeInterval = 0.6

    /// At least half visible; a message taller than the feed window: when it fills half the window.
    static func isSeen(top: Double, bottom: Double, viewportTop: Double, viewportBottom: Double) -> Bool {
        let height = bottom - top, viewport = viewportBottom - viewportTop
        guard height > 0, viewport > 0 else { return false }
        return min(bottom, viewportBottom) - max(top, viewportTop) >= min(height, viewport) / 2
    }
}

/// Ratings of AI answers. One per discussion, as in the web widget (`ai-resolution`), not per message or screen: they
/// live in the core, leaving the chat does not lose them. Written to disk only with consent.
struct AnswerVerdicts: Equatable {
    enum Mark: Equatable { case ask, up, down }
    enum Step: Equatable {
        /// Outcome for `chat.resolution.signal`.
        case signal(String)
        /// First 👎: no signal, "no" goes out as a visitor message and AI answers again.
        case tryAgain
    }

    /// Given in this launch: `true` is 👍 (`CONFIRMED`), `false` is the second 👎 (`HANDOFF`).
    private(set) var given: [String: Bool] = [:]
    /// The discussion's first 👎: which answer it is under. Memory only, as in the web widget.
    private(set) var declined: [String: Int64] = [:]
    /// Discussions rated in past launches: their answers no longer have buttons.
    private var earlier: [String]

    /// - Parameter stored: keys of rated discussions, comma-separated.
    init(stored: String? = nil) { earlier = stored?.split(separator: ",").map(String.init) ?? [] }

    /// While the discussion is unknown there is one key per chat: even then a rating is not asked answer after answer.
    static func key(chat: Int64, discussion: Int64?) -> String { "\(chat):\(discussion ?? 0)" }

    /// What to remember; `nil` means nothing.
    /// ponytail: last 200 discussions, as in the web widget; if that's not enough, store per chat.
    var stored: String? {
        let keys = earlier.filter { given[$0] == nil } + given.keys.sorted()
        return keys.isEmpty ? nil : keys.suffix(200).joined(separator: ",")
    }

    /// What is under the answer `answer`; `nil` means no buttons.
    func mark(_ key: String, answer: Int64) -> Mark? {
        if let helpful = given[key] { return helpful ? .up : .down }
        if earlier.contains(key) { return nil }
        return declined[key] == answer ? .down : .ask
    }

    /// A tap on 👍 or 👎 under an answer. `nil` means already rated, nothing to do.
    mutating func rate(_ key: String, answer: Int64, helpful: Bool) -> Step? {
        guard mark(key, answer: answer) == .ask else { return nil }
        if !helpful, declined[key] == nil {
            declined[key] = answer
            return .tryAgain
        }
        given[key] = helpful
        return .signal(helpful ? "CONFIRMED" : "HANDOFF")
    }

    /// The signal was not sent: the rating can be given again.
    mutating func retract(_ key: String) { given[key] = nil }
}

/// Translation in chat (native client spec, section 9): the visitor's answer, showing the original and the translation
/// cache. One per core: the answer and translations are needed by both the feed and the conversation rows on Home.
/// The translation offer belongs to the conversation screen, not here: it appears where the team writes in another
/// language, not in all conversations at once.
struct TranslationState: Equatable {
    /// Whether to offer translating the conversation: the team writes in a language other than the interface's. Judged
    /// on device by the last three incoming messages, from 20 characters, confidence above 0.8 (native client spec,
    /// section 9). Not in a conversation without incoming messages.
    static func isForeign(_ incoming: [String], interface: String) -> Bool {
        let sample = incoming.suffix(3).joined(separator: "\n")
        guard sample.count >= 20 else { return false }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        guard let guess = recognizer.languageHypotheses(withMaximum: 1).first, guess.value > 0.8 else { return false }
        return (L10n.match(guess.key.rawValue) ?? guess.key.rawValue) != interface
    }

    /// Pause before retrying after `429`: `Retry-After` with random jitter up to half of it, at most 60 s in total.
    static func retryPause(_ retryAfter: TimeInterval, jitter: Double = .random(in: 0...1)) -> TimeInterval {
        // `Retry-After: nan` parses as a number and passes through `min`/`max`: a NaN pause crashes `Task.sleep`.
        let floor = retryAfter.isNaN ? 0 : min(max(retryAfter, 0), 60)
        return floor + jitter * min(floor / 2, 60 - floor)
    }

    /// The server refused: no translation until the end of the launch.
    var available = true
    /// Translation turned on by the visitor.
    private(set) var enabled = false
    /// An answer is already given, in this launch or remembered from a past one: the offer is not shown again.
    private(set) var asked = false
    /// The visitor is viewing the original, the whole chat at once. Memory only.
    private(set) var showsOriginal = false
    /// Translations by `messageId`, until the end of the launch.
    var texts: [Int64: String] = [:]
    /// Hashes of the texts the server answered for, by `messageId`, whether or not it translated them: a message is
    /// not asked about again until edited.
    private var answered: [Int64: Int] = [:]

    /// - Parameter stored: the remembered answer, `on` or `off`.
    init(stored: String? = nil) {
        if stored == "on" || stored == "off" { (enabled, asked) = (stored == "on", true) }
    }

    /// What to remember: `on`, `off` or nothing while there is no answer.
    var stored: String? { asked ? (enabled ? "on" : "off") : nil }
    var isOn: Bool { available && enabled }
    /// "Translation" toggle in the chat menu: while this conversation shows an offer or an answer is already given.
    func showsSwitch(offered: Bool) -> Bool { available && (asked || offered) }

    /// Visitor's answer: offer button, close cross or menu toggle.
    mutating func answer(_ on: Bool) {
        (enabled, asked) = (on, true)
        if on { showsOriginal = false } // turning it on again brings the translation back to the screen
    }

    mutating func toggleOriginal() { showsOriginal.toggle() }

    /// What goes into one request: up to 50 messages and 10 000 characters, which the server counts in UTF-16 units.
    /// A message over the limit by itself is never sent: a refusal would turn translation off for the whole launch.
    func batch(_ messages: [(id: Int64, text: String)]) -> [Int64: String] {
        let limit = 10_000
        var batch: [Int64: String] = [:]
        var size = 0
        let wanted = messages.filter { answered[$0.id] != $0.text.hashValue && $0.text.utf16.count <= limit }
        for message in wanted.suffix(50) where size + message.text.utf16.count <= limit {
            batch[message.id] = message.text
            size += message.text.utf16.count
        }
        return batch
    }

    /// The server answered for `batch`; `translated` is keyed by the same numbers as strings.
    mutating func receive(_ translated: [String: String], for batch: [Int64: String]) {
        for (id, text) in batch {
            (texts[id], answered[id]) = (translated["\(id)"], text.hashValue)
        }
    }

    /// The visitor or the interface language changed: the translations are of another conversation or into another
    /// language.
    mutating func forgetTexts() { (texts, answered) = ([:], [:]) }

    /// A message's translation, if it is currently shown: in the feed and wherever the message is quoted.
    func shown(_ id: Int64) -> String? { isOn && !showsOriginal ? texts[id] : nil }

    /// Which messages get the "Translated" mark: the last in each group with at least one translated message.
    /// `groups` are consecutive messages from one sender, in feed order.
    func marks(_ groups: [[Int64]]) -> Set<Int64> {
        guard isOn else { return [] }
        return Set(groups.compactMap { group in group.contains { texts[$0] != nil } ? group.last : nil })
    }
}

/// Dwell countdown for each incoming message on screen: read is what stayed for `ReadRule.dwell` without leaving.
struct ReadDwell {
    private var since: [Int64: TimeInterval] = [:]

    /// - Parameter seen: unread incoming messages currently visible per `ReadRule.isSeen`.
    /// - Returns: `ripe`: those that stayed long enough; `next`: when to check again if any are still waiting.
    mutating func update(seen: Set<Int64>, now: TimeInterval) -> (ripe: Set<Int64>, next: TimeInterval?) {
        since = since.filter { seen.contains($0.key) } // left the screen before the time was up: the countdown starts over
        for id in seen where since[id] == nil { since[id] = now }
        let ripe = Set(since.filter { now - $0.value >= ReadRule.dwell }.keys)
        let next = since.filter { !ripe.contains($0.key) }.values.min().map { $0 + ReadRule.dwell - now }
        return (ripe, next)
    }

    mutating func reset() { since = [:] }
}

/// When long text collapses under "Show more". Measured by height, not by character count.
enum FoldRule {
    /// Collapsed text height and the least worth hiding, at the base font size: about 14 and 3 web widget lines.
    static let height = 320.0, slack = 64.0

    /// - Parameter scale: how many times larger the font is than base: thresholds grow with it.
    static func folds(textHeight: Double, scale: Double = 1) -> Bool { textHeight > (height + slack) * scale }

    /// How many lines stay visible: a whole number, so a line is not cut in half.
    static func lines(pitch: Double, scale: Double = 1) -> Int { max(1, Int(height * scale / pitch)) }
}

/// A Slate article reads as text: top-level paragraphs on new lines.
/// ponytail: Slate markup (bold, lists, links) is lost; parse nodes once such articles appear in knowledge bases.
enum Slate {
    static func plainText(_ json: String) -> String {
        func text(_ node: Any) -> String {
            if let nodes = node as? [Any] { return nodes.map(text).joined() }
            guard let node = node as? [String: Any] else { return "" }
            return node["text"] as? String ?? text(node["children"] ?? [])
        }
        guard let root = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [Any] else { return json }
        return root.map(text).joined(separator: "\n\n")
    }
}

/// How a new feed row should appear on screen.
enum Arrival: Equatable {
    /// New message: fades in and rises into place.
    case rise
    /// Answer in place of "Thinking…" or "typing": only fades in.
    case fade
    /// Own message reached the server: turns from translucent "sending" to solid.
    case settle
    /// A row replaced a neighbor of the same kind ("typing" → "Thinking…"): no motion.
    case still
}

/// What appeared in the feed before the person's eyes. History from the top and the first load do not count:
/// only what happened just now moves.
enum ArrivalRule {
    /// - Parameters:
    ///   - old: rows of the previous render; empty means first load, no motion.
    ///   - isOwn: whether the message with this number is own.
    /// - Returns: new rows below the last previous message, in order. Form cards and the translation offer always sit
    ///   under the feed, so the "bottom" is counted from messages, not from the end of the list.
    static func arrivals(from old: [ChatRow], to new: [ChatRow], isOwn: (Int64) -> Bool) -> [(row: ChatRow, style: Arrival)] {
        let known = Set(old)
        func isFeed(_ row: ChatRow) -> Bool {
            switch row {
            case .message, .outgoing, .note, .rating, .upload, .opener, .date, .unread, .loader: true
            default: false
            }
        }
        guard !known.isEmpty else { return [] }
        let anchor = new.lastIndex { known.contains($0) && isFeed($0) } ?? -1
        let gone = known.subtracting(new)
        var sentLanded = gone.contains { if case .outgoing = $0 { true } else { false } }
        let wasWaiting = gone.contains(.stream) || gone.contains(.typing)
        return new[(anchor + 1)...].filter { !known.contains($0) }.map { row in
            switch row {
            case .message(let id) where sentLanded && isOwn(id):
                sentLanded = false
                return (row, .settle)
            case .message where wasWaiting: return (row, .fade)
            case .stream where gone.contains(.typing), .typing where gone.contains(.stream): return (row, .still)
            case .message, .outgoing, .upload, .opener, .rating, .stream, .typing: return (row, .rise)
            default: return (row, .fade)
            }
        }
    }
}

/// Swipe to reply: an incoming message is pulled from the line start toward its end. Up to the threshold it follows
/// the finger, beyond it barely moves: showing that the gesture will already trigger.
enum SwipeReplyRule {
    static let threshold = 56.0, limit = 80.0

    /// Message offset for finger displacement `dx`; positive is toward the line end.
    static func offset(_ dx: Double) -> Double {
        let pull = max(0, dx)
        return pull <= threshold ? pull : min(limit, threshold + (pull - threshold) / 4)
    }

    static func isArmed(_ dx: Double) -> Bool { dx >= threshold }
}

/// Line under the name in the header and the status dot. Order as in the web widget header: AI, typing, closed,
/// availability.
enum HeaderStatus: Equatable {
    /// "Replies instantly", without a dot: AI has no "online".
    case ai
    /// A human is typing: "Agent is typing...", the dot pulses.
    case typing
    case resolved, closed
    case online, inHours, away

    /// - Parameters:
    ///   - operatorStatus: status of this conversation's assignee: `ONLINE`, `AWAY`, `OFFLINE` from `chats.previews`
    ///     and
    ///     `USER_STATUS_CHANGED`; `nil` means no assignee or unknown status. It outranks organization availability
    ///     both ways, as in the web widget header: a person present in the conversation is "Online" even when the
    ///     organization is closed.
    ///   - alwaysOnline: `general.availabilityMode: ALWAYS_ONLINE`: an inactive agent does not downgrade the status.
    static func resolve(
        aiAnswers: Bool, humanTyping: Bool, ending: ChatFeed.Ending?, availability: ChatConfig.Availability,
        operatorStatus: String? = nil, alwaysOnline: Bool = false
    ) -> HeaderStatus {
        // A finished conversation does not reply "instantly", even when AI answers: the header says it is finished.
        if aiAnswers, ending == nil { return .ai }
        if humanTyping { return .typing }
        if let ending { return ending == .resolved ? .resolved : .closed }
        switch operatorStatus?.uppercased() {
        case "ONLINE": return .online
        case "AWAY", "OFFLINE": if !(availability == .online && alwaysOnline) { return .away }
        default: break
        }
        switch availability {
        case .online: return .online
        case .inHours: return .inHours
        case .away: return .away
        }
    }
}

/// "Thinking" right after own message that AI will answer: seconds pass before the first server event about typing
/// or streaming, and the feed would be silent all that time. The web widget waits for the event; here the row appears
/// on send. It always has an end: an answer or an agent message (the last message is no longer own), a stream (its row
/// takes the same place), handoff to the team (`aiAnswers`), send refusal, connection loss and a time limit.
enum AwaitedAnswer {
    /// The server should not be silent longer than this; after the limit the row goes away instead of hanging.
    static let limit: TimeInterval = 30

    /// - Parameters:
    ///   - sentAt: when the screen sent the last message; `nil` means it did not send.
    ///   - lastIsOwn: the last feed message is own and not rejected by the server.
    static func isShown(sentAt: Date?, now: Date, aiAnswers: Bool, connected: Bool, lastIsOwn: Bool) -> Bool {
        guard let sentAt, aiAnswers, connected, lastIsOwn else { return false }
        return now.timeIntervalSince(sentAt) < limit
    }
}

/// Trigger's proactive message that opens the chat (`SEND_MESSAGE`), and the data collection form (`COLLECT_DATA`).
/// Chosen by the trigger engine (`TriggerRules`), one trigger per chat opening: a message has `text`, a form has
/// `fields`.
struct ProactiveOpener: Equatable {
    struct Field: Equatable {
        let id: String
        let label: String
        /// `text`, `email`, `phone`. `select` comes without options and is drawn as text, as in the web widget.
        let type: String
        let required: Bool
    }

    let triggerID: Int64
    var text: String?
    var fields: [Field] = []

    /// Form answers go as one visitor message: "Label: value" per line, empty ones skipped: the web widget's format.
    static func answer(_ fields: [Field], _ values: [String: String]) -> String {
        fields.compactMap { field in
            let value = (values[field.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : "\(field.label): \(value)"
        }.joined(separator: "\n")
    }

    /// The same answers for `chat.trigger.collect.submit`, which saves them on the visitor's contact. The server's
    /// caps, counted its way, in UTF-16 units: 10 answers, a `fieldId` up to 100, a value up to 500. Empty ones are
    /// skipped.
    static func answers(_ fields: [Field], _ values: [String: String]) -> [[String: String]] {
        let filled = fields.compactMap { field -> [String: String]? in
            var value = (values[field.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, field.id.utf16.count <= 100 else { return nil }
            while value.utf16.count > 500 { value.removeLast() }
            return ["fieldId": field.id, "value": value]
        }
        return Array(filled.prefix(10))
    }

    /// What the visitor has to correct after the route answered: field → string key. Any other refusal — the trigger
    /// was switched off, an operator's value has priority — is the same however often the form is sent, so it is
    /// not listed and the answers go on to the team as a message.
    static func corrections(_ reply: [String: Any], asked: [[String: String]]) -> [String: String] {
        var keys: [String: String] = [:]
        for error in reply.objects("errors") {
            guard let field = error.string("fieldId"), asked.contains(where: { $0["fieldId"] == field }),
                  let key = error.string("code").flatMap({ FieldRefusal.correctable[$0] }) else { continue }
            keys[field] = key
        }
        return keys
    }
}

/// Field refusals the visitor can do something about, as string keys: one table for the pre-chat form and the
/// trigger form, which share the server's response.
enum FieldRefusal {
    static let correctable = [
        "INVALID_EMAIL": "prechat.error.email",
        "INVALID_PHONE": "prechat.error.phone",
        // No `+`, and the organization's time zone does not tell the country.
        "PHONE_COUNTRY_CODE_REQUIRED": "prechat.error.phoneCountry",
    ]
}

/// Product tile button: native client spec, section 14.
enum ProductButton: Equatable {
    /// "Add to cart": the app's handler is set, the tile has a variant, the product is not sold out.
    case add
    /// The handler is running: the button is busy, another tap does nothing.
    case busy
    /// "In cart": until the chat screen closes. The SDK does not know what is really in the cart.
    case inCart
    /// "Open": the product page is the only thing to offer.
    case open
    case none

    /// - Parameter variantID: an opaque string, format not checked; empty means no variant.
    init(hasHandler: Bool, variantID: String?, available: Bool?, hasURL: Bool, isBusy: Bool = false, isAdded: Bool = false) {
        if hasHandler, variantID?.isEmpty == false, available != false {
            self = isAdded ? .inCart : isBusy ? .busy : .add
        } else {
            self = hasURL ? .open : .none
        }
    }

    /// Key of the tile state on screen: the same tile in two messages is two tiles.
    static func key(messageID: Int64, productRef: String, variantID: String?) -> String {
        "cart:\(messageID):\(productRef):\(variantID ?? "")"
    }
}

/// A link whose text names one site while its address leads to another, or to a phone or a mailbox: the classic
/// disguise. The text stays as written, and the real address is added after it. Nothing in the chat shows an address
/// otherwise.
enum LinkLabel {
    /// Direction controls: inside a link text they reverse how an address reads on screen.
    private static let direction: ClosedRange<Unicode.Scalar> = "\u{202A}"..."\u{202E}"
    private static let isolates: ClosedRange<Unicode.Scalar> = "\u{2066}"..."\u{2069}"

    static func turnsText(_ scalar: Unicode.Scalar) -> Bool { direction.contains(scalar) || isolates.contains(scalar) }

    /// One paragraph without direction controls: empty lines would push the real address out of a label of a few lines.
    static func plain(_ label: String) -> String {
        String(String.UnicodeScalarView(label.unicodeScalars.filter { !turnsText($0) })).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The link text as it reads on screen: with what stands right against it on both sides, up to a space.
    /// `[yourbank](…).com` reads as one name though only half of it is the link.
    static func reach(of link: NSRange, in text: NSString) -> NSRange {
        var (start, end) = (link.location, NSMaxRange(link))
        func solid(_ index: Int) -> Bool { Unicode.Scalar(text.character(at: index)).map { !$0.properties.isWhitespace } ?? true }
        while start > 0, solid(start - 1) { start -= 1 }
        while end < text.length, solid(end) { end += 1 }
        return NSRange(location: start, length: end - start)
    }

    private static func bare(_ host: String) -> String { host.hasPrefix("www.") ? String(host.dropFirst(4)) : host }

    /// Where an address leads: how to show it, and its sites. A phone has none, a letter may go to several mailboxes.
    private static func target(_ url: URL) -> (shown: String, sites: [String])? {
        switch url.scheme?.lowercased() {
        case "http", "https": return url.host.map { bare($0.lowercased()) }.map { ($0, [$0]) }
        case "mailto", "tel":
            // As written in the address, percent-encoded: a decoded one could carry a text of its own.
            let parts = url.absoluteString.drop { $0 != ":" }.dropFirst().drop { $0 == "/" }.prefix { $0 != "#" }
                .split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            // `mailto:?to=`, `cc` and `bcc` name recipients too.
            let fields = (parts.count > 1 && url.scheme?.lowercased() == "mailto" ? parts[1] : "").split(separator: "&").map { $0.split(separator: "=", maxSplits: 1) }
            let recipients = fields.filter { $0.count == 2 && ["to", "cc", "bcc"].contains(($0[0].removingPercentEncoding ?? "").lowercased()) }.map { $0[1] }
            let shown = (parts.prefix(1) + recipients).filter { !$0.isEmpty }.joined(separator: ",")
            // Each recipient on its own: one that does not decode or has no `@` hides none of the others and counts as
            // a foreign site, an empty name that matches nothing.
            func split(_ text: String) -> [String] { text.split { $0 == "," || $0 == ";" }.map(String.init) }
            let boxes = split(shown).flatMap { split($0.removingPercentEncoding ?? $0) }.map { $0.lowercased() }
            return shown.isEmpty ? nil : (shown, boxes.map { box in box.lastIndex(of: "@").map { bare(String(box[box.index(after: $0)...])) } ?? "" })
        default: return nil
        }
    }

    /// The text of a link and the sites it names. One text is read once, however many links it is checked against.
    final class Named {
        /// Invisible characters split a name without changing how it reads: the text is checked without them.
        private let seen: NSString
        private(set) lazy var sites: Set<String> = {
            let names = (LinkLabel.site?.matches(in: seen as String, range: NSRange(location: 0, length: seen.length)) ?? [])
                .map { $0.range(at: 1) }.filter { $0.location != NSNotFound }.map { seen.substring(with: $0).lowercased() }
            return Set((LinkLabel.addresses(in: seen).compactMap { $0.url?.host?.lowercased() } + Set(names).map(ascii)).map(bare))
        }()

        init(_ label: String) {
            seen = String(String.UnicodeScalarView(label.unicodeScalars.filter { $0.properties.generalCategory != .format })) as NSString
        }

        func contains(_ address: String) -> Bool { seen.range(of: address, options: .literal).location != NSNotFound }
    }

    /// Creating one takes longer than reading a line with it.
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let longWord = try? NSRegularExpression(pattern: #"(?<!\S)\S{4097,}+"#)

    /// Addresses in plain text. The detector may read one address of 30,000 characters for half a minute: a word longer
    /// than any real address is passed over.
    static func addresses(in text: NSString) -> [NSTextCheckingResult] {
        let string = text as String
        var (found, start): ([NSTextCheckingResult], Int) = ([], 0)
        let long = longWord?.matches(in: string, range: NSRange(location: 0, length: text.length)).map(\.range) ?? []
        for word in long + [NSRange(location: text.length, length: 0)] {
            found += detector?.matches(in: string, range: NSRange(location: start, length: word.location - start)) ?? []
            start = NSMaxRange(word)
        }
        return found
    }

    /// Anything that reads as a site: without `https://` the detector passes over `.shop`, `.app`, `.bank` and others.
    /// A false match only adds an address to a link. Mailboxes and paths are read whole, the names in them are no sites.
    private static let site: NSRegularExpression? = {
        let letter = #"\p{L}\p{M}\p{N}_\-"#
        let name = #"[\#(letter)]++(?:\.[\#(letter)]++){0,8}\.\p{L}[\#(letter)]++"#
        let mailbox = #"[\#(letter).%+]{1,64}@[\#(letter)]++(?:\.[\#(letter)]++){0,9}"#
        return try? NSRegularExpression(pattern: #"(?<![\#(letter)])(?:\#(mailbox)|(\#(name))(?::\d{1,5})?(?:[/?#]\S*+)?)"#)
    }()

    /// A name as `URL.host` gives it: letters outside ASCII are encoded.
    private static func ascii(_ name: String) -> String {
        guard !name.utf8.allSatisfy({ $0 < 0x80 }) else { return name }
        let address = "https://" + name
        return detector?.firstMatch(in: address, range: NSRange(location: 0, length: address.utf16.count))?.url?.host?.lowercased() ?? name
    }

    /// ` (real.site)` when the text names another site, or the address hides its site behind a name before `@`;
    /// `nil` when the text is honest or names none. Several addresses: links that stand side by side read as one text.
    /// A phone or a mailbox behind the name of a site is shown whole, unless the text already has it.
    /// ponytail: a look-alike letter of another alphabet inside a name is not caught; compare scripts if it matters.
    static func disguise(_ label: Named, _ urls: [URL]) -> String? {
        let web = urls.filter { ["http", "https"].contains($0.scheme?.lowercased() ?? "") }
        let real = web.compactMap(target) + urls.filter { !web.contains($0) }.compactMap(target).filter { !label.contains($0.shown) }
        guard !real.isEmpty else { return nil }
        // A page of the same site under another subdomain is not a disguise.
        func same(_ one: String, _ other: String) -> Bool { one == other || one.hasSuffix("." + other) || other.hasSuffix("." + one) }
        let foreign = label.sites.contains { name in real.contains { $0.sites.isEmpty || $0.sites.contains { !same(name, $0) } } }
        guard foreign || web.contains(where: { $0.user != nil }) else { return nil }
        var shown: [String] = []
        for address in real.map(\.shown) where !shown.contains(address) { shown.append(address) }
        return " (\(shown.joined(separator: ", ")))"
    }

    static func honest(_ label: String, _ url: URL?) -> String {
        let label = plain(label)
        return label + (url.flatMap { disguise(Named(label), [$0]) } ?? "")
    }
}

/// Where a web view with an article may go. An article is loaded without an address of its own, as `about:blank`.
enum ArticleNavigation {
    /// - Parameter isLink: the visitor tapped a link; otherwise the page itself is loading, or its markup redirects.
    /// - Returns: a tapped link stays in the view only when it leads to a place in the same article (`#section`).
    static func allows(_ url: URL?, isLink: Bool) -> Bool {
        isLink ? section(url) != nil : url?.scheme == "about"
    }

    /// The section of the same article an address leads to. Cut from the text: `URL.fragment` is empty for `about:`.
    static func section(_ url: URL?) -> String? {
        guard let address = url?.absoluteString, address.hasPrefix("about:blank#") else { return nil }
        let name = String(address.dropFirst("about:blank#".count))
        return name.removingPercentEncoding ?? name
    }
}

extension String {
    /// The beginning that fits `limit` UTF-16 units, as the server counts, cut between characters.
    func prefix(utf16 limit: Int) -> String {
        var left = limit
        return String(prefix { character in
            left -= character.utf16.count
            return left >= 0
        })
    }
}

extension URL {
    /// A URL from a content block is store data: only http and https are accepted.
    static func web(_ string: String) -> URL? {
        guard let url = URL(string: string), url.isWeb else { return nil }
        return url
    }

    /// `https:///evil.com` has no host here, but the browser opens evil.com: such an address is not a link.
    private var isWeb: Bool { ["http", "https"].contains(scheme?.lowercased() ?? "") && host?.isEmpty == false }

    /// Where a link from the conversation may lead: web, mail and phone.
    var isOutward: Bool { isWeb || ["mailto", "tel"].contains(scheme?.lowercased() ?? "") }
}

/// What stands in place of the feed while it has no rows. There is one indicator on screen: either this one or the
/// connection bar.
enum EmptyFeed: Equatable {
    /// Still waiting for history: indicator.
    case loading
    /// There is history, but no connection and nothing to show: "no connection" and "Retry". The bar stays silent
    /// then.
    case offline
    /// The conversation is empty: greeting.
    case welcome
    /// The server closed chat to this client: the middle of the screen says so, not a line above the composer.
    case unavailable
    /// There are rows.
    case none

    /// - Parameters:
    ///   - expectsHistory: the conversation exists on the server or is not chosen yet. A new one has nothing to wait
    ///     for:
    ///     it is empty even without a connection.
    static func state(hasRows: Bool, isSynced: Bool, expectsHistory: Bool, status: ConnectionSupervisor.Status) -> EmptyFeed {
        if hasRows { return .none }
        // Sign-in refusal is final: nothing to wait for. Without sign-in to the app there is no history: conversation
        // is empty.
        if case .refused(let refusal) = status { return refusal == .signInRequired ? .welcome : .unavailable }
        if isSynced || !expectsHistory { return .welcome }
        switch status {
        case .waiting, .exhausted: return .offline
        default: return .loading
        }
    }
}
