//
//  KeychainClient.swift
//  Hex
//
//  Minimal wrapper over the macOS Keychain for storing small secrets (currently
//  the Gemini API key). Values are stored as generic passwords scoped to this
//  app's bundle id, so they are encrypted at rest by the OS instead of living in
//  the plaintext settings JSON.
//

import Dependencies
import Foundation
import HexCore
import Security

private let keychainLogger = HexLog.settings

struct KeychainClient {
	/// Returns the stored string for `account`, or nil if absent.
	var get: @Sendable (_ account: String) -> String?
	/// Creates or updates the stored string for `account`.
	var set: @Sendable (_ account: String, _ value: String) -> Void
	/// Removes any stored value for `account`.
	var delete: @Sendable (_ account: String) -> Void
}

extension KeychainClient: DependencyKey {
	static var liveValue: Self {
		.init(
			get: { account in
				let query: [String: Any] = [
					kSecClass as String: kSecClassGenericPassword,
					kSecAttrService as String: HexLog.subsystem,
					kSecAttrAccount as String: account,
					kSecReturnData as String: true,
					kSecMatchLimit as String: kSecMatchLimitOne,
				]
				var item: CFTypeRef?
				let status = SecItemCopyMatching(query as CFDictionary, &item)
				guard status == errSecSuccess else {
					if status != errSecItemNotFound {
						keychainLogger.error("Keychain read failed (\(status)) for account \(account, privacy: .public)")
					}
					return nil
				}
				guard let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
					return nil
				}
				return value
			},
			set: { account, value in
				guard let data = value.data(using: .utf8) else { return }
				let query: [String: Any] = [
					kSecClass as String: kSecClassGenericPassword,
					kSecAttrService as String: HexLog.subsystem,
					kSecAttrAccount as String: account,
				]
				let update: [String: Any] = [kSecValueData as String: data]
				let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
				switch status {
				case errSecSuccess:
					break
				case errSecItemNotFound:
					var insert = query
					insert[kSecValueData as String] = data
					let addStatus = SecItemAdd(insert as CFDictionary, nil)
					if addStatus != errSecSuccess {
						keychainLogger.error("Keychain add failed (\(addStatus)) for account \(account, privacy: .public)")
					}
				default:
					keychainLogger.error("Keychain update failed (\(status)) for account \(account, privacy: .public)")
				}
			},
			delete: { account in
				let query: [String: Any] = [
					kSecClass as String: kSecClassGenericPassword,
					kSecAttrService as String: HexLog.subsystem,
					kSecAttrAccount as String: account,
				]
				let status = SecItemDelete(query as CFDictionary)
				if status != errSecSuccess, status != errSecItemNotFound {
					keychainLogger.error("Keychain delete failed (\(status)) for account \(account, privacy: .public)")
				}
			}
		)
	}

	/// Benign no-op values for tests/previews so reducers that read the keychain
	/// on launch don't fail.
	static let testValue = Self(
		get: { _ in nil },
		set: { _, _ in },
		delete: { _ in }
	)

	static let previewValue = testValue
}

extension DependencyValues {
	var keychain: KeychainClient {
		get { self[KeychainClient.self] }
		set { self[KeychainClient.self] = newValue }
	}
}
