// Media server access tokens, kept in the login keychain instead of the library database.
// Generic password items: service "Luce Media Server", account "<kind>/<server ID>/<user ID>".
// Values are cached for the session, so the keychain is asked at most once per server per launch
// (with ad-hoc signing macOS asks the user again after each update; see README FAQ).

import Foundation
import Security

enum Keychain {
    /// Test runs with their own library (LUCE_LIBRARY_DIR) use their own service name
    static let service = ProcessInfo.processInfo.environment["LUCE_LIBRARY_DIR"] == nil ? "Luce Media Server" : "Luce Media Server (test)"
    private static let lock = NSLock()
    private static var cache: [String: String?] = [:]

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func get(_ account: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        if let hit = cache[account] { return hit }
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        let value = status == errSecSuccess ? (out as? Data).flatMap { String(data: $0, encoding: .utf8) } : nil
        if status != errSecSuccess && status != errSecItemNotFound { print("[keychain] read \(account): \(status)") }
        cache[account] = value
        return value
    }

    @discardableResult
    static func set(_ value: String, for account: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let data = Data(value.utf8)
        var status = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = query(account)
            q[kSecValueData as String] = data
            q[kSecAttrLabel as String] = service
            status = SecItemAdd(q as CFDictionary, nil)
        }
        if status != errSecSuccess { print("[keychain] write \(account): \(status)") }
        cache[account] = status == errSecSuccess ? value : nil
        return status == errSecSuccess
    }

    static func delete(_ account: String) {
        lock.lock(); defer { lock.unlock() }
        SecItemDelete(query(account) as CFDictionary)
        cache[account] = .some(nil)
    }
}
