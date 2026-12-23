#if canImport(UIKit)
import UIKit
import WebKit

/// Knowledge base article cited by an AI answer: a sheet over the chat. `MARKDOWN` is drawn by message markup,
/// `HTML` by a web view without JavaScript, `SLATE_JSON` as text (native client spec, section 9, "Help Center").
/// ponytail: article reading only. Article feedback, "Still need help?" and navigation between articles belong to the
/// Help Center screen.
final class ArticleSheet: UIViewController, WKNavigationDelegate {
    private let slug: String
    /// What the sheet needs of the chat, not the chat itself: an answer may arrive when both are already closed.
    private let core: Core
    private let strings: L10n
    private let theme: ChatTheme
    private var loading: Task<Void, Never>?
    private let spinner = UIActivityIndicatorView(style: .medium)
    private var body: UIView?

    init(slug: String, title: String, screen: ChatViewController) {
        (self.slug, core, strings, theme) = (slug, screen.core, screen.strings, screen.theme)
        super.init(nibName: nil, bundle: nil)
        self.title = title
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The load does not hold the sheet: however it is closed, the request ends with it.
    deinit { loading?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = DS.card
        view.tintColor = DS.ink
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [unowned self] _ in dismiss(animated: true) })
        navigationItem.rightBarButtonItem?.accessibilityLabel = strings("common.close")
        spinner.accessibilityLabel = strings("helpCenter.loading")
        load()
    }

    private func load() {
        show(spinner, centered: true)
        spinner.startAnimating()
        loading = Task { [weak self, core, slug] in
            let article = try? await core.article(slug)
            guard let self else { return }
            if let article {
                title = article.title
                show(render(article.content, format: article.format), centered: false)
            } else {
                let retry = UI.button(strings("helpCenter.retry"), filled: false, theme: theme) { [unowned self] in load() }
                let text = UI.label(strings("helpCenter.articleError"), .subheadline, color: DS.mutedInk, alignment: .center)
                show(UI.stack(.vertical, spacing: 12, alignment: .center, [text, retry]), centered: true)
            }
        }
    }

    private func show(_ content: UIView, centered: Bool) {
        body?.removeFromSuperview()
        body = content
        content.translatesAutoresizingMaskIntoConstraints = false
        content.alpha = 0
        view.addSubview(content)
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate(centered ? [
            content.centerXAnchor.constraint(equalTo: safe.centerXAnchor), content.centerYAnchor.constraint(equalTo: safe.centerYAnchor),
            content.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: 24),
        ] : [
            content.topAnchor.constraint(equalTo: safe.topAnchor), content.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: view.leadingAnchor), content.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        UIView.animate(withDuration: Motion.quick) { content.alpha = 1 }
    }

    private func render(_ content: String, format: String) -> UIView {
        if format == "HTML" {
            let configuration = WKWebViewConfiguration()
            configuration.defaultWebpagePreferences.allowsContentJavaScript = false
            // An article may embed pictures from other sites: nothing they set outlives the page, and nothing set earlier
            // goes to them.
            configuration.websiteDataStore = .nonPersistent()
            let web = WKWebView(frame: .zero, configuration: configuration)
            (web.isOpaque, web.backgroundColor, web.navigationDelegate, web.allowsLinkPreview) = (false, .clear, self, false)
            // The article looks like chat text: system font, theme colors, images fit the sheet width.
            let style = """
            <meta name="viewport" content="width=device-width, initial-scale=1"><meta name="color-scheme" content="light dark">
            <style>body{font:-apple-system-body;line-height:1.5;margin:16px;overflow-wrap:break-word}
            img,video,iframe{max-width:100%;height:auto}a{color:inherit}pre{white-space:pre-wrap}</style>
            """
            web.loadHTMLString(style + content, baseURL: nil)
            return web
        }
        let text = format == "SLATE_JSON" ? Slate.plainText(content) : content
        let rendered = Markdown.render(text, font: UI.font(.callout), color: DS.ink, link: DS.ink)
        let view = LinkTextView(rendered, linkColor: DS.ink)
        view.onLink = { [core] in core.open($0) }
        view.selectsFreely = true
        view.isScrollEnabled = true
        view.alwaysBounceVertical = true
        view.textContainerInset = UIEdgeInsets(top: 12, left: 16, bottom: 24, right: 16)
        return view
    }

    /// A link in an article goes to the app's link handler instead of opening inside the sheet.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        // The sheet loads nothing but the article itself: a redirect from the markup does not lead to a foreign page.
        let isLink = action.navigationType == .linkActivated
        if ArticleNavigation.allows(action.request.url, isLink: isLink) { return .allow }
        if isLink, let url = action.request.url { core.open(url) }
        return .cancel
    }
}
#endif
