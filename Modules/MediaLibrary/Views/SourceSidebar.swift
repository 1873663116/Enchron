import DesignSystem
import SwiftUI

public struct SidebarSourceItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let icon: String
    public let title: String
    public var isSelected = false
    public var isEnabled = true
    public var isActiveSource = false
    public var isDeletable = true

    public init(id: String, icon: String, title: String, isSelected: Bool = false, isEnabled: Bool = true, isActiveSource: Bool = false, isDeletable: Bool = true) {
        self.id = id
        self.icon = icon
        self.title = title
        self.isSelected = isSelected
        self.isEnabled = isEnabled
        self.isActiveSource = isActiveSource
        self.isDeletable = isDeletable
    }
}

public struct SourceSidebar: View {
    @Binding var items: [SidebarSourceItem]
    var title: String
    var containerIdentifier: String
    var identifierPrefix: String
    var onSelectSource: ((SidebarSourceItem.ID) -> Void)?
    var onAddSource: ((FileBrowsingDomain.SourceType) -> Void)?
    var onRefresh: (() -> Void)?
    var onDeleteSources: ((Set<SidebarSourceItem.ID>) -> Void)?
    var onReachabilityAction: ((String) -> Void)?
    var showsStorageMeter: Bool

    @State private var isSelectingSidebarItems = false
    @State private var selectedSourceIDs: Set<SidebarSourceItem.ID> = []
    @State private var expandedSourceID: SidebarSourceItem.ID?
    @State private var draggingSourceID: SidebarSourceItem.ID?
    @State private var draggingSourceStartIndex: Int?
    @State private var draggingSourceTargetIndex: Int?
    @State private var sourceDragTranslation: CGFloat = 0
    @State private var appearingSourceIDs: Set<SidebarSourceItem.ID> = []
    #if DEBUG
    @State private var nextDebugSourceIndex = 1
    #endif

