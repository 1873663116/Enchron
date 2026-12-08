import Foundation
import MediaSource

nonisolated extension CredentialStoring {
    func loadCredential(for connectionInfo: FileBrowsingDomain.ConnectionInfo) throws -> StorageCredential? {
        if let credential = try loadCredential(for: connectionInfo.credentialSourceID) { return credential }
        let legacySourceID = connectionInfo.legacyCredentialSourceID
        guard legacySourceID != connectionInfo.credentialSourceID, let credential = try loadCredential(for: legacySourceID) else { return nil }
        let expected = connectionInfo.username?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stored = credential.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (stored.isEmpty ? "guest" : stored) == (expected.isEmpty ? "guest" : expected) else { return nil }
        try saveCredential(for: connectionInfo.credentialSourceID, credential: credential)
        try deleteCredential(for: legacySourceID)
        return credential
    }
}
