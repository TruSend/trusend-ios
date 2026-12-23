import Foundation

// Triggers: the response types of `GET /public/sdk/triggers` and the selection rules, without UIKit or network.
// The source is the server contract. What it lacks is marked "not in the server contract": taken from the
// web widget's schema before the document was updated.

/// `SdkPublicTrigger`. A trigger that cannot be parsed is dropped as a whole: a condition skipped out of
/// ignorance would widen the audience.
struct PublicTrigger: Equatable, Sendable {
    /// `TriggerCondition`: `field` and `operator` are upper case, `value` is as the agent typed it.
    struct Condition: Equatable, Sendable {
        let field: String
        let op: String
        let value: String
    }

    /// `TriggerDelivery` with the Kotlin defaults.
    struct Delivery: Equatable, Sendable {
        /// Seconds between the match and the display.
        var delay = 0
        /// `ONCE_PER_SESSION`, `ONCE_EVER`, `ONCE_PER_N_DAYS`, `UNLIMITED`.
        var frequency = "ONCE_PER_SESSION"
        /// N for `ONCE_PER_N_DAYS`.
        var frequencyDays = 7
        var priority: Int?
        /// `dateRange.from` and `dateRange.to`. Not in the server contract: a date `2026-10-31` or ISO 8601.
        var from: String?
        var to: String?
    }

    /// `SdkPublicTriggerAction` as the app sees it.
    enum Action: Equatable, Sendable {
        /// `SEND_MESSAGE`: the proactive message the chat opens with.
        case message(text: String, carryContext: Bool)
        /// `COLLECT_DATA`: a form. The `collectFields` field is not in the server contract.
        case collect([ProactiveOpener.Field])
        /// `ASSIGN_TAG`, `ASSIGN_TEAM`, `SET_PRIORITY`: the server applies them to the ticket on the visitor's
        /// first reply.
        case discussion
        /// `SHOW_BUBBLE`, `SHOW_BANNER`, `SHOW_WIDGET`, `HIDE_WIDGET`, `START_FLOW`: the SDK draws nothing over
        /// the app.
        case other(String)
    }

    let id: Int64
    /// `FIRST_VISIT`, `TIME_ON_SITE` and others.
    let type: String
    /// `params.seconds`: `TIME_ON_PAGE`, `TIME_ON_SITE`, `IDLE_TIMEOUT`. For the last two, not in the server contract.
    var seconds: Int?
    /// `params.mode` of `BUSINESS_HOURS`: `INSIDE`, `OUTSIDE`. Not in the server contract.
    var mode: String?
    var conditions: [Condition] = []
    let action: Action
    var delivery = Delivery()

    init(id: Int64, type: String, seconds: Int? = nil, mode: String? = nil, conditions: [Condition] = [], action: Action, delivery: Delivery = Delivery()) {
        (self.id, self.type, self.seconds, self.mode) = (id, type, seconds, mode)
        (self.conditions, self.action, self.delivery) = (conditions, action, delivery)
    }

