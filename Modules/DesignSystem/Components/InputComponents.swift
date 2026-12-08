import SwiftUI

public struct GlassSearchField: View {
    @Binding private var text: String
    @Binding private var isEditing: Bool
    @FocusState private var isFocused: Bool
    private let placeholder, accessibilityIdentifier, buttonAccessibilityIdentifier: String
    @State private var pressFeedbackTrigger = 0
    @State private var expansionPhase = ExpansionPhase.collapsed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum ExpansionPhase: Equatable { case collapsed, expanding(UUID), expanded }
    private var hasQuery: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var isExpanded: Bool { isEditing || hasQuery }
    private var showsFocusBorder: Bool { isEditing && isFocused && expansionPhase == .expanded }

    public init(
        text: Binding<String>, isEditing: Binding<Bool>, placeholder: String = "Search",
        accessibilityIdentifier: String, buttonAccessibilityIdentifier: String
    ) {
        _text = text; _isEditing = isEditing; self.placeholder = placeholder
        self.accessibilityIdentifier = accessibilityIdentifier; self.buttonAccessibilityIdentifier = buttonAccessibilityIdentifier
    }

    public var body: some View {
        HStack(spacing: 0) {
            if isExpanded {
                Group {
                    if isEditing {
                        TextField(placeholder, text: $text)
                            .textFieldStyle(.plain).focused($isFocused).submitLabel(.search)
                            .enchronLiteralTextInput().enchronHoverEffectDisabled()
                            .accessibilityIdentifier(accessibilityIdentifier)
                            .task { isFocused = isEditing }
                    } else {
                        Button(action: activateInput) {
                            Text(text).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(placeholder).accessibilityValue(text)
                        .accessibilityIdentifier(accessibilityIdentifier)
                    }
                }
                .font(.body).foregroundStyle(.secondary)
                .frame(width: DesignTokens.Card.gridMin - DesignTokens.Interactive.regular - DesignTokens.Spacing.md - (text.isEmpty ? 0 : DesignTokens.Interactive.mini))
                if !text.isEmpty {
                    Button { text = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            .frame(width: DesignTokens.Interactive.mini, height: DesignTokens.Interactive.regular)
                    }
                    .buttonStyle(.plain).accessibilityLabel("Clear search")
                    .accessibilityIdentifier("\(accessibilityIdentifier)-clear")
                }
            }
            Button(action: activateInput) {
                ButtonSymbol(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    .frame(width: DesignTokens.Interactive.regular, height: DesignTokens.Interactive.regular)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain).accessibilityLabel("Search")
            .accessibilityValue(isEditing ? String(localized: "Editing") : isExpanded ? String(localized: "Search active") : String(localized: "Collapsed"))
            .accessibilityIdentifier(buttonAccessibilityIdentifier)
        }
        .padding(.leading, DesignTokens.Spacing.md)
        .fixedSize(horizontal: true, vertical: false)
        .frame(width: expansionPhase == .collapsed ? DesignTokens.Interactive.regular : DesignTokens.Card.gridMin, height: DesignTokens.Interactive.regular, alignment: .trailing)
        .enchronGlassControl()
        .overlay {
            Capsule()
                .strokeBorder(DesignTokens.Surface.focusBorder.opacity(showsFocusBorder ? 1 : 0), lineWidth: DesignTokens.Stroke.bold)
                .animation(DesignTokens.AnimationToken.selection, value: showsFocusBorder)
        }
        .enchronPressSensoryFeedback(.button, trigger: pressFeedbackTrigger)
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: SearchInputBoundsKey.self, value: proxy.frame(in: .named(SearchInputBoundsKey.coordinateSpace)))
            }
        }
        .onChange(of: isExpanded, initial: true) { wasExpanded, expanded in
            if wasExpanded == expanded { expansionPhase = expanded ? .expanded : .collapsed; return }
            let phase = expanded ? ExpansionPhase.expanding(UUID()) : .collapsed
            withAnimation(reduceMotion ? nil : DesignTokens.AnimationToken.panelSpring, completionCriteria: .removed) {
                expansionPhase = phase
            } completion: {
                if expanded, isExpanded, expansionPhase == phase { expansionPhase = .expanded }
            }
        }
        .onSubmit { isEditing = false }
        .onChange(of: isFocused) { _, after in if !after { isEditing = false } }
        .onChange(of: isEditing) { _, editing in if !editing { isFocused = false } }
        .onDisappear { isEditing = false }
    }

    private func activateInput() {
        if !isEditing { pressFeedbackTrigger += 1 }
        isEditing = true
    }
}

