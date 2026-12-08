import DesignSystem
import MediaSource
import SwiftUI

public struct FilesScreen: View {
    static let removeFolderConfirmation = "Remove this library folder and its subfolders? Their media references will move to the parent location. Original media will not be changed."

    @Environment(FileBrowsingViewModel.self) private var viewModel
    @Environment(MediaLibraryViewModel.self) private var mediaLibrary
    @Environment(MediaLibraryUIState.self) private var uiState
    @Bindable private var state: FilesScreenViewState
    @State private var searchIsEditing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let inputs: FilesScreenInputs
    private let mediaLibrarySourceID = "media-library"

    public init(state: FilesScreenViewState, inputs: FilesScreenInputs) {
        self.state = state
        self.inputs = inputs
    }

    private var isBrowsingSource: Bool { uiState.sourceSelection.isDataSource }

    private var levelIsReady: Bool {
        isBrowsingSource ? viewModel.currentLevelHasSettled : true
    }

    private var totalItemCount: Int {
        if isBrowsingSource {
            if viewModel.isBrowsingBluRayDisc {
                return viewModel.displayedBluRayTitles.count + viewModel.displayedBluRayGroups.count + (viewModel.canBrowseFilesInCurrentBluRayDisc ? 1 : 0)
            }
            return viewModel.displayedFolders.count + viewModel.displayedFiles.count
        }
        if mediaLibrary.currentBluRayDiscName != nil { return displayedLibraryBluRayTitles.count + displayedLibraryBluRayGroups.count }
        return displayedLibraryFolders.count + displayedLibraryReferences.count
    }

    private var isEmpty: Bool {
        if isBrowsingSource {
            if viewModel.isBrowsingBluRayDisc {
                return viewModel.currentBluRayTitles.isEmpty && viewModel.currentBluRayGroups.isEmpty && !viewModel.canBrowseFilesInCurrentBluRayDisc
            }
            return viewModel.files.isEmpty && viewModel.folders.isEmpty
        }
        if mediaLibrary.currentBluRayDiscName != nil { return mediaLibrary.currentBluRayTitles.isEmpty && mediaLibrary.currentBluRayGroups.isEmpty }
        return mediaLibrary.folders.isEmpty && mediaLibrary.references.isEmpty
    }

