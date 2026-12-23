#if canImport(UIKit)
import UIKit

/// Feed cell: the content is rebuilt on every configuration.
/// ponytail: no reuse of nested views; a dozen rows are on screen, building is cheap.
/// If a long feed with cards starts stuttering, add separate cells per row type.
final class RowCell: UICollectionViewCell {
    private(set) var hosted: UIView?

    /// - Parameter crossfade: an on-screen row changed content (checkmarks, reaction, card state): the new one fades
    ///   in over the old instead of replacing it abruptly. A fresh cell from the queue is built without a transition.
    func host(_ view: UIView, insets: UIEdgeInsets = UIEdgeInsets(top: 2, left: 12, bottom: 2, right: 12), crossfade: Bool = true) {
        if crossfade, hosted != nil, window != nil {
            UIView.transition(with: contentView, duration: Motion.quick, options: [.transitionCrossDissolve, .allowUserInteraction], animations: nil)
        }
        hosted?.removeFromSuperview()
        hosted = view
        view.transform = CGAffineTransform(translationX: shift, y: 0)
        view.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(view)
        let bottom = view.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -insets.bottom)
        // For a moment the cell gets the estimated height: without relaxing it Auto Layout logs a conflict.
        bottom.priority = .init(999)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: contentView.topAnchor, constant: insets.top), bottom,
            view.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: insets.left),
            view.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -insets.right),
        ])
    }

    /// Row height is the smallest one that fits the content. The system measurement is pulled toward the cell's
    /// previous height: otherwise a row that got shorter (file loaded, form collapsed) stays tall with empty space.
    override func preferredLayoutAttributesFitting(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        let fitted = super.preferredLayoutAttributesFitting(attributes)
        fitted.size.height = contentView.systemLayoutSizeFitting(
            CGSize(width: attributes.size.width, height: 0), withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height
        return fitted
    }

    /// Row offset under the finger when replying by swipe. Content is rebuilt on every cell configuration, so the
    /// cell keeps the offset and carries it over to the new view.
    var shift: CGFloat = 0 {
        didSet { hosted?.transform = CGAffineTransform(translationX: shift, y: 0) }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        shift = 0
        hosted?.removeFromSuperview()
        hosted = nil
        contentView.layer.removeAllAnimations()
        (contentView.alpha, contentView.transform, transform) = (1, .identity, .identity)
        layer.mask = nil
    }

    func arrive(_ arrival: Arrival) {
        contentView.alpha = arrival == .settle ? 0.6 : 0
        if arrival == .rise, !UIAccessibility.isReduceMotionEnabled { contentView.transform = CGAffineTransform(translationX: 0, y: 14) }
        // The cell is shown inside a feed update where animations are off: the motion starts on the next tick.
        DispatchQueue.main.async { [contentView] in
            UIView.animate(withDuration: Motion.settle, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0, options: [.allowUserInteraction]) {
                (contentView.alpha, contentView.transform) = (1, .identity)
            }
        }
    }

    /// Highlight of the message jumped to from a quote or a pinned message.
    func flash() {
        let wash = UIView(frame: contentView.bounds)
        wash.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        wash.backgroundColor = DS.ink.withAlphaComponent(0.08)
        wash.isUserInteractionEnabled = false
        contentView.insertSubview(wash, at: 0)
        UIView.animate(withDuration: 1.2, delay: 0.3, options: []) { wash.alpha = 0 } completion: { _ in wash.removeFromSuperview() }
    }
}

/// On-screen motion durations: one scale for all transitions.
enum Motion {
    /// In-place state change: checkmarks, send button, header subtitle.
    static let quick = 0.18
    /// Appearance and removal: a new row, reply strip, "down" button.
    static let settle = 0.32

    /// Layout transition: no motion if the person asked to remove it, and no animation while the view is off screen.
    @MainActor
    static func animate(_ view: UIView, _ duration: TimeInterval = settle, _ changes: @escaping () -> Void) {
        guard view.window != nil, !UIAccessibility.isReduceMotionEnabled else { return changes() }
        UIView.animate(withDuration: duration, delay: 0, usingSpringWithDamping: 0.9, initialSpringVelocity: 0, options: [.allowUserInteraction, .beginFromCurrentState], animations: changes)
    }
}

