import SwiftUI
import UIKit

public extension View {
    func enchronSidebarSurface() -> some View {
        background(.thickMaterial)
            .overlay(alignment: .trailing) {
                Rectangle().fill(DesignTokens.Surface.chromeBorder).frame(width: DesignTokens.Stroke.subtle)
            }
    }
}

struct SourceSidebarRow: View {
    let icon, title: String
    var isSelected = false
    var isEnabled = true
    var isActiveSource = false
    var statusColor: Color?
    var showsSelectionBackground = true

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Group {
                if let uiImage = UIImage(named: icon) {
                    Image(uiImage: uiImage).renderingMode(.template).resizable().scaledToFit()
                } else {
                    Image(systemName: icon).font(DesignTokens.Typography.headline)
                }
            }
            .frame(width: DesignTokens.Interactive.mini * 0.72, height: DesignTokens.Interactive.mini * 0.72)
            .foregroundStyle(isSelected ? DesignTokens.Theme.accent : .secondary)
            .frame(width: DesignTokens.Interactive.mini)

            Text(title).font(DesignTokens.Typography.metadata).foregroundStyle(isEnabled ? .primary : .tertiary).lineLimit(1)
            Spacer(minLength: 0)

            if let statusColor {
                Circle().fill(statusColor).frame(width: DesignTokens.Interactive.statusDotSize, height: DesignTokens.Interactive.statusDotSize)
            } else if isActiveSource {
                Circle().fill(DesignTokens.Theme.accent).frame(width: DesignTokens.Spacing.xs, height: DesignTokens.Spacing.xs)
            }
        }
        .padding(.horizontal, DesignTokens.SourceSidebar.rowPaddingH)
        .frame(minHeight: DesignTokens.SourceSidebar.rowHeight)
        .background(isSelected && showsSelectionBackground ? DesignTokens.Surface.selected : .clear, in: DesignTokens.ShapeToken.sourceSidebarRow)
        .opacity(isEnabled ? 1 : DesignTokens.Surface.disabledControlOpacity)
        .accessibilityLabel(title)
    }
}

public struct EditableSourceSidebarRow: View {
    let icon, title: String
    let isSelected, isEnabled, isActiveSource, isDeletable, isSelectionMode, isChecked, isAppearing, isSwipeExpanded, isDragging: Bool
    let rowOffset: CGFloat
    var allowsReordering = true
    var allowsSwipe = true
    var statusColor: Color?
    var onTap: (() -> Void)?
    let onToggleSelection, onSwipeBegan, onSwipeExpanded, onSwipeCollapsed, onDelete, onReorderBegan, onReorderEnded: () -> Void
    let onReorderChanged: (CGFloat) -> Void

    @State private var swipeDragOffset: CGFloat = 0
    @State private var activeInteraction: RowInteraction?
    @State private var reorderActivationTask: Task<Void, Never>?
    @State private var reorderActivationCueTask: Task<Void, Never>?
    @State private var hoverRestoreTask: Task<Void, Never>?
    @State private var isShowingReorderActivationCue = false
    @State private var isDelayingHoverRestore = false

    private enum RowInteraction { case pendingReorder, swipe, reorder, ignored }

    public init(
        icon: String, title: String, isSelected: Bool, isEnabled: Bool, isActiveSource: Bool, isDeletable: Bool,
        isSelectionMode: Bool, isChecked: Bool, isAppearing: Bool, isSwipeExpanded: Bool, isDragging: Bool,
        rowOffset: CGFloat, allowsReordering: Bool = true, allowsSwipe: Bool = true, statusColor: Color? = nil,
        onTap: (() -> Void)? = nil, onToggleSelection: @escaping () -> Void = {}, onSwipeBegan: @escaping () -> Void = {},
        onSwipeExpanded: @escaping () -> Void = {}, onSwipeCollapsed: @escaping () -> Void = {}, onDelete: @escaping () -> Void = {},
        onReorderBegan: @escaping () -> Void = {}, onReorderChanged: @escaping (CGFloat) -> Void = { _ in }, onReorderEnded: @escaping () -> Void = {}
    ) {
        self.icon = icon; self.title = title; self.isSelected = isSelected; self.isEnabled = isEnabled
        self.isActiveSource = isActiveSource; self.isDeletable = isDeletable; self.isSelectionMode = isSelectionMode
        self.isChecked = isChecked; self.isAppearing = isAppearing; self.isSwipeExpanded = isSwipeExpanded
        self.isDragging = isDragging; self.rowOffset = rowOffset; self.allowsReordering = allowsReordering
        self.allowsSwipe = allowsSwipe; self.statusColor = statusColor; self.onTap = onTap
        self.onToggleSelection = onToggleSelection; self.onSwipeBegan = onSwipeBegan; self.onSwipeExpanded = onSwipeExpanded
        self.onSwipeCollapsed = onSwipeCollapsed; self.onDelete = onDelete; self.onReorderBegan = onReorderBegan
        self.onReorderChanged = onReorderChanged; self.onReorderEnded = onReorderEnded
    }

