#if canImport(UIKit)
import UIKit

/// Widget design system tokens: values from the web widget's design tokens, light and dark themes.
/// Chat in the app is the same product as the widget on the site: surfaces, borders and corner radii are shared.
/// A token changes in the widget, it changes here; iOS system colors are not used on the chat screen.
enum DS {
    static let canvas = hsl(240, 5, 96, dark: 240, 10, 3.9)  // --background
    static let ink = hsl(240, 10, 3.9, dark: 0, 0, 98)  // --foreground
    static let card = hsl(0, 0, 100, dark: 240, 8, 9)  // --card
    static let primary = hsl(240, 5.9, 10, dark: 0, 0, 98)  // --primary, --message-bubble
    static let muted = hsl(240, 5, 92, dark: 240, 3.7, 15.9)  // --muted, --secondary
    static let mutedInk = hsl(240, 3.8, 35, dark: 240, 5, 64.9)  // --muted-foreground
    static let border = hsl(240, 6, 91, dark: 240, 5, 15)  // --border
    static let input = hsl(240, 5.9, 56, dark: 240, 5, 46)  // --input: field border
    static let destructive = hsl(0, 72, 42, dark: 0, 84, 60)  // --destructive
    static let online = hsl(142, 76, 36, dark: 142, 76, 50)  // --status-online
    static let offline = hsl(0, 0, 45, dark: 0, 0, 60)  // --status-offline
    static let warning = hsl(45, 93, 35, dark: 45, 93, 47)  // --status-warning
    static let info = hsl(221, 83, 40, dark: 221, 83, 53)  // --status-info

    /// Corner radius ladder from `--radius` 12: badge, field and button, card, bubble.
    enum Radius {
        static let mark: CGFloat = 8
        static let control: CGFloat = 10
        static let card: CGFloat = 12
        static let bubble: CGFloat = 18
        /// Bubble corner on the side of a group neighbor.
        static let joint: CGFloat = 6
    }

    /// The TruSend mark: the AI avatar. The bot's identity is ours, not the organization's.
    static let logo = Bundle.module.url(forResource: "logo", withExtension: "png", subdirectory: "Brand")
        .flatMap { UIImage(contentsOfFile: $0.path) }?.withRenderingMode(.alwaysTemplate)

    private static func hsl(_ h: CGFloat, _ s: CGFloat, _ l: CGFloat, dark dh: CGFloat, _ ds: CGFloat, _ dl: CGFloat) -> UIColor {
        func color(_ h: CGFloat, _ s: CGFloat, _ l: CGFloat) -> UIColor {
            // HSL to HSB: UIColor has no HSL of its own.
            let (s, l) = (s / 100, l / 100)
            let value = l + s * min(l, 1 - l)
            return UIColor(hue: h / 360, saturation: value == 0 ? 0 : 2 * (1 - l / value), brightness: value, alpha: 1)
        }
        let (light, dark) = (color(h, s, l), color(dh, ds, dl))
        return UIColor { $0.userInterfaceStyle == .dark ? dark : light }
    }
}

/// Chat colors from the Portal: brand and visitor bubble. The rest are `DS` tokens.
struct ChatTheme {
    /// Buttons and icons.
    let accent: UIColor
    let onAccent: UIColor
    /// Visitor bubble: `messageColor`, without it the primary color.
    let ownBubble: UIColor
    let onOwnBubble: UIColor
    let style: UIUserInterfaceStyle

    /// - Parameter appTheme: the theme from `TruSend.Options`. `.system` leaves it to the Portal.
    init(config: ChatConfig, appTheme: TruSend.Theme) {
        switch (appTheme, config.theme) {
        case (.light, _), (.system, "LIGHT"): style = .light
        case (.dark, _), (.system, "DARK"): style = .dark
        default: style = .unspecified
        }
        let brand = config.primaryColor.flatMap(Self.color) ?? DS.primary
        let bubble = config.messageColor.flatMap(Self.color) ?? brand
        accent = Self.visible(brand)
        onAccent = Self.text(on: accent)
        ownBubble = Self.visible(bubble)
        onOwnBubble = Self.text(on: ownBubble)
    }

    /// `#RGB` and `#RRGGBB`.
    static func color(_ hex: String) -> UIColor? {
        var digits = hex.trimmingCharacters(in: .whitespaces)
        if digits.hasPrefix("#") { digits.removeFirst() }
        if digits.count == 3 { digits = digits.map { "\($0)\($0)" }.joined() }
        guard digits.count == 6, let value = UInt32(digits, radix: 16) else { return nil }
        return UIColor(
            red: CGFloat(value >> 16 & 0xFF) / 255, green: CGFloat(value >> 8 & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }

    /// Relative luminance per WCAG 2.
    static func luminance(_ color: UIColor) -> CGFloat {
        var (r, g, b, a) = (CGFloat(0), CGFloat(0), CGFloat(0), CGFloat(0))
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        func linear(_ c: CGFloat) -> CGFloat { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    static func contrast(_ a: UIColor, _ b: UIColor) -> CGFloat {
        let (la, lb) = (luminance(a), luminance(b))
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /// A brand nearly merged with the background (black on the dark theme) is replaced with the text color: the
    /// button must not disappear.
    private static func visible(_ brand: UIColor) -> UIColor {
        UIColor { traits in
            let (brand, background) = (brand.resolvedColor(with: traits), DS.canvas.resolvedColor(with: traits))
            return contrast(brand, background) < 1.5 ? DS.ink.resolvedColor(with: traits) : brand
        }
    }

    /// White or black text, whichever has more contrast with the background.
    private static func text(on background: UIColor) -> UIColor {
        UIColor { traits in
            let resolved = background.resolvedColor(with: traits)
            return contrast(resolved, .white) >= contrast(resolved, .black) ? .white : .black
        }
    }
}

/// Images by URL: `URLSession` and `URLCache`, no third-party libraries.
@MainActor
final class ImageLoader {
    static let shared = ImageLoader()

    private let session: URLSession
    private let cache = URLCache(memoryCapacity: 16 << 20, diskCapacity: 128 << 20)
    private let memory = NSCache<NSURL, UIImage>()
    /// Grows on `clear`: an image that was on its way for the previous visitor is not kept.
    private var generation = 0

    private init() {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = cache
        configuration.httpCookieStorage = nil
        session = URLSession(configuration: configuration)
    }

    func cached(_ url: URL) -> UIImage? { memory.object(forKey: url as NSURL) }

    /// The visitor changed: the photos of the previous conversation leave memory and disk.
    func clear() {
        generation += 1
        cache.removeAllCachedResponses()
        memory.removeAllObjects()
        // A request still in flight would write its response to disk after the purge: it is cancelled, and the disk
        // is emptied once more after that.
        session.getAllTasks { [cache] tasks in
            tasks.forEach { $0.cancel() }
            cache.removeAllCachedResponses()
        }
    }

    func image(_ url: URL) async -> UIImage? {
        if let image = cached(url) { return image }
        let started = generation
        guard let (data, _) = try? await session.data(from: url), let image = UIImage(data: data) else { return nil }
        // Decoding off the main thread: otherwise a large photo makes scrolling stutter.
        let ready = await image.byPreparingForDisplay() ?? image
        guard started == generation else { return nil }
        memory.setObject(ready, forKey: url as NSURL)
        return ready
    }
}
#endif
