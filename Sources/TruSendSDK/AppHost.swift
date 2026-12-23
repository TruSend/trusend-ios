import Foundation

/// App host for the `Origin` header: native client spec, section 1.
/// One rule for iOS, Android and the Portal.
enum AppHost {
    static let suffix = "apps.trusend.ai"

    /// `nil` if no parts remain in the bundle ID after cleanup.
    static func host(bundleID: String) -> String? {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789.-")
        let cleaned = String(bundleID.lowercased().map { allowed.contains($0) ? $0 : "-" })
        let parts = cleaned
            .split(separator: ".")
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "-")) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : (parts + [suffix]).joined(separator: ".")
    }

    static func origin(bundleID: String) -> String? {
        host(bundleID: bundleID).map { "https://\($0)" }
    }
}