    private var displayedLibraryFolders: [FileBrowsingDomain.LibraryFolder] {
        let byName = mediaLibrary.folders
            .filter { MediaLibrarySearch.matches($0, query: viewModel.searchText) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let criteria = uiState.sortCriteria
        if criteria.key == .modifiedDate {
            return FileBrowsingDomain.SortCriteria.dated(byName, order: criteria.order) { $0.createdAt }
        }
        return criteria.order == .ascending ? byName : Array(byName.reversed())
    }

    private var displayedLibraryBluRayTitles: [BluRayTitleItem] { mediaLibrary.bluRaySearchResults(query: viewModel.searchText) }

    private var displayedLibraryBluRayGroups: [BluRayContentGroup] {
        mediaLibrary.currentBluRayGroups.filter {
            viewModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || $0.kind.displayName.localizedCaseInsensitiveContains(viewModel.searchText)
        }
    }

    private var sortKeyAvailability: FileBrowsingDomain.SortKeyAvailability {
        if isBrowsingSource {
            if viewModel.isBrowsingBluRayDisc { return .init(datedItemCount: 0, sizedItemCount: 0) }
            return .init(
                datedItemCount: viewModel.displayedFiles.count + viewModel.displayedFolders.filter { $0.modifiedAt != nil }.count,
                sizedItemCount: viewModel.displayedFiles.count
            )
        }
        return .init(
            datedItemCount: displayedLibraryReferences.count + displayedLibraryFolders.filter { $0.createdAt != nil }.count,
            sizedItemCount: displayedLibraryReferences.count
        )
    }

    private var unavailableSortKeys: Set<SortMenuKey> {
        let availability = sortKeyAvailability
        var keys: Set<SortMenuKey> = []
        if !availability.canOrder(by: .modifiedDate) { keys.insert(.modifiedDate) }
        if !availability.canOrder(by: .size) { keys.insert(.size) }
        return keys
    }

    private var displayedLibraryReferences: [FileBrowsingDomain.MediaReference] {
        mediaLibrary.references.filter { MediaLibrarySearch.matches($0, query: viewModel.searchText) }.sorted { lhs, rhs in
            let comparison: ComparisonResult
            switch uiState.sortCriteria.key {
            case .name: comparison = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            case .modifiedDate:
                comparison = lhs.modifiedAt == rhs.modifiedAt ? lhs.name.localizedCaseInsensitiveCompare(rhs.name) : (lhs.modifiedAt < rhs.modifiedAt ? .orderedAscending : .orderedDescending)
            case .size:
                comparison = lhs.sizeInBytes == rhs.sizeInBytes ? lhs.name.localizedCaseInsensitiveCompare(rhs.name) : (lhs.sizeInBytes < rhs.sizeInBytes ? .orderedAscending : .orderedDescending)
            }
            return uiState.sortCriteria.order == .ascending ? comparison == .orderedAscending : comparison == .orderedDescending
        }
    }

    public var body: some View {
        SidebarSplitLayout(sidebarIsVisible: uiState.sidebarIsVisible) {
            sidebar
        } content: {
            contentArea
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("FileBrowsing-FilesScreen")
        .searchInputScope(isEditing: $searchIsEditing)
        .onAppear { syncSourceItems() }
        .onChange(of: viewModel.savedDataSources) { _, _ in syncSourceItems() }
        .onChange(of: viewModel.activeDataSource) { _, _ in
            searchIsEditing = false
            endMediaReferenceSelection()
            syncSourceItems()
        }
        .onChange(of: mediaLibrary.currentFolderID) { _, _ in
            searchIsEditing = false
            endMediaReferenceSelection()
        }
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: .debugMenuSelection)) { notification in
            if let request = notification.object as? DebugMenuSelectionRequest { handleDebugMenuSelection(request) }
        }
        #endif
        .sheet(
            item: $state.presentedSourceConnection,
            onDismiss: {
                inputs.onModalEvent(.sourceConnectionDismissed)
                state.sourceConnectionDraft.clearAfterDismissal()
            },
            content: sourceConnectionSheet
        )
        .alert("New Library Folder", isPresented: $state.isCreatingFolder) {
            TextField("Folder name", text: Binding(get: { state.newFolderName }, set: { recordReachability(.newFolderNameChanged); state.newFolderName = $0 }))
                .accessibilityIdentifier("MediaLibrary-NewFolder-name")
            Button("Cancel") { recordReachability(.newFolderCancel); state.newFolderName = "" }
                .accessibilityIdentifier("MediaLibrary-NewFolder-cancel")
            Button("Create") { recordReachability(.newFolderCreate); mediaLibrary.createFolder(named: state.newFolderName); state.newFolderName = "" }
                .accessibilityIdentifier("MediaLibrary-NewFolder-create")
        }
        .alert("Rename Library Folder", isPresented: Binding(get: { state.folderToRename != nil }, set: { if !$0 { state.folderToRename = nil } })) {
            TextField("Folder name", text: Binding(get: { state.renamedFolderName }, set: { recordReachability(.renameFolderNameChanged); state.renamedFolderName = $0 }))
                .accessibilityIdentifier("MediaLibrary-RenameFolder-name")
            Button("Cancel") { recordReachability(.renameFolderCancel); state.folderToRename = nil }
                .accessibilityIdentifier("MediaLibrary-RenameFolder-cancel")
            Button("Rename") {
                recordReachability(.renameFolderConfirm)
                if let folder = state.folderToRename { mediaLibrary.rename(folder, to: state.renamedFolderName) }
                state.folderToRename = nil
            }
            .accessibilityIdentifier("MediaLibrary-RenameFolder-confirm")
        }
        .confirmationDialog(Self.removeFolderConfirmation, isPresented: Binding(get: { state.folderToRemove != nil }, set: { if !$0 { state.folderToRemove = nil } }), titleVisibility: .visible) {
            Button("Remove from Library", role: .destructive) {
                if let folder = state.folderToRemove { mediaLibrary.remove(folder) }
                state.folderToRemove = nil
            }
            Button("Cancel", role: .cancel) { state.folderToRemove = nil }
        }
        .confirmationDialog(
            "Remove \(state.selectedMediaReferenceIDs.count) selected items from the Media Library? Original media will not be changed.",
            isPresented: $state.isBatchRemoveConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("Delete Selected", role: .destructive) {
                recordReachability(.multiSelection(.confirmDelete))
                mediaLibrary.removeReferences(withIDs: state.selectedMediaReferenceIDs)
                endMediaReferenceSelection()
            }
            .accessibilityIdentifier("MediaLibrary-MultiSelect-confirmDelete")
            Button("Cancel", role: .cancel) {}
        }
        .enchronErrorDialog(
            "File Browser Error",
            message: viewModel.lastErrorMessage ?? "Couldn't load this location. Check the source connection and try again.",
            primaryTitle: "Retry",
            secondaryTitle: "OK",
            isPresented: Binding(get: { viewModel.lastErrorMessage != nil }, set: { if !$0 { viewModel.lastErrorMessage = nil } }),
            identifierPrefix: "FileBrowsing-error",
            onPrimary: { recordReachability(.fileBrowserError(.primary)); Task { await viewModel.loadFiles() } },
            onSecondary: { recordReachability(.fileBrowserError(.secondary)); viewModel.dismissCurrentError() }
        )
        .alert("Media Library Error", isPresented: Binding(get: { mediaLibrary.lastErrorMessage != nil }, set: { if !$0 { mediaLibrary.lastErrorMessage = nil } })) {
            Button("OK") { recordReachability(.mediaLibraryErrorDismiss); mediaLibrary.lastErrorMessage = nil }
                .accessibilityIdentifier("MediaLibrary-error-dismiss")
        } message: {
            Text(mediaLibrary.lastErrorMessage ?? "The original media source is unavailable.")
        }
    }

    private func sourceConnectionSheet(for kind: SourceConnectionKind) -> some View {
        ConnectionFormPanel(
            kind: kind,
            name: $state.sourceConnectionDraft.name,
            address: $state.sourceConnectionDraft.address,
            username: $state.sourceConnectionDraft.username,
            password: $state.sourceConnectionDraft.password,
            connectsAsGuest: $state.sourceConnectionDraft.connectsAsGuest,
            accessibilityIdentifierPrefix: kind == .smb ? "FileBrowsing-SourceConnection-smb" : "FileBrowsing-SourceConnection-webDAV",
            guestAccessibilityIdentifier: "FileBrowsing-SourceConnection-smb-guest",
            onConnect: connect,
            onCancel: { recordReachability(.sourceConnection(kind, .cancel)); state.presentedSourceConnection = nil },
            onConnected: {
                state.sourceConnectionDraft.clearAfterSuccessfulConnection()
                state.sourceConnectionDraftKind = nil
                state.presentedSourceConnection = nil
            }
        )
        .onAppear { inputs.onModalEvent(.sourceConnectionPresented(dismiss: { state.presentedSourceConnection = nil })) }
        .onChange(of: state.sourceConnectionDraft.name) { _, _ in recordReachability(.sourceConnection(kind, .name)) }
        .onChange(of: state.sourceConnectionDraft.address) { _, _ in recordReachability(.sourceConnection(kind, .address)) }
        .onChange(of: state.sourceConnectionDraft.username) { _, _ in recordReachability(.sourceConnection(kind, .username)) }
        .onChange(of: state.sourceConnectionDraft.password) { _, _ in recordReachability(.sourceConnection(kind, .password)) }
        .onChange(of: state.sourceConnectionDraft.connectsAsGuest) { _, _ in recordReachability(.sourceConnection(kind, .guest)) }
    }

