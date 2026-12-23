#if canImport(UIKit)
import UIKit

/// Shared by the Home, conversation list and Help Center screens: language, theme, scrolling content column,
/// navigation bar, transition to chat. Look — the chat screen's tokens and type sizes (`DS`, `UI`).
///
/// Screens sit in a navigation stack: back by the system edge gesture. The connection lives while any of them is
/// on screen: otherwise Home → article → Home would open the socket anew every time.
class HomeScreen: UIViewController {
    let core: Core
    private(set) var strings: L10n
    private(set) var config: ChatConfig
    private(set) var theme: ChatTheme
    let scroll = UIScrollView()
    /// Content column: margins 16, no wider than 640 on a wide screen.
    let column = UI.stack(.vertical, spacing: 20, [])
    private var holdsConnection = false

    init(_ core: Core) {
        self.core = core
        strings = L10n(preferred: [ChatConfig.language(core.config, app: core.options.locale)])
        config = ChatConfig(core.config, language: strings.language)
        theme = ChatTheme(config: config, appTheme: core.options.theme)
        super.init(nibName: nil, bundle: nil)
        // For the screen's whole life, hidden under a chat too: on return it must not show the previous person.
        NotificationCenter.default.addObserver(self, selector: #selector(forgetVisitor), name: Core.visitorChanged, object: core)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// A strip under the column, pinned to the bottom of the screen: the "New conversation" button in the list.
    var bottomBar: UIView? { nil }

    /// The core state or settings changed: the screen rereads its own.
    func refresh() {}

    /// The Portal settings arrived after the screen was created and set another language (`ChatConfig.language`):
    /// what was written once is written anew here, the `refresh` that follows redraws the rest.
    /// ponytail: Help Center and an article open only with the settings loaded and need nothing of their own here.
    func languageChanged() {
        if #available(iOS 17.0, *) {
            traitOverrides.layoutDirection = strings.isRightToLeft ? .rightToLeft : .leftToRight
            navigationItem.titleView?.traitOverrides.layoutDirection = strings.isRightToLeft ? .rightToLeft : .leftToRight
        }
        setUpSheet()
        for part in [view, navigationItem.titleView].compactMap({ $0 }) {
            part.resetLabelSides()
            alignLabels(in: part)
        }
    }

    /// The visitor changed: the screen drops, in the same step, what it holds of the previous person.
    @objc func forgetVisitor() {}

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = DS.canvas
        view.tintColor = DS.ink
        overrideUserInterfaceStyle = theme.style
        // ponytail: before iOS 17 the writing direction comes from the app language — there is nothing to override it
        // with for a single screen.
        if #available(iOS 17.0, *) { traitOverrides.layoutDirection = strings.isRightToLeft ? .rightToLeft : .leftToRight }

        // Without a bottom strip the content goes under the bottom edge of the screen; the scroll view adds the safe
        // area inset itself. ponytail: before iOS 17 the keyboard guide always sits on the safe area, leaving a
        // background strip under the feed.
        let bottomBar = bottomBar
        if #available(iOS 17.0, *), bottomBar == nil { view.keyboardLayoutGuide.usesBottomSafeArea = false }
        scroll.alwaysBounceVertical = true
        scroll.keyboardDismissMode = .interactive
        column.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(column)
        let frame = UI.stack(.vertical, spacing: 0, [scroll] + (bottomBar.map { [$0] } ?? []))
        frame.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(frame)
        let width = column.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -32)
        width.priority = .defaultHigh
        NSLayoutConstraint.activate([
            frame.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            // The bottom is above the keyboard: the search field and the article comment stay visible.
            frame.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            frame.leadingAnchor.constraint(equalTo: view.leadingAnchor), frame.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.contentLayoutGuide.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            column.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 16),
            column.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            column.centerXAnchor.constraint(equalTo: scroll.frameLayoutGuide.centerXAnchor),
            // The column is never wider than the screen: otherwise a long line does not wrap but stretches it.
            column.widthAnchor.constraint(lessThanOrEqualTo: scroll.frameLayoutGuide.widthAnchor, constant: -32),
            column.widthAnchor.constraint(lessThanOrEqualToConstant: 640), width,
        ])

        // The bar appearance is set on the screen, not on the bar: in an embedded chat the app's bar stays its own.
        let bar = UINavigationBarAppearance()
        bar.configureWithOpaqueBackground()
        (bar.backgroundColor, bar.shadowColor) = (DS.card, DS.border)
        bar.titleTextAttributes = [.font: UI.font(.headline, .semibold), .foregroundColor: DS.ink]
        (navigationItem.standardAppearance, navigationItem.scrollEdgeAppearance, navigationItem.compactAppearance) = (bar, bar, bar)
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.backButtonDisplayMode = .minimal
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        core.listen(self, #selector(coreChanged), on: true)
        if !holdsConnection {
            holdsConnection = true
            core.chatDidAppear()
        }
        setUpSheet()
        coreChanged()
    }

    /// A screen presented by the SDK itself closes with its own button; in an embedded one the app owns navigation.
    private func setUpSheet() {
        guard let navigation = navigationController, navigation.viewControllers.first === self, navigation.presentingViewController != nil else { return }
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [unowned self] _ in dismiss(animated: true) })
        navigationItem.rightBarButtonItem?.accessibilityLabel = strings("common.close")
        SheetGuard.install(on: navigation)
        navigation.view.tintColor = DS.ink
        if #available(iOS 17.0, *) { navigation.traitOverrides.layoutDirection = strings.isRightToLeft ? .rightToLeft : .leftToRight }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        refresh()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        core.listen(self, #selector(coreChanged), on: false)
        if holdsConnection {
            holdsConnection = false
            core.chatDidDisappear()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        alignLabels(in: view)
    }

    @objc private func coreChanged() {
        let language = ChatConfig.language(core.config, app: core.options.locale)
        let switched = language != strings.language
        if switched { strings = L10n(preferred: [language]) }
        config = ChatConfig(core.config, language: strings.language)
        theme = ChatTheme(config: config, appTheme: core.options.theme)
        overrideUserInterfaceStyle = theme.style
        if let navigation = navigationController, navigation.viewControllers.first === self, navigation.presentingViewController != nil {
            navigation.overrideUserInterfaceStyle = theme.style
        }
        if switched { languageChanged() }
        refresh()
    }

    /// `UILabel` with `.natural` alignment looks at the app language, not the screen's writing direction.
    /// When the SDK language is written in a different direction than the app language, we align labels ourselves.
    func alignLabels(in view: UIView) {
        guard strings.isRightToLeft != (UIView.userInterfaceLayoutDirection(for: .unspecified) == .rightToLeft) else { return }
        if let label = view as? UILabel, label.textAlignment == .natural { label.textAlignment = strings.isRightToLeft ? .right : .left }
        view.subviews.forEach(alignLabels)
    }

    // MARK: Transitions

    /// Open a conversation. `nil` — the chat screen chooses by its own rule: the latest one if it is not resolved and
    /// less than a day old, otherwise a new one. `prefill` — ready text in the composer: a starter, a search question.
    func openChat(_ destination: OutgoingMessage.Destination?, prefill: String? = nil) {
        let chat = ChatViewController(core)
        chat.destination = destination
        if case .chat(let id)? = destination { chat.chatID = id }
        if let text = prefill ?? destination.flatMap({ core.drafts[$0] }) { chat.composer.text = text }
        navigationController?.pushViewController(chat, animated: true)
    }

    func openArticle(_ slug: String, title: String? = nil) {
        navigationController?.pushViewController(ArticleViewController(core, slug: slug, title: title), animated: true)
    }

    func open(_ url: URL) { core.open(url) }

    // MARK: Details

    /// A card of rows: the border and one shadow belong to the card, a hairline between rows, rows have no fill.
    func card(_ rows: [UIView]) -> UIView {
        var parts: [UIView] = []
        for row in rows {
            if !parts.isEmpty {
                let line = UIView()
                line.backgroundColor = DS.border
                line.heightAnchor.constraint(equalToConstant: 1).isActive = true
                parts.append(line)
            }
            parts.append(row)
        }
        return Surface(DS.card, shadow: true).wrap(UI.stack(.vertical, spacing: 0, parts), .zero)
    }

    /// Link row of a card: text in one or two lines and a sign on the right.
    func linkRow(_ title: String, detail: String? = nil, leading: UIView? = nil, symbol: String = "chevron.forward", weight: UIFont.Weight = .medium, action: @escaping () -> Void) -> UIView {
        let text = UI.label(title, .subheadline, weight: weight)
        var labels: [UIView] = [text]
        if let detail { labels.append(UI.label(detail, .footnote, color: DS.mutedInk, lines: 2)) }
        let parts = (leading.map { [$0] } ?? []) + [UI.stack(.vertical, spacing: 2, labels), UI.icon(symbol, 13)]
        return TapRow(UI.stack(.horizontal, spacing: 12, alignment: .center, parts), label: [title, detail].compactMap { $0 }.joined(separator: ", "), action: action)
    }

    /// Section caption above a card.
    func sectionTitle(_ text: String) -> UILabel {
        let label = UI.label(text, .footnote, color: DS.mutedInk, weight: .medium)
        label.accessibilityTraits = .header
        return label
    }

    func spinner() -> UIView {
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.accessibilityLabel = strings("helpCenter.loading")
        spinner.startAnimating()
        let box = UI.stack(.vertical, alignment: .center, [spinner])
        box.isLayoutMarginsRelativeArrangement = true
        box.layoutMargins = UIEdgeInsets(top: 32, left: 0, bottom: 16, right: 0)
        return box
    }

    /// Replace the stack content with a soft transition: rows do not blink on every change.
    func replace(_ stack: UIStackView, with views: [UIView]) {
        let animated = stack.window != nil && !stack.arrangedSubviews.isEmpty && !UIAccessibility.isReduceMotionEnabled
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        views.forEach(stack.addArrangedSubview)
        // `viewDidLayoutSubviews` does not come when only the scroll content changes: new labels are aligned here.
        views.forEach(alignLabels)
        if animated { UIView.transition(with: stack, duration: Motion.quick, options: [.transitionCrossDissolve, .allowUserInteraction], animations: nil) }
    }

    // MARK: Conversation row

    func conversationRow(_ row: ConversationRow) -> UIView {
        let company = config.companyName ?? strings("chat.title")
        let name = UI.label(company, .subheadline, lines: 1, weight: .semibold)
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let time = UI.label(row.date.map(strings.age), .footnote, color: DS.mutedInk, lines: 1)
        time.setContentHuggingPriority(.required, for: .horizontal)
        time.setContentCompressionResistancePriority(.required, for: .horizontal)

        var text: String
        switch row.preview {
        case .text(let raw): text = Markdown.plain(row.messageID.flatMap(core.translation.shown) ?? raw)
        case .attachment: text = strings("reply.attachment")
        case .message: text = strings("reply.message")
        case .hint: text = strings("chatList.startHint")
        }
        if row.isOwn, row.preview != .hint { text = strings("chatList.youPrefix", text) }
        // Large type: the preview takes two lines, otherwise only three words of it remain.
        let lines = traitCollection.preferredContentSizeCategory.isAccessibilityCategory ? 2 : 1
        let preview = UI.label(text, .subheadline, color: row.unread > 0 ? DS.ink : DS.mutedInk, lines: lines)
        preview.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var marks: [UIView] = []
        if row.isResolved { marks.append(UI.pill(strings("thread.resolved"))) }
        if let badge = row.badge {
            let count = UI.label(badge, .caption1, color: theme.onAccent, lines: 1, weight: .semibold, alignment: .center)
            let bubble = Surface(theme.accent, border: nil, radius: 10).wrap(count, NSDirectionalEdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))
            bubble.capsule = true
            NSLayoutConstraint.activate([bubble.heightAnchor.constraint(greaterThanOrEqualToConstant: 20), bubble.widthAnchor.constraint(greaterThanOrEqualTo: bubble.heightAnchor)])
            // The counter is sized by its number: the preview stretches, not it.
            for view in [count, bubble] as [UIView] {
                view.setContentHuggingPriority(.required, for: .horizontal)
                view.setContentCompressionResistancePriority(.required, for: .horizontal)
            }
            marks.append(bubble)
        }
        let labels = UI.stack(.vertical, spacing: 2, [
            UI.stack(.horizontal, spacing: 8, alignment: .firstBaseline, [name, time]),
            UI.stack(.horizontal, spacing: 8, alignment: .center, [preview] + marks),
        ])
        let avatar = AvatarView(size: 36, name: company, isAI: false, image: config.logoURL)
        let spoken = [
            company, text, time.text, row.unread > 0 ? strings.count("chat.unreadMessages", row.unread) : nil,
            row.isResolved ? strings("thread.resolved") : nil,
        ]
        return TapRow(UI.stack(.horizontal, spacing: 12, alignment: .center, [avatar, labels]), label: spoken.compactMap { $0 }.joined(separator: ", ")) { [unowned self] in
            openChat(.chat(row.chatID))
        }
    }
}

