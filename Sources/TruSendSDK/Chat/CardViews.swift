#if canImport(UIKit)
import UIKit

/// What the visitor typed into a form and its current status. Lives in the screen: the cell is rebuilt, input stays.
struct FormState: Equatable {
    var values: [String: String] = [:]
    /// Per-field errors, already translated.
    var errors: [String: String] = [:]
    var isBusy = false
    /// Line under the form: general error or outcome.
    var note: String?
    var isDone = false
    /// The server refused without a field: the card no longer accepts an answer.
    var isBlocked = false
    /// The form was just rejected: the first field with an error gets focus once.
    var focusError = false
    var revision = 0
}

/// Form field: AI action card, pre-chat form, email.
struct FormField {
    let name: String
    let label: String
    /// `TEXT`, `TEXTAREA`, `EMAIL`, `PHONE`, `NUMBER`, `SELECT`, `CHECKBOX`; unknown is treated as `TEXT`.
    let type: String
    let required: Bool
    var options: [(value: String, label: String)] = []
    var placeholder: String?
}

/// Form fields in a column. Values are read and written through the screen by form key.
/// In a question card the field is a capsule, like the composer. A single question (email) is sent by an arrow inside
/// the field, and needs no label above it: the placeholder plays that role. A multi-field form is sent by a labeled
/// button below: an arrow in the last field read as part of that field, especially in a select.
/// In an AI action card it is the web widget's `Input`: 14 medium label above a rectangle with field corner radius,
/// sent by the card's buttons.
final class FormFieldsView: UIStackView, UITextFieldDelegate, UITextViewDelegate {
    struct Submit {
        let label: String
        var busy = false
        let action: () -> Void
    }

    private unowned let screen: ChatViewController
    /// The same screen for the end of editing, which may come while the screen is already being torn down.
    private weak var editingScreen: ChatViewController?
    private let key: String
    private let pill: Bool
    /// Fields with a keyboard, in order: "Next" moves to the following one.
    private var inputs: [UIView] = []
    private weak var firstInvalid: UIView?
    /// Red outline and error line by field name: they clear as soon as the person starts correcting.
    private var marks: [String: (box: Surface?, note: UIView)] = [:]
    private var focusesError = false
    private var onReturn: (() -> Void)?

    /// `locked`: the answer is already sent: fields are visible but dimmed until the server changes the card state.
    init(_ fields: [FormField], key: String, screen: ChatViewController, pill: Bool = true, locked: Bool = false, submit: Submit? = nil) {
        self.screen = screen
        self.key = key
        self.pill = pill
        super.init(frame: .zero)
        editingScreen = screen
        axis = .vertical
        spacing = pill ? 8 : 12
        let state = screen.forms[key] ?? FormState()
        let single = fields.count == 1
        for field in fields {
            let send = single ? submit.map { UI.sendButton($0.label, size: 36, theme: screen.theme, busy: $0.busy, action: $0.action) } : nil
            let error = state.errors[field.name]
            let input = input(field, value: state.values[field.name], invalid: error != nil, send: send)
            if error != nil, firstInvalid == nil { firstInvalid = input }
            var parts = [input]
            if field.type != "CHECKBOX", !(pill && single && field.placeholder != nil) {
                let caption = pill ? UI.label(nil, .caption1, color: DS.mutedInk) : UI.label(nil, .subheadline, weight: .medium)
                caption.attributedText = Self.starred(field)
                parts.insert(inset(caption), at: 0)
            }
            if let error {
                let note = inset(UI.error(error))
                marks[field.name] = (input as? Surface, note)
                parts.append(note)
            }
            addArrangedSubview(UI.stack(.vertical, spacing: pill ? 4 : 6, parts))
        }
        if !single, let submit {
            let button = UI.button(submit.label, filled: true, theme: screen.theme, pill: true, action: submit.action)
            button.configuration?.showsActivityIndicator = submit.busy
            button.isEnabled = !submit.busy
            addArrangedSubview(button)
            setCustomSpacing(12, after: arrangedSubviews[arrangedSubviews.count - 2])
        }
        // The last field submits the form from the keyboard if the form has its own submit.
        for (index, input) in inputs.enumerated() {
            (input as? UITextField)?.returnKeyType = index < inputs.count - 1 ? .next : submit == nil ? .done : .send
        }
        onReturn = submit?.action
        let off = locked || state.isBusy
        isUserInteractionEnabled = !off
        if off, !pill { alpha = 0.5 }
        focusesError = state.focusError
    }