    private var sidebar: some View {
        SourceSidebar(
            items: $state.sourceItems,
            title: String(localized: "Media Library"),
            containerIdentifier: "FileBrowsing-MainWindow-sidebar",
            identifierPrefix: "FileBrowsing-SourcesSidebar",
            onSelectSource: { recordReachability(.sidebarSelect($0)); select(sourceID: $0) },
            onAddSource: { recordReachability(.sidebarAddSource($0)); presentConnection(for: $0) },
            onRefresh: { recordReachability(.sidebarRefresh); Task { await viewModel.loadFiles() } },
            onDeleteSources: deleteSources,
            onReachabilityAction: { recordReachability(.sourceSidebar($0)) }
        )
    }

    private func syncSourceItems() {
        var items = [SidebarSourceItem(
            id: mediaLibrarySourceID, icon: "rectangle.stack.fill", title: String(localized: "Local Files"),
            isSelected: uiState.sourceSelection == .mediaLibrary, isActiveSource: false, isDeletable: false
        )]
        items += viewModel.savedDataSources.map { ds in
            SidebarSourceItem(
                id: ds.id.uuidString, icon: ds.sourceType.sidebarIcon, title: ds.name,
                isSelected: uiState.sourceSelection == .dataSource(ds.id), isActiveSource: viewModel.activeDataSource?.id == ds.id
            )
        }
        state.sourceItems = items
    }

    private func select(sourceID: SidebarSourceItem.ID) {
        endMediaReferenceSelection()
        if sourceID == mediaLibrarySourceID {
            uiState.sourceSelection = .mediaLibrary
            mediaLibrary.navigateToRoot()
            syncSourceItems()
            return
        }
        guard let ds = viewModel.savedDataSources.first(where: { $0.id.uuidString == sourceID }) else { return }
        uiState.sourceSelection = .dataSource(ds.id)
        syncSourceItems()
        Task {
            let result = await viewModel.connectToDataSource(ds)
            if case .failed(let failure) = result, viewModel.activeDataSource?.id == ds.id {
                viewModel.lastErrorMessage = failure.sourceConnectionMessage
            }
        }
    }

    private func presentConnection(for sourceType: FileBrowsingDomain.SourceType) {
        switch sourceType.presentation {
        case .serverConnection:
            if state.sourceConnectionDraftKind != sourceType {
                state.sourceConnectionDraft = SourceConnectionDraft()
                state.sourceConnectionDraftKind = sourceType
            }
            state.presentedSourceConnection = sourceType
        case .fileImporter:
            requestFileImport(.mediaFiles)
        }
    }

    private func requestFileImport(_ kind: FilesScreenFileImportKind) {
        inputs.requestProductEntry(.fileImporter(kind)) { result in
            switch result {
            case .success(let urls):
                switch kind.action(for: urls) {
                case .addFiles(let files):
                    #if DEBUG
                    let beforeIDs = Set(mediaLibrary.references.map(\.id))
                    #endif
                    mediaLibrary.addFiles(files)
                    #if DEBUG
                    SystemImportDeliveryDiagnostics.recordPersistentLibraryDelivery(
                        deliveredURLs: files,
                        newReferences: mediaLibrary.references.filter { !beforeIDs.contains($0.id) },
                        errorDescription: mediaLibrary.lastErrorMessage
                    )
                    #endif
                case .addFolder(let folder):
                    Task { await mediaLibrary.addFolder(folder) }
                }
            case .failure(let error):
                mediaLibrary.lastErrorMessage = error.localizedDescription
            }
        }
    }

    private func connect(_ request: SourceConnectionRequest) async -> RemoteConnectionResult {
        recordReachability(.sourceConnection(request.kind, .connect))
        do {
            let connection = try FileBrowsingDomain.ConnectionInfo.remote(sourceType: request.kind, address: request.address, username: request.connectsAsGuest ? nil : request.username)
            let name = !request.name.isEmpty ? request.name : (connection.host.map { "\(request.kind.title) · \($0)" } ?? request.kind.title)
            let source = FileBrowsingDomain.DataSource(name: name, sourceType: request.kind, connectionInfo: connection)
            let credential = StorageCredential(username: request.connectsAsGuest ? "guest" : request.username, password: request.connectsAsGuest ? "" : request.password)
            let result = await viewModel.connectToDataSource(source, credential: credential)
            guard result == .connected else { return result }
            guard viewModel.activeDataSource?.id == source.id else { return .connected }
            do {
                try viewModel.saveCredential(for: source, username: credential.username, password: credential.password)
            } catch {
                await viewModel.useDefaultFolder()
                throw error
            }
            viewModel.addDataSource(source)
            uiState.sourceSelection = .dataSource(source.id)
            syncSourceItems()
            return .connected
        } catch is FileBrowsingDomain.ConnectionInfoError {
            return .failed(.invalidAddress)
        } catch let failure as RemoteConnectionFailure {
            return .failed(failure)
        } catch {
            return .failed(.serverUnreachable)
        }
    }

    private func deleteSources(_ ids: Set<SidebarSourceItem.ID>) {
        if let selectedID = uiState.sourceSelection.dataSourceID, ids.contains(selectedID.uuidString) {
            uiState.sourceSelection = .mediaLibrary
            mediaLibrary.navigateToRoot()
        }
        for id in ids { if let uuid = UUID(uuidString: id) { viewModel.removeDataSource(id: uuid) } }
        syncSourceItems()
    }

