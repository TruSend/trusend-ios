#if canImport(UIKit)
import UIKit

/// Conversation list: preview, time, unread, resolved at the bottom. Native client spec, section 9,
/// "Conversation list". A conversation opens on the chat screen; a new one is created by the first send.
/// The list pulls down to refresh.
/// ponytail: rows lie in a stack, no reuse — the server returns at most 50 conversations.
final class ConversationListViewController: HomeScreen {
    private var inbox = SyncEngine.Inbox()
    private var shown: SyncEngine.Inbox?
    private var stuck = false
    private var failed = false

    private let bar = UI.stack(.vertical, [])

    override var bottomBar: UIView? {
        bar.isLayoutMarginsRelativeArrangement = true
        bar.layoutMargins = UIEdgeInsets(top: 8, left: 16, bottom: 8, right: 16)
        fillBar()
        return bar
    }

    private func fillBar() {
        let button = UI.button(strings("chatList.newConversation"), filled: true, theme: theme, icon: "square.and.pencil") { [unowned self] in
            openChat(inbox.isSynced ? (inbox.rows.isEmpty ? .first : .new(UUID())) : nil)
        }
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        bar.arrangedSubviews.forEach { $0.removeFromSuperview() }
        bar.addArrangedSubview(button)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = strings("home.conversations.title")
        let pull = UIRefreshControl()
        // The screen may be closed before the refresh ends.
        pull.addAction(UIAction { [core, weak pull] _ in
            Task { [weak pull] in
                await core.refreshConversations()
                pull?.endRefreshing()
            }
        }, for: .valueChanged)
        scroll.refreshControl = pull
        render()
    }

    override func viewWillAppear(_ animated: Bool) {
        shown = nil
        super.viewWillAppear(animated)
    }

    override func forgetVisitor() {
        inbox = SyncEngine.Inbox()
        if isViewLoaded { render() }
    }

    override func languageChanged() {
        super.languageChanged()
        title = strings("home.conversations.title")
        fillBar()
        shown = nil
    }

    override func refresh() {
        guard isViewLoaded else { return }
        Task {
            inbox = await core.inbox()
            render()
        }
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        shown = nil
        if isViewLoaded { render() }
    }

    private func render() {
        // The reason shows after the very first failed attempt and before the first list: exhausting the attempts
        // takes minutes, and between attempts the state flickers "connecting — waiting".
        switch core.status {
        case .waiting, .refused, .exhausted: failed = true
        default: break
        }
        if inbox.isSynced { failed = false }
        let isStuck = failed
        guard inbox != shown || isStuck != stuck else { return }
        (shown, stuck) = (inbox, isStuck)
        if !inbox.rows.isEmpty {
            replace(column, with: [card(inbox.rows.map(conversationRow))])
        } else if isStuck {
            let retry = UI.button(strings("error.retry"), filled: false, theme: theme) { [unowned self] in core.retryConnection() }
            replace(column, with: [UI.notice(symbol: "wifi.slash", title: strings("connection.disconnected"), buttons: [retry])])
        } else if inbox.isSynced {
            replace(column, with: [UI.notice(symbol: "bubble.left.and.bubble.right", title: strings("home.conversations.emptyDescription"))])
        } else {
            replace(column, with: [spinner()])
        }
    }
}
#endif