extension UIView {
    /// Undoes `alignLabels` before a change of the SDK language: the side it set belongs to the previous one.
    func resetLabelSides() {
        if let label = self as? UILabel, label.textAlignment != .center { label.textAlignment = .natural }
        subviews.forEach { $0.resetLabelSides() }
    }
}

/// Button row: a press dims the content, no fill. VoiceOver reads it as one button.
final class TapRow: UIControl {
    init(_ content: UIView, insets: NSDirectionalEdgeInsets = NSDirectionalEdgeInsets(top: 12, leading: 14, bottom: 12, trailing: 14), label: String, action: @escaping () -> Void) {
        super.init(frame: .zero)
        content.isUserInteractionEnabled = false
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor, constant: insets.top), content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -insets.bottom),
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: insets.leading),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -insets.trailing),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
        addAction(UIAction { _ in action() }, for: .touchUpInside)
        (isAccessibilityElement, accessibilityLabel, accessibilityTraits) = (true, label, .button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.5 : 1 }
    }
}

/// Error — a mark next to the button that did not work; the reason opens on tap.
/// The mark goes into the button row, the reason caption on its own line below: one line lacks width for it.
@MainActor
func errorMark(_ reason: String) -> (mark: UIView, reason: UIView) {
    let text = UI.label(reason, .caption1, color: DS.destructive)
    text.isHidden = true
    let mark = TouchButton(type: .system)
    mark.setImage(UIImage(systemName: "exclamationmark.circle", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)), for: .normal)
    mark.tintColor = DS.destructive
    mark.accessibilityLabel = reason
    mark.addAction(UIAction { [weak text] _ in
        guard let text else { return }
        Motion.animate(text) { text.isHidden.toggle() }
    }, for: .touchUpInside)
    return (mark, text)
}

