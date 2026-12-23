#if canImport(UIKit)
import QuickLook
import UIKit

// Visitor actions on the chat screen: attachments, reactions, answer rating, cards, forms, consent, translation.
extension ChatViewController {
    // MARK: Attachments

    /// Files from camera, photo library, "Files" and clipboard: validation and cards above the composer.
    /// `unreadable`: some of the picked files could not be read or cleaned of their metadata and were left out.
    func attach(_ files: [URL], unreadable: Bool = false) {
        var problem = unreadable ? strings("attachment.error.unsupportedType") : nil
        for file in files {
            if let key = Attachments.problem(with: file, alreadyChosen: pending.count) {
                problem = strings(key)
            } else {
                pending.append(Attachments.pending(file))
            }
        }
        composer.setAttachments(pending)
        composer.setAttachMenu(picker.menu(strings: strings, from: self, room: UploadRules.maxCount - pending.count))
        composerNotice = problem
    }

    func startUpload(_ id: UUID) {
        guard let destination else { return }
        Task {
            // A file can't be uploaded while there is no chat: conversation first, then attachments.
            guard let chat = try? await core.engine.chatID(for: destination) else {
                changeBatch(id) { batch in batch.items.indices.forEach { if batch.items[$0].mediaID == nil { batch.items[$0].failed = true } } }
                return
            }
            // The visitor changed while the chat was being created: nothing is uploaded.
            guard isCurrent(id) else { return }
            if chatID == nil {
                chatID = chat
                reload()
            }
            let waiting = uploads.first { $0.id == id }?.items.indices.filter { uploads.first { $0.id == id }?.items[$0].mediaID == nil } ?? []
            // No more than three files at once: the phone's network is shared between them.
            await withTaskGroup(of: Void.self) { group in
                var queue = waiting.makeIterator()
                for _ in 0..<3 { if let index = queue.next() { group.addTask { await self.upload(id, index, chat) } } }
                while await group.next() != nil { if let index = queue.next() { group.addTask { await self.upload(id, index, chat) } } }
            }
            await finishUpload(id, chat)
        }
    }

    /// The batch still belongs to the visitor the app is serving. False from the moment the visitor changes, also
    /// for a screen that is off screen and has not forgotten the previous one yet.
    private func isCurrent(_ id: UUID) -> Bool {
        visitorEpoch == core.visitorEpoch && uploads.contains { $0.id == id }
    }

    private func changeBatch(_ id: UUID, _ change: (inout UploadBatch) -> Void) {
        guard let at = uploads.firstIndex(where: { $0.id == id }) else { return }
        change(&uploads[at])
        render()
    }

    private func upload(_ id: UUID, _ index: Int, _ chat: Int64) async {
        guard let attachment = uploads.first(where: { $0.id == id })?.items[index].attachment else { return }
        changeBatch(id) { ($0.items[index].failed, $0.items[index].progress) = (false, 0) }
        do {
            let prepared = try await core.call("media.upload.prepare", [
                "fileName": attachment.name, "fileSize": attachment.size, "mimeType": attachment.mime, "chatId": chat,
            ])
            guard let mediaID = prepared.int("mediaId"), mediaID > 0, let target = prepared.string("uploadUrl").flatMap(URL.web) else {
                throw SyncError.malformed(route: "media.upload.prepare")
            }
            guard isCurrent(id) else { return }
            var request = URLRequest(url: target)
            request.httpMethod = "PUT"
            request.setValue(attachment.mime, forHTTPHeaderField: "Content-Type")
            let progress = UploadProgress { value in
                Task { @MainActor [weak self] in
                    // Redraw every five percent, not on every packet.
                    guard let self, let shown = uploads.first(where: { $0.id == id })?.items[index].progress, value - shown >= 0.05 else { return }
                    changeBatch(id) { $0.items[index].progress = value }
                }
            }
            let (_, response) = try await Attachments.session.upload(for: request, fromFile: attachment.fileURL, delegate: progress)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw SyncError.offline }
            guard isCurrent(id) else { return }
            var confirm: [String: Any] = ["mediaId": mediaID]
            if let tag = http.value(forHTTPHeaderField: "ETag") { confirm["s3ETag"] = tag.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
            if attachment.isImage, let image = UIImage(contentsOfFile: attachment.fileURL.path) {
                confirm["width"] = Int(image.size.width * image.scale)
                confirm["height"] = Int(image.size.height * image.scale)
            }
            _ = try await core.call("media.upload.confirm", confirm)
            changeBatch(id) { ($0.items[index].mediaID, $0.items[index].progress) = (mediaID, 1) }
        } catch {
            changeBatch(id) { $0.items[index].failed = true }
        }
    }

