#if canImport(UIKit)
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// An SDK sheet is closed with the button and a downward gesture on the header, but not by scrolling the content:
/// in chat, the feed at the top edge is routine, and the system sheet would take its scroll as dismissal.
///
/// The method uses two standard means. `isModalInPresentation`: a touch in the content turns it on, a touch in the
/// header (navigation bar and everything above, including the grabber) turns it off. And a gesture dependency: the
/// sheet's own gesture must wait for this recognizer to fail, and on a touch in the content it does not fail until
/// the finger is lifted, so outside scrolling (input bar, footer) the sheet does not follow the finger at all. The
/// recognizer gets no touches in the header and does not hinder the sheet gesture there. It recognizes nothing
/// itself, takes no touches from views and cancels no other gestures.
///
/// ponytail: the sheet still gives way to a scroll pulled past the top edge, elastically, by about a third of the
/// finger's path, and returns: that is how the system treats any non-dismissable sheet, and there is no public
/// switch for it (the sheet gesture is not involved, the scroll itself drives the sheet). A completely still sheet
/// means a custom presentation controller instead of the system `pageSheet`.
final class SheetGuard: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private weak var navigation: UINavigationController?

    /// Installed once on the navigation stack shown as a sheet; screens opened in it later are already covered.
    static func install(on navigation: UINavigationController) {
        guard navigation.view.gestureRecognizers?.contains(where: { $0 is SheetGuard }) != true else { return }
        let guardian = SheetGuard(target: nil, action: nil)
        (guardian.navigation, guardian.delegate) = (navigation, guardian)
        (guardian.cancelsTouchesInView, guardian.delaysTouchesEnded) = (false, false)
        navigation.view.addGestureRecognizer(guardian)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let navigation else { return false }
        let inHeader = touch.location(in: navigation.view).y <= navigation.navigationBar.frame.maxY
        navigation.isModalInPresentation = !inHeader
        return !inHeader
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        other is UIPanGestureRecognizer && other.view === navigation?.presentationController?.presentedView
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { finish(event) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { finish(event) }

    private func finish(_ event: UIEvent) {
        guard event.touches(for: self)?.contains(where: { $0.phase != .ended && $0.phase != .cancelled }) != true else { return }
        state = .failed
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}
#endif
