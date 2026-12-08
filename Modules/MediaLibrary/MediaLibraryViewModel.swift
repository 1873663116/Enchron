import BluRayDisc
import DesignSystem
import Foundation
import MediaSource
import OSLog
import Observation

@MainActor
final class MediaReferenceResolver {
    public enum ResolutionError: LocalizedError {
        case unavailableFile, unavailableSource

        public var errorDescription: String? {
            switch self {
            case .unavailableFile: "The original file is unavailable. Choose it again to restore access."
            case .unavailableSource: "The original network source is unavailable. Reconnect it and try again."
            }
        }
    }

    public var resolveSourceItem: (@MainActor (UUID, String, FileBrowsingDomain.MediaReference) async throws -> ResolvedMediaSource)?
    var resolveSourceBluRayDisc: (@MainActor (UUID, String, FileBrowsingDomain.MediaReference) async throws -> BluRayDiscSource)?
    var makeExternalSubtitleDiscovery: (@MainActor (UUID, String, FileBrowsingDomain.MediaReference) throws -> ExternalSubtitleDiscovery)?
    fileprivate let fileResolver = SecurityScopedFileReferenceResolver()

    fileprivate func resolve(_ reference: FileBrowsingDomain.MediaReference) async throws -> ResolvedMediaSource {
        switch reference.locator {
        case .file(let bookmark, let relativePath):
            let resolved = try fileResolver.resolve(bookmark: bookmark, relativePath: relativePath)
            return ResolvedMediaSource(url: resolved.url, accessLease: resolved.access)
        case .sourceItem(let dataSourceID, let path):
            guard let resolveSourceItem else { throw ResolutionError.unavailableSource }
            return try await resolveSourceItem(dataSourceID, path, reference)
        }
    }

    fileprivate func resolveBluRayDisc(_ reference: FileBrowsingDomain.MediaReference) async throws -> (resolved: ResolvedMediaSource, source: BluRayDiscSource) {
        if reference.fileExtension.caseInsensitiveCompare("bdmv") == .orderedSame, case .sourceItem(let dataSourceID, let path) = reference.locator {
            guard let resolveSourceBluRayDisc else { throw ResolutionError.unavailableSource }
            let source = try await resolveSourceBluRayDisc(dataSourceID, path, reference)
            return (ResolvedMediaSource(url: source.rootURL), source)
        }
        let resolved = try await resolve(reference)
        return (resolved, .url(resolved.url))
    }

    fileprivate func externalSubtitleDiscovery(for reference: FileBrowsingDomain.MediaReference) throws -> ExternalSubtitleDiscovery? {
        switch reference.locator {
        case .file(_, let relativePath):
            guard !relativePath.isEmpty else { return nil }
            let fileResolver = fileResolver
            return ExternalSubtitleDiscovery {
                let work = Task.detached { try Self.localExternalSubtitleSources(for: reference, fileResolver: fileResolver) }
                return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            }
        case .sourceItem(let dataSourceID, let path):
            return try makeExternalSubtitleDiscovery?(dataSourceID, path, reference)
        }
    }

