//
//  AppleIDCredentialStore.swift
//  TLocation
//

import Foundation
import Security

/// The one Apple ID TLocation renews its own signature with.
///
/// Kept in the Keychain as `WhenUnlockedThisDeviceOnly`: never synced to
/// iCloud Keychain, never in a backup, unreadable while the phone is locked.
/// This file is the only code that reads it, and `SigningRenewer` is its only
/// caller, so the password has exactly one way out of the device: the
/// `tlr_fetch_profile` login to Apple.
enum AppleIDCredentialStore {
    struct Credential {
        let email: String
        let password: String
    }

    private static let service = "vn.truongkma.tlocation.apple-id"

    static func load() -> Credential? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let attributes = item as? [String: Any],
              let email = attributes[kSecAttrAccount as String] as? String,
              let data = attributes[kSecValueData as String] as? Data,
              let password = String(data: data, encoding: .utf8)
        else { return nil }
        return Credential(email: email, password: password)
    }

    /// The signed-in email without touching the password, for display.
    static var email: String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return (item as? [String: Any])?[kSecAttrAccount as String] as? String
    }

    /// Replaces whatever was stored: there is only ever one Apple ID.
    @discardableResult
    static func save(_ credential: Credential) -> Bool {
        delete()
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: credential.email,
            kSecValueData as String: Data(credential.password.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
