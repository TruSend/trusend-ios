#if canImport(UIKit)
import UIKit

/// Help Center: collections or a flat article list, search, AI answer. Native client spec, section 9,
/// "Help Center". Search starts at two characters with a 300 ms pause; the AI answer only on completed input:
/// with the "Search" keyboard button or the "Ask AI" row, not on every letter.
final class HelpCenterViewController: HomeScreen, UITextFieldDelegate {
    private enum Search: Equatable {
        case idle
        case loading
        case results(String, [HelpArticle])
        case failed(String)
    }

    /// `nil` — the main page is still loading.
    private var browse: HelpHome?
    private var search = Search.idle
    private var expanded: Set<String> = []
    private var loadingMore = false
    private var searchTask: Task<Void, Never>?
    private var answerTask: Task<Void, Never>?
    private var answerCard: AnswerCard?

    private let field = UITextField()
    private let body = UI.stack(.vertical, spacing: 12, [])
    private let focusSearch: Bool

    /// - Parameter collection: collection expanded right away: the `OPEN_COLLECTION` starter.
    init(_ core: Core, focusSearch: Bool = false, collection: String? = nil) {
        self.focusSearch = focusSearch
        if let collection { expanded = [collection] }
        super.init(core)
    }

    /// The answer stream does not hold the screen: it runs on under an article and ends when the screen is gone.
    deinit { answerTask?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = strings("navigation.help")
        field.attributedPlaceholder = NSAttributedString(string: strings("helpCenter.searchPlaceholder"), attributes: [.foregroundColor: DS.mutedInk])
        field.font = UI.font(.subheadline)
        field.adjustsFontForContentSizeCategory = true
        (field.textColor, field.tintColor, field.clearButtonMode) = (DS.ink, DS.ink, .whileEditing)
        (field.returnKeyType, field.autocorrectionType, field.delegate) = (.search, .no, self)
        field.accessibilityTraits.insert(.searchField)
        field.addAction(UIAction { [unowned self] _ in queryChanged() }, for: .editingChanged)
        field.heightAnchor.constraint(greaterThanOrEqualToConstant: 24).isActive = true
        // The same surface as the search bar on Home: the system search field in iOS 26 is a differently shaped
        // capsule.
        let search = UI.stack(.horizontal, spacing: 8, alignment: .center, [UI.icon("magnifyingglass", 16), field])
        column.spacing = 12
        column.addArrangedSubview(Surface(DS.card, radius: DS.Radius.control, shadow: true).wrap(search, NSDirectionalEdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12)))
        column.addArrangedSubview(body)
        render()
        load()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if focusSearch, field.text?.isEmpty != false, isMovingToParent { field.becomeFirstResponder() }
    }

    private var api: PublicAPI { core.api }
    private var query: String { (field.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

    // MARK: Loading

    private func load() {
        browse = nil
        render()
        Task {
            // Both requests go at once: the flat list is needed both without collections and when collections did not
            // arrive.
            async let collections = try? await api.collections(appID: core.appID)
            async let page = try? await api.articles(appID: core.appID)
            let home = await HelpHome(collections: collections, page: page)
            // A single collection is expanded right away: there is no reason to collapse it.
            if case .collections(let all) = home, all.count == 1 { expanded.insert(all[0].slug) }
            browse = home
            render()
        }
    }

    private func showMore() {
        guard case .list(let articles, let next?) = browse, !loadingMore else { return }
        loadingMore = true
        Task {
            do {
                let page = try await api.articles(appID: core.appID, cursor: next)
                browse = .list(HelpHome.merged(articles, page.articles), next: page.next)
            } catch where HelpHome.isStaleCursor(error) {
                // The first page is requested once and merged into what is shown.
                browse = HelpHome.restarted(articles, first: try? await api.articles(appID: core.appID))
            } catch {
                browse = .list(articles, next: nil)
            }
            loadingMore = false
            render()
        }
    }

    // MARK: Search

    private func queryChanged() {
        searchTask?.cancel()
        let query = query
        guard query.count >= 2 else {
            search = .idle
            return render()
        }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            // Previous results stay on screen until new ones arrive: the list does not blink on every letter.
            if case .results = search {} else {
                search = .loading
                render()
            }
            do {
                let articles = try await api.search(appID: core.appID, query: query)
                guard !Task.isCancelled else { return }
                search = .results(query, articles)
            } catch {
                guard !Task.isCancelled else { return }
                search = .failed(query)
            }
            render()
        }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        if config.aiAnswers, query.count >= 2 { ask(query) }
        return true
    }

    func textFieldShouldClear(_ textField: UITextField) -> Bool {
        // The field's clear button also removes the answer to the previous question.
        closeAnswer()
        return true
    }

    // MARK: AI answer

    private func ask(_ question: String) {
        answerTask?.cancel()
        answerCard?.removeFromSuperview()
        let card = AnswerCard(question: question, screen: self) { [unowned self] in ask(question) }
        answerCard = card
        column.insertArrangedSubview(card, at: 1)
        alignLabels(in: card)
        field.resignFirstResponder()
        scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top), animated: true)
        render()
        answerTask = Task { [weak self, core, strings] in
            var state = AnswerState()
            do {
                // The gateway allows an answer only with a visitor token; without one the server refuses with an
                // `error` frame.
                let token = try? await core.auth.token()
                for try await frame in core.api.answer(appID: core.appID, query: question, locale: strings.language, bearer: token) {
                    guard self != nil else { return }
                    state.apply(frame)
                    card.show(state)
                }
            } catch {}
            guard !Task.isCancelled, self != nil else { return }
            state.finish()
            card.show(state)
        }
    }

    /// The typed question and the AI answer to it are the previous person's.
    override func forgetVisitor() {
        guard isViewLoaded else { return }
        searchTask?.cancel()
        closeAnswer()
        (field.text, search) = (nil, .idle)
        render()
    }

    private func closeAnswer() {
        answerTask?.cancel()
        answerCard?.removeFromSuperview()
        answerCard = nil
    }

    // MARK: Content

    private func render() {
        guard isViewLoaded else { return }
        var views: [UIView]
        switch search {
        case .idle: views = browseViews()
        case .loading: views = [spinner()]
        case .failed(let query):
            let retry = UI.button(strings("helpCenter.retry"), filled: false, theme: theme) { [unowned self] in queryChanged() }
            views = [UI.notice(symbol: "exclamationmark.magnifyingglass", title: strings("helpCenter.searchError"), buttons: [retry, askUs(query)])]
        case .results(let query, let articles) where articles.isEmpty:
            var buttons = [askUs(query)]
            if canAsk(query) { buttons.insert(UI.button(strings("helpCenter.askAi"), filled: true, theme: theme) { [unowned self] in ask(query) }, at: 0) }
            views = [UI.notice(symbol: "magnifyingglass", title: strings("helpCenter.noResults"), text: strings("helpCenter.noResultsFor", query), buttons: buttons)]
        case .results(let query, let articles):
            var rows = articles.map(articleRow)
            if canAsk(query) {
                rows.insert(linkRow(strings("helpCenter.askAiAbout", query), leading: UI.icon("sparkles", 16, color: DS.ink), symbol: "arrow.up") { [unowned self] in ask(query) }, at: 0)
            }
            views = [sectionTitle(strings.count("helpCenter.searchResultsCount", articles.count)), card(rows)]
        }
        replace(body, with: views)
    }

    /// The "Ask AI" row does not offer a question whose answer is already open.
    private func canAsk(_ query: String) -> Bool { config.aiAnswers && answerCard?.question != query }

    private func askUs(_ query: String) -> UIView {
        UI.button(strings("helpCenter.askUs"), filled: false, theme: theme) { [unowned self] in openChat(nil, prefill: query) }
    }

    private func articleRow(_ article: HelpArticle) -> UIView {
        linkRow(article.title, detail: article.summary, weight: .regular) { [unowned self] in openArticle(article.slug, title: article.title) }
    }

    private func browseViews() -> [UIView] {
        switch browse {
        case nil: return [spinner()]
        case .failed:
            let retry = UI.button(strings("helpCenter.retry"), filled: false, theme: theme) { [unowned self] in load() }
            return [UI.notice(symbol: "exclamationmark.triangle", title: strings("helpCenter.loadError"), buttons: [retry])]
        case .list(let articles, _) where articles.isEmpty:
            let ask = UI.button(strings("helpCenter.askUs"), filled: true, theme: theme) { [unowned self] in openChat(nil) }
            return [UI.notice(symbol: "book", title: strings("helpCenter.emptyTitle"), text: strings("helpCenter.emptyDescription"), buttons: [ask])]
        case .list(let articles, let next):
            var views = [sectionTitle(strings.count("helpCenter.articleCount", articles.count)), card(articles.map(articleRow))]
            if next != nil {
                views.append(UI.button(strings("helpCenter.showMore"), filled: false, theme: theme) { [unowned self] in showMore() })
            }
            return views
        case .collections(let collections): return collections.map(collectionCard)
        }
    }

    /// A collection is a card: the row with its name expands its articles by section.
    private func collectionCard(_ collection: HelpCollection) -> UIView {
        let isOpen = expanded.contains(collection.slug)
        var leading: UIView?
        // The collection sign is an emoji from the Portal on a plate of its color; a long word is not shown as a sign.
        if let icon = collection.icon, icon.count <= 2 {
            let sign = UI.label(icon, .callout, lines: 1, alignment: .center)
            let tint = collection.color.flatMap(ChatTheme.color)?.withAlphaComponent(0.12) ?? DS.muted
            let chip = Surface(tint, border: nil, radius: DS.Radius.mark).wrap(sign, .zero)
            NSLayoutConstraint.activate([chip.widthAnchor.constraint(equalToConstant: 32), chip.heightAnchor.constraint(equalToConstant: 32)])
            leading = chip
        }
        let detail = [collection.summary, strings.count("helpCenter.articleCount", collection.articleCount)].compactMap { $0 }.joined(separator: " · ")
        let header = linkRow(collection.name, detail: detail, leading: leading, symbol: isOpen ? "chevron.up" : "chevron.down", weight: .semibold) { [unowned self] in
            expanded.formSymmetricDifference([collection.slug])
            render()
        }
        header.accessibilityTraits = isOpen ? [.button, .selected] : .button
        guard isOpen else { return card([header]) }
        var rows: [UIView] = [header]
        for section in collection.sections {
            // The section name is a caption over its articles; a single-section collection does not need it.
            var articles = section.articles.map(articleRow)
            if collection.sections.count > 1, !section.name.isEmpty, !articles.isEmpty {
                let box = UI.stack(.vertical, [sectionTitle(section.name)])
                box.isLayoutMarginsRelativeArrangement = true
                box.layoutMargins = UIEdgeInsets(top: 12, left: 14, bottom: 0, right: 14)
                // The caption and the first article are one card row: a line between them would tear the name off the
                // section.
                articles[0] = UI.stack(.vertical, spacing: 0, [box, articles[0]])
            }
            rows += articles
        }
        return card(rows)
    }
}