    /// The server sends enum values in upper case; the conversion here forgives a rollback, it does not invent values.
    init?(_ json: JSON) {
        let params = json.object("params") ?? [:], action = json.object("action") ?? [:]
        guard let id = json.int("id"), id > 0, let type = (json.string("type") ?? params.string("type"))?.uppercased(),
              let kind = action.string("type")?.uppercased() else { return nil }
        (self.id, self.type) = (id, type)
        seconds = params.int("seconds").map(Int.init)
        mode = params.string("mode")?.uppercased()

        for condition in json["conditions"] as? [Any] ?? [] {
            guard let condition = condition as? JSON, let field = condition.string("field"), let op = condition.string("operator"),
                  let value = condition["value"] as? String else { return nil }
            conditions.append(Condition(field: field.uppercased(), op: op.uppercased(), value: value))
        }

        switch kind {
        case "SEND_MESSAGE":
            guard let text = action.string("messageText") else { return nil }
            // An old or cached response without `carryContext` means `false`.
            self.action = .message(text: text, carryContext: action.bool("carryContext") ?? false)
        case "COLLECT_DATA":
            let fields = action.objects("collectFields").compactMap { field -> ProactiveOpener.Field? in
                guard let id = field.string("fieldId"), let label = field.string("label") else { return nil }
                return .init(id: id, label: label, type: (field.string("type") ?? "text").lowercased(), required: field.bool("required") ?? false)
            }
            guard !fields.isEmpty, fields.count == action.objects("collectFields").count else { return nil }
            self.action = .collect(fields)
        case "ASSIGN_TAG", "ASSIGN_TEAM", "SET_PRIORITY":
            self.action = .discussion
        default:
            self.action = .other(kind)
        }

        if let delivery = json.object("delivery") {
            let range = delivery.object("dateRange")
            self.delivery = Delivery(
                delay: max(0, delivery.int("delay").map(Int.init) ?? 0),
                frequency: delivery.string("frequency")?.uppercased() ?? "ONCE_PER_SESSION",
                frequencyDays: delivery.int("frequencyDays").map(Int.init) ?? 7, priority: delivery.int("priority").map(Int.init),
                from: range?.string("from"), to: range?.string("to"))
        }
    }
}

/// `TriggerAntispamConfig`: the `globalRules` of the response. A missing key or block means the Kotlin defaults.
struct TriggerGlobalRules: Equatable, Sendable {
    /// How many proactive messages and forms the visitor sees per app launch.
    var sessionCap = 2
    /// Seconds between any two displays.
    var minIntervalBetweenTriggers = 30
    var suppressIfActiveChat = true
    // The app does not need `cooldownAfterDismiss` and `suppressIfMinimized`: a proactive message in the chat cannot
    // be dismissed, and there is no minimized widget.

    init() {}

    init(_ json: JSON?) {
        sessionCap = json?.int("sessionCap").map(Int.init) ?? sessionCap
        minIntervalBetweenTriggers = json?.int("minIntervalBetweenTriggers").map(Int.init) ?? minIntervalBetweenTriggers
        suppressIfActiveChat = json?.bool("suppressIfActiveChat") ?? suppressIfActiveChat
    }
}

/// The response of `GET /public/sdk/triggers`.
struct TriggersResponse: Equatable, Sendable {
    var triggers: [PublicTrigger] = []
    var rules = TriggerGlobalRules()
    /// How many triggers of the response were not parsed: for the log.
    var dropped = 0

    init(triggers: [PublicTrigger] = [], rules: TriggerGlobalRules = .init()) { (self.triggers, self.rules) = (triggers, rules) }

    init(_ json: JSON) {
        let raw = json["triggers"] as? [Any] ?? []
        triggers = raw.compactMap { ($0 as? JSON).flatMap(PublicTrigger.init) }
        dropped = raw.count - triggers.count
        rules = TriggerGlobalRules(json.object("globalRules"))
    }
}

/// What the SDK remembers about displays. Visitor: on disk and only with consent; launch: in memory.
struct TriggerLedger: Equatable, Sendable {
    struct Visitor: Codable, Equatable, Sendable {
        /// App launches with the SDK: the "visit" of triggers.
        var launches = 1
        /// The visitor has already written to the chat.
        var chatted = false
        /// Trigger → time of the last display (`ONCE_EVER`, `ONCE_PER_N_DAYS`), seconds since 1970.
        var fired: [String: TimeInterval] = [:]
    }

    var visitor = Visitor()
    /// Proactive messages and forms shown during this launch: `sessionCap`.
    var nudges = 0
    var lastNudgeAt: Date?
    /// Triggers fired during this launch: `ONCE_PER_SESSION`.
    var firedThisLaunch: Set<Int64> = []

