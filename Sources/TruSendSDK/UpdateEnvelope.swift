import Foundation

/// The envelope of an `updates` stream event: native client spec, section 6.
///
/// Only the spine is validated. An unknown `type` and new fields pass; a `chatId` or `pts` of the wrong type,
/// or a missing `timestamp`, `event` or `type`, and the envelope is dropped while the stream lives on.
struct UpdateEnvelope: Equatable, Sendable {
    let timestamp: Int64
    let type: String
    /// Absent for events outside a chat.
    let chatID: Int64?
    /// Absent for ephemeral events: they are not caught up.
    let pts: Int64?
    /// The whole source JSON: the event fields are parsed by whoever knows its type.
    let json: Data

    private struct Spine: Decodable {
        struct Event: Decodable {
            let type: String
            let chatId: Int64?
            let pts: Int64?
        }

        let timestamp: Int64
        let event: Event
    }

    static let plausible: ClosedRange<Int64> = 0...(1 << 53)

    /// `nil` means the spine is corrupted. Non-integer and string numbers do not pass here, so `NaN` never appears
    /// in the cursor arithmetic.
    init?(json: Data) {
        guard let spine = try? JSONDecoder().decode(Spine.self, from: json) else { return nil }
        // Identifiers and pts are counters: a negative one, or one above what JSON carries exactly, is corruption.
        // The cursor arithmetic then has room and cannot overflow.
        guard [spine.timestamp, spine.event.chatId ?? 0, spine.event.pts ?? 0].allSatisfy(Self.plausible.contains) else { return nil }
        timestamp = spine.timestamp
        type = spine.event.type
        chatID = spine.event.chatId
        pts = spine.event.pts
        self.json = json
    }
}
