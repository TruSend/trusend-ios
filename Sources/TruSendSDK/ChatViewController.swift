#if canImport(UIKit)
import AudioToolbox
import UIKit

extension SyncEngine {
    /// Everything the chat screen needs from sync, in one hop to the actor.
    struct ScreenState: Sendable {
        var previews: [ChatPreview] = []
        var isSynced = false
        var ownUserID: Int64?
        var events: [UpdateEnvelope] = []
        var historyExhausted = true
        var readPts: Int64 = 0
        var delivered: Int64 = 0
        var read: Int64 = 0
        var unread = 0
        var outbox: [OutgoingMessage] = []
        /// The conversation's handler and its status from `chats.previews` and `USER_STATUS_CHANGED`.
        var assignee: (userID: Int64, status: String)?
    }

    func screenState(chat: Int64?) -> ScreenState {
        let timeline = chat.flatMap { timelines[$0] }
        return ScreenState(
            previews: previews, isSynced: isSynced, ownUserID: ownUserID, events: timeline?.events ?? [],
            historyExhausted: timeline?.historyExhausted ?? true, readPts: chat.flatMap { readPts[$0] } ?? 0,
            delivered: chat.flatMap { peerDelivered[$0] } ?? 0, read: chat.flatMap { peerRead[$0] } ?? 0,
            unread: chat.map { unreadCount($0) } ?? 0, outbox: outbox, assignee: chat.flatMap { assignees[$0] })
    }
}

/// Chat screen: feed, input field, attachments, AI replies and forms. Native client spec, section 9, "Chat".
///
/// One screen per conversation. Which conversation to open is decided by the list rule: the last one if it is not
/// resolved and is less than a day old, otherwise a new one. The list and Home are separate.
final class ChatViewController: UIViewController, UICollectionViewDelegate {
    enum RowContent: Equatable {
        case message(MessageDisplay)
        /// A row state signature: when it changes, the row is redrawn.
        case plain(String)
    }

    let core: Core
    private(set) var strings: L10n
    private(set) var config: ChatConfig
    private(set) var theme: ChatTheme
    private(set) lazy var media = MediaStore(core: core)
    private(set) var feed = ChatFeed()
    var ownUserID: Int64? { state.ownUserID }
    var forms: [String: FormState] = [:]
    var transcript = TranscriptState()

    // Conversation
    var destination: OutgoingMessage.Destination?
    var chatID: Int64?
    /// The conversation from a notification. Opens only if after catch-up the server gave it to this visitor;
    /// otherwise the screen picks a conversation by its own rule.
    var pushedChatID: Int64?
    var state = SyncEngine.ScreenState()
    private var shownConfig: OrgConfig?
    private var opened = false
    /// Opened by the SDK over Home, not embedded by the app.
    private var overHome = false
    private var reloading = false
    private var reloadAgain = false

    // Feed
    private(set) var rows = ChatRows(feed: ChatFeed())
    private var contents: [ChatRow: RowContent] = [:]
    private var dataSource: UICollectionViewDiffableDataSource<Int, ChatRow>!
    private var collection: UICollectionView!
    private var swipeReply: SwipeReply?
    private var pendingSelection: IndexPath?
    private weak var selectedText: LinkTextView?
    private var unreadAfter: Int64?
    private var unreadCaptured = false
    private var didInitialScroll = false
    var stickToBottom = true
    /// The field of a card in the feed that has the keyboard: until it lets go the feed does not follow the bottom.
    weak var editedField: UIView? {
        didSet { if editedField == nil { view.setNeedsLayout() } }
    }
    private var newBelow = 0
    private var lastKnownPts: Int64 = 0
    private var loadingEarlier = false
    private var historyFailed = false
    /// The conversation was created by the first message from this screen: nothing to show above, no loading
    /// indicator.
    private var startedHere = false
    /// When the screen sent the last message: from then the feed shows "thinking" while the server is silent
    /// (`AwaitedAnswer`).
    private var awaitingSince: Date?
    private var awaitingEnd: DispatchWorkItem?
    private var readTimer: Task<Void, Never>?
    private var dwell = ReadDwell()
    /// The pts up to which the read mark is already sent: the same message is not marked twice. `-1`: "read
    /// everything" is sent; it is not sent again, while messages above `readPts` are still marked by number.
    private var readSent: Int64 = 0
    /// Rows that just appeared at the bottom of the feed: the cell fades in when it comes on screen.
    private var arrivals: [ChatRow: (style: Arrival, at: Date)] = [:]
    /// The feed is scrolling to a new row: until the scroll ends, layout does not snap it there.
    private var arriving = false
    private var arrivalEnd: DispatchWorkItem?
    /// The visitor under whom the screen read the draft (`Core.visitorEpoch`).
    private(set) lazy var visitorEpoch = core.visitorEpoch
    private lazy var inputEpoch = core.inputEpoch
    /// What the SDK itself presented over this screen: a visitor change closes exactly that, not the app's own sheet
    /// over an embedded chat.
    private weak var sdkSheet: UIViewController?
    /// The feed height toward whose bottom the scroll is now heading, and a flag that we are redirecting it.
    private var glideHeight: CGFloat = 0
    private var retargeting = false
    /// Rows from this index stay in place while the feed scrolls (`holdTrailing`).
    private var heldFrom: Int?

    // State on top of the log
    var uploads: [UploadBatch] = []
    var pending: [PendingAttachment] = []
    var replyTo: ChatMessage?
    var live: LiveAnswer?
    private var liveBaseline: Int64 = 0
    /// A reply whose final message did not arrive after `Done`: its text is shown from the stream.
    private var liveShown: String?
    private var typing: [Int64: Date] = [:]
    private var lastTypingSent = Date.distantPast
    private var typingIdle: DispatchWorkItem?
    var expanded: Set<Int64> = []
    /// The last feed message already granted "appear expanded".
    private var tail: Int64?
    var localReactions: [Int64: [String: Bool]] = [:]
    /// An offer to translate this conversation: the team writes in a language other than the interface, no answer
    /// yet.
    var offersTranslation = false
    var translating: Set<Int64> = []
    /// This screen's translation requests: closing the screen cancels them along with the wait after `429`.
    var translations: [Task<Void, Never>] = []
    /// Messages with a "Translated" mark under them: the last one in a group (`TranslationState.marks`).
    private var translationMarks: Set<Int64> = []
    var mediaRevision = 0
    var consentAsked = false
    var consentDeclined = false
    var transcriptLoadedFor: Int64?
    var transcriptRefresh: Task<Void, Never>?
    /// A trigger's message or form: the engine picks it once per chat opening.
    var opener: ProactiveOpener?
    private var openerAsked = false
    private var openerEngaged = false
    /// What the visitor's first reply will carry; empty after it.
    private var proactive: ProactiveSend?
    /// The visitor has already sent the trigger form: the pre-chat form and email card do not ask the same after it.
    var collectAnswered = false

    // Views
    let composer: ComposerView
    let picker = AttachmentPicker()
    var preview: MediaPreview?
    private let topBars = UIStackView()
    private let bottomBars = UIStackView()
    private let connectionBar = UIStackView()
    /// Room for the connection strip above the pinned message and the AI notice: the strip does not cover them, they
    /// shift below it.
    private let connectionRoom = UIView()
    private let connectionStrip = UIView()
    private let connectionLabel = UI.label(nil, .caption1, lines: 1)
    private let consentHost = UIStackView()
    private let downButton = UIButton(type: .system)
    private let downBadge = UI.label(nil, .caption2, color: DS.canvas, lines: 1, weight: .semibold, alignment: .center)
    /// The feed's place while it has no rows: indicator, "no connection" or greeting (`EmptyFeed`).
    private let placeholder = UI.stack(.vertical, alignment: .center, [])
    private var emptyFeed = EmptyFeed.none
    private var shownGreeting: [String?] = []
    private let titleLabel = UI.label(nil, .subheadline, lines: 1, weight: .semibold)
    private let titleBadge = MessageView.badge()
    private let subtitleLabel = UI.label(nil, .caption1, color: DS.mutedInk, lines: 1)
    private let titleAvatar = UIView()
    private let statusDot = UIView()
    private lazy var subtitleRow: UIStackView = {
        // A long reply time shrinks a little before being truncated.
        (subtitleLabel.adjustsFontSizeToFitWidth, subtitleLabel.minimumScaleFactor) = (true, 0.85)
        return UI.stack(.horizontal, spacing: 5, alignment: .center, [statusDot, subtitleLabel])
    }()
    private let brandingBar = UIStackView()
    private let branding = UI.label(nil, .caption1, color: DS.mutedInk.withAlphaComponent(0.7), lines: 1, alignment: .center)
    private var wasDisconnected = false
    private var observers: [NSObjectProtocol] = []
    /// A cancelled back swipe or sheet pull calls `viewWillAppear` again with no `viewDidDisappear` before it: the
    /// screen is counted in the core once.
    private var holdsConnection = false

