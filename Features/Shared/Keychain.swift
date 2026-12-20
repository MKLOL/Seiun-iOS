//
//  Keychain.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  Minimal Keychain wrapper for per-device secrets that must never sync: the OpenAI API key and
//  the HTTP sync bearer token. Generic-password items keyed by an account string.
//

import Foundation
import Security

enum Keychain {
    /// Stores (or, with `nil`, removes) a secret string for `account`. Returns `true` on success.
    @discardableResult
    static func set(_ value: String?, for account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
        ]
        guard let value, !value.isEmpty else {
            let status = SecItemDelete(query as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let data = Data(value.utf8)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        if updateStatus == errSecItemNotFound {
            var add = query
            add.merge(attributes) { current, _ in current }
            return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    static func get(_ account: String) -> String? { try? read(account) }

    /// Distinguish an absent item from protected storage being unavailable before first unlock.
    static func read(_ account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return String(data: data, encoding: .utf8)
    }
}

/// Google Drive sync was removed from the app. Its OAuth tokens, client ID and saved choices
/// must not stay on the device after the feature that used them is gone.
enum RetiredDriveSync {
    static let accounts = ["accessToken", "refreshToken", "clientId"]
    static let settings = ["GoogleDriveHandler.rootFolderId", "GoogleDriveHandler.titleToFolderId", "TokenStorage.didClear",
                           "enableSync", "syncMode", "enableAutoSync", "googleClientId",
                           "statisticsEnableSync", "statisticsSyncMode", "sasayakiEnableSync"]
    private static let doneKey = "retiredDriveSync.removed"

    /// Runs until it has succeeded once: the Keychain can be locked when the app is launched
    /// in the background before the first unlock.
    static func removeLeftovers(defaults: UserDefaults = .standard, remove: (String) -> Bool = { Keychain.set(nil, for: $0) }) {
        guard !defaults.bool(forKey: doneKey) else { return }
        for key in settings { defaults.removeObject(forKey: key) }
        if accounts.map(remove).allSatisfy({ $0 }) { defaults.set(true, forKey: doneKey) }
    }
}

/// Account identifiers for Keychain-stored secrets.
enum SecretKeys {
    static let openAIApiKey = "moe.antimony.hoshi.openai_api_key"
    static let hostedLibraryToken = "com.ristache.seiun.dragos-games.library-token"
    static let httpSyncToken = "moe.antimony.hoshi.http_sync_token"
}
