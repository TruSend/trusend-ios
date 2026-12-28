#if canImport(UIKit)
import UIKit

/// A copy of the conversation by email: the `sdk.discussion.transcript.*` response.
struct TranscriptState: Equatable {
    var discussionID: Int64?
    /// `AWAITING_VERIFICATION`, `PENDING`, `SENDING`, `SENT`, `FAILED`, `TOO_LARGE`, `RECONCILIATION_REQUIRED`, `CANCELLED`.
    var status: String?
    var email: String?
    /// The email is still on its way: the state will change without any visitor action.
    var isQueued: Bool { status == "PENDING" || status == "SENDING" }

    init() {}

    init(_ reply: [String: Any]) {
        discussionID = reply.int("discussionId")
        status = reply.string("status")
        email = reply.string("email")
    }
}

/// Cards under the feed: pre-chat form, conversation copy, rating. Questions with fields are closed with a cross:
/// the visitor is free not to answer, and they do not block the input field.
@MainActor
enum FormCards {

    nonisolated static func isEmail(_ text: String) -> Bool {
        text.utf16.count <= 254 && text.range(of: "^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", options: .regularExpression) != nil
    }

    static func prechat(_ screen: ChatViewController) -> UIView {
        let strings = screen.strings
        let state = screen.forms["prechat"] ?? FormState()
        let fields = screen.config.preChatFields.map { field in
            FormField(
                name: field.id, label: field.label, type: field.type, required: field.required,
                options: zip(field.options, field.optionLabels).map { ($0, $1) },
                placeholder: field.type == "EMAIL" ? strings("prechat.placeholder.email") : field.type == "PHONE" ? strings("prechat.placeholder.phone") : nil)
        }
        let submit = FormFieldsView.Submit(label: strings("prechat.submit"), busy: state.isBusy) { [unowned screen] in screen.submitPrechat() }
        var parts: [UIView] = [UI.label(strings("prechat.title"), .subheadline, weight: .medium), FormFieldsView(fields, key: "prechat", screen: screen, submit: submit)]
        if let note = state.note { parts.append(UI.error(note)) }
        return UI.formCard(icon: "list.clipboard", close: closing(.prechat, screen), parts)
    }

    /// The card's cross: dismisses the question (`ChatViewController.dismissForm`).
    private static func closing(_ row: ChatRow, _ screen: ChatViewController) -> UI.Close {
        UI.Close(label: screen.strings("common.close")) { [unowned screen] in screen.dismissForm(row) }
    }

    /// The form of a `COLLECT_DATA` trigger: organization fields, saved on the contact and sent as a single visitor
    /// message.
    static func collect(_ fields: [ProactiveOpener.Field], _ screen: ChatViewController) -> UIView {
        let strings = screen.strings
        let state = screen.forms["collect"] ?? FormState()
        let list = fields.map { field -> FormField in
            let type = ["EMAIL", "PHONE"].contains(field.type.uppercased()) ? field.type.uppercased() : "TEXT"
            return FormField(
                name: field.id, label: field.label, type: type, required: field.required,
                placeholder: type == "EMAIL" ? strings("prechat.placeholder.email") : type == "PHONE" ? strings("prechat.placeholder.phone") : nil)
        }
        let submit = FormFieldsView.Submit(label: strings("offline.submit"), busy: state.isBusy) { [unowned screen] in screen.submitCollect() }
        var parts: [UIView] = [UI.label(strings("proactive.collectInvitation"), .subheadline, weight: .medium), FormFieldsView(list, key: "collect", screen: screen, submit: submit)]
        if let note = state.note { parts.append(UI.error(note)) }
        return UI.formCard(icon: "list.clipboard", close: closing(.collect, screen), parts)
    }

    static func transcript(_ screen: ChatViewController) -> UIView {
        let strings = screen.strings
        let state = screen.forms["transcript"] ?? FormState()
        let transcript = screen.transcript
        let email = transcript.email ?? state.values["email"] ?? ""
        func text(_ key: String, _ arguments: String...) -> UIView {
            UI.label(arguments.isEmpty ? strings(key) : strings(key, arguments[0]), .subheadline)
        }
        // The card's secondary action: an outlined capsule, as wide as its text.
        func action(_ key: String, filled: Bool = false, _ run: @escaping () -> Void) -> UIView {
            let button = UI.button(strings(key), filled: filled, theme: screen.theme, pill: true, outline: !filled, action: run)
            button.isEnabled = !state.isBusy
            return UI.aligned(button, trailing: false)
        }
        var parts: [UIView] = []
        switch transcript.status {
        case "AWAITING_VERIFICATION":
            parts = [text("transcript.confirm", email), action("transcript.newLink") { [unowned screen] in screen.requestTranscript() }]
        case "PENDING", "SENDING":
            parts = [text("transcript.sending")]
        case "SENT":
            parts = [text("transcript.sent", email)]
        case "TOO_LARGE":
            parts = [text("transcript.tooLarge")]
        case "FAILED", "RECONCILIATION_REQUIRED":
            parts = [text("transcript.failed"), action("transcript.retry") { [unowned screen] in screen.requestTranscript() }]
        default:
            // The card only appears under a finished conversation: the copy is made now.
            let run = { [unowned screen] in screen.requestTranscript() }
            parts = [text("transcript.offer")]
            if transcript.email == nil {
                // No email yet: the arrow in the field sends it, as in the other question cards.
                let field = FormField(name: "email", label: strings("offline.emailLabel"), type: "EMAIL", required: true, placeholder: strings("prechat.placeholder.email"))
                parts.append(FormFieldsView([field], key: "transcript", screen: screen, submit: .init(label: strings("transcript.send"), busy: state.isBusy, action: run)))
                parts.append(UI.label(strings("transcript.purpose"), .caption1, color: DS.mutedInk))
                if let policy = screen.config.privacyPolicyURL {
                    parts.append(UI.link(strings("consent.privacyPolicy"), color: DS.mutedInk, style: .caption1, underlined: true) { [unowned screen] in screen.open(policy) })
                }
            } else {
                parts.append(action("transcript.send", filled: true, run))
            }
        }
        if let note = state.note { parts.append(UI.error(note)) }
        return UI.formCard(icon: "envelope", done: transcript.status == "SENT", close: closing(.transcript, screen), parts)
    }

