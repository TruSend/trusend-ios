import Foundation

enum SDKVersion {
    /// Format from native client spec, section 3: `ios-<semver>`, up to 64 characters.
    static let current = "ios-0.1.7"
}

/// REST refusal. HTTP codes are honest (native client spec, section 8): the client tells final from "retry later".
enum APIError: Error, Equatable, Sendable {
    /// 4xx except 429: retrying is useless. `reason` and `message` come from the response body.
    case refused(status: Int, reason: String?, message: String?)
    /// 429. `retryAfter` is the seconds from the `Retry-After` header.
    case rateLimited(retryAfter: TimeInterval?)
    /// 5xx, network, unreadable response: retry after a pause.
    case unavailable(String)
    /// The server disabled chat in this client (`client.supported: false`): version disabled or SDK not in the plan.
    /// `reason` is passed as received; an unfamiliar reason is still a refusal.
    case unsupported(reason: String)
}

extension Error {
    /// For the log: the status and the refusal code. The server's free text may echo what the visitor wrote.
    var logged: String {
        switch self as? APIError {
        case .refused(let status, let reason, _): "HTTP \(status), \(reason.loggedCode)"
        case .rateLimited: "rate limited"
        case .unavailable(let what): what
        case .unsupported(let reason): "unsupported, \(Optional(reason).loggedCode)"
        case nil: "\(type(of: self))"
        }
    }
}

/// Where a consent decision came from (native client spec, section 3).
enum ConsentSource: String, Sendable {
    /// The app called `TruSend.setConsent`.
    case hostAPI = "HOST_API"
    /// The visitor answered the SDK's own banner.
    case banner = "WIDGET_BANNER"
}

/// The backend's public REST: `SdkPublicHttpController` in the server contract.
struct PublicAPI: Sendable {
    static let production = URL(string: "https://api.trusend.ai")!

    let baseURL: URL
    /// `https://<app host>`: without it the organization's allowlist answers 403.
    let origin: String
    let session: URLSession
    /// See `Log.report`.
    var report: @Sendable (String) -> Void = { _ in }