    /// The error may be off screen, above the button: its field scrolls into the feed, a text one with the keyboard at
    /// once.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, focusesError, let target = firstInvalid else { return }
        focusesError = false
        screen.forms[key]?.focusError = false
        DispatchQueue.main.async { [weak self] in
            var list = target.superview
            while let view = list, !(view is UICollectionView) { list = view.superview }
            (list as? UIScrollView).map { $0.scrollRectToVisible(target.convert(target.bounds, to: $0).insetBy(dx: 0, dy: -40), animated: true) }
            self?.inputs.first { $0.isDescendant(of: target) }?.becomeFirstResponder()
            UIAccessibility.post(notification: .layoutChanged, argument: target)
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    /// New field value. The error under it clears in place: the line stays empty so the form does not jump under the
    /// finger.
    private func set(_ name: String, _ value: String) {
        screen.setFormValue(key, name, value)
        guard let mark = marks.removeValue(forKey: name) else { return }
        mark.box?.border = inputs.contains { $0.isFirstResponder && mark.box.map($0.isDescendant(of:)) == true } ? DS.ink : DS.input
        mark.note.alpha = 0
        screen.forms[key]?.errors[name] = nil
    }

    /// Field label; the required asterisk is red.
    private static func starred(_ field: FormField) -> NSAttributedString {
        let text = NSMutableAttributedString(string: field.label)
        if field.required { text.append(NSAttributedString(string: "\u{2009}*", attributes: [.foregroundColor: DS.destructive])) }
        return text
    }

    /// Label and error align with the capsule field's text.
    private func inset(_ view: UIView) -> UIView {
        guard pill else { return view }
        let box = UIStackView(arrangedSubviews: [view])
        box.isLayoutMarginsRelativeArrangement = true
        box.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 14)
        return box
    }

    /// Field outline: white, `--input` colored border, red on error; height 44 for a finger.
    private func boxed(_ control: UIView, multiline: Bool = false, invalid: Bool, send: UIView?) -> UIView {
        let row = UI.stack(.horizontal, spacing: 4, alignment: multiline ? .bottom : .center, [control] + (send.map { [$0] } ?? []))
        let box = Surface(DS.card, border: invalid ? DS.destructive : DS.input, radius: !pill ? DS.Radius.control : multiline ? DS.Radius.card : 22, shadow: true)
        box.wrap(row, NSDirectionalEdgeInsets(top: multiline ? 4 : 0, leading: pill ? 14 : 12, bottom: multiline ? 4 : 0, trailing: send == nil ? 12 : 4))
        box.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        return box
    }

