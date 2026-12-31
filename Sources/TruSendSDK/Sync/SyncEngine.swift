import Foundation

/// Everything synchronization needs from one connection. A test seam: the real channel is built from
/// `RSocketConnection`.
struct SyncChannel: Sendable {
    var request: @Sendable (_ route: String, _ body: Data) async throws -> Data
    /// Subscription to `updates`. By the time it returns, the subscribe frame is already queued ahead of later
    /// requests.
    var updates: @Sendable () async -> AsyncThrowingStream<Data, Error>
    /// This connection cannot be used further: close it, the supervisor opens a new one after a pause.
    var abandon: @Sendable () async -> Void
    /// A request without a response: `chat.typing.*`.
    var fire: @Sendable (_ route: String, _ body: Data) async -> Void = { _, _ in }
}

extension SyncChannel {
    init(_ connection: RSocketConnection) {
        self.init(
            request: { try await connection.request($0, $1) },
            updates: { await connection.stream("updates") },
            abandon: { await connection.close() },
            fire: { await connection.fire($0, $1) })
    }
}

enum SyncError: Error, Equatable, Sendable {
    /// There is no connection, or it changed while the request was in flight.
    case offline
    /// A response with `success: false`. The code is `errorCode`, `code` or `message`: the server names the reason
    /// in any of them.
    case refused(route: String, code: String?)
    case malformed(route: String)
}