    /// SDK session: no app cookies or cache. `Set-Cookie` from responses is discarded (native client spec, section 3).
    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 20
        return URLSession(configuration: configuration)
    }

    /// `POST /public/sdk/anon-token`. Returns a token; the token's `sub` equals `visitorID`.
    func anonToken(appID: String, visitorID: UUID) async throws -> String {
        let body = ["appId": appID, "visitorId": visitorID.uuidString.lowercased(), "sdkVersion": SDKVersion.current]
        return try await token(from: post("/public/sdk/anon-token", body))
    }

    /// `POST /public/sdk/session` with anonymous merge. Returns the `merge` outcome (see the server contract).
    /// The SDK does not use the short session token from the response: the socket is opened with the app's token.
    func mergeAnonymous(appID: String, token: String, anonToken: String) async throws -> String? {
        try await post("/public/sdk/session", ["appId": appID, "token": token, "anonToken": anonToken])["merge"] as? String
    }

    /// `GET /public/sdk/config`, always with `sdkVersion`: by it the server may refuse this client (native client
    /// spec, section 10). An unknown `appId` comes back as 200 with `success: false`.
    func config(appID: String) async throws -> OrgConfig {
        let response = try await get("/public/sdk/config", [URLQueryItem(name: "appId", value: appID), URLQueryItem(name: "sdkVersion", value: SDKVersion.current)])
        // The `client` key is checked before parsing `config`: a refusal has no `config`.
        if let client = response["client"] as? [String: Any], client["supported"] as? Bool == false {
            throw APIError.unsupported(reason: client["reason"] as? String ?? "")
        }
        guard response["success"] as? Bool != false, let config = OrgConfig(response["config"]) else {
            throw APIError.refused(status: 200, reason: nil, message: response["message"] as? String)
        }
        return config
    }

    /// `GET /public/knowledge/article`: a published article by `slug` (see the server contract). No token needed.
    /// `format` is `MARKDOWN`, `HTML` or `SLATE_JSON`.
    func article(appID: String, slug: String) async throws -> (title: String, content: String, format: String) {
        let response = try await get("/public/knowledge/article", [URLQueryItem(name: "appId", value: appID), URLQueryItem(name: "articleSlug", value: slug)])
        guard response["success"] as? Bool != false, let article = response["article"] as? [String: Any],
              let title = article["title"] as? String, let content = article["content"] as? String else {
            throw APIError.refused(status: 200, reason: nil, message: response["message"] as? String)
        }
        return (title, content, (article["contentFormat"] as? String ?? "MARKDOWN").uppercased())
    }

    /// `POST /public/knowledge/article/view`: view counter (see the server contract). Response ignored, no retry.
    func articleViewed(appID: String, slug: String, visitorID: UUID) async {
        _ = try? await post("/public/knowledge/article/view", ["appId": appID, "articleSlug": slug, "visitorId": visitorID.uuidString.lowercased()])
    }

    /// `GET /public/sdk/triggers`: active triggers and `globalRules`. No `locale`: the app has nowhere to show trigger
    /// questions (`questions`). An unknown `appId` comes back as 200 with `success: false`.
    func triggers(appID: String) async throws -> TriggersResponse {
        let response = try await get("/public/sdk/triggers", [URLQueryItem(name: "appId", value: appID)])
        guard response["success"] as? Bool == true else {
            throw APIError.refused(status: 200, reason: nil, message: response["message"] as? String)
        }
        return TriggersResponse(response)
    }

    /// `POST /public/sdk/triggers/event`: `FIRED`, `SEEN`, `ENGAGED`, `DISMISSED`. Analytics: response ignored, no
    /// retry. `pageUrl` is not sent: an app has no pages.
    func triggerEvent(appID: String, triggerID: Int64, sessionID: String, event: String, device: String) async {
        _ = try? await post("/public/sdk/triggers/event", [
            "appId": appID, "triggerId": triggerID, "sessionId": sessionID, "eventType": event, "deviceType": device,
        ])
    }

    /// `POST /public/sdk/consent`: records the decision in the evidence log. Response ignored, no retry
    /// (see the server contract): a lost record does not affect storing `visitorId`.
    func recordConsent(appID: String, visitorID: UUID?, decision: String, source: ConsentSource, consent: OrgConfig.Consent, at date: Date) async {
        let body: [String: Any] = [
            "appId": appID, "visitorId": visitorID.map { $0.uuidString.lowercased() } ?? NSNull(),
            "decision": decision, "source": source.rawValue, "consentTextHash": OrgConfig.Consent.hash(consent.text),
            "privacyPolicyUrl": consent.privacyPolicyURL, "timestamp": ISO8601DateFormatter().string(from: date),
        ]
        _ = try? await post("/public/sdk/consent", body)
    }

    /// `POST /public/sdk/translate`. Returns translations by `id`.
    func translate(appID: String, items: [String: String], target: String, chatID: Int64?, token: String) async throws -> [String: String] {
        var body: [String: Any] = [
            "appId": appID, "targetLang": target, "items": items.map { ["id": $0.key, "text": $0.value] },
        ]
        if let chatID { body["chatId"] = chatID }
        let response = try await post("/public/sdk/translate", body, bearer: token)
        guard response["success"] as? Bool != false else {
            throw APIError.refused(status: 200, reason: nil, message: response["message"] as? String)
        }
        let translated = response["items"] as? [[String: Any]] ?? []
        return translated.reduce(into: [:]) { result, item in
            if let id = item["id"] as? String, let text = item["text"] as? String { result[id] = text }
        }
    }

    /// `POST /public/sdk/device/update`: device token change without a socket, and logout (see the server contract).
    /// Public callback: no visitor token and no `Origin`. `token: nil` is sent as `null` and removes the installation.
    /// Known and unknown installations get the same response.
    func deviceUpdate(appID: String, installationID: String, token: String?) async throws {
        _ = try await post(
            "/public/sdk/device/update", ["appId": appID, "installationId": installationID, "token": token ?? NSNull()], origin: false)
    }

    private func token(from response: [String: Any]) throws -> String {
        guard let token = response["token"] as? String, !token.isEmpty else { throw APIError.unavailable("no token in the response") }
        return token
    }

    func get(_ path: String, _ query: [URLQueryItem]) async throws -> [String: Any] {
        var url = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        url.queryItems = query
        // `URLComponents` leaves `+` as is, and the server reads it as a space: "C++" would arrive as "C  ".
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return try await send(URLRequest(url: url.url!))
    }

    func post(_ path: String, _ body: [String: Any], bearer: String? = nil, origin: Bool = true) async throws -> [String: Any] {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try await send(request, origin: origin)
    }

    func send(_ prepared: URLRequest, origin sendsOrigin: Bool = true) async throws -> [String: Any] {
        var request = prepared
        if sendsOrigin { request.setValue(origin, forHTTPHeaderField: "Origin") }

        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) } catch {
            let ns = error as NSError
            throw APIError.unavailable("\(ns.domain) \(ns.code)")
        }
        guard let http = response as? HTTPURLResponse else { throw APIError.unavailable("not HTTP") }
        // The edge's 429 comes without a body, so the body is optional.
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        noteStatus(http.statusCode, request, json["reason"] as? String)
        switch http.statusCode {
        case 200:
            return json
        case 429:
            throw APIError.rateLimited(retryAfter: http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init))
        case 400..<500:
            throw APIError.refused(
                status: http.statusCode, reason: json["reason"] as? String, message: json["message"] as? String)
        default:
            throw APIError.unavailable("HTTP \(http.statusCode)")
        }
    }

    /// Reports a server that failed or did not understand the SDK. Sign-in, access, an absent article and the rate limit
    /// are ordinary answers. The path carries no ids; the query may, so it is left out.
    func noteStatus(_ status: Int, _ request: URLRequest, _ reason: String?) {
        guard status >= 400, ![401, 403, 404, 429].contains(status) else { return }
        report("HTTP \(status) \(request.url?.path ?? ""), \(reason.loggedCode)")
    }
}

