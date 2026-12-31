import Foundation

/// Help Center REST: the server contract. Reading goes without a token.
extension PublicAPI {
    /// `GET /public/knowledge/collections`: collections with sections and articles.
    func collections(appID: String) async throws -> [HelpCollection] {
        try await knowledge("collections", appID: appID).objects("collections").compactMap(HelpCollection.init)
    }

    /// `GET /public/knowledge/articles`: flat list in pages. `next` — cursor of the next one; `nil` — the end.
    func articles(appID: String, limit: Int = 20, cursor: String? = nil) async throws -> (articles: [HelpArticle], next: String?) {
        var query = [URLQueryItem(name: "limit", value: "\(limit)")]
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        let response = try await knowledge("articles", appID: appID, query: query)
        return (response.objects("articles").compactMap(HelpArticle.init), response.string("nextCursor"))
    }

    /// `GET /public/knowledge/search`. The server rejects an empty query: the screen sends from two characters.
    func search(appID: String, query: String, limit: Int = 20) async throws -> [HelpArticle] {
        let query = [URLQueryItem(name: "query", value: query), URLQueryItem(name: "limit", value: "\(limit)")]
        return try await knowledge("search", appID: appID, query: query).objects("articles").compactMap(HelpArticle.init)
    }

    /// `GET /public/knowledge/article` together with the edit date.
    func articleBody(appID: String, slug: String) async throws -> HelpArticleBody {
        let response = try await knowledge("article", appID: appID, query: [URLQueryItem(name: "articleSlug", value: slug)])
        guard let article = response.object("article").flatMap(HelpArticleBody.init) else {
            throw APIError.unavailable("no article in the response")
        }
        return article
    }

    /// `POST /public/knowledge/article/feedback`: article rating. A repeat from the same `visitorId` replaces the
    /// previous one, so 👎 goes at once and the comment as a second request.
    func articleFeedback(appID: String, slug: String, helpful: Bool, comment: String?, visitorID: UUID) async throws {
        var body: JSON = ["articleSlug": slug, "helpful": helpful, "visitorId": visitorID.uuidString.lowercased()]
        if let comment { body["comment"] = String(decoding: Array(comment.utf16.prefix(HelpLimits.comment)), as: UTF16.self) }
        _ = try await knowledge("article/feedback", appID: appID, body: body)
    }

    /// `POST /public/knowledge/answer`: AI answer as an SSE stream. A refusal before the stream comes as a single
    /// `error` frame.
    func answer(appID: String, query: String, locale: String, bearer: String?) -> AsyncThrowingStream<AnswerFrame, Error> {
        var request = URLRequest(url: baseURL.appendingPathComponent("/public/knowledge/answer"))
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue(origin, forHTTPHeaderField: "Origin")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        let question = String(decoding: Array(query.utf16.prefix(HelpLimits.question)), as: UTF16.self)
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["appId": appID, "query": question, "locale": locale])
        return AsyncThrowingStream { continuation in
            let task = Task { [self, request] in
                do {
                    let (bytes, response) = try await session.bytes(for: request)
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard status == 200 else {
                        var body = Data()
                        for try await byte in bytes.prefix(4096) { body.append(byte) }
                        noteStatus(status, request, nil)
                        let refusal = ((try? JSONSerialization.jsonObject(with: body)) as? JSON).flatMap(AnswerFrame.init)
                        if case .error? = refusal { continuation.yield(refusal!) } else {
                            continuation.yield(.error(code: "http_\(status)", retryable: status == 429 || status >= 500))
                        }
                        return continuation.finish()
                    }
                    for try await line in bytes.lines {
                        if let frame = AnswerFrame(line: line) { continuation.yield(frame) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func knowledge(_ path: String, appID: String, query: [URLQueryItem] = [], body: JSON? = nil) async throws -> JSON {
        let json: JSON
        if let body {
            json = try await post("/public/knowledge/" + path, body.merging(["appId": appID]) { own, _ in own })
        } else {
            json = try await get("/public/knowledge/" + path, [URLQueryItem(name: "appId", value: appID)] + query)
        }
        // A semantic refusal (`INVALID_CURSOR`, no organization) comes as 200 with `success: false`.
        guard json.bool("success") != false else { throw APIError.refused(status: 200, reason: nil, message: json.string("message")) }
        return json
    }
}

/// Server limits in UTF-16 units, as Kotlin counts.
enum HelpLimits {
    static let comment = 4000
    static let question = 500
}

extension SyncEngine {
    /// Everything Home and the list need from synchronization, in one hop into the actor.
    struct Inbox: Equatable, Sendable {
        var isSynced = false
        var rows: [ConversationRow] = []
    }

    /// ponytail: each chat's feed is rebuilt on every change — up to 50 chats with a window of 50 events each.
    /// If it becomes noticeable, keep the chat's last message in the engine itself.
    func inbox() -> Inbox {
        let snapshots = Dictionary(previews.map { ($0.chatID, $0.json) }, uniquingKeysWith: { first, _ in first })
        let rows = Set(snapshots.keys).union(timelines.keys).compactMap { chatID in
            ConversationRow(
                chatID: chatID, snapshot: snapshots[chatID], unread: unreadCount(chatID),
                tail: timelines[chatID]?.events ?? [], ownID: ownUserID)
        }
        return Inbox(isSynced: isSynced, rows: ConversationRow.sorted(rows))
    }
}

extension Core {
    /// `visitorId` of an article rating, the same until the visitor changes or the launch ends. While the visitor has
    /// none of their own, a random one: no new one is created for a rating, and a repeated rating after a restart is
    /// then counted twice.
    var feedbackVisitor: UUID {
        get async {
            if let ratingVisitor { return ratingVisitor }
            let epoch = inputEpoch
            // In the middle of a visitor change `auth` still names the previous person.
            let known = forgettingVisitor == 0 ? await auth.visitorID : nil
            // The visitor changed meanwhile: this rating is the previous person's.
            guard epoch == inputEpoch else { return known ?? UUID() }
            let visitor = ratingVisitor ?? known ?? UUID()
            ratingVisitor = visitor
            return visitor
        }
    }

    /// The list was pulled down: the `chats.previews` snapshot is requested anew, a closed connection is retried.
    func refreshConversations() async {
        retryConnection()
        await engine.refreshPreviews()
        // The request goes in its own task: keep the indicator while the response is in flight, not hide it in the
        // same frame.
        try? await Task.sleep(nanoseconds: 600_000_000)
    }
}
