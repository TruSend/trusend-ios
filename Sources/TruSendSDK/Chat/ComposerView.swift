#if canImport(UIKit)
import UIKit

/// An attachment picked before sending: a card above the input field.
struct PendingAttachment: Equatable {
    let id = UUID()
    let fileURL: URL
    let name: String
    let mime: String
    let size: Int64
    var thumbnail: UIImage?

    static func == (a: PendingAttachment, b: PendingAttachment) -> Bool { a.id == b.id }
    var isImage: Bool { mime.hasPrefix("image/") }
}

/// A single-line input field, as in iOS messengers: the attachments "plus" on the left, a capsule field, the send
/// arrow inside it on the right. An empty field takes one line, not two like the widget card: on a phone the feed
/// matters more. Up to 6 lines, a counter past 90% of the limit, Return inserts a line break. Above the field is a
/// refusal or error line; the reply strip and attachments are inside the capsule.
final class ComposerView: UIView, UITextViewDelegate {
    /// The server accepts up to 4096 UTF-16 code units of text (server contract); the field allows no longer.
    static let limit = 4096

    var onSend: ((String) -> Void)?
    var onTextChange: ((String) -> Void)?
    var onCancelReply: (() -> Void)?
    var onRemoveAttachment: ((UUID) -> Void)?
    var onPaste: (([NSItemProvider]) -> Void)?

    private var strings: L10n
    private let notice = UILabel()
    private let replyBar = UIStackView()
    private let replyTitle = UILabel()
    private let replyText = UILabel()
    private let cancelReply = TouchButton(type: .system)
    private let chips = UIStackView()
    private let chipScroll = UIScrollView()
    private let field = PastingTextView()
    private let placeholder = UILabel()
    private let counter = UILabel()
    private let attach = TouchButton(type: .system)
    private let send = TouchButton(type: .system)
    private let box = Surface(DS.card, border: DS.input, radius: 20, shadow: true)
    private var fieldHeight: NSLayoutConstraint!
    private var hasAttachments = false
    private var theme: ChatTheme
    private weak var counterLine: UIView?