    /// All files are on the server: one goes as a regular message, several as an album.
    private func finishUpload(_ id: UUID, _ chat: Int64) async {
        guard isCurrent(id), let batch = uploads.first(where: { $0.id == id }), batch.items.allSatisfy({ $0.mediaID != nil }) else { return }
        let ids = batch.items.compactMap(\.mediaID)
        if ids.count == 1 {
            post(batch.caption, to: .chat(chat), replyTo: batch.replyTo, mediaID: ids[0], proactive: batch.proactive)
        } else {
            var body: [String: Any] = ["chatId": chat, "items": ids.enumerated().map { index, mediaID -> [String: Any] in
                // Each file has its own idempotency key, the same on retry.
                var item: [String: Any] = ["mediaId": mediaID, "clientMessageId": "\(id.uuidString.lowercased())-\(index)"]
                if index == 0, !batch.caption.isEmpty { item["caption"] = batch.caption }
                return item
            }]
            if let reply = batch.replyTo { body["replyToMessageId"] = reply }
            if let proactive = batch.proactive { body.merge(proactive.fields) { _, new in new } }
            guard (try? await core.call("media.group.send", body)) != nil else { return changeBatch(id) { $0.sendFailed = true } }
        }
        uploads.removeAll { $0.id == id }
        render()
    }

    /// Retry only what did not get through: uploaded files are not uploaded again.
    func retryUpload(_ id: UUID) {
        changeBatch(id) { $0.sendFailed = false }
        startUpload(id)
    }

    func discardUpload(_ id: UUID) {
        uploads.removeAll { $0.id == id }
        render()
    }

    func openMedia(_ ids: [Int64], at index: Int) {
        Task { [epoch = core.visitorEpoch] in
            var files: [URL] = []
            var start = 0
            for (position, id) in ids.enumerated() {
                guard let file = await media.localFile(id) else { continue }
                if position == index { start = files.count }
                files.append(file)
            }
            // The visitor changed during the download: the previous person's file is not shown.
            guard epoch == core.visitorEpoch else { return }
            guard !files.isEmpty, presentedViewController == nil else {
                if files.isEmpty { composerNotice = strings("message.downloadFailed") }
                return
            }
            // The system preview renders what it is given. Only the types a visitor could send themselves get it; a
            // file the server names otherwise (HTML, SVG, a web archive) is offered for saving or another app.
            let shown = files.filter { UploadRules.previewable.contains($0.pathExtension.lowercased()) }
            guard let at = shown.firstIndex(of: files[start]) else {
                let share = UIActivityViewController(activityItems: [files[start]], applicationActivities: nil)
                share.popoverPresentationController?.sourceView = view
                share.popoverPresentationController?.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
                return show(share)
            }
            let source = MediaPreview(shown)
            preview = source
            let viewer = QLPreviewController()
            viewer.dataSource = source
            viewer.currentPreviewItemIndex = at
            show(viewer)
        }
    }

    // MARK: Messages

    func toggleExpanded(_ id: Int64) {
        expanded.formSymmetricDifference([id])
        stickToBottom = false
        render()
    }

    func hasReacted(_ emoji: String, to message: ChatMessage) -> Bool {
        localReactions[message.id]?[emoji] ?? ownUserID.map { message.reactions[emoji]?.contains($0) ?? false } ?? false
    }

