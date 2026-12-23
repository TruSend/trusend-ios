import Foundation
import Security

/// Persistent SDK values. The protocol exists for tests without the Keychain.
protocol KeyValueStore: Sendable {
    func string(for key: String) -> String?
    /// `nil` erases the value. `false` means the store refused: the value stays in memory only.
    @discardableResult func set(_ value: String?, for key: String) -> Bool
}

/// Keychain: the anonymous `visitorId`. The value does not go into backups or to other devices.
/// The Keychain survives app deletion, so the value's owner checks it against consent from `DefaultsStore`.
struct KeychainStore: KeyValueStore {
    var service = "ai.trusend.sdk"

    func string(for key: String) -> String? {
        var query = base(key)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func set(_ value: String?, for key: String) -> Bool {
        let deleted = SecItemDelete(base(key) as CFDictionary)
        guard let value else { return deleted == errSecSuccess || deleted == errSecItemNotFound }
        var item = base(key)
        item[kSecValueData] = Data(value.utf8)
        // After first unlock: the value is also needed when handling a push on a locked screen.
        item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    private func base(_ key: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: key]
    }
}

/// Own `UserDefaults` suite: the consent decision. Removed together with the app.
struct DefaultsStore: KeyValueStore {
    var suite = "ai.trusend.sdk"

    func string(for key: String) -> String? {
        UserDefaults(suiteName: suite)?.string(forKey: key)
    }

    func set(_ value: String?, for key: String) -> Bool {
        guard let defaults = UserDefaults(suiteName: suite) else { return false }
        defaults.set(value, forKey: key)
        return true
    }
}
