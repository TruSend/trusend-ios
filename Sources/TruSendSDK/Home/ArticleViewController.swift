#if canImport(UIKit)
import UIKit
import WebKit

/// Help Center article: title, edit date, text, rating and "Need help?". Native client spec, section 9,
/// "Help Center". `MARKDOWN` is drawn by the message markup renderer, `HTML` by a web view without JavaScript,
/// `SLATE_JSON` as text. Links in the text go to the app's handler (`onOpenURL`), nothing opens inside the screen.
final class ArticleViewController: HomeScreen, WKNavigationDelegate, UITextViewDelegate {
    private let slug: String
    /// Body already loaded by the starter on Home: the article is not requested a second time.
    private var preloaded: HelpArticleBody?
    private var webHeight: NSLayoutConstraint?
    private var webSize: NSKeyValueObservation?
    /// Rating: `nil` — not rated yet.
    private var vote: Bool?
    private var commentSent = false
    private var feedbackFailed = false
    private let feedback = UI.stack(.vertical, spacing: 10, alignment: .leading, [])
    private let comment = UITextView()
    private let commentHint = UILabel()
    /// `Core.inputEpoch` the rating block belongs to: the second step of a visitor change does not clear what the
    /// next person has already entered.
    private var owner: Int

    init(_ core: Core, slug: String, title: String? = nil, body: HelpArticleBody? = nil) {
        self.slug = slug
        (preloaded, owner) = (body, core.inputEpoch)
        super.init(core)
        self.title = title
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardDidShow), name: UIResponder.keyboardDidShowNotification, object: nil)
        view.backgroundColor = DS.card
        column.spacing = 16
        load()
    }

    private func load() {
        replace(column, with: [spinner()])
        Task {
            do {
                let article: HelpArticleBody
                if let preloaded { article = preloaded } else { article = try await core.api.articleBody(appID: core.appID, slug: slug) }
                (preloaded, title) = (nil, nil)
                show(article)
                // View counter: the response does not matter, no retry. As with the source article in chat, a view
                // is recorded only when the visitor already has a `visitorId`.
                if let visitor = await core.auth.visitorID { await core.api.articleViewed(appID: core.appID, slug: slug, visitorID: visitor) }
            } catch {
                let retry = UI.button(strings("helpCenter.retry"), filled: false, theme: theme) { [unowned self] in load() }
                replace(column, with: [UI.notice(symbol: "exclamationmark.triangle", title: strings("helpCenter.articleError"), buttons: [retry])])
            }
        }
    }

    private func show(_ article: HelpArticleBody) {
        let title = UI.label(article.title, .title2, weight: .semibold)
        title.accessibilityTraits = .header
        var head: [UIView] = [title]
        if let date = article.updatedAt { head.append(UI.label(strings("helpCenter.updated", strings.day(date)), .footnote, color: DS.mutedInk)) }

        let line = UIView()
        line.backgroundColor = DS.border
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        let help = UI.button(strings("helpCenter.stillNeedHelp"), filled: false, theme: theme, icon: "bubble.left") { [unowned self] in openChat(nil) }
        renderFeedback()
        replace(column, with: [UI.stack(.vertical, spacing: 4, head), body(article), line, feedback, UI.aligned(help, trailing: false)])
    }

    private func body(_ article: HelpArticleBody) -> UIView {
        guard article.format == "HTML" else {
            let text = article.format == "SLATE_JSON" ? Slate.plainText(article.content) : article.content
            let view = LinkTextView(Markdown.render(text, font: UI.font(.callout), color: DS.ink, link: DS.ink), linkColor: DS.ink)
            view.onLink = { [unowned self] in open($0) }
            view.selectsFreely = true
            return view
        }
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        // An article may embed pictures from other sites: nothing they set outlives the page, and nothing set earlier
        // goes to them.
        configuration.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: configuration)
        (web.isOpaque, web.backgroundColor, web.navigationDelegate, web.allowsLinkPreview) = (false, .clear, self, false)
        // The screen scrolls the article, not the web view: its height follows the content height.
        web.scrollView.isScrollEnabled = false
        let height = web.heightAnchor.constraint(equalToConstant: 200)
        height.isActive = true
        webHeight = height
        webSize = web.scrollView.observe(\.contentSize) { [weak self] view, _ in
            MainActor.assumeIsolated {
                let content = view.contentSize.height
                if let height = self?.webHeight, content > 0, abs(height.constant - content) > 0.5 { height.constant = content }
            }
        }
        // The article looks like chat text: system font, theme colors, images at column width.
        let style = """
        <meta name="viewport" content="width=device-width, initial-scale=1"><meta name="color-scheme" content="light dark">
        <style>body{font:-apple-system-body;line-height:1.5;margin:0;overflow-wrap:break-word}
        img,video,iframe{max-width:100%;height:auto}a{color:inherit}pre{white-space:pre-wrap}</style>
        """
        web.loadHTMLString(style + article.content, baseURL: nil)
        return web
    }

    /// The web view loads nothing but the article itself: a link goes to the app's handler,
    /// a redirect from the markup does not lead to a foreign page.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        let isLink = action.navigationType == .linkActivated
        if ArticleNavigation.allows(action.request.url, isLink: isLink) {
            if isLink, let section = ArticleNavigation.section(action.request.url) { reveal(section, in: webView) }
            return .allow
        }
        if isLink, let url = action.request.url { open(url) }
        return .cancel
    }

    /// The web view is as tall as the article and has nowhere to scroll: the screen itself goes to the section.
    /// The article's own scripts stay off, this one runs in the app's world.
    private func reveal(_ section: String, in web: WKWebView) {
        // The name comes from the article: it goes into the script as a quoted string.
        guard let quoted = try? String(decoding: JSONEncoder().encode(section), as: UTF8.self) else { return }
        let find = "(name => (document.getElementById(name) || document.getElementsByName(name)[0] || (/^(top)?$/i.test(name) ? document.documentElement : null))?.getBoundingClientRect().top)(\(quoted))"
        web.evaluateJavaScript(find, in: nil, in: .defaultClient) { [weak self, weak web] result in
            guard let self, let web, case .success(let top as Double) = result else { return }
            let inset = scroll.adjustedContentInset
            let end = scroll.contentSize.height + inset.bottom - scroll.bounds.height
            let place = web.convert(CGPoint(x: 0, y: top), to: scroll).y - inset.top
            scroll.setContentOffset(CGPoint(x: 0, y: max(-inset.top, min(place, end))), animated: !UIAccessibility.isReduceMotionEnabled)
        }
    }

    // MARK: Rating

    /// 👍 and 👎 are sent at once; after 👎 an optional comment opens — it goes as a second request and replaces
    /// the rating.
    private func renderFeedback() {
        var parts: [UIView] = []
        // A failure is shown as a mark next to the button that did not work: a tap reveals the reason in a line below.
        let failure = feedbackFailed ? errorMark(strings("helpCenter.feedback.error")) : nil
        let mark = [failure?.mark].compactMap { $0 }
        if let vote {
            let thanks = UI.stack(.horizontal, spacing: 6, alignment: .center, [
                UI.icon(vote ? "hand.thumbsup.fill" : "hand.thumbsdown.fill", 14, color: DS.ink),
                UI.label(strings("helpCenter.feedback.thanks"), .subheadline, color: DS.mutedInk),
            ])
            parts.append(thanks)
            if !vote, !commentSent { parts += commentForm(mark) } else { parts += mark }
        } else {
            parts.append(UI.label(strings("helpCenter.feedback.prompt"), .subheadline, weight: .medium))
            parts.append(UI.stack(.horizontal, spacing: 8, alignment: .center, [voteButton(true), voteButton(false)] + mark))
        }
        replace(feedback, with: parts + [failure?.reason].compactMap { $0 })
    }

    private func voteButton(_ helpful: Bool) -> UIView {
        let button = UI.button(strings(helpful ? "helpCenter.feedback.yes" : "helpCenter.feedback.no"), filled: false, theme: theme) { [unowned self] in
            send(helpful: helpful, comment: nil)
        }
        button.configuration?.image = UIImage(systemName: helpful ? "hand.thumbsup" : "hand.thumbsdown", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .medium))
        button.configuration?.imagePlacement = .leading
        button.configuration?.imagePadding = 6
        return button
    }

    private func commentForm(_ mark: [UIView]) -> [UIView] {
        comment.font = UI.font(.subheadline)
        comment.adjustsFontForContentSizeCategory = true
        (comment.backgroundColor, comment.textColor, comment.tintColor, comment.delegate) = (.clear, DS.ink, DS.ink, self)
        comment.textContainerInset = UIEdgeInsets(top: 10, left: 8, bottom: 10, right: 8)
        comment.isScrollEnabled = false
        comment.accessibilityLabel = strings("helpCenter.feedback.commentPlaceholder")
        (commentHint.text, commentHint.font, commentHint.textColor) = (strings("helpCenter.feedback.commentPlaceholder"), UI.font(.subheadline), DS.mutedInk)
        (commentHint.adjustsFontForContentSizeCategory, commentHint.isAccessibilityElement, commentHint.isHidden) = (true, false, !comment.text.isEmpty)
        commentHint.translatesAutoresizingMaskIntoConstraints = false
        let box = Surface(DS.card, border: DS.input, radius: DS.Radius.control).wrap(comment, .zero)
        box.addSubview(commentHint)
        // The field takes the full block width, the buttons beside it keep their size: the stack limits the field
        // width.
        let wide = box.widthAnchor.constraint(equalToConstant: 10_000)
        wide.priority = .defaultHigh
        NSLayoutConstraint.activate([
            commentHint.topAnchor.constraint(equalTo: box.topAnchor, constant: 10),
            commentHint.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 13),
            commentHint.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor, constant: -13),
            box.heightAnchor.constraint(greaterThanOrEqualToConstant: 72),
            wide,
        ])
        let submit = UI.button(strings("helpCenter.feedback.commentSubmit"), filled: true, theme: theme) { [unowned self] in
            let text = comment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { send(helpful: false, comment: text) }
        }
        return [box, UI.stack(.horizontal, spacing: 8, alignment: .center, [submit] + mark)]
    }

    func textViewDidChange(_ textView: UITextView) { commentHint.isHidden = !textView.text.isEmpty }

    /// The keyboard covers the send button: once it is up, the rating block is fully visible.
    @objc private func keyboardDidShow() {
        guard comment.isFirstResponder else { return }
        scroll.scrollRectToVisible(feedback.convert(feedback.bounds, to: scroll).insetBy(dx: 0, dy: -12), animated: true)
    }

    /// The server accepts a comment of up to 4000 UTF-16 units; the field does not allow longer.
    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        textView.text.utf16.count - range.length + text.utf16.count <= HelpLimits.comment
    }

    /// The rating and the unsent comment are the previous person's.
    override func forgetVisitor() {
        guard owner != core.inputEpoch else { return }
        (owner, vote, commentSent, feedbackFailed, comment.text) = (core.inputEpoch, nil, false, false, "")
        if isViewLoaded { renderFeedback() }
    }

    private func send(helpful: Bool, comment text: String?) {
        // The rating shows at once. On network failure it is removed and a failure mark appears: it can be set again.
        (vote, feedbackFailed) = (helpful, false)
        if text != nil { commentSent = true }
        renderFeedback()
        Task { [visitor = owner] in
            do {
                try await core.api.articleFeedback(appID: core.appID, slug: slug, helpful: helpful, comment: text, visitorID: await core.feedbackVisitor)
            } catch {
                // The failure belongs to whoever rated: the next person's block stays as they left it.
                guard visitor == owner else { return }
                feedbackFailed = true
                if text == nil { vote = nil } else { commentSent = false }
                renderFeedback()
            }
        }
    }
}
#endif