private struct SearchInputBoundsKey: PreferenceKey {
    static let coordinateSpace = "Enchron-search-input"
    static var defaultValue: CGRect { .null }
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = value.union(nextValue()) }
}

private struct SearchInputScopeModifier: ViewModifier {
    @Binding var isEditing: Bool
    @State private var bounds: CGRect = .null
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.searchInputIsAvailable) private var isAvailable

    func body(content: Content) -> some View {
        content
            .coordinateSpace(name: SearchInputBoundsKey.coordinateSpace)
            .onPreferenceChange(SearchInputBoundsKey.self) { bounds = $0 }
            .simultaneousGesture(
                SpatialTapGesture(coordinateSpace: .named(SearchInputBoundsKey.coordinateSpace)).onEnded { value in
                    if isEditing, !bounds.contains(value.location) { isEditing = false }
                }
            )
            .onDisappear { isEditing = false }
            .onChange(of: scenePhase) { _, phase in if phase != .active { isEditing = false } }
            .onChange(of: isAvailable) { _, available in if !available { isEditing = false } }
    }
}

private struct SearchInputAvailabilityKey: EnvironmentKey { static let defaultValue = true }

extension EnvironmentValues {
    public var searchInputIsAvailable: Bool {
        get { self[SearchInputAvailabilityKey.self] }
        set { self[SearchInputAvailabilityKey.self] = newValue }
    }
}

extension View {
    public func searchInputScope(isEditing: Binding<Bool>) -> some View {
        modifier(SearchInputScopeModifier(isEditing: isEditing))
    }
}

struct BoundGlassToggle: View {
    @Binding var isOn: Bool
    var isEnabled = true

    var body: some View {
        let vInset = (DesignTokens.Interactive.large - DesignTokens.Interactive.toggleTrackHeight) / 2
        let hInset = (DesignTokens.Interactive.large - DesignTokens.Interactive.toggleTrackWidth) / 2
        Button {
            withAnimation(DesignTokens.AnimationToken.selection) { isOn.toggle() }
        } label: {
            Capsule()
                .fill(isOn ? DesignTokens.Theme.accent : DesignTokens.Surface.elevated)
                .frame(width: DesignTokens.Interactive.toggleTrackWidth, height: DesignTokens.Interactive.toggleTrackHeight)
                .overlay(alignment: isOn ? .trailing : .leading) {
                    Circle().fill(.white)
                        .frame(width: DesignTokens.Interactive.toggleKnobSize, height: DesignTokens.Interactive.toggleKnobSize)
                        .padding(DesignTokens.Interactive.toggleKnobInset)
                }
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : DesignTokens.Surface.disabledControlOpacity)
        .clipShape(Capsule())
        .enchronHoverContentShape(Capsule())
        .enchronHoverEffect(.automatic, isEnabled: isEnabled)
        .padding(.vertical, vInset).padding(.horizontal, hInset)
        .contentShape(Capsule())
        .enchronHoverContentShape(Capsule(), insets: EdgeInsets(top: vInset, leading: hInset, bottom: vInset, trailing: hInset))
    }
}

public struct GlassSliderRail: View {
    let trackWidth, trackHeight, knobSize, knobOffsetX, litCenterX, litWidth: CGFloat
    let litVisible, isDragging: Bool

