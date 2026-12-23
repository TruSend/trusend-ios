#if canImport(UIKit)
import UIKit

/// Everything needed to draw one message: a log message, an outgoing message in flight, or a live AI reply.
struct MessageDisplay: Equatable {
    enum Delivery: Equatable {
        case sending, sent, delivered, read
        case failed(String)
    }

    typealias Verdict = AnswerVerdicts.Mark

    struct Reaction: Equatable {
        let emoji: String
        let count: Int
        let mine: Bool
    }

    var row: ChatRow
    var messageID: Int64?
    var isOwn = false
    var text = ""
    /// The name above the bubble: on the first message of a group.
    var name: String?
    var isAI = false
    /// `nil`: avatars are off; otherwise every incoming row has room for an avatar.
    var avatar: (senderID: Int64, name: String, version: Int?, visible: Bool)?
    var time: String?
    var isEdited = false
    var delivery: Delivery?
    var reply: ChatMessage.Reply?
    var media: [Int64] = []
    var sources: [Source] = []
    var cards: [ActionCard] = []
    /// Cards the visitor has already answered.
    var submittedCards: Set<String> = []
    var reactions: [Reaction] = []
    var verdict: Verdict?
    /// A translation is shown; `original` is the source text for "Show original".
    var isTranslated = false
    var canShowTranslation = false
    var isExpanded = false
    /// Group neighbors above and below: the bubble corners on their side are smaller.
    var joinsAbove = false
    var joinsBelow = false
    /// "Talk to a person" next to the reply rating: the Portal setting `widget.showHumanButton`.
    var offersHuman = false
    /// Live reply: "thinking" instead of text, and a platform error.
    var isThinking = false
    var notice: String?
    /// Redraw number for state outside the model: media loading, card field errors.
    var revision = 0

    static func == (a: MessageDisplay, b: MessageDisplay) -> Bool {
        a.row == b.row && a.messageID == b.messageID && a.isOwn == b.isOwn && a.text == b.text && a.name == b.name
            && a.isAI == b.isAI && a.avatar?.senderID == b.avatar?.senderID && a.avatar?.visible == b.avatar?.visible
            && a.avatar?.version == b.avatar?.version && a.time == b.time && a.isEdited == b.isEdited
            && a.delivery == b.delivery && a.reply == b.reply && a.media == b.media && a.sources == b.sources
            && a.cards == b.cards && a.submittedCards == b.submittedCards && a.reactions == b.reactions
            && a.verdict == b.verdict && a.isTranslated == b.isTranslated && a.canShowTranslation == b.canShowTranslation
            && a.isExpanded == b.isExpanded && a.isThinking == b.isThinking && a.notice == b.notice && a.revision == b.revision
            && a.joinsAbove == b.joinsAbove && a.joinsBelow == b.joinsBelow && a.offersHuman == b.offersHuman
    }
}

/// A message in the feed: avatar, name with the AI badge, bubble, cards, reactions, time line.
final class MessageView: UIView {
    private unowned let screen: ChatViewController
    private let display: MessageDisplay