    func toggleReaction(_ emoji: String, on id: Int64) {
        guard let chatID, let message = feed.messages.first(where: { $0.id == id }) else { return }
        let mine = hasReacted(emoji, to: message)
        localReactions[id, default: [:]][emoji] = !mine
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        render()
        Task {
            do {
                _ = try await core.call(mine ? "chat.reaction.remove" : "chat.reaction.add", ["chatId": chatID, "messageId": id, "emoji": emoji])
            } catch {
                localReactions[id]?[emoji] = mine
                render()
            }
        }
    }

    /// 👍: issue resolved. The first 👎 goes out as a message and AI answers again; the second in the same discussion
    /// hands off to the team.
    func rateAnswer(_ id: Int64, helpful: Bool) {
        guard let chatID, let destination else { return }
        // ponytail: without `DISCUSSION_CREATED` in the loaded window the discussion number is unknown, and no signal
        // is sent.
        let discussion = feed.discussionID
        let key = AnswerVerdicts.key(chat: chatID, discussion: discussion)
        guard let step = core.verdicts.rate(key, answer: id, helpful: helpful) else { return }
        render()
        guard case .signal(let outcome) = step else { return post(strings("ai.answer.resolved.noText"), to: destination) }
        guard let discussion else { return }
        Task {
            // `score` is not sent: the visitor's rating is an opinion, the server decides billing.
            let body: [String: Any] = ["chatId": chatID, "discussionId": discussion, "messageId": id, "outcome": outcome]
            if (try? await core.call("chat.resolution.signal", body)) == nil {
                core.verdicts.retract(key)
                render()
            }
        }
    }

    /// "Talk to a human" from the header menu: the same handoff signal as the second 👎. The server takes it from
    /// there: `DISCUSSION_HANDOFF`.
    func askForHuman(_ answerID: Int64) {
        guard let chatID, let discussion = feed.discussionID else { return }
        Task { [epoch = core.visitorEpoch] in
            let body: [String: Any] = ["chatId": chatID, "discussionId": discussion, "messageId": answerID, "outcome": "HANDOFF"]
            if (try? await core.call("chat.resolution.signal", body)) == nil, epoch == core.visitorEpoch { composerNotice = strings("error.general") }
        }
    }

    // MARK: Forms

    func setFormValue(_ key: String, _ name: String, _ value: String) {
        forms[key, default: FormState()].values[name] = value
    }

    private func updateForm(_ key: String, _ change: (inout FormState) -> Void) {
        var state = forms[key] ?? FormState()
        let errors = state.errors
        change(&state)
        // New errors in any form (pre-chat, email, copy, card) move focus to the first field with an error.
        if state.errors != errors, !state.errors.isEmpty { state.focusError = true }
        state.revision += 1
        forms[key] = state
        render()
    }