/// Three "typing" dots: they rise and darken in turn, as in system messengers.
final class TypingDots: UIView {
    private let dots = (0..<3).map { _ in UIView() }

    init(color: UIColor = DS.mutedInk) {
        super.init(frame: .zero)
        isAccessibilityElement = false
        for dot in dots {
            dot.backgroundColor = color
            dot.layer.cornerRadius = 3
            NSLayoutConstraint.activate([dot.widthAnchor.constraint(equalToConstant: 6), dot.heightAnchor.constraint(equalToConstant: 6)])
        }
        let row = UI.stack(.horizontal, spacing: 4, alignment: .center, dots)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: 4), row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // A layer animation lives while the view is in a window: a feed cell comes and goes.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        let still = UIAccessibility.isReduceMotionEnabled
        for (index, dot) in dots.enumerated() {
            let wave = CAAnimationGroup()
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            (fade.values, fade.keyTimes) = ([0.35, 1, 0.35, 0.35], [0, 0.25, 0.5, 1])
            let hop = CAKeyframeAnimation(keyPath: "transform.translation.y")
            (hop.values, hop.keyTimes) = ([0, -3, 0, 0], [0, 0.25, 0.5, 1])
            wave.animations = still ? [fade] : [fade, hop]
            (wave.duration, wave.repeatCount, wave.isRemovedOnCompletion) = (1.2, .infinity, false)
            wave.beginTime = CACurrentMediaTime() + Double(index) * 0.16
            wave.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            dot.layer.opacity = 0.35
            dot.layer.add(wave, forKey: "wave")
        }
    }
}

/// Message bubble. Corners on the side of a group neighbor are smaller: consecutive messages read as one stack,
/// as in system messengers. Only an unsent one is outlined.
final class Bubble: UIView {
    private let fill: UIColor
    private let stroke: UIColor?
    private let joined: (top: Bool, bottom: Bool)
    private let trailing: Bool
    private let shape = CAShapeLayer()

    /// - Parameters:
    ///   - trailing: the bubble is at the end of the row (the visitor's own message): neighbors adjoin on this side.
    ///   - joined: a message of the same group is above and below.
    init(_ fill: UIColor, stroke: UIColor? = nil, trailing: Bool, joined: (top: Bool, bottom: Bool)) {
        (self.fill, self.stroke, self.trailing, self.joined) = (fill, stroke, trailing, joined)
        super.init(frame: .zero)
        layer.insertSublayer(shape, at: 0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Bubble outline: the menu lifts the message by it too.
    var outline: UIBezierPath {
        let (big, small) = (DS.Radius.bubble, DS.Radius.joint)
        // The "neighbor side" is the end of the row for own messages and the start for incoming; in right-to-left
        // writing the sides swap.
        let onRight = trailing != (effectiveUserInterfaceLayoutDirection == .rightToLeft)
        let (top, bottom) = (joined.top ? small : big, joined.bottom ? small : big)
        let radii = onRight ? (big, top, bottom, big) : (top, big, big, bottom)  // ↖ ↗ ↘ ↙
        let (w, h) = (bounds.width, bounds.height)
        let limit = min(w, h) / 2
        let (tl, tr, br, bl) = (min(radii.0, limit), min(radii.1, limit), min(radii.2, limit), min(radii.3, limit))
        let path = UIBezierPath()
        path.move(to: CGPoint(x: tl, y: 0))
        path.addLine(to: CGPoint(x: w - tr, y: 0))
        path.addArc(withCenter: CGPoint(x: w - tr, y: tr), radius: tr, startAngle: -.pi / 2, endAngle: 0, clockwise: true)
        path.addLine(to: CGPoint(x: w, y: h - br))
        path.addArc(withCenter: CGPoint(x: w - br, y: h - br), radius: br, startAngle: 0, endAngle: .pi / 2, clockwise: true)
        path.addLine(to: CGPoint(x: bl, y: h))
        path.addArc(withCenter: CGPoint(x: bl, y: h - bl), radius: bl, startAngle: .pi / 2, endAngle: .pi, clockwise: true)
        path.addLine(to: CGPoint(x: 0, y: tl))
        path.addArc(withCenter: CGPoint(x: tl, y: tl), radius: tl, startAngle: .pi, endAngle: -.pi / 2, clockwise: true)
        path.close()
        return path
    }

    var fillColor: UIColor { fill }

    override func layoutSubviews() {
        super.layoutSubviews()
        let path = outline
        shape.frame = bounds
        shape.path = path.cgPath
        // `CGColor` does not follow the theme: colors are recomputed for the screen's theme.
        shape.fillColor = fill.resolvedColor(with: traitCollection).cgColor
        shape.strokeColor = stroke?.resolvedColor(with: traitCollection).cgColor
        // The line runs along the outline and the mask cuts off its outer half: one point stays visible.
        shape.lineWidth = stroke == nil ? 0 : 2
        // An image without a caption fills the whole bubble and is clipped to its outline.
        let mask = CAShapeLayer()
        mask.path = path.cgPath
        layer.mask = mask
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        setNeedsLayout()
    }

    @discardableResult
    func wrap(_ content: UIView, _ insets: NSDirectionalEdgeInsets) -> Self {
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor, constant: insets.top),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -insets.bottom),
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: insets.leading),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -insets.trailing),
        ])
        return self
    }
}