    func mayFire(_ trigger: PublicTrigger, at now: Date) -> Bool {
        let last = visitor.fired[String(trigger.id)]
        switch trigger.delivery.frequency {
        case "ONCE_PER_SESSION": return !firedThisLaunch.contains(trigger.id)
        case "ONCE_EVER": return last == nil
        case "ONCE_PER_N_DAYS": return last.map { now.timeIntervalSince1970 - $0 >= Double(trigger.delivery.frequencyDays) * 86400 } ?? true
        case "UNLIMITED": return true
        default: return false
        }
    }

    mutating func record(_ trigger: PublicTrigger, at now: Date) {
        firedThisLaunch.insert(trigger.id)
        if ["ONCE_EVER", "ONCE_PER_N_DAYS"].contains(trigger.delivery.frequency) {
            visitor.fired[String(trigger.id)] = now.timeIntervalSince1970
        }
        switch trigger.action {
        case .message, .collect: (nudges, lastNudgeAt) = (nudges + 1, now)
        case .discussion, .other: break
        }
    }
}

/// Picks a trigger at the moment the visitor opens the chat: the app has no other place for a proactive message.
enum TriggerRules {
    /// What the rules know about the visitor and the moment.
    struct Signals: Equatable, Sendable {
        var now = Date()
        /// Seconds the app has spent on screen during this launch.
        var secondsInApp: TimeInterval = 0
        /// The team is online per the organization settings; `nil` means the settings have not arrived yet.
        var teamIsAvailable: Bool?
        var isIdentified = false
        /// `MOBILE` or `TABLET`.
        var device = "MOBILE"
        /// Device language, a BCP 47 tag.
        var language = "en"
        /// Device region, ISO 3166.
        var region: String?
        /// The conversation has no messages: the proactive message has a place to go.
        var chatIsEmpty = true
        /// The conversation has an open ticket: the visitor is already writing to the team.
        var chatIsActive = false
        var calendar = Calendar.current
    }

    struct Choice: Equatable, Sendable {
        /// The proactive message or form the screen will show.
        var nudge: PublicTrigger
        /// `ASSIGN_TAG`, `ASSIGN_TEAM`, `SET_PRIORITY` matched at the same moment: sent with the reply to the message.
        var actions: [PublicTrigger] = []
    }

    /// Types that have a signal in the app. The rest are page signals (`PAGE_VIEW`, `TIME_ON_PAGE`,
    /// `SCROLL_DEPTH`, `PAGE_EXIT_INTENT`, `CLICK_ELEMENT`, `FORM_ABANDONED`, `CART_ABANDONMENT`), `track` events,
    /// which the SDK does not have (`CUSTOM_EVENT`), and `IDLE_TIMEOUT`: a proactive message is visible only when
    /// the chat opens, and whoever opens the chat is not idle.
    static let types: Set<String> = ["FIRST_VISIT", "RETURNING_VISIT", "TIME_ON_SITE", "BUSINESS_HOURS"]
    /// Conditions with a source in the app. Without a source: `CURRENT_PAGE_URL`, `REFERRER_UTM`, `BROWSER`,
    /// `PAGES_VIEWED` (pages and browser) and `CUSTOM_PROPERTY` (the SDK has no visitor data from the app).
    static let conditions: Set<String> = [
        "DEVICE_TYPE", "HAS_CHATTED_BEFORE", "OS", "COUNTRY", "BROWSER_LANGUAGE", "VISIT_COUNT", "IS_AUTHENTICATED", "DAY_OF_WEEK",
    ]
    /// The server applies at most 50 actions (the proactive actions contract).
    static let maxActions = 50

    /// Why the trigger will never fire in an app, or `nil`. For the integrator's log.
    static func inapplicable(_ trigger: PublicTrigger) -> String? {
        if !types.contains(trigger.type) { return "type \(trigger.type)" }
        if let condition = trigger.conditions.first(where: { !conditions.contains($0.field) }) { return "condition \(condition.field)" }
        if case .other(let kind) = trigger.action { return "action \(kind)" }
        return nil
    }

