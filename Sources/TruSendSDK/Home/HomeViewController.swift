#if canImport(UIKit)
import UIKit

/// Home: greeting, Help Center search and articles, recent conversations, starters. Native client spec, section 9,
/// "Home". Opened by `TruSend.present`; direct entry into a conversation is `makeChatViewController`.
final class HomeViewController: HomeScreen {
    /// How many conversations are visible on Home; the rest are on the list screen.
    static let recentLimit = 3

    /// Everything the look depends on: the screen is rebuilt only when it changed.
    private struct Shown: Equatable {
        var greeting: String
        var subtitle: String?
        var away: String?
        var status: [String] = []
        /// The status did not fit into the navigation bar and stands above the greeting.
        var statusBelow = false
        var search = false
        var help = false
        var branding = false
        var unavailable = false
        var articles: [HelpArticle] = []
        var inbox = SyncEngine.Inbox()
        var starters: [Starter] = []
        var size = UIContentSizeCategory.unspecified
        var style = UIUserInterfaceStyle.unspecified
    }

    private var inbox = SyncEngine.Inbox()
    private var articles: [HelpArticle] = []
    /// `nil` — collections are not loaded yet or failed to load.
    private var collections: [HelpCollection]?
    /// Articles were already requested for this appearance: an empty or unavailable knowledge base is not re-polled.
    private var articlesAsked = false
    private var shown: Shown?

    private let titleLabel = UI.label(nil, .subheadline, lines: 1, weight: .semibold)
    private let statusLabel = UI.label(nil, .caption1, color: DS.mutedInk)
    private let titleAvatar = UIView()

    override func viewDidLoad() {
        super.viewDidLoad()
        buildHeader()
        render()
    }

    override func viewWillAppear(_ animated: Bool) {
        // Time captions ("just now") age while the screen is hidden: rows are rebuilt on return.
        shown = nil
        articlesAsked = false
        super.viewWillAppear(animated)
    }

    override func forgetVisitor() {
        inbox = SyncEngine.Inbox()
        if isViewLoaded { render() }
    }

    override func languageChanged() {
        super.languageChanged()
        shown = nil
    }