    public var body: some View {
        let rowShape = DesignTokens.ShapeToken.sourceSidebarRow
        let offset = clampedSwipeOffset(baseSwipeOffset + swipeDragOffset)
        ZStack {
            ZStack {
                if isDeletable, allowsSwipe {
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        Button { onSwipeCollapsed(); onDelete() } label: {
                            ZStack {
                                DesignTokens.Surface.destructiveAction
                                ButtonSymbol(systemName: "trash.fill").foregroundStyle(.white)
                            }
                            .frame(width: DesignTokens.SourceSidebar.swipeActionWidth, height: DesignTokens.SourceSidebar.rowHeight)
                            .enchronHoverContentShape(Rectangle())
                            .enchronHoverEffect(.highlight)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Delete \(title)")
                        .frame(width: min(max(-offset, 0), DesignTokens.SourceSidebar.swipeActionWidth), alignment: .trailing)
                        .clipped()
                    }
                    .allowsHitTesting(isSwipeExpanded)
                    .accessibilityHidden(!isSwipeExpanded)
                }
                rowSurface(offset: offset)
                    .offset(x: offset)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(title)
                    .accessibilityAddTraits(.isButton)
            }
            .frame(height: DesignTokens.SourceSidebar.rowHeight)
            .clipShape(rowShape)
            .contentShape(rowShape)
            .offset(y: rowOffset)
            .scaleEffect(isShowingReorderActivationCue ? DesignTokens.SourceSidebar.reorderActivationScale : isDragging ? DesignTokens.SourceSidebar.reorderLiftScale : 1)
            .opacity(isAppearing ? 0 : 1)
            .offset(y: isAppearing ? DesignTokens.SourceSidebar.rowInsertionOffset : 0)
            .enchronHoverContentShape(rowShape)
            .enchronHoverEffect(.automatic, isEnabled: activeInteraction == nil && !isDragging && !isSwipeExpanded && !isDelayingHoverRestore)
            .gesture(rowInteractionGesture)
            .animation(DesignTokens.AnimationToken.selection, value: isSwipeExpanded)
            .animation(DesignTokens.AnimationToken.selection, value: isDragging)
            .animation(DesignTokens.AnimationToken.selection, value: isShowingReorderActivationCue)
            .animation(DesignTokens.AnimationToken.listMutation, value: isAppearing)
            .animation(isDragging ? nil : DesignTokens.AnimationToken.selection, value: rowOffset)
        }
        .frame(minHeight: DesignTokens.SourceSidebar.rowHeight)
        .onChange(of: isSelectionMode) { _, _ in resetSwipeDragOffset(); resetActiveInteraction() }
        .onChange(of: isSwipeExpanded) { _, _ in resetSwipeDragOffset() }
        .onDisappear { resetActiveInteraction() }
    }

