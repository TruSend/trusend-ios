import Foundation

/// Portal settings as the chat screen sees them: native client spec, section 9, "Portal settings".
/// The agent's translations for the interface language (`localizedContent`) lie on top of `GET /public/sdk/config`.
struct ChatConfig {
    enum Availability: String { case online = "ONLINE", inHours = "IN_HOURS", away = "AWAY" }

    struct PreChatField {
        let id: String
        /// `TEXT`, `EMAIL`, `PHONE`, `SELECT`; an unknown type is shown as text.
        let type: String
        let label: String
        let required: Bool
        /// The list's original values: they are sent, while the translation is shown.
        let options: [String]
        let optionLabels: [String]
    }

    private let root: [String: Any]
    private let widget: [String: Any]
    private let general: [String: Any]

    init(_ config: OrgConfig?, language: String) {
        root = config.flatMap { try? JSONSerialization.jsonObject(with: $0.json) as? [String: Any] } ?? [:]
        widget = Self.localized(root["widget"] as? [String: Any] ?? [:], language)
        general = Self.localized(root["general"] as? [String: Any] ?? [:], language)
    }

    var isLoaded: Bool { !root.isEmpty }

    /// Per-field override: a missing field is inherited, `""` and `[]` are real values.
    private static func localized(_ section: [String: Any], _ language: String) -> [String: Any] {
        let content = section["localizedContent"] as? [String: Any] ?? [:]
        let short = language.split(separator: "-").first.map(String.init) ?? language
        let override = [language, language.uppercased(), short, short.uppercased()].lazy
            .compactMap { content[$0] as? [String: Any] }.first ?? [:]
        return section.merging(override) { _, new in new }
    }

