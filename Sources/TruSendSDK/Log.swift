import Foundation
import os

/// SDK log: level and app callback (native client spec, section 10). The SDK sends no telemetry of its own.
/// Records never contain tokens, `installationId`, message text or email: they are not passed here.
final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var currentLevel = TruSend.LogLevel.error
    private var currentSink: (@Sendable (TruSend.LogEntry) -> Void)?
    private let system = Logger(subsystem: "ai.trusend.sdk", category: "sdk")

    var level: TruSend.LogLevel {
        get { lock.withLock { currentLevel } }
        set { lock.withLock { currentLevel = newValue } }
    }

    var sink: (@Sendable (TruSend.LogEntry) -> Void)? {
        get { lock.withLock { currentSink } }
        set { lock.withLock { currentSink = newValue } }
    }

    func callAsFunction(_ level: TruSend.LogLevel, _ message: @autoclosure () -> String) {
        let (allowed, sink) = lock.withLock { (level <= currentLevel, currentSink) }
        guard allowed, level != .off else { return }
        let entry = TruSend.LogEntry(date: Date(), level: level, message: message())
        system.log(level: level == .error ? .error : .info, "\(entry.message, privacy: .public)")
        sink?(entry)
    }
}
