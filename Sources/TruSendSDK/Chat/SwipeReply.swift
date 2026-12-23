#if canImport(UIKit)
import UIKit

/// Swipe to reply: an incoming message is dragged from the row start toward its end; past the threshold there
/// is haptic feedback, on release the reply strip above the field. Thresholds are in `SwipeReplyRule`.
final class SwipeReply: NSObject, UIGestureRecognizerDelegate {
    private unowned let collection: UICollectionView
    private let message: (IndexPath) -> ChatMessage?
    private let reply: (ChatMessage) -> Void
    private let pan = UIPanGestureRecognizer()
    private let icon = UIImageView()
    private var target: (cell: RowCell, message: ChatMessage)?
    private var armed = false

    /// - Parameter message: the row's incoming message, or `nil` if the row cannot be replied to.
    init(collection: UICollectionView, message: @escaping (IndexPath) -> ChatMessage?, reply: @escaping (ChatMessage) -> Void) {
        self.collection = collection
        self.message = message
        self.reply = reply
        super.init()
        icon.image = UIImage(systemName: "arrowshape.turn.up.left.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .medium))?
            .imageFlippedForRightToLeftLayoutDirection()
        icon.contentMode = .center
        icon.tintColor = DS.mutedInk
        icon.backgroundColor = DS.muted
        icon.layer.cornerRadius = 16
        pan.addTarget(self, action: #selector(moved))
        pan.delegate = self
        collection.addGestureRecognizer(pan)
        // The feed waits for the gesture to fail: otherwise scrolling takes the touch before its direction is clear.
        collection.panGestureRecognizer.require(toFail: pan)
    }

    /// 1: the row goes left to right, −1: right to left.
    private var direction: CGFloat { collection.effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1 }

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        let point = pan.location(in: collection)
        guard let path = collection.indexPathForItem(at: point), let cell = collection.cellForItem(at: path) as? RowCell,
              let message = message(path) else { return false }
        // Motion is measured in the row, not the feed: in right-to-left writing the feed mirrors its coordinates,
        // the row does not.
        // Only along the row toward its end; the screen edge is left to the navigation "back" gesture.
        let velocity = pan.velocity(in: cell), x = pan.location(in: cell).x
        guard velocity.x * direction > 0, abs(velocity.x) > abs(velocity.y) * 1.5,
              (direction > 0 ? x : cell.bounds.width - x) > 32 else { return false }
        // The carousel and product tiles scroll themselves; text with a selection moves its handles.
        var view = collection.hitTest(point, with: nil)
        while let current = view, current !== collection {
            if current.isFirstResponder { return false }
            if let scroll = current as? UIScrollView, scroll.isScrollEnabled { return false }
            view = current.superview
        }
        target = (cell, message)
        return true
    }

    @objc private func moved() {
        guard let target else { return }
        let dx = Double(pan.translation(in: target.cell).x * direction)
        switch pan.state {
        case .began:
            let bounds = target.cell.bounds
            icon.frame = CGRect(x: direction > 0 ? 12 : bounds.width - 44, y: bounds.midY - 16, width: 32, height: 32)
            icon.alpha = 0
            target.cell.insertSubview(icon, belowSubview: target.cell.contentView)
        case .changed:
            target.cell.shift = CGFloat(SwipeReplyRule.offset(dx)) * direction
            icon.alpha = CGFloat(min(1, max(0, dx / SwipeReplyRule.threshold)))
            if SwipeReplyRule.isArmed(dx) != armed {
                armed.toggle()
                if armed { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
            }
        default:
            if pan.state == .ended, armed { reply(target.message) }
            (self.target, armed) = (nil, false)
            UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 0.8, initialSpringVelocity: 0, options: .allowUserInteraction) { [icon] in
                target.cell.shift = 0
                icon.alpha = 0
            } completion: { [weak self] _ in
                // A new swipe could have started while the previous one was returning.
                if self?.target == nil { self?.icon.removeFromSuperview() }
            }
        }
    }
}
#endif