/// A surface with a border and `shadow-xs`. `CGColor` does not follow the theme, so the border color is
/// recomputed for the screen's theme: the Portal may turn on dark while the app is light.
final class Surface: UIView {
    var border: UIColor? { didSet { setNeedsLayout() } }
    /// Pill: radius by height, otherwise with large type it turns into a rectangle.
    var capsule = false

    init(_ background: UIColor?, border: UIColor? = DS.border, radius: CGFloat = DS.Radius.card, shadow: Bool = false) {
        self.border = border
        super.init(frame: .zero)
        backgroundColor = background
        layer.cornerRadius = radius
        layer.cornerCurve = .continuous
        layer.borderWidth = border == nil ? 0 : 1
        // One soft shadow per object, as on the widget card: 0 1px 2px, 5% black.
        if shadow { (layer.shadowOpacity, layer.shadowRadius, layer.shadowOffset) = (0.05, 1, CGSize(width: 0, height: 1)) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.borderColor = border?.resolvedColor(with: traitCollection).cgColor
        if capsule { layer.cornerRadius = bounds.height / 2 }
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        setNeedsLayout()
    }

    /// A view inside a surface with padding.
    @discardableResult
    func wrap(_ content: UIView, _ insets: NSDirectionalEdgeInsets) -> Self {
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor, constant: insets.top),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -insets.bottom),
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: insets.leading),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -insets.trailing),
        ])
        return self
    }
}

/// The button is as tall as the widget button (36), but the finger gets the usual 44.
final class PulseDot: UIView {
    var pulses = false

    // A layer animation lives while the view is in a window: a feed cell comes and goes, and it must be started here.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard pulses, window != nil, !UIAccessibility.isReduceMotionEnabled else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        (fade.fromValue, fade.toValue, fade.duration, fade.autoreverses, fade.repeatCount) = (1, 0.35, 1, true, .infinity)
        layer.add(fade, forKey: "pulse")
    }
}

final class TouchButton: UIButton {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: min(0, (bounds.width - 44) / 2), dy: min(0, (bounds.height - 44) / 2)).contains(point)
    }
}