    init(_ display: MessageDisplay, screen: ChatViewController) {
        self.display = display
        self.screen = screen
        super.init(frame: .zero)
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private var theme: ChatTheme { screen.theme }
    private var strings: L10n { screen.strings }

    /// The AI replies with text without a bubble (`ghost` in the widget); visitor and agent get a bubble.
    private var isGhost: Bool { display.isAI && !display.isOwn }

    private func build() {
        // Name, bubble and time line sit tight, as one message; cards under the text are spaced by 10. The avatar is
        // at the bubble's bottom.
        let body = UI.stack(.vertical, spacing: 10, alignment: display.isOwn ? .trailing : .leading, [])
        if let bubble = bubble() { body.addArrangedSubview(bubble) }
        for card in display.cards {
            let view = ActionCardView(
                card, messageID: display.messageID ?? 0, submitted: display.submittedCards.contains(card.cardID), screen: screen)
            body.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        }
        if !display.reactions.isEmpty {
            // Reactions hang on the bottom edge of the bubble.
            if let last = body.arrangedSubviews.last { body.setCustomSpacing(-6, after: last) }
            body.addArrangedSubview(inset(reactions()))
        }

        // Every incoming row of a group has room for an avatar: the text does not jump when the avatar appears.
        let slot: CGFloat = display.avatar != nil && !display.isOwn ? 40 : 0
        var middle: [UIView] = [body]
        if let avatar = display.avatar, !display.isOwn {
            let view: UIView = avatar.visible
                ? AvatarView(size: 32, name: avatar.name, isAI: display.isAI, image: display.isAI ? nil : screen.avatarURL(avatar.senderID, avatar.version))
                : UIView()
            view.widthAnchor.constraint(equalToConstant: 32).isActive = true
            middle.insert(view, at: 0)
        }
        let column = UI.stack(.vertical, spacing: 5, alignment: display.isOwn ? .trailing : .leading, [])
        if let header = header() { column.addArrangedSubview(indented(inset(header), slot)) }
        let row = UI.stack(.horizontal, spacing: 8, alignment: .bottom, middle)
        column.addArrangedSubview(row)
        if let meta = meta() { column.addArrangedSubview(indented(inset(meta), slot)) }

        // A bubble takes up to 80% of the row; an AI reply and cards take all of it.
        let wide = isGhost || !display.cards.isEmpty
        let aligned = UI.aligned(column, trailing: display.isOwn, maxWidth: wide ? 1 : 0.8, extra: slot)
        if wide {
            column.widthAnchor.constraint(equalTo: aligned.widthAnchor).isActive = true
            row.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        }
        aligned.translatesAutoresizingMaskIntoConstraints = false
        addSubview(aligned)
        NSLayoutConstraint.activate([
            aligned.topAnchor.constraint(equalTo: topAnchor), aligned.bottomAnchor.constraint(equalTo: bottomAnchor),
            aligned.leadingAnchor.constraint(equalTo: leadingAnchor), aligned.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        // VoiceOver reads the message as a whole: who, what, when and in which state.
        let author = display.isOwn ? strings("aria.your_message") : (display.name ?? strings("aria.message_from_support"))
        let state: String? = switch display.delivery {
        case .sending: strings("message.status.sending")
        case .sent: strings("message.status.sent")
        case .delivered: strings("message.status.delivered")
        case .read: strings("message.status.read")
        case .failed: strings("message.notSent")
        case nil: nil
        }
        bubbleView?.isAccessibilityElement = true
        bubbleView?.accessibilityLabel = [
            author, display.isAI ? screen.aiLabel : nil, display.isThinking ? strings("typing.thinking") : display.text,
            display.media.isEmpty ? nil : strings("reply.attachment"), display.time, state,
        ].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")

        // The same as in the long-press menu and in swipe, as VoiceOver actions: gestures are not available to it.
        guard let id = display.messageID else { return }
        var actions: [UIAccessibilityCustomAction] = []
        if !display.isOwn {
            actions.append(UIAccessibilityCustomAction(name: strings("reply.action")) { [unowned screen] _ in screen.reply(toMessage: id); return true })
            actions += ChatViewController.quickReactions.map { emoji in
                UIAccessibilityCustomAction(name: strings("reactions.reactWith", emoji)) { [unowned screen] _ in screen.toggleReaction(emoji, on: id); return true }
            }
        }
        if !display.text.isEmpty {
            actions.append(UIAccessibilityCustomAction(name: strings("message.copy")) { [unowned screen, text = display.text] _ in screen.copy(text); return true })
        }
        bubbleView?.accessibilityCustomActions = actions
    }

    /// Bubble: lifted by the long-press menu; for an AI reply without a bubble, the text itself.
    private(set) weak var bubbleView: UIView?
    /// Bubble outline and color for the menu preview.
    var bubbleOutline: (path: UIBezierPath, fill: UIColor)? { (bubbleView as? Bubble).map { ($0.outline, $0.fillColor) } }
    /// The message text, for "Select text" in the menu.
    private(set) weak var textView: LinkTextView?

    /// Name and time line are aligned to the bubble text: inset by 14, no inset for an AI reply without a bubble.
    private func inset(_ view: UIView) -> UIView {
        guard !isGhost else { return view }
        let box = UIStackView(arrangedSubviews: [view])
        box.isLayoutMarginsRelativeArrangement = true
        box.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 14)
        return box
    }

    private func indented(_ view: UIView, _ leading: CGFloat) -> UIView {
        guard leading > 0 else { return view }
        let box = UIStackView(arrangedSubviews: [view])
        box.isLayoutMarginsRelativeArrangement = true
        box.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: leading, bottom: 0, trailing: 0)
        return box
    }

    private func header() -> UIView? {
        var parts: [UIView] = []
        if let name = display.name { parts.append(UI.label(name, .caption1, color: DS.mutedInk, lines: 1, weight: .medium)) }
        // The AI badge appears once per group of its consecutive messages, next to the name; no setting removes it.
        // VoiceOver still names the AI on every message: the group is not visible there.
        if display.isAI, !display.isOwn, !display.joinsAbove { parts.append(Self.badge()) }
        return parts.isEmpty ? nil : UI.stack(.horizontal, spacing: 6, alignment: .center, parts)
    }

    /// The "AI" badge: a grey plate, 10 pt capitals. The word is not translated, as in the widget; VoiceOver reads
    /// the translation.
    static func badge() -> UIView {
        let label = UI.label(nil, .caption2, color: DS.mutedInk, lines: 1, weight: .semibold)
        label.attributedText = NSAttributedString(string: "AI", attributes: [.kern: 0.3])
        label.isAccessibilityElement = false
        let box = Surface(DS.muted, border: nil, radius: DS.Radius.mark).wrap(label, NSDirectionalEdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))
        box.setContentHuggingPriority(.required, for: .horizontal)
        box.setContentCompressionResistancePriority(.required, for: .horizontal)
        return box
    }

