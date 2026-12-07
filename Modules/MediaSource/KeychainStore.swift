import Foundation
import Security

public nonisolated struct StorageCredential: Sendable, Equatable {
    public let username: String
    public let password: String

    public init(username: String, password: String) {
        self.username = username
        self.password = password
    }
}

public nonisolated protocol CredentialStoring: Sendable {
    func saveCredential(for sourceID: String, credential: StorageCredential) throws
    func loadCredential(for sourceID: String) throws -> StorageCredential?
    func deleteCredential(for sourceID: String) throws
}

nonisolated enum KeychainError: LocalizedError, Sendable {
    case saveFailed(OSStatus)
    case loadFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .saveFailed(let status): "Failed to save credential to Keychain (OSStatus: \(status))."
        case .loadFailed(let status): "Failed to load credential from Keychain (OSStatus: \(status))."
        }
    }
}

public nonisolated final class KeychainStore: CredentialStoring, @unchecked Sendable {
    private struct CredentialPayload: Codable {
        let username: String
        let password: String
    }

    public init() {}

    private func baseQuery(for sourceID: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: sourceID,
            kSecAttrAccount as String: "com.xiongzhipeng.Enchron.credentials"
        ]
    }

    public func saveCredential(for sourceID: String, credential: StorageCredential) throws {
        let jsonData: Data
        do {
            jsonData = try JSONEncoder().encode(CredentialPayload(username: credential.username, password: credential.password))
        } catch {
            throw KeychainError.saveFailed(errSecParam)
        }
        let query = baseQuery(for: sourceID)
        SecItemDelete(query as CFDictionary)
        var addQuery = query
        addQuery[kSecValueData as String] = jsonData
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.saveFailed(status) }
    }

    public func loadCredential(for sourceID: String) throws -> StorageCredential? {
        var query = baseQuery(for: sourceID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError.loadFailed(status) }
        guard let data = result as? Data, let payload = try? JSONDecoder().decode(CredentialPayload.self, from: data) else {
            throw KeychainError.loadFailed(errSecDecode)
        }
        return StorageCredential(username: payload.username, password: payload.password)
    }

    public func deleteCredential(for sourceID: String) throws {
        let status = SecItemDelete(baseQuery(for: sourceID) as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound { throw KeychainError.saveFailed(status) }
    }
}
