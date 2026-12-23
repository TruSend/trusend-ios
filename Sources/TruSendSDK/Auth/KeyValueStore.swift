import Foundation
import Security

/// Persistent SDK values. The protocol exists for tests without the Keychain.
protocol KeyValueStore: Sendable {
    func string(for key: String) -> String?
    /// `nil` erases the value. `false` means the store refused: the value stays in memory only.
    @discardableResult func set(_ value: String?, for key: String) -> Bool
    /// The device has not been unlocked since it restarted: `nil` from `string(for:)` does not mean "no value".
    var isLocked: Bool { get }
}

extension KeyValueStore {
    var isLocked: Bool { false }
}

/// Keychain: the anonymous `visitorId` and the push installation. The values do not go into backups or to other
/// devices. The Keychain survives app deletion, so the values' owners check them against consent from `DefaultsStore`.
struct KeychainStore: KeyValueStore {
    /// Per app and organization: apps of one team that share a keychain group do not share a visitor, and a second
    /// `appId` in the same app starts clean.
    let service: String

    init(appID: String) {
        service = "ai.trusend.sdk.\(Bundle.main.bundleIdentifier ?? "").\(appID)"
        // Builds before the first release kept the values under one service for every app: they are not left behind.
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: "ai.trusend.sdk"] as CFDictionary)
    }

    func string(for key: String) -> String? {
        var query = base(key)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Any value of this service will do: they all become readable at the same moment. With none a mark is added, which
    /// a locked device refuses too: erasing the last value before the unlock does not look like the unlock. The mark
    /// says nothing about the visitor and is never erased.
    var isLocked: Bool {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status == errSecItemNotFound ? add("1", for: "unlocked") : status) == errSecInteractionNotAllowed
    }

    func set(_ value: String?, for key: String) -> Bool {
        // The new value could not be added after the old one is deleted.
        if value != nil, isLocked { return false }
        let deleted = SecItemDelete(base(key) as CFDictionary)
        guard let value else { return deleted == errSecSuccess || deleted == errSecItemNotFound }
        return add(value, for: key) == errSecSuccess
    }

    private func add(_ value: String, for key: String) -> OSStatus {
        var item = base(key)
        item[kSecValueData] = Data(value.utf8)
        // After first unlock: the value is also needed when handling a push on a locked screen.
        item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil)
    }

    private func base(_ key: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: key]
    }
}

/// Own `UserDefaults` suite: the consent decision. Removed together with the app.
struct DefaultsStore: KeyValueStore {
    var suite: String

    func string(for key: String) -> String? {
        UserDefaults(suiteName: suite)?.string(forKey: key)
    }

    func set(_ value: String?, for key: String) -> Bool {
        guard let defaults = UserDefaults(suiteName: suite) else { return false }
        defaults.set(value, forKey: key)
        return true
    }
}

extension DefaultsStore {
    /// One suite per organization: consent given to one is not consent to another.
    init(appID: String) {
        self.init(suite: "ai.trusend.sdk." + appID.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        // The suite of the versions that kept one for every organization.
        UserDefaults.standard.removePersistentDomain(forName: "ai.trusend.sdk")
    }
}