    init(strings: L10n, theme: ChatTheme) {
        self.strings = strings
        self.theme = theme
        super.init(frame: .zero)
        build()
        setStrings(strings)
        apply(theme)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var text: String {
        get { field.text ?? "" }
        set {
            field.text = newValue
            textViewDidChange(field)
        }
    }

    var attachmentsEnabled = true { didSet { attach.isHidden = !attachmentsEnabled } }

    func setAttachMenu(_ menu: UIMenu) { attach.menu = menu }

    /// The interface language: at creation and when the Portal settings change it. The attachment chips are made anew
    /// by `setAttachments`.
    /// ponytail: a reply strip already open keeps its title until that reply ends.
    func setStrings(_ strings: L10n) {
        self.strings = strings
        cancelReply.accessibilityLabel = strings("reply.cancel")
        field.accessibilityLabel = strings("chat.input.placeholder")
        placeholder.text = strings("chat.input.placeholder")
        attach.accessibilityLabel = strings("aria.attach_file")
        send.accessibilityLabel = strings("aria.send_message")
    }

    func setPlaceholder(_ text: String) { placeholder.text = text }

    /// The line above the field: sign-in refusal, conversation limit error, attachment error. The field is not
    /// blocked.
    func setNotice(_ text: String?, isError: Bool = false, icon: String? = nil) {
        notice.textColor = isError ? DS.destructive : DS.ink
        reveal(notice, text != nil)
        guard let text, let icon, let image = UIImage(systemName: icon, withConfiguration: UIImage.SymbolConfiguration(font: notice.font)) else { return notice.text = text }
        let line = NSMutableAttributedString(attachment: NSTextAttachment(image: image.withRenderingMode(.alwaysTemplate)))
        line.append(NSAttributedString(string: "  " + text))
        notice.attributedText = line
    }

    func setReply(author: String?, snippet: String?) {
        // The text changes before expanding and stays while collapsing: the strip is not left empty mid-animation.
        if author != nil {
            replyTitle.text = author.map { "\(strings("reply.replyingTo")) \($0)" }
            replyText.text = snippet
        }
        reveal(replyBar, author != nil)
    }

    /// The hidden strip keeps the last reply for its collapse animation: after a visitor change it is not kept.
    func forgetReply() { (replyTitle.text, replyText.text) = (nil, nil) }

    func setAttachments(_ items: [PendingAttachment]) {
        chips.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for item in items { chips.addArrangedSubview(chip(item)) }
        reveal(chipScroll, !items.isEmpty)
        hasAttachments = !items.isEmpty
        refreshSend()
    }

    func focus() { field.becomeFirstResponder() }

    /// The reply strip, attachments and refusal line expand the field smoothly, together with the feed above it.
    private func reveal(_ part: UIView, _ shown: Bool) {
        guard part.isHidden == shown else { return }
        if shown { part.alpha = 0 }
        Motion.animate(self, Motion.quick + 0.07) {
            (part.isHidden, part.alpha) = (!shown, shown ? 1 : 0)
            self.window?.layoutIfNeeded()
        }
    }

    func apply(_ theme: ChatTheme) {
        self.theme = theme
        field.tintColor = theme.accent
        refreshSend()
    }

    // MARK: Layout

    private func build() {
        notice.font = UI.font(.caption1)
        notice.adjustsFontForContentSizeCategory = true
        notice.numberOfLines = 0
        notice.isHidden = true

        replyTitle.font = UI.font(.caption1, .medium)
        replyText.font = UI.font(.caption1)
        [replyTitle, replyText].forEach {
            $0.adjustsFontForContentSizeCategory = true
            $0.textColor = DS.mutedInk
        }
        let replyLabels = UIStackView(arrangedSubviews: [replyTitle, replyText])
        replyLabels.axis = .vertical
        cancelReply.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .medium)), for: .normal)
        cancelReply.tintColor = DS.mutedInk
        cancelReply.addAction(UIAction { [weak self] _ in self?.onCancelReply?() }, for: .touchUpInside)
        cancelReply.widthAnchor.constraint(equalToConstant: 28).isActive = true
        [UI.icon("arrowshape.turn.up.left"), replyLabels, cancelReply].forEach(replyBar.addArrangedSubview)
        replyBar.spacing = 8
        replyBar.alignment = .center
        replyBar.isLayoutMarginsRelativeArrangement = true
        replyBar.layoutMargins = UIEdgeInsets(top: 8, left: 14, bottom: 0, right: 8)
        replyBar.isHidden = true

        chips.spacing = 8
        chips.translatesAutoresizingMaskIntoConstraints = false
        chipScroll.addSubview(chips)
        chipScroll.showsHorizontalScrollIndicator = false
        chipScroll.contentInset = UIEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        chipScroll.isHidden = true
        NSLayoutConstraint.activate([
            chips.topAnchor.constraint(equalTo: chipScroll.contentLayoutGuide.topAnchor, constant: 8),
            chips.bottomAnchor.constraint(equalTo: chipScroll.contentLayoutGuide.bottomAnchor),
            chips.leadingAnchor.constraint(equalTo: chipScroll.contentLayoutGuide.leadingAnchor),
            chips.trailingAnchor.constraint(equalTo: chipScroll.contentLayoutGuide.trailingAnchor),
            chips.heightAnchor.constraint(equalToConstant: 64),
            chipScroll.heightAnchor.constraint(equalToConstant: 72),
        ])

        // Text size 16, like `text-base` of the widget field; 9 padding top and bottom gives a 38-high line.
        field.font = UI.font(.callout)
        field.adjustsFontForContentSizeCategory = true
        field.backgroundColor = .clear
        field.textColor = DS.ink
        field.delegate = self
        field.isScrollEnabled = false
        field.textContainerInset = UIEdgeInsets(top: 9, left: 9, bottom: 9, right: 0)
        field.onPaste = { [weak self] in self?.onPaste?($0) }
        placeholder.font = field.font
        placeholder.adjustsFontForContentSizeCategory = true
        placeholder.textColor = DS.mutedInk
        placeholder.isAccessibilityElement = false
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        let input = UIView()
        field.translatesAutoresizingMaskIntoConstraints = false
        input.addSubview(field)
        input.addSubview(placeholder)
        fieldHeight = field.heightAnchor.constraint(equalToConstant: Self.minHeight)
        NSLayoutConstraint.activate([
            field.topAnchor.constraint(equalTo: input.topAnchor), field.bottomAnchor.constraint(equalTo: input.bottomAnchor),
            field.leadingAnchor.constraint(equalTo: input.leadingAnchor), field.trailingAnchor.constraint(equalTo: input.trailingAnchor),
            fieldHeight,
            placeholder.leadingAnchor.constraint(equalTo: field.leadingAnchor, constant: 14),
            placeholder.trailingAnchor.constraint(lessThanOrEqualTo: field.trailingAnchor, constant: -4),
            placeholder.topAnchor.constraint(equalTo: field.topAnchor, constant: 9),
        ])

        // A "plus" in a grey circle is the familiar iOS entry to the "camera, photo, files" menu; it sits outside,
        // by the bottom line of the field.
        attach.setImage(UIImage(systemName: "plus", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)), for: .normal)
        attach.tintColor = DS.ink
        attach.backgroundColor = DS.muted
        attach.layer.cornerRadius = Self.minHeight / 2
        attach.showsMenuAsPrimaryAction = true
        send.setImage(UIImage(systemName: "arrow.up", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)), for: .normal)
        send.layer.cornerRadius = 15
        send.addAction(UIAction { [weak self] _ in self?.submit() }, for: .touchUpInside)
        NSLayoutConstraint.activate([
            attach.widthAnchor.constraint(equalToConstant: Self.minHeight), attach.heightAnchor.constraint(equalToConstant: Self.minHeight),
            send.widthAnchor.constraint(equalToConstant: 30), send.heightAnchor.constraint(equalToConstant: 30),
        ])
        // The arrow sits by the last line: the field grows upward, the button stays under the finger.
        let sendHolder = UIStackView(arrangedSubviews: [send])
        sendHolder.isLayoutMarginsRelativeArrangement = true
        sendHolder.layoutMargins = UIEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
        let line = UIStackView(arrangedSubviews: [input, sendHolder])
        line.alignment = .bottom

        let card = UIStackView(arrangedSubviews: [replyBar, chipScroll, line])
        card.axis = .vertical
        box.wrap(card, .zero)
        let row = UIStackView(arrangedSubviews: [attach, box])
        row.spacing = 8
        row.alignment = .bottom

        counter.font = UI.font(.caption2)
        counter.adjustsFontForContentSizeCategory = true
        counter.textColor = DS.mutedInk
        let counterLine = UIStackView(arrangedSubviews: [UIView(), counter])
        counterLine.isHidden = true
        self.counterLine = counterLine

        let stack = UIStackView(arrangedSubviews: [notice, row, counterLine])
        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
        ])
        refreshSend()
    }

    /// One line of 16 text with the field padding; the attachments circle is the same height.
    private static let minHeight: CGFloat = 38

    // When focused, the border darkens to the text color: the widget's `border-ring`.
    func textViewDidBeginEditing(_ textView: UITextView) { box.border = DS.ink }
    func textViewDidEndEditing(_ textView: UITextView) { box.border = DS.input }

    private func chip(_ item: PendingAttachment) -> UIView {
        let card = Surface(DS.card, radius: DS.Radius.control)
        card.clipsToBounds = true
        let content: UIView
        if let thumbnail = item.thumbnail {
            let image = UIImageView(image: thumbnail)
            image.contentMode = .scaleAspectFill
            image.clipsToBounds = true
            image.widthAnchor.constraint(equalToConstant: 64).isActive = true
            content = image
        } else {
            let label = UI.label(item.name, .caption1, lines: 2, weight: .medium)
            label.lineBreakMode = .byTruncatingMiddle
            let row = UIStackView(arrangedSubviews: [UI.icon("doc", 16), label])
            row.spacing = 8
            row.alignment = .center
            row.isLayoutMarginsRelativeArrangement = true
            row.layoutMargins = UIEdgeInsets(top: 0, left: 10, bottom: 0, right: 30)
            row.widthAnchor.constraint(lessThanOrEqualToConstant: 180).isActive = true
            content = row
        }
        let remove = TouchButton(type: .system)
        remove.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 9, weight: .bold)), for: .normal)
        remove.tintColor = DS.ink
        remove.backgroundColor = DS.card
        remove.layer.cornerRadius = 10
        remove.accessibilityLabel = strings("aria.remove_attachment", item.name)
        let id = item.id
        remove.addAction(UIAction { [weak self] _ in self?.onRemoveAttachment?(id) }, for: .touchUpInside)
        for view in [content, remove] {
            view.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(view)
        }
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: card.topAnchor), content.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: card.leadingAnchor), content.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            remove.topAnchor.constraint(equalTo: card.topAnchor, constant: 4),
            remove.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -4),
            remove.widthAnchor.constraint(equalToConstant: 20), remove.heightAnchor.constraint(equalToConstant: 20),
        ])
        card.isAccessibilityElement = false
        return card
    }

    // MARK: Input

    private func submit() {
        let text = field.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || hasAttachments else { return }
        onSend?(text)
    }

    private func refreshSend() {
        let ready = hasAttachments || !field.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let changed = ready != send.isEnabled
        send.isEnabled = ready
        // Nothing to send: the button is grey, not a translucent brand color, so it does not look half-pressed.
        let paint = { [send, theme] in
            send.backgroundColor = ready ? theme.accent : DS.muted
            send.tintColor = ready ? theme.onAccent : DS.mutedInk
        }
        guard changed, window != nil else { return paint() }
        // The button "wakes up" with the first character: the color flows in and the button bounces slightly.
        UIView.transition(with: send, duration: Motion.quick, options: [.transitionCrossDissolve, .allowUserInteraction], animations: paint)
        guard ready, !UIAccessibility.isReduceMotionEnabled else { return }
        send.transform = CGAffineTransform(scaleX: 0.8, y: 0.8)
        UIView.animate(withDuration: Motion.settle, delay: 0, usingSpringWithDamping: 0.55, initialSpringVelocity: 0, options: .allowUserInteraction) { [send] in send.transform = .identity }
    }

    func textViewDidChange(_ textView: UITextView) {
        placeholder.isHidden = !textView.text.isEmpty
        refreshSend()
        let used = textView.text.utf16.count
        counterLine?.isHidden = used < Self.limit * 9 / 10
        counter.text = "\(used) / \(Self.limit)"
        counter.textColor = used >= Self.limit ? DS.destructive : DS.mutedInk
        resize()
        onTextChange?(textView.text)
    }

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        // Length is counted as on the server, in UTF-16 code units; a paste longer than the remainder is truncated,
        // not dropped entirely.
        let current = textView.text as NSString
        let room = Self.limit - (current.length - range.length)
        let incoming = text as NSString
        guard incoming.length > room else { return true }
        guard room > 0 else { return false }
        // Truncate at a character boundary: the server has no use for half an emoji.
        let cut = incoming.rangeOfComposedCharacterSequences(for: NSRange(location: 0, length: room))
        let fitting = cut.length > room ? "" : incoming.substring(with: cut)
        textView.text = current.replacingCharacters(in: range, with: fitting)
        textViewDidChange(textView)
        return false
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        resize()
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        resize()
    }

    /// The field grows up to six lines, but no more than a quarter of the screen: with large type the feed stays
    /// visible above the keyboard.
    private func resize() {
        guard field.bounds.width > 0, let font = field.font else { return }
        let fitting = field.sizeThatFits(CGSize(width: field.bounds.width, height: .greatestFiniteMagnitude)).height
        let lines = ceil(font.lineHeight * 6) + field.textContainerInset.top + field.textContainerInset.bottom
        let maxHeight = min(lines, max(ceil(font.lineHeight * 2), (window?.bounds.height ?? .greatestFiniteMagnitude) / 4))
        let height = max(Self.minHeight, min(fitting, maxHeight))
        field.isScrollEnabled = fitting > maxHeight
        guard abs(fieldHeight.constant - height) > 0.5 else { return }
        // A new line expands the field smoothly; the first layout and pasting a large text are immediate.
        let step = abs(fieldHeight.constant - height) < font.lineHeight * 1.5 && fieldHeight.constant > 0
        fieldHeight.constant = height
        if step { Motion.animate(self, Motion.quick) { self.window?.layoutIfNeeded() } }
    }
}

/// A field that hands pasted images and files to the outside: the system "Paste" menu works for them too.
private final class PastingTextView: UITextView {
    var onPaste: (([NSItemProvider]) -> Void)?

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), UIPasteboard.general.hasImages { return onPaste != nil }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        let providers = UIPasteboard.general.itemProviders.filter { $0.hasItemConformingToTypeIdentifier("public.image") }
        if !providers.isEmpty, UIPasteboard.general.hasImages, !UIPasteboard.general.hasStrings {
            onPaste?(providers)
        } else {
            super.paste(sender)
        }
    }
}
#endif