    private func rowSurface(offset: CGFloat) -> some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            if isSelectionMode {
                if isDeletable {
                    Image(systemName: isChecked ? "checkmark.circle.fill" : "circle")
                        .font(DesignTokens.Typography.headline)
                        .foregroundStyle(isChecked ? DesignTokens.Theme.accent : DesignTokens.SourceSidebar.selectionIndicator)
                        .frame(width: DesignTokens.Interactive.compact, height: DesignTokens.SourceSidebar.rowHeight)
                } else {
                    Color.clear.frame(width: DesignTokens.Interactive.compact, height: DesignTokens.SourceSidebar.rowHeight)
                }
            }
            SourceSidebarRow(
                icon: icon, title: title, isSelected: isSelected || isChecked, isEnabled: isEnabled,
                isActiveSource: isActiveSource, statusColor: statusColor, showsSelectionBackground: false
            )
            .frame(maxWidth: .infinity)
        }
        .background(isSelected || isChecked ? DesignTokens.Surface.selected : offset < -1 ? DesignTokens.Surface.card : .clear)
        .contentShape(Rectangle())
    }

    private var baseSwipeOffset: CGFloat { isSwipeExpanded && isDeletable ? -DesignTokens.SourceSidebar.swipeActionWidth : 0 }
    private func clampedSwipeOffset(_ proposed: CGFloat) -> CGFloat { min(max(proposed, -DesignTokens.SourceSidebar.swipeActionWidth), 0) }
    private func resetSwipeDragOffset() { withAnimation(DesignTokens.AnimationToken.selection) { swipeDragOffset = 0 } }

    private var rowInteractionGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard !isSelectionMode else { return }
                let h = abs(value.translation.width), v = abs(value.translation.height), d = max(h, v)
                switch activeInteraction {
                case nil:
                    if allowsReordering { beginPendingReorder() }
                    fallthrough
                case .pendingReorder:
                    if isDeletable, allowsSwipe, h > DesignTokens.SourceSidebar.swipeActivationDistance, h > v {
                        reorderActivationTask?.cancel(); reorderActivationTask = nil
                        activeInteraction = .swipe
                        onSwipeBegan()
                        swipeDragOffset = clampedSwipeOffset(baseSwipeOffset + value.translation.width) - baseSwipeOffset
                    } else if d > DesignTokens.SourceSidebar.reorderPressSlop {
                        reorderActivationTask?.cancel(); reorderActivationTask = nil
                        activeInteraction = .ignored
                    }
                case .swipe:
                    swipeDragOffset = clampedSwipeOffset(baseSwipeOffset + value.translation.width) - baseSwipeOffset
                case .reorder:
                    onReorderChanged(value.translation.height)
                case .ignored: break
                }
            }
            .onEnded { value in
                let tapSlop = max(abs(value.translation.width), abs(value.translation.height)) <= DesignTokens.SourceSidebar.reorderPressSlop
                if isSelectionMode {
                    if tapSlop { onToggleSelection() }
                    resetActiveInteraction()
                    return
                }
                switch activeInteraction {
                case .swipe:
                    if clampedSwipeOffset(baseSwipeOffset + value.translation.width) < -DesignTokens.SourceSidebar.swipeActionWidth * 0.45 {
                        onSwipeExpanded()
                    } else { onSwipeCollapsed() }
                    resetSwipeDragOffset()
                case .pendingReorder, nil:
                    if tapSlop {
                        if isSwipeExpanded { onSwipeCollapsed() } else { onTap?() }
                    }
                case .reorder, .ignored: break
                }
                resetActiveInteraction()
            }
    }

    private func beginPendingReorder() {
        guard allowsReordering, activeInteraction == nil else { return }
        activeInteraction = .pendingReorder
        reorderActivationTask = Task {
            try? await Task.sleep(for: .seconds(DesignTokens.SourceSidebar.reorderLongPressDuration))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard activeInteraction == .pendingReorder, !isSelectionMode else { return }
                hoverRestoreTask?.cancel(); hoverRestoreTask = nil
                isDelayingHoverRestore = true
                activeInteraction = .reorder
                reorderActivationCueTask?.cancel()
                withAnimation(DesignTokens.AnimationToken.selection) { isShowingReorderActivationCue = true }
                reorderActivationCueTask = Task {
                    try? await Task.sleep(for: DesignTokens.SourceSidebar.reorderActivationCueDuration)
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        guard activeInteraction == .reorder else { return }
                        withAnimation(DesignTokens.AnimationToken.selection) { isShowingReorderActivationCue = false }
                    }
                }
                onReorderBegan()
            }
        }
    }

    private func resetActiveInteraction() {
        reorderActivationTask?.cancel(); reorderActivationTask = nil
        reorderActivationCueTask?.cancel(); reorderActivationCueTask = nil
        isShowingReorderActivationCue = false
        if activeInteraction == .reorder {
            onReorderEnded()
            hoverRestoreTask?.cancel()
            isDelayingHoverRestore = true
            hoverRestoreTask = Task {
                try? await Task.sleep(for: DesignTokens.SourceSidebar.reorderHoverRestoreDelay)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    withAnimation(DesignTokens.AnimationToken.selection) { isDelayingHoverRestore = false }
                    hoverRestoreTask = nil
                }
            }
        } else {
            hoverRestoreTask?.cancel(); hoverRestoreTask = nil; isDelayingHoverRestore = false
        }
        activeInteraction = nil
    }
}
