import Foundation
import Network
#if canImport(UIKit)
import UIKit
#endif

/// Everything under the screens: sign-in, connection, synchronization and how they tie into the app lifecycle.
@MainActor
final class Core {
    static let gateway = URL(string: "wss://gateway.trusend.ai/rsocket")!

    let appID: String
    let options: TruSend.Options
    let engine: SyncEngine
    let triggers: TriggerEngine
    private let log: Log
    /// This organization's: after another `configure` the log has the next one's.
    private let reports: ErrorReports?
    let api: PublicAPI
    let auth: Authenticator
    let device: PushDevice
    private let supervisor: ConnectionSupervisor
    private let makeTransport: @Sendable () -> any WebSocketTransport
    private let now: @Sendable () -> Date
    private let reconcileTimeout: TimeInterval
    /// Commands run strictly in order: "close, switch visitor, open" must not be interleaved.
    private let commands: AsyncStream<@Sendable () async -> Void>.Continuation
    private let pathMonitor = NWPathMonitor()
    private var tasks: [Task<Void, Never>] = []
    private var observers: [NSObjectProtocol] = []

    private(set) var config: OrgConfig?
    private(set) var status = ConnectionSupervisor.Status.idle
    private(set) var unreadCount = 0
    /// Posted on every change a screen draws: the journal, the outbox, the connection state. A notification, not a
    /// single slot: an embedded chat and an SDK sheet above it are both on screen.
    static let changed = Notification.Name("ai.trusend.sdk.changed")
    /// Events without a journal for the open screen: typing, the AI answer stream, attachment processing.
    /// A typing or answer-stream event, in `userInfo["event"]`. A notification, not a slot: a chat embedded in the
    /// app's screen and one opened over it both listen.
    static let ephemeral = Notification.Name("ai.trusend.sdk.ephemeral")
    /// Unfinished text per conversation. Lives until the end of the launch: visitor text is not written to disk.
    var drafts: [OutgoingMessage.Destination: String] = [:]
    /// Forms the visitor has already answered in this launch: not shown a second time.
    var answeredForms: Set<String> = []
    /// Grows on visitor change: the open screen learns from it that what is typed in the field is now someone else's.
    private(set) var visitorEpoch = 0
    /// Above zero while the engine still holds the previous visitor's conversations: from the switch until the engine
    /// is emptied. A counter, since two switches may overlap.
    private(set) var forgettingVisitor = 0
    /// Grows only in the first step of a visitor change: what the next person types before the engine is emptied
    /// stays theirs.
    private(set) var inputEpoch = 0
    /// Anonymous access is off, and the chat asks to sign in, promising to keep the text. Not the status itself: a new
    /// attempt asks for the token again while the promise is still on screen.
    private var isSignInRequired = false
    /// `visitorId` this visitor's article ratings go with, set by the first of them; see `feedbackVisitor`.
    var ratingVisitor: UUID?
    /// Posted in the same step as a visitor change and again once the engine is emptied. Screens listen for their
    /// whole life, hidden ones too.
    static let visitorChanged = Notification.Name("ai.trusend.sdk.visitorChanged")
    /// Takes the SDK's delivered notifications out of Notification Center. Set by the facade: a test process has none.
    var hideNotifications: @MainActor () -> Void = {}
    private var visibleChats = 0
    private var inForeground = true
    private(set) var appContext = AppContext.current()

    convenience init?(appID: String, options: TruSend.Options, log: Log, bundleID: String? = Bundle.main.bundleIdentifier) {
        guard let origin = bundleID.flatMap({ AppHost.origin(bundleID: $0) }) else {
            log(.error, "configure: the app has no bundle ID, cannot build the app origin")
            return nil
        }
        let session = PublicAPI.makeSession()
        log.reports = ErrorReports(appID: appID, session: session)
        let api = PublicAPI(baseURL: PublicAPI.production, origin: origin, session: session, report: { log.report($0) })
        let gateway = Core.gateway
        self.init(
            appID: appID, options: options, log: log, api: api, auth: Authenticator(appID: appID, api: api, secrets: KeychainStore(appID: appID), preferences: DefaultsStore(appID: appID)),
            bundleID: bundleID ?? "", makeTransport: { URLSessionWebSocketTransport(url: gateway, origin: origin, session: session) })
    }