@MainActor
enum UI {
    static func label(
        _ text: String?, _ style: UIFont.TextStyle = .body, color: UIColor = DS.ink, lines: Int = 0,
        weight: UIFont.Weight? = nil, alignment: NSTextAlignment = .natural
    ) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = font(style, weight ?? (style == .headline ? .semibold : .regular))
        label.adjustsFontForContentSizeCategory = true
        label.textColor = color
        label.numberOfLines = lines
        label.textAlignment = alignment
        return label
    }

    /// Font size follows the widget scale (`--text-xs` 12, `--text-sm` 14, `--text-base` 16), not the system one: text
    /// in the app is the same size as on the site. The style picks the step; UIFontMetrics grows it with the person's
    /// font setting.
    static func font(_ style: UIFont.TextStyle, _ weight: UIFont.Weight = .regular) -> UIFont {
        let size: CGFloat = switch style {
        case .title2: 20
        case .headline, .callout: 16
        case .footnote, .caption1: 12
        case .caption2: 10
        default: 14
        }
        return UIFontMetrics(forTextStyle: style).scaledFont(for: .systemFont(ofSize: size, weight: weight))
    }

    /// An icon the size of the widget icon (`size-3.5`, `size-4`), grows with the text.
    /// An empty-state block: icon, title, explanation and buttons, for "nothing here" and "failed to load".
    static func notice(symbol: String, title: String, text: String? = nil, buttons: [UIView] = []) -> UIView {
        var parts: [UIView] = [UI.icon(symbol, 24), UI.label(title, .subheadline, weight: .medium, alignment: .center)]
        if let text { parts.append(UI.label(text, .subheadline, color: DS.mutedInk, alignment: .center)) }
        if !buttons.isEmpty { parts.append(UI.stack(.horizontal, spacing: 8, buttons)) }
        let stack = UI.stack(.vertical, spacing: 8, alignment: .center, parts)
        stack.setCustomSpacing(12, after: parts[parts.count - (buttons.isEmpty ? 1 : 2)])
        stack.isLayoutMarginsRelativeArrangement = true
        stack.layoutMargins = UIEdgeInsets(top: 32, left: 8, bottom: 16, right: 8)
        return stack
    }

    static func icon(_ name: String, _ size: CGFloat = 14, color: UIColor = DS.mutedInk, weight: UIImage.SymbolWeight = .regular) -> UIImageView {
        let scaled = UIFontMetrics(forTextStyle: .footnote).scaledValue(for: size * 0.86)
        let view = UIImageView(image: UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: scaled, weight: weight)))
        view.tintColor = color
        view.contentMode = .center
        view.isAccessibilityElement = false
        view.setContentHuggingPriority(.required, for: .horizontal)
        view.setContentCompressionResistancePriority(.required, for: .horizontal)
        return view
    }

    static func stack(_ axis: NSLayoutConstraint.Axis, spacing: CGFloat = 8, alignment: UIStackView.Alignment = .fill, _ views: [UIView]) -> UIStackView {
        let stack = UIStackView(arrangedSubviews: views)
        stack.axis = axis
        stack.spacing = spacing
        stack.alignment = alignment
        return stack
    }

    /// The widget button of size `sm`: 36 high, text 14 medium, field corner radius. `pill` is a reply button
    /// on a card. The primary one is the brand color, the rest `secondary`; `outline` is bordered, for a grey card.
    /// `icon` is an icon after the text: an arrow on a button that leads out of the chat.
    static func button(
        _ title: String, filled: Bool, theme: ChatTheme, pill: Bool = false, outline: Bool = false, icon: String? = nil, action: @escaping () -> Void
    ) -> UIButton {
        var configuration = UIButton.Configuration.filled()
        if let icon {
            configuration.image = UIImage(systemName: icon, withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold))
            (configuration.imagePlacement, configuration.imagePadding) = (.trailing, 6)
        }
        configuration.attributedTitle = AttributedString(title, attributes: AttributeContainer([.font: font(.subheadline, .medium)]))
        configuration.titleLineBreakMode = .byWordWrapping
        configuration.baseBackgroundColor = filled ? theme.accent : outline ? DS.canvas : DS.muted
        configuration.baseForegroundColor = filled ? theme.onAccent : DS.ink
        if outline { (configuration.background.strokeColor, configuration.background.strokeWidth) = (DS.input, 1) }
        configuration.cornerStyle = pill ? .capsule : .fixed
        configuration.background.cornerRadius = DS.Radius.control
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: pill ? 16 : 12, bottom: 8, trailing: pill ? 16 : 12)
        let button = TouchButton(configuration: configuration, primaryAction: UIAction { _ in action() })
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 36).isActive = true
        return button
    }

    /// A link in a line of text: policy, "Show original", "Retry".
    static func link(_ title: String, color: UIColor, style: UIFont.TextStyle = .footnote, underlined: Bool = false, action: @escaping () -> Void) -> UIButton {
        var configuration = UIButton.Configuration.plain()
        var attributes: [NSAttributedString.Key: Any] = [.font: font(style, .medium)]
        // Black brand: without an underline a link does not differ from text.
        if underlined { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        configuration.attributedTitle = AttributedString(title, attributes: AttributeContainer(attributes))
        configuration.baseForegroundColor = color
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0)
        let button = TouchButton(configuration: configuration, primaryAction: UIAction { _ in action() })
        button.contentHorizontalAlignment = .leading
        return button
    }

    /// A feed card, like the widget's `Card`: white, outer border, one soft shadow, padding 12.
    static func card(_ content: UIView, padding: CGFloat = 12) -> UIView {
        Surface(DS.card, shadow: true).wrap(content, NSDirectionalEdgeInsets(top: padding, leading: padding, bottom: padding, trailing: padding))
    }

    /// A card with a question, like the widget's `FormCard`: grey, with an icon on the left. `done` shows a round
    /// "done" mark instead of the icon.
    /// Without fields it is no wider than 85% of the row and fits the text. With fields it takes the whole row, the
    /// icon sits in the title line, and fields start at the card edge: on a phone a field under the icon inset came
    /// out a third narrower than both the finger and the text.
    /// The question card's cross: VoiceOver caption and action.
    struct Close {
        let label: String
        let action: () -> Void
    }

    static func formCard(icon: String?, done: Bool = false, wide: Bool = false, close: Close? = nil, _ parts: [UIView]) -> UIView {
        var mark: UIView?
        if done {
            let check = UI.icon("checkmark", 11, color: DS.canvas, weight: .bold)
            check.backgroundColor = DS.ink
            check.layer.cornerRadius = 10
            NSLayoutConstraint.activate([check.widthAnchor.constraint(equalToConstant: 20), check.heightAnchor.constraint(equalToConstant: 20)])
            mark = check
        } else if let icon {
            mark = UI.icon(icon, 16)
        }
        let hasFields = parts.contains { $0 is FormFieldsView }
        // The cross sits in the title line at the card's end: an 11 pt glyph, the finger gets 44 pt (`TouchButton`).
        var cross: [UIView] = []
        if let close {
            var plain = UIButton.Configuration.plain()
            plain.image = UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .medium))
            (plain.baseForegroundColor, plain.contentInsets) = (DS.mutedInk, NSDirectionalEdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4))
            let button = TouchButton(configuration: plain, primaryAction: UIAction { _ in close.action() })
            button.accessibilityLabel = close.label
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            cross = [button]
        }
        let content: UIView
        if hasFields, let mark, let title = parts.first {
            content = stack(.vertical, spacing: 10, [stack(.horizontal, spacing: 8, alignment: .top, [mark, title] + cross)] + parts.dropFirst())
        } else {
            content = stack(.horizontal, spacing: 10, alignment: .top, (mark.map { [$0] } ?? []) + [stack(.vertical, spacing: 8, parts)] + cross)
        }
        let card = Surface(DS.muted, shadow: true).wrap(content, NSDirectionalEdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))
        // `wide` is a card without fields but with a row of finger-sized buttons: rating.
        let line = aligned(card, trailing: false, maxWidth: hasFields || wide ? 1 : 0.85)
        if hasFields || wide { card.widthAnchor.constraint(equalTo: line.widthAnchor).isActive = true }
        return line
    }

    /// A state label, like the widget pill: a grey capsule, a dot and a word.
    /// State dot. `pulse` means "work in progress": the dot breathes unless the person asked to remove motion.
    static func dot(_ color: UIColor, pulse: Bool = false) -> UIView {
        let view = PulseDot()
        view.pulses = pulse
        view.backgroundColor = color
        view.layer.cornerRadius = 3
        NSLayoutConstraint.activate([view.widthAnchor.constraint(equalToConstant: 6), view.heightAnchor.constraint(equalToConstant: 6)])
        return view
    }

    static func pill(_ text: String, dot: UIColor? = nil, pulse: Bool = false) -> UIView {
        let label = label(text, .caption1, color: DS.mutedInk, lines: 1, weight: .medium)
        // The pill is as wide as the word: next to a title, the title stretches, not the pill.
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        let parts = (dot.map { [self.dot($0, pulse: pulse)] } ?? []) + [label]
        let pill = Surface(DS.muted, border: nil, radius: 10).wrap(stack(.horizontal, spacing: 6, alignment: .center, parts), NSDirectionalEdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8))
        pill.heightAnchor.constraint(greaterThanOrEqualToConstant: 20).isActive = true
        pill.capsule = true
        return pill
    }

    /// A round send button: in the input field and in the last field of a form. `busy` shows a spinner instead of
    /// the arrow.
    static func sendButton(_ label: String, size: CGFloat, theme: ChatTheme, busy: Bool = false, action: @escaping () -> Void) -> UIButton {
        let button = TouchButton(type: .system)
        button.backgroundColor = theme.accent
        button.tintColor = theme.onAccent
        button.layer.cornerRadius = size / 2
        button.accessibilityLabel = label
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        NSLayoutConstraint.activate([button.widthAnchor.constraint(equalToConstant: size), button.heightAnchor.constraint(equalToConstant: size)])
        if busy {
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.color = theme.onAccent
            spinner.transform = CGAffineTransform(scaleX: 0.7, y: 0.7)
            spinner.startAnimating()
            spinner.translatesAutoresizingMaskIntoConstraints = false
            button.addSubview(spinner)
            NSLayoutConstraint.activate([spinner.centerXAnchor.constraint(equalTo: button.centerXAnchor), spinner.centerYAnchor.constraint(equalTo: button.centerYAnchor)])
            (button.isEnabled, button.alpha) = (false, 0.5)
        } else {
            button.setImage(UIImage(systemName: "arrow.up", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)), for: .normal)
        }
        return button
    }

    /// Buttons in a row while they fit, otherwise stacked at their own width: the widget's `flex-wrap gap-2`.
    /// ponytail: wrapping is decided once by screen width when the row is built, not by real wrapping layout;
    /// if cards with five buttons of different length appear, write a view that wraps by rows.
    static func wrap(_ views: [UIView], within width: CGFloat) -> UIView {
        let needed = views.map { $0.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).width }.reduce(0, +) + CGFloat(views.count - 1) * 8
        return needed <= width
            ? aligned(stack(.horizontal, spacing: 8, views), trailing: false)
            : stack(.vertical, spacing: 8, alignment: .leading, views)
    }

    /// An error under a field or form: a red line with an icon.
    static func error(_ text: String) -> UIView {
        let label = label(text, .caption1, color: DS.destructive)
        label.accessibilityTraits = .staticText
        return stack(.horizontal, spacing: 6, alignment: .top, [icon("exclamationmark.circle", color: DS.destructive), label])
    }

    /// A line with rules on both sides: date, "New messages".
    static func divider(_ label: UILabel) -> UIView {
        func line() -> UIView {
            let view = UIView()
            view.backgroundColor = DS.border
            view.heightAnchor.constraint(equalToConstant: 1).isActive = true
            return view
        }
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        let (left, right) = (line(), line())
        let row = stack(.horizontal, spacing: 8, alignment: .center, [left, label, right])
        left.widthAnchor.constraint(equalTo: right.widthAnchor).isActive = true
        return row
    }

    /// A view pinned to the row edge and no wider than a share of its width (plus `extra` points for the avatar).
    static func aligned(_ view: UIView, trailing: Bool, maxWidth: CGFloat = 1, extra: CGFloat = 0) -> UIView {
        let row = UIView()
        view.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: row.topAnchor), view.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            trailing ? view.trailingAnchor.constraint(equalTo: row.trailingAnchor) : view.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            view.widthAnchor.constraint(lessThanOrEqualTo: row.widthAnchor, multiplier: maxWidth, constant: maxWidth < 1 ? extra : 0),
        ])
        return row
    }
}