/// In-memory chat state and catch-up after every connection open. Native client spec, section 4.
///
/// There is no disk cache: the first `attach` after launch is the "cache cleared" case, later ones are "drop".
actor SyncEngine {
    enum Change: Equatable, Sendable {
        /// The conversation list or unread counts.
        case chats
        /// Events joined the end of the chat log: live ones, catch-up or a closed gap.
        case events(chatID: Int64, [UpdateEnvelope])
        /// A history page joined the start of the log.
        case earlier(chatID: Int64, [UpdateEnvelope])
        /// The server demanded a full resync: the chat log is empty, the window will load again.
        case reset(chatID: Int64)
        /// An event without pts: typing, delivery and read statuses. Not stored and not caught up.
        case ephemeral(UpdateEnvelope)
        /// Outbox: a message was added, sent, refused or found its server copy.
        case outbox
        /// Delivery or read marks of own messages in the chat changed.
        case statuses(chatID: Int64)
        /// The connection turned out to be another person's without `identify` or `logout`: the engine is empty.
        case visitor
    }

    struct ChatPreview: Equatable, Sendable {
        let chatID: Int64
        /// `ChatPreviewInfo` as a whole: the list screen parses the fields.
        let json: Data
    }

    /// History window in pts. pts counts all events, so the window may hold fewer messages.
    static let window: Int64 = 50
    static let catchUpLimit = 50
    /// A lag at which catching up page by page costs more than starting the chat from the head.
    static let farBehind: Int64 = 1000
    static let gapDelay: TimeInterval = 1
    static let ackDelay: TimeInterval = 1.5
    /// Kotlin counts length in UTF-16 units.
    static let maxTextLength = 4096
    /// The server remembers `clientMessageId` for at least 60 minutes; the margin covers the device clock and transit.
    static let idempotencyWindow: TimeInterval = 50 * 60
    static let resendDelay: TimeInterval = 5
    /// The server accepts `chat.statuses.get` no more than once per 500 ms per user, otherwise `RATE_LIMIT`.
    static let statusInterval: TimeInterval = 0.5

    nonisolated let changes: AsyncStream<Change>
    private let feed: AsyncStream<Change>.Continuation
    private let sleep: @Sendable (TimeInterval) async -> Void
    private let now: @Sendable () -> Date

    private(set) var previews: [ChatPreview] = []
    private(set) var timelines: [Int64: ChatTimeline] = [:]
    /// Own read pointer: `ptsReadMax` from catch-up and `ptsMax` from `chat.read`.
    private(set) var readPts: [Int64: Int64] = [:]
    /// Up to which pts own messages are delivered and read by the other side: `chat.statuses.get` and live
    /// `MESSAGE_DELIVERED` / `MESSAGE_READ`. A message with pts not above the mark has reached it.
    private(set) var peerDelivered: [Int64: Int64] = [:]
    private(set) var peerRead: [Int64: Int64] = [:]
    /// Catch-up is done, live events apply immediately.
    private(set) var isSynced = false

    private(set) var ownUserID: Int64?
    /// The conversation's assignee and their status (`ONLINE`, `AWAY`, `OFFLINE`): `assignedAgent` from
    /// `chats.previews`, then `USER_STATUS_CHANGED`. For the chat header it outranks the organization's availability
    /// (section 9, "Header").
    private(set) var assignees: [Int64: (userID: Int64, status: String)] = [:]
    private var serverUnread: [Int64: Int] = [:]
    /// pts of others' messages that arrived after the `chats.previews` snapshot.
    private var freshForeign: [Int64: [Int64]] = [:]
    /// Chats with a loaded window: after a reset the window loads again.
    private var loaded: Set<Int64> = []
    private var needsReload: Set<Int64> = []
    /// Reset chats whose head the server has not named yet.
    private var orphans: Set<Int64> = []

    private var channel: SyncChannel?
    /// Connection number. Work of a previous connection does not touch state after `await`.
    private var generation = 0
    /// Grows only when the visitor changes, unlike `generation`: what must survive a drop is checked against it.
    private var visitor = 0
    /// Non-`nil` while catch-up runs: live events wait here.
    private var buffer: [UpdateEnvelope]?
    private var listener: Task<Void, Never>?
    private var catchUp: Task<Void, Never>?
    private var gapTimers: [Int64: Task<Void, Never>] = [:]
    private var acked: [Int64: ClosedRange<Int64>] = [:]
    private var pendingAcks: [Int64: ClosedRange<Int64>] = [:]
    private var ackTimers: [Int64: Task<Void, Never>] = [:]
    private var statusQueue: [Int64] = []
    private var statusRunner: Task<Void, Never>?
    private var lastStatusReply = Date.distantPast

    /// Outgoing messages in send order. The screen shows them after the log events.
    private(set) var outbox: [OutgoingMessage] = []
    private var appContext = AppContext()
    private var firstChatID: Int64?
    private var createdChats: [UUID: Int64] = [:]
    /// `chats.create` in flight on the current connection: a message and an attachment share one new conversation.
    private var creating: [UUID: Task<Int64, Error>] = [:]
    private var pump: Task<Void, Never>?
    /// Shopify cart binding, section 14: the rule and requests are in `CartBinding.swift`.
    var cart = CartSync()

    /// See `Log.report`.
    private let report: @Sendable (String) -> Void

    /// - Parameter sleep: a pause for gap, acknowledgement and send retry timers. Replaced in tests.
    init(
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: $0.nanoseconds) },
        report: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.now = now
        self.sleep = sleep
        self.report = report
        (changes, feed) = AsyncStream.makeStream(of: Change.self)
    }

    // MARK: Connection

    /// A new connection: subscription, snapshot, catch-up, buffer. Called on every supervisor `opened`.
    func attach(_ channel: SyncChannel) async {
        detach()
        let generation = generation
        self.channel = channel
        buffer = []
        // Subscribe strictly before the snapshot, otherwise the window between them is lost (C15).
        let updates = await channel.updates()
        guard generation == self.generation else { return }
        listener = Task { await self.listen(updates, channel, generation) }
        catchUp = Task { await self.runCatchUp(channel, generation) }
    }

    /// The connection was closed by our side: background, leaving the chat. Logs remain until the next `attach`.
    func detach() {
        generation += 1
        listener?.cancel()
        catchUp?.cancel()
        gapTimers.values.forEach { $0.cancel() }
        gapTimers = [:]
        channel = nil
        buffer = nil
        isSynced = false
        statusRunner?.cancel()
        (statusRunner, statusQueue) = (nil, [])
        creating = [:]
    }

    /// The visitor changed (`identify`, `logout`): another's state does not survive the change.
    func reset() {
        detach()
        forget()
    }

    private func forget() {
        visitor += 1
        ackTimers.values.forEach { $0.cancel() }
        (ackTimers, acked, pendingAcks) = ([:], [:], [:])
        (previews, timelines, readPts, serverUnread, freshForeign) = ([], [:], [:], [:], [:])
        (loaded, needsReload, orphans) = ([], [], [])
        (peerDelivered, peerRead) = ([:], [:])
        (outbox, firstChatID, createdChats, creating) = ([], nil, [:], [:])
        cart.forget()
        ownUserID = nil
        feed.yield(.chats)
        feed.yield(.outbox)
    }

    private func listen(_ updates: AsyncThrowingStream<Data, Error>, _ channel: SyncChannel, _ generation: Int) async {
        do {
            for try await data in updates {
                guard generation == self.generation else { return }
                // A corrupted envelope is dropped, the stream lives on (section 6).
                guard let event = UpdateEnvelope(json: data) else {
                    report("updates: unreadable event")
                    continue
                }
                if buffer != nil { buffer?.append(event) } else { apply(event) }
            }
        } catch {}
        // The stream was closed by the server ("reconnect and catch up") or the connection ended.
        guard generation == self.generation else { return }
        detach()
        await channel.abandon()
    }

    // MARK: Catch-up

    private func runCatchUp(_ channel: SyncChannel, _ generation: Int) async {
        do {
            // After every SETUP: the closure from `identify` may have returned another person's token. Then neither the
            // previous one's conversations nor their unsent messages go to this connection.
            let profile = try await call("users.profile", [:], generation)
            guard let id = Reply.int((profile.fields["profile"] as? [String: Any])?["userId"]) else {
                throw SyncError.malformed(route: "users.profile")
            }
            if let ownUserID, ownUserID != id {
                forget()
                feed.yield(.visitor)
            }
            ownUserID = id
            try await loadPreviews(generation)

            // A drop: known chats catch up from their cursors.
            if !timelines.isEmpty {
                try await difference(timelines.mapValues(\.localPts), limit: Self.catchUpLimit, generation)
            }
            // Chats without a log: only the head is needed. The `fromPts: 0` cursor is required, the dirty scan
            // will not return a chat whose delivery is already acknowledged.
            let unknown = Set(previews.map(\.chatID)).union(orphans).filter { timelines[$0] == nil }
            if !unknown.isEmpty {
                try await difference(Dictionary(uniqueKeysWithValues: unknown.map { ($0, 0) }), limit: 1, generation)
            }
            orphans = []
            for chatID in needsReload {
                try await loadEarlier(chatID)
                needsReload.remove(chatID)
            }

            let waiting = buffer ?? []
            buffer = nil
            isSynced = true
            waiting.filter { ($0.pts ?? 0) <= 0 }.forEach(apply)
            waiting.filter { ($0.pts ?? 0) > 0 }.sorted { ($0.pts ?? 0) < ($1.pts ?? 0) }.forEach(apply)
            feed.yield(.chats)
            pendingAcks.keys.forEach(scheduleAck)
            // Delivery and read marks without pts are not caught up: after a drop only the server provides them.
            loaded.forEach(requestStatuses)
            startPump()
        } catch {
            // The routes behind `call` have reported theirs: the same failure is sent once.
            if case SyncError.malformed(let route) = error { report("\(route): unreadable response") }
            // A connection drop closes everything itself; a refusal on a live connection is a reason to open a new
            // one.
            guard generation == self.generation else { return }
            await channel.abandon()
        }
    }

    private func loadPreviews(_ generation: Int) async throws {
        let reply = try await call(
            "chats.previews", ["limit": 50, "includeDialogStatus": true, "includeAssignedAgent": true], generation)
        let rows = reply.objects("previews").compactMap { row in Reply.int(row["chatId"]).map { (id: $0, row: row) } }
        previews = rows.compactMap { item in
            (try? JSONSerialization.data(withJSONObject: item.row)).map { ChatPreview(chatID: item.id, json: $0) }
        }
        assignees = Self.assignees(reply)
        // ponytail: the count is taken wholly from the snapshot; a message the server accepted between the snapshot
        // and `sync.getDifference` is not in it until the next catch-up. Exact once the count comes in
        // `ChatDiffState`.
        serverUnread = Self.unread(reply)
        freshForeign = [:]
    }

    private static func assignees(_ previews: Reply) -> [Int64: (userID: Int64, status: String)] {
        Dictionary(previews.objects("previews").compactMap { row in
            guard let chat = Reply.int(row["chatId"]), let agent = row["assignedAgent"] as? [String: Any],
                  let user = Reply.int(agent["userId"]), let status = agent["status"] as? String else { return nil }
            return (chat, (user, status))
        }, uniquingKeysWith: { first, _ in first })
    }

    /// The assignment event names the assignee but not their status: only the `chats.previews` row knows it.
    /// Counts and the list are not touched here: live events drive them.
    private func refreshAssignees() {
        let generation = generation
        Task {
            guard let reply = try? await self.call("chats.previews", ["limit": 50, "includeAssignedAgent": true], generation) else { return }
            self.assignees = Self.assignees(reply)
            self.feed.yield(.chats)
        }
    }

    private static func unread(_ previews: Reply) -> [Int64: Int] {
        Dictionary(
            previews.objects("previews").compactMap { row in Reply.int(row["chatId"]).map { ($0, Int(Reply.int(row["unreadMessagesCount"]) ?? 0)) } },
            uniquingKeysWith: { first, _ in first })
    }

    // MARK: Counter with the chat closed (section 13)

    /// `unread` from a notification: the last known number for the chat. With a live connection catch-up drives
    /// the numbers, and a late notification does not touch them.
    func noteUnread(_ chatID: Int64, _ count: Int) {
        // The number comes from a notification: bounded, so the sum over chats cannot overflow.
        let count = min(max(count, 0), 99_999)
        guard channel == nil, unreadCount(chatID) != count else { return }
        (serverUnread[chatID], freshForeign[chatID]) = (count, nil)
        feed.yield(.chats)
    }

    /// The `chats.previews` answer of the launch reconciliation: numbers are replaced by the server's. Returns
    /// the number of chats; `nil`: unparsed answer, server refusal or chat already open: then it provides the numbers.
    func reconcile(_ previews: Data) -> Int? {
        guard channel == nil, let reply = try? Reply("chats.previews", previews) else { return nil }
        (serverUnread, freshForeign) = (Self.unread(reply), [:])
        feed.yield(.chats)
        return serverUnread.count
    }

    /// `sync.getDifference` to the end of the dirty scan. A known chat catches up, a new one is registered by its
    /// head.
    private func difference(_ first: [Int64: Int64], limit: Int, _ generation: Int) async throws {
        var cursors = first
        // ponytail: 20 dirty scan pages; a server forever answering `hasMoreChats` will not trap the loop.
        for _ in 0..<20 {
            let reply = try await differencePage(cursors, limit, generation)
            let events = Dictionary(grouping: reply.updates) { $0.chatID ?? 0 }
            for chatID in (reply.fields["resets"] as? [Any] ?? []).compactMap(Reply.int) { resetChat(chatID) }

            for state in reply.objects("chats") {
                guard let chatID = Reply.int(state["chatId"]) else { continue }
                let head = Reply.int(state["headPts"]) ?? 0
                readPts[chatID] = Reply.int(state["ptsReadMax"])
                guard let from = timelines[chatID]?.localPts else {
                    // History is loaded on open; `hasMore` here is no reason to fetch more.
                    timelines[chatID] = ChatTimeline(chatID: chatID, headPts: head)
                    orphans.remove(chatID)
                    continue
                }
                guard head > from else { continue }
                guard head - from <= Self.farBehind else {
                    resetChat(chatID)
                    timelines[chatID] = ChatTimeline(chatID: chatID, headPts: head)
                    orphans.remove(chatID)
                    continue
                }
                var page = events[chatID] ?? []
                if state["hasMore"] as? Bool == true {
                    let next = max(Reply.int(state["nextPts"]) ?? from, from)
                    if next < head { page += try await fetch(chatID, from: next, to: head, generation).events }
                }
                let applied = timelines[chatID]?.cover(from: from, to: head, with: page) ?? []
                // Unread is not counted here: the count has just arrived with the snapshot.
                arrived(applied, in: chatID, live: false)
            }
            guard reply.bool("hasMoreChats") else { return }
            cursors = timelines.mapValues(\.localPts)
        }
    }

    private func differencePage(_ cursors: [Int64: Int64], _ limit: Int, _ generation: Int) async throws -> Reply {
        func body(_ limit: Int) -> [String: Any] {
            ["chats": cursors.sorted { $0.key < $1.key }.map { ["chatId": $0.key, "fromPts": $0.value] }, "limitPerChat": limit]
        }
        do {
            return try await call("sync.getDifference", body(limit), generation)
        } catch RSocketError.responseTooLarge where limit > 5 {
            return try await call("sync.getDifference", body(5), generation)
        }
    }

    private func resetChat(_ chatID: Int64) {
        guard timelines.removeValue(forKey: chatID) != nil else { return }
        (acked[chatID], pendingAcks[chatID]) = (nil, nil)
        if loaded.remove(chatID) != nil { needsReload.insert(chatID) }
        orphans.insert(chatID)
        feed.yield(.reset(chatID: chatID))
    }

    // MARK: Events

    private func apply(_ event: UpdateEnvelope) {
        // Events without a log: on the wire they have no pts or it is 0 (the updates contract says "PTS = 0").
        guard let chatID = event.chatID, let pts = event.pts, pts > 0 else {
            if let chatID = event.chatID, ["MESSAGE_DELIVERED", "MESSAGE_READ"].contains(event.type),
               let range = field("range", of: event) as? [String: Any], let to = Reply.int(range["to"]),
               Reply.int(range["senderId"]) != ownUserID {
                raise(chatID, delivered: to, read: event.type == "MESSAGE_READ" ? to : nil)
            }
            // An event without `chatId`: the agent is identified by `userId`. `isOnline` is the gateway's fallback
            // without `status`.
            if event.type == "USER_STATUS_CHANGED", let user = Reply.int(field("userId", of: event)) {
                let status = field("status", of: event) as? String ?? (field("isOnline", of: event) as? Bool == true ? "ONLINE" : "OFFLINE")
                for (chat, agent) in assignees where agent.userID == user { assignees[chat] = (user, status) }
            }
            feed.yield(.ephemeral(event))
            return
        }
        if timelines[chatID] == nil {
            // The chat appeared after the snapshot. History below the event loads on request, the list row comes from
            // the server.
            timelines[chatID] = ChatTimeline(chatID: chatID, headPts: pts - 1)
            refreshPreviews()
        }
        arrived(timelines[chatID]?.apply(event) ?? [], in: chatID, live: true)
        if timelines[chatID]?.gap != nil { scheduleGapFill(chatID) }
    }

    /// Events joined the log in sequence.
    private func arrived(_ events: [UpdateEnvelope], in chatID: Int64, live: Bool) {
        guard let first = events.first?.pts, let last = events.last?.pts else { return }
        settle(events, in: chatID)
        feed.yield(.events(chatID: chatID, events))
        if live, events.contains(where: { Self.assignmentEvents.contains($0.type) }) { refreshAssignees() }
        let foreign = live ? events.filter(isForeignMessage).compactMap(\.pts) : []
        if !foreign.isEmpty {
            freshForeign[chatID, default: []] += foreign
            feed.yield(.chats)
        }
        acknowledge(chatID, first...last)
    }

    private static let assignmentEvents: Set<String> = [
        "DISCUSSION_ASSIGNED", "DISCUSSION_REASSIGNED", "DISCUSSION_HANDOFF", "DISCUSSION_AI_RESUMED",
    ]

    func refreshPreviews() {
        let generation = generation
        Task {
            guard (try? await self.loadPreviews(generation)) != nil else { return }
            self.feed.yield(.chats)
        }
    }

    private func scheduleGapFill(_ chatID: Int64) {
        guard gapTimers[chatID] == nil else { return }
        let generation = generation
        gapTimers[chatID] = Task {
            // Delivery order is not guaranteed: the neighbor usually arrives on its own.
            await sleep(Self.gapDelay)
            await self.fillGap(chatID, generation)
        }
    }

    private func fillGap(_ chatID: Int64, _ generation: Int) async {
        guard generation == self.generation else { return }
        gapTimers[chatID] = nil
        guard let gap = timelines[chatID]?.gap else { return }
        // Failure is harmless: catch-up after reconnecting closes the gap.
        guard let page = try? await fetch(chatID, from: gap.from, to: gap.to, generation) else { return }
        arrived(timelines[chatID]?.cover(from: gap.from, to: gap.to, with: page.events) ?? [], in: chatID, live: true)
        if timelines[chatID]?.gap != nil { scheduleGapFill(chatID) }
    }

    // MARK: History

    /// A history page below what is loaded. The first call opens the chat with the window `(headPts - 50, headPts]`.
    func loadEarlier(_ chatID: Int64) async throws {
        guard let timeline = timelines[chatID], !timeline.historyExhausted else { return }
        let to = timeline.lowerPts, from = max(to - Self.window, 0)
        let page = try await fetch(chatID, from: from, to: to, generation)
        // While the request was in flight, the chat was reset or a parallel call already loaded the page.
        guard timelines[chatID]?.lowerPts == to else { return }
        let added = timelines[chatID]?.prepend(from: from, page: page.events, minAvailablePts: page.minAvailablePts) ?? []
        loaded.insert(chatID)
        settle(added, in: chatID)
        feed.yield(.earlier(chatID: chatID, added))
        if let first = added.first?.pts, let last = added.last?.pts { acknowledge(chatID, first...last) }
        requestStatuses(chatID)
    }

    /// `chat.updates.get` over the whole range `(from, to]`: `limit` cuts the page, the rest is fetched from
    /// `nextPts`.
    private func fetch(_ chatID: Int64, from: Int64, to: Int64, _ generation: Int) async throws -> (events: [UpdateEnvelope], minAvailablePts: Int64?) {
        var events: [UpdateEnvelope] = [], cursor = from, minAvailable: Int64?
        // No honest range is longer than `farBehind`, a handful of pages: a server that keeps answering `hasMore`
        // does not get an endless loop.
        for _ in 0..<50 where cursor < to {
            let reply = try await call(
                "chat.updates.get", ["chatId": chatID, "fromPts": cursor, "toPts": to, "limit": 200], generation)
            events += reply.updates
            minAvailable = reply.int("minAvailablePts")
            guard reply.bool("hasMore"), let next = reply.int("nextPts"), next > cursor else { break }
            cursor = next
        }
        return (events, minAvailable)
    }

    // MARK: Delivery and read

    /// The range was received by the device. Acknowledgements of a chat accumulate and go in one call.
    private func acknowledge(_ chatID: Int64, _ range: ClosedRange<Int64>) {
        if let done = acked[chatID], done.lowerBound <= range.lowerBound, range.upperBound <= done.upperBound { return }
        acked[chatID] = Self.hull(acked[chatID], range)
        pendingAcks[chatID] = Self.hull(pendingAcks[chatID], range)
        scheduleAck(chatID)
    }

    private func scheduleAck(_ chatID: Int64) {
        guard ackTimers[chatID] == nil else { return }
        ackTimers[chatID] = Task {
            await sleep(Self.ackDelay)
            await self.flushAck(chatID)
        }
    }

    private func flushAck(_ chatID: Int64) async {
        guard !Task.isCancelled else { return }
        let (started, connection) = (visitor, generation)
        ackTimers[chatID] = nil
        // Without a connection the range waits for the next catch-up.
        guard let channel, isSynced, let range = pendingAcks.removeValue(forKey: chatID) else { return }
        do {
            let body = try JSONSerialization.data(
                withJSONObject: ["chatId": chatID, "ptsMin": range.lowerBound, "ptsMax": range.upperBound])
            _ = try Reply("chat.updates.delivered", try await channel.request("chat.updates.delivered", body))
        } catch is SyncError {
            // `success: false` (`beyond chat head`) is a client error: must not be retried.
        } catch RSocketError.remote {
            // A server refusal on a live connection is not fixed by retrying.
        } catch {
            // Drop: retry is safe. Not after a reset: the range would go out on the next visitor's socket. Nor after the
            // server reset the chat: `acked` no longer covers the range then.
            guard started == visitor, let done = acked[chatID], Self.hull(done, range) == done else { return }
            pendingAcks[chatID] = Self.hull(pendingAcks[chatID], range)
            // The next connection has already caught up: its catch-up did not see this range.
            if connection != generation, isSynced { scheduleAck(chatID) }
        }
    }

    /// A range of shown messages was read (`chat.read`, explicit mode). The response carries no state, so the count is
    /// reduced by others' messages in the log that the range covered; if the log has none from others above the range,
    /// no unread remain at all. The next catch-up reconciles the count with the server.
    func markRead(_ chatID: Int64, _ range: ClosedRange<Int64>) async throws {
        _ = try await call("chat.read", ["chatId": chatID, "ptsMin": range.lowerBound, "ptsMax": range.upperBound], generation)
        let old = readPts[chatID] ?? 0
        guard range.upperBound > old else { return }
        readPts[chatID] = range.upperBound
        let before = unreadCount(chatID)
        let foreign = (timelines[chatID]?.events ?? []).filter(isForeignMessage).compactMap(\.pts)
        let fresh = Set(freshForeign[chatID] ?? [])
        if foreign.contains(where: { $0 > range.upperBound }) {
            let covered = foreign.filter { $0 > old && $0 <= range.upperBound && !fresh.contains($0) }.count
            serverUnread[chatID] = max(0, (serverUnread[chatID] ?? 0) - covered)
        } else {
            serverUnread[chatID] = 0
        }
        freshForeign[chatID] = freshForeign[chatID]?.filter { $0 > range.upperBound }
        if unreadCount(chatID) != before { feed.yield(.chats) }
    }

    /// Everything is read (`readToLatest`): for a count behind which the loaded feed has no messages at all.
    /// State is taken from the response: pts is not invented locally.
    func markRead(_ chatID: Int64) async throws {
        let reply = try await call("chat.read", ["chatId": chatID, "readToLatest": true], generation)
        let ptsMax = reply.int("ptsMax")
        if let ptsMax { readPts[chatID] = ptsMax }
        let before = unreadCount(chatID)
        serverUnread[chatID] = 0
        // A message that overtook the response stays unread.
        freshForeign[chatID] = freshForeign[chatID]?.filter { $0 > ptsMax ?? .max }
        if unreadCount(chatID) != before { feed.yield(.chats) }
    }

    /// The server count plus new messages from others. Not computed as a pts difference: pts counts non-messages too.
    func unreadCount(_ chatID: Int64) -> Int {
        (serverUnread[chatID] ?? 0) + (freshForeign[chatID]?.count ?? 0)
    }

    var totalUnread: Int {
        Set(serverUnread.keys).union(freshForeign.keys).reduce(0) { $0 + unreadCount($1) }
    }

    // MARK: Statuses of own messages

    private func raise(_ chatID: Int64, delivered: Int64?, read: Int64?) {
        let before = (peerDelivered[chatID], peerRead[chatID])
        if let read { peerRead[chatID] = max(peerRead[chatID] ?? 0, read) }
        // What is read is delivered.
        if let top = [delivered, read].compactMap({ $0 }).max() { peerDelivered[chatID] = max(peerDelivered[chatID] ?? 0, top) }
        if before != (peerDelivered[chatID], peerRead[chatID]) { feed.yield(.statuses(chatID: chatID)) }
    }

    /// Ask the server about the open chat if its window has own messages not marked as read.
    private func requestStatuses(_ chatID: Int64) {
        let read = peerRead[chatID] ?? 0
        let unsettled = timelines[chatID]?.events.contains {
            ($0.pts ?? 0) > read && $0.type == "NEW_MESSAGE" && !isForeignMessage($0)
        } ?? false
        guard isSynced, unsettled, !statusQueue.contains(chatID) else { return }
        statusQueue.append(chatID)
        guard statusRunner == nil else { return }
        let generation = generation
        // Calls go one at a time: that keeps the pause between them that the server requires.
        statusRunner = Task {
            while generation == self.generation, !self.statusQueue.isEmpty {
                await self.loadStatuses(self.statusQueue.removeFirst(), generation)
            }
            if generation == self.generation { self.statusRunner = nil }
        }
    }

    private func loadStatuses(_ chatID: Int64, _ generation: Int) async {
        guard let timeline = timelines[chatID] else { return }
        var after = max(timeline.lowerPts, peerRead[chatID] ?? 0)
        // ponytail: 5 pages of 200 own messages; a longer window stays without marks until the next catch-up.
        for _ in 0..<5 {
            // A real, non-replaceable pause: this is a server limit, not a logic timer.
            let wait = Self.statusInterval - Date().timeIntervalSince(lastStatusReply)
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
            // A refusal (including `RATE_LIMIT`) is not retried: marks arrive as live events or after the next
            // catch-up.
            let reply = try? await call("chat.statuses.get", ["chatId": chatID, "afterPts": after, "limit": 200], generation)
            lastStatusReply = Date()
            guard let reply else { return }
            let statuses = reply.objects("statuses")
            func top(_ flag: String) -> Int64? {
                statuses.filter { $0[flag] as? Bool == true }.compactMap { Reply.int($0["pts"]) }.max()
            }
            raise(chatID, delivered: top("isDelivered"), read: top("isRead"))
            guard reply.bool("hasMore"), let last = statuses.compactMap({ Reply.int($0["pts"]) }).max(), last > after else { return }
            after = last
        }
    }

    private func isForeignMessage(_ event: UpdateEnvelope) -> Bool {
        guard event.type == "NEW_MESSAGE", let sender = Reply.int(field("senderId", of: event)) else { return false }
        return sender != ownUserID
    }

    /// Message text and side for the feed. `nil`: the event is not a message.
    func message(_ event: UpdateEnvelope) -> (text: String, isOwn: Bool)? {
        guard event.type == "NEW_MESSAGE" else { return nil }
        return (field("text", of: event) as? String ?? "", !isForeignMessage(event))
    }

    private func field(_ key: String, of event: UpdateEnvelope) -> Any? {
        ((try? JSONSerialization.jsonObject(with: event.json) as? [String: Any])?["event"] as? [String: Any])?[key]
    }

    // MARK: Sending

    /// App snapshot for the `app` object. `setScreen` sends it anew.
    func setAppContext(_ context: AppContext) { appContext = context }

    /// The message is queued and sent in order; without a connection it waits for one.
    /// `nil`: the text is empty or longer than 4096 characters: the composer does not allow that.
    @discardableResult
    func send(
        _ text: String, to destination: OutgoingMessage.Destination,
        replyTo: Int64? = nil, mediaID: Int64? = nil, proactive: ProactiveSend? = nil
    ) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // An attachment is sent without a caption too.
        guard !text.isEmpty || mediaID != nil, text.utf16.count <= Self.maxTextLength else { return nil }
        var chatID: Int64?
        if case .chat(let known) = destination { chatID = known }
        let draft = OutgoingMessage(
            id: UUID().uuidString.lowercased(), destination: destination, chatID: chatID, text: text, queuedAt: now(),
            state: .sending, replyTo: replyTo, mediaID: mediaID, proactive: proactive)
        outbox.append(draft)
        feed.yield(.outbox)
        startPump()
        return draft.id
    }

    /// "Retry" on an unsent message. Same `clientMessageId`.
    func retry(_ id: String) {
        update(id) { draft in
            guard case .failed = draft.state else { return }
            draft.state = .sending
            draft.queuedAt = now()
        }
        startPump()
    }

    /// Remove the unsent one.
    func discard(_ id: String) {
        guard let index = outbox.firstIndex(where: { $0.id == id }), case .failed = outbox[index].state else { return }
        outbox.remove(at: index)
        feed.yield(.outbox)
    }

    private func startPump() {
        guard pump == nil, isSynced else { return }
        pump = Task { await self.runPump() }
    }

    /// One message at a time: the order on the server matches the one on screen.
    private func runPump() async {
        defer { pump = nil }
        while let draft = outbox.first(where: { $0.state == .sending }) {
            guard now().timeIntervalSince(draft.queuedAt) < Self.idempotencyWindow else {
                // The server may have forgotten `clientMessageId`: a silent retry would risk a duplicate.
                update(draft.id) { $0.state = .failed(.expired) }
                continue
            }
            if await attempt(draft, generation) { continue }
            // Not delivered. On a live connection, retry after a pause; without one the next catch-up picks up the
            // queue.
            guard isSynced else { return }
            await sleep(Self.resendDelay)
            guard isSynced else { return }
        }
    }

    /// `true`: the message's fate is decided, accepted or refused. `false`: no response, retry.
    private func attempt(_ draft: OutgoingMessage, _ generation: Int) async -> Bool {
        do {
            let chatID = try await resolve(draft.destination, generation)
            // The draft moves to the real chatId in one step and before sending.
            if draft.chatID != chatID { update(draft.id) { $0.chatID = chatID } }
            let app = try JSONSerialization.jsonObject(with: JSONEncoder().encode(appContext.wire))
            var body: [String: Any] = ["chatId": chatID, "text": draft.text, "clientMessageId": draft.id, "app": app]
            // The server rejects an unknown key together with the message, so optional ones go only with a value.
            if draft.text.isEmpty { body["text"] = NSNull() }
            if let replyTo = draft.replyTo { body["replyToMessageId"] = replyTo }
            if let mediaID = draft.mediaID { body["mediaId"] = mediaID }
            if let proactive = draft.proactive { body.merge(proactive.fields) { _, new in new } }
            // Shopify cart pointer (section 14). Whatever the server answers about it, it does not affect the message.
            let pointer = cart.binding.pointer
            if let pointer { body["shopifyCart"] = ["cartId": pointer.map { $0 as Any } ?? NSNull()] }
            let reply = try await call("chat.send", body, generation)
            // `status: FAILED` arrives with `messageId: 0`, `pts: 0` and no reason.
            guard reply.fields["status"] as? String != "FAILED", let pts = reply.int("pts"), pts > 0 else {
                update(draft.id) { $0.state = .failed(.refused(nil)) }
                return true
            }
            if let messageID = reply.int("messageId") {
                cart.binding.sent(chatID: chatID, messageID: messageID, pointer: pointer, answer: .init(reply.fields["shopifyCart"]))
            }
            if (timelines[chatID]?.localPts ?? 0) >= pts {
                remove(draft.id) // own event arrived before the response
            } else {
                update(draft.id) { $0.state = .sent(pts: pts) }
            }
        } catch SyncError.refused(_, let code) {
            update(draft.id) { $0.state = .failed(code == "OPEN_DIALOGS_LIMIT_REACHED" ? .conversationLimit : .refused(code)) }
        } catch SyncError.malformed {
            update(draft.id) { $0.state = .failed(.refused(nil)) }
        } catch RSocketError.remote(let remote) where remote.gateway?.retryable != true {
            update(draft.id) { $0.state = .failed(.refused(remote.gateway?.code)) }
        } catch {
            return false // drop, timeout, no connection: retrying with the same `clientMessageId` is safe
        }
        return true
    }

    /// The chat is not created in advance, otherwise an empty conversation appears in the inbox: only with the first
    /// message.
    private func resolve(_ destination: OutgoingMessage.Destination, _ generation: Int) async throws -> Int64 {
        func created(_ route: String, _ body: [String: Any]) async throws -> Int64 {
            guard let id = try await call(route, body, generation).int("chatId") else { throw SyncError.malformed(route: route) }
            return id
        }
        switch destination {
        case .chat(let id):
            return id
        case .first:
            if let firstChatID { return firstChatID }
            let id = try await created("chat.start", [:])
            firstChatID = id
            return id
        case .new(let key):
            if let id = createdChats[key] { return id }
            // ponytail: `chats.create` has no idempotency key; a retry after a lost response creates
            // a second empty conversation. Fixed with a key on the backend, not here.
            // A task of its own: cancelling one of those waiting does not fail the others.
            let task = creating[key] ?? Task {
                defer { if generation == self.generation { creating[key] = nil } }
                let id = try await created("chats.create", ["type": "USER"])
                createdChats[key] = id
                return id
            }
            creating[key] = task
            _ = try await task.value
            // The visitor may have changed between the answer and this step: the chat is not theirs.
            guard let id = createdChats[key] else { throw SyncError.offline }
            return id
        }
    }

    /// Own server copy joined the log: the draft is no longer needed.
    private func settle(_ events: [UpdateEnvelope], in chatID: Int64) {
        guard !outbox.isEmpty else { return }
        let before = outbox.count
        for event in events {
            if let pts = event.pts { outbox.removeAll { $0.chatID == chatID && $0.state == .sent(pts: pts) } }
            // Only the sender's copy of the event carries `clientMessageId`: it may overtake the `chat.send` response.
            if event.type == "NEW_MESSAGE", let id = field("clientMessageId", of: event) as? String { outbox.removeAll { $0.id == id } }
        }
        if outbox.count != before { feed.yield(.outbox) }
    }

    private func update(_ id: String, _ change: (inout OutgoingMessage) -> Void) {
        guard let index = outbox.firstIndex(where: { $0.id == id }) else { return }
        let before = outbox[index]
        change(&outbox[index])
        if outbox[index] != before { feed.yield(.outbox) }
    }

    private func remove(_ id: String) {
        guard let index = outbox.firstIndex(where: { $0.id == id }) else { return }
        outbox.remove(at: index)
        feed.yield(.outbox)
    }

    // MARK: Screen routes

    /// A chat screen request: reactions, cards, forms, attachments. Body and response are JSON objects.
    /// `success: false` arrives as the `SyncError.refused` error with the server code.
    func request(_ route: String, _ body: Data) async throws -> Data {
        guard let channel else { throw SyncError.offline }
        return try await reporting(route) {
            let data = try await channel.request(route, body)
            _ = try Reply(route, data)
            return data
        }
    }

    /// A request without a response. Without a connection it is silently dropped: typing is not caught up.
    func signal(_ route: String, _ body: Data) async { await channel?.fire(route, body) }

    /// The real chat for attachments: a file cannot be uploaded until the chat exists (`media.upload.prepare`).
    func chatID(for destination: OutgoingMessage.Destination) async throws -> Int64 {
        try await resolve(destination, generation)
    }

    /// The chat behind a screen's destination, once it exists. Kept after the first message has left the outbox: a
    /// screen that was covered meanwhile finds its conversation too.
    func knownChat(_ destination: OutgoingMessage.Destination) -> Int64? {
        switch destination {
        case .chat(let id): id
        case .first: firstChatID
        case .new(let key): createdChats[key]
        }
    }

    // MARK: Requests

    private func call(_ route: String, _ body: [String: Any], _ generation: Int) async throws -> Reply {
        guard let channel, generation == self.generation else { throw SyncError.offline }
        return try await reporting(route) {
            let data = try await channel.request(route, JSONSerialization.data(withJSONObject: body))
            guard generation == self.generation else { throw SyncError.offline }
            return try Reply(route, data)
        }
    }

    /// Reports an answer the SDK cannot read and a request the gateway refused for good. A refusal in the answer itself
    /// is left to whoever asked: most of them are ordinary.
    private func reporting<Result>(_ route: String, _ request: () async throws -> Result) async throws -> Result {
        do { return try await request() } catch {
            switch error {
            case SyncError.malformed:
                report("\(route): unreadable response")
            case RSocketError.remote(let remote) where remote.gateway?.retryable != true && remote.gateway?.code != "GATEWAY_AUTH_TOKEN_INVALID":
                report("\(route): refused, \((remote.gateway?.code).loggedCode)")
            default: break
            }
            throw error
        }
    }

    private static func hull(_ a: ClosedRange<Int64>?, _ b: ClosedRange<Int64>) -> ClosedRange<Int64> {
        guard let a else { return b }
        return min(a.lowerBound, b.lowerBound)...max(a.upperBound, b.upperBound)
    }
}

/// A route response: a JSON object with `success`. Lives only within one actor step.
private struct Reply {
    let fields: [String: Any]

    init(_ route: String, _ data: Data) throws {
        guard let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SyncError.malformed(route: route)
        }
        guard fields["success"] as? Bool != false else {
            throw SyncError.refused(route: route, code: (fields["errorCode"] ?? fields["code"] ?? fields["message"]) as? String)
        }
        self.fields = fields
    }

    /// A number outside the plausible range reads as absent, like in the event envelope.
    static func int(_ value: Any?) -> Int64? {
        (value as? NSNumber).map(\.int64Value).flatMap { $0.magnitude <= 1 << 53 ? $0 : nil }
    }
    func int(_ key: String) -> Int64? { Self.int(fields[key]) }
    func bool(_ key: String) -> Bool { fields[key] as? Bool ?? false }
    func objects(_ key: String) -> [[String: Any]] { fields[key] as? [[String: Any]] ?? [] }

    /// Response events in stream envelopes. A corrupted envelope is skipped, as in the stream.
    var updates: [UpdateEnvelope] {
        objects("updates").compactMap { update in
            (try? JSONSerialization.data(withJSONObject: update)).flatMap { UpdateEnvelope(json: $0) }
        }
    }
}