    // MARK: Bubble

    private func bubble() -> UIView? {
        let ink = display.isOwn ? theme.onOwnBubble : DS.ink
        let content = UI.stack(.vertical, spacing: 8, [])
        if let reply = display.reply { content.addArrangedSubview(quote(reply, ink)) }
        if !display.media.isEmpty {
            content.addArrangedSubview(MediaGridView(display.media, screen: screen, revision: display.revision))
        }
        if display.isThinking {
            // "Thinking": typing dots and a word, no bubble: an AI reply has no bubble.
            content.addArrangedSubview(UI.stack(.horizontal, spacing: 8, alignment: .center, [TypingDots(), UI.label(strings("typing.thinking"), .subheadline, color: DS.mutedInk), UIView()]))
        } else if !display.text.isEmpty {
            // Message text is 16, as in iOS messengers: the widget's 14 reads small on a phone.
            let font = UI.font(.callout)
            let rendered = Markdown.render(display.text, font: font, color: ink, link: ink)
            let text = LinkTextView(rendered, linkColor: ink)
            // Only the visitor's own long message is collapsed (`FoldRule`, by height): the visitor knows what they
            // wrote. They need the whole reply, so incoming messages are never collapsed.
            // The newest message in the feed appears expanded: one just sent does not fold before the eyes.
            // ponytail: text width is computed from the screen width at build time; rotation does not recompute
            // collapsing.
            let line = screen.view.bounds.width - 24, slot: CGFloat = display.avatar != nil ? 40 : 0
            let width = isGhost ? line - slot : (display.cards.isEmpty ? line * 0.8 : line - slot) - 28
            let scale = font.pointSize / 16
            let height = rendered.boundingRect(
                with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).height
            let folds = display.isOwn && width > 0 && FoldRule.folds(textHeight: height, scale: scale)
            if folds, !display.isExpanded {
                text.textContainer.maximumNumberOfLines = FoldRule.lines(pitch: max(font.lineHeight, font.pointSize * Markdown.leading), scale: scale)
                text.textContainer.lineBreakMode = .byTruncatingTail
            }
            text.onLink = { [unowned screen] in screen.open($0) }
            text.isAccessibilityElement = false
            textView = text
            content.addArrangedSubview(text)
            if folds {
                let id = display.messageID ?? 0
                content.addArrangedSubview(UI.link(strings(display.isExpanded ? "message.showLess" : "message.showMore"), color: ink, underlined: true) { [unowned screen] in
                    screen.toggleExpanded(id)
                })
            }
        }
        if let notice = display.notice {
            content.addArrangedSubview(UI.label(notice, .subheadline, color: DS.mutedInk))
        }
        if display.sources.contains(where: { $0.url != nil || $0.slug != nil }) { content.addArrangedSubview(sources()) }
        guard !content.arrangedSubviews.isEmpty else { return nil }
        if isGhost {
            bubbleView = content
            return content
        }

        // Unsent: a thin red bubble outline; the reason and retry are behind the icon in the time line.
        var failed = false
        if case .failed = display.delivery { failed = true }
        let bubble = Bubble(
            display.isOwn ? theme.ownBubble : DS.muted, stroke: failed ? DS.destructive.withAlphaComponent(0.5) : nil,
            trailing: display.isOwn, joined: (display.joinsAbove, display.joinsBelow))
        if case .sending = display.delivery { bubble.alpha = 0.6 }
        // An image without a caption fills the whole bubble; text has 14 × 9 padding, like the system messages bubble.
        let mediaOnly = !display.media.isEmpty && content.arrangedSubviews.count == 1
        let (x, y): (CGFloat, CGFloat) = mediaOnly ? (0, 0) : (14, 9)
        bubbleView = bubble
        return bubble.wrap(content, NSDirectionalEdgeInsets(top: y, leading: x, bottom: y, trailing: x))
    }