    private var contentArea: some View {
        VStack(spacing: 0) {
            topBar
            if !isEmpty {
                HStack {
                    Spacer()
                    Text("\(totalItemCount) items")
                        .font(DesignTokens.Typography.metadata)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("FileBrowsing-FilesScreen-itemCount")
                }
                .padding(.bottom, DesignTokens.Spacing.lg)
            }
            currentFolderContent
                .animation(DesignTokens.AnimationToken.informationReveal, value: levelIsReady)
                .levelReadiness(levelIsReady)
                .levelContent(id: folderIdentity)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, DesignTokens.Spacing.xxl)
        .padding(.vertical, DesignTokens.Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }

    private var folderIdentity: String {
        isBrowsingSource
            ? viewModel.currentLevelPresentationID
            : mediaLibrary.currentBluRayDiscName.map { "media-library-bluray:\($0)" } ?? mediaLibrary.currentFolderID?.uuidString ?? "media-library-root"
    }

    @ViewBuilder
    private var currentFolderContent: some View {
        if !levelIsReady {
            loadingState
        } else if isEmpty {
            emptyState
        } else if totalItemCount == 0, !viewModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ContentUnavailableView.search(text: viewModel.searchText).accessibilityIdentifier("FileBrowsing-FilesScreen-noSearchResults")
        } else if uiState.viewMode == .grid {
            grid
        } else {
            list
        }
    }

    private var loadingState: some View {
        VStack { Spacer(minLength: 0); LoadingSpinner(); Spacer(minLength: 0) }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("FileBrowsing-FilesScreen-loadingState")
            .accessibilityLabel("Loading")
    }