    public init(
        trackWidth: CGFloat, trackHeight: CGFloat, knobSize: CGFloat, knobOffsetX: CGFloat,
        litCenterX: CGFloat, litWidth: CGFloat, litVisible: Bool, isDragging: Bool
    ) {
        self.trackWidth = trackWidth; self.trackHeight = trackHeight; self.knobSize = knobSize
        self.knobOffsetX = knobOffsetX; self.litCenterX = litCenterX; self.litWidth = litWidth
        self.litVisible = litVisible; self.isDragging = isDragging
    }

    public var body: some View {
        Capsule().fill(.thickMaterial).frame(width: trackWidth, height: trackHeight)
            .overlay(alignment: .center) {
                Capsule().fill(DesignTokens.Theme.accent)
                    .frame(width: max(litWidth, 0), height: trackHeight).offset(x: litCenterX).opacity(litVisible ? 1 : 0)
            }
            .overlay(alignment: .center) {
                Circle().fill(.white).frame(width: knobSize, height: knobSize)
                    .scaleEffect(isDragging ? DesignTokens.PressFeedback.control.pressedScale : 1.0).offset(x: knobOffsetX)
            }
            .clipShape(Capsule())
            .enchronHoverContentShape(Capsule())
            .enchronHoverEffect(.highlight)
    }
}

struct RangeSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var accessibilityLabel = "Range slider"
    var accessibilityValue = ""
    var accessibilityIdentifier = "DesignSystem-RangeSlider"
    var trackWidth: CGFloat = 450

    @State private var isDragging = false
    @State private var pressTrigger = 0
    @State private var releaseTrigger = 0

    private let trackHeight = DesignTokens.Interactive.toggleTrackHeight
    private let knobSize = DesignTokens.Interactive.toggleKnobSize
    private var span: Double { let w = range.upperBound - range.lowerBound; return w > 0 ? w : 1 }
    private var normalized: CGFloat { CGFloat((value - range.lowerBound) / span) }

    var body: some View {
        let travel = trackWidth - knobSize
        let knobOffsetX = -travel / 2 + normalized * travel
        let leftEdge = -trackWidth / 2
        let rightEdge = knobOffsetX + trackHeight / 2
        GlassSliderRail(
            trackWidth: trackWidth, trackHeight: trackHeight, knobSize: knobSize, knobOffsetX: knobOffsetX,
            litCenterX: (leftEdge + rightEdge) / 2, litWidth: rightEdge - leftEdge, litVisible: normalized > 0.001, isDragging: isDragging
        )
        .frame(width: trackWidth, height: trackHeight)
        .gesture(DragGesture(minimumDistance: 0).onChanged { gesture in
            if !isDragging {
                pressTrigger += 1
                withAnimation(DesignTokens.PressFeedback.control.pressAnimation) { isDragging = true }
            }
            let proposed = min(max((gesture.location.x - knobSize / 2) / max(trackWidth - knobSize, 1), 0), 1)
            value = range.lowerBound + Double(proposed) * span
        }.onEnded { _ in
            releaseTrigger += 1
            withAnimation(DesignTokens.PressFeedback.control.releaseAnimation) { isDragging = false }
        })
        .accessibilityElement()
        .accessibilityIdentifier(accessibilityIdentifier)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(accessibilityValue)
        .accessibilityAdjustableAction { direction in
            let step = span / 100
            switch direction {
            case .increment: value = min(max(value + step, range.lowerBound), range.upperBound)
            case .decrement: value = min(max(value - step, range.lowerBound), range.upperBound)
            @unknown default: break
            }
        }
        .enchronPressSensoryFeedback(.slider, trigger: pressTrigger)
        .enchronPressSensoryFeedback(.sliderRelease, trigger: releaseTrigger)
    }
}

public extension View {
    func enchronDetentSensoryFeedback<Value: Comparable & Equatable>(value: Value, lowerBound: Value, upperBound: Value) -> some View {
        sensoryFeedback(trigger: value) { old, new in
            if new == old { return nil }
            if new == lowerBound { return .selection(.minimum) }
            if new == upperBound { return .selection(.maximum) }
            return new > old ? .increase : .decrease
        }
    }
}
