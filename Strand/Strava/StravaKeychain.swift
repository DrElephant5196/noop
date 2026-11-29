import Foundation
import Security
import StrandImport

/// Keychain storage for the Strava lane: the user's own API app credentials and the OAuth tokens.
/// Two generic-password items under one service. Never written to UserDefaults or disk in the clear.
/// Same delete-then-add, ThisDeviceOnly pattern as `OuraTokenStore` / `AIKeyStore`.
enum StravaKeychain {
    private static let service = "com.noop.strava"

    private static func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    @discardableResult
    private static func save<T: Encodable>(_ value: T, account: String) -> Bool {
        guard let data = try? JSONEncoder().encode(value) else { return false }
        SecItemDelete(query(account) as CFDictionary)
        var attrs = query(account)
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    private static func load<T: Decodable>(_ type: T.Type, account: String) -> T? {
        var q = query(account)
        q[kSecReturnData as String] = kCFBooleanTrue
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    // MARK: App credentials

    static var credentials: StravaAppCredentials? {
        guard let c = load(StravaAppCredentials.self, account: "app-credentials"), c.isComplete else { return nil }
        return c
    }

    @discardableResult
    static func saveCredentials(_ c: StravaAppCredentials) -> Bool { save(c, account: "app-credentials") }

    static func clearCredentials() { SecItemDelete(query("app-credentials") as CFDictionary) }

    // MARK: Tokens

    static var tokens: StravaTokens? { load(StravaTokens.self, account: "oauth-tokens") }

    @discardableResult
    static func saveTokens(_ t: StravaTokens) -> Bool { save(t, account: "oauth-tokens") }

    static func clearTokens() { SecItemDelete(query("oauth-tokens") as CFDictionary) }
}