/// Text with links. Only a link catches the touch: a long press off it goes to the message menu.
/// Selecting part of the text is turned on from that menu; while it lasts, the text catches all touches.
final class LinkTextView: UITextView, UITextViewDelegate {
    var onLink: ((URL) -> Void)?
    /// The text is on its own (article): scrolling and selection without the message menu.
    var selectsFreely = false
    private var isSelecting = false

    /// Selects all the text: then the person moves the handles and copies with the system menu.
    func beginSelection() {
        guard becomeFirstResponder() else { return }
        selectAll(nil)
        isSelecting = true
    }

    override func resignFirstResponder() -> Bool {
        isSelecting = false
        selectedRange = NSRange()
        return super.resignFirstResponder()
    }

    /// A tap on the text cleared the selection: the mode is over.
    func textViewDidChangeSelection(_ textView: UITextView) {
        if isSelecting, selectedRange.length == 0 { _ = resignFirstResponder() }
    }

    init(_ text: NSAttributedString, linkColor: UIColor) {
        super.init(frame: .zero, textContainer: nil)
        attributedText = text
        isEditable = false
        isScrollEnabled = false
        backgroundColor = .clear
        textContainerInset = .zero
        textContainer.lineFragmentPadding = 0
        adjustsFontForContentSizeCategory = true
        linkTextAttributes = [.foregroundColor: linkColor, .underlineStyle: NSUnderlineStyle.single.rawValue]
        // Selection and its handles are in the text color: on the dark bubble of an own message dark ones would be
        // invisible.
        tintColor = linkColor
        delegate = self
        setContentCompressionResistancePriority(.required, for: .vertical)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard super.point(inside: point, with: event), textStorage.length > 0 else { return false }
        if isSelecting || selectsFreely { return true }
        let index = layoutManager.characterIndex(for: point, in: textContainer, fractionOfDistanceBetweenInsertionPoints: nil)
        let glyph = layoutManager.glyphRange(forCharacterRange: NSRange(location: index, length: 1), actualCharacterRange: nil)
        guard layoutManager.boundingRect(forGlyphRange: glyph, in: textContainer).contains(point) else { return false }
        return textStorage.attribute(.link, at: index, effectiveRange: nil) != nil
    }