    private var emptyState: some View {
        VStack(spacing: DesignTokens.Spacing.lg) {
            Spacer(minLength: 0)
            Image(systemName: "folder").font(DesignTokens.SymbolSize.giant).foregroundStyle(DesignTokens.Surface.supportingText)
            Text("No media here yet").font(DesignTokens.Typography.metadata).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("FileBrowsing-FilesScreen-emptyState")
        .accessibilityLabel("No media")
    }

    private var topBar: some View {
        HStack(alignment: .center) {
            SidebarToggleButton(
                isVisible: Binding(get: { uiState.sidebarIsVisible }, set: { recordReachability(.sidebarToggle); uiState.sidebarIsVisible = $0 }),
                accessibilityIdentifier: "FileBrowsing-FilesScreen-sidebarToggle"
            )
            NavBackForwardCapsuleControl(
                canGoBack: isBrowsingSource ? viewModel.canNavigateUp : mediaLibrary.canNavigateBack,
                canGoForward: isBrowsingSource ? viewModel.canNavigateForward : mediaLibrary.canNavigateForward,
                onBack: {
                    recordReachability(.navigate(.back))
                    if isBrowsingSource { Task { await viewModel.navigateUp() } } else { mediaLibrary.navigateBack() }
                },
                onForward: {
                    recordReachability(.navigate(.forward))
                    if isBrowsingSource { Task { await viewModel.navigateForward() } } else { mediaLibrary.navigateForward() }
                },
                accessibilityIdentifier: "FileBrowsing-FilesScreen-navBackForward"
            )
            breadcrumb
            Spacer(minLength: DesignTokens.Spacing.xl)
            if state.mediaReferenceSelectionIsActive {
                mediaReferenceSelectionControls
            } else {
                HStack(spacing: DesignTokens.Interactive.buttonSpacing) {
                    ViewModeCapsuleControl(
                        selection: Binding(get: { uiState.viewMode == .grid ? 0 : 1 }, set: { recordReachability(.viewMode); uiState.viewMode = $0 == 0 ? .grid : .list }),
                        accessibilityIdentifier: "FileBrowsing-FilesScreen-viewMode"
                    )
                    SortMenuButton(
                        sortKey: sortKeyBinding,
                        sortOrder: sortOrderBinding,
                        unavailableKeys: unavailableSortKeys,
                        accessibilityIdentifier: "FileBrowsing-FilesScreen-sort"
                    )
                    manageMenu
                    GlassSearchField(
                        text: Binding(get: { viewModel.searchText }, set: { recordReachability(.search); viewModel.searchText = $0 }),
                        isEditing: $searchIsEditing,
                        placeholder: String(localized: "Search media..."),
                        accessibilityIdentifier: "FileBrowsing-FilesScreen-search",
                        buttonAccessibilityIdentifier: "FileBrowsing-FilesScreen-search-button"
                    )
                }
            }
        }
        .padding(.bottom, DesignTokens.Spacing.lg)
        .animation(reduceMotion ? nil : DesignTokens.AnimationToken.panelSpring, value: searchIsEditing || !viewModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var breadcrumb: some View {
        if !isBrowsingSource {
            let folders = mediaLibrary.breadcrumbFolders
            return PathBreadcrumbMenu(
                path: [String(localized: "Local Files")] + folders.map(\.name) + [mediaLibrary.currentBluRayDiscName, mediaLibrary.currentBluRayGroup?.displayName].compactMap { $0 },
                onSelectLevel: { position in
                    recordReachability(.breadcrumb(.mediaLibrary))
                    if position == 0 {
                        mediaLibrary.navigateToRoot()
                    } else if folders.indices.contains(position - 1) {
                        mediaLibrary.navigate(to: folders[position - 1].id)
                    } else if mediaLibrary.currentBluRayDiscName != nil, position == folders.count + 1, mediaLibrary.currentBluRayGroup != nil {
                        mediaLibrary.navigateBack()
                    }
                },
                accessibilityIdentifier: "MediaLibrary-Breadcrumb-current"
            )
        }
        let segments = viewModel.breadcrumbSegments
        return PathBreadcrumbMenu(
            path: segments.map(\.name),
            onSelectLevel: { position in
                guard segments.indices.contains(position) else { return }
                recordReachability(.breadcrumb(.files))
                Task { await viewModel.navigateToBreadcrumb(index: segments[position].index) }
            },
            accessibilityIdentifier: "FileBrowsing-Breadcrumb-current"
        )
    }

    private var manageMenu: some View {
        Menu {
            Group {
                Button { performManageAction(.addFiles) } label: { Label("Add Files", systemImage: "doc.badge.plus") }
                    .accessibilityIdentifier("MediaLibrary-Manage-addFiles")
                Button { performManageAction(.addFolder) } label: { Label("Add Folder", systemImage: "folder.badge.plus") }
                    .accessibilityIdentifier("MediaLibrary-Manage-addFolder")
                Divider()
                Button { performManageAction(.newFolder) } label: { Label("New Library Folder", systemImage: "folder.badge.plus") }
                    .accessibilityIdentifier("MediaLibrary-Manage-newFolder")
                if !isBrowsingSource {
                    Divider()
                    Button { performManageAction(.selectMultiple) } label: { Label("Select Multiple", systemImage: "checkmark.circle") }
                        .disabled(displayedLibraryReferences.isEmpty)
                        .accessibilityIdentifier("MediaLibrary-Manage-selectMultiple")
                }
            }
            .onAppear { recordReachability(.manageOpened) }
        } label: {
            CircleIconLabel(systemName: "ellipsis", accessibilityLabel: String(localized: "Manage media library"), iconColor: .secondary)
        }
        .buttonStyle(.plain)
        .disabled(isBrowsingSource)
        .accessibilityLabel("Manage media library")
        .accessibilityIdentifier("FileBrowsing-Manage-button")
    }

    private var mediaReferenceSelectionControls: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Text("\(state.selectedMediaReferenceIDs.count) selected")
                .font(DesignTokens.Typography.metadata).foregroundStyle(.secondary)
                .accessibilityIdentifier("MediaLibrary-MultiSelect-count")
            Menu {
                Button("Local Files") { selectMoveDestination(nil) }
                ForEach(mediaLibrary.allFolders) { folder in Button(folder.name) { selectMoveDestination(folder.id) } }
            } label: { Label("Move To", systemImage: "folder") }
                .disabled(state.selectedMediaReferenceIDs.isEmpty)
                .accessibilityIdentifier("MediaLibrary-MultiSelect-move")
            Button(role: .destructive) {
                recordReachability(.multiSelection(.delete))
                state.isBatchRemoveConfirmationPresented = true
            } label: { Label("Delete", systemImage: "trash") }
                .disabled(state.selectedMediaReferenceIDs.isEmpty)
                .accessibilityIdentifier("MediaLibrary-MultiSelect-delete")
            Button("Done") { recordReachability(.multiSelection(.done)); endMediaReferenceSelection() }
                .accessibilityIdentifier("MediaLibrary-MultiSelect-done")
        }
    }

    private var grid: some View {
        ScrollView {
            CardGrid {
                if isBrowsingSource {
                    if viewModel.isBrowsingBluRayDisc {
                        bluRayGridCards(
                            titles: viewModel.displayedBluRayTitles,
                            groups: viewModel.displayedBluRayGroups,
                            prefix: "FileBrowsing",
                            onSelectTitle: { viewModel.selectBluRayTitle($0) },
                            onOpenGroup: { viewModel.openBluRayGroup($0) }
                        )
                        if viewModel.canBrowseFilesInCurrentBluRayDisc {
                            GridCard.folder(
                                title: String(localized: "Browse Files"), count: nil,
                                accessibilityIdentifier: "FileBrowsing-grid-bluray-browseFiles",
                                action: { recordReachability(.bluRayBrowseFiles); Task { await viewModel.browseFilesInCurrentBluRayDisc() } }
                            )
                            .contextMenu {
                                if let ds = viewModel.activeDataSource, let folder = viewModel.currentBluRayFolder {
                                    Button("Add to Media Library", systemImage: "plus.rectangle.on.folder") { mediaLibrary.addSourceBluRayFolder(folder, dataSource: ds) }
                                }
                            }
                        }
                    } else {
                        ForEach(viewModel.displayedFolders) { folder in
                            GridCard.folder(title: folder.name, count: nil, accessibilityIdentifier: "FileBrowsing-grid-folder-\(folder.name)") {
                                recordReachability(.remoteFolder)
                                Task { await viewModel.navigateToFolder(folder) }
                            }
                        }
                        ForEach(viewModel.displayedBluRayImages) { file in
                            GridCard.folder(title: displayTitle(file.name), count: nil, accessibilityIdentifier: "FileBrowsing-grid-bluray-disc-\(file.name)") {
                                recordReachability(.bluRayDisc(file.name))
                                recordReachability(.remoteFolder)
                                viewModel.selectFile(file)
                            }
                            .contextMenu { addSourceFileMenu(file) }
                        }
                        ForEach(viewModel.displayedOrdinaryFiles) { file in
                            GridCard.video(
                                title: displayTitle(file.name),
                                artworkURL: viewModel.artworkURL(for: file),
                                fileSize: ByteCountFormatter.string(fromByteCount: file.sizeInBytes, countStyle: .file),
                                duration: durationText(viewModel.fileViewingStates[file.id]?.durationSeconds),
                                watchedProgress: viewModel.fileViewingStates[file.id]?.progress,
                                accessibilityIdentifier: "FileBrowsing-grid-video-\(file.name)",
                                action: { recordReachability(.remoteVideo); viewModel.selectFile(file) }
                            )
                            .contextMenu { addSourceFileMenu(file) }
                        }
                    }
                } else if mediaLibrary.currentBluRayDiscName != nil {
                    bluRayGridCards(
                        titles: displayedLibraryBluRayTitles,
                        groups: displayedLibraryBluRayGroups,
                        prefix: "MediaLibrary",
                        onSelectTitle: { mediaLibrary.selectBluRayTitle($0) },
                        onOpenGroup: { mediaLibrary.openBluRayGroup($0) }
                    )
                } else {
                    ForEach(displayedLibraryFolders) { folder in
                        GridCard.folder(
                            title: folder.name,
                            count: mediaLibrary.library.folders(in: folder.id).count + mediaLibrary.library.references(in: folder.id).count,
                            accessibilityIdentifier: "MediaLibrary-grid-folder-\(folder.name)",
                            action: { recordReachability(.libraryFolder); mediaLibrary.open(folder) }
                        )
                        .contextMenu {
                            Button("Rename", systemImage: "pencil") { state.renamedFolderName = folder.name; state.folderToRename = folder }
                            Button("Remove from Library", systemImage: "trash", role: .destructive) { state.folderToRemove = folder }
                        }
                    }
                    ForEach(displayedLibraryReferences) { reference in
                        if reference.content == .bluRayDisc {
                            GridCard.folder(title: displayTitle(reference.name), count: nil, accessibilityIdentifier: "MediaLibrary-grid-bluray-disc-\(reference.name)") {
                                recordReachability(.bluRayDisc(reference.name))
                                activateMediaReference(reference)
                            }
                            .contextMenu { libraryReferenceActions(reference) }
                        } else {
                            GridCard.video(
                                title: displayTitle(reference.name),
                                artworkURL: mediaLibrary.artworkURL(for: reference),
                                fileSize: fileSizeText(reference),
                                duration: durationText(mediaLibrary.referenceViewingStates[reference.id]?.durationSeconds),
                                watchedProgress: mediaLibrary.referenceViewingStates[reference.id]?.progress,
                                accessibilityIdentifier: "MediaLibrary-grid-video-\(reference.name)",
                                selectionEnabled: state.mediaReferenceSelectionIsActive,
                                isSelected: state.selectedMediaReferenceIDs.contains(reference.id),
                                action: { activateMediaReference(reference) }
                            )
                            .contextMenu { libraryReferenceActions(reference) }
                        }
                    }
                }
            }
        }
        .scrollIndicators(.hidden)
        .observeScrollOffset(layout: .grid, onEvent: inputs.onReachabilityEvent)
    }

    @ViewBuilder
    private func bluRayGridCards(
        titles: [BluRayTitleItem],
        groups: [BluRayContentGroup],
        prefix: String,
        onSelectTitle: @escaping (BluRayTitleItem) -> Void,
        onOpenGroup: @escaping (BluRayContentGroupKind) -> Void
    ) -> some View {
        ForEach(titles) { title in
            GridCard.video(
                title: title.displayName, artworkURL: nil, fileSize: title.isMain ? String(localized: "Main") : "",
                duration: durationText(title.durationSeconds), watchedProgress: nil,
                accessibilityIdentifier: "\(prefix)-grid-bluray-content-\(title.playlistID.rawValue)",
                action: { recordReachability(.bluRayTitle(String(title.playlistID.rawValue))); onSelectTitle(title) }
            )
            .accessibilityLabel(BluRayTitleAccessibility.label(for: title, durationText: durationText(title.durationSeconds)))
        }
        ForEach(groups) { group in
            GridCard.folder(
                title: group.kind.displayName, count: group.titles.count,
                accessibilityIdentifier: "\(prefix)-grid-bluray-group-\(group.kind.rawValue)",
                action: { recordReachability(.bluRayGroup(group.kind.rawValue)); onOpenGroup(group.kind) }
            )
        }
    }

    @ViewBuilder
    private func addSourceFileMenu(_ file: FileBrowsingDomain.MediaFile) -> some View {
        if let source = viewModel.activeDataSource {
            Button("Add to Media Library", systemImage: "plus.rectangle.on.folder") { mediaLibrary.addSourceFile(file, dataSource: source, path: file.url.path) }
        }
    }

    private var list: some View {
        ScrollView {
            FileListGroup(accessibilityIdentifier: "FileBrowsing-FilesScreen-list", items: isBrowsingSource ? sourceListItems : libraryListItems)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .scrollIndicators(.hidden)
        .observeScrollOffset(layout: .list, onEvent: inputs.onReachabilityEvent)
        .transition(.opacity)
    }

    private func bluRayListItems(
        titles: [BluRayTitleItem],
        groups: [BluRayContentGroup],
        idPrefix: String,
        onSelectTitle: @escaping (BluRayTitleItem) -> Void,
        onOpenGroup: @escaping (BluRayContentGroupKind) -> Void
    ) -> [FileListGroup.Item] {
        titles.map { title in
            .video(
                id: "\(idPrefix)bluray-content-\(title.playlistID.rawValue)", title: title.displayName,
                fileSize: title.isMain ? String(localized: "Main") : "", duration: durationText(title.durationSeconds),
                accessibilityLabel: BluRayTitleAccessibility.label(for: title, durationText: durationText(title.durationSeconds)),
                action: { onSelectTitle(title) }
            )
        } + groups.map { group in
            .folder(id: "\(idPrefix)bluray-group-\(group.kind.rawValue)", title: group.kind.displayName, itemCount: group.titles.count) { onOpenGroup(group.kind) }
        }
    }

    private var sourceListItems: [FileListGroup.Item] {
        if viewModel.isBrowsingBluRayDisc {
            let browseFiles: [FileListGroup.Item] = viewModel.canBrowseFilesInCurrentBluRayDisc ? [
                .folder(
                    id: "bluray-browse-files", title: String(localized: "Browse Files"), itemCount: nil,
                    contextActions: sourceBluRayFolderContextActions, action: { Task { await viewModel.browseFilesInCurrentBluRayDisc() } }
                )
            ] : []
            return bluRayListItems(
                titles: viewModel.displayedBluRayTitles, groups: viewModel.displayedBluRayGroups, idPrefix: "",
                onSelectTitle: { viewModel.selectBluRayTitle($0) }, onOpenGroup: { viewModel.openBluRayGroup($0) }
            ) + browseFiles
        }
        return viewModel.displayedFolders.map { folder in
            .folder(id: "folder-\(folder.id)", title: folder.name, itemCount: nil) { Task { await viewModel.navigateToFolder(folder) } }
        } + viewModel.displayedBluRayImages.map { file in
            .folder(id: "bluray-disc-\(file.id)", title: displayTitle(file.name), itemCount: nil, contextActions: sourceFileContextActions(file)) { viewModel.selectFile(file) }
        } + viewModel.displayedOrdinaryFiles.map { file in
            .video(
                id: "video-\(file.id)", title: displayTitle(file.name),
                fileSize: ByteCountFormatter.string(fromByteCount: file.sizeInBytes, countStyle: .file),
                duration: durationText(viewModel.fileViewingStates[file.id]?.durationSeconds),
                contextActions: sourceFileContextActions(file), action: { viewModel.selectFile(file) }
            )
        }
    }

    private var libraryListItems: [FileListGroup.Item] {
        if mediaLibrary.currentBluRayDiscName != nil {
            return bluRayListItems(
                titles: displayedLibraryBluRayTitles, groups: displayedLibraryBluRayGroups, idPrefix: "library-",
                onSelectTitle: { mediaLibrary.selectBluRayTitle($0) }, onOpenGroup: { mediaLibrary.openBluRayGroup($0) }
            )
        }
        return displayedLibraryFolders.map { folder in
            .folder(
                id: "library-folder-\(folder.id)", title: folder.name,
                itemCount: mediaLibrary.library.folders(in: folder.id).count + mediaLibrary.library.references(in: folder.id).count,
                contextActions: [
                    .init(title: String(localized: "Rename"), systemName: "pencil", action: { state.renamedFolderName = folder.name; state.folderToRename = folder }),
                    .init(title: String(localized: "Remove from Library"), systemName: "trash", role: .destructive, action: { state.folderToRemove = folder })
                ],
                action: { mediaLibrary.open(folder) }
            )
        } + displayedLibraryReferences.map { ref in
            if ref.content == .bluRayDisc {
                return .folder(id: "library-bluray-disc-\(ref.id)", title: displayTitle(ref.name), itemCount: nil, contextActions: libraryReferenceContextActions(ref)) {
                    activateMediaReference(ref)
                }
            }
            return .video(
                id: "library-video-\(ref.id)", title: displayTitle(ref.name), fileSize: fileSizeText(ref),
                duration: durationText(mediaLibrary.referenceViewingStates[ref.id]?.durationSeconds),
                contextActions: libraryReferenceContextActions(ref),
                selectionEnabled: state.mediaReferenceSelectionIsActive,
                isSelected: state.selectedMediaReferenceIDs.contains(ref.id),
                action: { activateMediaReference(ref) }
            )
        }
    }

    private var sortKeyBinding: Binding<SortMenuKey> {
        Binding(
            get: {
                switch uiState.sortCriteria.key {
                case .name: .name
                case .modifiedDate: .modifiedDate
                case .size: .size
                }
            },
            set: { key in
                recordReachability(.sort)
                let domainKey: FileBrowsingDomain.SortCriteria.Key = switch key {
                case .name: .name
                case .modifiedDate: .modifiedDate
                case .size: .size
                }
                uiState.sortCriteria = .init(key: domainKey, order: uiState.sortCriteria.order)
            }
        )
    }

    private var sortOrderBinding: Binding<SortMenuOrder> {
        Binding(
            get: { uiState.sortCriteria.order == .ascending ? .ascending : .descending },
            set: { order in
                recordReachability(.sort)
                uiState.sortCriteria = .init(key: uiState.sortCriteria.key, order: order == .ascending ? .ascending : .descending)
            }
        )
    }

    private func displayTitle(_ name: String) -> String { (name as NSString).deletingPathExtension }

    private func durationText(_ seconds: Double?) -> String {
        guard let seconds, seconds > 0 else { return "" }
        let total = Int(seconds.rounded())
        guard total >= 60 else { return "\(total) sec" }
        let (hours, minutes) = (total / 3600, (total / 60) % 60)
        return hours > 0 ? "\(hours) hr \(minutes) min" : "\(minutes) min"
    }

    private func fileSizeText(_ reference: FileBrowsingDomain.MediaReference) -> String {
        reference.sizeInBytes > 0 ? ByteCountFormatter.string(fromByteCount: reference.sizeInBytes, countStyle: .file) : "Referenced"
    }

    private func endMediaReferenceSelection() {
        state.mediaReferenceSelectionIsActive = false
        state.selectedMediaReferenceIDs.removeAll()
        state.isBatchRemoveConfirmationPresented = false
    }

    private func activateMediaReference(_ reference: FileBrowsingDomain.MediaReference) {
        recordReachability(.libraryVideo)
        inputs.onReachabilityEvent(.libraryTap(name: reference.name, selectionActive: state.mediaReferenceSelectionIsActive))
        guard state.mediaReferenceSelectionIsActive else { mediaLibrary.play(reference); return }
        if !state.selectedMediaReferenceIDs.insert(reference.id).inserted { state.selectedMediaReferenceIDs.remove(reference.id) }
    }

    private func selectMoveDestination(_ folderID: UUID?) {
        recordReachability(.multiSelection(.move))
        mediaLibrary.moveReferences(withIDs: state.selectedMediaReferenceIDs, to: folderID)
        endMediaReferenceSelection()
    }

    private func performManageAction(_ action: FilesScreenManageAction) {
        recordReachability(.manage(action))
        switch action {
        case .addFiles: requestFileImport(.mediaFiles)
        case .addFolder: requestFileImport(.folder)
        case .newFolder: state.isCreatingFolder = true
        case .selectMultiple:
            state.selectedMediaReferenceIDs.removeAll()
            state.mediaReferenceSelectionIsActive = true
        }
    }

    #if DEBUG
    private func handleDebugMenuSelection(_ request: DebugMenuSelectionRequest) {
        switch (request.host, request.family) {
        case (.files, .manage):
            guard isBrowsingSource == false else {
                request.handle(host: .files, family: .manage, items: [])
                return
            }
            let actions = FilesScreenManageAction.allCases.filter { $0 != .selectMultiple || displayedLibraryReferences.isEmpty == false }
            request.handle(host: .files, family: .manage, items: actions.map { action in
                DebugMenuSelectionItem(id: action.rawValue, title: action.title, isSelected: false, select: { performManageAction(action) })
            })
        case (.mediaLibrary, .moveDestination):
            guard state.mediaReferenceSelectionIsActive else { return }
            let root = DebugMenuSelectionItem(id: "root", title: String(localized: "Local Files"), isSelected: false, select: { selectMoveDestination(nil) })
            let folders = mediaLibrary.allFolders.map { folder in
                DebugMenuSelectionItem(id: folder.id.uuidString, title: folder.name, isSelected: false, select: { selectMoveDestination(folder.id) })
            }
            request.handle(host: .mediaLibrary, family: .moveDestination, items: [root] + folders)
        case (.mediaLibrary, .referenceMoveDestination):
            let items = displayedLibraryReferences.flatMap { ref in
                [DebugMenuSelectionItem(id: "\(ref.id.uuidString):root", title: String(localized: "\(ref.name) → Media Library"), isSelected: false, select: { moveReference(ref, to: nil) })]
                    + mediaLibrary.allFolders.map { folder in
                        DebugMenuSelectionItem(
                            id: "\(ref.id.uuidString):\(folder.id.uuidString)",
                            title: String(localized: "\(ref.name) → \(folder.name)"),
                            isSelected: false,
                            select: { moveReference(ref, to: folder.id) }
                        )
                    }
            }
            request.handle(host: .mediaLibrary, family: .referenceMoveDestination, items: items)
        default:
            return
        }
    }
    #endif

    private func recordReachability(_ action: FilesScreenReachabilityAction) {
        #if DEBUG
        inputs.onReachabilityEvent(.action(action))
        #endif
    }

    @ViewBuilder
    private func libraryReferenceActions(_ reference: FileBrowsingDomain.MediaReference) -> some View {
        Menu("Move to", systemImage: "folder") {
            Button("Local Files") { moveReference(reference, to: nil) }
            ForEach(mediaLibrary.allFolders) { folder in Button(folder.name) { moveReference(reference, to: folder.id) } }
        }
        Button("Remove from Library", systemImage: "trash", role: .destructive) { mediaLibrary.remove(reference) }
    }

    private func moveReference(_ reference: FileBrowsingDomain.MediaReference, to folderID: UUID?) {
        recordReachability(.libraryReferenceMove)
        mediaLibrary.move(reference, to: folderID)
    }

    private func libraryReferenceContextActions(_ reference: FileBrowsingDomain.MediaReference) -> [FileListGroup.Item.ContextAction] {
        [.init(title: String(localized: "Move to Media Library"), systemName: "folder", action: { mediaLibrary.move(reference, to: nil) })]
            + mediaLibrary.allFolders.map { folder in
                .init(title: String(localized: "Move to \(folder.name)"), systemName: "folder", action: { mediaLibrary.move(reference, to: folder.id) })
            }
            + [.init(title: String(localized: "Remove from Library"), systemName: "trash", role: .destructive, action: { mediaLibrary.remove(reference) })]
    }

    private func sourceFileContextActions(_ file: FileBrowsingDomain.MediaFile) -> [FileListGroup.Item.ContextAction] {
        guard let source = viewModel.activeDataSource else { return [] }
        return [.init(title: String(localized: "Add to Media Library"), systemName: "plus.rectangle.on.folder", action: { mediaLibrary.addSourceFile(file, dataSource: source, path: file.url.path) })]
    }

    private var sourceBluRayFolderContextActions: [FileListGroup.Item.ContextAction] {
        guard let ds = viewModel.activeDataSource, let folder = viewModel.currentBluRayFolder else { return [] }
        return [.init(title: String(localized: "Add to Media Library"), systemName: "plus.rectangle.on.folder", action: { mediaLibrary.addSourceBluRayFolder(folder, dataSource: ds) })]
    }
}

private extension View {
    @ViewBuilder
    func observeScrollOffset(layout: FilesScreenScrollLayout, onEvent: @escaping (FilesScreenReachabilityEvent) -> Void) -> some View {
        #if DEBUG
        onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { previous, current in
            if abs(current - previous) >= 1 { onEvent(.scroll(layout: layout, offset: Double(current))) }
        }
        #else
        self
        #endif
    }
}

nonisolated enum BluRayTitleAccessibility {
    static func label(for title: BluRayTitleItem, durationText: String) -> String { "\(title.displayName), Duration \(durationText)" }
}
