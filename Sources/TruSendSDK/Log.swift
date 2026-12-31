import Foundation
import os

/// SDK log: level and app callback (native client spec, section 10).
/// Records never contain tokens, `installationId`, message text or email: they are not passed here.
final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var currentLevel = TruSend.LogLevel.error
    private var currentSink: (@Sendable (TruSend.LogEntry) -> Void)?
    private var currentReports: ErrorReports?
    private let system = Logger(subsystem: "ai.trusend.sdk", category: "sdk")

    var level: TruSend.LogLevel {
        get { lock.withLock { currentLevel } }
        set { lock.withLock { currentLevel = newValue } }
    }

    var sink: (@Sendable (TruSend.LogEntry) -> Void)? {
        get { lock.withLock { currentSink } }
        set { lock.withLock { currentSink = newValue } }
    }

    /// Where failures go besides the log. Absent in tests.
    var reports: ErrorReports? {
        get { lock.withLock { currentReports } }
        set { lock.withLock { currentReports = newValue } }
    }

    /// The SDK or its server failed: a line in the log and a report to TruSend. What the visitor, the network or the
    /// app has caused is an ordinary record.
    func failure(_ message: String) {
        self(.error, message)
        report(message)
    }

    /// A failure whose line in the log is written by whoever made the request, or not at all. The level of the log is
    /// the app's business and does not matter here.
    func report(_ message: String) { reports?.add(message) }

    func callAsFunction(_ level: TruSend.LogLevel, _ message: @autoclosure () -> String) {
        let (allowed, sink) = lock.withLock { (level <= currentLevel, currentSink) }
        guard allowed, level != .off else { return }
        let entry = TruSend.LogEntry(date: Date(), level: level, message: message())
        system.log(level: level == .error ? .error : .info, "\(entry.message, privacy: .public)")
        sink?(entry)
    }
}