/// AI answer card: the text grows as it arrives, below it the sources and the "did this help?" question.
/// The rating stays on screen: the server has no separate route for it.
private final class AnswerCard: UIView {
    let question: String
    private unowned let screen: HomeScreen
    private let retry: () -> Void
    private let stack = UI.stack(.vertical, spacing: 10, [])
    private let text = LinkTextView(NSAttributedString(), linkColor: DS.ink)
    private var footer: UIView?
    private var phase: AnswerState.Phase?
    private let pulse: UIView

    init(question: String, screen: HomeScreen, retry: @escaping () -> Void) {
        (self.question, self.screen, self.retry) = (question, screen, retry)
        pulse = UI.dot(DS.mutedInk, pulse: true)
        super.init(frame: .zero)
        let label = UI.label(screen.strings("ai.answer.label"), .caption1, color: DS.mutedInk, lines: 1, weight: .medium)
        let asked = UI.label(question, .subheadline, weight: .semibold)
        stack.addArrangedSubview(UI.stack(.horizontal, spacing: 6, alignment: .center, [UI.icon("sparkles", 13), label, pulse, UIView()]))
        stack.addArrangedSubview(asked)
        stack.addArrangedSubview(text)
        text.onLink = { [unowned screen] in screen.open($0) }
        text.isHidden = true
        let card = UI.card(stack, padding: 14)
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)
        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: topAnchor), card.bottomAnchor.constraint(equalTo: bottomAnchor),
            card.leadingAnchor.constraint(equalTo: leadingAnchor), card.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ state: AnswerState) {
        text.attributedText = Markdown.render(state.text, font: UI.font(.subheadline), color: DS.ink, link: DS.ink)
        text.isHidden = state.text.isEmpty
        guard state.phase != phase else { return }
        phase = state.phase
        pulse.isHidden = state.phase != .streaming
        footer?.removeFromSuperview()
        footer = footer(for: state)
        if let footer {
            stack.addArrangedSubview(footer)
            screen.alignLabels(in: footer)
        }
        // VoiceOver does not read the text in pieces: the answer is announced whole when it is ready.
        if state.phase == .done { UIAccessibility.post(notification: .announcement, argument: state.text) }
    }

    private func footer(for state: AnswerState) -> UIView? {
        let strings = screen.strings
        let human = UI.button(strings("ai.answer.resolved.needHuman"), filled: false, theme: screen.theme) { [unowned self] in
            screen.openChat(nil, prefill: question)
        }
        switch state.phase {
        case .streaming: return nil
        case .noAnswer:
            return UI.stack(.vertical, spacing: 10, alignment: .leading, [UI.label(strings("ai.answer.noAnswer"), .subheadline, color: DS.mutedInk), human])
        case .failed(let retryable):
            var buttons: [UIView] = [human]
            if retryable { buttons.insert(UI.button(strings("ai.answer.retry"), filled: true, theme: screen.theme) { [unowned self] in retry() }, at: 0) }
            return UI.stack(.vertical, spacing: 10, alignment: .leading, [UI.error(strings("ai.answer.error")), UI.stack(.horizontal, spacing: 8, buttons)])
        case .done:
            var parts: [UIView] = []
            if !state.sources.isEmpty {
                parts.append(UI.label(strings("ai.answer.sources"), .caption1, color: DS.mutedInk, weight: .medium))
                parts += state.sources.map { source in
                    UI.link(source.title, color: DS.ink, style: .subheadline, underlined: true) { [unowned self] in screen.openArticle(source.slug, title: source.title) }
                }
            }
            let prompt = UI.label(strings("ai.answer.resolved.prompt"), .subheadline, color: DS.mutedInk)
            let answers = UI.stack(.horizontal, spacing: 8, [])
            let yes = UI.button(strings("ai.answer.resolved.yes"), filled: false, theme: screen.theme) { [unowned prompt, unowned answers] in
                prompt.text = strings("ai.answer.resolved.thanks")
                answers.isHidden = true
                UIAccessibility.post(notification: .announcement, argument: prompt.text)
            }
            [yes, human].forEach(answers.addArrangedSubview)
            let stack = UI.stack(.vertical, spacing: 8, alignment: .leading, parts + [prompt, answers])
            stack.setCustomSpacing(12, after: parts.last ?? prompt)
            return stack
        }
    }
}
#endif
