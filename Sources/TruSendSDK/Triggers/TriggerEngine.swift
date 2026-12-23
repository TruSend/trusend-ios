import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Triggers in the app: loading, lifecycle signals, impression accounting and analytics events.
/// `TriggerRules` decides what to show and when; here is only what the rules and server need.
///
/// Without storage consent there are no triggers, as in the widget: impression accounting is a record of visitor
/// behavior, and without it "once" and "first visit" would repeat on every launch.
@MainActor
final class TriggerEngine {
    private static let storeKey = "triggers"
    /// The server returns the response with `max-age=300`; the SDK has no HTTP cache, so the lifetime is kept here.
    static let freshFor: TimeInterval = 300

    private let appID: String
    private let api: PublicAPI
    private let auth: Authenticator
    private let log: Log
    private let now: () -> Date

    private var response: TriggersResponse?
    private var loadedAt: Date?
    private var loading = false
    private var ledger = TriggerLedger()
    /// App launch: the `sessionId` of events and `proactiveContext`. Lives in memory and changes with the visitor.
    private(set) var sessionID = UUID().uuidString.lowercased()
    /// Time on screen for this launch: the accumulated total and the start of the current segment.
    private var onScreen: TimeInterval = 0
    private var foregroundSince: Date?
    /// Triggers arrived: the chat screen tries to show a proactive message.
    var onLoad: (() -> Void)?

    init(appID: String, api: PublicAPI, auth: Authenticator, log: Log, now: @escaping () -> Date = { Date() }) {
        (self.appID, self.api, self.auth, self.log, self.now) = (appID, api, auth, log, now)
        foregroundSince = now()
        readStored()
    }

    /// Launched before the first unlock: the record is not readable yet, and nothing is written over it.
    private var unread = true

    /// Also called by the core when the device has been unlocked.
    func readStored() {
        guard unread, !auth.secrets.isLocked else { return }
        unread = false
        // A record exists, so this is not the first launch. Without consent it is not on disk,
        // and the launch counts as first.
        if let stored = auth.preferences.string(for: Self.storeKey).flatMap({ try? JSONDecoder().decode(TriggerLedger.Visitor.self, from: Data($0.utf8)) }) {
            ledger.visitor = stored
            ledger.visitor.launches += 1
        }
        persist()
    }

    var isLoaded: Bool { response != nil }

    /// Chat opened: triggers are requested if there are none or the response is stale.
    func load() {
        guard !loading, loadedAt.map({ now().timeIntervalSince($0) >= Self.freshFor }) ?? true else { return }
        loading = true
        Task {
            defer { loading = false }
            guard await auth.consent else { return }
            do {
                let fresh = try await api.triggers(appID: appID)
                (response, loadedAt) = (fresh, now())
                let skipped = fresh.triggers.compactMap { trigger in TriggerRules.inapplicable(trigger).map { "\(trigger.id) — \($0)" } }
                log(.debug, "triggers: \(fresh.triggers.count), unparsed \(fresh.dropped), not for apps: \(skipped.joined(separator: "; "))")
                onLoad?()
            } catch {
                log(.error, "triggers not loaded: \(error.logged)")
            }
        }
    }

    func setForeground(_ foreground: Bool) {
        if foreground {
            foregroundSince = foregroundSince ?? now()
        } else if let since = foregroundSince {
            onScreen += now().timeIntervalSince(since)
            foregroundSince = nil
        }
    }

    /// What to show in a chat the visitor has just opened. Records nothing: `shown` marks the impression.
    func choose(chatIsEmpty: Bool, chatIsActive: Bool, teamIsAvailable: Bool?) async -> TriggerRules.Choice? {
        guard let response, await auth.consent else { return nil }
        let signals = TriggerRules.Signals(
            now: now(), secondsInApp: onScreen + (foregroundSince.map { now().timeIntervalSince($0) } ?? 0),
            teamIsAvailable: teamIsAvailable, isIdentified: await auth.isIdentified, device: Self.device,
            language: (Locale.preferredLanguages.first ?? "en").lowercased(), region: (Locale.current as NSLocale).countryCode,
            chatIsEmpty: chatIsEmpty, chatIsActive: chatIsActive)
        return TriggerRules.pick(response.triggers, rules: response.rules, ledger: ledger, signals: signals)
    }

    /// A proactive message or form is on screen: the impression is counted, `FIRED` and `SEEN` sent to the server.
    /// Returns what the visitor's first reply will carry, or `nil` if the message does not ask to pass context
    /// (`carryContext`).
    func shown(_ choice: TriggerRules.Choice) -> ProactiveSend? {
        for trigger in [choice.nudge] + choice.actions {
            ledger.record(trigger, at: now())
            report(trigger.id, "FIRED")
        }
        // The chat was opened by the visitor and is on screen: what is shown is seen at once.
        report(choice.nudge.id, "SEEN")
        persist()
        log(.info, "trigger \(choice.nudge.id) shown, actions: \(choice.actions.count)")
        guard case .message(_, carryContext: true) = choice.nudge.action else { return nil }
        return ProactiveSend(triggerID: choice.nudge.id, actionIDs: choice.actions.map(\.id), appID: appID, sessionID: sessionID)
    }

    /// The visitor replied to the proactive message or submitted the form.
    func engaged(_ triggerID: Int64) { report(triggerID, "ENGAGED") }

    func visitorWrote() {
        guard !ledger.visitor.chatted else { return }
        ledger.visitor.chatted = true
        persist()
    }

    /// `identify` and `logout`: the previous visitor's impressions and `sessionId` do not pass to the next. After
    /// logout it is a new person, and the visitor record starts over; sign-in keeps it for the same person.
    func visitorChanged(forget: Bool) {
        if forget { unread = false }
        sessionID = UUID().uuidString.lowercased()
        ledger = TriggerLedger(visitor: forget ? .init() : ledger.visitor)
        persist()
    }

    /// Consent given: the record is written to disk; withdrawn: it is erased.
    func consentChanged() { persist() }

    private func persist() {
        guard !unread else { return }
        Task {
            // State is read after the wait: whichever write arrives last, it is fresh.
            let consent = await auth.consent
            let json = (try? JSONEncoder().encode(ledger.visitor)).map { String(decoding: $0, as: UTF8.self) }
            auth.preferences.set(consent ? json : nil, for: Self.storeKey)
        }
    }

    private func report(_ triggerID: Int64, _ event: String) {
        Task { [api, appID, sessionID] in
            await api.triggerEvent(appID: appID, triggerID: triggerID, sessionID: sessionID, event: event, device: Self.device)
        }
    }

    /// `deviceType` of events and the `DEVICE_TYPE` condition.
    static var device: String {
        #if canImport(UIKit)
        UIDevice.current.userInterfaceIdiom == .pad ? "TABLET" : "MOBILE"
        #else
        "DESKTOP"
        #endif
    }
}
