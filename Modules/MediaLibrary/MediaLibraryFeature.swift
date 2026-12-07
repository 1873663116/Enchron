import Foundation
import MediaSource
import Observation

@MainActor
@Observable
public final class MediaLibraryUIState {
    public enum SourceSelection: Equatable, Sendable {
        case mediaLibrary
        case dataSource(UUID)

        public var isDataSource: Bool {
            if case .dataSource = self { true } else { false }
        }

        public var dataSourceID: UUID? {
            if case .dataSource(let id) = self { id } else { nil }
        }
    }

    public enum ViewMode: String, Codable, Sendable { case grid, list }

    public var sourceSelection: SourceSelection = .mediaLibrary
    public var viewMode: ViewMode {
        didSet { if viewMode != oldValue { persistPreferences() } }
    }
    public var sidebarIsVisible = true
    public var sortCriteria: FileBrowsingDomain.SortCriteria {
        didSet {
            guard sortCriteria != oldValue else { return }
            persistPreferences()
            sortCriteriaDidChange?(sortCriteria)
        }
    }

    @ObservationIgnored private let store: (any MediaLibraryUIPreferencesStoring)?
    @ObservationIgnored private var sortCriteriaDidChange: (@MainActor (FileBrowsingDomain.SortCriteria) -> Void)?

    public init(store: (any MediaLibraryUIPreferencesStoring)? = nil) {
        self.store = store
        let prefs = store.flatMap { $0.loadPreferences() }.flatMap { try? JSONDecoder().decode(PersistedPreferences.self, from: $0) }
        viewMode = prefs?.viewMode ?? .grid
        sortCriteria = prefs?.sortCriteria ?? .nameAscending
    }

    func observeSortCriteriaChanges(_ observer: @escaping @MainActor (FileBrowsingDomain.SortCriteria) -> Void) {
        sortCriteriaDidChange = observer
    }

    private func persistPreferences() {
        guard let store, let data = try? JSONEncoder().encode(PersistedPreferences(viewMode: viewMode, sortCriteria: sortCriteria)) else { return }
        store.savePreferences(data)
    }
}

private struct PersistedPreferences: Codable {
    enum SortKey: String, Codable { case name, modifiedDate, size }
    enum SortOrder: String, Codable { case ascending, descending }

    let viewMode: MediaLibraryUIState.ViewMode
    let sortKey: SortKey
    let sortOrder: SortOrder

    init(viewMode: MediaLibraryUIState.ViewMode, sortCriteria: FileBrowsingDomain.SortCriteria) {
        self.viewMode = viewMode
        sortKey = switch sortCriteria.key {
        case .name: .name
        case .modifiedDate: .modifiedDate
        case .size: .size
        }
        sortOrder = sortCriteria.order == .ascending ? .ascending : .descending
    }

    var sortCriteria: FileBrowsingDomain.SortCriteria {
        let key: FileBrowsingDomain.SortCriteria.Key = switch sortKey {
        case .name: .name
        case .modifiedDate: .modifiedDate
        case .size: .size
        }
        return FileBrowsingDomain.SortCriteria(key: key, order: sortOrder == .ascending ? .ascending : .descending)
    }
}

@MainActor
public final class MediaLibraryFeature {
    #if DEBUG
    public enum UITestDataset: String, Sendable { case standard, singleItem, sparseMixed, largeMixed, hierarchical }
    #endif

    public enum SourceMode: Sendable {
        case production
        #if DEBUG
        case uiTestFixture(sourceID: UUID, dataset: UITestDataset = .standard)
        #endif
    }

    public let browser: FileBrowsingViewModel
    public let library: MediaLibraryViewModel
    public let uiState: MediaLibraryUIState