    /// The first trigger by priority that can be shown now. One per chat opening.
    static func pick(_ triggers: [PublicTrigger], rules: TriggerGlobalRules, ledger: TriggerLedger, signals: Signals) -> Choice? {
        if rules.suppressIfActiveChat, signals.chatIsActive { return nil }
        guard ledger.nudges < rules.sessionCap else { return nil }
        if let last = ledger.lastNudgeAt, signals.now.timeIntervalSince(last) < Double(rules.minIntervalBetweenTriggers) { return nil }

        // Server order: `delivery.priority` (100 without it), then `id`.
        let ready = triggers
            .filter { inapplicable($0) == nil && ledger.mayFire($0, at: signals.now) && matches($0, ledger, signals) }
            .sorted { ($0.delivery.priority ?? 100, $0.id) < ($1.delivery.priority ?? 100, $1.id) }
        let nudge = ready.first { trigger in
            switch trigger.action {
            case .message: signals.chatIsEmpty
            case .collect: true
            case .discussion, .other: false
            }
        }
        guard let nudge else { return nil }
        // The server binds actions only to a proactive message with `carryContext`: without it there is
        // nowhere to send them.
        guard case .message(_, carryContext: true) = nudge.action else { return Choice(nudge: nudge) }
        return Choice(nudge: nudge, actions: Array(ready.filter { $0.action == .discussion }.prefix(maxActions)))
    }

    static func matches(_ trigger: PublicTrigger, _ ledger: TriggerLedger, _ signals: Signals) -> Bool {
        var wait = Double(trigger.delivery.delay)
        switch trigger.type {
        case "FIRST_VISIT":
            guard ledger.visitor.launches == 1 else { return false }
        case "RETURNING_VISIT":
            guard ledger.visitor.launches > 1 else { return false }
        case "TIME_ON_SITE":
            guard let seconds = trigger.seconds else { return false }
            wait += Double(seconds)
        case "BUSINESS_HOURS":
            guard let open = signals.teamIsAvailable, let mode = trigger.mode, ["INSIDE", "OUTSIDE"].contains(mode),
                  open == (mode == "INSIDE") else { return false }
        default:
            return false
        }
        // `delivery.delay` counts from the match; there is one evaluation, at the moment the chat opens, so the delay
        // is added to the time in the app.
        guard signals.secondsInApp >= wait, inDateRange(trigger.delivery, signals) else { return false }
        return trigger.conditions.allSatisfy { holds($0, ledger, signals) }
    }

    // MARK: Validity period