extension L10n {
    func clock(_ date: Date) -> String { format(date) { ($0.timeStyle, $0.dateStyle) = (.short, .none) } }
    func day(_ date: Date) -> String { format(date) { ($0.dateStyle, $0.timeStyle) = (.medium, .none) } }

    private func format(_ date: Date, _ setup: (DateFormatter) -> Void) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        setup(formatter)
        return formatter.string(from: date)
    }

    /// Time of a list row: today — clock time, yesterday — the word, within a week — weekday, earlier — date.
    func age(_ date: Date) -> String {
        switch ConversationRow.age(of: date) {
        case .justNow: self("time.justNow")
        case .time: clock(date)
        case .yesterday: self("time.yesterday")
        case .weekday: format(date) { $0.setLocalizedDateFormatFromTemplate("EEE") }
        case .date: format(date) { $0.setLocalizedDateFormatFromTemplate("dMMM") }
        }
    }

    /// "We usually reply in…" for the Portal value; unknown value — no line.
    func replyTime(_ value: String?) -> String? {
        guard let value else { return nil }
        let text = self("home.replyTime.\(value.lowercased())")
        return text.hasPrefix("home.") ? nil : self("home.replyTime", text)
    }

    /// "We'll be back tomorrow at 10:00": within a week as a weekday, further out as a date.
    func backAt(_ date: Date) -> String {
        guard date.timeIntervalSinceNow < 6 * 24 * 3600 else { return self("presence.backAt.date", day(date)) }
        let relative = Calendar.current.isDateInToday(date) || Calendar.current.isDateInTomorrow(date)
        let name = format(date) {
            if relative { ($0.dateStyle, $0.doesRelativeDateFormatting) = (.medium, true) } else { $0.setLocalizedDateFormatFromTemplate("EEEE") }
        }
        return self("presence.backAt.day", name.lowercased(with: locale), clock(date))
    }
}
#endif
