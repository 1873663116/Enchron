import Foundation
import MediaSource

struct ResolvedSecurityScopedFile: Sendable {
    let url: URL
    let access: MediaAccessLease?
}

@MainActor
final class SecurityScopedFileReferenceResolver {
    enum ResolutionError: LocalizedError {
        case unavailable
        var errorDescription: String? { "The original file is unavailable. Choose it again to restore access." }
    }

    nonisolated static var bookmarkCreationOptions: URL.BookmarkCreationOptions { .minimalBookmark }

    nonisolated func resolve(bookmark: Data, relativePath: String) throws -> ResolvedSecurityScopedFile {
        var stale = false
        let selectedURL = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        let access = MediaAccessLease.securityScoped(selectedURL)
        let playableURL: URL
        if relativePath.isEmpty {
            playableURL = selectedURL
        } else {
            let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
            guard !relativePath.hasPrefix("/"), components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
                access?.release()
                throw ResolutionError.unavailable
            }
            playableURL = components.reduce(selectedURL) { $0.appending(path: String($1)) }
            let rootParts = selectedURL.standardizedFileURL.resolvingSymlinksInPath().pathComponents
            let targetParts = playableURL.standardizedFileURL.resolvingSymlinksInPath().pathComponents
            guard targetParts.count > rootParts.count, targetParts.starts(with: rootParts) else {
                access?.release()
                throw ResolutionError.unavailable
            }
        }
        guard !stale, (try? playableURL.checkResourceIsReachable()) == true else {
            access?.release()
            throw ResolutionError.unavailable
        }
        return ResolvedSecurityScopedFile(url: playableURL, access: access)
    }
}