    func textView(_ textView: UITextView, shouldInteractWith URL: URL, in characterRange: NSRange, interaction: UITextItemInteraction) -> Bool {
        if interaction == .invokeDefaultAction { onLink?(URL) }
        return false
    }
}

/// The other party's avatar. The AI has no picture from the server: it is our mark on a grey circle, as in the
/// widget.
final class AvatarView: UIView {
    /// - Parameter bare: the mark without the grey circle, for the header.
    init(size: CGFloat, name: String, isAI: Bool, image url: URL?, bare: Bool = false) {
        // The frame is sized at once: the view lives both in a stack and simply nested, without a constraint conflict.
        super.init(frame: CGRect(x: 0, y: 0, width: size, height: size))
        backgroundColor = bare ? .clear : DS.muted
        layer.cornerRadius = size / 2
        clipsToBounds = true
        isAccessibilityElement = false
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: size), heightAnchor.constraint(equalToConstant: size)])
        let content: UIView
        if isAI, let logo = DS.logo {
            let mark = UIImageView(image: logo)
            mark.tintColor = DS.ink
            mark.contentMode = .scaleAspectFit
            content = mark
            // `p-1.5` on a 32 avatar: the mark fills the circle minus six points on each side.
            content.frame = bare ? bounds : bounds.insetBy(dx: size * 0.19, dy: size * 0.19)
        } else {
            let initial = UILabel()
            initial.text = isAI ? "TS" : name.first.map { String($0).uppercased() }
            initial.font = .systemFont(ofSize: size * 0.4, weight: .semibold)
            initial.textColor = DS.mutedInk
            initial.textAlignment = .center
            content = initial
            content.frame = bounds
        }
        addSubview(content)
        guard let url else { return }
        let picture = UIImageView(frame: bounds)
        picture.contentMode = .scaleAspectFill
        addSubview(picture)
        picture.image = ImageLoader.shared.cached(url)
        if picture.image == nil { Task { [weak picture] in await picture?.fadeIn(ImageLoader.shared.image(url)) } }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// An image by URL with a grey placeholder while loading.
final class RemoteImageView: UIImageView {
    /// Padding around the loaded image. Before loading and without it the placeholder stays: a white spot is not
    /// wanted in the dark theme.
    var field: UIColor? { didSet { showField() } }
    override var image: UIImage? { didSet { showField() } }

    private func showField() {
        if let field, image != nil { backgroundColor = field }
    }

    init(_ url: URL?) {
        super.init(frame: .zero)
        backgroundColor = DS.muted
        contentMode = .scaleAspectFill
        clipsToBounds = true
        guard let url else { return }
        image = ImageLoader.shared.cached(url)
        if image == nil { Task { [weak self] in await self?.fadeIn(ImageLoader.shared.image(url)) } }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
extension UIImageView {
    /// A network image fades in instead of flashing in place of the placeholder.
    func fadeIn(_ loaded: UIImage?) {
        guard let loaded else { return }
        UIView.transition(with: self, duration: Motion.quick, options: .transitionCrossDissolve) { self.image = loaded }
    }
}
#endif