    private func text(_ section: [String: Any], _ key: String) -> String? {
        (section[key] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    // MARK: Appearance

    var companyName: String? { text(widget, "companyName") }
    var logoURL: URL? { text(widget, "logoUrl").flatMap(URL.web) }
    var primaryColor: String? { text(widget, "primaryColor") }
    var messageColor: String? { text(widget, "messageColor") }
    /// `LIGHT`, `DARK`; `AUTO` and `SYSTEM` follow the device theme.
    var theme: String { text(widget, "theme") ?? "SYSTEM" }
    var showAgentAvatars: Bool { widget["showAgentAvatars"] as? Bool ?? true }
    var showAgentNames: Bool { widget["showAgentNames"] as? Bool ?? true }
    var showTypingIndicator: Bool { widget["showTypingIndicator"] as? Bool ?? true }
    var attachmentsEnabled: Bool { widget["attachmentsEnabled"] as? Bool ?? true }
    var removeBranding: Bool { widget["removeBranding"] as? Bool ?? false }
    /// Sound until the visitor chooses; a missing field means on.
    var soundEnabled: Bool { widget["soundEnabled"] as? Bool ?? true }
    /// "Talk to a human" under an AI answer; a missing field means off, as in the web widget.
    var showHumanButton: Bool { widget["showHumanButton"] as? Bool ?? false }

    // MARK: Availability

    /// No `availability`: the old `online` field.
    var availability: Availability {
        if let human = (root["availability"] as? [String: Any])?["human"] as? String {
            return Availability(rawValue: human) ?? .away
        }
        return root["online"] as? Bool == true ? .online : .away
    }

    var nextOpenAt: Date? {
        ((root["availability"] as? [String: Any])?["nextOpenAt"] as? String).flatMap(Self.date)
    }

    var showReplyTime: Bool { general["showReplyTime"] as? Bool ?? true }
    /// `MINUTES`, `HOURS`, `A_FEW_HOURS`, `A_DAY`, `A_FEW_DAYS`: the screen picks the text.
    var replyTimeValue: String? { text(general, "replyTimeValue") }
    var offlineMessage: String? { text(general, "offlineMessage") }
    /// `general.availabilityMode: ALWAYS_ONLINE`: the organization declared itself available; an away agent does not
    /// downgrade the header.
    var alwaysOnline: Bool { text(general, "availabilityMode")?.uppercased() == "ALWAYS_ONLINE" }

    // MARK: Forms

    /// The agent's translation comes as a separate list and is joined by `fieldId`: label and options are shown
    /// translated, while the original value is sent (see the server contract).
    var preChatFields: [PreChatField] {
        guard general["preChatEnabled"] as? Bool == true else { return [] }
        let base = (root["general"] as? [String: Any])?["preChatFields"] as? [[String: Any]] ?? []
        let translated = general["preChatFields"] as? [[String: Any]] ?? []
        return base.compactMap { field in
            guard let id = field["fieldId"] as? String else { return nil }
            let local = translated.first { $0["fieldId"] as? String == id } ?? [:]
            let options = field["options"] as? [String] ?? []
            let labels = local["options"] as? [String] ?? options
            return PreChatField(
                id: id, type: (field["type"] as? String ?? "TEXT").uppercased(),
                label: local["label"] as? String ?? field["label"] as? String ?? "",
                required: field["required"] as? Bool ?? false, options: options,
                optionLabels: labels.count == options.count ? labels : options)
        }
    }

    /// `OFF`, `ON_REQUEST`, `ON_REQUEST_AND_AFTER_CLOSE`.
    var emailTranscriptMode: String { text(general, "emailTranscriptMode") ?? "OFF" }
    var privacyPolicyURL: URL? {
        ((root["consent"] as? [String: Any])?["privacyPolicyUrl"] as? String).flatMap(URL.web)
    }
    /// Consent banner: without a policy URL there is none (native client spec, section 9).
    var consentBanner: (text: String?, policy: URL)? {
        guard let consent = root["consent"] as? [String: Any], consent["enabled"] as? Bool == true,
              let policy = privacyPolicyURL else { return nil }
        return (text(consent, "text"), policy)
    }

    // MARK: AI

    /// Three states: yes, no, field missing.
    var aiEnabled: Bool? { (root["aiAgent"] as? [String: Any])?["enabled"] as? Bool }
    var aiPaused: Bool { (root["aiAgent"] as? [String: Any])?["pausedReason"] is String }
    /// `PROMINENT` or an unknown value: a persistent notice.
    var disclosureIsProminent: Bool {
        let level = (root["aiTransparency"] as? [String: Any])?["disclosureLevel"] as? String
        return level != "STANDARD" && level != "MINIMAL"
    }
    /// Available agents: names and avatars for the header.
    var onlineAgents: [(id: Int64, name: String, avatarVersion: Int?)] {
        (root["onlineAgents"] as? [[String: Any]] ?? []).compactMap { agent in
            guard let id = (agent["userId"] as? NSNumber)?.int64Value else { return nil }
            let avatar = agent["avatar"] as? [String: Any]
            return (id, agent["firstName"] as? String ?? "", avatar?["hasAvatar"] as? Bool == true ? (avatar?["version"] as? Int ?? 0) : nil)
        }
    }
    var aiAgentLabel: String? { text(root["aiTransparency"] as? [String: Any] ?? [:], "aiAgentLabel") }
    var disclosureText: String? { text(root["aiTransparency"] as? [String: Any] ?? [:], "disclosureText") }

    // MARK: Home and Help Center

    var welcomeMessage: String? { text(widget, "welcomeMessage") }
    var homeSubtitle: String? { text(widget, "homeSubtitle") }
    /// `MINIMAL`: only the name in the Home header; `FULL` and unknown values: avatar and status.
    var minimalHeader: Bool { text(widget, "headerStyle")?.uppercased() == "MINIMAL" }
    /// Help Center is on. The server sets the field itself based on published articles; a missing field means on,
    /// as in the web widget.
    var helpEnabled: Bool { isLoaded && ((widget["faqConfig"] as? [String: Any])?["enabled"] as? Bool ?? true) }
    /// Search and articles on Home; search stays inside Help Center.
    var showSearch: Bool { helpEnabled && (widget["showSearch"] as? Bool ?? true) }
    /// AI answer in search; a missing field means off.
    var aiAnswers: Bool { (root["aiAnswers"] as? [String: Any])?["enabled"] as? Bool ?? false }
    /// Home starters. While the quota has stopped AI there are none: the message would go to the team.
    var starters: [Starter] {
        guard (root["aiAgent"] as? [String: Any])?["pausedReason"] as? String != "QUOTA" else { return [] }
        return (widget["conversationStarters"] as? [[String: Any]] ?? []).compactMap(Starter.init)
    }

    // MARK: Language and sign-in

    var localeMode: String { text(general, "localeMode") ?? "AUTO" }
    var fallbackLocale: String? { text(general, "fallbackLocale")?.lowercased() }

    /// Interface language, by the web widget's precedence: the app's own choice (`TruSend.Options.locale`), then the
    /// language fixed in the Portal (`MANUAL`), then the device languages in order (`AUTO`), then the Portal fallback,
    /// for when none of them has a dictionary. A tag without a dictionary gives way to the next one, the last is English.
    static func language(_ config: OrgConfig?, app: String?, device: [String] = Locale.preferredLanguages) -> String {
        let portal = ChatConfig(config, language: "")
        let policy = (portal.localeMode.uppercased() == "MANUAL" ? [] : device) + [portal.fallbackLocale].compactMap { $0 }
        return ([app].compactMap { $0 } + policy).lazy.compactMap(L10n.match).first ?? "en"
    }

    var authMode: String { text(root["install"] as? [String: Any] ?? [:], "authMode") ?? "" }

    static func date(_ iso: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: iso) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: iso)
    }
}