/// Organization settings from `GET /public/sdk/config`. The core needs sign-in mode and consent; screens read the
/// rest.
struct OrgConfig: Equatable, Sendable {
    struct Consent: Equatable, Sendable {
        /// Consent banner is on. Without it, decision records are not sent even on `setConsent`.
        let enabled: Bool
        let privacyPolicyURL: String
        let text: String

        /// djb2 over UTF-16 units in base36, as in the web widget and on the server. Empty text gives `45h`.
        static func hash(_ text: String) -> String {
            String(text.utf16.reduce(UInt32(5381)) { ($0 &* 33) ^ UInt32($1) }, radix: 36)
        }
    }

    /// `ANONYMOUS` or `AUTHENTICATED`. A string: an unknown value does not break parsing.
    let authMode: String
    let consent: Consent
    /// The organization's switch for error reports, shared with the web widget. A missing field means on.
    let errorReportingEnabled: Bool
    /// The whole `config` object. Sorted keys: the same settings loaded again compare equal.
    let json: Data

    init?(_ value: Any?) {
        guard let config = value as? [String: Any], let json = try? JSONSerialization.data(withJSONObject: config, options: .sortedKeys) else { return nil }
        let consent = config["consent"] as? [String: Any]
        authMode = (config["install"] as? [String: Any])?["authMode"] as? String ?? ""
        self.consent = Consent(
            enabled: consent?["enabled"] as? Bool ?? false,
            privacyPolicyURL: consent?["privacyPolicyUrl"] as? String ?? "", text: consent?["text"] as? String ?? "")
        errorReportingEnabled = (config["general"] as? [String: Any])?["errorReportingEnabled"] as? Bool ?? true
        self.json = json
    }

    /// Whether error reports may be sent. `nil`: the visitor has not answered the consent banner yet.
    /// - Parameter answer: the storage consent; `nil` until the visitor or the app has decided.
    func allowsReports(consent answer: Bool?) -> Bool? {
        guard errorReportingEnabled else { return false }
        return answer ?? (consent.enabled ? nil : true)
    }
}