    public init(
        items: Binding<[SidebarSourceItem]>,
        title: String = "Sources",
        containerIdentifier: String = "SourceSidebar",
        identifierPrefix: String = "SourceSidebar",
        onSelectSource: ((SidebarSourceItem.ID) -> Void)? = nil,
        onAddSource: ((FileBrowsingDomain.SourceType) -> Void)? = nil,
        onRefresh: (() -> Void)? = nil,
        onDeleteSources: ((Set<SidebarSourceItem.ID>) -> Void)? = nil,
        onReachabilityAction: ((String) -> Void)? = nil,
        showsStorageMeter: Bool = false
    ) {
        self._items = items
        self.title = title
        self.containerIdentifier = containerIdentifier
        self.identifierPrefix = identifierPrefix
        self.onSelectSource = onSelectSource
        self.onAddSource = onAddSource
        self.onRefresh = onRefresh
        self.onDeleteSources = onDeleteSources
        self.onReachabilityAction = onReachabilityAction
        self.showsStorageMeter = showsStorageMeter
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            sourcesSection
            if isSelectingSidebarItems { sidebarSelectionActions }
            Spacer(minLength: 0)
            if showsStorageMeter { sidebarStorageMeter }
        }
        .padding(.vertical, DesignTokens.SourceSidebar.contentPaddingV)
        .frame(width: DesignTokens.SourceSidebar.width)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .enchronSidebarSurface()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(containerIdentifier)
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: .debugMenuSelection)) { notification in
            if let request = notification.object as? DebugMenuSelectionRequest { handleDebugMenuSelection(request) }
        }
        #endif
    }

    private var sourcesSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.SourceSidebar.headerContentGap) {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Text(title)
                    .font(DesignTokens.SourceSidebar.sectionTitleFont).foregroundStyle(.secondary)
                    .textCase(.uppercase).lineLimit(2).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
                sourceMoreMenu
            }
            .padding(.horizontal, DesignTokens.SourceSidebar.contentPaddingH)

            VStack(spacing: DesignTokens.SourceSidebar.rowSpacing) {
                ForEach(items) { item in
                    EditableSourceSidebarRow(
                        icon: item.icon, title: item.title, isSelected: item.isSelected, isEnabled: item.isEnabled,
                        isActiveSource: item.isActiveSource, isDeletable: item.isDeletable, isSelectionMode: isSelectingSidebarItems,
                        isChecked: selectedSourceIDs.contains(item.id), isAppearing: appearingSourceIDs.contains(item.id),
                        isSwipeExpanded: expandedSourceID == item.id, isDragging: draggingSourceID == item.id,
                        rowOffset: sourceRowOffset(for: item), allowsReordering: true, allowsSwipe: true,
                        onTap: { onSelectSource?(item.id) },
                        onToggleSelection: { toggleSourceSelection(item.id) },
                        onSwipeBegan: { collapseExpandedSource(except: item.id) },
                        onSwipeExpanded: { withAnimation(DesignTokens.AnimationToken.selection) { expandedSourceID = item.id } },
                        onSwipeCollapsed: { collapseExpandedSource() },
                        onDelete: { deleteSource(item) },
                        onReorderBegan: { beginReorderingSource(item.id) },
                        onReorderChanged: { updateReorderingSource(item.id, translation: $0) },
                        onReorderEnded: { endReorderingSource() }
                    )
                    .zIndex(draggingSourceID == item.id ? 1 : 0)
                    .transition(.asymmetric(
                        insertion: .move(edge: .bottom).combined(with: .scale(scale: 0.94, anchor: .bottom)).combined(with: .opacity),
                        removal: .scale(scale: 0.92, anchor: .center).combined(with: .opacity)
                    ))
                    .accessibilityAddTraits(item.isSelected ? .isSelected : [])
                    .accessibilityIdentifier("\(identifierPrefix)-source-\(item.id)")
                }
            }
            .padding(.horizontal, DesignTokens.SourceSidebar.listPaddingH)
            .animation(DesignTokens.AnimationToken.listMutation, value: items)
        }
    }

    private var sidebarStorageMeter: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack { Text("Storage"); Spacer(); Text("1.2 TB / 4 TB") }
                .font(DesignTokens.Typography.sectionHeader).foregroundStyle(.secondary)
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(DesignTokens.Surface.overlay)
                    Capsule().fill(DesignTokens.Theme.accent).frame(width: geometry.size.width * DesignTokens.SourceSidebar.storageMeterFillFraction)
                }
            }
            .frame(height: DesignTokens.Spacing.xs)
        }
        .padding(.horizontal, DesignTokens.SourceSidebar.contentPaddingH)
    }

    private var sourceMoreMenu: some View {
        CircleIconMenu(systemName: "ellipsis", accessibilityLabel: String(localized: "More source actions"), accessibilityIdentifier: "\(identifierPrefix)-sourceMore", iconColor: .secondary) {
            Group {
                Button { onRefresh?() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .accessibilityIdentifier("\(identifierPrefix)-refresh")
                Button { performDeleteSelection() } label: { Label("Delete", systemImage: "trash") }
                    .disabled(!hasDeletableSources)
                    .accessibilityIdentifier("\(identifierPrefix)-delete")
                Button { onAddSource?(.webDAV) } label: { Label("WebDAV", systemImage: "cloud.fill") }
                    .accessibilityIdentifier("\(identifierPrefix)-addWebDAV")
                Button { onAddSource?(.smb) } label: { Label("SMB", systemImage: "server.rack") }
                    .accessibilityIdentifier("\(identifierPrefix)-addSMB")
                #if DEBUG
                if onAddSource == nil {
                    Button { addDebugSource() } label: { Label("Add One", systemImage: "plus.circle") }
                        .accessibilityIdentifier("DesignSystem-SourcesSidebar-addDebug")
                }
                #endif
            }
            .onAppear { onReachabilityAction?("sourceMore") }
        }
    }

    private func performDeleteSelection() {
        onReachabilityAction?("delete")
        guard hasDeletableSources else { return }
        collapseExpandedSource()
        withAnimation(DesignTokens.AnimationToken.selection) {
            isSelectingSidebarItems = true
            selectedSourceIDs.removeAll()
        }
    }

    #if DEBUG
    private func handleDebugMenuSelection(_ request: DebugMenuSelectionRequest) {
        guard request.host == .files else { return }
        switch request.family {
        case .sourceAdd:
            request.handle(host: .files, family: .sourceAdd, items: [
                DebugMenuSelectionItem(id: "webDAV", title: String(localized: "WebDAV"), isSelected: false, select: { onAddSource?(.webDAV) }),
                DebugMenuSelectionItem(id: "smb", title: String(localized: "SMB"), isSelected: false, select: { onAddSource?(.smb) })
            ])
        case .sourceAction:
            var items = [DebugMenuSelectionItem(id: "refresh", title: String(localized: "Refresh"), isSelected: false, select: { onRefresh?() })]
            if hasDeletableSources {
                items.append(DebugMenuSelectionItem(id: "delete", title: String(localized: "Delete"), isSelected: isSelectingSidebarItems, select: { performDeleteSelection() }))
            }
            request.handle(host: .files, family: .sourceAction, items: items)
        default:
            return
        }
    }
    #endif

    private var sidebarSelectionActions: some View {
        let selectedDeletableCount = selectedSourceIDs.filter(isDeletableSourceID).count
        return HStack(spacing: DesignTokens.Spacing.xs) {
            Text("\(selectedSourceIDs.count)")
                .font(DesignTokens.Typography.metadata).foregroundStyle(.secondary).frame(minWidth: DesignTokens.Interactive.mini)
            Spacer(minLength: 0)
            if selectedDeletableCount > 0 {
                sidebarSelectionButton(systemName: "trash.fill", accessibilityLabel: String(localized: "Delete selected sources"), tint: .red, action: deleteSelectedSources)
            }
            sidebarSelectionButton(systemName: "checkmark", accessibilityLabel: String(localized: "Finish selecting")) {
                withAnimation(DesignTokens.AnimationToken.selection) {
                    isSelectingSidebarItems.toggle()
                    selectedSourceIDs.removeAll()
                }
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.xs)
        .frame(minHeight: DesignTokens.Interactive.regular)
        .background(DesignTokens.Surface.elevated, in: DesignTokens.ShapeToken.element)
        .padding(.horizontal, DesignTokens.SourceSidebar.listPaddingH)
        .accessibilityIdentifier("\(identifierPrefix)-sidebarSelectionActions")
    }

    private func sidebarSelectionButton(systemName: String, accessibilityLabel: String, tint: Color = .white, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ButtonSymbol(systemName: systemName, tier: .compact)
                .foregroundStyle(tint)
                .frame(width: DesignTokens.Interactive.compact, height: DesignTokens.Interactive.compact)
        }
        .buttonStyle(.plain)
        .enchronHoverContentShape(Circle())
        .enchronHoverEffect(.automatic)
        .accessibilityLabel(accessibilityLabel)
    }

    private func toggleSourceSelection(_ id: SidebarSourceItem.ID) {
        guard isDeletableSourceID(id) else { return }
        withAnimation(DesignTokens.AnimationToken.selection) {
            if !selectedSourceIDs.insert(id).inserted { selectedSourceIDs.remove(id) }
        }
    }

    private func deleteSource(_ item: SidebarSourceItem) {
        guard item.isDeletable else { return }
        onDeleteSources?([item.id])
        collapseExpandedSource()
        withAnimation(DesignTokens.AnimationToken.listMutation) {
            items.removeAll { $0.id == item.id }
            selectedSourceIDs.remove(item.id)
            appearingSourceIDs.remove(item.id)
        }
    }

    private func deleteSelectedSources() {
        let deletedIDs = selectedSourceIDs.filter(isDeletableSourceID)
        guard !deletedIDs.isEmpty else { return }
        onDeleteSources?(deletedIDs)
        withAnimation(DesignTokens.AnimationToken.listMutation) {
            items.removeAll { deletedIDs.contains($0.id) }
            selectedSourceIDs.removeAll()
            appearingSourceIDs.subtract(deletedIDs)
            isSelectingSidebarItems = false
        }
    }

    private var hasDeletableSources: Bool { items.contains { $0.isDeletable } }
    private func isDeletableSourceID(_ id: SidebarSourceItem.ID) -> Bool { items.first { $0.id == id }?.isDeletable == true }

    #if DEBUG
    private func addDebugSource() {
        let idx = nextDebugSourceIndex
        let id = "debug-source-\(idx)"
        collapseExpandedSource()
        appearingSourceIDs.insert(id)
        items.append(SidebarSourceItem(id: id, icon: idx.isMultiple(of: 2) ? "server.rack" : "externaldrive.fill", title: "Debug Source \(idx)"))
        nextDebugSourceIndex += 1
        Task {
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }
            _ = withAnimation(DesignTokens.AnimationToken.listMutation) { appearingSourceIDs.remove(id) }
        }
    }
    #endif

    private func collapseExpandedSource(except id: SidebarSourceItem.ID? = nil) {
        guard let expandedSourceID, expandedSourceID != id else { return }
        withAnimation(DesignTokens.AnimationToken.selection) { self.expandedSourceID = nil }
    }

    private func beginReorderingSource(_ id: SidebarSourceItem.ID) {
        guard !isSelectingSidebarItems else { return }
        if expandedSourceID != nil { collapseExpandedSource(); return }
        guard draggingSourceID == nil, let startIndex = items.firstIndex(where: { $0.id == id }) else { return }
        withAnimation(DesignTokens.AnimationToken.selection) {
            draggingSourceID = id
            draggingSourceStartIndex = startIndex
            draggingSourceTargetIndex = startIndex
            sourceDragTranslation = 0
        }
    }

    private func updateReorderingSource(_ id: SidebarSourceItem.ID, translation: CGFloat) {
        guard draggingSourceID == id, let startIndex = draggingSourceStartIndex, let targetIndex = draggingSourceTargetIndex else { return }
        sourceDragTranslation = translation
        let rowStep = DesignTokens.SourceSidebar.rowHeight + DesignTokens.SourceSidebar.rowSpacing
        let relative = CGFloat(targetIndex - startIndex)
        let switchT = DesignTokens.SourceSidebar.reorderSwitchThreshold
        let returnT = DesignTokens.SourceSidebar.reorderReturnThreshold
        let moveDown = (targetIndex >= startIndex && translation > (relative + switchT) * rowStep && targetIndex < items.count - 1)
            || (targetIndex < startIndex && translation > (relative + returnT) * rowStep)
        let moveUp = (targetIndex <= startIndex && translation < (relative - switchT) * rowStep && targetIndex > 0)
            || (targetIndex > startIndex && translation < (relative - returnT) * rowStep)
        if moveDown {
            withAnimation(DesignTokens.AnimationToken.selection) { draggingSourceTargetIndex = targetIndex + 1 }
        } else if moveUp {
            withAnimation(DesignTokens.AnimationToken.selection) { draggingSourceTargetIndex = targetIndex - 1 }
        }
    }

    private func endReorderingSource() {
        let (sourceID, targetIndex) = (draggingSourceID, draggingSourceTargetIndex)
        withAnimation(DesignTokens.AnimationToken.selection) {
            if let sourceID, let targetIndex, let currentIndex = items.firstIndex(where: { $0.id == sourceID }), currentIndex != targetIndex {
                items.insert(items.remove(at: currentIndex), at: targetIndex)
            }
            draggingSourceID = nil
            draggingSourceStartIndex = nil
            draggingSourceTargetIndex = nil
            sourceDragTranslation = 0
        }
    }

    private func sourceRowOffset(for item: SidebarSourceItem) -> CGFloat {
        guard let draggingSourceID, let startIndex = draggingSourceStartIndex, let targetIndex = draggingSourceTargetIndex,
              let currentIndex = items.firstIndex(where: { $0.id == item.id }) else { return 0 }
        let rowStep = DesignTokens.SourceSidebar.rowHeight + DesignTokens.SourceSidebar.rowSpacing
        if draggingSourceID == item.id { return sourceDragTranslation }
        if targetIndex < startIndex, currentIndex >= targetIndex, currentIndex < startIndex { return rowStep }
        if targetIndex > startIndex, currentIndex <= targetIndex, currentIndex > startIndex { return -rowStep }
        return 0
    }
}
