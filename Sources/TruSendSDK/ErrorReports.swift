import Foundation

/// SDK failures sent to TruSend: native client spec, section 10. A small sender of our own and not Sentry's SDK: that
/// one takes over the crash handling of the whole app and gets in the way of the app's own Sentry.
///
/// A report says what failed, in which SDK version, on which OS and device model, for which organization. It never says
/// who the visitor is or what they wrote. A lost connection is not a failure. Crashes are not caught.
final class ErrorReports: @unchecked Sendable {
    /// Per launch, and every failure once: a broken server must not turn each phone into a stream of reports.
    static let limit = 20

    private let send: @Sendable (String) -> Void
    private let lock = NSLock()
    private var isAllowed: Bool?
    private var seen: Set<String> = []
    private var waiting: [String] = []

    init(send: @escaping @Sendable (String) -> Void) { self.send = send }

    func add(_ failure: String) {
        let goes = lock.withLock {
            guard isAllowed != false, seen.count < Self.limit, seen.insert(failure).inserted else { return false }
            if isAllowed == nil { waiting.append(failure) }
            return isAllowed == true
        }
        if goes { send(failure) }
    }

    /// `nil`: not known yet, failures wait in memory. Nothing leaves the device before a `true`.
    func allow(_ answer: Bool?) {
        let ready = lock.withLock {
            isAllowed = answer
            guard let answer else { return [String]() }
            defer { waiting = [] }
            return answer ? waiting : []
        }
        ready.forEach(send)
    }
}

extension ErrorReports {
    /// The key only lets reports in, it reads nothing: like the one in the web widget, it is public.
    private static let project = URL(string: "https://o4511914851762176.ingest.de.sentry.io/api/4512696972476496/envelope/")!
    private static let key = "fcbbd48adfe572e10cbbb02a35effae0"

    /// No retry: a lost report changes nothing for the visitor.
    convenience init(appID: String, session: URLSession) {
        self.init { failure in
            Task { _ = try? await session.data(for: Self.request(failure, appID: appID)) }
        }
    }

    static func request(_ failure: String, appID: String, device: AppContext = .current()) throws -> URLRequest {
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let version = String(SDKVersion.current.dropFirst("ios-".count))
        #if DEBUG
        let environment = "development"
        #else
        let environment = "production"
        #endif
        let event: [String: Any] = [
            // Not "cocoa": for it the server writes down the sender's IP address. The empty place stops it from working
            // out the visitor's city by that address.
            "event_id": id, "platform": "other", "level": "error", "logger": "ai.trusend.sdk", "message": failure,
            "release": "trusend-ios@\(version)", "environment": environment, "tags": ["app_id": appID],
            "user": ["geo": [String: String]()],
            "contexts": ["os": ["name": "iOS", "version": device.osVersion ?? ""], "device": ["model": device.deviceModel ?? ""]],
            "sdk": ["name": "trusend.ios", "version": version, "settings": ["infer_ip": "never"]],
        ]
        var request = URLRequest(url: project)
        request.httpMethod = "POST"
        request.setValue("application/x-sentry-envelope", forHTTPHeaderField: "Content-Type")
        request.setValue("Sentry sentry_version=7, sentry_client=trusend-ios/\(version), sentry_key=\(key)", forHTTPHeaderField: "X-Sentry-Auth")
        request.httpBody = Data("{\"event_id\":\"\(id)\"}\n{\"type\":\"event\"}\n".utf8) + (try JSONSerialization.data(withJSONObject: event))
        return request
    }
}
