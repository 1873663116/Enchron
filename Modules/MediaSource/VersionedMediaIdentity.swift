import CryptoKit
import Foundation

nonisolated func sha256Hex(_ digest: SHA256.Digest) -> String {
    digest.map { String(format: "%02x", $0) }.joined()
}

nonisolated func sha256Key(_ components: [String]) -> String {
    sha256Hex(SHA256.hash(data: Data(components.joined(separator: "\u{1f}").utf8)))
}

public struct MediaIdentity: Codable, Hashable, Sendable {
    public let storageKey: String

    private init(storageKey: String) { self.storageKey = storageKey }

    public static func local(resourceIdentifier: Data) -> Self { make(scope: "local-resource", components: [resourceIdentifier.base64EncodedString()]) }
    public static func localPathFallback(canonicalPath: String) -> Self { make(scope: "local-path-fallback", components: [canonicalPath]) }
    public static func remote(sourceKey: String, canonicalPath: String) -> Self { make(scope: "remote", components: [sourceKey, canonicalPath]) }
    public static func remote(sourceID: UUID, canonicalPath: String) -> Self { remote(sourceKey: "legacy:\(sourceID.uuidString.lowercased())", canonicalPath: canonicalPath) }
    public static func emby(serverID: String, itemID: String, mediaSourceID: String) -> Self { make(scope: "emby", components: [serverID, itemID, mediaSourceID]) }
    public static func bluRayPlaylist(disc: Self, playlistID: UInt32) -> Self { make(scope: "bluray-playlist", components: [disc.storageKey, String(playlistID)]) }

    static func make(scope: String, components: [String]) -> Self {
        Self(storageKey: sha256Key([scope] + components))
    }
}

public struct ContentRevision: Codable, Equatable, Hashable, Sendable {
    public let storageKey: String

    private init(storageKey: String) { self.storageKey = storageKey }

    public static func bluRayPlaylist(disc: Self, playlistID: UInt32) -> Self { make(components: ["bluray-playlist", disc.storageKey, String(playlistID)]) }
    public static func directoryManifest(_ manifest: Data) -> Self { make(components: ["directory-manifest", sha256Hex(SHA256.hash(data: manifest))]) }
    public static func file(resourceIdentifier: Data, sizeInBytes: Int64, modifiedAt: Date) -> Self {
        make(components: ["file", resourceIdentifier.base64EncodedString(), String(sizeInBytes), String(modifiedAt.timeIntervalSince1970.bitPattern)])
    }
    public static func remote(entityTag: String, sizeInBytes: Int64) -> Self { make(components: ["remote", entityTag, String(sizeInBytes)]) }
    public static func remote(modifiedAt: Date, sizeInBytes: Int64) -> Self {
        make(components: ["remote-metadata", String(modifiedAt.timeIntervalSince1970.bitPattern), String(sizeInBytes)])
    }
    public static func emby(itemEntityTag: String, sizeInBytes: Int64) -> Self { make(components: ["emby", itemEntityTag, String(sizeInBytes)]) }
    public static func emby(itemEntityTag: String, runTimeTicks: Int64) -> Self { make(components: ["emby-item", itemEntityTag, String(runTimeTicks)]) }

    fileprivate static func make(components: [String]) -> Self { Self(storageKey: sha256Key(components)) }
}

public struct VersionedMediaIdentity: Codable, Equatable, Hashable, Sendable {
    public let mediaIdentity: MediaIdentity
    public let contentRevision: ContentRevision

    public init(mediaIdentity: MediaIdentity, contentRevision: ContentRevision) {
        self.mediaIdentity = mediaIdentity
        self.contentRevision = contentRevision
    }

    package static func remote(sourceKey: String, canonicalPath: String, entityTag: String?, sizeInBytes: Int64, modifiedAt: Date) -> Self? {
        let revision: ContentRevision
        if let entityTag = entityTag?.trimmingCharacters(in: .whitespacesAndNewlines), !entityTag.isEmpty {
            revision = .remote(entityTag: entityTag, sizeInBytes: sizeInBytes)
        } else {
            guard modifiedAt != .distantPast, modifiedAt.timeIntervalSince1970.isFinite else { return nil }
            revision = .remote(modifiedAt: modifiedAt, sizeInBytes: sizeInBytes)
        }
        return Self(mediaIdentity: .remote(sourceKey: sourceKey, canonicalPath: canonicalPath), contentRevision: revision)
    }

    public static func emby(serverID: String, itemID: String, mediaSourceID: String, itemEntityTag: String?, sizeInBytes: Int64?, runTimeTicks: Int64?) -> Self? {
        guard let tag = itemEntityTag?.trimmingCharacters(in: .whitespacesAndNewlines), !tag.isEmpty else { return nil }
        let revision: ContentRevision
        if let sizeInBytes {
            revision = .emby(itemEntityTag: tag, sizeInBytes: sizeInBytes)
        } else if let runTimeTicks {
            revision = .emby(itemEntityTag: tag, runTimeTicks: runTimeTicks)
        } else {
            return nil
        }
        return Self(mediaIdentity: .emby(serverID: serverID, itemID: itemID, mediaSourceID: mediaSourceID), contentRevision: revision)
    }

    public static func mediaServer(provider: String, serverID: String, itemID: String, mediaSourceID: String, itemEntityTag: String?, sizeInBytes: Int64?, runTimeTicks: Int64?) -> Self? {
        if provider == "emby" {
            return emby(serverID: serverID, itemID: itemID, mediaSourceID: mediaSourceID, itemEntityTag: itemEntityTag, sizeInBytes: sizeInBytes, runTimeTicks: runTimeTicks)
        }
        guard let tag = itemEntityTag, !tag.isEmpty else { return nil }
        let revision: ContentRevision
        if let sizeInBytes {
            revision = .make(components: [provider, tag, "size", String(sizeInBytes)])
        } else if let runTimeTicks {
            revision = .make(components: [provider, tag, "duration", String(runTimeTicks)])
        } else {
            return nil
        }
        return Self(mediaIdentity: .make(scope: provider, components: [serverID, itemID, mediaSourceID]), contentRevision: revision)
    }

    public static func bluRayPlaylist(disc: Self, playlistID: UInt32) -> Self {
        Self(mediaIdentity: .bluRayPlaylist(disc: disc.mediaIdentity, playlistID: playlistID), contentRevision: .bluRayPlaylist(disc: disc.contentRevision, playlistID: playlistID))
    }

    public static func local(_ url: URL) -> Self? {
        guard url.isFileURL,
              let values = try? url.resourceValues(forKeys: [.fileResourceIdentifierKey, .fileSizeKey, .contentModificationDateKey]),
              let rawID = values.fileResourceIdentifier,
              let size = values.fileSize,
              let modifiedAt = values.contentModificationDate else { return nil }
        let idData = (rawID as? Data) ?? Data(String(reflecting: rawID).utf8)
        return Self(mediaIdentity: .local(resourceIdentifier: idData), contentRevision: .file(resourceIdentifier: idData, sizeInBytes: Int64(size), modifiedAt: modifiedAt))
    }

    package static func localIdentity(_ url: URL) -> MediaIdentity? {
        guard url.isFileURL else { return nil }
        if let rawID = (try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier {
            return .local(resourceIdentifier: (rawID as? Data) ?? Data(String(reflecting: rawID).utf8))
        }
        return .localPathFallback(canonicalPath: url.standardizedFileURL.path)
    }
}
