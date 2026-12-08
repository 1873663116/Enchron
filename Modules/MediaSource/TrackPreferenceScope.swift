import Foundation

public nonisolated enum MediaSeriesName: Equatable, Sendable {
    case series(String)
    case episodeOnly

    private static let markerPatterns = [
        #"[sS]\d{1,2}[\s._-]?[eE]\d{1,3}"#,
        #"(?<![0-9])\d{1,2}[xX]\d{2,3}(?![0-9])"#,
        #"第\s*\d{1,4}\s*[集话話季]"#,
        #"(?:^|[\s._\-\[\(（【])[eE][pP]?[\s.]?\d{1,4}(?=[\s._\-\]\)）】]|$)"#,
        #"[\[\(（【]\s*\d{1,3}\s*[\]\)）】]"#,
        #"[\s._-]\d{1,3}(?=[\s._-]|$)"#,
        #"^\d{1,3}(?=[\s._-]|$)"#
    ]

    public static func parse(fileName: String) -> MediaSeriesName? {
        let value = (fileName as NSString).deletingPathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, let marker = markerStart(in: value) else { return nil }
        let stem = normalizedStem(String(value[value.startIndex..<marker]))
        return stem.isEmpty ? .episodeOnly : .series(stem)
    }

    private static func markerStart(in value: String) -> String.Index? {
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return markerPatterns.compactMap { pattern in
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: value, range: range),
                  let matched = Range(match.range, in: value) else { return nil }
            return matched.lowerBound
        }.min()
    }

    private static func normalizedStem(_ raw: String) -> String {
        let decorations = CharacterSet(charactersIn: " \t._-–—~+")
        var value = raw.trimmingCharacters(in: decorations)
        while let first = value.first, "[([（【".contains(first) {
            guard let close = value.firstIndex(where: { "])）】".contains($0) }) else { break }
            let rest = String(value[value.index(after: close)...]).trimmingCharacters(in: decorations)
            if rest.isEmpty { break }
            value = rest
        }
        return value.lowercased().split(whereSeparator: { $0.isWhitespace || $0 == "." || $0 == "_" || $0 == "-" }).joined(separator: " ")
    }
}

public nonisolated struct TrackPreferenceScope: Codable, Hashable, Sendable {
    public let storageKey: String

    private init(storageKey: String) { self.storageKey = storageKey }

    public static func mediaServer(provider: String, serverID: String, seriesID: String) -> Self {
        Self(storageKey: sha256Key(["series", provider, serverID, seriesID]))
    }

    public static func file(sourceKey: String, directoryPath: String, fileName: String, itemIdentity: MediaIdentity?) -> Self? {
        var dir = directoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        while dir.count > 1, dir.hasSuffix("/") { dir.removeLast() }
        let directory = dir == "/" ? "" : dir
        switch MediaSeriesName.parse(fileName: fileName) {
        case .some(.series(let stem)) where !directory.isEmpty:
            return Self(storageKey: sha256Key(["directory-series", sourceKey, directory, stem]))
        case .some(.episodeOnly) where !directory.isEmpty:
            return Self(storageKey: sha256Key(["directory", sourceKey, directory]))
        default:
            return itemIdentity.map { item($0) }
        }
    }

    public static func item(_ identity: MediaIdentity) -> Self {
        Self(storageKey: sha256Key(["item", identity.storageKey]))
    }
}