    /// A date without time is the visitor's calendar day: `to: 2026-10-31` is valid for the whole 31st.
    /// An unreadable bound counts as open: the server validates it on write.
    static func inDateRange(_ delivery: PublicTrigger.Delivery, _ signals: Signals) -> Bool {
        func bound(_ value: String?, end: Bool) -> Date? {
            guard let value else { return nil }
            let parts = value.split(separator: "-").compactMap { Int($0) }
            if value.count == 10, parts.count == 3 {
                return signals.calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2] + (end ? 1 : 0)))
            }
            return ChatConfig.date(value)
        }
        if let from = bound(delivery.from, end: false), signals.now < from { return false }
        if let to = bound(delivery.to, end: true), signals.now >= to { return false }
        return true
    }

    // MARK: Conditions

    /// The agent types the condition value by hand, so the comparison ignores case, and "yes", `true` and `1`
    /// are the same.
    static func holds(_ condition: PublicTrigger.Condition, _ ledger: TriggerLedger, _ signals: Signals) -> Bool {
        var expected = condition.value
        let actual: String
        switch condition.field {
        case "DEVICE_TYPE": actual = signals.device
        case "OS": actual = "iOS"
        case "COUNTRY": actual = signals.region ?? ""
        case "VISIT_COUNT": actual = String(ledger.visitor.launches)
        case "HAS_CHATTED_BEFORE": (actual, expected) = (String(ledger.visitor.chatted || !signals.chatIsEmpty), boolean(expected))
        case "IS_AUTHENTICATED": (actual, expected) = (String(signals.isIdentified), boolean(expected))
        case "BROWSER_LANGUAGE":
            // "ru" is any Russian, "ru-RU" is exactly that one.
            actual = expected.contains("-") ? signals.language : String(signals.language.split(separator: "-").first ?? "")
        case "DAY_OF_WEEK":
            let day = signals.calendar.component(.weekday, from: signals.now) - 1
            (actual, expected) = (weekdays[day][0], weekday(expected))
        default: return false
        }
        return compare(actual, condition.op, expected)
    }

    static func compare(_ actual: String, _ op: String, _ expected: String) -> Bool {
        if op == "MATCHES_REGEX" {
            // The second line of defense after the server check: a long pattern and a long input are not executed.
            guard expected.count <= 200, let regex = try? NSRegularExpression(pattern: expected) else { return false }
            let input = String(actual.prefix(256))
            return regex.firstMatch(in: input, range: NSRange(input.startIndex..., in: input)) != nil
        }
        if op == "GT" || op == "LT" {
            guard let a = Double(actual), let e = Double(expected.trimmingCharacters(in: .whitespaces)) else { return false }
            return op == "GT" ? a > e : a < e
        }
        let a = actual.trimmingCharacters(in: .whitespaces).lowercased(), e = expected.trimmingCharacters(in: .whitespaces).lowercased()
        switch op {
        case "EQUALS", "IS": return a == e
        case "NOT_EQUALS", "IS_NOT": return a != e
        case "CONTAINS": return a.contains(e)
        case "NOT_CONTAINS": return !a.contains(e)
        case "STARTS_WITH": return a.hasPrefix(e)
        default: return false
        }
    }

    private static func boolean(_ value: String) -> String {
        let value = value.trimmingCharacters(in: .whitespaces).lowercased()
        if ["true", "yes", "1", "да", "y"].contains(value) { return "true" }
        return ["false", "no", "0", "нет", "n"].contains(value) ? "false" : value
    }

    /// From Sunday, like `Calendar.weekday`. The first word is the comparison key.
    private static let weekdays = [
        ["sunday", "sun", "воскресенье", "вс", "7"], ["monday", "mon", "понедельник", "пн", "1"],
        ["tuesday", "tue", "вторник", "вт", "2"], ["wednesday", "wed", "среда", "ср", "3"],
        ["thursday", "thu", "четверг", "чт", "4"], ["friday", "fri", "пятница", "пт", "5"],
        ["saturday", "sat", "суббота", "сб", "6"],
    ]

    private static func weekday(_ value: String) -> String {
        let value = value.trimmingCharacters(in: .whitespaces).lowercased()
        return weekdays.first { $0.contains(value) }?[0] ?? value
    }
}

/// What the visitor's first reply carries about the proactive message it answers: three root fields of
/// `chat.send` and `media.group.send` (the proactive actions contract). The snapshot is taken once and does not
/// change on retries.
struct ProactiveSend: Equatable, Sendable {
    /// `proactiveTriggerId`: the displayed `SEND_MESSAGE` proactive message.
    let triggerID: Int64
    /// `proactiveActionTriggerIds` in server order.
    var actionIDs: [Int64] = []
    /// `proactiveContext`.
    let appID: String
    let sessionID: String

    var fields: [String: Any] {
        var fields: [String: Any] = ["proactiveTriggerId": triggerID, "proactiveContext": ["appId": appID, "sessionId": sessionID]]
        if !actionIDs.isEmpty { fields["proactiveActionTriggerIds"] = actionIDs }
        return fields
    }
}