    /// Backend, storage, transport and clock are injected: tests pass fakes.
    init(
        appID: String, options: TruSend.Options, log: Log, api: PublicAPI, auth: Authenticator,
        bundleID: String = Bundle.main.bundleIdentifier ?? "", environment: String = APNsEnvironment.current,
        now: @escaping @Sendable () -> Date = { Date() }, reconcileTimeout: TimeInterval = 10,
        makeTransport: @escaping @Sendable () -> any WebSocketTransport
    ) {
        let supervisor = ConnectionSupervisor(token: { try await auth.token(fresh: $0) }, makeTransport: makeTransport)
        let engine = SyncEngine(report: { log.report($0) })
        let (queue, commands) = AsyncStream.makeStream(of: (@Sendable () async -> Void).self)
        (self.appID, self.options, self.log, self.api, self.auth) = (appID, options, log, api, auth)
        reports = log.reports
        (self.supervisor, self.engine, self.commands) = (supervisor, engine, commands)
        (self.makeTransport, self.now, self.reconcileTimeout) = (makeTransport, now, reconcileTimeout)
        device = PushDevice(
            appID: appID, api: api, secrets: auth.secrets, preferences: auth.preferences, log: log, bundleID: bundleID,
            locale: options.locale ?? Locale.preferredLanguages.first, environment: environment)
        unread = auth.secrets.isLocked
        hadConversation = auth.preferences.string(for: Self.hadConversationKey) != nil
        translation = TranslationState(stored: auth.preferences.string(for: Self.translationKey))
        verdicts = AnswerVerdicts(stored: auth.preferences.string(for: Self.verdictsKey))
        inChatAt = Self.date(auth.preferences.string(for: Self.inChatKey))
        triggers = TriggerEngine(appID: appID, api: api, auth: auth, log: log)
        triggers.onLoad = { [weak self] in self?.changed() }
        Self.purgeVisitorFiles()

        tasks = [
            Task { for await command in queue { await command() } },
            Task { [weak self] in for await event in supervisor.events { await self?.handle(event) } },
            Task { [weak self] in for await change in engine.changes { await self?.handle(change) } },
        ]
        // The network appeared: do not wait out the pause between attempts.
        pathMonitor.pathUpdateHandler = { [device] path in
            guard path.status == .satisfied else { return }
            Task { await supervisor.retry() }
            // A logout made without network reaches the server now, not at the next launch.
            Task { await device.flushUnbind() }
        }
        pathMonitor.start(queue: .global(qos: .utility))
        #if canImport(UIKit)
        let center = NotificationCenter.default
        for (name, foreground) in [(UIApplication.didEnterBackgroundNotification, false), (UIApplication.willEnterForegroundNotification, true)] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setForeground(foreground) }
            })
        }
        #endif
        let context = appContext
        enqueue { await engine.setAppContext(context) }
        enqueue { await engine.setCartLog { log(.info, $0) } }
        // A logout that did not reach the server last time. Outside the queue: the next visitor has an installation
        // of their own, so the removal neither has to come first nor may hold up sending.
        Task { [device] in await device.flushUnbind() }
        // Reconciliation is the next step of the main thread: an `identify` right after `configure` is queued earlier,
        // so the reconciled visitor is the signed-in one, not the anonymous one it replaced.
        Task { @MainActor [weak self] in self?.enqueue { [weak self] in await self?.reconcileIfDue() } }
        log(.info, "configure: \(appID), \(SDKVersion.current), app origin \(api.origin)")
    }

    func shutdown() {
        reconciliation?.cancel()
        enqueue { [supervisor] in await supervisor.close() }
        commands.finish()
        pathMonitor.cancel()
        observers.forEach(NotificationCenter.default.removeObserver)
        // The command queue finishes by itself: closing the connection is in it.
        tasks.dropFirst().forEach { $0.cancel() }
    }

    // MARK: Screens

    func chatDidAppear() {
        visibleChats += 1
        // Chat opened during reconciliation: it is cancelled, the open chat will supply the numbers.
        cancelReconciliation()
        // `online`, `onlineAgents`, `aiAgent` and `availability` are read again at every opening of the chat. A push
        // inside the SDK is not an opening: the next screen appears before the previous one disappears, so the count
        // does not reach zero.
        if config == nil || (visibleChats == 1 && !configIsFresh) { loadConfig() }
        triggers.load()
        syncConnection()
        watchCart()
    }

    func chatDidDisappear() {
        visibleChats = max(0, visibleChats - 1)
        syncConnection()
    }

    func send(
        _ text: String, to destination: OutgoingMessage.Destination,
        replyTo: Int64? = nil, mediaID: Int64? = nil, proactive: ProactiveSend? = nil
    ) {
        enqueue { [weak self, engine, supervisor] in
            await engine.send(text, to: destination, replyTo: replyTo, mediaID: mediaID, proactive: proactive)
            // After a sign-in refusal the token is requested again before the next send (native client spec, section
            // 3).
            if await self?.isStuck == true { await supervisor.retry() }
        }
    }

    // MARK: Cart (section 14)

    static let cartInterval: TimeInterval = 15
    private var cartWatch: Task<Void, Never>?

    /// The cart identifier is a secret: the log gets only "set" or "cleared".
    func setShopifyCart(_ id: String?) {
        let id = id.flatMap { $0.isEmpty ? nil : $0 }
        enqueue { [weak self, engine] in
            await engine.setCart(id)
            // Reconciliation starts right here: an add report queued next will wait for the new binding.
            if await self?.cartOnScreen == true { await engine.syncCart() }
        }
        log(.info, "setShopifyCart: cart \(id == nil ? "cleared" : "set")")
    }

    /// The app's handler added an item from a card: report to the server, then reconciliation right after.
    func cartAdded(_ add: CartAdd) {
        enqueue { [engine] in await engine.cartAdded(add) }
    }

    /// Cart reconciliation with the server runs only while the chat is on screen.
    private var cartOnScreen: Bool { visibleChats > 0 && inForeground }

    /// Every 15 s while the chat is on screen.
    private func watchCart() {
        guard cartWatch == nil else { return }
        cartWatch = Task { [weak self] in
            repeat {
                try? await Task.sleep(nanoseconds: UInt64(Self.cartInterval * 1_000_000_000))
                if let self, self.cartOnScreen { self.enqueue { [engine = self.engine] in await engine.syncCart() } }
            } while (self?.visibleChats ?? 0) > 0
            self?.cartWatch = nil
        }
    }

    /// A link from the chat: the app first; the browser if there is no handler or it declines.
    /// The address comes from the conversation, so it is untrusted: outward only web, mail and phone, and the app's
    /// handler gets nothing else either.
    func open(_ url: URL) {
        guard url.isOutward else { return }
        Task {
            if let handler = TruSend.onOpenURL, await handler(url) { return }
            #if canImport(UIKit)
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
            #endif
        }
    }

    /// A screen request over the socket. Body and response are JSON objects.
    func call(_ route: String, _ body: [String: Any]) async throws -> [String: Any] {
        let data = try await engine.request(route, JSONSerialization.data(withJSONObject: body))
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    func signal(_ route: String, _ body: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        Task { [engine] in await engine.signal(route, data) }
    }

    /// Reconnect from the "Retry" button in the connection strip.
    func retryConnection() { enqueue { [supervisor] in await supervisor.retry() } }

    /// The source article of an AI answer. The view is recorded only when the visitor already has a `visitorId`:
    /// no new one is created for the sake of a counter.
    func article(_ slug: String) async throws -> (title: String, content: String, format: String) {
        let article = try await api.article(appID: appID, slug: slug)
        Task { [api, appID, auth] in
            if let visitor = await auth.visitorID { await api.articleViewed(appID: appID, slug: slug, visitorID: visitor) }
        }
        return article
    }

    /// Section 9, "Translation". `429` with `Retry-After` is the per-visitor per-minute limit: waited out, up to two
    /// retries. `429` without it is the organization's monthly budget: immediate refusal. A server refusal removes
    /// translation until the end of the launch; network, 5xx, task cancellation and a visitor change during the
    /// request
    /// do not. A response for the previous visitor is not returned.
    /// - Parameter sleep: pause before a retry, throws on task cancellation. Replaced in tests.
    func translate(
        _ items: [String: String], to target: String, chatID: Int64?,
        sleep: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: $0.nanoseconds) }
    ) async throws -> [String: String] {
        let epoch = visitorEpoch
        var retries = 0
        while true {
            do {
                let translated = try await authorized { [api, appID] in
                    try await api.translate(appID: appID, items: items, target: target, chatID: chatID, token: $0)
                }
                guard epoch == visitorEpoch else { throw CancellationError() }
                return translated
            } catch APIError.rateLimited(retryAfter: let seconds?) where retries < 2 && epoch == visitorEpoch {
                retries += 1
                try await sleep(TranslationState.retryPause(seconds))
                guard epoch == visitorEpoch else { throw CancellationError() }
            } catch {
                guard epoch == visitorEpoch, !(error is CancellationError) else { throw CancellationError() }
                if case APIError.unavailable = error { throw error }
                translation.available = false
                throw error
            }
        }
    }

    /// Public REST with the visitor token. 401 means the token expired: one retry with a fresh one.
    private func authorized<T: Sendable>(_ request: @Sendable (String) async throws -> T) async throws -> T {
        do { return try await request(try await auth.token()) } catch APIError.refused(status: 401, _, _) {
            return try await request(try await auth.token(fresh: true))
        }
    }

    var consentDecided: Bool { get async { await auth.consentDecided } }

    // MARK: Public API

    /// The draft and the answered-form marks belong to the person, not the device: the next visitor does not get them.
    /// Responses to the previous visitor's requests are dropped after this: device registration, counter
    /// reconciliation.
    private func forgetVisitorInput(keepsText: Bool = false) {
        forgettingVisitor += 1
        device.visitorChanged()
        dropVisitorInput(keepsText: keepsText)
    }

    private func dropVisitorInput(keepsText: Bool = false) {
        if !keepsText {
            drafts = [:]
            inputEpoch += 1
        }
        (answeredForms, ratingVisitor) = ([], nil)
        Self.purgeVisitorFiles()
        // Translations are the previous visitor's texts. The "translate or not" answer stays: it is a device setting.
        translation.forgetTexts()
        visitorEpoch += 1
        cancelReconciliation()
        // An open screen forgets the previous visitor in the same step, not on the next event from the socket.
        NotificationCenter.default.post(name: Self.visitorChanged, object: self)
        changed()
    }

    /// The visitor's choice of the message sound, in `UserDefaults.standard`. On disk only with storage consent.
    static let soundKey = "ai.trusend.sdk.sound"

    private func changed() { NotificationCenter.default.post(name: Self.changed, object: self) }

    /// A visible screen redraws on `changed`; `on: false` when it leaves the screen.
    func listen(_ screen: AnyObject, _ selector: Selector, to name: Notification.Name = Core.changed, on: Bool) {
        NotificationCenter.default.removeObserver(screen, name: name, object: self)
        if on { NotificationCenter.default.addObserver(screen, selector: selector, name: name, object: self) }
    }

    /// Attachments the previous visitor opened or picked, and the images of their conversation, do not stay on the
    /// device for the next one. Also runs at start: the temporary folder outlives the app process.
    private static func purgeVisitorFiles() {
        for folder in ["trusend-media", "trusend-upload"] {
            try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent(folder))
        }
        #if canImport(UIKit)
        ImageLoader.shared.clear()
        #endif
    }

    /// The conversation list for every screen. Empty from a visitor change until the engine is emptied, and when the
    /// visitor changed while it was being read: the engine's own list is still the previous person's then.
    func inbox() async -> SyncEngine.Inbox {
        let epoch = visitorEpoch
        guard forgettingVisitor == 0 else { return SyncEngine.Inbox() }
        let inbox = await engine.inbox()
        return epoch == visitorEpoch ? inbox : SyncEngine.Inbox()
    }

    /// The engine is empty from here on. A screen that read it between the switch and this moment got the previous
    /// visitor's conversations: the second step makes it drop them.
    private func engineForgot() {
        visitorEpoch += 1
        forgettingVisitor -= 1
        if forgettingVisitor == 0 { device.visitorArrived() }
        // Loads that were still running at the first step have finished or been cancelled by now.
        Self.purgeVisitorFiles()
        NotificationCenter.default.post(name: Self.visitorChanged, object: self)
        changed()
    }

    func identify(_ provider: @escaping TokenProvider) {
        // There was no previous visitor then: the text belongs to the person who has just signed in to send it.
        forgetVisitorInput(keepsText: isSignInRequired)
        isSignInRequired = false
        enqueue { [weak self, supervisor, engine, auth] in
            // A reconciliation queued before the switch may have started since: it is the previous visitor's.
            await self?.cancelReconciliation()
            await self?.readStored()
            // The anonymous socket is closed before the switch: a message sent during the merge would stay with the
            // anonymous.
            await supervisor.close()
            await engine.reset()
            await self?.engineForgot()
            await auth.identify(provider)
            await self?.forgetReconciliation(conversation: false)
            await self?.triggers.visitorChanged(forget: false)
            // Order of section 13: sign-in, socket swap, device registration — the latter goes out after SETUP.
            await self?.reopen()
            await self?.reconcileIfDue()
        }
        log(.info, "identify: visitor signed in")
    }

    func logout() {
        forgetVisitorInput()
        hideNotifications()
        // Nothing of the previous visitor is read after the unlock.
        if unread {
            unread = false
            enqueue { [weak self] in await self?.persistVerdicts() }
        }
        verdicts = AnswerVerdicts() // ratings are a trace of the previous visitor; they stay on `identify`: keyed by chat
        inChatAt = nil
        auth.preferences.set(nil, for: Self.inChatKey)
        // What outlives the process goes in the same step, not when the queue gets to it: an app killed right after
        // logout must not come back as the previous person.
        auth.eraseStoredVisitor()
        device.visitorLeft()
        enqueue { [weak self, supervisor, engine, auth] in
            await self?.cancelReconciliation()
            await supervisor.close()
            await engine.reset()
            // Before `engineForgot`: while `forgettingVisitor` is above zero, `auth` may still name the previous visitor.
            await auth.logout()
            await self?.engineForgot()
            // The previous visitor's installation is removed on the server; the next socket registers a new one.
            await self?.device.flushUnbind()
            await self?.forgetReconciliation(conversation: true)
            await self?.triggers.visitorChanged(forget: true)
            await self?.reopen()
        }
        log(.info, "logout")
    }

    func setScreen(_ name: String?) {
        appContext.screen = name
        let context = appContext
        enqueue { [engine] in await engine.setAppContext(context) }
    }

    func setConsent(_ granted: Bool, source: ConsentSource = .hostAPI) {
        let date = now()
        consentAnswer = granted
        if !granted { reports?.allow(false) }
        enqueue { [weak self, auth] in
            let before = await auth.consent
            await auth.setConsent(granted)
            // Whose decision it is gets fixed here: the record goes out later, maybe after a visitor change.
            let visitor = await auth.visitorID
            await self?.consentChanged(granted)
            await self?.recordConsent(granted ? "GRANTED" : before ? "REVOKED" : "DENIED", of: visitor, source: source, at: date)
        }
        log(.info, "setConsent: \(granted)")
    }

    /// The answer of this launch, before the command queue has stored it: a withdrawal stops error reports at once.
    private var consentAnswer: Bool?
    private(set) var consentRecord: Task<Void, Never>?

    /// Outside the command queue: on a hung network neither sending nor `logout` waits for the record. Each record
    /// waits for the previous one, so the server gets the decisions in order.
    private func recordConsent(_ decision: String, of visitor: UUID?, source: ConsentSource, at date: Date) {
        let previous = consentRecord
        consentRecord = Task {
            await previous?.value
            // A record in the evidence log only if the organization has the consent banner enabled.
            guard let consent = await loadedConfig()?.consent, consent.enabled else { return }
            await api.recordConsent(appID: appID, visitorID: visitor, decision: decision, source: source, consent: consent, at: date)
        }
    }

    // MARK: Communication with the app

    private var isStuck: Bool {
        switch status {
        case .refused, .exhausted, .waiting: true
        default: false
        }
    }

    /// The record of trigger impressions and the "had a conversation" flag follow consent; with it, triggers are
    /// requested right away while the chat is open.
    private func consentChanged(_ granted: Bool) async {
        await readStored()
        await allowReports()
        if !granted { UserDefaults.standard.removeObject(forKey: Self.soundKey) }
        triggers.consentChanged()
        if visibleChats > 0 { triggers.load() }
        if !granted { hadConversation = false }
        await persistReconciliation()
        await persistTranslation()
        await persistVerdicts()
        await persistInChat()
    }

    // MARK: Return to the conversation

    private static let inChatKey = "in-chat"
    /// When the visitor was last seen in a conversation; `nil` after they left it for another screen. On disk only with
    /// consent.
    private var inChatAt: Date?

    /// The chat was closed in the middle of a conversation not long ago: the visitor returns there and not to Home.
    var returnsToChat: Bool { inChatAt.map { (0..<30 * 60).contains(now().timeIntervalSince($0)) } ?? false }

    func inChat(_ isOpen: Bool) {
        inChatAt = isOpen ? now() : nil
        enqueue { [weak self] in await self?.persistInChat() }
    }

    private func persistInChat() async {
        guard !unread else { return }
        let consent = await auth.consent
        auth.preferences.set(consent ? inChatAt.map { String($0.timeIntervalSince1970) } : nil, for: Self.inChatKey)
    }

    private static func date(_ stored: String?) -> Date? { stored.flatMap(TimeInterval.init).map(Date.init(timeIntervalSince1970:)) }

    // MARK: AI answer ratings

    private static let verdictsKey = "verdicts"
    /// 👍 and 👎 per discussion: the chat screen reads them from here, so leaving the chat does not lose a rating.
    /// On disk only with consent.
    var verdicts: AnswerVerdicts {
        didSet {
            if verdicts.stored != oldValue.stored { enqueue { [weak self] in await self?.persistVerdicts() } }
        }
    }

    private func persistVerdicts() async {
        guard !unread else { return }
        let consent = await auth.consent
        auth.preferences.set(consent ? verdicts.stored : nil, for: Self.verdictsKey)
    }

    // MARK: Translation

    private static let translationKey = "translation"
    /// The answer to the translation question, showing the original and the translation cache. The answer lives until
    /// the end of the launch, on disk only with consent.
    var translation: TranslationState {
        didSet {
            if translation.stored != oldValue.stored { enqueue { [weak self] in await self?.persistTranslation() } }
        }
    }

    private func persistTranslation() async {
        guard !unread else { return }
        let consent = await auth.consent
        auth.preferences.set(consent ? translation.stored : nil, for: Self.translationKey)
    }

    func setForeground(_ foreground: Bool) {
        inForeground = foreground
        triggers.setForeground(foreground)
        syncConnection()
        guard foreground else { return }
        Task { [device] in await device.flushUnbind() }
        enqueue { [weak self] in
            await self?.readStored()
            await self?.reconcileIfDue()
        }
    }

    /// Launched before the first unlock: what `init` reads from `preferences` was not readable. Until it is read,
    /// nothing is written over it.
    private var unread: Bool

    private func readStored() async {
        guard unread, !auth.secrets.isLocked else { return }
        let consent = await auth.consent
        // `logout` came during the wait: the values are the previous visitor's.
        guard unread else { return }
        unread = false
        if consent {
            hadConversation = hadConversation || auth.preferences.string(for: Self.hadConversationKey) != nil
            translation = TranslationState(stored: auth.preferences.string(for: Self.translationKey))
            verdicts = AnswerVerdicts(stored: auth.preferences.string(for: Self.verdictsKey))
            inChatAt = inChatAt ?? Self.date(auth.preferences.string(for: Self.inChatKey))
        } else {
            // Consent was withdrawn before the unlock: the values are erased now.
            await persistReconciliation()
            await persistTranslation()
            await persistVerdicts()
            await persistInChat()
        }
        triggers.readStored()
        await allowReports()
    }

    /// The connection lives only while the chat is on screen and the app is not in the background.
    private func syncConnection() {
        let wanted = visibleChats > 0 && inForeground
        enqueue { [weak self, supervisor] in
            guard wanted else { return await supervisor.close() }
            await supervisor.open()
            if await self?.isStuck == true { await supervisor.retry() }
        }
    }

    private func reopen() async {
        if visibleChats > 0, inForeground { await supervisor.open() }
    }

    private func enqueue(_ command: @escaping @Sendable () async -> Void) { commands.yield(command) }

    private func handle(_ event: ConnectionSupervisor.Event) async {
        switch event {
        case .opened(let connection):
            await engine.attach(SyncChannel(connection))
            // After every SETUP, reconnects included. The event stream does not wait for a response. Not in the
            // middle of a visitor change: this socket is still the previous person's.
            if forgettingVisitor == 0 { Task { [device] in await device.register(on: connection) } }
        case .status(let new):
            status = new
            switch new {
            case .refused(let refusal): isSignInRequired = refusal == .signInRequired
            case .open: isSignInRequired = false
            default: break
            }
            // Settings that did not arrive without network are requested again along with the connection: otherwise
            // the screen would stay without color, status and Help Center until the next opening.
            if new == .open, config == nil { loadConfig() }
            switch new {
            case .refused(.unavailable): log.failure("sign-in refused: unavailable")
            case .refused(let refusal): log(.error, "sign-in refused: \(refusal)")
            default: log(.info, "connection: \(new)")
            }
            changed()
        }
    }

    private func handle(_ change: SyncEngine.Change) async {
        // Another person's token without `identify`: the same steps, except for the socket and the push installation,
        // which are the new person's already. In the middle of a switch those steps are under way.
        if change == .visitor, forgettingVisitor == 0 {
            dropVisitorInput()
            triggers.visitorChanged(forget: false)
            hideNotifications()
        }
        if case .ephemeral(let event) = change { NotificationCenter.default.post(name: Self.ephemeral, object: self, userInfo: ["event": event]) }
        if change == .chats {
            // Only an open chat sets the flag: reconciliation has its own response, and the list in memory may be
            // stale.
            if !hadConversation, visibleChats > 0, await !engine.previews.isEmpty {
                hadConversation = true
                await persistReconciliation()
            }
            let total = await engine.totalUnread
            if total != unreadCount {
                unreadCount = total
                TruSend.onUnreadCountChange?(total)
            }
        }
        if change == .outbox {
            // The refusal reason goes to the log: the app learns it without a screen. The message text does not go
            // there.
            let failed = await engine.outbox.reduce(into: [String: OutgoingMessage.Failure]()) { result, draft in
                if case .failed(let why) = draft.state { result[draft.id] = why }
            }
            for (id, why) in failed where !reportedFailures.contains(id) {
                let line = "message not sent: \(why.logged)"
                if why.isExpected { log(.error, line) } else { log.failure(line) }
            }
            reportedFailures = Set(failed.keys)
        }
        changed()
    }
    private var reportedFailures: Set<String> = []

    // MARK: Push (section 13)

    private var received = PushLedger()
    private var tapped = PushLedger()

    func setPushToken(_ token: String?) {
        // In the command queue: a token change neither overtakes logout nor lags behind it.
        enqueue { [device, supervisor] in await device.setToken(token, live: await supervisor.connection) }
    }

    /// A notification reached the app's code: `unread` is the last known number for its chat.
    /// A repeat with the same `notificationId` is not counted a second time.
    func pushReceived(_ payload: PushPayload) {
        // While the previous visitor's installation is still on the server, a notification may be theirs: its number
        // does not go into the next person's counter.
        guard !device.unbindPending, case .message(let id, let chatID, let unread?) = payload, received.insert(id) else { return }
        enqueue { [engine] in await engine.noteUnread(chatID, unread) }
    }

    /// A tap on a notification. Returns the chat to open; `nil` — nothing to open: a test from the Portal,
    /// an unknown notification or a repeat.
    func pushTapped(_ payload: PushPayload) -> Int64? {
        pushReceived(payload)
        guard case .message(let id, let chatID, _) = payload, tapped.insert(id) else { return nil }
        return chatID
    }

    // MARK: Counter reconciliation at launch (section 13)

    static let reconcileInterval: TimeInterval = 5 * 60
    private static let hadConversationKey = "hadConversation"
    /// The visitor on this device has had a conversation before: `chats.previews` returned at least one chat. Without
    /// the flag, launch does not go to the network. On disk only with consent, like `visitorId`.
    private(set) var hadConversation: Bool
    /// In memory only: the counter also lives in memory, so every cold launch reconciles anew, and the 5-minute limit
    /// bounds the app's returns to the screen.
    private var reconciledAt: Date?
    private var reconciliation: Task<Void, Never>?

    private func cancelReconciliation() {
        reconciliation?.cancel()
        reconciliation = nil
    }

    /// A visitor change is a new reason to reconcile; logout erases the flag too.
    private func forgetReconciliation(conversation: Bool) async {
        reconciledAt = nil
        guard conversation else { return }
        hadConversation = false
        await persistReconciliation()
    }

    private func persistReconciliation() async {
        guard !unread else { return }
        let consent = await auth.consent
        auth.preferences.set(consent && hadConversation ? "1" : nil, for: Self.hadConversationKey)
    }

    /// A reason to reconcile: launch with a known visitor, `identify`, the app returning to the screen.
    /// The only connection while the chat is closed.
    private func reconcileIfDue() async {
        let known = await auth.isKnown
        #if canImport(UIKit)
        // An app woken by the system in the background does not reconcile the counter. Asked here, not in `init`:
        // `configure` is also called from `App.init`, when `UIApplication` does not exist yet.
        guard UIApplication.shared.applicationState != .background else { return }
        #endif
        // Not in the middle of a visitor change: the token in memory is still the previous person's.
        guard known, forgettingVisitor == 0, hadConversation, visibleChats == 0, inForeground, clientRefusal == nil, reconciliation == nil,
              reconciledAt.map({ now().timeIntervalSince($0) >= Self.reconcileInterval }) ?? true else { return }
        // Counted from the attempt: a failure is not retried until the next reason, and a reason is at most once per
        // 5 minutes.
        reconciledAt = now()
        let started = visitorEpoch
        reconciliation = Task { [weak self, auth, device, engine, makeTransport, reconcileTimeout] in
            // A disabled version gets no reconciliation (section 10), and only the config response knows of the
            // refusal: without it neither socket nor device registration. The config request is within the
            // reconciliation's deadline.
            let begun = Date()
            guard let self, await self.chatAllowed(patience: reconcileTimeout), self.config != nil,
                  !Task.isCancelled, started == self.visitorEpoch else {
                if let self, !Task.isCancelled, started == self.visitorEpoch {
                    self.reconciliation = nil
                    self.log(.info, self.clientRefusal == nil ? "unread count sync failed: no config" : "unread count sync skipped: the server refused this client")
                }
                return
            }
            let left = max(0, reconcileTimeout - Date().timeIntervalSince(begun))
            let previews = await Self.fetchPreviews(auth, device, visitor: device.epoch, makeTransport, timeout: left)
            guard !Task.isCancelled, started == self.visitorEpoch else { return }
            self.reconciliation = nil
            // Failure: the counter is left alone, nothing is shown to the visitor.
            guard let previews, let chats = await engine.reconcile(previews) else { return self.log(.info, "unread count sync failed") }
            self.log(.info, "unread count sync: \(chats) chats")
            // Empty list: subsequent launches do not go to the network.
            if chats == 0, started == self.visitorEpoch {
                self.hadConversation = false
                await self.persistReconciliation()
            }
        }
    }

    /// Token, socket, `chats.previews`, close the socket. Does not subscribe to `updates`; `sdk.device.register`
    /// goes out, as after any SETUP. `nil` — refusal, disconnect or no response within `timeout`.
    private nonisolated static func fetchPreviews(
        _ auth: Authenticator, _ device: PushDevice, visitor: Int,
        _ makeTransport: @escaping @Sendable () -> any WebSocketTransport, timeout: TimeInterval
    ) async -> Data? {
        let work = Task { () -> Data? in
            guard let token = try? await auth.token(), !Task.isCancelled else { return nil }
            let connection = RSocketConnection(transport: makeTransport(), token: token)
            await connection.start()
            async let registered: Void = device.register(on: connection, visitor: visitor)
            let reply = try? await connection.request("chats.previews", Data(#"{"limit":50}"#.utf8))
            await registered
            await connection.close()
            return reply
        }
        let deadline = Task {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            work.cancel()
        }
        defer { deadline.cancel() }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    // MARK: Config

    private var configRequest: Task<Void, Never>?
    private var configLoadedAt: Date?
    /// Loaded a moment ago: `present` waits for the config and the screen appears right after, one request is enough.
    private var configIsFresh: Bool { configLoadedAt.map { (0..<5).contains(now().timeIntervalSince($0)) } ?? false }
    /// The server refused this client the chat: the reason from the config response. Holds until a new config request
    /// returns settings. `config` stays: a chat that is already open is not closed and keeps its look.
    private(set) var clientRefusal: String?

    private func loadConfig() {
        guard configRequest == nil else { return }
        configRequest = Task {
            var connected: Bool
            repeat {
                connected = status == .open
                do {
                    config = try await api.config(appID: appID)
                    (clientRefusal, configLoadedAt) = (nil, now())
                    await allowReports()
                } catch APIError.unsupported(let reason) {
                    clientRefusal = reason
                    log(.error, "chat is disabled for this client by the server, reason: \(Optional(reason).loggedCode)")
                } catch {
                    log(.error, "organization config not loaded: \(error.logged)")
                }
                // Hung without network and failed after the connection had returned: nobody else would ask again.
            } while config == nil && clientRefusal == nil && !connected && status == .open
            configRequest = nil
            changed()
        }
    }

    /// Error reports follow the organization's switch and the storage consent, as in the web widget.
    private func allowReports() async {
        // Before the first unlock the stored answer cannot be read, and a refusal would look like no answer.
        let isLocked = auth.secrets.isLocked
        let stored = await auth.consentDecided ? await auth.consent : nil
        let answer = consentAnswer ?? stored
        reports?.allow(isLocked && answer == nil ? nil : config?.allowsReports(consent: answer))
    }

    private func loadedConfig() async -> OrgConfig? {
        if let config { return config }
        loadConfig()
        await configRequest?.value
        return config
    }

    /// Whether the chat can be opened. Only the config response knows of a refusal: the first presentation in a launch
    /// waits for it, but no longer than `patience` — with no network or a slow one the chat opens as before. After a
    /// refusal every presentation asks again.
    func chatAllowed(patience: TimeInterval = 2) async -> Bool {
        if config == nil || clientRefusal != nil {
            loadConfig()
            // Not a task group: it waits for all its children, and awaiting the request does not end on cancellation.
            // The request itself goes on after the time is up.
            let (first, signal) = AsyncStream.makeStream(of: Void.self)
            Task { [configRequest] in
                await configRequest?.value
                signal.finish()
            }
            let timer = Task {
                try? await Task.sleep(nanoseconds: patience.nanoseconds)
                signal.finish()
            }
            for await _ in first {}
            timer.cancel()
        }
        return clientRefusal == nil
    }
}