    private func quote(_ reply: ChatMessage.Reply, _ ink: UIColor) -> UIView {
        let author = reply.senderID == screen.ownUserID ? strings("reply.you") : (reply.senderName ?? strings("reply.unknown"))
        let snippet = reply.isDeleted ? strings("sdk.deleted") : (reply.text.map(Markdown.plain) ?? (reply.mediaType == nil ? strings("reply.message") : strings("reply.attachment")))
        let bar = UIView()
        bar.backgroundColor = ink.withAlphaComponent(0.5)
        bar.layer.cornerRadius = 1
        bar.widthAnchor.constraint(equalToConstant: 2).isActive = true
        let labels = UI.stack(.vertical, spacing: 1, [
            UI.label(author, .caption1, color: ink, lines: 1, weight: .medium),
            UI.label(snippet, .caption1, color: ink.withAlphaComponent(0.7), lines: 2),
        ])
        let row = UI.stack(.horizontal, spacing: 8, [bar, labels])
        let button = UIControl()
        row.isUserInteractionEnabled = false
        row.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: button.topAnchor), row.bottomAnchor.constraint(equalTo: button.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: button.leadingAnchor), row.trailingAnchor.constraint(equalTo: button.trailingAnchor),
        ])
        let target = reply.messageID
        button.addAction(UIAction { [unowned screen] _ in screen.jump(to: target) }, for: .touchUpInside)
        button.isAccessibilityElement = true
        button.accessibilityTraits = .button
        button.accessibilityLabel = "\(strings("reply.scrollToMessage")): \(author), \(snippet)"
        return button
    }

    private func sources() -> UIView {
        // A source is a button: an article opens as a sheet over the chat, a product at its address.
        // A source with nothing to open it with (no `slug`, no address) is not shown: a title that goes nowhere is
        // useless.
        let list = UI.stack(.vertical, spacing: 6, alignment: .leading, [UI.label(strings("ai.answer.sources"), .caption1, color: DS.mutedInk, weight: .medium)])
        for source in display.sources {
            let open: (() -> Void)? = if let url = source.url {
                { [unowned screen] in screen.open(url) }
            } else if let slug = source.slug {
                { [unowned screen] in screen.openArticle(slug, title: source.title) }
            } else {
                nil
            }
            guard let open else { continue }
            var configuration = UIButton.Configuration.filled()
            configuration.attributedTitle = AttributedString(source.title, attributes: AttributeContainer([.font: UI.font(.subheadline, .medium)]))
            configuration.titleLineBreakMode = .byTruncatingTail
            configuration.image = UIImage(systemName: source.isProduct ? "bag" : "doc.text", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .regular))
            configuration.imagePadding = 8
            (configuration.baseBackgroundColor, configuration.baseForegroundColor) = (DS.card, DS.ink)
            (configuration.background.strokeColor, configuration.background.strokeWidth) = (DS.border, 1)
            configuration.background.cornerRadius = DS.Radius.control
            configuration.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 12)
            let button = TouchButton(configuration: configuration, primaryAction: UIAction { _ in open() })
            button.titleLabel?.numberOfLines = 1
            button.accessibilityHint = strings("ai.answer.sources")
            list.addArrangedSubview(button)
        }
        return list
    }

    // MARK: Under the bubble

    private func reactions() -> UIView {
        let id = display.messageID ?? 0
        let pills = display.reactions.map { reaction -> UIView in
            var configuration = UIButton.Configuration.filled()
            let title = reaction.count > 1 ? "\(reaction.emoji) \(reaction.count)" : reaction.emoji
            configuration.attributedTitle = AttributedString(title, attributes: AttributeContainer([.font: UI.font(.subheadline, .medium)]))
            configuration.cornerStyle = .capsule
            configuration.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6)
            configuration.baseBackgroundColor = DS.muted
            configuration.baseForegroundColor = DS.ink
            // The visitor's own reaction is outlined in the text color; the pill is cut out of the bubble by a
            // background-colored ring.
            configuration.background.strokeColor = reaction.mine ? DS.ink : DS.canvas
            configuration.background.strokeWidth = reaction.mine ? 1.5 : 3
            configuration.background.strokeOutset = reaction.mine ? 0 : 3
            let button = TouchButton(configuration: configuration, primaryAction: UIAction { [unowned screen] _ in
                screen.toggleReaction(reaction.emoji, on: id)
            })
            // Others' reactions on the visitor's own message are only shown: the visitor reacts to incoming ones.
            button.isUserInteractionEnabled = !display.isOwn
            button.accessibilityLabel = strings("reactions.reactWith", reaction.emoji) + (reaction.count > 1 ? ", \(reaction.count)" : "")
            return button
        }
        return UI.stack(.horizontal, spacing: 8, pills)
    }

    /// The line under the bubble, like the widget's message footer: time, "edited", delivery status and AI reply
    /// rating.
    private func meta() -> UIView? {
        var parts: [UIView] = []
        func words(_ text: String) {
            let label = UI.label(text, .caption1, color: DS.mutedInk, lines: 1)
            label.isAccessibilityElement = false
            parts.append(label)
        }
        if let time = display.time { words(time) }
        if display.isEdited {
            let label = UI.label(strings("message.edited"), .caption2, color: DS.mutedInk.withAlphaComponent(0.6), lines: 1)
            label.font = UIFontMetrics(forTextStyle: .caption2).scaledFont(for: .italicSystemFont(ofSize: 10))
            label.isAccessibilityElement = false
            parts.append(label)
        }
        if display.isTranslated { words(strings("translation.translated")) }
        if display.isTranslated || display.canShowTranslation {
            parts.append(UI.link(strings(display.isTranslated ? "translation.showOriginal" : "translation.showTranslation"), color: DS.ink, style: .caption1, underlined: true) { [unowned screen] in
                screen.toggleOriginal()
            })
        }
        // Checkmarks as in the widget: one is sent, two faint are delivered, two bold are read.
        switch display.delivery {
        case .sending:
            parts.append(UI.icon("clock", color: DS.mutedInk.withAlphaComponent(0.7)))
        case .sent:
            parts.append(UI.icon("checkmark", 12, color: DS.mutedInk.withAlphaComponent(0.7), weight: .medium))
        case .delivered:
            parts.append(ticks(DS.mutedInk.withAlphaComponent(0.6), .medium))
        case .read:
            parts.append(ticks(DS.mutedInk, .heavy))
        case .failed:
            // An error is an icon, not text under the bubble: tap for the reason, retry and delete.
            let mark = TouchButton(type: .system)
            mark.setImage(UIImage(systemName: "exclamationmark.circle", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .medium)), for: .normal)
            mark.tintColor = DS.destructive
            mark.accessibilityLabel = "\(strings("message.notSent")). \(strings("message.tapToRetry"))"
            mark.showsMenuAsPrimaryAction = true
            mark.menu = screen.failureMenu(for: display)
            parts.append(mark)
        case nil:
            break
        }
        // "Copy" lives in the long-press menu (and in VoiceOver actions): there is no separate button under the reply.
        if let verdict = display.verdict, let id = display.messageID {
            for (up, symbol, label) in [(true, "hand.thumbsup", "ai.answer.resolved.yes"), (false, "hand.thumbsdown", "ai.answer.resolved.no")] {
                let chosen = verdict == (up ? .up : .down)
                let button = action(chosen ? symbol + ".fill" : symbol, strings(label)) { [unowned screen] in screen.rateAnswer(id, helpful: up) }
                button.tintColor = chosen ? DS.ink : DS.mutedInk
                button.isEnabled = verdict == .ask
                parts.append(button)
            }
            if display.offersHuman, verdict == .ask {
                parts.append(UI.link(strings("ai.answer.resolved.needHuman"), color: DS.ink, style: .caption1, underlined: true) { [unowned screen] in screen.askForHuman(id) })
            }
        }
        guard !parts.isEmpty else { return nil }
        return UI.stack(.horizontal, spacing: 6, alignment: .center, parts)
    }

    /// Action icon in the time line: 14 visually, 44 for the finger.
    private func action(_ symbol: String, _ label: String, _ run: @escaping () -> Void) -> UIButton {
        let button = TouchButton(type: .system)
        button.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .regular)), for: .normal)
        button.tintColor = DS.mutedInk
        button.accessibilityLabel = label
        button.addAction(UIAction { _ in run() }, for: .touchUpInside)
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: 22).isActive = true
        return button
    }

    private func ticks(_ color: UIColor, _ weight: UIImage.SymbolWeight) -> UIView {
        // There is no double checkmark among the system icons: two single ones overlapped.
        UI.stack(.horizontal, spacing: -6, alignment: .center, [UI.icon("checkmark", 12, color: color, weight: weight), UI.icon("checkmark", 12, color: color, weight: weight)])
    }
}
#endif