    private func input(_ field: FormField, value: String?, invalid: Bool, send: UIView?) -> UIView {
        let name = field.name
        switch field.type {
        case "SELECT":
            // System menu button: keeps the checkmark and selected label itself. The first item is empty, as in the
            // web widget.
            var configuration = UIButton.Configuration.plain()
            configuration.contentInsets = .zero
            // We draw our own arrows, gray, the same on iOS 15 and later.
            if #available(iOS 16.0, *) { configuration.indicator = .none }
            configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var attributes = attributes
                attributes.font = UI.font(.callout)
                return attributes
            }
            let button = TouchButton(configuration: configuration)
            button.contentHorizontalAlignment = .leading
            // The translation is shown, the original value is sent.
            let options = [(value: "", label: "—")] + field.options
            button.menu = UIMenu(children: options.map { option in
                UIAction(title: option.label, state: option.value == (value ?? "") ? .on : .off) { [unowned self] _ in
                    set(name, option.value)
                }
            })
            (button.showsMenuAsPrimaryAction, button.changesSelectionAsPrimaryAction) = (true, true)
            // An empty selection is gray, like a field placeholder: a black dash reads as an answer.
            button.configurationUpdateHandler = { button in
                let empty = button.menu?.selectedElements.first == button.menu?.children.first
                button.configuration?.baseForegroundColor = empty ? DS.mutedInk : DS.ink
            }
            button.accessibilityLabel = field.label
            return boxed(UI.stack(.horizontal, spacing: 8, alignment: .center, [button, UI.icon("chevron.up.chevron.down", 14)]), invalid: invalid, send: send)
        case "CHECKBOX":
            // The whole row is one button: the finger hits the label, not the box. iOS has no system checkbox,
            // and a switch reads as a setting that takes effect immediately.
            var configuration = UIButton.Configuration.plain()
            var title = AttributedString(Self.starred(field))
            title.font = UI.font(.subheadline)
            configuration.attributedTitle = title
            configuration.baseForegroundColor = DS.ink
            configuration.titleLineBreakMode = .byWordWrapping
            (configuration.imagePadding, configuration.contentInsets) = (8, NSDirectionalEdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            let row = TouchButton(configuration: configuration)
            row.contentHorizontalAlignment = .leading
            var on = value == "true"
            let accent = screen.theme.accent
            let symbol = UIImage.SymbolConfiguration(pointSize: UIFontMetrics(forTextStyle: .subheadline).scaledValue(for: 20), weight: .regular)
            row.configurationUpdateHandler = { button in
                button.configuration?.image = UIImage(systemName: on ? "checkmark.square.fill" : "square", withConfiguration: symbol)
                button.configuration?.imageColorTransformer = UIConfigurationColorTransformer { _ in on ? accent : DS.input }
                button.accessibilityTraits = on ? [.button, .selected] : .button
            }
            row.addAction(UIAction { [unowned self, unowned row] _ in
                on.toggle()
                set(name, on ? "true" : "false")
                row.setNeedsUpdateConfiguration()
            }, for: .touchUpInside)
            row.accessibilityLabel = field.label
            return row
        case "TEXTAREA":
            let area = UITextView()
            area.text = value
            area.font = UI.font(.callout)
            area.adjustsFontForContentSizeCategory = true
            area.textColor = DS.ink
            area.backgroundColor = .clear
            area.textContainerInset = UIEdgeInsets(top: 8, left: -5, bottom: 8, right: 0)
            // Together with the outline padding it is 60, like `min-h-15` on `Textarea`.
            area.heightAnchor.constraint(equalToConstant: UIFontMetrics(forTextStyle: .callout).scaledValue(for: 52)).isActive = true
            area.delegate = self
            area.accessibilityIdentifier = name
            area.accessibilityLabel = field.label
            inputs.append(area)
            return boxed(area, multiline: true, invalid: invalid, send: send)
        default:
            let text = UITextField()
            text.text = value
            text.attributedPlaceholder = field.placeholder.map { NSAttributedString(string: $0, attributes: [.foregroundColor: DS.mutedInk]) }
            text.font = UI.font(.callout)
            text.adjustsFontForContentSizeCategory = true
            text.textColor = DS.ink
            text.autocorrectionType = .no
            switch field.type {
            case "EMAIL": (text.keyboardType, text.textContentType, text.autocapitalizationType) = (.emailAddress, .emailAddress, .none)
            case "PHONE": (text.keyboardType, text.textContentType) = (.phonePad, .telephoneNumber)
            case "NUMBER": text.keyboardType = .decimalPad
            default: break
            }
            text.delegate = self
            text.accessibilityIdentifier = name
            text.accessibilityLabel = field.label
            text.addAction(UIAction { [unowned self, unowned text] _ in set(name, text.text ?? "") }, for: .editingChanged)
            inputs.append(text)
            return boxed(text, invalid: invalid, send: send)
        }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        let next = inputs.firstIndex(of: textField).flatMap { $0 + 1 < inputs.count ? inputs[$0 + 1] : nil }
        if next?.becomeFirstResponder() != true {
            textField.resignFirstResponder()
            onReturn?()
        }
        return true
    }

    /// A focused field darkens to the text color, like the composer; focus does not repaint the red error outline.
    private func ring(_ input: UIView, _ on: Bool) {
        if on { editingScreen?.editedField = input } else if editingScreen?.editedField === input { editingScreen?.editedField = nil }
        var host = input.superview
        while let view = host, !(view is Surface) { host = view.superview }
        guard let box = host as? Surface, !marks.values.contains(where: { $0.box === box }) else { return }
        box.border = on ? DS.ink : DS.input
    }

    func textFieldDidBeginEditing(_ textField: UITextField) { ring(textField, true) }
    func textFieldDidEndEditing(_ textField: UITextField) { ring(textField, false) }
    func textViewDidBeginEditing(_ textView: UITextView) { ring(textView, true) }
    func textViewDidEndEditing(_ textView: UITextView) { ring(textView, false) }

    func textViewDidChange(_ textView: UITextView) {
        set(textView.accessibilityIdentifier ?? "", textView.text)
    }
}

