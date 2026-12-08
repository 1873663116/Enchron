import BluRayDisc
import DesignSystem
import Foundation
import MediaSource
import OSLog
import Observation

@MainActor
@Observable
public final class FileBrowsingViewModel {
    public var playbackPreparation = MediaSourcePreparation()
    public var files: [FileBrowsingDomain.MediaFile] = []
    public var folders: [FileBrowsingDomain.MediaFolder] = []
    public var isLoading = false
    public var lastErrorMessage: String?
    public var sortCriteria: FileBrowsingDomain.SortCriteria {
        get { uiState.sortCriteria }
        set { uiState.sortCriteria = newValue }
    }
    public private(set) var currentRootDisplayName = "Documents"
    public private(set) var currentRemotePath = "/"
    public private(set) var canNavigateUp = false
    public var savedDataSources: [FileBrowsingDomain.DataSource] = []
    public var activeDataSource: FileBrowsingDomain.DataSource?
    public var detailNavigationRequest: MediaPlaybackItem?
    public private(set) var fileViewingStates: [UUID: VideoCardViewingState] = [:]
    public var currentBluRayTitles: [BluRayTitleItem] { currentBluRayLevel?.titles ?? [] }
    public var displayedBluRayTitles: [BluRayTitleItem] { currentBluRayTitles.filter { MediaLibrarySearch.matches($0, query: searchText) } }
    public private(set) var currentBluRayGroup: BluRayContentGroupKind?
    public var currentBluRayGroups: [BluRayContentGroup] { [] }
    public var displayedBluRayGroups: [BluRayContentGroup] { [] }
    public func openBluRayGroup(_ kind: BluRayContentGroupKind) {}
    public var isBrowsingBluRayDisc: Bool { currentBluRayLevel != nil }
    public var canBrowseFilesInCurrentBluRayDisc: Bool {
        guard let currentBluRayLevel, currentBluRayGroup == nil else { return false }
        switch currentBluRayLevel.source {
        case .localFolder, .remoteFolder: return true
        case .image: return false
        }
    }
    public var currentBluRayFolder: FileBrowsingDomain.MediaFolder? {
        guard let currentBluRayLevel else { return nil }
        switch currentBluRayLevel.source {
        case .localFolder(let folder, _, _), .remoteFolder(let folder, _): return folder
        case .image: return nil
        }
    }
    public var searchText = ""
    public var displayedFiles: [FileBrowsingDomain.MediaFile] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? files : files.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }
    public var displayedBluRayImages: [FileBrowsingDomain.MediaFile] { displayedFiles.filter { $0.fileExtension.caseInsensitiveCompare("iso") == .orderedSame } }
    public var displayedOrdinaryFiles: [FileBrowsingDomain.MediaFile] { displayedFiles.filter { $0.fileExtension.caseInsensitiveCompare("iso") != .orderedSame } }
    public var displayedFolders: [FileBrowsingDomain.MediaFolder] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? folders : folders.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }
    public private(set) var canNavigateForward = false
    public var currentLevelHasSettled: Bool { settledLevel == currentLevel }
    public var currentLevelPresentationID: String {
        if let level = currentBluRayLevel { return level.identityComponent + ":" + (currentBluRayGroup?.rawValue ?? "overview") }
        return currentRemotePath
    }
    public var isInDocumentsFolder: Bool { rootURL.standardizedFileURL == defaultRootURL.standardizedFileURL }
    public let localDataSourceID: UUID

    private struct LevelIdentity: Equatable {
        let generation: UInt64
        let dataSourceID: UUID?
        let path: String
    }

    private var settledLevel: LevelIdentity?
    private var currentLevel: LevelIdentity { LevelIdentity(generation: sourceGeneration, dataSourceID: activeDataSource?.id, path: currentRemotePath) }
    private let localDataSource: any LocalFileSource
    private let uiState: MediaLibraryUIState
    private let logger = Logger(subsystem: "app.enchron", category: "FileBrowser")
    private let fileManager: FileManager
    private let credentialStore: CredentialStoring
    private let savedDataSourceStore: SavedDataSourceRecordStoring
    private let viewingStateProvider: MediaViewingStateProvider
    private let durationProbe: MediaDurationProbe?
    private let onPlayFile: @MainActor (MediaPlaybackItem) -> Void
    private let onPrepareFile: (@MainActor (MediaPlaybackItem) -> Void)?
    private let defaultRootURL: URL
    private var rootURL: URL
    private var securityScopedRootURL: URL?
    private var activeRemoteAdapter: (any DataSourceConnecting & FileProviding)?
    private var remotePathStack: [String] = []
    private var forwardPathStack: [String] = []
    private var reconnectAttempted = false
    private var sourceGeneration: UInt64 = 0
    private var playbackCollection: [FileBrowsingDomain.MediaFile] = []
    private var currentPlaybackFileID: UUID?
    private var bluRayOpenGeneration: UInt64 = 0
    private var currentBluRayLevel: BluRayBrowseLevel?
    private var forwardBluRayLevel: BluRayBrowseLevel?
    private var forwardBluRayGroup: BluRayContentGroupKind?
    private let bluRayCatalog: @Sendable (BluRayDiscSource) async throws -> LoadedBluRayCatalog
    private let makeRemoteAdapter: (@MainActor (FileBrowsingDomain.DataSource, any CredentialStoring) -> (any DataSourceConnecting & FileProviding)?)?

    init(
        localDataSource: any LocalFileSource,
        uiState: MediaLibraryUIState = MediaLibraryUIState(),
        fileManager: FileManager = .default,
        credentialStore: CredentialStoring = KeychainStore(),
        savedDataSourceStore: SavedDataSourceRecordStoring = SavedDataSourceStore(),
        viewingStateProvider: @escaping MediaViewingStateProvider = { _ in nil },
        durationProbe: MediaDurationProbe? = nil,
        bluRayCatalogAtURL: (@Sendable (URL) async throws -> BluRayDiscCatalog)? = nil,
        localDataSourceID: UUID = UUID(),
        makeRemoteAdapter: (@MainActor (FileBrowsingDomain.DataSource, any CredentialStoring) -> (any DataSourceConnecting & FileProviding)?)? = nil,
        onPlayFile: @escaping @MainActor (MediaPlaybackItem) -> Void,
        onPrepareFile: (@MainActor (MediaPlaybackItem) -> Void)? = nil
    ) {
        self.localDataSource = localDataSource
        self.uiState = uiState
        self.fileManager = fileManager
        self.credentialStore = credentialStore
        self.savedDataSourceStore = savedDataSourceStore
        self.viewingStateProvider = viewingStateProvider
        self.durationProbe = durationProbe
        self.bluRayCatalog = BluRayCatalogProjectionLoader.makeLoader(catalogAtURL: bluRayCatalogAtURL)
        self.localDataSourceID = localDataSourceID
        self.makeRemoteAdapter = makeRemoteAdapter
        self.onPlayFile = onPlayFile
        self.onPrepareFile = onPrepareFile
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        defaultRootURL = docs
        rootURL = docs
        currentRootDisplayName = docs.lastPathComponent.isEmpty ? docs.path : docs.lastPathComponent
        localDataSource.ownerDataSourceID = localDataSourceID
        loadSavedDataSources()
        uiState.observeSortCriteriaChanges { [weak self] _ in self?.applySortToLevel() }
    }

    public func saveCredential(for dataSource: FileBrowsingDomain.DataSource, username: String, password: String) throws {
        try credentialStore.saveCredential(for: dataSource.credentialSourceID, credential: StorageCredential(username: username, password: password))
    }

    public func deleteCredential(for dataSource: FileBrowsingDomain.DataSource) {
        do {
            try credentialStore.deleteCredential(for: dataSource.credentialSourceID)
        } catch {
            #if DEBUG
            print("[FileBrowser] Failed to delete credential for \(dataSource.credentialSourceID): \(error)")
            #endif
        }
    }

    public func dismissCurrentError() { lastErrorMessage = nil }

    public func addDataSource(_ ds: FileBrowsingDomain.DataSource) {
        if !savedDataSources.contains(where: { $0.id == ds.id }) { savedDataSources.append(ds) }
        persistDataSources()
    }

    public func removeDataSource(id: UUID) {
        guard let removed = savedDataSources.first(where: { $0.id == id }) else { return }
        savedDataSources.removeAll { $0.id == id }
        if !savedDataSources.contains(where: { $0.credentialSourceID == removed.credentialSourceID }) { deleteCredential(for: removed) }
        persistDataSources()
        if activeDataSource?.id == id { Task { [weak self] in await self?.useDefaultFolder() } }
    }

    public func loadSavedDataSources() {
        guard let data = savedDataSourceStore.loadSavedDataSourceRecords(),
              let records = try? JSONDecoder().decode([SavedDataSourceRecord].self, from: data) else { return }
        savedDataSources = records.compactMap(\.domainValue)
    }

    private static func createRemoteAdapter(for dataSource: FileBrowsingDomain.DataSource, credentialStore: any CredentialStoring) -> (any DataSourceConnecting & FileProviding)? {
        switch dataSource.sourceType {
        case .webDAV:
            let adapter = WebDAVDataSourceAdapter(credentialStore: credentialStore)
            adapter.ownerDataSourceID = dataSource.id
            return adapter
        case .smb:
            let adapter = SMBDataSourceAdapter(credentialStore: credentialStore)
            adapter.ownerDataSourceID = dataSource.id
            return adapter
        case .local:
            return nil
        }
    }

    public func connectToDataSource(_ ds: FileBrowsingDomain.DataSource, credential: StorageCredential? = nil) async -> RemoteConnectionResult {
        let generation = beginSourceGeneration()
        activeDataSource = ds
        isLoading = true
        lastErrorMessage = nil
        enterLevel()
        currentRootDisplayName = ds.name
        let rootPath = ds.connectionInfo.rootPath
        remotePathStack = [rootPath]
        forwardPathStack = []
        currentRemotePath = rootPath
        canNavigateUp = false
        canNavigateForward = false
        let store: any CredentialStoring = credential.map { CredentialOverlayStore(base: credentialStore, sourceID: ds.credentialSourceID, credential: $0) } ?? credentialStore
        let adapter: any DataSourceConnecting & FileProviding
        if let injected = makeRemoteAdapter?(ds, store) {
            adapter = injected
        } else if let created = Self.createRemoteAdapter(for: ds, credentialStore: store) {
            adapter = created
        } else {
            await useDefaultFolder()
            return .connected
        }
        activeRemoteAdapter?.disconnect()
        do {
            try await adapter.connect(with: ds.connectionInfo)
            guard isCurrentSource(generation, dataSourceID: ds.id) else { adapter.disconnect(); return .connected }
            activeRemoteAdapter = adapter
            let remoteFiles = try await adapter.listContents(at: rootPath)
            let remoteFolders = try await adapter.listFolders(at: rootPath)
            guard isCurrentSource(generation, dataSourceID: ds.id) else { adapter.disconnect(); return .connected }
            files = remoteFiles
            folders = remoteFolders
            currentRootDisplayName = ds.name
            lastErrorMessage = nil
            isLoading = false
            settleCurrentLevel()
            return .connected
        } catch {
            adapter.disconnect()
            let result = RemoteConnectionResult.failed(Self.connectionFailure(for: error))
            guard isCurrentSource(generation, dataSourceID: ds.id) else { return result }
            isLoading = false
            activeRemoteAdapter = nil
            settleCurrentLevel()
            return result
        }
    }

    static func connectionFailure(for error: any Error) -> RemoteConnectionFailure {
        if let failure = error as? RemoteConnectionFailure { return failure }
        if error is FileBrowsingDomain.ConnectionInfoError { return .invalidAddress }
        if let webDAVError = error as? WebDAVError {
            switch webDAVError {
            case .requestFailed(let code) where code == 401 || code == 403: return .credentialsRejected
            case .invalidConnectionInfo: return .invalidAddress
            case .notConnected, .invalidResponse, .requestFailed, .malformedResponse, .streamingFailed: return .serverUnreachable
            }
        }
        if let smbError = error as? SMBError { return SMBDataSourceAdapter.connectionFailure(for: smbError) }
        var current: NSError? = error as NSError
        var visited: Set<ObjectIdentifier> = []
        while let candidate = current {
            guard visited.insert(ObjectIdentifier(candidate)).inserted else { break }
            if candidate.domain == NSURLErrorDomain {
                switch URLError.Code(rawValue: candidate.code) {
                case .userAuthenticationRequired, .userCancelledAuthentication: return .credentialsRejected
                case .badURL, .unsupportedURL: return .invalidAddress
                default: return .serverUnreachable
                }
            }
            current = candidate.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return .serverUnreachable
    }

    public func loadFiles() async {
        let generation = sourceGeneration
        isLoading = true
        defer { if sourceGeneration == generation { isLoading = false } }
        if let remoteAdapter = activeRemoteAdapter {
            let dataSourceID = activeDataSource?.id
            do {
                let newFiles = try await remoteAdapter.listContents(at: currentRemotePath)
                let newFolders = try await remoteAdapter.listFolders(at: currentRemotePath)
                guard sourceGeneration == generation, activeDataSource?.id == dataSourceID else { return }
                Self.mergeByID(&files, with: newFiles)
                Self.mergeByID(&folders, with: newFolders)
                lastErrorMessage = nil
            } catch {
                guard sourceGeneration == generation, activeDataSource?.id == dataSourceID else { return }
                if !reconnectAttempted, Self.isNetworkRecoverableError(error), let ds = activeDataSource {
                    reconnectAttempted = true
                    await reconnectAndSurfaceFailure(to: ds)
                    reconnectAttempted = false
                    return
                }
                lastErrorMessage = "Failed to load files: \(error.localizedDescription)"
            }
            applySortToLevel()
            loadProgressForFiles()
            settleCurrentLevel()
            return
        }
        if let dataSource = activeDataSource {
            await reconnectAndSurfaceFailure(to: dataSource)
            return
        }
        let localPath = remotePathStack.isEmpty ? "." : currentRemotePath
        do {
            let newFiles = try await localDataSource.listContents(at: localPath)
            let newFolders = try await localDataSource.listFolders(at: localPath)
            guard sourceGeneration == generation, activeDataSource == nil else { return }
            Self.mergeByID(&files, with: newFiles)
            Self.mergeByID(&folders, with: newFolders)
            lastErrorMessage = nil
        } catch {
            guard sourceGeneration == generation, activeDataSource == nil else { return }
            lastErrorMessage = "Failed to load files: \(error.localizedDescription)"
            #if DEBUG
            print("[FileBrowser] loadFiles failed: \(error)")
            #endif
        }
        applySortToLevel()
        loadProgressForFiles()
        settleCurrentLevel()
    }

    private func reconnectAndSurfaceFailure(to dataSource: FileBrowsingDomain.DataSource) async {
        let result = await connectToDataSource(dataSource)
        guard case .failed(let failure) = result, activeDataSource?.id == dataSource.id, activeRemoteAdapter == nil, !isLoading else { return }
        lastErrorMessage = failure.localizedDescription
    }

    private func settleCurrentLevel() { settledLevel = currentLevel }

    private func enterLevel() {
        settledLevel = nil
        files = []
        folders = []
    }

    private static func mergeByID<T: Identifiable>(_ current: inout [T], with incoming: [T]) {
        let byID = Dictionary(incoming.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        let oldIDs = Set(current.map(\.id))
        let newIDs = Set(incoming.map(\.id))
        current = current.filter { newIDs.contains($0.id) }.map { byID[$0.id] ?? $0 } + incoming.filter { !oldIDs.contains($0.id) }
    }

    public func deleteFile(_ file: FileBrowsingDomain.MediaFile) async {
        guard activeRemoteAdapter == nil else { lastErrorMessage = "Only local files can be deleted."; return }
        guard isInDocumentsFolder else { lastErrorMessage = "Only files in the app Documents folder can be deleted."; return }
        do {
            try fileManager.removeItem(at: file.url)
            files.removeAll { $0.id == file.id }
        } catch {
            lastErrorMessage = "Failed to delete \"\(file.name)\": \(error.localizedDescription)"
        }
    }

    public func selectFile(_ file: FileBrowsingDomain.MediaFile) {
        if file.fileExtension.caseInsensitiveCompare("iso") == .orderedSame {
            Task { [weak self] in await self?.openBluRayDisc(for: file) }
            return
        }
        playbackCollection = files.sorted { NaturalMediaNameOrder.lessThan($0.name, id: $0.id, $1.name, id: $1.id) }
        currentPlaybackFileID = file.id
        Task { [weak self] in
            guard let self else { return }
            do {
                let request = try await playbackPreparation.resolve {
                    try await Task.sleep(for: .milliseconds(20))
                    return try await self.playbackItem(for: file)
                }
                logger.info("file selected name=\(file.name, privacy: .public)")
                dispatchPlayback(request)
            } catch is CancellationError {
                return
            } catch {
                lastErrorMessage = "Failed to open \"\(file.name)\": \(error.localizedDescription)"
                logger.error("file selection failed name=\(file.name, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func dispatchPlayback(_ item: MediaPlaybackItem) {
        if let onPrepareFile {
            detailNavigationRequest = item
            onPrepareFile(item)
        } else {
            onPlayFile(item)
        }
    }

    public func openBluRayDisc(for file: FileBrowsingDomain.MediaFile) async {
        let openStartedAt = Date()
        logger.info("disc.open.start name=\(file.name, privacy: .public)")
        bluRayOpenGeneration &+= 1
        let openGeneration = bluRayOpenGeneration
        let parent = (files: files, folders: folders, canUp: canNavigateUp, title: currentRootDisplayName)
        let expectedLevel = currentLevel
        isLoading = true
        enterLevel()
        do {
            let resolved = try await (activeRemoteAdapter ?? localDataSource).resolvePlayableSource(for: file)
            logger.info("disc.open.resolved ms=\(Int(Date().timeIntervalSince(openStartedAt) * 1000), privacy: .public)")
            if let handle = resolved.byteStreamHandle {
                await handle.setSpeculativePrefetch(enabled: false)
                let block = await handle.prefetchBlockSize()
                if block > 0 { try? await handle.prewarm(byteCount: block) }
                logger.info("disc.open.prewarm ms=\(Int(Date().timeIntervalSince(openStartedAt) * 1000), privacy: .public) bytes=\(block, privacy: .public)")
            }
            let source = BluRayBrowseLevel.Source.image(file: file, resolved: resolved)
            let presentation = try await catalogTitles(source: source, identity: .versioned(versionedIdentity(for: file, resolvedURL: resolved.url)))
            guard currentLevel == expectedLevel, bluRayOpenGeneration == openGeneration else {
                resolved.byteStreamHandle?.release()
                return
            }
            await resolved.byteStreamHandle?.setSpeculativePrefetch(enabled: true)
            resolved.byteStreamHandle?.retain()
            logger.info("disc.open.ready ms=\(Int(Date().timeIntervalSince(openStartedAt) * 1000), privacy: .public) titles=\(presentation.titles.count, privacy: .public)")
            enterBluRayLevel(source: source, presentation: presentation, parent: parent)
        } catch {
            guard currentLevel == expectedLevel, bluRayOpenGeneration == openGeneration else { return }
            restoreParent(parent)
            isLoading = false
            lastErrorMessage = BluRayDiscErrorPresentation.message(for: error)
            settleCurrentLevel()
        }
    }

    public func selectBluRayTitle(_ title: BluRayTitleItem) {
        guard let level = currentBluRayLevel, level.titles.contains(where: { $0.playlistID == title.playlistID }) else { return }
        dispatchPlayback(MediaPlaybackItem(
            id: title.mediaItemID,
            url: level.source.url,
            displayName: title.displayName,
            stableIdentifier: title.versionedIdentity?.mediaIdentity.storageKey,
            sizeInBytes: level.source.sizeInBytes,
            collectionOrigin: .sourceDirectory,
            versionedIdentity: title.versionedIdentity,
            accessLease: level.source.accessLease,
            byteStreamHandle: level.source.byteStreamHandle,
            selection: .bluRayPlaylist(title.playlistID, source: level.source.discSource),
            streamLanguages: level.streamLanguages[title.playlistID] ?? [:]
        ))
    }

    public func browseFilesInCurrentBluRayDisc() async {
        guard let level = currentBluRayLevel else { return }
        switch level.source {
        case .image: return
        case .localFolder(let folder, _, _), .remoteFolder(let folder, _):
            clearBluRayState()
            restoreParent((level.parentFiles, level.parentFolders, level.parentCanNavigateUp, level.parentRootDisplayName))
            await navigateToFolderContents(folder)
        }
    }

    private func enterBluRayLevel(
        source: BluRayBrowseLevel.Source,
        presentation: (content: BluRayDiscContent, titles: [BluRayTitleItem], streamLanguages: [BluRayPlaylistID: [Int: String]]),
        parent: (files: [FileBrowsingDomain.MediaFile], folders: [FileBrowsingDomain.MediaFolder], canUp: Bool, title: String)
    ) {
        currentBluRayLevel = BluRayBrowseLevel(
            source: source, content: presentation.content, titles: presentation.titles, streamLanguages: presentation.streamLanguages,
            parentFiles: parent.files, parentFolders: parent.folders, parentCanNavigateUp: parent.canUp, parentRootDisplayName: parent.title
        )
        forwardBluRayLevel = nil
        currentBluRayGroup = nil
        forwardBluRayGroup = nil
        currentRootDisplayName = presentation.content.name
        canNavigateUp = true
        canNavigateForward = false
        lastErrorMessage = nil
        isLoading = false
        settleCurrentLevel()
    }

    private func restoreParent(_ parent: (files: [FileBrowsingDomain.MediaFile], folders: [FileBrowsingDomain.MediaFolder], canUp: Bool, title: String)) {
        files = parent.files
        folders = parent.folders
        canNavigateUp = parent.canUp
        currentRootDisplayName = parent.title
    }

    private func clearBluRayState() {
        currentBluRayLevel = nil
        forwardBluRayLevel = nil
        currentBluRayGroup = nil
        forwardBluRayGroup = nil
    }

    private func catalogTitles(
        source: BluRayBrowseLevel.Source,
        identity: BluRayDiscIdentityBasis
    ) async throws -> (content: BluRayDiscContent, titles: [BluRayTitleItem], streamLanguages: [BluRayPlaylistID: [Int: String]]) {
        let startedAt = Date()
        let loaded: LoadedBluRayCatalog
        if case .versioned(let versioned?) = identity, let cached = await BluRayCatalogCache.shared.value(for: versioned) {
            loaded = cached
        } else {
            loaded = try await bluRayCatalog(source.discSource)
            if case .versioned(let versioned?) = identity { await BluRayCatalogCache.shared.store(loaded, for: versioned) }
        }
        logger.info("disc.catalog.loaded ms=\(Int(Date().timeIntervalSince(startedAt) * 1000), privacy: .public)")
        let discIdentity: VersionedMediaIdentity? = switch identity {
        case .versioned(let id): id
        case .directory(let mediaID): VersionedMediaIdentity(mediaIdentity: mediaID, contentRevision: .directoryManifest(loaded.manifest))
        }
        let presentation = try loaded.present(sourceName: source.displayName, identity: discIdentity)
        return (presentation.content, presentation.titles, loaded.catalog.streamLanguagesByPlaylist)
    }

    private func versionedIdentity(for file: FileBrowsingDomain.MediaFile, resolvedURL: URL) -> VersionedMediaIdentity? {
        if let ds = activeDataSource {
            return .remote(
                sourceKey: ds.connectionInfo.mediaIdentitySourceKey, canonicalPath: file.url.path,
                entityTag: file.remoteEntityTag, sizeInBytes: file.sizeInBytes, modifiedAt: file.modifiedAt
            )
        }
        return .local(resolvedURL)
    }

    public func playbackItem(for file: FileBrowsingDomain.MediaFile) async throws -> MediaPlaybackItem {
        let provider: any FileProviding = activeRemoteAdapter ?? localDataSource
        let resolvedSource = try await provider.resolvePlayableSource(for: file)
        let playableURL = resolvedSource.url
        let dataSource = activeDataSource
        let discovery = ExternalSubtitleDiscovery { await Self.resolvedExternalSubtitleSources(for: file, provider: provider, dataSource: dataSource) }
        let sourceAccess = resolvedSource.accessLease ?? (playableURL.isFileURL ? MediaAccessLease.securityScoped(securityScopedRootURL ?? playableURL) : nil)
        let versioned = versionedIdentity(for: file, resolvedURL: playableURL)
        let scope = TrackPreferenceScope.file(
            sourceKey: activeDataSource?.connectionInfo.mediaIdentitySourceKey ?? "local",
            directoryPath: file.url.deletingLastPathComponent().path,
            fileName: file.name,
            itemIdentity: versioned?.mediaIdentity
        )
        return MediaPlaybackItem(
            id: file.id,
            url: playableURL,
            displayName: file.name,
            stableIdentifier: makeStableIdentifier(for: file, playableURL: playableURL),
            sizeInBytes: file.sizeInBytes,
            collectionOrigin: .sourceDirectory,
            versionedIdentity: versioned,
            trackPreferenceScope: scope,
            accessLease: sourceAccess,
            byteStreamHandle: resolvedSource.byteStreamHandle,
            externalSubtitleDiscovery: discovery
        )
    }

    public func artworkURL(for file: FileBrowsingDomain.MediaFile) -> URL? {
        let identity: MediaIdentity? = activeDataSource.map {
            .remote(sourceKey: $0.connectionInfo.mediaIdentitySourceKey, canonicalPath: file.url.path)
        } ?? VersionedMediaIdentity.localIdentity(file.url)
        return identity.flatMap { ArtworkStore.shared.fileURL(for: ArtworkKey(mediaStorageKey: $0.storageKey)) }
    }

    private static func resolvedExternalSubtitleSources(
        for mediaFile: FileBrowsingDomain.MediaFile,
        provider: any FileProviding,
        dataSource: FileBrowsingDomain.DataSource?
    ) async -> [ResolvedExternalSubtitleSource] {
        let listedFiles: [FileBrowsingDomain.MediaFile]
        do {
            listedFiles = try await provider.listSubtitleFiles(at: mediaFile.url.deletingLastPathComponent().path)
        } catch {
            Logger(subsystem: "app.enchron", category: "ExternalSubtitleDiscovery").error(
                "external subtitle discovery failed error=\(error.localizedDescription, privacy: .public)"
            )
            return []
        }
        var sources: [ResolvedExternalSubtitleSource] = []
        for candidate in ExternalSubtitleAssociation.matching(mediaFile: mediaFile, subtitleFiles: listedFiles) {
            if Task.isCancelled { break }
            let resolved: ResolvedMediaSource
            do {
                resolved = try await provider.resolveSubtitleSource(for: candidate)
            } catch {
                Logger(subsystem: "app.enchron", category: "ExternalSubtitleDiscovery").error(
                    "external subtitle resolution failed source=\(candidate.name, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
                )
                continue
            }
            let versioned: VersionedMediaIdentity? = dataSource.map {
                .remote(sourceKey: $0.connectionInfo.mediaIdentitySourceKey, canonicalPath: candidate.url.path,
                        entityTag: candidate.remoteEntityTag, sizeInBytes: candidate.sizeInBytes, modifiedAt: candidate.modifiedAt)
            } ?? .local(resolved.url)
            let fallback: MediaIdentity = dataSource.map {
                .remote(sourceKey: $0.connectionInfo.mediaIdentitySourceKey, canonicalPath: candidate.url.path)
            } ?? .localPathFallback(canonicalPath: candidate.url.absoluteString)
            sources.append(ResolvedExternalSubtitleSource(
                id: versioned?.mediaIdentity.storageKey ?? fallback.storageKey,
                url: resolved.url,
                displayName: candidate.name,
                versionedIdentity: versioned,
                accessLease: resolved.accessLease,
                byteStreamHandle: resolved.byteStreamHandle
            ))
        }
        return sources
    }

    public var hasNextPlaybackItem: Bool {
        guard let currentPlaybackFileID, let index = playbackCollection.firstIndex(where: { $0.id == currentPlaybackFileID }) else { return false }
        return playbackCollection.indices.contains(index + 1)
    }

    public func nextPlaybackItem() async -> MediaPlaybackItem? {
        guard let currentPlaybackFileID, let index = playbackCollection.firstIndex(where: { $0.id == currentPlaybackFileID }),
              playbackCollection.indices.contains(index + 1) else { return nil }
        return await openCollectionFile(playbackCollection[index + 1])
    }

    public var mediaCollectionSnapshot: MediaCollectionSnapshot {
        MediaCollectionSnapshot(entries: playbackCollection.map { MediaCollectionEntry(id: $0.id, displayName: $0.name, isCurrent: $0.id == currentPlaybackFileID) })
    }

    public func playbackItem(forCollectionItemID id: UUID) async -> MediaPlaybackItem? {
        guard let file = playbackCollection.first(where: { $0.id == id }) else { return nil }
        return await openCollectionFile(file)
    }

    private func openCollectionFile(_ file: FileBrowsingDomain.MediaFile) async -> MediaPlaybackItem? {
        do {
            let request = try await playbackItem(for: file)
            currentPlaybackFileID = file.id
            return request
        } catch {
            lastErrorMessage = "Failed to open \"\(file.name)\": \(error.localizedDescription)"
            return nil
        }
    }

    public func resolveSourceItem(dataSourceID: UUID, path: String, reference: FileBrowsingDomain.MediaReference) async throws -> ResolvedMediaSource {
        if dataSourceID == localDataSourceID {
            if let parsed = URL(string: path), parsed.scheme != nil { return ResolvedMediaSource(url: parsed) }
            if path.hasPrefix("/") { return ResolvedMediaSource(url: URL(fileURLWithPath: path)) }
            throw LocalDataSourceError.itemNotReachable
        }
        guard let ds = savedDataSources.first(where: { $0.id == dataSourceID }),
              let adapter = Self.createRemoteAdapter(for: ds, credentialStore: credentialStore),
              let url = URL(string: path) else { throw MediaReferenceResolver.ResolutionError.unavailableSource }
        defer { adapter.disconnect() }
        try await adapter.connect(with: ds.connectionInfo)
        let file = FileBrowsingDomain.MediaFile(name: reference.name, sizeInBytes: reference.sizeInBytes, modifiedAt: reference.modifiedAt, fileExtension: reference.fileExtension, url: url)
        return try await adapter.resolvePlayableSource(for: file)
    }

    func resolveSourceBluRayDisc(dataSourceID: UUID, path: String, reference: FileBrowsingDomain.MediaReference) async throws -> BluRayDiscSource {
        guard let ds = savedDataSources.first(where: { $0.id == dataSourceID }),
              let adapter = Self.createRemoteAdapter(for: ds, credentialStore: credentialStore) else { throw MediaReferenceResolver.ResolutionError.unavailableSource }
        let folderURL = ds.sourceType == .smb ? (URL(string: "smb://placeholder\(path)") ?? URL(fileURLWithPath: path)) : URL(fileURLWithPath: path)
        defer { adapter.disconnect() }
        try await adapter.connect(with: ds.connectionInfo)
        let folder = FileBrowsingDomain.MediaFolder(name: reference.name, dataSourceID: dataSourceID, path: path, url: folderURL, modifiedAt: reference.modifiedAt)
        guard let source = try await adapter.bluRayDiscSource(for: folder) else { throw BluRayDiscError.unsupported("The saved folder is not a Blu-ray disc.") }
        return source
    }

    func externalSubtitleDiscovery(dataSourceID: UUID, path: String, reference: FileBrowsingDomain.MediaReference) throws -> ExternalSubtitleDiscovery {
        guard let url = URL(string: path) else { throw MediaReferenceResolver.ResolutionError.unavailableSource }
        let file = FileBrowsingDomain.MediaFile(
            name: reference.name, sizeInBytes: reference.sizeInBytes, modifiedAt: reference.modifiedAt,
            fileExtension: reference.fileExtension, url: url, remoteEntityTag: reference.remoteEntityTag
        )
        if dataSourceID == localDataSourceID {
            let provider = localDataSource
            return ExternalSubtitleDiscovery { await Self.resolvedExternalSubtitleSources(for: file, provider: provider, dataSource: nil) }
        }
        guard let dataSource = savedDataSources.first(where: { $0.id == dataSourceID }) else { throw MediaReferenceResolver.ResolutionError.unavailableSource }
        let credentialStore = credentialStore
        return ExternalSubtitleDiscovery {
            guard let adapter = Self.createRemoteAdapter(for: dataSource, credentialStore: credentialStore) else {
                throw MediaReferenceResolver.ResolutionError.unavailableSource
            }
            defer { adapter.disconnect() }
            try Task.checkCancellation()
            try await adapter.connect(with: dataSource.connectionInfo)
            try Task.checkCancellation()
            return await Self.resolvedExternalSubtitleSources(for: file, provider: adapter, dataSource: dataSource)
        }
    }

    public func navigateToFolder(_ folder: FileBrowsingDomain.MediaFolder) async {
        let discSource: BluRayBrowseLevel.Source?
        if activeRemoteAdapter == nil, let discRoot = LocalDataSourceAdapter.bluRayDiscRootURL(for: folder.url) {
            discSource = .localFolder(folder: folder, rootURL: discRoot, accessLease: MediaAccessLease.securityScoped(securityScopedRootURL ?? discRoot))
        } else if let activeRemoteAdapter {
            do {
                discSource = try await activeRemoteAdapter.bluRayDiscSource(for: folder).map { .remoteFolder(folder: folder, source: $0) }
            } catch {
                lastErrorMessage = error.localizedDescription
                settleCurrentLevel()
                return
            }
        } else {
            discSource = nil
        }
        guard let discSource else {
            await navigateToFolderContents(folder)
            return
        }
        bluRayOpenGeneration &+= 1
        let openGeneration = bluRayOpenGeneration
        let parent = (files: files, folders: folders, canUp: canNavigateUp, title: currentRootDisplayName)
        let expectedLevel = currentLevel
        isLoading = true
        enterLevel()
        do {
            let presentation = try await catalogTitles(source: discSource, identity: .directory(mediaIdentity(for: folder, source: discSource)))
            guard currentLevel == expectedLevel, bluRayOpenGeneration == openGeneration else { return }
            enterBluRayLevel(source: discSource, presentation: presentation, parent: parent)
        } catch {
            guard currentLevel == expectedLevel, bluRayOpenGeneration == openGeneration else { return }
            restoreParent(parent)
            isLoading = false
            let message = BluRayDiscErrorPresentation.message(for: error)
            await navigateToFolderContents(folder)
            lastErrorMessage = message
        }
    }

    private func navigateToFolderContents(_ folder: FileBrowsingDomain.MediaFolder) async {
        forwardBluRayLevel = nil
        if remotePathStack.isEmpty { remotePathStack.append(activeRemoteAdapter != nil ? currentRemotePath : "/") }
        remotePathStack.append(folder.path)
        currentRemotePath = folder.path
        canNavigateUp = remotePathStack.count > 1
        forwardPathStack.removeAll()
        canNavigateForward = false
        currentRootDisplayName = folder.name
        enterLevel()
        await loadFiles()
    }

    private func mediaIdentity(for folder: FileBrowsingDomain.MediaFolder, source: BluRayBrowseLevel.Source) -> MediaIdentity {
        if let ds = activeDataSource { return .remote(sourceKey: ds.connectionInfo.mediaIdentitySourceKey, canonicalPath: source.url.path) }
        let canonical = source.url.lastPathComponent.caseInsensitiveCompare("BDMV") == .orderedSame ? source.url.deletingLastPathComponent() : source.url
        return VersionedMediaIdentity.local(canonical)?.mediaIdentity ?? .localPathFallback(canonicalPath: canonical.standardizedFileURL.path)
    }

    public func navigateUp() async {
        if let group = currentBluRayGroup {
            currentBluRayGroup = nil
            forwardBluRayGroup = group
            searchText = ""
            canNavigateForward = true
            settleCurrentLevel()
            return
        }
        if let level = currentBluRayLevel {
            currentBluRayLevel = nil
            forwardBluRayLevel = level
            restoreParent((level.parentFiles, level.parentFolders, level.parentCanNavigateUp, level.parentRootDisplayName))
            canNavigateForward = true
            settleCurrentLevel()
            return
        }
        guard remotePathStack.count > 1 else { return }
        forwardPathStack.append(remotePathStack.removeLast())
        canNavigateForward = true
        let previousPath = remotePathStack.last ?? "/"
        currentRemotePath = previousPath
        canNavigateUp = remotePathStack.count > 1
        currentRootDisplayName = displayNameForLevel(path: previousPath, isRoot: remotePathStack.count == 1)
        enterLevel()
        await loadFiles()
    }

    public func navigateForward() async {
        if let group = forwardBluRayGroup, currentBluRayLevel != nil {
            forwardBluRayGroup = nil
            currentBluRayGroup = group
            searchText = ""
            canNavigateForward = false
            settleCurrentLevel()
            return
        }
        if let level = forwardBluRayLevel {
            forwardBluRayLevel = nil
            currentBluRayLevel = level
            files = []
            folders = []
            canNavigateUp = true
            canNavigateForward = forwardBluRayGroup != nil
            currentBluRayGroup = nil
            currentRootDisplayName = level.content.name
            settleCurrentLevel()
            return
        }
        guard let next = forwardPathStack.popLast() else { return }
        remotePathStack.append(next)
        currentRemotePath = next
        canNavigateUp = remotePathStack.count > 1
        canNavigateForward = !forwardPathStack.isEmpty
        let name = (next as NSString).lastPathComponent
        currentRootDisplayName = name.removingPercentEncoding ?? name
        enterLevel()
        await loadFiles()
    }

    public var breadcrumbSegments: [(name: String, index: Int)] {
        guard !remotePathStack.isEmpty else {
            if let currentBluRayLevel {
                var segments = [(currentBluRayLevel.parentRootDisplayName, 0), (currentBluRayLevel.content.name, -1)]
                if let group = currentBluRayGroup { segments.append((group.displayName, -2)) }
                return segments
            }
            return [(currentRootDisplayName, 0)]
        }
        var segments: [(name: String, index: Int)] = [(rootDisplayName, 0)]
        for i in 1..<remotePathStack.count {
            let name = (remotePathStack[i] as NSString).lastPathComponent
            segments.append((name.removingPercentEncoding ?? name, i))
        }
        if let currentBluRayLevel {
            segments.append((currentBluRayLevel.content.name, -1))
            if let group = currentBluRayGroup { segments.append((group.displayName, -2)) }
        }
        return segments
    }

    public func navigateToBreadcrumb(index: Int) async {
        if index == -2 { return }
        if index == -1 {
            if currentBluRayGroup != nil { await navigateUp() }
            return
        }
        if let level = currentBluRayLevel {
            clearBluRayState()
            restoreParent((level.parentFiles, level.parentFolders, level.parentCanNavigateUp, level.parentRootDisplayName))
        }
        guard index >= 0, index < remotePathStack.count else { return }
        remotePathStack = Array(remotePathStack.prefix(index + 1))
        let targetPath = remotePathStack.last ?? "/"
        currentRemotePath = targetPath
        canNavigateUp = remotePathStack.count > 1
        currentRootDisplayName = displayNameForLevel(path: targetPath, isRoot: index == 0)
        enterLevel()
        await loadFiles()
    }

    public func selectLocalFolder(_ folderURL: URL) async {
        let generation = beginSourceGeneration()
        let normalizedURL = folderURL.resolvingSymlinksInPath().standardizedFileURL
        resetForLocalSource()
        do {
            guard try normalizedURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                lastErrorMessage = "Selected item is not a folder."
                settleCurrentLevel()
                return
            }
        } catch {
            lastErrorMessage = "Unable to access selected folder: \(error.localizedDescription)"
            settleCurrentLevel()
            return
        }
        if securityScopedRootURL?.standardizedFileURL != normalizedURL {
            securityScopedRootURL?.stopAccessingSecurityScopedResource()
            securityScopedRootURL = nil
        }
        if normalizedURL.startAccessingSecurityScopedResource() { securityScopedRootURL = normalizedURL }
        rootURL = normalizedURL
        currentRootDisplayName = normalizedURL.lastPathComponent.isEmpty ? normalizedURL.path : normalizedURL.lastPathComponent
        await connectAndLoad(generation: generation)
    }

    public func useDefaultFolder() async {
        let generation = beginSourceGeneration()
        resetForLocalSource()
        securityScopedRootURL?.stopAccessingSecurityScopedResource()
        securityScopedRootURL = nil
        rootURL = defaultRootURL
        currentRootDisplayName = defaultRootURL.lastPathComponent.isEmpty ? defaultRootURL.path : defaultRootURL.lastPathComponent
        await connectAndLoad(generation: generation)
    }

    private func resetForLocalSource() {
        activeDataSource = nil
        activeRemoteAdapter?.disconnect()
        activeRemoteAdapter = nil
        enterLevel()
        remotePathStack = []
        canNavigateUp = false
    }

    private var rootDisplayName: String {
        if let ds = activeDataSource { return ds.name }
        return rootURL.lastPathComponent.isEmpty ? rootURL.path : rootURL.lastPathComponent
    }

    private func displayNameForLevel(path: String, isRoot: Bool) -> String {
        if isRoot, activeDataSource != nil || activeRemoteAdapter == nil { return rootDisplayName }
        let name = (path as NSString).lastPathComponent
        return name.removingPercentEncoding ?? name
    }

    private func connectAndLoad(generation: UInt64) async {
        activeRemoteAdapter?.disconnect()
        activeRemoteAdapter = nil
        do {
            try await localDataSource.connect(with: .init(sourceType: .local, rootPath: rootURL.path))
            guard sourceGeneration == generation, activeDataSource == nil else { return }
            await loadFiles()
        } catch {
            guard sourceGeneration == generation, activeDataSource == nil else { return }
            files = []
            lastErrorMessage = "Failed to connect local data source: \(error.localizedDescription)"
            #if DEBUG
            print("[FileBrowser] connect failed: \(error)")
            #endif
            settleCurrentLevel()
        }
    }

    private func beginSourceGeneration() -> UInt64 {
        sourceGeneration &+= 1
        bluRayOpenGeneration &+= 1
        clearBluRayState()
        return sourceGeneration
    }

    private func isCurrentSource(_ generation: UInt64, dataSourceID: UUID) -> Bool {
        sourceGeneration == generation && activeDataSource?.id == dataSourceID
    }

    private func persistDataSources() {
        savedDataSourceStore.saveSavedDataSourceRecords(try? JSONEncoder().encode(savedDataSources.map(SavedDataSourceRecord.init)))
    }

    private func applySortToLevel() {
        let criteria = sortCriteria
        files = criteria.sorted(files)
        folders = criteria.sorted(folders)
    }

    private func makeStableIdentifier(for file: FileBrowsingDomain.MediaFile, playableURL: URL) -> String {
        if let ds = activeDataSource {
            let dir = currentRemotePath == "/" ? "" : currentRemotePath
            let host = ds.connectionInfo.host ?? ds.name
            let port = ds.connectionInfo.port.map(String.init) ?? "-"
            return "\(dir)/\(file.name)|\(file.sizeInBytes)|\(ds.sourceType.rawValue):\(host):\(port)"
        }
        return "\(playableURL.path)|\(file.sizeInBytes)|local"
    }

    private func loadProgressForFiles() {
        let currentFiles = files
        let currentGeneration = sourceGeneration
        Task { [weak self] in
            guard let self else { return }
            var map: [UUID: VideoCardViewingState] = [:]
            for file in currentFiles {
                let identity: MediaIdentity? = self.activeDataSource.map {
                    .remote(sourceKey: $0.connectionInfo.mediaIdentitySourceKey, canonicalPath: file.url.path)
                } ?? VersionedMediaIdentity.localIdentity(file.url)
                guard let identity, let state = await self.viewingStateProvider(identity) else { continue }
                map[file.id] = state
            }
            guard self.sourceGeneration == currentGeneration,
                  Set(self.files.map(\.id)) == Set(currentFiles.map(\.id)) else { return }
            self.fileViewingStates = map
            guard let durationProbe = self.durationProbe else { return }
            for file in currentFiles where map[file.id] == nil {
                guard self.sourceGeneration == currentGeneration else { return }
                guard let duration = await self.probeDuration(for: file, using: durationProbe) else { continue }
                guard self.sourceGeneration == currentGeneration,
                      Set(self.files.map(\.id)) == Set(currentFiles.map(\.id)),
                      self.fileViewingStates[file.id] == nil else { continue }
                self.fileViewingStates[file.id] = VideoCardViewingState(positionSeconds: 0, durationSeconds: duration, isCompleted: false)
            }
        }
    }

    private func probeDuration(for file: FileBrowsingDomain.MediaFile, using probe: MediaDurationProbe) async -> Double? {
        guard let resolved = try? await (activeRemoteAdapter ?? localDataSource).resolvePlayableSource(for: file) else { return nil }
        defer { resolved.byteStreamHandle?.release() }
        guard let identity = versionedIdentity(for: file, resolvedURL: resolved.url) else { return nil }
        return await probe(resolved, identity)
    }

    public func refreshViewingStates() { loadProgressForFiles() }

    private static func isNetworkRecoverableError(_ error: Error) -> Bool {
        if let smb = error as? SMBError {
            if case .networkFailed = smb { return true }
            if case .notConnected = smb { return true }
            return false
        }
        if let dav = error as? WebDAVError {
            if case .notConnected = dav { return true }
            if case .requestFailed(let code) = dav, code >= 500 { return true }
            return false
        }
        return (error as NSError).domain == NSURLErrorDomain
    }
}

private nonisolated final class CredentialOverlayStore: CredentialStoring, @unchecked Sendable {
    private let base: any CredentialStoring
    private let sourceID: String
    private let credential: StorageCredential

    init(base: any CredentialStoring, sourceID: String, credential: StorageCredential) {
        self.base = base
        self.sourceID = sourceID
        self.credential = credential
    }

    func saveCredential(for sourceID: String, credential: StorageCredential) throws { try base.saveCredential(for: sourceID, credential: credential) }
    func loadCredential(for sourceID: String) throws -> StorageCredential? { sourceID == self.sourceID ? credential : try base.loadCredential(for: sourceID) }
    func deleteCredential(for sourceID: String) throws { try base.deleteCredential(for: sourceID) }
}

private struct SavedDataSourceRecord: Codable {
    struct Connection: Codable {
        let sourceType: String
        let address: String?
        let scheme: String?
        let host: String?
        let port: Int?
        let username: String?
        let rootPath: String

        init(_ info: FileBrowsingDomain.ConnectionInfo) {
            sourceType = info.sourceType.rawValue
            address = info.address
            scheme = info.scheme
            host = info.host
            port = info.port
            username = info.username
            rootPath = info.rootPath
        }
    }

    let id: String
    let name: String
    let sourceType: String
    let connectionInfo: Connection

    init(_ ds: FileBrowsingDomain.DataSource) {
        id = ds.id.uuidString
        name = ds.name
        sourceType = ds.sourceType.rawValue
        connectionInfo = Connection(ds.connectionInfo)
    }

    var domainValue: FileBrowsingDomain.DataSource? {
        guard let uuid = UUID(uuidString: id), let type = FileBrowsingDomain.SourceType(rawValue: sourceType) else { return nil }
        let info = FileBrowsingDomain.ConnectionInfo(
            sourceType: FileBrowsingDomain.SourceType(rawValue: connectionInfo.sourceType) ?? type,
            address: connectionInfo.address, scheme: connectionInfo.scheme, host: connectionInfo.host,
            port: connectionInfo.port, username: connectionInfo.username, rootPath: connectionInfo.rootPath
        )
        return FileBrowsingDomain.DataSource(id: uuid, name: name, sourceType: type, connectionInfo: info)
    }
}