    init(_ core: Core) {
        self.core = core
        strings = L10n(preferred: [ChatConfig.language(core.config, app: core.options.locale)])
        config = ChatConfig(core.config, language: strings.language)
        theme = ChatTheme(config: config, appTheme: core.options.theme)
        composer = ComposerView(strings: strings, theme: theme)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var aiLabel: String { strings("ai.answer.label") }
    private static var soundChoice: Bool?
    var soundOn: Bool {
        // The visitor's choice outranks the Portal setting; until they choose, `widget.soundEnabled` decides.
        get { Self.soundChoice ?? UserDefaults.standard.object(forKey: Core.soundKey) as? Bool ?? config.soundEnabled }
        set {
            Self.soundChoice = newValue
            // On disk only with storage consent, like everything the SDK keeps; without it, until the app is closed.
            if core.auth.storedConsent { UserDefaults.standard.set(newValue, forKey: Core.soundKey) }
        }
    }

    // MARK: Layout

    override func viewDidLoad() {
        super.viewDidLoad()
        _ = (visitorEpoch, inputEpoch)
        // Selector-based: removed by the system with the screen. Unlike `onChange`, it also works while the screen is
        // covered by its own full-screen preview or camera.
        NotificationCenter.default.addObserver(self, selector: #selector(visitorChanged), name: Core.visitorChanged, object: core)
        NotificationCenter.default.addObserver(self, selector: #selector(textSizeChanged), name: UIContentSizeCategory.didChangeNotification, object: nil)
        view.backgroundColor = DS.canvas
        // The interface language also sets the writing direction: Arabic is laid out right to left.
        // ponytail: before iOS 17 the direction comes from the app language; there is no way to override it for one
        // screen.
        if #available(iOS 17.0, *) { traitOverrides.layoutDirection = strings.isRightToLeft ? .rightToLeft : .leftToRight }

        var list = UICollectionLayoutListConfiguration(appearance: .plain)
        list.showsSeparators = false
        list.backgroundColor = .clear
        collection = UICollectionView(frame: .zero, collectionViewLayout: UICollectionViewCompositionalLayout.list(using: list))
        collection.backgroundColor = .clear
        collection.keyboardDismissMode = .interactive
        collection.alwaysBounceVertical = true
        collection.delegate = self
        collection.allowsSelection = false
        collection.accessibilityLabel = strings("aria.message_list")
        collection.contentInset = UIEdgeInsets(top: 8, left: 0, bottom: 16, right: 0)
        let registration = UICollectionView.CellRegistration<RowCell, ChatRow> { [unowned self] cell, _, row in
            cell.backgroundConfiguration = .clear()
            let content = view(for: row)
            alignLabels(in: content)
            // The loading row is redrawn on every percent: a transition would blur the strip.
            var crossfade = true
            if case .upload = row { crossfade = false }
            cell.host(content, insets: insets(for: row), crossfade: crossfade)
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collection) { collection, index, row in
            collection.dequeueConfiguredReusableCell(using: registration, for: index, item: row)
        }
        swipeReply = SwipeReply(collection: collection, message: { [unowned self] in incoming(at: $0) }) { [unowned self] in setReply($0) }
        let tap = UITapGestureRecognizer(target: self, action: #selector(tappedFeed))
        tap.cancelsTouchesInView = false
        collection.addGestureRecognizer(tap)

        for bars in [topBars, bottomBars, consentHost] { bars.axis = .vertical }
        connectionBar.axis = .horizontal
        connectionBar.spacing = 8
        connectionBar.alignment = .center
        // The connection strip lies over the top of the feed on the card surface, as in the widget: it does not shift
        // the feed.
        let edge = UIView()
        edge.backgroundColor = DS.border
        connectionStrip.backgroundColor = DS.card
        connectionStrip.isHidden = true
        for part in [connectionBar, edge] {
            part.translatesAutoresizingMaskIntoConstraints = false
            connectionStrip.addSubview(part)
        }
        NSLayoutConstraint.activate([
            connectionBar.topAnchor.constraint(equalTo: connectionStrip.topAnchor, constant: 4), connectionBar.bottomAnchor.constraint(equalTo: connectionStrip.bottomAnchor, constant: -4),
            connectionBar.centerXAnchor.constraint(equalTo: connectionStrip.centerXAnchor),
            connectionBar.leadingAnchor.constraint(greaterThanOrEqualTo: connectionStrip.leadingAnchor, constant: 16),
            edge.leadingAnchor.constraint(equalTo: connectionStrip.leadingAnchor), edge.trailingAnchor.constraint(equalTo: connectionStrip.trailingAnchor),
            edge.bottomAnchor.constraint(equalTo: connectionStrip.bottomAnchor), edge.heightAnchor.constraint(equalToConstant: 1),
        ])
        // "Powered by TruSend" under a line, the name in bold, like the widget footer.
        let credit = NSMutableAttributedString(string: "Powered by ")
        credit.append(NSAttributedString(string: "TruSend", attributes: [.font: UI.font(.caption1, .bold)]))
        branding.attributedText = credit
        branding.isAccessibilityElement = false
        let line = UIView()
        line.backgroundColor = DS.border
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        brandingBar.axis = .vertical
        brandingBar.spacing = 8
        brandingBar.isLayoutMarginsRelativeArrangement = true
        brandingBar.layoutMargins = UIEdgeInsets(top: 0, left: 0, bottom: 8, right: 0)
        [line, branding].forEach(brandingBar.addArrangedSubview)
        [consentHost, composer, brandingBar].forEach(bottomBars.addArrangedSubview)

        for subview in [collection!, topBars, bottomBars, placeholder, downButton, connectionStrip] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        buildDownButton()
        connectionRoom.isHidden = true
        topBars.addArrangedSubview(connectionRoom)
        // The stack gives a hidden slot height 0 with a required constraint: the equality is weaker, otherwise it
        // would flatten the strip.
        let room = connectionRoom.heightAnchor.constraint(equalTo: connectionStrip.heightAnchor)
        room.priority = .defaultHigh
        room.isActive = true
        // The strips take as much as their content needs: all the remaining space goes to the feed.
        for bars in [topBars, bottomBars] {
            let snug = bars.heightAnchor.constraint(equalToConstant: 0)
            snug.priority = .init(1)
            snug.isActive = true
        }
        NSLayoutConstraint.activate([
            topBars.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            topBars.leadingAnchor.constraint(equalTo: view.leadingAnchor), topBars.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            connectionStrip.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            connectionStrip.leadingAnchor.constraint(equalTo: view.leadingAnchor), connectionStrip.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collection.topAnchor.constraint(equalTo: topBars.bottomAnchor),
            collection.leadingAnchor.constraint(equalTo: view.leadingAnchor), collection.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collection.bottomAnchor.constraint(equalTo: bottomBars.topAnchor),
            bottomBars.leadingAnchor.constraint(equalTo: view.leadingAnchor), bottomBars.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            // The keyboard moves the input field with it; without it the bottom is the safe area.
            bottomBars.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            placeholder.centerXAnchor.constraint(equalTo: collection.centerXAnchor), placeholder.centerYAnchor.constraint(equalTo: collection.centerYAnchor),
            placeholder.leadingAnchor.constraint(greaterThanOrEqualTo: collection.leadingAnchor, constant: 24),
            placeholder.topAnchor.constraint(greaterThanOrEqualTo: collection.topAnchor, constant: 8),
            downButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -8),
            downButton.bottomAnchor.constraint(equalTo: bottomBars.topAnchor, constant: -8),
        ])

        buildHeader()
        wireComposer()
        media.onChange = { [weak self] _ in
            self?.mediaRevision += 1
            self?.render()
        }
        applyConfig()
    }

    /// The "scroll to latest" button: a circle with a border and soft shadow at the feed edge above the field, as in
    /// phone messengers. In the widget it is centered; here in the center it lands on the AI reply text, which runs
    /// full width.
    private func buildDownButton() {
        let circle = Surface(DS.canvas, radius: 18, shadow: true)
        circle.isUserInteractionEnabled = false
        let arrow = UI.icon("arrow.down", 16, color: DS.ink, weight: .medium)
        for (view, host) in [(circle as UIView, downButton as UIView), (arrow, circle)] {
            view.translatesAutoresizingMaskIntoConstraints = false
            host.addSubview(view)
        }
        downButton.accessibilityLabel = strings("chat.scrollToLatest")
        downButton.addAction(UIAction { [unowned self] _ in scrollToBottom(animated: true) }, for: .touchUpInside)
        downButton.alpha = 0
        downBadge.backgroundColor = DS.ink
        downBadge.layer.cornerRadius = 8
        downBadge.clipsToBounds = true
        downBadge.isHidden = true
        downBadge.translatesAutoresizingMaskIntoConstraints = false
        downButton.addSubview(downBadge)
        NSLayoutConstraint.activate([
            downButton.widthAnchor.constraint(equalToConstant: 44), downButton.heightAnchor.constraint(equalToConstant: 44),
            circle.centerXAnchor.constraint(equalTo: downButton.centerXAnchor), circle.centerYAnchor.constraint(equalTo: downButton.centerYAnchor),
            circle.widthAnchor.constraint(equalToConstant: 36), circle.heightAnchor.constraint(equalToConstant: 36),
            arrow.centerXAnchor.constraint(equalTo: circle.centerXAnchor), arrow.centerYAnchor.constraint(equalTo: circle.centerYAnchor),
            downBadge.centerXAnchor.constraint(equalTo: circle.trailingAnchor, constant: -3),
            downBadge.centerYAnchor.constraint(equalTo: circle.topAnchor, constant: 3),
            downBadge.heightAnchor.constraint(equalToConstant: 16), downBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: 16),
        ])
    }

    /// The header is the widget's compact header: white with a line below, avatar 32, name 14 semibold with the AI
    /// badge, status line 12.
    private func buildHeader() {
        NSLayoutConstraint.activate([titleAvatar.widthAnchor.constraint(equalToConstant: 32), titleAvatar.heightAnchor.constraint(equalToConstant: 32)])
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([statusDot.widthAnchor.constraint(equalToConstant: 6), statusDot.heightAnchor.constraint(equalToConstant: 6)])
        statusDot.layer.cornerRadius = 3
        statusDot.isAccessibilityElement = false
        subtitleRow.isHidden = true
        let labels = UI.stack(.vertical, spacing: 0, alignment: .leading, [UI.stack(.horizontal, spacing: 6, alignment: .center, [titleLabel, titleBadge]), subtitleRow])
        let header = UI.stack(.horizontal, spacing: 12, alignment: .center, [titleAvatar, labels, UIView()])
        // The header is pinned to the row start, as in the widget, not centered in the bar: the view asks for its full
        // width.
        let wide = header.widthAnchor.constraint(equalToConstant: 2000)
        wide.priority = .defaultHigh
        wide.isActive = true
        header.isAccessibilityElement = true
        header.accessibilityTraits = .header
        // The title lives in the navigation bar, outside the screen: its writing direction is set separately.
        if #available(iOS 17.0, *) { header.traitOverrides.layoutDirection = strings.isRightToLeft ? .rightToLeft : .leftToRight }
        alignLabels(in: header)
        navigationItem.titleView = header
        navigationItem.largeTitleDisplayMode = .never
        // The bar appearance is set on the screen, not the bar: in an embedded chat the app's bar outside the chat
        // stays its own.
        let bar = UINavigationBarAppearance()
        bar.configureWithOpaqueBackground()
        bar.backgroundColor = DS.card
        bar.shadowColor = DS.border
        navigationItem.standardAppearance = bar
        navigationItem.scrollEdgeAppearance = bar
        navigationItem.compactAppearance = bar
    }

    private func wireComposer() {
        composer.onSend = { [unowned self] in send($0) }
        composer.onTextChange = { [unowned self] in textChanged($0) }
        composer.onCancelReply = { [unowned self] in setReply(nil) }
        composer.onRemoveAttachment = { [unowned self] id in
            pending.removeAll { $0.id == id }
            composer.setAttachments(pending)
            composerNotice = nil
        }
        // Files may be ready when the screen is gone; the picker deletes them then.
        picker.onPick = { [weak self] in self?.attach($0, unreadable: $1) }
    }

    // MARK: Screen lifecycle

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        core.listen(self, #selector(reload), on: true)
        core.listen(self, #selector(ephemeralArrived), to: Core.ephemeral, on: true)
        if !holdsConnection {
            holdsConnection = true
            core.chatDidAppear()
            observers = [
                NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.scheduleRead()
                        // The visitor may have returned from the email with the confirmation link: reread the copy state.
                        self?.transcriptLoadedFor = nil
                        self?.loadTranscriptIfNeeded()
                    }
                },
                NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.markPlace(isOpen: true) }
                },
            ]
        }
        overHome = navigationController?.viewControllers.first is HomeScreen
        markPlace(isOpen: true)
        setUpSheet()
        // The conversation to choose takes it over: a copy left behind would come back after it is sent.
        if destination == nil, composer.text.isEmpty, let typed = core.drafts.removeValue(forKey: .first) { composer.text = typed }
        Task {
            consentAsked = await core.consentDecided
            refreshChrome()
        }
        reload()
    }

    /// Closed or killed in the middle of a conversation, the SDK opens there next time; left for another screen, it opens
    /// Home. A chat embedded by the app opens where the app puts it.
    private func markPlace(isOpen: Bool) {
        if overHome { core.inChat(isOpen) }
    }

    /// A chat presented by the SDK itself is closed with its own button; in an embedded one the app owns navigation.
    private func setUpSheet() {
        guard let navigation = navigationController, navigation.viewControllers.first === self, navigation.presentingViewController != nil else { return }
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [unowned self] _ in dismiss(animated: true) })
        navigationItem.leftBarButtonItem?.accessibilityLabel = strings("aria.close_chat")
        SheetGuard.install(on: navigation)
        if #available(iOS 17.0, *) { navigation.traitOverrides.layoutDirection = strings.isRightToLeft ? .rightToLeft : .leftToRight }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        markPlace(isOpen: !isMovingFromParent)
        // Conversation not known yet: the text waits for it as the first one's, an empty field does not erase it.
        if visitorEpoch == core.visitorEpoch, destination != nil || !composer.text.isEmpty { core.drafts[destination ?? .first] = composer.text }
        stopTyping()
        core.listen(self, #selector(reload), on: false)
        core.listen(self, #selector(ephemeralArrived), to: Core.ephemeral, on: false)
        if holdsConnection {
            holdsConnection = false
            core.chatDidDisappear()
        }
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        readTimer?.cancel()
        readTimer = nil
        translations.forEach { $0.cancel() }
        translations = []
        transcriptRefresh?.cancel()
        transcriptLoadedFor = nil
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // The keyboard and the growing input field change the feed height: the last message stays visible.
        // A field of a card in the feed outranks it: what is being typed stays above the keyboard.
        if let editedField {
            collection.layoutIfNeeded()
            if !collection.isTracking {
                collection.scrollRectToVisible(editedField.convert(editedField.bounds, to: collection).insetBy(dx: 0, dy: -40), animated: false)
            }
        } else if stickToBottom, didInitialScroll, !arriving {
            scrollToBottom(animated: false)
        }
        [topBars, bottomBars, connectionStrip].forEach(alignLabels)
        // "Powered by" hides while the keyboard is open: there is no room for a caption between field and keyboard.
        let hidesBranding = config.removeBranding || view.keyboardLayoutGuide.layoutFrame.height > view.safeAreaInsets.bottom + 1
        if brandingBar.isHidden != hidesBranding { brandingBar.isHidden = hidesBranding }
    }

    /// `UILabel` with `.natural` alignment looks at the app language, not the screen's writing direction.
    /// When the SDK language is written the other way from the app language, we align the labels ourselves.
    private func alignLabels(in view: UIView) {
        guard strings.isRightToLeft != (UIView.userInterfaceLayoutDirection(for: .unspecified) == .rightToLeft) else { return }
        if let label = view as? UILabel, label.textAlignment == .natural { label.textAlignment = strings.isRightToLeft ? .right : .left }
        view.subviews.forEach(alignLabels)
    }

    /// Rows are rebuilt with the new metrics: bold and code in a message do not grow by themselves. By notification:
    /// `traitCollectionDidChange` did not arrive here on iOS 26. The theme needs no rebuild, colors are dynamic.
    @objc private func textSizeChanged() {
        // The notification comes a moment before the views learn the new size, and card buttons are laid out by it.
        DispatchQueue.main.async { [weak self] in
            self?.contents = [:]
            self?.render()
        }
    }

    // MARK: State from the core

    @objc func reload() {
        // In the same step as the visitor change: nothing can be sent from the previous person's screen after it.
        if visitorEpoch != core.visitorEpoch { forgetVisitor() }
        guard !reloading else { return reloadAgain = true }
        reloading = true
        Task {
            repeat {
                reloadAgain = false
                let epoch = core.visitorEpoch
                // The engine still holds the previous visitor's conversations: until it is emptied the screen shows
                // nothing and picks nothing. Without a conversation a send does not leave either.
                if core.forgettingVisitor > 0 {
                    apply(SyncEngine.ScreenState())
                    continue
                }
                let engine = core.engine
                var fresh = await engine.screenState(chat: chatID)
                if destination == nil, fresh.isSynced {
                    if let pushed = pushedChatID, fresh.previews.contains(where: { $0.chatID == pushed }) {
                        (destination, chatID) = (.chat(pushed), pushed)
                    } else {
                        chooseConversation(await core.inbox().rows)
                    }
                }
                // The first message created the chat: the screen moves to the real `chatId` in one step.
                if chatID == nil, let destination, let adopted = await engine.knownChat(destination) {
                    (chatID, startedHere) = (adopted, true)
                }
                if let chatID, fresh.isSynced, !opened {
                    opened = true
                    try? await engine.loadEarlier(chatID)
                }
                if chatID != nil { fresh = await engine.screenState(chat: chatID) }
                // The visitor changed while the state was being read: it is the previous person's, and so is the
                // conversation this pass may have picked. The next pass starts clean.
                if epoch != core.visitorEpoch {
                    forgetVisitor()
                    reloadAgain = true
                    continue
                }
                apply(fresh)
            } while reloadAgain
            reloading = false
        }
    }

    /// Which conversation to open (native client spec, section 9): judged by the list rows, the snapshot together
    /// with fresher log events.
    private func chooseConversation(_ rows: [ConversationRow]) {
        if let id = ConversationRow.toContinue(rows) {
            (destination, chatID) = (.chat(id), id)
        } else {
            destination = rows.isEmpty ? .first : .new(UUID())
        }
        if let destination, let draft = core.drafts[destination], composer.text.isEmpty { composer.text = draft }
    }

    @objc private func visitorChanged() {
        if visitorEpoch != core.visitorEpoch { forgetVisitor() }
    }

    /// The visitor changed with the screen open: what the previous person typed, picked or saw does not go to the
    /// next one, and the conversation is chosen again.
    private func forgetVisitor() {
        visitorEpoch = core.visitorEpoch
        // The second step, when the engine is emptied, leaves what was typed after the first: it is the next person's.
        if inputEpoch != core.inputEpoch {
            inputEpoch = core.inputEpoch
            composer.text = ""
            composerNotice = nil
        }
        // Picked files are deleted at both steps, so their cards go at both.
        pending = []
        composer.setAttachments([])
        composer.setAttachMenu(picker.menu(strings: strings, from: self, room: UploadRules.maxCount))
        setReply(nil)
        composer.forgetReply()
        uploads = []
        (destination, chatID, pushedChatID, opened, startedHere) = (nil, nil, nil, false, false)
        (forms, collectAnswered, transcript, transcriptLoadedFor) = ([:], false, TranscriptState(), nil)
        transcriptRefresh?.cancel()
        (live, liveShown, typing, expanded, tail, localReactions) = (nil, nil, [:], [], nil, [:])
        (opener, openerAsked, openerEngaged, proactive) = (nil, false, false, nil)
        translations.forEach { $0.cancel() }
        (offersTranslation, translating, translationMarks) = (false, [], [])
        (unreadAfter, unreadCaptured, lastKnownPts, readSent, newBelow) = (nil, false, 0, 0, 0)
        // No "typing stopped" for the previous conversation over the next visitor's socket.
        typingIdle?.cancel()
        lastTypingSent = .distantPast
        // The next conversation opens like a new screen: at the first unread, without a sound for its whole history.
        (didInitialScroll, stickToBottom, historyFailed, loadingEarlier) = (false, true, false, false)
        awaitingEnd?.cancel()
        (awaitingSince, awaitingEnd) = (nil, nil)
        media.forget()
        dismissVisitorSheets()
        // The previous person's feed leaves the screen in the same step, on a hidden screen too: a redraw would
        // otherwise wait for the next event, and a screen under a sheet may never get one.
        guard isViewLoaded else { return }
        apply(SyncEngine.ScreenState())
        // The feed is empty and will open at its end: the "down" button of the previous one goes with it.
        refreshDownButton()
    }

    /// Sheets of the SDK go through here: a visitor change closes them.
    func show(_ sheet: UIViewController) {
        sdkSheet = sheet
        present(sheet, animated: true)
    }

    /// The visitor changed: the previous person's open file, article, picker with their photos and message menu do
    /// not stay on screen.
    private func dismissVisitorSheets() {
        preview = nil
        picker.generation += 1
        collection?.contextMenuInteraction?.dismissMenu()
        // From the presenting side: a share sheet opened over the preview goes away with it.
        sdkSheet?.presentingViewController?.dismiss(animated: false)
        sdkSheet = nil
    }

    private func apply(_ fresh: SyncEngine.ScreenState) {
        state = fresh
        if core.config != shownConfig { applyConfig() }
        feed = ChatFeed(events: fresh.events, ownID: fresh.ownUserID)
        // The newest message in the feed appears expanded and stays so until the person collapses it.
        // So does everything after the previous tail: an own message and its reply may enter the feed at once.
        if let last = feed.messages.last?.id, last != tail {
            let known = tail.flatMap { tail in feed.messages.firstIndex { $0.id == tail } }
            expanded.formUnion(feed.messages.suffix(known.map { feed.messages.count - $0 - 1 } ?? 1).map(\.id))
            tail = last
        }
        if !unreadCaptured, !fresh.events.isEmpty {
            unreadCaptured = true
            // Everything in a conversation started here came before the visitor's eyes.
            unreadAfter = fresh.unread > 0 && !startedHere ? fresh.readPts : nil
        }
        // The final AI message replaces the live reply.
        if let live, let last = feed.messages.last(where: { $0.senderID == live.senderID }), last.id > liveBaseline { (self.live, liveShown) = (nil, nil) }
        // A new incoming one is above everything seen: a history page does not get here.
        let arrived = feed.arrived(after: lastKnownPts, opener: opener?.text)
        if didInitialScroll, !arrived.isEmpty {
            if !stickToBottom { newBelow += arrived.count }
            if soundOn { AudioServicesPlaySystemSound(1003) }
            if let last = arrived.last {
                UIAccessibility.post(notification: .announcement, argument: strings("aria.new_message_from", name(of: last), Markdown.plain(last.text)))
            }
        }
        lastKnownPts = max(lastKnownPts, feed.messages.last?.pts ?? 0)
        render()
        // A feed shorter than the screen does not scroll, and nobody would request earlier history: the indicator
        // would spin forever. This happens for a new conversation too: the chat log starts with the first event that
        // arrived, not with the first by number.
        if collection.contentOffset.y < 240 { loadEarlier() }
        considerOpener()
        refreshChrome()
        loadTranscriptIfNeeded()
        considerTranslation()
        scheduleRead()
    }

    /// The trigger is picked once the conversation and its history are known and the triggers have arrived: whatever
    /// happens last starts the selection. Once per chat opening.
    private func considerOpener() {
        guard !openerAsked, destination != nil, state.isSynced, chatID == nil || opened, core.triggers.isLoaded else { return }
        openerAsked = true
        let empty = feed.messages.isEmpty
        Task { [epoch = core.visitorEpoch] in
            let choice = await core.triggers.choose(
                chatIsEmpty: empty, chatIsActive: !empty && !feed.isClosed,
                teamIsAvailable: config.isLoaded ? config.availability != .away : nil)
            // While selecting, the visitor may have written or a message may have arrived: the trigger's message is no
            // longer apt. Nor is it after a visitor change: it was picked for the previous person.
            guard let choice, epoch == core.visitorEpoch, feed.messages.isEmpty == empty, !state.outbox.contains(where: { $0.destination == destination }) else { return }
            switch choice.nudge.action {
            case .message(let text, _): opener = ProactiveOpener(triggerID: choice.nudge.id, text: text)
            case .collect(let fields): opener = ProactiveOpener(triggerID: choice.nudge.id, fields: fields)
            case .discussion, .other: return
            }
            render()
            proactive = core.triggers.shown(choice)
        }
    }

    /// The visitor's first reply takes the trigger snapshot: from then on retries of this send carry it, not new
    /// messages.
    func takeProactive() -> ProactiveSend? {
        core.triggers.visitorWrote()
        if let opener, !openerEngaged {
            openerEngaged = true
            core.triggers.engaged(opener.triggerID)
        }
        defer { proactive = nil }
        return proactive
    }

    private func applyConfig() {
        shownConfig = core.config
        let language = ChatConfig.language(core.config, app: core.options.locale)
        let switched = language != strings.language
        if switched { strings = L10n(preferred: [language]) }
        config = ChatConfig(core.config, language: strings.language)
        theme = ChatTheme(config: config, appTheme: core.options.theme)
        overrideUserInterfaceStyle = theme.style
        if let navigation = navigationController, navigation.viewControllers.first === self, navigation.presentingViewController != nil {
            navigation.overrideUserInterfaceStyle = theme.style
        }
        composer.apply(theme)
        composer.attachmentsEnabled = config.attachmentsEnabled
        // Attachments are off in the Portal: an image cannot be pasted from the clipboard either.
        composer.onPaste = config.attachmentsEnabled ? { [unowned self] in picker.take($0) } : nil
        composer.setAttachMenu(picker.menu(strings: strings, from: self, room: UploadRules.maxCount))
        view.tintColor = theme.accent
        brandingBar.isHidden = config.removeBranding
        contents = [:]
        guard isViewLoaded else { return }
        if switched { languageChanged() }
        render()
        refreshChrome()
    }

    /// The Portal settings arrived after the screen was created and set another language (`ChatConfig.language`):
    /// what was written once is written anew here, `render` and `refreshChrome` redraw the rest.
    private func languageChanged() {
        if #available(iOS 17.0, *) {
            traitOverrides.layoutDirection = strings.isRightToLeft ? .rightToLeft : .leftToRight
            navigationItem.titleView?.traitOverrides.layoutDirection = strings.isRightToLeft ? .rightToLeft : .leftToRight
        }
        setUpSheet()
        collection.accessibilityLabel = strings("aria.message_list")
        downButton.accessibilityLabel = strings("chat.scrollToLatest")
        shownGreeting = [nil] // equals no greeting: the empty feed is drawn again
        for part in [view, navigationItem.titleView].compactMap({ $0 }) {
            part.resetLabelSides()
            alignLabels(in: part)
        }
        // Translations made so far are into the previous language, and so is the offer to translate.
        translations.forEach { $0.cancel() }
        (translations, offersTranslation, translating) = ([], false, [])
        core.translation.forgetTexts()
        composer.setStrings(strings)
        composer.setAttachments(pending)
    }

    // MARK: Ephemeral events

    @objc private func ephemeralArrived(_ note: Notification) {
        (note.userInfo?["event"] as? UpdateEnvelope).map(ephemeral)
    }

    private func ephemeral(_ event: UpdateEnvelope) {
        guard chatID != nil, event.chatID == chatID else { return }
        let fields = event.fields
        switch event.type {
        case "TYPING":
            // The event reaches the typist too.
            guard let user = fields.int("userId"), user != ownUserID else { return }
            if fields.bool("isTyping") == true {
                typing[user] = Date().addingTimeInterval(6)
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 6_100_000_000)
                    self?.pruneTyping()
                }
            } else {
                typing[user] = nil
            }
            refreshTitle()
            render()
        case "AI_STREAM_CHUNK":
            if live == nil || fields.object("block")?.string("type") == "Started" { liveBaseline = feed.messages.last?.id ?? 0 }
            live = LiveAnswer.apply(event, to: live)
            // The reply appears whole, as a final message. If it has not arrived within 4 s after `Done`, show the
            // stream text: "Thinking…" must not hang over an already written reply.
            if let answer = live, answer.phase == .done {
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    guard let self, live == answer else { return }
                    liveShown = answer.answerID
                    render()
                }
            }
            // A failure row does not stay in the feed forever: "failed" fades after 6 s, "I'll reply shortly" after
            // 3 minutes, as in the widget.
            if let answer = live, case .failed(let retrying) = answer.phase {
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: (retrying ? 180 : 6) * 1_000_000_000)
                    guard let self, live == answer else { return }
                    live = nil
                    render()
                }
            }
            render()
        default:
            break
        }
    }

    private func pruneTyping() {
        let before = typing.count
        typing = typing.filter { $0.value > Date() }
        guard typing.count != before else { return }
        refreshTitle()
        render()
    }

    // MARK: Feed

    /// Cards under the feed in order: pre-chat form, email, conversation copy.
    private var formRows: [ChatRow] {
        // A trigger form is visible right on opening: it is the organization's question, not a reaction to a message.
        if let opener, !opener.fields.isEmpty, !collectAnswered { return [.collect] }
        let wrote = feed.messages.contains { $0.isOwn } || state.outbox.contains { $0.destination == destination }
        guard wrote else { return [] }
        if !config.preChatFields.isEmpty, !collectAnswered, !core.answeredForms.contains("prechat:\(chatID ?? 0)") { return [.prechat] }
        // The app asks for email only after the conversation ends, with the copy card (native client spec, section 9,
        // owner's decision): while the question is unresolved there is no point asking for an address. Once closed
        // with the cross, it does not return in this discussion.
        if config.emailTranscriptMode != "OFF", feed.isClosed, let discussion = feed.discussionID,
           !core.answeredForms.contains("transcript:\(discussion)") {
            return [.transcript]
        }
        return []
    }

    /// The cross of a card under the feed: the question is dismissed and the card does not return: the pre-chat
    /// form until the end of the launch in this chat, the conversation copy in this discussion, the trigger form until
    /// the screen is closed.
    func dismissForm(_ row: ChatRow) {
        switch row {
        case .collect: collectAnswered = true
        case .prechat: core.answeredForms.insert("prechat:\(chatID ?? 0)")
        case .transcript: core.answeredForms.insert("transcript:\(feed.discussionID ?? 0)")
        default: return
        }
        render()
    }

    func render() {
        guard isViewLoaded else { return }
        let outgoing = state.outbox.filter { $0.destination == destination || ($0.chatID != nil && $0.chatID == chatID) }
        let lastIsOwn = outgoing.last.map { if case .failed = $0.state { false } else { true } } ?? (feed.messages.last?.isOwn == true)
        let awaiting = AwaitedAnswer.isShown(sentAt: awaitingSince, now: Date(), aiAnswers: aiAnswers, connected: state.isSynced, lastIsOwn: lastIsOwn)
        rows = ChatRows(
            feed: feed, outbox: outgoing, uploads: uploads.map(\.id), unreadAfter: unreadAfter,
            showsLoader: chatID != nil && (historyFailed || (state.isSynced && !state.historyExhausted && !startedHere)) && !feed.messages.isEmpty,
            hasOpener: opener?.text != nil && feed.messages.isEmpty, hasStream: live != nil,
            isTyping: (config.showTypingIndicator && !typing.isEmpty) || awaiting,
            forms: (core.translation.available && !core.translation.asked && offersTranslation ? [.translation] : []) + formRows)
        // Groups are consecutive messages from one sender, as the feed assembled them; an album has one row, the
        // first.
        var groups: [[Int64]] = []
        for message in feed.messages where !message.isOwn {
            if rows.groups[message.id]?.starts == false, !groups.isEmpty { groups[groups.count - 1].append(message.id) } else { groups.append([message.id]) }
        }
        translationMarks = Set(core.translation.marks(groups).map { id in rows.albums.first { $0.value.contains(id) }?.key ?? id })

        var fresh: [ChatRow: RowContent] = [:]
        for row in rows.rows { fresh[row] = content(for: row, outgoing: outgoing) }
        // Judged by what is on screen: an emptied `contents` (a new theme, language or text size) redraws every row.
        let shown = Set(dataSource.snapshot().itemIdentifiers)
        let changed = rows.rows.filter { shown.contains($0) && contents[$0] != fresh[$0] }
        contents = fresh

        var snapshot = NSDiffableDataSourceSnapshot<Int, ChatRow>()
        snapshot.appendSections([0])
        snapshot.appendItems(rows.rows)
        snapshot.reconfigureItems(changed)

        // Reading position: at the bottom we stay at the bottom; higher up, the row under the finger does not move.
        let follows = stickToBottom && editedField == nil
        let anchor = follows ? nil : anchorRow()
        let arrivedAt = didInitialScroll && follows && view.window != nil ? markArrivals(since: dataSource.snapshot().itemIdentifiers) : nil
        let arrived = arrivedAt != nil
        dataSource.apply(snapshot, animatingDifferences: false)
        collection.layoutIfNeeded()
        if !didInitialScroll {
            guard !rows.rows.isEmpty else { return refreshEmpty() }
            didInitialScroll = true
            // Opening at the first unread.
            if let index = rows.rows.firstIndex(of: .unread) {
                collection.scrollToItem(at: IndexPath(item: index, section: 0), at: .top, animated: false)
                collection.layoutIfNeeded()
                // The unread fit on the screen: this is already the bottom of the feed, and it gets read.
                stickToBottom = isNearBottom
            } else {
                scrollToBottom(animated: false)
            }
        } else if follows {
            // The feed scrolls to a new row rather than jumping.
            let height = collection.contentSize.height
            let gap = bottomOffset - collection.contentOffset.y
            let glide = (arrived || arriving) && !UIAccessibility.isReduceMotionEnabled && gap > 1
            // A repeated render midway to the same place does not touch the scroll: a new one would cut off the old,
            // and the feed would jump.
            if !(glide && arriving && height == glideHeight) {
                (arriving, glideHeight, retargeting) = (glide, height, true)
                if let arrivedAt { heldFrom = arrivedAt + 1 }
                scrollToBottom(animated: glide)
                retargeting = false
                holdTrailing()
                arrivalEnd?.cancel()
                if glide {
                    // A scroll with nowhere to go does not report its end: the flag is also cleared on a timeout.
                    let end = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        scrollViewDidEndScrollingAnimation(collection)
                    }
                    arrivalEnd = end
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: end)
                }
            }
        } else if let anchor, let index = rows.rows.firstIndex(of: anchor.row),
                  let frame = collection.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame {
            collection.contentOffset.y = frame.minY - anchor.offset
        }
        refreshEmpty()
        refreshDownButton()
    }

    /// Marks rows that appeared before the eyes (`ArrivalRule`): the cell fades in when it comes on screen.
    /// - Returns: the index of the last row that appeared.
    private func markArrivals(since old: [ChatRow]) -> Int? {
        let fresh = ArrivalRule.arrivals(from: old, to: rows.rows) { id in feed.messages.first { $0.id == id }?.isOwn == true }
        for (row, style) in fresh where style != .still { arrivals[row] = (style, Date()) }
        return fresh.last.flatMap { rows.rows.firstIndex(of: $0.row) }
    }

    /// Cards under a new row (forms, translation offer) stay in place while the feed under them scrolls to the
    /// bottom: without this they jump down for a frame and back. The offset equals the distance the scroll still has
    /// to go. The new row then comes out from under the top edge of the cards rather than lying over them.
    private func holdTrailing() {
        guard let from = heldFrom else { return }
        let lag = arriving ? min(0, collection.contentOffset.y - bottomOffset) : 0
        let edge = collection.layoutAttributesForItem(at: IndexPath(item: from, section: 0))?.frame.minY
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for path in collection.indexPathsForVisibleItems {
            guard let cell = collection.cellForItem(at: path) else { continue }
            if path.item >= from {
                cell.transform = CGAffineTransform(translationX: 0, y: lag)
            } else if let edge, lag < 0, cell.frame.maxY > edge + lag {
                let mask = cell.layer.mask ?? CALayer()
                mask.backgroundColor = UIColor.black.cgColor
                mask.frame = CGRect(x: 0, y: 0, width: cell.bounds.width, height: max(0, edge + lag - cell.frame.minY))
                cell.layer.mask = mask
            } else {
                cell.layer.mask = nil
            }
        }
        CATransaction.commit()
        if !arriving { heldFrom = nil }
    }

    private var bottomOffset: CGFloat {
        collection.contentSize.height - collection.bounds.height + collection.adjustedContentInset.bottom
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        // A card pushed off the edge by a new row returns to its place at once and fades in.
        if let heldFrom, arriving, indexPath.item >= heldFrom, cell.window != nil {
            cell.transform = CGAffineTransform(translationX: 0, y: min(0, collection.contentOffset.y - bottomOffset))
            (cell as? RowCell)?.arrive(.fade)
        }
        guard rows.rows.indices.contains(indexPath.item), let arrival = arrivals.removeValue(forKey: rows.rows[indexPath.item]),
              Date().timeIntervalSince(arrival.at) < 1 else { return }
        (cell as? RowCell)?.arrive(arrival.style)
    }

    private func refreshEmpty() {
        // A new conversation screen has nothing to wait for. Until a conversation is picked (after catch-up), history
        // is possible.
        let isNew = destination != nil && chatID == nil
        let state = EmptyFeed.state(hasRows: !rows.rows.isEmpty, isSynced: state.isSynced, expectsHistory: !isNew, status: core.status)
        let greeting = state == .welcome ? [config.welcomeMessage, config.homeSubtitle, config.companyName, config.logoURL?.absoluteString, "\(aiAnswers)"] : []
        guard state != emptyFeed || greeting != shownGreeting else { return }
        let stripChanges = [.offline, .unavailable].contains(state) != [.offline, .unavailable].contains(emptyFeed)
        (emptyFeed, shownGreeting) = (state, greeting)
        placeholder.arrangedSubviews.forEach { $0.removeFromSuperview() }
        switch state {
        case .none: break
        case .loading:
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.accessibilityLabel = strings("aria.loading_messages")
            spinner.startAnimating()
            placeholder.addArrangedSubview(spinner)
        case .offline:
            let retry = UI.button(strings("error.retry"), filled: false, theme: theme) { [unowned self] in core.retryConnection() }
            placeholder.addArrangedSubview(UI.notice(symbol: "wifi.slash", title: strings("connection.disconnected"), buttons: [retry]))
        case .unavailable:
            placeholder.addArrangedSubview(UI.notice(symbol: "nosign", title: strings("sdk.unavailable")))
        case .welcome:
            // The same greeting as on Home: the conversation does not start with an empty screen.
            let company = config.companyName
            let title = config.welcomeMessage ?? company.map { strings("home.welcome.titleCompany", $0) } ?? strings("home.welcome.title")
            var parts: [UIView] = [
                AvatarView(size: 56, name: company ?? "", isAI: aiAnswers, image: aiAnswers ? nil : config.logoURL, bare: aiAnswers),
                UI.label(title, .headline, alignment: .center),
            ]
            if let subtitle = config.homeSubtitle { parts.append(UI.label(subtitle, .subheadline, color: DS.mutedInk, alignment: .center)) }
            let stack = UI.stack(.vertical, spacing: 6, alignment: .center, parts)
            stack.setCustomSpacing(14, after: parts[0])
            placeholder.addArrangedSubview(stack)
        }
        // The connection strip stays silent while the screen itself speaks about the connection.
        if stripChanges { refreshConnection() }
    }

    private func anchorRow() -> (row: ChatRow, offset: CGFloat)? {
        guard let index = collection.indexPathsForVisibleItems.min(), let row = dataSource.itemIdentifier(for: index),
              let frame = collection.layoutAttributesForItem(at: index)?.frame else { return nil }
        return (row, frame.minY - collection.contentOffset.y)
    }

    private var isNearBottom: Bool { collection.contentOffset.y >= bottomOffset - 80 }

    func scrollToBottom(animated: Bool) {
        stickToBottom = true
        newBelow = 0
        // Off-screen row heights are estimates: first scroll to the last row, then precisely to the bottom.
        if let last = rows.rows.indices.last {
            collection.scrollToItem(at: IndexPath(item: last, section: 0), at: .bottom, animated: animated)
        }
        if !animated { pinBottom() }
        refreshDownButton()
        scheduleRead()
    }

    private func pinBottom() {
        collection.layoutIfNeeded()
        collection.contentOffset.y = max(bottomOffset, -collection.adjustedContentInset.top)
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        // Our own new scroll, to the new bottom, cut off this one: this is not the end of the way.
        guard !retargeting else { return }
        arrivalEnd?.cancel()
        arriving = false
        if stickToBottom { pinBottom() }
        holdTrailing()
    }

    private func refreshDownButton() {
        let hidden = stickToBottom || rows.rows.isEmpty
        if hidden != (downButton.alpha == 0) {
            // The "down" button grows in and leaves rather than blinking.
            downButton.isHidden = false
            let small = CGAffineTransform(scaleX: 0.6, y: 0.6)
            if !hidden { (downButton.alpha, downButton.transform) = (0, small) }
            Motion.animate(downButton, Motion.quick) { [downButton] in (downButton.alpha, downButton.transform) = (hidden ? 0 : 1, hidden ? small : .identity) }
        }
        downBadge.isHidden = newBelow == 0
        downBadge.text = " \(newBelow) "
        downButton.accessibilityValue = newBelow > 0 ? strings.count("chat.unreadMessages", newBelow) : nil
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        // A finger took over the feed midway: release the cards, do not return to the bottom.
        arrivalEnd?.cancel()
        arriving = false
        holdTrailing()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard didInitialScroll else { return }
        holdTrailing()
        if scrollView.isDragging || scrollView.isDecelerating {
            stickToBottom = isNearBottom
            if stickToBottom { newBelow = 0 }
            refreshDownButton()
        }
        scheduleRead()
        if scrollView.contentOffset.y < 240 { loadEarlier() }
    }

    private func loadEarlier() {
        guard let chatID, !loadingEarlier, !state.historyExhausted, !historyFailed, state.isSynced else { return }
        loadingEarlier = true
        Task { [epoch = core.visitorEpoch] in
            let failed = (try? await core.engine.loadEarlier(chatID)) == nil
            // The visitor changed: the failure is the previous conversation's, the screen has been reset already.
            guard epoch == core.visitorEpoch else { return }
            (historyFailed, loadingEarlier) = (failed, false)
            reload()
        }
    }

    func retryHistory() {
        historyFailed = false
        render()
        loadEarlier()
    }

    /// Jump to a message from a quote or a pinned message.
    /// ponytail: only among loaded ones; history does not scroll back to a message above the window.
    func jump(to messageID: Int64) {
        let lead = rows.albums.first { $0.value.contains(messageID) }?.key ?? messageID
        guard let index = rows.rows.firstIndex(of: .message(lead)) else { return }
        let path = IndexPath(item: index, section: 0)
        stickToBottom = false
        collection.scrollToItem(at: path, at: .centeredVertically, animated: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            (self?.collection.cellForItem(at: path) as? RowCell)?.flash()
        }
        refreshDownButton()
    }

    /// Read means an incoming message stayed on screen for 600 ms, at least half visible (`ReadRule`), while the
    /// chat is on screen and the app is active. Each incoming message on screen is judged, each with its own timer
    /// (`ReadDwell`); `chat.read` gets the pts range of those that stayed long enough.
    private func scheduleRead() {
        readTimer?.cancel()
        readTimer = nil
        guard let chatID, state.unread > 0, view.window != nil, UIApplication.shared.applicationState == .active else { return dwell.reset() }
        let floor = max(state.readPts, readSent)
        let unread = feed.messages.filter { !$0.isOwn && $0.pts > floor }
        // There is a counter but no messages behind it in the feed (deleted, not loaded): everything is read when the
        // feed is at the bottom.
        let everything: Int64 = 0
        let seen = unread.isEmpty ? (stickToBottom && readSent == 0 ? [everything] : []) : seenIncoming(among: unread)
        let (ripe, next) = dwell.update(seen: Set(seen), now: ProcessInfo.processInfo.systemUptime)
        let pts = unread.filter { ripe.contains($0.id) }.map(\.pts)
        if let low = pts.min(), let high = pts.max() {
            readSent = high
            sendRead(chatID, low...high)
        } else if ripe.contains(everything), unread.isEmpty {
            readSent = -1
            sendRead(chatID, nil)
        }
        if let next {
            readTimer = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(next, 0.05) * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                scheduleRead()
            }
        }
    }

    /// - Parameter range: pts of the shown messages; `nil` means read everything.
    private func sendRead(_ chatID: Int64, _ range: ClosedRange<Int64>?) {
        Task { [weak self, core] in
            do {
                if let range {
                    try await core.engine.markRead(chatID, range)
                } else {
                    try await core.engine.markRead(chatID)
                    self?.readSent = 0 // from here counting goes from `ptsMax` of the response
                }
            } catch SyncError.offline {
                self?.readSent = 0 // connection lost: retry at the next check
            } catch is SyncError {
                // `success: false` (`beyond chat head`) is a client error: must not retry.
            } catch RSocketError.remote {
                // A server refusal on a live connection is not cured by a retry.
            } catch {
                self?.readSent = 0
            }
        }
    }

    /// Which unread incoming messages are visible now: the row at least half on screen; for an album, all photos.
    private func seenIncoming(among unread: [ChatMessage]) -> [Int64] {
        let top = collection.contentOffset.y + collection.adjustedContentInset.top
        let bottom = collection.contentOffset.y + collection.bounds.height - collection.adjustedContentInset.bottom
        let wanted = Set(unread.map(\.id))
        return collection.indexPathsForVisibleItems.flatMap { path -> [Int64] in
            guard case .message(let lead)? = dataSource.itemIdentifier(for: path),
                  let frame = collection.layoutAttributesForItem(at: path)?.frame,
                  ReadRule.isSeen(top: frame.minY, bottom: frame.maxY, viewportTop: top, viewportBottom: bottom) else { return [] }
            return (rows.albums[lead] ?? [lead]).filter(wanted.contains)
        }
    }

    // MARK: Row content

    private func insets(for row: ChatRow) -> UIEdgeInsets {
        switch row {
        case .message(let id):
            // Messages of one group sit tighter than neighboring groups.
            return UIEdgeInsets(top: rows.groups[id]?.starts == false ? 3 : 10, left: 12, bottom: rows.groups[id]?.ends == false ? 3 : 10, right: 12)
        case .collect, .prechat, .transcript, .rating:
            return UIEdgeInsets(top: 6, left: 16, bottom: 6, right: 16)
        default:
            return UIEdgeInsets(top: 4, left: 12, bottom: 4, right: 12)
        }
    }

    private func content(for row: ChatRow, outgoing: [OutgoingMessage]) -> RowContent {
        switch row {
        case .message(let id):
            return feed.messages.first { $0.id == id }.map { .message(display($0)) } ?? .plain("")
        case .outgoing(let id):
            return outgoing.first { $0.id == id }.map { .message(display($0)) } ?? .plain("")
        case .stream:
            return live.map { .message(display($0)) } ?? .plain("")
        case .opener:
            var display = MessageDisplay(row: .opener)
            display.text = opener?.text ?? ""
            return .message(display)
        case .date(let day): return .plain(dayTitle(day))
        case .note(let pts): return .plain(feed.notes.first { $0.pts == pts }.map(noteText) ?? "")
        case .rating(let id): return .plain("\(String(describing: feed.ratings.first { $0.discussionID == id })) \(forms["rating:\(id)"]?.revision ?? 0)")
        case .upload(let id): return .plain(uploads.first { $0.id == id }.map { "\($0.uploaded) \($0.items.map(\.progress)) \($0.hasFailure)" } ?? "")
        case .typing:
            // While the AI is answering, "typing" means it is thinking: the same row as a live reply before its text.
            guard aiAnswers else { return .plain(typingText) }
            var display = MessageDisplay(row: .typing)
            (display.isAI, display.isThinking, display.name) = (true, true, strings("agent.name.ai"))
            if config.showAgentAvatars { display.avatar = (0, display.name ?? "", nil, true) }
            return .message(display)
        case .translation: return .plain(strings.language)
        case .loader: return .plain(historyFailed ? "failed" : "loading")
        case .unread: return .plain("")
        case .collect: return .plain("\(forms["collect"]?.revision ?? 0)")
        case .prechat: return .plain("\(forms["prechat"]?.revision ?? 0)")
        case .transcript: return .plain("\(forms["transcript"]?.revision ?? 0) \(transcript) \(feed.isClosed)")
        }
    }

    private func view(for row: ChatRow) -> UIView {
        switch (row, contents[row]) {
        case (_, .message(let display)):
            return MessageView(display, screen: self)
        case (.date, .plain(let text)):
            let label = UI.label(text, .caption1, color: DS.mutedInk, lines: 1, weight: .medium)
            label.accessibilityTraits = .header
            return padded(UI.divider(label), 8)
        case (.note, .plain(let text)):
            return padded(UI.label(text, .caption1, color: DS.mutedInk, alignment: .center), 8)
        case (.unread, _):
            // The "New messages" divider: 11 pt capitals in the text color between lines.
            let label = UI.label(nil, .caption2, lines: 1)
            label.attributedText = NSAttributedString(
                string: strings("chat.newMessagesDivider").uppercased(with: strings.locale),
                attributes: [.kern: 0.3, .font: UIFontMetrics(forTextStyle: .caption2).scaledFont(for: .systemFont(ofSize: 11, weight: .semibold))])
            return padded(UI.divider(label), 6)
        case (.translation, .plain(let language)):
            // Like the widget's marker: centered in the feed, no background. One action and a way to brush it off, not
            // a question with two answers: a capsule with an outer border and a cross.
            var capsule = UIButton.Configuration.plain()
            capsule.image = Self.translateSymbol(pointSize: UIFontMetrics(forTextStyle: .caption1).scaledValue(for: 12))
            (capsule.imagePadding, capsule.cornerStyle) = (6, .capsule)
            capsule.attributedTitle = AttributedString(
                strings("translation.translateTo", strings.locale.localizedString(forLanguageCode: language) ?? language),
                attributes: AttributeContainer([.font: UI.font(.caption1, .medium)]))
            capsule.baseForegroundColor = DS.ink
            (capsule.background.strokeColor, capsule.background.strokeWidth) = (DS.border, 1)
            capsule.contentInsets = NSDirectionalEdgeInsets(top: 7, leading: 12, bottom: 7, trailing: 12)
            let accept = TouchButton(configuration: capsule, primaryAction: UIAction { [unowned self] _ in answerTranslation(true) })
            accept.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            var cross = UIButton.Configuration.plain()
            cross.image = UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .medium))
            cross.baseForegroundColor = DS.mutedInk
            let decline = UIButton(configuration: cross, primaryAction: UIAction { [unowned self] _ in answerTranslation(false) })
            decline.accessibilityLabel = strings("translation.offerDecline")
            // The finger gets 44 pt, not the 11 pt cross.
            NSLayoutConstraint.activate([decline.widthAnchor.constraint(equalToConstant: 44), decline.heightAnchor.constraint(equalToConstant: 44)])
            return bar([UI.stack(.horizontal, spacing: 0, alignment: .center, [accept, decline])], centered: true)
        case (.loader, _):
            if historyFailed {
                let retry = UI.button("\(strings("sdk.history.retry")) · \(strings("error.retry"))", filled: false, theme: theme) { [unowned self] in retryHistory() }
                retry.accessibilityLabel = strings("aria.retry_loading")
                return retry
            }
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            spinner.accessibilityLabel = strings("aria.loading_messages")
            return padded(spinner, 8)
        case (.typing, .plain(let text)):
            // "Typing" is a bubble with three dots where the future message will be, as in system messengers;
            // the header says who is typing, and VoiceOver reads it in words.
            let bubble = Bubble(DS.muted, trailing: false, joined: (false, false)).wrap(TypingDots(), NSDirectionalEdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14))
            bubble.isAccessibilityElement = true
            bubble.accessibilityLabel = text
            let row = UIStackView(arrangedSubviews: [UI.aligned(bubble, trailing: false)])
            row.isLayoutMarginsRelativeArrangement = true
            row.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 6, leading: config.showAgentAvatars ? 40 : 0, bottom: 6, trailing: 0)
            return row
        case (.upload(let id), _):
            return uploads.first { $0.id == id }.map { UploadView($0, screen: self) } ?? UIView()
        case (.rating(let id), _):
            return feed.ratings.first { $0.discussionID == id }.map { FormCards.rating($0, self) } ?? UIView()
        case (.collect, _): return FormCards.collect(opener?.fields ?? [], self)
        case (.prechat, _): return FormCards.prechat(self)
        case (.transcript, _): return FormCards.transcript(self)
        default:
            return UIView()
        }
    }

    private func padded(_ view: UIView, _ vertical: CGFloat) -> UIView {
        let box = UIView()
        view.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: box.topAnchor, constant: vertical), view.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -vertical),
            view.leadingAnchor.constraint(equalTo: box.leadingAnchor), view.trailingAnchor.constraint(equalTo: box.trailingAnchor),
        ])
        return box
    }

    // MARK: Messages

    func name(of message: ChatMessage) -> String {
        if message.isAI { return strings("agent.name.ai") }
        return message.senderName.isEmpty ? strings("agent.name.default") : message.senderName
    }

    /// The author of a quote is named as in the feed: the server has a name of its own for the AI. Its name is for a
    /// message the feed does not hold.
    func name(of reply: ChatMessage.Reply) -> String {
        if reply.senderID == ownUserID { return strings("reply.you") }
        return feed.messages.first { $0.id == reply.messageID }.map { name(of: $0) } ?? reply.senderName ?? strings("reply.unknown")
    }

    private func display(_ message: ChatMessage) -> MessageDisplay {
        let group = rows.groups[message.id] ?? ChatRows.Group()
        var display = MessageDisplay(row: .message(message.id))
        display.messageID = message.id
        display.isOwn = message.isOwn
        display.isAI = message.isAI
        display.text = core.translation.shown(message.id) ?? message.text
        // One mark per group, under the last message; the original is shown for the whole chat at once.
        let marked = translationMarks.contains(message.id)
        display.isTranslated = marked && !core.translation.showsOriginal
        display.canShowTranslation = marked && core.translation.showsOriginal
        if !message.isOwn {
            // The AI name is always visible; the agent name follows the Portal setting.
            if group.starts, config.showAgentNames || message.isAI { display.name = name(of: message) }
            if config.showAgentAvatars { display.avatar = (message.senderID, name(of: message), message.avatarVersion, group.ends) }
        }
        (display.joinsAbove, display.joinsBelow) = (!group.starts, !group.ends)
        if group.ends {
            display.time = time(message.date)
            if message.isOwn { display.delivery = message.pts <= state.read ? .read : message.pts <= state.delivered ? .delivered : .sent }
        }
        display.isEdited = message.isEdited
        // A quote inside a message follows the feed: if the message is translated, so is the quote.
        display.reply = message.reply.map { reply in
            guard let shown = core.translation.shown(reply.messageID) else { return reply }
            return ChatMessage.Reply(
                messageID: reply.messageID, pts: reply.pts, senderID: reply.senderID, senderName: reply.senderName,
                text: shown, mediaType: reply.mediaType, isDeleted: reply.isDeleted)
        }
        let album = rows.albums[message.id] ?? [message.id]
        display.media = album.compactMap { id in feed.messages.first { $0.id == id }?.mediaID }
        display.sources = message.sources
        display.cards = message.cards
        display.submittedCards = Set(feed.messages.compactMap { $0.isOwn ? $0.submittedCardID : nil })
        var reactions = message.reactions.mapValues { (count: $0.count, mine: ownUserID.map($0.contains) ?? false) }
        // The server does not send a reaction event to its author: the own reaction lives on top of the log.
        for (emoji, added) in localReactions[message.id] ?? [:] {
            var entry = reactions[emoji] ?? (0, false)
            if added, !entry.mine { entry = (entry.count + 1, true) }
            if !added, entry.mine { entry = (entry.count - 1, false) }
            reactions[emoji] = entry.count > 0 ? entry : nil
        }
        display.reactions = reactions.sorted { $0.key < $1.key }.map { MessageDisplay.Reaction(emoji: $0.key, count: $0.value.count, mine: $0.value.mine) }
        if feed.rateableAnswerID == message.id, config.aiEnabled == true, let chatID {
            display.verdict = core.verdicts.mark(AnswerVerdicts.key(chat: chatID, discussion: feed.discussionID), answer: message.id)
            display.offersHuman = config.showHumanButton && aiAnswers
        }
        display.isExpanded = expanded.contains(message.id)
        display.revision = (display.media.isEmpty ? 0 : mediaRevision) + message.cards.reduce(0) { $0 + (forms["card:\($1.cardID)"]?.revision ?? 0) }
        return display
    }

    private func display(_ draft: OutgoingMessage) -> MessageDisplay {
        var display = MessageDisplay(row: .outgoing(draft.id))
        display.isOwn = true
        display.isExpanded = true
        display.text = draft.text
        display.time = time(draft.queuedAt)
        display.media = draft.mediaID.map { [$0] } ?? []
        display.revision = display.media.isEmpty ? 0 : mediaRevision
        if let parent = draft.replyTo.flatMap({ id in feed.messages.first { $0.id == id } }) {
            display.reply = ChatMessage.Reply(
                messageID: parent.id, pts: parent.pts, senderID: parent.senderID, senderName: name(of: parent),
                text: parent.text.isEmpty ? nil : parent.text, mediaType: parent.mediaID == nil ? nil : "FILE", isDeleted: false)
        }
        switch draft.state {
        case .sending: display.delivery = .sending
        case .sent: display.delivery = .sent
        case .failed(.refused("SENSITIVE_DATA_DETECTED")): display.delivery = .failed(strings("message.failed.sensitive"))
        case .failed(.conversationLimit): display.delivery = .failed(strings("chat.error.openDialogsLimit"))
        case .failed: display.delivery = .failed(strings("message.failed.retryHint"))
        }
        return display
    }

    private func display(_ answer: LiveAnswer) -> MessageDisplay {
        var display = MessageDisplay(row: .stream)
        display.isAI = true
        display.name = strings("agent.name.ai")
        if config.showAgentAvatars { display.avatar = (answer.senderID, display.name ?? "", nil, true) }
        // The AI reply appears whole: while it is being written the feed shows "Thinking…", not word-by-word text.
        if case .failed(let retrying) = answer.phase {
            display.notice = strings(retrying ? "ai.answer.retrying" : "ai.answer.error")
        } else if liveShown == answer.answerID {
            (display.text, display.sources) = (answer.text, answer.sources)
        } else {
            display.isThinking = true
        }
        return display
    }

    func failureMenu(for display: MessageDisplay) -> UIMenu {
        guard case .outgoing(let id) = display.row, case .failed(let reason) = display.delivery else { return UIMenu(children: []) }
        return UIMenu(title: reason, children: [
            UIAction(title: strings("message.retrySending"), image: UIImage(systemName: "arrow.clockwise")) { [unowned self] _ in
                Task { await core.engine.retry(id) }
                core.retryConnection()
            },
            UIAction(title: strings("message.deleteMessage"), image: UIImage(systemName: "trash"), attributes: .destructive) { [unowned self] _ in
                Task { await core.engine.discard(id) }
            },
        ])
    }

    private var typingText: String {
        let names = typing.keys.sorted().compactMap { feed.senders[$0]?.name }.filter { !$0.isEmpty }
        switch names.count {
        case 0: return strings("agent.typing")
        case 1: return strings("typing.single", names[0])
        default: return strings("typing.two", names[0], names[1])
        }
    }

    private func noteText(_ note: SystemNote) -> String {
        switch note.kind {
        case .assigned(let id, let name):
            let known = name ?? id.flatMap { feed.senders[$0]?.name }.flatMap { $0.isEmpty ? nil : $0 }
            return known.map { strings("discussion.assigned.subtitle", $0) } ?? strings("discussion.assigned.simple_default")
        case .aiResumed: return strings("ai.handoff.backToAi")
        case .resolved: return strings("thread.resolved")
        case .closed: return strings("thread.closed")
        case .handoff:
            // Reply time follows team availability. The handoff reason is not stated.
            // ponytail: availability is the current one, not as of the event: the log does not have it.
            let reply = replyTime
            switch config.availability {
            case .online: return reply.map { strings("handoff.online.replyTime", $0) } ?? strings("discussion.assigned.simple_default")
            case .inHours: return reply.map { strings("handoff.inHours", $0) } ?? strings("handoff.inHours.default")
            case .away: return strings("handoff.away")
            }
        }
    }

    /// "in a few minutes": only if the Portal allowed showing the reply time.
    private var replyTime: String? {
        guard config.showReplyTime, let value = config.replyTimeValue else { return nil }
        let text = strings("home.replyTime.\(value.lowercased())")
        return text.hasPrefix("home.") ? nil : text
    }

    // MARK: Dates

    func time(_ date: Date) -> String {
        let formatter = DateFormatter()
        (formatter.locale, formatter.timeStyle, formatter.dateStyle) = (strings.locale, .short, .none)
        return formatter.string(from: date)
    }

    func day(_ date: Date) -> String {
        let formatter = DateFormatter()
        (formatter.locale, formatter.dateStyle, formatter.timeStyle) = (strings.locale, .medium, .none)
        return formatter.string(from: date)
    }

    func dateTime(_ date: Date) -> String { "\(day(date)), \(time(date))" }

    private func dayTitle(_ day: Date) -> String {
        if Calendar.current.isDateInToday(day) { return strings("time.today") }
        if Calendar.current.isDateInYesterday(day) { return strings("time.yesterday") }
        return self.day(day)
    }

    // MARK: Header and strips

    func avatarURL(_ userID: Int64, _ version: Int?) -> URL? {
        guard let version else { return nil }
        var url = URLComponents(url: core.api.baseURL.appendingPathComponent("/public/sdk/avatar/\(userID)"), resolvingAgainstBaseURL: false)
        url?.queryItems = [URLQueryItem(name: "appId", value: core.appID), URLQueryItem(name: "v", value: "\(version)")]
        return url?.url
    }

    private var aiAnswers: Bool { config.aiEnabled == true && !config.aiPaused && !feed.teamIsAnswering }

    /// Header: who is replying and in what state. Also updates on typing, so it does not touch the menu and strips.
    private func refreshTitle() {
        guard isViewLoaded else { return }
        // AI under its own name, otherwise the organization: a person's name is by their messages, in the header their
        // face is next to the logo.
        let company = config.companyName ?? strings("chat.title")
        titleLabel.text = aiAnswers ? strings("agent.name.ai") : company
        // The handler status is valid while the handler is the same as in the log: the `chats.previews` row may lag.
        let assignee = state.assignee.flatMap { $0.userID == feed.assigneeID ? $0.status : nil }
        let status = HeaderStatus.resolve(
            aiAnswers: aiAnswers, humanTyping: config.showTypingIndicator && !typing.isEmpty,
            ending: feed.ending, availability: config.availability,
            operatorStatus: assignee, alwaysOnline: config.alwaysOnline)
        var subtitle: String?
        var dot: UIColor?
        switch status {
        case .ai: subtitle = strings("ai.status.subtitle")
        case .typing: (subtitle, dot) = (strings("agent.typing"), DS.online)
        case .resolved: subtitle = strings("thread.resolved")
        case .closed: subtitle = strings("thread.closed")
        case .online:
            // With a reply time, "Online" is said by the green dot: both phrases do not fit on one header line.
            (subtitle, dot) = (replyTime.map { strings("home.replyTime", $0) } ?? strings("thread.online"), DS.online)
        case .inHours:
            // The team is in working hours but not at the screen: the reply time, and after a handoff without one,
            // "waiting for the team".
            (subtitle, dot) = (replyTime.map { strings("home.replyTime", $0) } ?? (feed.teamIsAnswering ? strings("thread.waiting") : nil), DS.warning)
        // "We'll be back…" is about a closed organization: an agent who stepped away in working hours has no such
        // time.
        case .away: (subtitle, dot) = ((config.availability == .away ? config.nextOpenAt.map(strings.backAt) : nil) ?? strings("connection.offline"), DS.offline)
        }
        if !config.isLoaded { subtitle = nil }
        // A state change in the header ("Online" → "typing") cross-fades rather than blinks.
        if subtitleLabel.text != subtitle, subtitleRow.window != nil, let header = navigationItem.titleView {
            UIView.transition(with: header, duration: Motion.quick, options: [.transitionCrossDissolve, .allowUserInteraction], animations: nil)
        }
        subtitleLabel.text = subtitle
        subtitleRow.isHidden = subtitle == nil
        statusDot.isHidden = dot == nil
        statusDot.backgroundColor = dot
        statusDot.layer.removeAnimation(forKey: "pulse")
        if status == .typing, !UIAccessibility.isReduceMotionEnabled {
            let pulse = CABasicAnimation(keyPath: "opacity")
            (pulse.fromValue, pulse.toValue, pulse.duration, pulse.autoreverses, pulse.repeatCount) = (1, 0.35, 0.9, true, .infinity)
            statusDot.layer.add(pulse, forKey: "pulse")
        }
        titleAvatar.subviews.forEach { $0.removeFromSuperview() }
        titleAvatar.addSubview(AvatarView(size: 32, name: company, isAI: aiAnswers, image: aiAnswers ? nil : config.logoURL, bare: aiAnswers))
        // An assigned agent is a small avatar over the logo, as in the widget header. The name is known once they have
        // written.
        if !aiAnswers, config.showAgentAvatars, let id = feed.assigneeID, let agent = feed.senders[id] {
            let face = AvatarView(size: 18, name: agent.name, isAI: false, image: avatarURL(id, agent.avatarVersion))
            let ring = Surface(DS.card, border: nil, radius: 11).wrap(face, NSDirectionalEdgeInsets(top: 2, leading: 2, bottom: 2, trailing: 2))
            ring.frame = CGRect(x: 16, y: 14, width: 22, height: 22)
            titleAvatar.addSubview(ring)
        }
        titleBadge.isHidden = !aiAnswers
        // VoiceOver does not see the dot: "Online" is said to it in words.
        let spoken = status == .online && replyTime != nil ? strings("thread.online") : nil
        navigationItem.titleView?.accessibilityLabel = [titleLabel.text, spoken, subtitle].compactMap { $0 }.joined(separator: ", ")
    }

    func refreshChrome() {
        guard isViewLoaded else { return }
        refreshTitle()
        if navigationItem.rightBarButtonItem == nil {
            // One button for the whole screen, items are built on opening: otherwise the reply stream,
            // recreating the button on every chunk, would close an open menu.
            let items = UIDeferredMenuElement.uncached { [weak self] done in done(self?.menuActions() ?? []) }
            navigationItem.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "ellipsis"), menu: UIMenu(children: [items]))
        }
        navigationItem.rightBarButtonItem?.accessibilityLabel = strings("common.settings")

        // Strips above the feed: AI notice, pinned message, translation offer.
        topBars.arrangedSubviews.filter { $0 !== connectionRoom }.forEach { $0.removeFromSuperview() }
        if config.aiEnabled == true, config.disclosureIsProminent {
            // The AI notice is a line on the feed background, without a backing.
            topBars.addArrangedSubview(bar([UI.icon("sparkles"), UI.label(strings("ai.disclosure.header"), .caption1, color: DS.mutedInk)], centered: true))
        }
        if let pinned = feed.pinnedMessageID.flatMap({ id in feed.messages.first { $0.id == id } }) {
            let preview = pinned.text.isEmpty ? strings("reply.attachment") : Markdown.plain(shownText(pinned))
            let title = UI.label(nil, .caption1, color: DS.mutedInk, lines: 1, weight: .semibold)
            title.attributedText = NSAttributedString(string: strings("pinned.message").uppercased(with: strings.locale), attributes: [.kern: 0.3])
            let labels = UI.stack(.vertical, spacing: 2, [title, UI.label(preview, .subheadline, lines: 2)])
            let row = bar([UI.icon("pin", 16), labels], centered: false, top: true)
            let tap = UIControl()
            tap.addAction(UIAction { [unowned self] _ in jump(to: pinned.id) }, for: .touchUpInside)
            tap.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(tap)
            NSLayoutConstraint.activate([
                tap.topAnchor.constraint(equalTo: row.topAnchor), tap.bottomAnchor.constraint(equalTo: row.bottomAnchor),
                tap.leadingAnchor.constraint(equalTo: row.leadingAnchor), tap.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            ])
            tap.isAccessibilityElement = true
            tap.accessibilityTraits = .button
            tap.accessibilityLabel = "\(strings("pinned.message")): \(preview). \(strings("reply.scrollToMessage"))"
            topBars.addArrangedSubview(row)
        }

        refreshConnection()
        refreshConsent()
        // "Message the team" when a person is replying: both without AI in the organization and after a handoff.
        composer.setPlaceholder(strings(aiAnswers || !config.isLoaded ? "chat.input.placeholder" : "chat.input.placeholder.team"))
    }

    /// A strip above the feed. Centered: a line without a backing (AI notice);
    /// otherwise a bordered card, like the widget's `Alert`: pinned message, translation offer.
    private func bar(_ views: [UIView], centered: Bool, top: Bool = false) -> UIView {
        let row = UI.stack(.horizontal, spacing: 8, alignment: top ? .top : .center, views)
        let box = UIView()
        let content: UIView = centered ? row : Surface(DS.card).wrap(row, NSDirectionalEdgeInsets(top: top ? 10 : 4, leading: 12, bottom: top ? 10 : 4, trailing: 12))
        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: box.topAnchor, constant: 8), content.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: centered ? -4 : 0),
            centered ? content.centerXAnchor.constraint(equalTo: box.centerXAnchor) : content.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            centered ? content.leadingAnchor.constraint(greaterThanOrEqualTo: box.leadingAnchor, constant: 16) : content.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
        ])
        return box
    }

    /// Translation glyph: `translate` is not on all systems since iOS 15, the fallback is a globe.
    private static func translateSymbol(pointSize: CGFloat?) -> UIImage? {
        let configuration = pointSize.map { UIImage.SymbolConfiguration(pointSize: $0, weight: .medium) }
        return UIImage(systemName: "translate", withConfiguration: configuration) ?? UIImage(systemName: "globe", withConfiguration: configuration)
    }

    private func menuActions() -> [UIAction] {
        var actions = [
            UIAction(title: strings("settings.sound"), image: UIImage(systemName: soundOn ? "speaker.wave.2" : "speaker.slash"), state: soundOn ? .on : .off) { [unowned self] _ in
                soundOn.toggle()
                refreshChrome()
            },
        ]
        // "Talk to a person": while the AI is replying, the conversation is not finished and there is a reply to
        // attach the handoff to.
        if aiAnswers, let answer = feed.answerToEscalateID {
            actions.insert(UIAction(title: strings("ai.answer.resolved.needHuman"), image: UIImage(systemName: "person")) { [unowned self] _ in askForHuman(answer) }, at: 0)
        }
        // The answer to the translation offer is changed here: a checkmarked item, like "Sound". Visible while the
        // offer hangs or an answer is already given.
        if core.translation.showsSwitch(offered: offersTranslation) {
            let on = core.translation.isOn
            actions.append(UIAction(title: strings("translation.menu"), image: Self.translateSymbol(pointSize: nil), state: on ? .on : .off) { [unowned self] _ in
                answerTranslation(!on)
            })
        }
        if config.consentBanner != nil, consentAsked, !consentDeclined {
            actions.append(UIAction(title: strings("consent.withdraw"), image: UIImage(systemName: "hand.raised")) { [unowned self] _ in decideConsent(false) })
        }
        return actions
    }

    /// The connection strip and the sign-in refusal line above the input field. The field is not blocked by them.
    private func refreshConnection() {
        connectionBar.arrangedSubviews.forEach { $0.removeFromSuperview() }
        var notice: String?
        var icon: String?
        switch core.status {
        case .waiting where emptyFeed == .offline, .exhausted where emptyFeed == .offline:
            // The middle of the screen speaks about the connection: a second caption and indicator are not needed.
            wasDisconnected = true
        case .waiting:
            wasDisconnected = true
            connectionLabel.text = strings("connection.reconnecting")
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.color = DS.mutedInk
            spinner.transform = CGAffineTransform(scaleX: 0.6, y: 0.6)
            spinner.startAnimating()
            connectionBar.addArrangedSubview(spinner)
            connectionBar.addArrangedSubview(connectionLabel)
        case .exhausted:
            wasDisconnected = true
            connectionLabel.text = strings("connection.error")
            let retry = UI.link(strings("error.retry"), color: DS.ink, underlined: true) { [unowned self] in core.retryConnection() }
            retry.setContentHuggingPriority(.required, for: .horizontal)
            retry.setContentCompressionResistancePriority(.required, for: .horizontal)
            connectionBar.addArrangedSubview(UI.dot(DS.destructive))
            connectionBar.addArrangedSubview(connectionLabel)
            connectionBar.addArrangedSubview(retry)
        case .refused(.signInRequired):
            notice = strings("sdk.signInRequired")
            icon = "rectangle.portrait.and.arrow.right"
        case .refused where emptyFeed == .unavailable:
            break
        case .refused:
            notice = strings("sdk.unavailable")
            icon = "nosign"
        case .open where wasDisconnected:
            wasDisconnected = false
            connectionLabel.text = strings("connection.back_online")
            connectionBar.addArrangedSubview(UI.dot(DS.online))
            connectionBar.addArrangedSubview(connectionLabel)
            UIAccessibility.post(notification: .announcement, argument: connectionLabel.text)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                self?.refreshChrome()
            }
        default:
            break
        }
        // The connection strip fades in and out over the feed.
        let shown = !connectionBar.arrangedSubviews.isEmpty
        if shown != (connectionStrip.alpha == 1 && !connectionStrip.isHidden) {
            connectionStrip.isHidden = false
            if shown { connectionStrip.alpha = 0 }
            Motion.animate(connectionStrip, Motion.quick) { [connectionStrip] in connectionStrip.alpha = shown ? 1 : 0 }
        }
        // The strip does not shift the feed while there is nothing else above it.
        let makesRoom = shown && topBars.arrangedSubviews.count > 1
        if connectionRoom.isHidden == makesRoom { connectionRoom.isHidden = !makesRoom }
        if composerNotice == nil { composer.setNotice(notice, icon: icon) }
    }

    /// Attachment error above the field: lives until the visitor changes the selection.
    var composerNotice: String? {
        didSet { composer.setNotice(composerNotice, isError: true) }
    }

    private func refreshConsent() {
        consentHost.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let banner = config.consentBanner, !consentAsked || consentDeclined else { return }
        consentHost.addArrangedSubview(FormCards.consent(self, text: banner.text, policy: banner.policy, declined: consentDeclined))
    }

    // MARK: Message menu

    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        guard case .message(let id)? = dataSource.itemIdentifier(for: indexPath), let message = feed.messages.first(where: { $0.id == id }) else { return nil }
        // While text is being selected in a message, a long press belongs to the selection.
        if selectedText?.isFirstResponder == true, messageView(at: indexPath)?.textView === selectedText { return nil }
        return UIContextMenuConfiguration(identifier: indexPath as NSIndexPath, previewProvider: nil) { [unowned self] _ in
            var items: [UIMenuElement] = []
            if !message.isOwn {
                // A panel of five reactions on incoming messages, in one row; the own reaction is marked.
                if #available(iOS 17.0, *) {
                    items.append(UIMenu(options: [.displayInline, .displayAsPalette], children: Self.quickReactions.map { emoji in
                        UIAction(title: strings("reactions.reactWith", emoji), image: Self.image(of: emoji), state: hasReacted(emoji, to: message) ? .on : .off) { [unowned self] _ in
                            toggleReaction(emoji, on: id)
                        }
                    }))
                } else {
                    // ponytail: no palette before iOS 17; the five reactions go in two rows (iOS 16) or as a list (iOS
                    // 15).
                    let reactions = UIMenu(options: .displayInline, children: Self.quickReactions.map { emoji in
                        UIAction(title: emoji) { [unowned self] _ in toggleReaction(emoji, on: id) }
                    })
                    if #available(iOS 16.0, *) { reactions.preferredElementSize = .small }
                    items.append(reactions)
                }
                items.append(UIAction(title: strings("sdk.reply"), image: UIImage(systemName: "arrowshape.turn.up.left")) { [unowned self] _ in setReply(message) })
            }
            if !message.text.isEmpty {
                items.append(UIAction(title: strings("message.copy"), image: UIImage(systemName: "doc.on.doc")) { [unowned self] _ in copy(message.text) })
                // Part of the text: selection turns on in the message itself once the menu closes.
                items.append(UIAction(title: strings("sdk.selectText"), image: UIImage(systemName: "text.cursor")) { [unowned self] _ in pendingSelection = indexPath })
            }
            return UIMenu(children: items)
        }
    }

    func collectionView(_ collectionView: UICollectionView, willEndContextMenuInteraction configuration: UIContextMenuConfiguration, animator: UIContextMenuInteractionAnimating?) {
        guard let path = pendingSelection else { return }
        pendingSelection = nil
        let select = { [weak self] in
            guard let self, let text = messageView(at: path)?.textView else { return }
            selectedText = text
            text.beginSelection()
        }
        if let animator { animator.addCompletion(select) } else { select() }
    }

    private func messageView(at path: IndexPath) -> MessageView? { (collection.cellForItem(at: path) as? RowCell)?.hosted as? MessageView }

    /// A tap off the text with a selection clears it.
    @objc private func tappedFeed(_ tap: UITapGestureRecognizer) {
        guard let text = selectedText, text.isFirstResponder, !text.bounds.contains(tap.location(in: text)) else { return }
        _ = text.resignFirstResponder()
    }

    func collectionView(_ collectionView: UICollectionView, previewForHighlightingContextMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        bubblePreview(configuration)
    }

    func collectionView(_ collectionView: UICollectionView, previewForDismissingContextMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        bubblePreview(configuration)
    }

    /// The menu lifts the bubble, not the full-width row: name, avatar and time stay in the feed.
    private func bubblePreview(_ configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        guard let path = configuration.identifier as? IndexPath, let message = messageView(at: path),
              let bubble = message.bubbleView, bubble.window != nil else { return nil }
        let parameters = UIPreviewParameters()
        // The preview backing is the bubble's own color; an AI reply has no bubble, the text is lifted on the feed
        // color with padding.
        parameters.backgroundColor = message.bubbleOutline?.fill ?? DS.canvas
        parameters.visiblePath = message.bubbleOutline?.path ?? UIBezierPath(roundedRect: bubble.bounds.insetBy(dx: -12, dy: -8), cornerRadius: DS.Radius.bubble)
        return UITargetedPreview(view: bubble, parameters: parameters)
    }

    private static func image(of emoji: String) -> UIImage {
        let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 24)]
        let size = (emoji as NSString).size(withAttributes: attributes)
        return UIGraphicsImageRenderer(size: size).image { _ in (emoji as NSString).draw(at: .zero, withAttributes: attributes) }.withRenderingMode(.alwaysOriginal)
    }

    /// The row's incoming message: it is replied to by swipe.
    private func incoming(at path: IndexPath) -> ChatMessage? {
        guard case .message(let id)? = dataSource.itemIdentifier(for: path) else { return nil }
        return feed.messages.first { $0.id == id && !$0.isOwn }
    }

    func reply(toMessage id: Int64) {
        if let message = feed.messages.first(where: { $0.id == id }) { setReply(message) }
    }

    func copy(_ text: String) {
        UIPasteboard.general.string = text
        UIAccessibility.post(notification: .announcement, argument: strings("message.copied"))
    }

    static let quickReactions = ["👍", "❤️", "😊", "🔥", "👏"]

    // MARK: Input

    /// Message text where it is quoted: with translation on, the translation if it is already there.
    func shownText(_ message: ChatMessage) -> String { core.translation.shown(message.id) ?? message.text }

    func setReply(_ message: ChatMessage?) {
        // A menu or swipe that began before a visitor change still holds the previous person's message.
        let message = message.flatMap { held in feed.messages.contains { $0.id == held.id } ? held : nil }
        replyTo = message
        composer.setReply(
            author: message.map { $0.isOwn ? strings("reply.you") : name(of: $0) },
            snippet: message.map { $0.text.isEmpty ? strings("reply.attachment") : Markdown.plain(shownText($0)) })
        if message != nil { composer.focus() }
    }

    /// "Typing" for the agent: start at most once every 3 s; stop on an empty field, 3 s of silence, send and leaving
    /// the screen, as in the web widget. Without the stop the agent's indicator would hang until its own timer.
    private func textChanged(_ text: String) {
        typingIdle?.cancel()
        guard let chatID, !text.isEmpty else { return stopTyping() }
        if Date().timeIntervalSince(lastTypingSent) > 3 {
            lastTypingSent = Date()
            core.signal("chat.typing.start", ["chatId": chatID])
        }
        let idle = DispatchWorkItem { [weak self] in self?.stopTyping() }
        typingIdle = idle
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: idle)
    }

    private func stopTyping() {
        typingIdle?.cancel()
        guard let chatID, lastTypingSent != .distantPast else { return }
        lastTypingSent = .distantPast
        core.signal("chat.typing.stop", ["chatId": chatID])
    }

    private func send(_ text: String) {
        // Conversation not known yet: sign-in refused or no network. Text stays in the field, the token is requested
        // again.
        guard let destination else { return core.retryConnection() }
        composerNotice = nil
        if !pending.isEmpty {
            let batch = UploadBatch(items: pending.map { UploadBatch.Item(attachment: $0) }, caption: text, replyTo: replyTo?.id, proactive: takeProactive())
            uploads.append(batch)
            pending = []
            composer.setAttachments([])
            startUpload(batch.id)
        } else {
            post(text, to: destination, replyTo: replyTo?.id, proactive: takeProactive())
        }
        stopTyping()
        composer.text = ""
        core.drafts[destination] = nil
        setReply(nil)
        if soundOn { AudioServicesPlaySystemSound(1004) }
        stickToBottom = true
        render()
    }

    /// All sends from the screen go through here: from now on the feed shows "thinking" if the AI will answer
    /// (`AwaitedAnswer`).
    func post(
        _ text: String, to destination: OutgoingMessage.Destination,
        replyTo: Int64? = nil, mediaID: Int64? = nil, proactive: ProactiveSend? = nil
    ) {
        core.send(text, to: destination, replyTo: replyTo, mediaID: mediaID, proactive: proactive)
        awaitingSince = Date()
        // When the limit expires the row goes away by itself: the redraw removes it.
        awaitingEnd?.cancel()
        let end = DispatchWorkItem { [weak self] in self?.render() }
        awaitingEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + AwaitedAnswer.limit, execute: end)
    }

    /// The source article opens as a sheet over the chat: the conversation stays under it.
    func openArticle(_ slug: String, title: String) {
        let sheet = UINavigationController(rootViewController: ArticleSheet(slug: slug, title: title, screen: self))
        sheet.overrideUserInterfaceStyle = theme.style
        SheetGuard.install(on: sheet)
        if let page = sheet.sheetPresentationController {
            (page.detents, page.prefersGrabberVisible) = ([.medium(), .large()], true)
        }
        show(sheet)
    }

    func open(_ url: URL) { core.open(url) }
}
#endif