    static let ratingFaces: [(emoji: String, key: String)] = [
        ("😡", "csat.rating.terrible"), ("🙁", "csat.rating.bad"), ("😐", "csat.rating.okay"), ("🙂", "csat.rating.good"), ("😍", "csat.rating.amazing"),
    ]

    static func rating(_ request: RatingRequest, _ screen: ChatViewController) -> UIView {
        let strings = screen.strings
        let key = "rating:\(request.discussionID)"
        let state = screen.forms[key] ?? FormState()
        let given = request.rating ?? state.values["rating"].flatMap(Int.init)
        var parts: [UIView] = []
        var done = false
        if request.isExpired, given == nil {
            parts.append(UI.label(strings("csat.expired"), .subheadline, color: DS.mutedInk))
        } else if let given, given > 3 || state.isDone {
            done = true
            parts.append(UI.label("\(ratingFaces[max(1, min(5, given)) - 1].emoji)  \(strings("csat.thankYou"))", .subheadline, weight: .medium))
        } else if given != nil {
            // A rating up to three: one question "what went wrong". The server accepts up to 2000 characters.
            parts.append(UI.label(strings("csat.thankYou"), .subheadline, weight: .medium))
            let submit = FormFieldsView.Submit(label: strings(state.isBusy ? "csat.submitting" : "csat.submit"), busy: state.isBusy) { [unowned screen] in
                screen.submitRatingComment(request.discussionID)
            }
            parts.append(FormFieldsView([FormField(name: "comment", label: strings("discussion.rating.subtitle"), type: "TEXTAREA", required: false)], key: key, screen: screen, submit: submit))
            if let note = state.note { parts.append(UI.error(note)) }
        } else {
            parts.append(UI.label(strings("discussion.rating.title"), .subheadline, weight: .medium, alignment: .center))
            parts.append(UI.label(strings("discussion.rating.subtitle"), .caption1, color: DS.mutedInk, alignment: .center))
            let faces = ratingFaces.enumerated().map { index, face -> UIView in
                var configuration = UIButton.Configuration.plain()
                configuration.attributedTitle = AttributedString(face.emoji, attributes: AttributeContainer([.font: UIFont.systemFont(ofSize: 24)]))
                configuration.contentInsets = .zero
                let button = UIButton(configuration: configuration, primaryAction: UIAction { [unowned screen] _ in
                    screen.rate(request.discussionID, index + 1)
                })
                button.accessibilityLabel = strings(face.key)
                button.isEnabled = !state.isBusy
                button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
                return button
            }
            let row = UI.stack(.horizontal, spacing: 0, faces)
            row.distribution = .fillEqually
            parts.append(row)
            if let note = state.note { parts.append(UI.error(note)) }
        }
        return UI.formCard(icon: nil, done: done, wide: given == nil && !request.isExpired, parts)
    }

    /// The storage question above the input field: a row on the feed background under a line, both buttons equal,
    /// so the choice is not nudged.
    /// The chat works without an answer too; declining only removes storage.
    static func consent(_ screen: ChatViewController, text: String?, policy: URL, declined: Bool) -> UIView {
        let strings = screen.strings
        let column = UI.stack(.vertical, spacing: 10, [])
        if declined {
            let change = UI.link(strings("consent.change"), color: DS.mutedInk, style: .caption1, underlined: true) { [unowned screen] in screen.reopenConsent() }
            change.setContentHuggingPriority(.required, for: .horizontal)
            column.addArrangedSubview(UI.stack(.horizontal, spacing: 8, alignment: .center, [UI.label(strings("sdk.consent.declined"), .caption1, color: DS.mutedInk), change]))
        } else {
            column.addArrangedSubview(UI.label(text ?? strings("consent.text"), .subheadline))
            // Buttons side by side and equal in width: the choice is not nudged, and the strip is a third lower than
            // stacked.
            let buttons = UI.stack(.horizontal, spacing: 8, [
                UI.button(strings("consent.accept"), filled: false, theme: screen.theme) { [unowned screen] in screen.decideConsent(true) },
                UI.button(strings("consent.decline"), filled: false, theme: screen.theme) { [unowned screen] in screen.decideConsent(false) },
            ])
            buttons.distribution = .fillEqually
            column.addArrangedSubview(buttons)
            column.addArrangedSubview(UI.link(strings("consent.privacyPolicy"), color: DS.mutedInk, style: .caption1, underlined: true) { [unowned screen] in screen.open(policy) })
            column.setCustomSpacing(4, after: buttons)
        }
        let line = UIView()
        line.backgroundColor = DS.border
        let box = UIView()
        for view in [line, column] {
            view.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(view)
        }
        NSLayoutConstraint.activate([
            line.topAnchor.constraint(equalTo: box.topAnchor), line.heightAnchor.constraint(equalToConstant: 1),
            line.leadingAnchor.constraint(equalTo: box.leadingAnchor), line.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            column.topAnchor.constraint(equalTo: box.topAnchor, constant: 12), column.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: declined ? -8 : -4),
            column.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 16), column.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -16),
        ])
        return box
    }
}
#endif