/// Horizontal strip of tiles: card carousel, products.
final class TileStrip: UIScrollView {
    init(_ tiles: [UIView], width: CGFloat) {
        super.init(frame: .zero)
        showsHorizontalScrollIndicator = false
        alwaysBounceHorizontal = tiles.count > 1
        // Tiles of one height: all buttons sit on one line, like `mt-auto` in the web widget.
        let stack = UI.stack(.horizontal, spacing: 8, tiles)
        tiles.forEach { $0.widthAnchor.constraint(equalToConstant: width).isActive = true }
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentLayoutGuide.topAnchor), stack.bottomAnchor.constraint(equalTo: contentLayoutGuide.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: contentLayoutGuide.leadingAnchor), stack.trailingAnchor.constraint(equalTo: contentLayoutGuide.trailingAnchor),
            stack.heightAnchor.constraint(equalTo: frameLayoutGuide.heightAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// AI action card: fields, buttons, carousel, products, order and state from the server.
final class ActionCardView: UIView {
    private unowned let screen: ChatViewController
    private let card: ActionCard
    private let messageID: Int64
    private var key: String { "card:\(card.cardID)" }
    private var strings: L10n { screen.strings }

    init(_ card: ActionCard, messageID: Int64, submitted: Bool, screen: ChatViewController) {
        self.card = card
        self.messageID = messageID
        self.screen = screen
        super.init(frame: .zero)
        let form = screen.forms[key] ?? FormState()
        let tracked = card.state != nil
        // A card with state is closed only by the server: after a tap it stays with dimmed fields and buttons until
        // the new state arrives, so the height does not jump. A card without state is closed by the answer itself.
        let settled = tracked ? card.state != "WAITING_CUSTOMER" : submitted || form.isDone
        let locked = submitted || form.isBusy || form.isDone || form.isBlocked
        // Content width: feed minus padding, avatar space and card padding; the card is at most 384 wide, like
        // `max-w-sm`.
        let inner = min(screen.view.bounds.width - 88, 384 - 24)

        // Spacing of the web widget card: description 4 points under the title, blocks 12 apart, small lines 8.
        let column = UI.stack(.vertical, spacing: 12, [])
        func add(_ view: UIView, gap: CGFloat = 12) {
            if let last = column.arrangedSubviews.last { column.setCustomSpacing(gap, after: last) }
            column.addArrangedSubview(view)
        }
        // Products are separate card tiles under the answer text, without a shared frame or title, as in the web
        // widget.
        let bare = !card.products.isEmpty
        if card.kind == "ORDER", let order = card.order {
            add(orderView(order, within: inner))
        } else if !bare {
            // An unfamiliar state gets no label: the card stays, but without a badge and buttons.
            let badge = !card.isUnderstood ? nil : card.state.map(stateBadge) ?? (settled ? UI.pill(strings("chat.card.submitted")) : nil)
            if let title = card.title {
                add(Self.header(UI.label(title, .subheadline, weight: .medium), badge, within: inner))
            } else if let badge {
                add(UI.aligned(badge, trailing: false))
            }
            if let body = card.body { add(UI.label(body, .subheadline, color: DS.mutedInk), gap: 4) }
        }
        if bare { add(TileStrip(card.products.map(productTile), width: 144)) }
        if settled {
            // What the person answered: "label: value" instead of fields and buttons.
            let answers = card.fields.compactMap { field -> UIView? in
                let raw = (form.values[field.name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty, field.type != "CHECKBOX" || raw == "true" else { return nil }
                // Shows what was in the field: the option's translation, a checkmark.
                let value = field.type == "CHECKBOX" ? "✓" : field.options.first { $0.value == raw }?.label ?? raw
                let text = NSMutableAttributedString(string: "\(field.label): ", attributes: [.foregroundColor: DS.mutedInk])
                text.append(NSAttributedString(string: value, attributes: [.foregroundColor: DS.ink]))
                let line = UI.label(nil, .subheadline)
                line.attributedText = text
                return line
            }
            if !answers.isEmpty { add(UI.stack(.vertical, spacing: 2, answers), gap: 8) }
        } else {
            if card.isUnderstood, !card.fields.isEmpty {
                let fields = card.fields.map { FormField(name: $0.name, label: $0.label, type: $0.type, required: $0.required, options: $0.options) }
                add(FormFieldsView(fields, key: key, screen: screen, pill: false, locked: locked))
            }
            if !card.carousel.isEmpty { add(TileStrip(card.carousel.map { slideTile($0, locked: locked) }, width: 160)) }
            if card.isUnderstood, !card.buttons.isEmpty, !bare {
                // With state the first button is primary, the rest tonal. Without state: replies are outlined
                // capsules, form buttons are all primary. A link is primary only when it is first in a card with
                // state.
                let choice = card.fields.isEmpty
                let buttons = card.buttons.enumerated().map { index, button in
                    self.button(
                        button, filled: tracked ? index == 0 : button.url == nil && !choice, pill: choice,
                        outline: !tracked && choice && button.url == nil, locked: locked)
                }
                // Replies wrap across lines, like `flex-wrap`. Form buttons go in a row, and if they do not fit,
                // in a full-width column, for the thumb.
                let rows = Self.flow(buttons, within: inner)
                if choice || rows.arrangedSubviews.count == 1 {
                    add(rows)
                } else {
                    buttons.forEach { $0.removeFromSuperview() }
                    add(UI.stack(.vertical, spacing: 8, buttons))
                }
            }
            if card.isUnderstood, let expires = card.expiresAt {
                // Today shows time only, as in the web widget; a deadline on another day without a date would mislead.
                let formatter = DateFormatter()
                formatter.locale = strings.locale
                formatter.setLocalizedDateFormatFromTemplate(Calendar.current.isDateInToday(expires) ? "jmm" : "dMMMjmm")
                let until = formatter.string(from: expires)
                add(UI.label(strings("chat.card.validUntil", until), .caption1, color: DS.mutedInk), gap: 8)
            }
        }
        if let note = form.note { add(UI.error(note), gap: 8) }
        // The card is at most 384 wide, like `max-w-sm`: on a tablet it does not stretch across the feed.
        let box = bare ? column : UI.card(column)
        box.translatesAutoresizingMaskIntoConstraints = false
        addSubview(box)
        let trailing = box.trailingAnchor.constraint(equalTo: trailingAnchor)
        trailing.priority = .defaultHigh
        NSLayoutConstraint.activate([
            box.topAnchor.constraint(equalTo: topAnchor), box.bottomAnchor.constraint(equalTo: bottomAnchor),
            box.leadingAnchor.constraint(equalTo: leadingAnchor), trailing,
            box.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
        ])
        if !bare { box.widthAnchor.constraint(lessThanOrEqualToConstant: 384).isActive = true }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Title and badge: on one line at the edges while they fit; a long title sends the badge below it.
    private static func header(_ title: UILabel, _ badge: UIView?, within width: CGFloat) -> UIView {
        guard let badge else { return title }
        let fits = [title, badge].map { $0.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).width }.reduce(8, +) <= width
        return fits
            ? UI.stack(.horizontal, spacing: 8, alignment: .center, [title, badge])
            : UI.stack(.vertical, spacing: 4, alignment: .leading, [title, badge])
    }

    /// Views in a row at their own width, wrapping to the next when the row runs out.
    private static func flow(_ views: [UIView], within width: CGFloat, gap: CGFloat = 8) -> UIStackView {
        var rows: [[UIView]] = []
        var used: CGFloat = 0
        for view in views {
            // Single-line width: the "compressed" size of a word-wrapping button is already wrapped, a row can't be
            // built from it.
            let need = min(width, max(view.intrinsicContentSize.width, view.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).width))
            let whole = view.widthAnchor.constraint(greaterThanOrEqualToConstant: need)
            whole.priority = .init(999)
            whole.isActive = true
            if rows.isEmpty || used + gap + need > width { (rows, used) = (rows + [[view]], need) } else { (rows[rows.count - 1], used) = (rows[rows.count - 1] + [view], used + gap + need) }
        }
        return UI.stack(.vertical, spacing: 8, rows.map { UI.aligned(UI.stack(.horizontal, spacing: gap, alignment: .center, $0), trailing: false) })
    }

    private func button(_ button: ActionCard.Button, filled: Bool, pill: Bool = false, outline: Bool = false, locked: Bool) -> UIButton {
        let view = UI.button(button.label, filled: filled, theme: screen.theme, pill: pill, outline: outline) { [unowned screen, card, messageID] in
            // A link button sends nothing: the link goes to the app's handler.
            if let url = button.url { screen.open(url) } else { screen.submitCard(card, messageID: messageID, actionID: button.actionID) }
        }
        if button.url != nil {
            view.accessibilityTraits.insert(.link)
        } else if locked {
            // Dimmed like the web widget's `disabled:opacity-50`: color stays, the gray disabled system look does not
            // fit here.
            (view.isUserInteractionEnabled, view.alpha) = (false, 0.5)
            view.accessibilityTraits.insert(.notEnabled)
        }
        return view
    }

    /// Dot color as in web widget states: yellow waiting, brand color working, green done, red failure.
    private func stateBadge(_ state: String) -> UIView {
        let (key, color): (String, UIColor) = switch state {
        case "WAITING_CUSTOMER": ("chat.card.state.waitingCustomer", DS.warning)
        case "WAITING_TEAMMATE": ("chat.card.state.waitingTeammate", DS.warning)
        case "IN_PROGRESS": ("chat.card.state.inProgress", screen.theme.accent)
        case "COMPLETED": ("chat.card.state.completed", DS.online)
        case "DECLINED": ("chat.card.state.declined", DS.mutedInk)
        case "EXPIRED": ("chat.card.state.expired", DS.mutedInk)
        default: ("chat.card.state.failed", DS.destructive)
        }
        // The state is named in words: the dot color is only a hint.
        return UI.pill(strings(key), dot: color, pulse: state == "IN_PROGRESS")
    }

    /// Empty view that takes the tile's extra height: buttons of neighboring tiles line up.
    private static func spring() -> UIView {
        let view = UIView()
        view.setContentHuggingPriority(.init(1), for: .vertical)
        return view
    }

    /// Carousel slide inside a card: frame without shadow, 16:9 image cropped to fill.
    private func slideTile(_ slide: ActionCard.Slide, locked: Bool) -> UIView {
        let column = UI.stack(.vertical, spacing: 2, [])
        if let url = slide.imageURL {
            let image = RemoteImageView(url)
            image.layer.cornerRadius = DS.Radius.control
            image.heightAnchor.constraint(equalTo: image.widthAnchor, multiplier: 9.0 / 16).isActive = true
            image.isAccessibilityElement = false
            column.addArrangedSubview(image)
            column.setCustomSpacing(6, after: image)
        }
        if let title = slide.title { column.addArrangedSubview(UI.label(title, .subheadline, lines: 3, weight: .medium)) }
        if let body = slide.body { column.addArrangedSubview(UI.label(body, .caption1, color: DS.mutedInk, lines: 3)) }
        column.addArrangedSubview(Self.spring())
        if !slide.buttons.isEmpty {
            let buttons = slide.buttons.map { self.button($0, filled: $0.url == nil, locked: locked) }
            column.setCustomSpacing(8, after: column.arrangedSubviews.last!)
            column.addArrangedSubview(UI.stack(.vertical, spacing: 6, buttons))
        }
        return Surface(nil, radius: DS.Radius.control).wrap(column, NSDirectionalEdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
    }

    static func name(of product: ActionCard.Product) -> UILabel {
        let title = UI.label(product.label, .subheadline, lines: 3, weight: .medium)
        // The real address stands at the end: a long title loses its middle and not the address.
        if product.label != product.title { title.lineBreakMode = .byTruncatingMiddle }
        return title
    }

    /// Product tile: 4:3 image shown whole on white, name, variant, price, button at the bottom.
    private func productTile(_ product: ActionCard.Product) -> UIView {
        let soldOut = product.available == false
        // Whole, uncropped: a store image shows the product, and the cropped part of a tall picture is the product.
        let image = RemoteImageView(product.imageURL)
        (image.contentMode, image.backgroundColor, image.alpha) = (.scaleAspectFit, .clear, soldOut ? 0.5 : 1)
        // Products are shot on white: in dark theme the photo would be a white square between dark margins.
        image.field = .white
        image.isAccessibilityElement = false
        let face = UIView()
        face.clipsToBounds = true
        (face.layer.cornerRadius, face.layer.cornerCurve) = (DS.Radius.card, .continuous)
        face.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        image.translatesAutoresizingMaskIntoConstraints = false
        face.addSubview(image)
        NSLayoutConstraint.activate([
            image.topAnchor.constraint(equalTo: face.topAnchor), image.bottomAnchor.constraint(equalTo: face.bottomAnchor),
            image.leadingAnchor.constraint(equalTo: face.leadingAnchor), image.trailingAnchor.constraint(equalTo: face.trailingAnchor),
            face.heightAnchor.constraint(equalTo: face.widthAnchor, multiplier: 0.75),
        ])
        if soldOut {
            let mark = UI.pill(strings("chat.products.soldOut"))
            mark.translatesAutoresizingMaskIntoConstraints = false
            face.addSubview(mark)
            NSLayoutConstraint.activate([mark.topAnchor.constraint(equalTo: face.topAnchor, constant: 6), mark.leadingAnchor.constraint(equalTo: face.leadingAnchor, constant: 6)])
        }
        let name = product.label
        let title = Self.name(of: product)
        var parts: [UIView] = [title]
        if let variant = product.variantTitle { parts.append(UI.label(variant, .caption1, color: DS.mutedInk, lines: 1)) }
        if let price = product.price { parts.append(UI.label(Self.money(price, product.currency, locale: strings.locale), .subheadline, lines: 1, weight: .medium)) }
        parts.append(Self.spring())
        let text = UI.stack(.vertical, spacing: 2, parts)
        text.isLayoutMarginsRelativeArrangement = true
        text.layoutMargins = UIEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        let tile = Surface(DS.card, shadow: true).wrap(UI.stack(.vertical, spacing: 0, [face, text]), .zero)
        // "Add to cart" goes through the app's handler (native client spec, section 14). Without it a product has
        // "Open", including a sold out one.
        let state = screen.forms[ProductButton.key(messageID: messageID, productRef: product.productRef, variantID: product.variantID)]
        let button = ProductButton(
            hasHandler: TruSend.onAddToCart != nil, variantID: product.variantID, available: product.available, hasURL: product.url != nil,
            isBusy: state?.isBusy == true, isAdded: state?.isDone == true)
        var action: UIView?
        switch button {
        case .add, .busy:
            let add = UI.button(strings("chat.products.addToCart"), filled: true, theme: screen.theme) { [unowned self] in
                screen.addToCart(product, card: card, messageID: messageID)
            }
            if var look = add.configuration {
                look.image = UIImage(systemName: "cart", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold))
                (look.imagePadding, look.contentInsets.leading, look.contentInsets.trailing) = (6, 8, 8)
                // Busy: an indicator instead of the icon, taps do not go through.
                look.showsActivityIndicator = button == .busy
                add.configuration = look
            }
            add.isUserInteractionEnabled = button == .add
            add.accessibilityLabel = "\(strings("chat.products.addToCart")): \(name)"
            action = add
        case .inCart:
            let mark = UI.icon("checkmark", color: .systemGreen)
            let label = UI.label(strings("chat.products.inCart"), .caption1, color: DS.mutedInk, weight: .medium)
            let row = UI.stack(.horizontal, spacing: 6, alignment: .center, [mark, label])
            let box = UIView()
            row.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(row)
            // Button height, so the line stays in its place; large text stretches it.
            let height = box.heightAnchor.constraint(equalToConstant: 36)
            height.priority = .defaultHigh
            NSLayoutConstraint.activate([
                height, row.centerXAnchor.constraint(equalTo: box.centerXAnchor),
                row.centerYAnchor.constraint(equalTo: box.centerYAnchor), row.leadingAnchor.constraint(greaterThanOrEqualTo: box.leadingAnchor),
                row.topAnchor.constraint(greaterThanOrEqualTo: box.topAnchor),
            ])
            (box.isAccessibilityElement, box.accessibilityLabel) = (true, "\(strings("chat.products.inCart")): \(name)")
            action = box
        case .open:
            guard let url = product.url else { break }
            let open = UI.button(strings("chat.products.open"), filled: false, theme: screen.theme, icon: "arrow.up.right") { [unowned screen] in screen.open(url) }
            open.accessibilityLabel = "\(strings("chat.products.open")): \(name)"
            action = open
        case .none:
            break
        }
        if let action {
            text.setCustomSpacing(6, after: parts[parts.count - 1])
            text.addArrangedSubview(action)
            // App refusal: its text under the button, without a background; the button is available again.
            if let note = state?.note {
                text.setCustomSpacing(6, after: action)
                text.addArrangedSubview(UI.label(note, .caption1, color: DS.destructive))
            }
        }
        guard let url = product.url else { return tile }
        // Image and name lead to the product page, as in any store.
        let link = UIButton(primaryAction: UIAction { [unowned screen] _ in screen.open(url) })
        link.isAccessibilityElement = false
        link.translatesAutoresizingMaskIntoConstraints = false
        tile.addSubview(link)
        NSLayoutConstraint.activate([
            link.topAnchor.constraint(equalTo: tile.topAnchor), link.bottomAnchor.constraint(equalTo: title.bottomAnchor),
            link.leadingAnchor.constraint(equalTo: tile.leadingAnchor), link.trailingAnchor.constraint(equalTo: tile.trailingAnchor),
        ])
        return tile
    }

    private func orderView(_ order: ActionCard.Order, within width: CGFloat) -> UIView {
        // Title with delivery badge, below it payment and total in gray, like the web widget's order card.
        let title = UI.label(strings("chat.order.title", order.number), .subheadline, weight: .medium)
        let column = UI.stack(.vertical, spacing: 8, [Self.header(title, deliveryBadge(order), within: width)])
        let facts = [Self.payment[Self.normal(order.financialStatus)].map { strings($0) }, order.totalPrice.map { Self.money($0, order.currency, locale: strings.locale) }].compactMap { $0 }
        if !facts.isEmpty {
            column.setCustomSpacing(2, after: column.arrangedSubviews[0])
            column.addArrangedSubview(UI.label(facts.joined(separator: " · "), .subheadline, color: DS.mutedInk))
        }
        for item in order.items.prefix(3) {
            // Product shown whole on a white 40×40 box; name on one line, quantity at the edge.
            let image = RemoteImageView(item.imageURL)
            (image.contentMode, image.layer.cornerRadius) = (.scaleAspectFit, DS.Radius.mark)
            image.field = .white
            image.isAccessibilityElement = false
            NSLayoutConstraint.activate([image.widthAnchor.constraint(equalToConstant: 40), image.heightAnchor.constraint(equalToConstant: 40)])
            let labels = UI.stack(.vertical, spacing: 0, [UI.label(item.title, .subheadline, lines: 1)])
            if let variant = item.variantTitle { labels.addArrangedSubview(UI.label(variant, .caption1, color: DS.mutedInk, lines: 1)) }
            var row: [UIView] = [image, labels]
            if let quantity = item.quantity {
                let count = UI.label("× \(quantity)", .caption1, color: DS.mutedInk, lines: 1)
                count.setContentHuggingPriority(.required, for: .horizontal)
                count.setContentCompressionResistancePriority(.required, for: .horizontal)
                row.append(count)
            }
            column.addArrangedSubview(UI.stack(.horizontal, spacing: 8, alignment: .center, row))
        }
        if order.items.count > 3 { column.addArrangedSubview(UI.label(strings.count("chat.order.moreItems", order.items.count - 3), .caption1, color: DS.mutedInk)) }
        // One line about delivery: "Track" buttons and the arrival day next to them. With several parcels the button
        // is named after the carrier.
        let tracked = order.shipments.filter { $0.trackingURL != nil }
        var delivery: [UIView] = tracked.map { shipment in
            let name = tracked.count > 1 ? shipment.carrier ?? shipment.trackingNumber : nil
            let label = [strings("chat.order.track"), name].compactMap { $0 }.joined(separator: " · ")
            return UI.button(label, filled: false, theme: screen.theme, pill: true, icon: "arrow.up.right") { [unowned screen] in
                if let url = shipment.trackingURL { screen.open(url) }
            }
        }
        let arrives = order.cancelled ? nil : order.shipments.first { $0.estimatedDeliveryAt != nil && Self.normal($0.status) != "DELIVERED" }?.estimatedDeliveryAt
        if let arrives {
            let formatter = DateFormatter()
            formatter.locale = strings.locale
            formatter.setLocalizedDateFormatFromTemplate("dMMMM")
            delivery.append(UI.label(strings("chat.order.eta", formatter.string(from: arrives)), .caption1, color: DS.mutedInk))
        }
        if !delivery.isEmpty { column.addArrangedSubview(Self.flow(delivery, within: width, gap: 12)) }
        return column
    }

    /// One state for the whole order. The order's own state says how much has shipped; once everything has shipped,
    /// the parcel knows more ("on the way", "delivered") if all parcels say the same. Yellow waiting, brand color
    /// moving, green arrived.
    private func deliveryBadge(_ order: ActionCard.Order) -> UIView? {
        if order.cancelled { return UI.pill(strings("chat.order.cancelled"), dot: DS.mutedInk) }
        func known(_ status: String?) -> String? { Self.delivery[Self.normal(status)] == nil ? nil : Self.normal(status) }
        let whole = known(order.fulfillmentStatus)
        let parcels = Set(order.shipments.compactMap { known($0.status) })
        guard let status = (whole == nil || whole == "FULFILLED") && parcels.count == 1 ? parcels.first : whole, let key = Self.delivery[status] else { return nil }
        return UI.pill(strings(key), dot: status == "DELIVERED" ? DS.online : status == "UNFULFILLED" ? DS.warning : screen.theme.accent)
    }

    private static func normal(_ status: String?) -> String { (status ?? "").uppercased().replacingOccurrences(of: "-", with: "_") }
    private static let payment = [
        "PAID": "chat.order.payment.paid", "PENDING": "chat.order.payment.pending", "REFUNDED": "chat.order.payment.refunded",
        "PARTIALLY_REFUNDED": "chat.order.payment.partiallyRefunded",
    ]
    private static let delivery = [
        "DELIVERED": "chat.order.delivery.delivered", "FULFILLED": "chat.order.delivery.fulfilled",
        "IN_TRANSIT": "chat.order.delivery.inTransit", "OUT_FOR_DELIVERY": "chat.order.delivery.outForDelivery",
        "PARTIALLY_FULFILLED": "chat.order.delivery.partiallyFulfilled", "PARTIAL": "chat.order.delivery.partiallyFulfilled",
        "UNFULFILLED": "chat.order.delivery.unfulfilled",
    ]

    /// The price comes as a string with a dot; shown by the rules of the interface language.
    static func money(_ amount: String, _ currency: String?, locale: Locale) -> String {
        guard let currency, let value = Decimal(string: amount, locale: Locale(identifier: "en_US_POSIX")) else {
            return [amount, currency].compactMap { $0 }.joined(separator: " ")
        }
        let formatter = NumberFormatter()
        (formatter.numberStyle, formatter.currencyCode, formatter.locale) = (.currency, currency, locale)
        return formatter.string(from: value as NSDecimalNumber) ?? "\(amount) \(currency)"
    }
}
#endif
