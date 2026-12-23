import Foundation

/// Token claims read by the SDK. The signature is not verified: that is the server's job.
struct JWTClaims: Equatable, Sendable {
    let expiresAt: Date?
    let issuedAt: Date?
    let subject: String?

    /// `nil` means not a JWT. The payload is base64url UTF-8: tokens may contain Cyrillic (native client spec, section
    /// 10).
    init?(token: String) {
        let segments = token.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count == 3 else { return nil }
        var base64 = segments[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        // Non-numeric `exp` and `iat` are ignored: `as? NSNumber` will not accept a string.
        expiresAt = (claims["exp"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
        issuedAt = (claims["iat"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
        subject = claims["sub"] as? String
    }

    /// When to ask for a new token: 5 minutes before `exp`; if the token lives under 10 minutes, at half its lifetime.
    /// `nil` means the token has no expiry, nothing to renew.
    func renewalDate(now: Date) -> Date? {
        guard let expiresAt else { return nil }
        let lifetime = expiresAt.timeIntervalSince(issuedAt ?? now)
        return lifetime < 600 ? expiresAt.addingTimeInterval(-lifetime / 2) : expiresAt.addingTimeInterval(-300)
    }
}