    override func refresh() {
        guard isViewLoaded else { return }
        render()
        loadArticles()
        Task {
            inbox = await core.inbox()
            render()
        }
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if isViewLoaded { render() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Bar width and height change on rotation: whether the status fits in it is decided anew.
        render()
    }

    // MARK: Header

    /// Home header in the navigation bar: logo with presence dot, name, status line. `MINIMAL` — name only.
    private func buildHeader() {
        NSLayoutConstraint.activate([titleAvatar.widthAnchor.constraint(equalToConstant: 36), titleAvatar.heightAnchor.constraint(equalToConstant: 36)])
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let header = UI.stack(.horizontal, spacing: 12, alignment: .center, [titleAvatar, UI.stack(.vertical, spacing: 0, alignment: .leading, [titleLabel, statusLabel]), UIView()])
        // The header is pinned to the leading side, not centered in the bar: the view asks for the bar's full width.
        let wide = header.widthAnchor.constraint(equalToConstant: 2000)
        wide.priority = .defaultHigh
        wide.isActive = true
        (header.isAccessibilityElement, header.accessibilityTraits) = (true, .header)
        if #available(iOS 17.0, *) { header.traitOverrides.layoutDirection = strings.isRightToLeft ? .rightToLeft : .leftToRight }
        navigationItem.titleView = header
    }

    private var aiAnswers: Bool { config.aiEnabled == true && !config.aiPaused }

    /// Who will reply and when, a line per thought: "online" and the reply time stand one under another, as in the web
    /// widget. The reply time is hidden when the agent wrote their own subtitle: it says the same in their words.
    private var status: (lines: [String], dot: UIColor?) {
        guard config.isLoaded, !config.minimalHeader else { return ([], nil) }
        if aiAnswers { return ([strings("ai.status.subtitle")], DS.online) }
        let replyTime = config.showReplyTime && config.homeSubtitle == nil ? strings.replyTime(config.replyTimeValue) : nil
        switch config.availability {
        case .online: return ([strings("home.presence.online"), replyTime].compactMap { $0 }, DS.online)
        case .inHours: return ([replyTime].compactMap { $0 }, DS.warning)
        case .away: return ([config.nextOpenAt.map(strings.backAt) ?? strings("home.presence.offline")], DS.offline)
        }
    }

    /// The status stays in the navigation bar while it fits there entirely: each line by width, all of them with the
    /// name by height. Otherwise (large type, long language, low bar) it stands above the greeting and wraps: the bar
    /// does not grow, and the status must not be cut off.
    private func statusFits(_ lines: [String]) -> Bool {
        let bar = navigationController?.navigationBar.bounds.size ?? .zero
        let font = UI.font(.caption1)
        let widest = lines.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        // On the left a margin, the 36 sign and spacing, on the right the close button with margins.
        return widest <= bar.width - 150
            && UI.font(.subheadline, .semibold).lineHeight + CGFloat(lines.count) * font.lineHeight <= bar.height
    }

    private func refreshHeader(statusBelow: Bool) {
        let company = config.companyName ?? strings("chat.title")
        let status = status
        let inBar = statusBelow ? [] : status.lines
        titleLabel.text = company
        statusLabel.text = inBar.joined(separator: "\n")
        statusLabel.isHidden = inBar.isEmpty
        titleAvatar.isHidden = config.minimalHeader
        titleAvatar.subviews.forEach { $0.removeFromSuperview() }
        titleAvatar.addSubview(AvatarView(size: 36, name: company, isAI: false, image: config.logoURL))
        if let dot = status.dot {
            // Presence dot on the logo edge, in a ring of the bar color.
            let mark = UIView(frame: CGRect(x: 2, y: 2, width: 8, height: 8))
            (mark.backgroundColor, mark.layer.cornerRadius) = (dot, 4)
            let ring = UIView(frame: CGRect(x: 26, y: 26, width: 12, height: 12))
            (ring.backgroundColor, ring.layer.cornerRadius) = (DS.card, 6)
            ring.addSubview(mark)
            titleAvatar.addSubview(ring)
        }
        navigationItem.titleView?.accessibilityLabel = ([company] + inBar).joined(separator: ", ")
        navigationItem.titleView.map(alignLabels)
    }

    // MARK: Content

    private func loadArticles() {
        guard config.helpEnabled, config.showSearch, articles.isEmpty, !articlesAsked else { return }
        articlesAsked = true
        Task {
            // The first three articles come from the collections in order; with no collections, from the flat list. If
            // they failed to load, the card stays with a single "All articles" row; the next attempt is on return to
            // the screen.
            collections = try? await core.api.collections(appID: core.appID)
            articles = HelpCollection.firstArticles(collections ?? [], limit: 3)
            if articles.isEmpty { articles = (try? await core.api.articles(appID: core.appID, limit: 3).articles) ?? [] }
            render()
        }
    }

    private func render() {
        let company = config.companyName
        var state = Shown(greeting: config.welcomeMessage ?? company.map { strings("home.welcome.titleCompany", $0) } ?? strings("home.welcome.title"))
        state.subtitle = config.homeSubtitle
        if config.isLoaded, config.availability == .away, !aiAnswers {
            let own = config.offlineMessage.flatMap { Script.isWritten($0, in: strings.language) ? $0 : nil }
            state.away = own ?? strings("home.presence.away")
        }
        state.status = status.lines
        state.statusBelow = !state.status.isEmpty && !statusFits(state.status)
        (state.search, state.help) = (config.showSearch, config.helpEnabled)
        (state.branding, state.unavailable) = (config.isLoaded && !config.removeBranding, core.clientRefusal != nil)
        (state.articles, state.inbox) = (articles, inbox)
        state.starters = config.starters.filter { $0.isShown(on: core.appContext.screen) }
        (state.size, state.style) = (traitCollection.preferredContentSizeCategory, traitCollection.userInterfaceStyle)
        guard state != shown else { return }
        shown = state
        refreshHeader(statusBelow: state.statusBelow)

        var sections: [UIView] = [greeting(state)]
        // The presence dot stays on the sign in the bar: here it is text only.
        if state.statusBelow { sections.insert(UI.label(state.status.joined(separator: "\n"), .caption1, color: DS.mutedInk), at: 0) }
        if state.unavailable {
            // The server turned chat off for this client: no conversations, Help Center remains.
            sections.append(UI.label(strings("sdk.unavailable"), .subheadline, color: DS.mutedInk))
        }
        if state.help { sections.append(help(state)) }
        if !state.unavailable {
            sections.append(conversations(state.inbox))
            if !state.starters.isEmpty { sections.append(card(state.starters.map(starterRow))) }
        }
        if state.branding {
            // "Powered by TruSend", the name in bold — like the footer of the widget and the chat.
            let credit = NSMutableAttributedString(string: "Powered by ")
            credit.append(NSAttributedString(string: "TruSend", attributes: [.font: UI.font(.caption1, .semibold)]))
            let label = UI.label(nil, .caption1, color: DS.mutedInk.withAlphaComponent(0.7), lines: 1, alignment: .center)
            label.attributedText = credit
            label.isAccessibilityElement = false
            sections.append(label)
        }
        replace(column, with: sections)
    }

    private func greeting(_ state: Shown) -> UIView {
        let title = UI.label(state.greeting, .title2, weight: .semibold)
        title.accessibilityTraits = .header
        var lines: [UIView] = [title]
        if let subtitle = state.subtitle { lines.append(UI.label(subtitle, .subheadline, color: DS.mutedInk)) }
        if let away = state.away { lines.append(UI.label(away, .subheadline, color: DS.mutedInk)) }
        return UI.stack(.vertical, spacing: 4, lines)
    }

    /// Search and three articles, unless the agent hid them; without them a single Help Center entry row.
    private func help(_ state: Shown) -> UIView {
        guard state.search else {
            return card([linkRow(strings("navigation.help"), leading: UI.icon("book", 16, color: DS.ink)) { [unowned self] in openHelp() }])
        }
        let placeholder = UI.label(strings("helpCenter.searchPlaceholder"), .subheadline, color: DS.mutedInk, lines: 1)
        let field = TapRow(
            UI.stack(.horizontal, spacing: 8, alignment: .center, [UI.icon("magnifyingglass", 16), placeholder]),
            insets: NSDirectionalEdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12), label: strings("helpCenter.searchPlaceholder")
        ) { [unowned self] in openHelp(search: true) }
        field.accessibilityTraits = .searchField
        // The field is the same surface as a card: searching happens on the Help Center screen, here it is its entry.
        let search = Surface(DS.card, radius: DS.Radius.control, shadow: true).wrap(field, .zero)
        let rows = state.articles.map { article in
            linkRow(article.title, weight: .regular) { [unowned self] in openArticle(article.slug, title: article.title) }
        }
        let all = linkRow(strings("home.help.browseAll")) { [unowned self] in openHelp() }
        return UI.stack(.vertical, spacing: 8, [search, card(rows + [all])])
    }