    nonisolated private static func localExternalSubtitleSources(
        for reference: FileBrowsingDomain.MediaReference,
        fileResolver: SecurityScopedFileReferenceResolver
    ) throws -> [ResolvedExternalSubtitleSource] {
        guard case .file(let bookmark, let relativePath) = reference.locator, !relativePath.isEmpty else { return [] }
        let root = try fileResolver.resolve(bookmark: bookmark, relativePath: "")
        defer { root.access?.release() }
        let mediaURL = root.url.appending(path: relativePath).standardizedFileURL
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let mediaValues = try mediaURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let mediaFile = FileBrowsingDomain.MediaFile(
            name: mediaURL.lastPathComponent, sizeInBytes: Int64(mediaValues.fileSize ?? 0),
            modifiedAt: mediaValues.contentModificationDate ?? .distantPast, fileExtension: mediaURL.pathExtension, url: mediaURL
        )
        let contents = try FileManager().contentsOfDirectory(at: mediaURL.deletingLastPathComponent(), includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        let subtitleFiles = contents.compactMap { url -> FileBrowsingDomain.MediaFile? in
            guard FileBrowsingDomain.FileFilter.externalSubtitles.matches(fileURL: url),
                  let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { return nil }
            return FileBrowsingDomain.MediaFile(
                name: url.lastPathComponent, sizeInBytes: Int64(values.fileSize ?? 0),
                modifiedAt: values.contentModificationDate ?? .distantPast, fileExtension: url.pathExtension, url: url
            )
        }
        var sources: [ResolvedExternalSubtitleSource] = []
        for candidate in ExternalSubtitleAssociation.matching(mediaFile: mediaFile, subtitleFiles: subtitleFiles) {
            if Task.isCancelled { break }
            let candidatePath = String(candidate.url.path.dropFirst(root.url.path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let resolved: ResolvedSecurityScopedFile
            do {
                resolved = try fileResolver.resolve(bookmark: bookmark, relativePath: candidatePath)
            } catch {
                Logger(subsystem: "app.enchron", category: "ExternalSubtitleDiscovery").error(
                    "external subtitle resolution failed source=\(candidate.name, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
                )
                continue
            }
            let versioned = VersionedMediaIdentity.local(resolved.url)
            let sourceID = versioned?.mediaIdentity.storageKey ?? MediaIdentity.localPathFallback(canonicalPath: resolved.url.standardizedFileURL.path).storageKey
            sources.append(ResolvedExternalSubtitleSource(id: sourceID, url: resolved.url, displayName: candidate.name, versionedIdentity: versioned, accessLease: resolved.access))
        }
        return sources
    }
}

private struct ViewingStateBatch: Sendable {
    let identities: [UUID: MediaIdentity]
    let states: [UUID: VideoCardViewingState]
    let artworkURLs: [UUID: URL]
}

@MainActor
@Observable
public final class MediaLibraryViewModel {
    private let logger = Logger(subsystem: "app.enchron", category: "MediaLibrary")
    public var playbackPreparation = MediaSourcePreparation()
    public private(set) var library: FileBrowsingDomain.MediaLibrary
    public private(set) var currentFolderID: UUID?
    public private(set) var folderPath: [UUID] = []
    public var lastErrorMessage: String?
    public private(set) var currentReferenceID: UUID?
    public private(set) var referenceViewingStates: [UUID: VideoCardViewingState] = [:]
    public private(set) var referenceArtworkURLs: [UUID: URL] = [:]
    public private(set) var currentBluRayGroup: BluRayContentGroupKind?
    public private(set) var currentBluRayDiscName: String?
    #if DEBUG
    public var diagnosticProbe: (@MainActor (String) -> Void)?
    #endif

    private var backwardFolderIDs: [UUID?] = []
    private var forwardFolderIDs: [UUID?] = []
    private var playbackCollection: [FileBrowsingDomain.MediaReference] = []
    private var currentBluRayLevel: LibraryBluRayBrowseLevel?
    private var forwardBluRayGroup: BluRayContentGroupKind?
    private var bluRayOpenGeneration: UInt64 = 0
    private var referenceIdentities: [UUID: MediaIdentity] = [:]
    private var viewingStatesTask: Task<Void, Never>?
    private let store: MediaLibraryStoring
    private let resolver: MediaReferenceResolver
    private let viewingStateProvider: MediaViewingStateProvider
    private let durationProbe: MediaDurationProbe?
    private let artworkStore: ArtworkStore
    private let onPlay: @MainActor (MediaPlaybackItem) -> Void
    private let bluRayCatalog: @Sendable (BluRayDiscSource) async throws -> LoadedBluRayCatalog

    public var currentBluRayTitles: [BluRayTitleItem] {
        guard let level = currentBluRayLevel else { return [] }
        let programs = currentBluRayGroup.map { kind in level.content.groups.first { $0.kind == kind }?.titles ?? [] } ?? level.content.primaryTitles
        let ids = Set(programs.map(\.playlistID))
        return level.titles.filter { ids.contains($0.playlistID) }
    }

    public var currentBluRayGroups: [BluRayContentGroup] { currentBluRayGroup == nil ? (currentBluRayLevel?.content.groups ?? []) : [] }
    public var folders: [FileBrowsingDomain.LibraryFolder] { library.folders(in: currentFolderID) }
    public var references: [FileBrowsingDomain.MediaReference] { library.references(in: currentFolderID) }
    public var allFolders: [FileBrowsingDomain.LibraryFolder] { collectFolders(in: nil) }
    public var currentFolderName: String { currentBluRayDiscName ?? currentFolderID.flatMap { library.folder(id: $0)?.name } ?? "Media Library" }
    public var canNavigateUp: Bool { currentFolderID != nil }
    public var canNavigateBack: Bool { currentBluRayLevel != nil || !backwardFolderIDs.isEmpty }
    public var canNavigateForward: Bool { currentBluRayLevel != nil ? forwardBluRayGroup != nil : !forwardFolderIDs.isEmpty }
    public var breadcrumbFolders: [FileBrowsingDomain.LibraryFolder] { (folderPath + [currentFolderID].compactMap { $0 }).compactMap { library.folder(id: $0) } }

    init(
        store: MediaLibraryStoring = UserDefaultsMediaLibraryStore(),
        resolver: MediaReferenceResolver,
        viewingStateProvider: @escaping MediaViewingStateProvider = { _ in nil },
        durationProbe: MediaDurationProbe? = nil,
        bluRayCatalogAtURL: (@Sendable (URL) async throws -> BluRayDiscCatalog)? = nil,
        artworkStore: ArtworkStore = .shared,
        initialLibrary: FileBrowsingDomain.MediaLibrary? = nil,
        onPlay: @escaping @MainActor (MediaPlaybackItem) -> Void
    ) {
        self.store = store
        self.resolver = resolver
        self.viewingStateProvider = viewingStateProvider
        self.durationProbe = durationProbe
        self.bluRayCatalog = BluRayCatalogProjectionLoader.makeLoader(catalogAtURL: bluRayCatalogAtURL)
        self.artworkStore = artworkStore
        self.onPlay = onPlay
        self.library = initialLibrary ?? (try? store.load()) ?? .init()
        scheduleViewingStatesLoad()
    }

    public func bluRaySearchResults(query: String) -> [BluRayTitleItem] {
        let titles = currentBluRayGroup != nil || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? currentBluRayTitles : currentBluRayLevel?.titles ?? []
        return titles.filter { MediaLibrarySearch.matches($0, query: query) }
    }

    public func openBluRayGroup(_ kind: BluRayContentGroupKind) {
        guard currentBluRayGroups.contains(where: { $0.kind == kind }) else { return }
        currentBluRayGroup = kind
        forwardBluRayGroup = nil
    }

    public func createFolder(named name: String) { mutate { _ = try library.createFolder(named: name, in: currentFolderID) } }
    public func open(_ folder: FileBrowsingDomain.LibraryFolder) { navigateRecordingHistory(to: folder.id) }
    public func navigateUp() { if currentFolderID != nil { navigateRecordingHistory(to: folderPath.last) } }
    public func navigateToRoot() { navigateRecordingHistory(to: nil) }
    public func navigate(to folderID: UUID) { if breadcrumbFolders.contains(where: { $0.id == folderID }) { navigateRecordingHistory(to: folderID) } }

    public func navigateBack() {
        if let group = currentBluRayGroup { forwardBluRayGroup = group; currentBluRayGroup = nil; return }
        if currentBluRayLevel != nil { closeBluRayDisc(); return }
        guard let target = backwardFolderIDs.popLast() else { return }
        forwardFolderIDs.append(currentFolderID)
        setCurrentFolder(target)
    }

    public func navigateForward() {
        if let group = forwardBluRayGroup, currentBluRayLevel != nil { currentBluRayGroup = group; forwardBluRayGroup = nil; return }
        guard let target = forwardFolderIDs.popLast() else { return }
        backwardFolderIDs.append(currentFolderID)
        setCurrentFolder(target)
    }

    public func remove(_ reference: FileBrowsingDomain.MediaReference) { mutate { library.removeReference(reference.id) } }
    public func removeReferences(withIDs referenceIDs: Set<UUID>) { if !referenceIDs.isEmpty { mutate { library.removeReferences(referenceIDs) } } }
    public func rename(_ folder: FileBrowsingDomain.LibraryFolder, to name: String) { mutate { try library.renameFolder(folder.id, to: name) } }
    public func remove(_ folder: FileBrowsingDomain.LibraryFolder) { mutate { library.removeFolder(folder.id) } }
    public func move(_ reference: FileBrowsingDomain.MediaReference, to folderID: UUID?) { mutate { try library.moveReference(reference.id, to: folderID) } }
    public func moveReferences(withIDs referenceIDs: Set<UUID>, to folderID: UUID?) { if !referenceIDs.isEmpty { mutate { try library.moveReferences(referenceIDs, to: folderID) } } }

    private func navigateRecordingHistory(to folderID: UUID?) {
        if currentBluRayLevel != nil {
            closeBluRayDisc()
            if folderID == currentFolderID { return }
        }
        guard folderID != currentFolderID else { return }
        backwardFolderIDs.append(currentFolderID)
        forwardFolderIDs.removeAll()
        setCurrentFolder(folderID)
    }

    private func setCurrentFolder(_ folderID: UUID?) {
        closeBluRayDisc()
        currentFolderID = folderID
        var ancestors: [UUID] = []
        var candidate = folderID.flatMap { library.folder(id: $0) }
        while let parentID = candidate?.parentID {
            ancestors.append(parentID)
            candidate = library.folder(id: parentID)
        }
        folderPath = ancestors.reversed()
        scheduleViewingStatesLoad()
    }

    public func addFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        do {
            var candidate = library
            for url in urls { try addFile(url, to: &candidate) }
            try store.save(candidate)
            library = candidate
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func addFolder(_ folderURL: URL) async {
        let destinationFolderID = currentFolderID
        do {
            var candidate = library
            if LocalDataSourceAdapter.bluRayDiscRootURL(for: folderURL) != nil {
                let reference = try await Task.detached(priority: .userInitiated) { try Self.makeBluRayFolderReference(folderURL) }.value
                try candidate.add(reference, to: destinationFolderID)
            } else {
                let snapshot = try await Task.detached(priority: .userInitiated) { try ImportedDirectoryScanner.scan(folderURL) }.value
                _ = try candidate.importDirectory(snapshot, into: destinationFolderID)
                guard candidate != library else { lastErrorMessage = nil; return }
            }
            try store.save(candidate)
            library = candidate
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func addSourceFile(_ file: FileBrowsingDomain.MediaFile, dataSource: FileBrowsingDomain.DataSource, path: String) {
        mutate {
            try library.add(
                .init(
                    name: file.name, locator: .sourceItem(dataSourceID: dataSource.id, path: path),
                    sizeInBytes: file.sizeInBytes, modifiedAt: file.modifiedAt, fileExtension: file.fileExtension,
                    remoteEntityTag: file.remoteEntityTag, remoteSourceKey: dataSource.connectionInfo.mediaIdentitySourceKey,
                    content: file.fileExtension.caseInsensitiveCompare("iso") == .orderedSame ? .bluRayDisc : .mediaFile
                ),
                to: currentFolderID
            )
        }
    }

    public func addSourceBluRayFolder(_ folder: FileBrowsingDomain.MediaFolder, dataSource: FileBrowsingDomain.DataSource) {
        let isBDMV = (folder.path as NSString).lastPathComponent.caseInsensitiveCompare("BDMV") == .orderedSame
        let canonicalPath = isBDMV ? (folder.path as NSString).deletingLastPathComponent : folder.path
        let name = folder.name.caseInsensitiveCompare("BDMV") == .orderedSame ? folder.url.deletingLastPathComponent().lastPathComponent : folder.name
        mutate {
            try library.add(
                FileBrowsingDomain.MediaReference(
                    name: name, locator: .sourceItem(dataSourceID: dataSource.id, path: canonicalPath),
                    modifiedAt: folder.modifiedAt ?? .distantPast, fileExtension: "bdmv",
                    remoteSourceKey: dataSource.connectionInfo.mediaIdentitySourceKey, content: .bluRayDisc
                ),
                to: currentFolderID
            )
        }
    }

    public func play(_ reference: FileBrowsingDomain.MediaReference) {
        if reference.content == .bluRayDisc {
            Task { [weak self] in await self?.openBluRayDisc(reference) }
            return
        }
        #if DEBUG
        diagnosticProbe?("libraryPlay name=\(reference.name)")
        #endif
        playbackCollection = references.sorted { NaturalMediaNameOrder.lessThan($0.name, id: $0.id, $1.name, id: $1.id) }
        Task {
            do {
                let request = try await playbackPreparation.resolve { try await self.playbackItem(for: reference) }
                #if DEBUG
                diagnosticProbe?("libraryResolved name=\(reference.name)")
                #endif
                currentReferenceID = reference.id
                onPlay(request)
                #if DEBUG
                diagnosticProbe?("libraryOnPlayReturned name=\(reference.name)")
                #endif
            } catch is CancellationError {
                return
            } catch {
                #if DEBUG
                diagnosticProbe?("libraryPlayFailed name=\(reference.name) error=\(error.localizedDescription)")
                #endif
                lastErrorMessage = error.localizedDescription
            }
        }
    }

    public func selectBluRayTitle(_ title: BluRayTitleItem) {
        guard let level = currentBluRayLevel, level.titles.contains(where: { $0.playlistID == title.playlistID }) else { return }
        onPlay(MediaPlaybackItem(
            id: title.mediaItemID,
            url: level.resolved.url,
            displayName: title.displayName,
            stableIdentifier: title.versionedIdentity?.mediaIdentity.storageKey,
            sizeInBytes: level.reference.sizeInBytes,
            collectionOrigin: .mediaLibrary,
            versionedIdentity: title.versionedIdentity,
            accessLease: level.resolved.accessLease,
            byteStreamHandle: level.resolved.byteStreamHandle,
            selection: .bluRayPlaylist(title.playlistID, source: level.source),
            streamLanguages: level.streamLanguages[title.playlistID] ?? [:]
        ))
    }

    private func openBluRayDisc(_ reference: FileBrowsingDomain.MediaReference) async {
        bluRayOpenGeneration &+= 1
        let openGeneration = bluRayOpenGeneration
        playbackPreparation.cancel()
        do {
            let (resolved, source) = try await resolver.resolveBluRayDisc(reference)
            let loaded = try await bluRayCatalog(source)
            let discIdentity: VersionedMediaIdentity? = reference.fileExtension.caseInsensitiveCompare("bdmv") == .orderedSame
                ? VersionedMediaIdentity(mediaIdentity: mediaIdentity(for: reference, resolved: resolved), contentRevision: .directoryManifest(loaded.manifest))
                : versionedIdentity(for: reference, resolved: resolved)
            let presentation = try loaded.present(sourceName: reference.name, identity: discIdentity)
            guard bluRayOpenGeneration == openGeneration else {
                resolved.byteStreamHandle?.release()
                return
            }
            currentBluRayLevel = LibraryBluRayBrowseLevel(
                reference: reference, resolved: resolved, source: source,
                content: presentation.content, titles: presentation.titles, streamLanguages: [:]
            )
            currentBluRayGroup = nil
            forwardBluRayGroup = nil
            currentBluRayDiscName = presentation.content.name
            lastErrorMessage = nil
        } catch {
            guard bluRayOpenGeneration == openGeneration else { return }
            lastErrorMessage = BluRayDiscErrorPresentation.message(for: error)
        }
    }

    public func closeBluRayDisc() {
        bluRayOpenGeneration &+= 1
        currentBluRayLevel = nil
        currentBluRayGroup = nil
        forwardBluRayGroup = nil
        currentBluRayDiscName = nil
    }

    private func versionedIdentity(for reference: FileBrowsingDomain.MediaReference, resolved: ResolvedMediaSource) -> VersionedMediaIdentity? {
        switch reference.locator {
        case .file: return .local(resolved.url)
        case .sourceItem(let dataSourceID, let path):
            return .remote(
                sourceKey: reference.remoteSourceKey ?? "legacy:\(dataSourceID.uuidString.lowercased())",
                canonicalPath: path, entityTag: reference.remoteEntityTag, sizeInBytes: reference.sizeInBytes, modifiedAt: reference.modifiedAt
            )
        }
    }

    private func mediaIdentity(for reference: FileBrowsingDomain.MediaReference, resolved: ResolvedMediaSource) -> MediaIdentity {
        switch reference.locator {
        case .file:
            let canonical = resolved.url.lastPathComponent.caseInsensitiveCompare("BDMV") == .orderedSame ? resolved.url.deletingLastPathComponent() : resolved.url
            return VersionedMediaIdentity.local(canonical)?.mediaIdentity ?? .localPathFallback(canonicalPath: canonical.standardizedFileURL.path)
        case .sourceItem(let dataSourceID, let path):
            return Self.remoteMediaIdentity(for: reference, dataSourceID: dataSourceID, path: path)
        }
    }

    private nonisolated static func remoteMediaIdentity(for reference: FileBrowsingDomain.MediaReference, dataSourceID: UUID, path: String) -> MediaIdentity {
        let canonical = reference.fileExtension.caseInsensitiveCompare("bdmv") == .orderedSame
            && (path as NSString).lastPathComponent.caseInsensitiveCompare("BDMV") == .orderedSame
            ? (path as NSString).deletingLastPathComponent : path
        return .remote(sourceKey: reference.remoteSourceKey ?? "legacy:\(dataSourceID.uuidString.lowercased())", canonicalPath: canonical)
    }

    public var hasNextPlaybackItem: Bool {
        guard let currentReferenceID, let index = playbackCollection.firstIndex(where: { $0.id == currentReferenceID }) else { return false }
        return playbackCollection.indices.contains(index + 1)
    }

    public func nextPlaybackItem() async -> MediaPlaybackItem? {
        guard let currentReferenceID, let index = playbackCollection.firstIndex(where: { $0.id == currentReferenceID }),
              playbackCollection.indices.contains(index + 1) else { return nil }
        return await openCollectionReference(playbackCollection[index + 1])
    }

    public var mediaCollectionSnapshot: MediaCollectionSnapshot {
        MediaCollectionSnapshot(entries: playbackCollection.map { MediaCollectionEntry(id: $0.id, displayName: $0.name, isCurrent: $0.id == currentReferenceID) })
    }

    public func playbackItem(forCollectionItemID id: UUID) async -> MediaPlaybackItem? {
        guard let reference = playbackCollection.first(where: { $0.id == id }) else { return nil }
        return await openCollectionReference(reference)
    }

    private func openCollectionReference(_ reference: FileBrowsingDomain.MediaReference) async -> MediaPlaybackItem? {
        do {
            let request = try await playbackItem(for: reference)
            currentReferenceID = reference.id
            return request
        } catch {
            lastErrorMessage = error.localizedDescription
            return nil
        }
    }

    private func playbackItem(for reference: FileBrowsingDomain.MediaReference) async throws -> MediaPlaybackItem {
        let source = try await resolver.resolve(reference)
        let discovery: ExternalSubtitleDiscovery?
        do {
            discovery = try resolver.externalSubtitleDiscovery(for: reference)
        } catch {
            logger.error("external subtitle discovery unavailable error=\(error.localizedDescription, privacy: .public)")
            discovery = nil
        }
        let versioned = versionedIdentity(for: reference, resolved: source)
        let scope: TrackPreferenceScope? = switch reference.locator {
        case .file:
            TrackPreferenceScope.file(sourceKey: "local", directoryPath: source.url.deletingLastPathComponent().path, fileName: reference.name, itemIdentity: versioned?.mediaIdentity)
        case .sourceItem(let dataSourceID, let path):
            TrackPreferenceScope.file(
                sourceKey: reference.remoteSourceKey ?? "legacy:\(dataSourceID.uuidString.lowercased())",
                directoryPath: (path as NSString).deletingLastPathComponent, fileName: reference.name, itemIdentity: versioned?.mediaIdentity
            )
        }
        return MediaPlaybackItem(
            id: reference.id,
            url: source.url,
            displayName: reference.name,
            stableIdentifier: "media-library/\(reference.id.uuidString)|\(reference.sizeInBytes)|local",
            sizeInBytes: reference.sizeInBytes,
            collectionOrigin: .mediaLibrary,
            versionedIdentity: versioned,
            trackPreferenceScope: scope,
            accessLease: source.accessLease,
            byteStreamHandle: source.byteStreamHandle,
            externalSubtitleDiscovery: discovery
        )
    }

    private func scheduleViewingStatesLoad() {
        viewingStatesTask?.cancel()
        viewingStatesTask = Task { [weak self] in
            await self?.loadViewingStatesForCurrentFolder()
        }
    }

    func loadViewingStatesForCurrentFolder() async {
        let snapshot = references
        let snapshotIDs = Set(snapshot.map(\.id))
        let knownIdentities = referenceIdentities
        let fileResolver = resolver.fileResolver
        let artworkStore = self.artworkStore
        let viewingStateProvider = self.viewingStateProvider
        let batchWork = Task.detached(priority: .utility) { () -> ViewingStateBatch in
            var resolvedIdentities: [UUID: MediaIdentity] = [:]
            var states: [UUID: VideoCardViewingState] = [:]
            var artworkURLs: [UUID: URL] = [:]
            for reference in snapshot {
                if Task.isCancelled { break }
                let identity: MediaIdentity?
                if let known = knownIdentities[reference.id] {
                    identity = known
                } else {
                    switch reference.locator {
                    case .file(let bookmark, let relativePath):
                        if let resolved = try? fileResolver.resolve(bookmark: bookmark, relativePath: relativePath) {
                            let canonical = reference.fileExtension.caseInsensitiveCompare("bdmv") == .orderedSame
                                && resolved.url.lastPathComponent.caseInsensitiveCompare("BDMV") == .orderedSame
                                ? resolved.url.deletingLastPathComponent() : resolved.url
                            identity = VersionedMediaIdentity.localIdentity(canonical)
                            resolved.access?.release()
                        } else {
                            identity = nil
                        }
                    case .sourceItem(let dataSourceID, let path):
                        identity = Self.remoteMediaIdentity(for: reference, dataSourceID: dataSourceID, path: path)
                    }
                    if let identity {
                        resolvedIdentities[reference.id] = identity
                    }
                }
                guard let identity else { continue }
                if let url = await artworkStore.loadFileURL(for: ArtworkKey(mediaStorageKey: identity.storageKey)) {
                    artworkURLs[reference.id] = url
                }
                if Task.isCancelled { break }
                if let state = await viewingStateProvider(identity) {
                    states[reference.id] = state
                }
            }
            return ViewingStateBatch(identities: resolvedIdentities, states: states, artworkURLs: artworkURLs)
        }
        let batch = await withTaskCancellationHandler {
            await batchWork.value
        } onCancel: {
            batchWork.cancel()
        }
        guard !Task.isCancelled, Set(references.map(\.id)) == snapshotIDs else { return }
        for (id, identity) in batch.identities {
            referenceIdentities[id] = identity
        }
        referenceViewingStates = batch.states
        var retained = referenceArtworkURLs
        for reference in snapshot { retained[reference.id] = batch.artworkURLs[reference.id] }
        referenceArtworkURLs = retained
        guard let durationProbe else { return }
        for reference in snapshot where batch.states[reference.id] == nil && reference.content == .mediaFile {
            guard !Task.isCancelled, Set(references.map(\.id)) == snapshotIDs else { return }
            guard let source = try? await resolver.resolve(reference) else { continue }
            let duration: Double? = await {
                defer { source.byteStreamHandle?.release() }
                guard let identity = versionedIdentity(for: reference, resolved: source) else { return nil }
                return await durationProbe(source, identity)
            }()
            guard let duration, !Task.isCancelled, Set(references.map(\.id)) == snapshotIDs, referenceViewingStates[reference.id] == nil else { continue }
            referenceViewingStates[reference.id] = VideoCardViewingState(positionSeconds: 0, durationSeconds: duration, isCompleted: false)
        }
    }

    public func refreshViewingStates() { scheduleViewingStatesLoad() }
    public func forgetArtwork() { referenceArtworkURLs = [:]; refreshViewingStates() }
    public func artworkURL(for reference: FileBrowsingDomain.MediaReference) -> URL? { referenceArtworkURLs[reference.id] }

    private func addFile(_ url: URL, to candidate: inout FileBrowsingDomain.MediaLibrary) throws {
        guard FileBrowsingDomain.FileFilter.playable.matches(fileURL: url) else { throw MediaLibraryImportError.unsupportedMedia(filename: url.lastPathComponent) }
        let accessStarted = url.startAccessingSecurityScopedResource()
        defer { if accessStarted { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let reference = FileBrowsingDomain.MediaReference(
            name: url.lastPathComponent,
            locator: .file(bookmark: try url.bookmarkData(options: SecurityScopedFileReferenceResolver.bookmarkCreationOptions), relativePath: ""),
            sizeInBytes: Int64(values.fileSize ?? 0),
            modifiedAt: values.contentModificationDate ?? .distantPast,
            content: url.pathExtension.caseInsensitiveCompare("iso") == .orderedSame ? .bluRayDisc : .mediaFile
        )
        try candidate.add(reference, to: currentFolderID)
    }

    private nonisolated static func makeBluRayFolderReference(_ selectedURL: URL) throws -> FileBrowsingDomain.MediaReference {
        let accessStarted = selectedURL.startAccessingSecurityScopedResource()
        defer { if accessStarted { selectedURL.stopAccessingSecurityScopedResource() } }
        let url = selectedURL.standardizedFileURL
        let values = try url.resourceValues(forKeys: [.contentModificationDateKey])
        let name = url.lastPathComponent.caseInsensitiveCompare("BDMV") == .orderedSame ? url.deletingLastPathComponent().lastPathComponent : url.lastPathComponent
        return FileBrowsingDomain.MediaReference(
            name: name,
            locator: .file(bookmark: try selectedURL.bookmarkData(options: SecurityScopedFileReferenceResolver.bookmarkCreationOptions), relativePath: ""),
            sizeInBytes: 0, modifiedAt: values.contentModificationDate ?? .distantPast, fileExtension: "bdmv", content: .bluRayDisc
        )
    }

    private func mutate(_ operation: () throws -> Void) {
        do {
            try operation()
            try store.save(library)
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    private func collectFolders(in parentID: UUID?) -> [FileBrowsingDomain.LibraryFolder] {
        library.folders(in: parentID).flatMap { [$0] + collectFolders(in: $0.id) }
    }
}