    /// Check before the server: required fields, email, phone. Returns per-field errors.
    private func problems(_ fields: [(name: String, type: String, required: Bool)], in key: String) -> [String: String] {
        let values = forms[key]?.values ?? [:]
        var errors: [String: String] = [:]
        for field in fields {
            let value = (values[field.name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if value.isEmpty || (field.type == "CHECKBOX" && value != "true") {
                if field.required { errors[field.name] = strings("prechat.error.required") }
            } else if field.type == "EMAIL", !FormCards.isEmail(value) {
                errors[field.name] = strings("prechat.error.email")
            } else if field.type == "PHONE", value.filter(\.isNumber).count < 5 {
                errors[field.name] = strings("prechat.error.phone")
            }
        }
        return errors
    }

    // MARK: Cart (native client spec, section 14)

    /// "Add to cart": the app adds the product, the SDK does not know its cart.
    func addToCart(_ product: ActionCard.Product, card: ActionCard, messageID: Int64) {
        let key = ProductButton.key(messageID: messageID, productRef: product.productRef, variantID: product.variantID)
        // While the handler runs, and after success, a tap does nothing.
        guard let handler = TruSend.onAddToCart, let variantID = product.variantID, forms[key]?.isBusy != true, forms[key]?.isDone != true else { return }
        setCartTile(key, card) { ($0.isBusy, $0.note) = (true, nil) }
        // The report's `eventId` is created here: one per tap.
        let add = chatID.map { CartAdd(chatID: $0, sourceMessageID: messageID, productRef: product.productRef, variantID: variantID) }
        let item = TruSend.CartItem(productRef: product.productRef, variantId: variantID, title: product.title, url: product.url, quantity: 1)
        Task { [weak self, core] in
            let result = await handler(item)
            // The report to the server does not wait for the tile and is sent even if the screen is closed: the
            // product is in cart.
            if case .added = result, let add { core.cartAdded(add) }
            guard let self else { return }
            setCartTile(key, card) { tile in
                tile.isBusy = false
                switch result {
                case .added: tile.isDone = true
                case .failed(let text):
                    let text = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    tile.note = text.isEmpty ? strings("chat.products.addFailed") : text
                }
            }
        }
    }

    private func setCartTile(_ key: String, _ card: ActionCard, _ change: (inout FormState) -> Void) {
        change(&forms[key, default: FormState()])
        // The message row is redrawn by its card's counter.
        updateForm("card:\(card.cardID)") { _ in }
    }

    func submitCard(_ card: ActionCard, messageID: Int64, actionID: String) {
        let key = "card:\(card.cardID)"
        let errors = problems(card.fields.map { ($0.name, $0.type, $0.required) }, in: key)
        guard errors.isEmpty, let chatID else { return updateForm(key) { ($0.errors, $0.focusError) = (errors, !errors.isEmpty) } }
        let values = (forms[key]?.values ?? [:]).filter { !$0.value.isEmpty }
        updateForm(key) { ($0.errors, $0.note, $0.isBusy) = ([:], nil, true) }
        Task {
            let reply = try? await core.call("chat.card.submit", [
                "chatId": chatID, "messageId": messageID, "cardId": card.cardID, "actionId": actionID, "values": values,
            ])
            updateForm(key) { form in
                form.isBusy = false
                guard let reply else { return form.note = strings("error.general") }
                if reply.bool("accepted") == true || reply.bool("alreadySubmitted") == true { return form.isDone = true }
                for error in reply.objects("errors") {
                    let text = strings(error.string("code") == "REQUIRED_FIELD" ? "prechat.error.required" : "error.validation")
                    // An error without a field: the card no longer accepts an answer.
                    if let field = error.string("field") { form.errors[field] = text } else { form.isBlocked = true }
                }
                (form.isBlocked, form.focusError) = (form.errors.isEmpty || form.isBlocked, !form.errors.isEmpty)
                if form.isBlocked { form.note = strings("chat.card.unavailable") }
            }
        }
    }

    /// The answer to a trigger form is a regular visitor message; an empty optional form just leaves the screen.
    func submitCollect() {
        guard let opener else { return }
        let errors = problems(opener.fields.map { ($0.id, $0.type.uppercased(), $0.required) }, in: "collect")
        guard errors.isEmpty else { return updateForm("collect") { $0.errors = errors } }
        let text = ProactiveOpener.answer(opener.fields, forms["collect"]?.values ?? [:])
        if !text.isEmpty {
            guard let destination else { return core.retryConnection() }
            post(text, to: destination, proactive: takeProactive())
        }
        collectAnswered = true
        stickToBottom = true
        render()
    }

    func submitPrechat() {
        let fields = config.preChatFields
        let errors = problems(fields.map { ($0.id, $0.type, $0.required) }, in: "prechat")
        guard errors.isEmpty else { return updateForm("prechat") { $0.errors = errors } }
        guard let chatID else { return updateForm("prechat") { $0.note = strings("error.general") } }
        let values = forms["prechat"]?.values ?? [:]
        let answers = fields.compactMap { field -> [String: Any]? in
            let value = (values[field.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : ["fieldId": field.id, "value": value]
        }
        updateForm("prechat") { ($0.errors, $0.note, $0.isBusy) = ([:], nil, true) }
        Task { [epoch = core.visitorEpoch] in
            let reply = try? await core.call("chat.prechat.submit", ["chatId": chatID, "answers": answers])
            guard epoch == core.visitorEpoch else { return }
            var rejected: [String: String] = [:]
            for error in reply?.objects("errors") ?? [] {
                guard let field = error.string("fieldId") else { continue }
                switch error.string("code") {
                case "INVALID_EMAIL": rejected[field] = strings("prechat.error.email")
                case "INVALID_PHONE": rejected[field] = strings("prechat.error.phone")
                case "OPTION_NOT_ALLOWED": rejected[field] = strings("error.validation")
                // Other codes are about organization settings: the visitor can't fix them, the form counts as
                // accepted.
                default: break
                }
            }
            if reply?.bool("accepted") == true, rejected.isEmpty {
                core.answeredForms.insert("prechat:\(chatID)")
            }
            updateForm("prechat") { form in
                form.isBusy = false
                form.errors = rejected
                if reply?.bool("accepted") != true { form.note = strings("error.general") }
            }
        }
    }

    // MARK: Conversation copy

    func loadTranscriptIfNeeded() {
        guard config.emailTranscriptMode != "OFF", feed.isClosed, let discussion = feed.discussionID,
              transcriptLoadedFor != discussion, state.isSynced else { return }
        transcriptLoadedFor = discussion
        if transcript.discussionID != discussion { transcript = TranscriptState() }
        refreshTranscript(of: discussion)
    }

    /// The server sends no events about the copy: while it is queued, read the state every 5 seconds, at most a
    /// minute. After that, on the next return to the screen.
    private func refreshTranscript(of discussion: Int64, after delay: UInt64 = 0) {
        transcriptRefresh?.cancel()
        transcriptRefresh = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            for _ in 0 ..< 12 {
                guard !Task.isCancelled, let core = self?.core else { return }
                let reply = try? await core.call("sdk.discussion.transcript.preferences.get", ["discussionId": discussion])
                guard !Task.isCancelled, let self, feed.discussionID == discussion else { return }
                if let reply {
                    transcript = TranscriptState(reply)
                    render()
                }
                guard transcript.isQueued else { return }
                try? await Task.sleep(nanoseconds: Self.transcriptPoll)
            }
        }
    }

    private static let transcriptPoll: UInt64 = 5_000_000_000

    func requestTranscript() { transcriptCall("sdk.discussion.transcript.request", ["clientRequestId": transcriptRequestID()]) }

    /// The same copy request on retries: the server recognizes it by `clientRequestId`.
    private func transcriptRequestID() -> String {
        if let id = forms["transcript"]?.values["requestId"] { return id }
        let id = UUID().uuidString.lowercased()
        setFormValue("transcript", "requestId", id)
        return id
    }

    private func transcriptCall(_ route: String, _ extra: [String: Any]) {
        guard let discussion = feed.discussionID else { return }
        var body: [String: Any] = extra.merging(["discussionId": discussion, "locale": strings.language]) { $1 }
        if transcript.email == nil {
            let email = (forms["transcript"]?.values["email"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard FormCards.isEmail(email) else { return updateForm("transcript") { $0.errors = ["email": strings("prechat.error.email")] } }
            body["email"] = email
        }
        transcriptRefresh?.cancel() // a reply to an earlier read must not override the reply to the request
        updateForm("transcript") { ($0.errors, $0.note, $0.isBusy) = ([:], nil, true) }
        Task { [epoch = core.visitorEpoch] in
            var note: String?
            do {
                let reply = try await core.call(route, body)
                // The visitor changed: the reply carries the previous person's email.
                guard epoch == core.visitorEpoch else { return }
                transcript = TranscriptState(reply)
                forms["transcript"]?.values["requestId"] = nil
                if transcript.isQueued { refreshTranscript(of: discussion, after: Self.transcriptPoll) }
            } catch SyncError.refused(_, let code) {
                switch code {
                case "EMAIL_REQUIRED": note = strings("prechat.error.email")
                case "NO_PUBLIC_MESSAGES": note = strings("transcript.empty")
                default: note = strings("transcript.unavailable")
                }
            } catch {
                note = strings("transcript.failed")
            }
            guard epoch == core.visitorEpoch else { return }
            updateForm("transcript") { ($0.isBusy, $0.note) = (false, note) }
        }
    }

    // MARK: Conversation rating

    func rate(_ discussion: Int64, _ rating: Int) {
        let key = "rating:\(discussion)"
        updateForm(key) { ($0.values["rating"], $0.note, $0.isBusy) = ("\(rating)", nil, true) }
        Task {
            var note: String?
            do { _ = try await core.call("discussions.rate", ["discussionId": discussion, "rating": rating]) } catch SyncError.refused(_, let code) {
                note = strings(code == "RATING_WINDOW_EXPIRED" || code == "EDIT_WINDOW_CLOSED" ? "csat.expired" : "error.general")
            } catch {
                note = strings("error.general")
            }
            updateForm(key) { form in
                (form.isBusy, form.note) = (false, note)
                if note != nil { form.values["rating"] = nil }
            }
        }
    }

    func submitRatingComment(_ discussion: Int64) {
        let key = "rating:\(discussion)"
        // The server accepts up to 2000 characters; longer is refused and the comment is lost.
        let comment = String((forms[key]?.values["comment"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(2000))
        guard !comment.isEmpty else { return updateForm(key) { $0.isDone = true } }
        updateForm(key) { ($0.note, $0.isBusy) = (nil, true) }
        Task {
            let sent = (try? await core.call("discussions.rate.comment", ["discussionId": discussion, "comment": comment])) != nil
            updateForm(key) { ($0.isBusy, $0.isDone, $0.note) = (false, sent, sent ? nil : strings("error.general")) }
        }
    }

    // MARK: Consent

    func decideConsent(_ granted: Bool) {
        core.setConsent(granted)
        (consentAsked, consentDeclined) = (true, !granted)
        refreshChrome()
    }

    func reopenConsent() {
        (consentAsked, consentDeclined) = (false, false)
        refreshChrome()
    }

    // MARK: Translation

    /// Offer translation when the team writes in a language other than the interface's. While translation is on, new
    /// answers are translated automatically. An answer already given (and remembered from a past launch) is not asked
    /// again.
    func considerTranslation() {
        guard core.translation.available else { return }
        let incoming = feed.messages.filter { !$0.isOwn && !$0.text.isEmpty }
        if core.translation.isOn {
            let fresh = incoming.filter { core.translation.texts[$0.id] == nil && !translating.contains($0.id) }
            if !fresh.isEmpty { translate(fresh) }
            return
        }
        guard !core.translation.asked, !offersTranslation,
              TranslationState.isForeign(incoming.map(\.text), interface: strings.language) else { return }
        offersTranslation = true
        render()
    }

    /// The offer button, the close cross and the menu toggle are the same answer.
    func answerTranslation(_ on: Bool) {
        core.translation.answer(on)
        render()
        refreshChrome()
        considerTranslation()
    }

    func toggleOriginal() {
        core.translation.toggleOriginal()
        render()
        refreshChrome()
    }

    private func translate(_ messages: [ChatMessage]) {
        // Request limit: 50 messages and 10 000 characters.
        var batch: [String: String] = [:]
        var size = 0
        for message in messages.suffix(50) where size + message.text.count <= 10_000 {
            batch["\(message.id)"] = message.text
            size += message.text.count
        }
        guard !batch.isEmpty else { return }
        translating.formUnion(batch.keys.compactMap { Int64($0) })
        // While the core waits out a `429`, messages stay in `translating`: not requested twice, nothing on screen.
        translations.append(Task {
            defer { translating.subtract(batch.keys.compactMap { Int64($0) }) }
            let translated: [String: String]
            do {
                translated = try await core.translate(batch, to: strings.language, chatID: chatID)
            } catch {
                // Network, 5xx, closed screen, visitor change: translation stays, we ask again with the next
                // feed update. A server refusal is already recorded by the core: no offer, no menu item.
                if !core.translation.available { render() }
                return
            }
            for (id, text) in translated { if let id = Int64(id) { core.translation.texts[id] = text } }
            render()
            refreshChrome()
        })
    }
}
#endif
