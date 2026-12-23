import Foundation

/// In-memory log of one chat: the covered pts range and the events in it. Native client spec, section 4.
///
/// The covered range is `(lowerPts, localPts]`. Below `lowerPts` is history, loaded on request.
/// Above `localPts` events wait in `ahead` until their neighbors arrive: delivery order is not guaranteed.
struct ChatTimeline: Equatable, Sendable {
    let chatID: Int64
    /// Lower bound of the covered range, not included in it.
    private(set) var lowerPts: Int64
    /// Events up to this pts are applied without gaps.
    private(set) var localPts: Int64
    /// `fromPts <= minAvailablePts`: nothing more to load above.
    private(set) var historyExhausted: Bool
    /// Events of the covered range in ascending pts. `SKIPPED` is here too: pts advances, nothing to show.
    private(set) var events: [UpdateEnvelope] = []
    private var ahead: [Int64: UpdateEnvelope] = [:]

    /// The chat is known by its head: `headPts` from `sync.getDifference`. No events yet.
    init(chatID: Int64, headPts: Int64) {
        self.chatID = chatID
        lowerPts = headPts
        localPts = headPts
        historyExhausted = headPts == 0
    }

    /// Internal gap `(from, to]`: an event ahead has arrived, but its neighbors before it have not.
    var gap: (from: Int64, to: Int64)? {
        ahead.keys.min().map { (localPts, $0 - 1) }
    }

    /// A live event. Returns the events that joined the log in sequence: the event itself and those waiting for it.
    /// A duplicate and an event without pts yield nothing.
    mutating func apply(_ event: UpdateEnvelope) -> [UpdateEnvelope] {
        guard let pts = event.pts, pts > localPts else { return [] }
        ahead[pts] = event
        return drain()
    }

    /// The server's answer for the range `(from, to]`: catch-up or closing a gap.
    /// The range counts as covered even if the answer lacks some pts: the server answered honestly, no need to repeat.
    mutating func cover(from: Int64, to: Int64, with page: [UpdateEnvelope]) -> [UpdateEnvelope] {
        for event in page {
            if let pts = event.pts, pts > localPts { ahead[pts] = event }
        }
        // The answer starts above the known part: a gap remains between `localPts` and `from`, the next request closes
        // it.
        guard from <= localPts, to > localPts else { return drain() }
        let covered = ahead.keys.filter { $0 <= to }.sorted()
        let applied = covered.compactMap { ahead.removeValue(forKey: $0) }
        events.append(contentsOf: applied)
        localPts = to
        return applied + drain()
    }

    /// A history page `(from, lowerPts]`. Returns the added events in ascending pts.
    mutating func prepend(from: Int64, page: [UpdateEnvelope], minAvailablePts: Int64?) -> [UpdateEnvelope] {
        guard from < lowerPts else { return [] }
        let older = page
            .filter { ($0.pts ?? .max) <= lowerPts && ($0.pts ?? .min) > from }
            .sorted { ($0.pts ?? 0) < ($1.pts ?? 0) }
        events.insert(contentsOf: older, at: 0)
        lowerPts = from
        historyExhausted = from <= (minAvailablePts ?? 0)
        return older
    }

    private mutating func drain() -> [UpdateEnvelope] {
        var applied: [UpdateEnvelope] = []
        while let next = ahead.removeValue(forKey: localPts + 1) {
            applied.append(next)
            localPts += 1
        }
        events.append(contentsOf: applied)
        return applied
    }
}