    public init(
        sourceMode: SourceMode = .production,
        defaultsSuiteName: String? = nil,
        viewingStateProvider: @escaping MediaViewingStateProvider = { _ in nil },
        durationProbe: MediaDurationProbe? = nil,
        onPlay: @escaping @MainActor (MediaPlaybackItem) -> Void
    ) {
        let defaults = defaultsSuiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
        let sourceID: UUID
        let localSource: any LocalFileSource
        let initialLibrary: FileBrowsingDomain.MediaLibrary?
        #if DEBUG
        switch sourceMode {
        case .production:
            sourceID = UUID()
            localSource = LocalDataSourceAdapter()
            initialLibrary = nil
        case .uiTestFixture(let fixtureSourceID, let dataset):
            sourceID = fixtureSourceID
            localSource = FakeFileDataSource(catalog: .demo)
            initialLibrary = Self.makeUITestLibrary(sourceID: fixtureSourceID, dataset: dataset)
        }
        #else
        sourceID = UUID()
        localSource = LocalDataSourceAdapter()
        initialLibrary = nil
        #endif
        let resolver = MediaReferenceResolver()
        let uiState = MediaLibraryUIState(store: UserDefaultsMediaLibraryPreferencesStore(defaults: defaults))
        let browser = FileBrowsingViewModel(
            localDataSource: localSource, uiState: uiState, viewingStateProvider: viewingStateProvider,
            durationProbe: durationProbe, localDataSourceID: sourceID, onPlayFile: onPlay
        )
        let library = MediaLibraryViewModel(
            store: UserDefaultsMediaLibraryStore(defaults: defaults), resolver: resolver, viewingStateProvider: viewingStateProvider,
            durationProbe: durationProbe, initialLibrary: initialLibrary, onPlay: onPlay
        )
        resolver.resolveSourceItem = { [weak browser] sourceID, path, reference in
            guard let browser else { throw MediaReferenceResolver.ResolutionError.unavailableSource }
            return try await browser.resolveSourceItem(dataSourceID: sourceID, path: path, reference: reference)
        }
        resolver.resolveSourceBluRayDisc = { [weak browser] sourceID, path, reference in
            guard let browser else { throw MediaReferenceResolver.ResolutionError.unavailableSource }
            return try await browser.resolveSourceBluRayDisc(dataSourceID: sourceID, path: path, reference: reference)
        }
        resolver.makeExternalSubtitleDiscovery = { [weak browser] sourceID, path, reference in
            guard let browser else { throw MediaReferenceResolver.ResolutionError.unavailableSource }
            return try browser.externalSubtitleDiscovery(dataSourceID: sourceID, path: path, reference: reference)
        }
        self.browser = browser
        self.library = library
        self.uiState = uiState
    }

    #if DEBUG
    private static func makeUITestLibrary(sourceID: UUID, dataset: UITestDataset) -> FileBrowsingDomain.MediaLibrary {
        var library = FileBrowsingDomain.MediaLibrary()
        func addRef(_ name: String, to folderID: UUID? = nil) {
            try? library.add(.init(name: name, locator: .sourceItem(dataSourceID: sourceID, path: "fake:///\(name)")), to: folderID)
        }
        switch dataset {
        case .standard:
            ["Interstellar.mkv", "The Matrix.mkv", "Arrival.mkv"].forEach { addRef($0) }
        case .singleItem:
            addRef("Only Film.mkv")
        case .sparseMixed:
            _ = try? library.createFolder(named: "Series")
            addRef("Short Film.mp4")
            addRef("Documentary.mov")
        case .largeMixed:
            ["Archive", "Series", "A Very Long Library Folder Name That Must Not Change Card Geometry"].forEach { _ = try? library.createFolder(named: $0) }
            for i in 1...18 {
                let prefix = i == 9 ? "A Very Long Media Title That Must Truncate Without Resizing" : "Collection Item"
                addRef(String(format: "%@ %02d.mkv", prefix, i))
            }
        case .hierarchical:
            let series = try? library.createFolder(named: "Series")
            _ = try? library.createFolder(named: "Archive")
            addRef("The Matrix.mkv")
            addRef("Arrival.mkv")
            if let series {
                let season = try? library.createFolder(named: "Season 1", in: series.id)
                addRef("Series Trailer.mp4", to: series.id)
                if let season {
                    addRef("Episode 01.mkv", to: season.id)
                    addRef("Hidden Matrix Cut.mkv", to: season.id)
                }
            }
        }
        return library
    }
    #endif
}