    private func conversations(_ inbox: SyncEngine.Inbox) -> UIView {
        var rows = inbox.rows.prefix(Self.recentLimit).map(conversationRow)
        if inbox.rows.count > Self.recentLimit {
            rows.append(linkRow(strings("nav.allConversations")) { [unowned self] in
                navigationController?.pushViewController(ConversationListViewController(core), animated: true)
            })
        }
        // A brand-color circle with a send arrow — like the "start chat" button in the web widget.
        let plane = UI.icon("paperplane.fill", 14, color: theme.onAccent)
        let circle = Surface(theme.accent, border: nil, radius: 18).wrap(plane, .zero)
        NSLayoutConstraint.activate([circle.widthAnchor.constraint(equalToConstant: 36), circle.heightAnchor.constraint(equalToConstant: 36)])
        let isFirst = inbox.rows.isEmpty
        rows.append(linkRow(
            strings(isFirst ? "home.quickActions.startChat" : "chatList.newConversation"),
            detail: isFirst ? strings("home.conversations.emptyDescription") : nil, leading: circle
        ) { [unowned self] in
            // Until the list arrives, the chat screen chooses the conversation by its own rule.
            openChat(inbox.isSynced ? (isFirst ? .first : .new(UUID())) : nil)
        })
        guard !isFirst else { return card(rows) }
        return UI.stack(.vertical, spacing: 8, [sectionTitle(strings("home.conversations.title")), card(rows)])
    }

    private func starterRow(_ starter: Starter) -> UIView {
        var symbol = "chevron.forward"
        if case .link = starter.action { symbol = "arrow.up.forward" }
        weak var row: UIView?
        let made = linkRow(starter.text, symbol: symbol, weight: .regular) { [unowned self] in
            switch starter.action {
            case .chat: openChat(nil, prefill: starter.text)
            case .article, .collection: openTarget(of: starter, row: row)
            case .link(let url): open(url)
            }
        }
        row = made
        return made
    }

    /// Article and collection are loaded first and open only on success, as in the web widget: if the target is gone,
    /// the chat opens with the starter text in the composer. While the request runs, the row dims and the screen does
    /// not take taps.
    private func openTarget(of starter: Starter, row: UIView?) {
        view.isUserInteractionEnabled = false
        row?.alpha = 0.5
        Task {
            var gone = false
            var body: HelpArticleBody?
            do {
                switch starter.action {
                case .article(let slug): body = try await core.api.articleBody(appID: core.appID, slug: slug)
                case .collection(let slug):
                    if collections == nil { collections = try await core.api.collections(appID: core.appID) }
                    gone = collections?.contains { $0.slug == slug } != true
                case .chat, .link: break
                }
            } catch {
                gone = Starter.targetIsGone(error)
            }
            view.isUserInteractionEnabled = true
            row?.alpha = 1
            // The screen may have been closed while the request was running.
            guard navigationController?.topViewController === self else { return }
            switch starter.action {
            case _ where gone: openChat(nil, prefill: starter.text)
            case .article(let slug): navigationController?.pushViewController(ArticleViewController(core, slug: slug, body: body), animated: true)
            case .collection(let slug): openHelp(collection: slug)
            case .chat, .link: break
            }
        }
    }

    private func openHelp(search: Bool = false, collection: String? = nil) {
        navigationController?.pushViewController(HelpCenterViewController(core, focusSearch: search, collection: collection), animated: true)
    }
}
#endif
