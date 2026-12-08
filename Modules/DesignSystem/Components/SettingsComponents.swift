import SwiftUI

public struct GlassCapsuleIconLabelButton: View {
    let title: String
    let systemName: String
    let accessibilityLabel: String
    var action: () -> Void
    var accessibilityIdentifier: String?

    public init(
        title: String, systemName: String, accessibilityLabel: String,
        action: @escaping () -> Void = {}, accessibilityIdentifier: String? = nil
    ) {
        self.title = title; self.systemName = systemName; self.accessibilityLabel = accessibilityLabel
        self.action = action; self.accessibilityIdentifier = accessibilityIdentifier
    }

    public var body: some View {
        let vInset = (DesignTokens.Interactive.large - DesignTokens.Interactive.regular) / 2
        Button(action: action) {
            ButtonIconLabel(title: title, systemName: systemName)
                .foregroundStyle(.white)
                .padding(.horizontal, DesignTokens.Spacing.md)
                .frame(minWidth: DesignTokens.Interactive.regular * 2, minHeight: DesignTokens.Interactive.regular)
                .clipShape(Capsule())
                .enchronButtonSurface(in: Capsule())
                .enchronHoverContentShape(Capsule())
                .enchronHoverEffect(.automatic)
        }
        .buttonStyle(EnchronPressFeedbackButtonStyle(.control))
        .padding(.vertical, vInset)
        .contentShape(Capsule())
        .enchronHoverContentShape(Capsule(), insets: EdgeInsets(top: vInset, leading: 0, bottom: vInset, trailing: 0))
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier(accessibilityIdentifier ?? "DesignSystem-button-\(title)")
    }
}

public struct CircleIconLabel: View {
    @Environment(\.isEnabled) private var isEnabled

    let systemName: String
    let accessibilityLabel: String
    var iconColor: Color = .white
    var visualSize: CGFloat = DesignTokens.Interactive.regular
    var iconTier: ButtonIconTier = .standard
    var accessibilityIdentifier: String?
    var symbolContentTransition: ContentTransition = .identity

    public init(
        systemName: String, accessibilityLabel: String, iconColor: Color = .white,
        visualSize: CGFloat = DesignTokens.Interactive.regular, iconTier: ButtonIconTier = .standard,
        accessibilityIdentifier: String? = nil, symbolContentTransition: ContentTransition = .identity
    ) {
        self.systemName = systemName; self.accessibilityLabel = accessibilityLabel; self.iconColor = iconColor
        self.visualSize = visualSize; self.iconTier = iconTier; self.accessibilityIdentifier = accessibilityIdentifier
        self.symbolContentTransition = symbolContentTransition
    }

    public var body: some View {
        ButtonSymbol(systemName: systemName, tier: iconTier)
            .contentTransition(symbolContentTransition)
            .foregroundStyle(iconColor)
            .frame(width: visualSize, height: visualSize)
            .clipShape(Circle())
            .enchronButtonSurface(in: Circle())
            .enchronHoverContentShape(Circle())
            .enchronHoverEffect(.automatic)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityIdentifier(accessibilityIdentifier ?? "DesignSystem-label-\(systemName)")
            .opacity(isEnabled ? 1 : DesignTokens.Surface.disabledIconOpacity)
    }
}

public struct CircleIconButton: View {
    let systemName: String
    let accessibilityLabel: String
    var action: () -> Void = {}
    var accessibilityIdentifier: String?
    var visualSize: CGFloat = DesignTokens.Interactive.regular
    var targetSize: CGFloat = DesignTokens.Interactive.large
    var iconTier: ButtonIconTier = .standard
    private let fallbackIdentifier: String?
    private let iconExpansion: Bool?

    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.accessibilityPrefersCrossFadeTransitions) private var accessibilityPrefersCrossFadeTransitions

    public init(
        systemName: String, accessibilityLabel: String, action: @escaping () -> Void = {},
        accessibilityIdentifier: String? = nil, visualSize: CGFloat = DesignTokens.Interactive.regular,
        targetSize: CGFloat = DesignTokens.Interactive.large, iconTier: ButtonIconTier = .standard
    ) {
        self.init(
            systemName: systemName, accessibilityLabel: accessibilityLabel, action: action,
            accessibilityIdentifier: accessibilityIdentifier, visualSize: visualSize, targetSize: targetSize,
            iconTier: iconTier, fallbackIdentifier: nil, iconExpansion: nil
        )
    }

    private init(
        systemName: String, accessibilityLabel: String, action: @escaping () -> Void,
        accessibilityIdentifier: String?, visualSize: CGFloat = DesignTokens.Interactive.regular,
        targetSize: CGFloat = DesignTokens.Interactive.large, iconTier: ButtonIconTier = .standard,
        fallbackIdentifier: String? = nil, iconExpansion: Bool? = nil
    ) {
        self.systemName = systemName; self.accessibilityLabel = accessibilityLabel; self.action = action
        self.accessibilityIdentifier = accessibilityIdentifier; self.visualSize = visualSize
        self.targetSize = targetSize; self.iconTier = iconTier
        self.fallbackIdentifier = fallbackIdentifier; self.iconExpansion = iconExpansion
    }

    private var symbolContentTransition: ContentTransition {
        if accessibilityReduceMotion { return .identity }
        return accessibilityPrefersCrossFadeTransitions ? .opacity : .symbolEffect(.replace)
    }

    private var symbolAnimation: Animation? {
        if accessibilityReduceMotion { return nil }
        return .easeInOut(duration: accessibilityPrefersCrossFadeTransitions ? 0.12 : 0.2)
    }

    public var body: some View {
        let inset = (targetSize - visualSize) / 2
        Button(action: action) {
            CircleIconLabel(
                systemName: systemName, accessibilityLabel: accessibilityLabel, visualSize: visualSize,
                iconTier: iconTier, symbolContentTransition: symbolContentTransition
            )
            .rotationEffect(.degrees(iconExpansion == true ? 360 : 0))
            .animation(iconExpansion == nil || accessibilityReduceMotion ? nil : DesignTokens.AnimationToken.symbolRotateSpin, value: iconExpansion)
            .animation(symbolAnimation, value: systemName)
            .accessibilityHidden(true)
            .frame(width: targetSize, height: targetSize)
            .contentShape(Circle())
        }
        .buttonStyle(EnchronPressFeedbackButtonStyle(.icon))
        .contentShape(Circle())
        .enchronHoverContentShape(Circle(), insets: EdgeInsets(top: inset, leading: inset, bottom: inset, trailing: inset))
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier(accessibilityIdentifier ?? fallbackIdentifier ?? "DesignSystem-button-\(systemName)")
    }

    public static func back(accessibilityLabel: String = "Back", action: @escaping () -> Void = {}, accessibilityIdentifier: String? = nil) -> CircleIconButton {
        CircleIconButton(systemName: "chevron.left", accessibilityLabel: accessibilityLabel, action: action, accessibilityIdentifier: accessibilityIdentifier)
    }

    public static func collapse(accessibilityLabel: String = "Collapse", action: @escaping () -> Void = {}, accessibilityIdentifier: String? = nil) -> CircleIconButton {
        CircleIconButton(systemName: "arrow.down.forward.and.arrow.up.backward", accessibilityLabel: accessibilityLabel, action: action, accessibilityIdentifier: accessibilityIdentifier)
    }

    public static func expansionSymbol(isExpanded: Bool) -> String {
        isExpanded ? "arrow.down.forward.and.arrow.up.backward" : "arrow.up.left.and.arrow.down.right"
    }

    public static func expandCollapse(isExpanded: Bool, accessibilityLabel: String, action: @escaping () -> Void = {}, accessibilityIdentifier: String? = nil) -> CircleIconButton {
        CircleIconButton(
            systemName: expansionSymbol(isExpanded: isExpanded), accessibilityLabel: accessibilityLabel, action: action,
            accessibilityIdentifier: accessibilityIdentifier, fallbackIdentifier: "DesignSystem-button-expand-collapse"
        )
    }

    public static func settings(isExpanded: Bool = false, accessibilityLabel: String = "Settings", action: @escaping () -> Void = {}, accessibilityIdentifier: String? = nil) -> CircleIconButton {
        CircleIconButton(
            systemName: "gear", accessibilityLabel: accessibilityLabel, action: action,
            accessibilityIdentifier: accessibilityIdentifier, iconExpansion: isExpanded
        )
    }

    public static func collapseVertically(accessibilityLabel: String = "Collapse Vertically", action: @escaping () -> Void = {}, accessibilityIdentifier: String? = nil) -> CircleIconButton {
        CircleIconButton(systemName: "rectangle.arrowtriangle.2.inward", accessibilityLabel: accessibilityLabel, action: action, accessibilityIdentifier: accessibilityIdentifier)
    }

    public static func close(accessibilityLabel: String = "Close", action: @escaping () -> Void = {}, accessibilityIdentifier: String? = nil) -> CircleIconButton {
        CircleIconButton(systemName: "xmark", accessibilityLabel: accessibilityLabel, action: action, accessibilityIdentifier: accessibilityIdentifier)
    }
}

public struct CircleIconMenu<Content: View>: View {
    let systemName: String
    let accessibilityLabel: String
    var accessibilityIdentifier: String?
    var visualSize: CGFloat = DesignTokens.Interactive.regular
    var targetSize: CGFloat = DesignTokens.Interactive.large
    var iconTier: ButtonIconTier = .standard
    var iconColor: Color = .white
    var onOpen: (@MainActor () -> Void)?
    @ViewBuilder var content: () -> Content

    public init(
        systemName: String, accessibilityLabel: String, accessibilityIdentifier: String? = nil,
        visualSize: CGFloat = DesignTokens.Interactive.regular, targetSize: CGFloat = DesignTokens.Interactive.large,
        iconTier: ButtonIconTier = .standard, iconColor: Color = .white, @ViewBuilder content: @escaping () -> Content
    ) {
        self.systemName = systemName; self.accessibilityLabel = accessibilityLabel
        self.accessibilityIdentifier = accessibilityIdentifier; self.visualSize = visualSize
        self.targetSize = targetSize; self.iconTier = iconTier; self.iconColor = iconColor; self.content = content
    }

    public func onOpen(_ action: @escaping @MainActor () -> Void) -> CircleIconMenu {
        var copy = self
        copy.onOpen = action
        return copy
    }

    public var body: some View {
        let inset = (targetSize - visualSize) / 2
        Menu {
            content().onAppear { onOpen?() }
        } label: {
            CircleIconLabel(
                systemName: systemName, accessibilityLabel: accessibilityLabel, iconColor: iconColor,
                visualSize: visualSize, iconTier: iconTier, accessibilityIdentifier: accessibilityIdentifier
            )
            .accessibilityHidden(true)
            .frame(width: targetSize, height: targetSize)
            .contentShape(Circle())
        }
        .simultaneousGesture(TapGesture().onEnded { onOpen?() })
        .buttonStyle(EnchronPressFeedbackButtonStyle.menuIcon())
        .contentShape(Circle())
        .enchronHoverContentShape(Circle(), insets: EdgeInsets(top: inset, leading: inset, bottom: inset, trailing: inset))
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier(accessibilityIdentifier ?? "DesignSystem-menu-\(systemName)")
    }
}

public extension View {
    func enchronDestructiveConfirmation(
        _ title: String, message: String, confirmTitle: String, isPresented: Binding<Bool>, onConfirm: @escaping () -> Void
    ) -> some View {
        alert(title, isPresented: isPresented) {
            Button(confirmTitle, role: .destructive, action: onConfirm).accessibilityIdentifier("DesignSystem-destructiveConfirmation-confirm")
            Button("Cancel", role: .cancel) {}.accessibilityIdentifier("DesignSystem-destructiveConfirmation-cancel")
        } message: { Text(message) }
    }

    func enchronErrorDialog(
        _ title: String, message: String, primaryTitle: String, secondaryTitle: String, isPresented: Binding<Bool>,
        identifierPrefix: String = "DesignSystem-errorDialog", onPrimary: @escaping () -> Void = {}, onSecondary: @escaping () -> Void = {}
    ) -> some View {
        alert(title, isPresented: isPresented) {
            Button(primaryTitle, action: onPrimary).accessibilityIdentifier("\(identifierPrefix)-primary")
            Button(secondaryTitle, role: .cancel, action: onSecondary).accessibilityIdentifier("\(identifierPrefix)-secondary")
        } message: { Text(message) }
    }

    func enchronListGroupSurface<S: InsettableShape>(in shape: S, material: Material = .regular) -> some View {
        background(material, in: shape)
            .clipShape(shape)
            .overlay { shape.stroke(DesignTokens.Surface.chromeBorder, lineWidth: DesignTokens.Stroke.subtle) }
    }

    func enchronListGroupSurface(
        cornerRadius: CGFloat = DesignTokens.Radius.element,
        material: Material = .regular
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return enchronListGroupSurface(in: shape, material: material)
    }
}

public struct SettingListGroup: View {
    public enum ActionRole { case normal, destructive }

    public struct MenuOption: Identifiable {
        public let id: String
        public let title: String
        public var role: ButtonRole?
        public var action: () -> Void

        public init(_ title: String, id: String? = nil, role: ButtonRole? = nil, action: @escaping () -> Void = {}) {
            self.id = id ?? title; self.title = title; self.role = role; self.action = action
        }
    }

    public enum Accessory {
        case none, automatic
        case disclosure(isExpanded: Binding<Bool>)
        case menu(title: String, options: [MenuOption], role: ActionRole = .normal)
        case action(title: String, feedback: String?, systemName: String?, role: ActionRole, action: () -> Void)
        case boundToggle(isOn: Binding<Bool>, isEnabled: Bool, marker: String?)
        case value(String)
        case valueAction(value: String, actionTitle: String, feedback: String?, action: () -> Void)
    }

    public enum EmbeddedControl {
        case detentedSlider(selectedIndex: Binding<Int>, detentCount: Int, valueText: String, accessibilityLabel: String, isEnabled: Bool = true)
        case numberFields(fields: [NumberField])
    }

    public struct NumberField: Identifiable {
        public let id, title: String
        public let text: Binding<String>
        public let suffix, message: String?

        public init(id: String, title: String, text: Binding<String>, suffix: String? = nil, message: String? = nil) {
            self.id = id; self.title = title; self.text = text; self.suffix = suffix; self.message = message
        }
    }

    public struct KeyValue: Identifiable {
        public let key, value: String
        public var id: String { "\(key)-\(value)" }
        public init(key: String, value: String) { self.key = key; self.value = value }
    }

    public struct Item: Identifiable {
        public let id, title: String
        public let systemName: String?
        public var supportingText: String?
        public var supportingTextLineLimit: Int? = 1
        public var detail: String?
        public var keyValueDetail: [KeyValue]?
        public var accessory: Accessory = .automatic
        public var embeddedControl: EmbeddedControl?
        public var imageName: String?
        public var action: () -> Void = {}

        public init(
            id: String? = nil, title: String, systemName: String? = nil, imageName: String? = nil,
            supportingText: String? = nil, supportingTextLineLimit: Int? = 1, detail: String? = nil,
            keyValueDetail: [KeyValue]? = nil, accessory: Accessory = .automatic,
            embeddedControl: EmbeddedControl? = nil, action: @escaping () -> Void = {}
        ) {
            self.id = id ?? "\(systemName ?? "plain")-\(title)"; self.title = title; self.systemName = systemName
            self.supportingText = supportingText; self.supportingTextLineLimit = supportingTextLineLimit
            self.detail = detail; self.keyValueDetail = keyValueDetail; self.accessory = accessory
            self.embeddedControl = embeddedControl; self.imageName = imageName; self.action = action
        }
    }

    public var accessibilityIdentifier: String = "DesignSystem-SettingListGroup"
    let items: [Item]
    let keyValueDetail: [KeyValue]
    @Namespace private var hoverNamespace

    public init(accessibilityIdentifier: String = "DesignSystem-SettingListGroup", items: [Item], keyValueDetail: [KeyValue] = []) {
        self.accessibilityIdentifier = accessibilityIdentifier; self.items = items; self.keyValueDetail = keyValueDetail
    }

    public var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                SettingListGroupRow(item: item, cornerRadius: DesignTokens.Radius.element, index: index, count: items.count, hoverNamespace: hoverNamespace)
            }
            if !keyValueDetail.isEmpty {
                SettingListKeyValueDetail(rows: keyValueDetail, singleLine: true).padding(.top, DesignTokens.Spacing.xs)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .enchronListGroupSurface(cornerRadius: DesignTokens.Radius.element)
        .contentShape(DesignTokens.ShapeToken.element)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(accessibilityIdentifier)
    }
}

public struct ListGroupRowShell<Content: View>: View {
    let index, count: Int
    let cornerRadius: CGFloat
    var hoverNamespace: Namespace.ID?
    var showsHighlight = true
    var isInteractive = true
    var accessibilityLabel = ""
    var accessibilityValue = ""
    var action: () -> Void = {}
    @ViewBuilder var content: (_ rowHoverGroup: EnchronHoverGroup?) -> Content

    private var highlightShape: UnevenRoundedRectangle {
        let top = index == 0 ? cornerRadius : 0
        let bottom = index == count - 1 ? cornerRadius : 0
        return UnevenRoundedRectangle(
            topLeadingRadius: top, bottomLeadingRadius: bottom,
            bottomTrailingRadius: bottom, topTrailingRadius: top, style: .continuous
        )
    }

    private func rowGroup(_ rowIndex: Int, _ behavior: EnchronHoverGroup.Behavior) -> EnchronHoverGroup? {
        hoverNamespace.map { EnchronHoverGroup(id: "listGroupRow\(rowIndex)", in: $0, behavior: behavior) }
    }

    public init(
        index: Int, count: Int, cornerRadius: CGFloat, hoverNamespace: Namespace.ID? = nil,
        showsHighlight: Bool = true, isInteractive: Bool = true, accessibilityLabel: String = "",
        accessibilityValue: String = "", action: @escaping () -> Void = {},
        @ViewBuilder content: @escaping (_ rowHoverGroup: EnchronHoverGroup?) -> Content
    ) {
        self.index = index; self.count = count; self.cornerRadius = cornerRadius; self.hoverNamespace = hoverNamespace
        self.showsHighlight = showsHighlight; self.isInteractive = isInteractive
        self.accessibilityLabel = accessibilityLabel; self.accessibilityValue = accessibilityValue
        self.action = action; self.content = content
    }

    @ViewBuilder
    public var body: some View {
        if isInteractive {
            Button(action: action) { surface }
                .buttonStyle(.plain)
                .accessibilityLabel(accessibilityLabel)
                .accessibilityValue(accessibilityValue)
        } else if accessibilityValue.isEmpty {
            surface.accessibilityElement(children: .contain).accessibilityLabel(accessibilityLabel)
        } else {
            surface.accessibilityElement(children: .contain).accessibilityLabel(accessibilityLabel).accessibilityValue(accessibilityValue)
        }
    }

    @ViewBuilder
    private var surface: some View {
        let followGroup = rowGroup(index, .followsGroup)
        if showsHighlight {
            content(followGroup)
                .enchronHoverContentShape(highlightShape)
                .contentShape(.interaction, highlightShape)
                .enchronHoverEffect(.highlight)
                .enchronHoverScale(active: 1.006)
                .enchronHoverActivation(in: rowGroup(index, .activatesGroup))
                .background(alignment: .bottom) { divider }
        } else {
            content(followGroup).background(alignment: .bottom) { divider }
        }
    }

    @ViewBuilder
    private var divider: some View {
        if index < count - 1 {
            SettingListGroupDivider()
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .enchronHoverOpacity(active: 0, inactive: 1, in: rowGroup(index, .followsGroup))
                .enchronHoverOpacity(active: 0, inactive: 1, in: rowGroup(index + 1, .followsGroup))
        }
    }
}

private struct SettingListGroupRow: View {
    let item: SettingListGroup.Item
    let cornerRadius: CGFloat
    let index, count: Int
    var hoverNamespace: Namespace.ID?

    @State private var isExpanded = false
    @State private var selectedMenuTitle: String?
    @State private var feedbackTitle: String?
    @State private var feedbackResetID = UUID()

    private var isExpandable: Bool { item.detail != nil || item.keyValueDetail != nil }
    private var isEmbeddedOnly: Bool {
        guard item.embeddedControl != nil, case .none = item.accessory else { return false }
        return true
    }
    private var rowActivationGroup: EnchronHoverGroup? {
        hoverNamespace.map { EnchronHoverGroup(id: "listGroupRow\(index)", in: $0, behavior: .activatesGroup) }
    }
    private var usesWholeRowButton: Bool {
        switch item.accessory {
        case .automatic, .disclosure: true
        default: false
        }
    }

    var body: some View {
        ListGroupRowShell(
            index: index, count: count, cornerRadius: cornerRadius, hoverNamespace: hoverNamespace,
            showsHighlight: true, isInteractive: usesWholeRowButton,
            accessibilityLabel: item.title, accessibilityValue: rowAccessibilityValue, action: handleTap
        ) { _ in rowSurfaceContent }
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: .debugMenuSelection)) { notification in
            guard let request = notification.object as? DebugMenuSelectionRequest,
                  let family = DebugMenuSelectionFamily(rawValue: item.id),
                  case .menu(let currentTitle, let options, _) = item.accessory else { return }
            request.handle(
                host: .settings, family: family,
                items: options.map { option in
                    DebugMenuSelectionItem(
                        id: option.id, title: option.title,
                        isSelected: (selectedMenuTitle ?? currentTitle) == option.title,
                        select: {
                            selectedMenuTitle = option.title
                            option.action()
                        }
                    )
                }
            )
        }
        #endif
    }

    private var rowAccessibilityValue: String {
        if case .disclosure(let expanded) = item.accessory {
            return expanded.wrappedValue ? String(localized: "Expanded") : String(localized: "Collapsed")
        }
        guard isExpandable else { return "" }
        guard isExpanded else { return "Collapsed" }
        if let rows = item.keyValueDetail {
            return "Expanded, \(rows.map { "\($0.key): \($0.value)" }.joined(separator: ", "))"
        }
        return item.detail.map { "Expanded, \($0)" } ?? "Expanded"
    }

    private var rowSurfaceContent: some View {
        let expansionTransition = AnyTransition.asymmetric(
            insertion: .scale(scale: 0.96, anchor: .top).combined(with: .opacity).combined(with: .move(edge: .top)),
            removal: .opacity
        )
        return VStack(spacing: 0) {
            if isEmbeddedOnly {
                if let control = item.embeddedControl {
                    embeddedControlView(control).padding(.vertical, DesignTokens.Spacing.lg)
                }
            } else {
                rowContent
                if isExpanded {
                    if let rows = item.keyValueDetail {
                        SettingListKeyValueDetail(rows: rows).transition(expansionTransition)
                    } else if let detail = item.detail {
                        Text(detail)
                            .font(DesignTokens.Typography.sectionHeader)
                            .foregroundStyle(DesignTokens.Surface.supportingText)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, DesignTokens.Spacing.lg)
                            .padding(.bottom, DesignTokens.Spacing.md)
                            .transition(expansionTransition)
                    }
                }
                if let control = item.embeddedControl {
                    embeddedControlView(control)
                        .padding(.horizontal, DesignTokens.Spacing.lg)
                        .padding(.bottom, DesignTokens.Spacing.md)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .animation(DesignTokens.AnimationToken.selection, value: isExpanded)
    }

    private var rowContent: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            if let imageName = item.imageName {
                Image(imageName).renderingMode(.template).resizable().scaledToFit()
                    .foregroundStyle(DesignTokens.Surface.accessoryText)
                    .frame(width: DesignTokens.Interactive.mini, height: DesignTokens.Interactive.mini)
                    .frame(width: DesignTokens.Interactive.compact)
            } else if let systemName = item.systemName {
                Image(systemName: systemName)
                    .font(DesignTokens.SymbolSize.selectionHeaderIcon)
                    .foregroundStyle(DesignTokens.Surface.accessoryText)
                    .frame(width: DesignTokens.Interactive.compact)
            }
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                Text(LocalizedStringKey(item.title))
                    .font(DesignTokens.Typography.selectionHeader)
                    .foregroundStyle(DesignTokens.Surface.selectionHeaderText)
                if let supportingText = item.supportingText {
                    Text(supportingText)
                        .font(DesignTokens.Typography.metadata)
                        .foregroundStyle(DesignTokens.Surface.supportingText)
                        .lineLimit(item.supportingTextLineLimit)
                }
            }
            Spacer(minLength: DesignTokens.Spacing.lg)
            trailingAccessory.enchronHoverActivation(in: rowActivationGroup)
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .frame(maxWidth: .infinity, minHeight: DesignTokens.Interactive.rowHeight)
    }

    @ViewBuilder
    private var trailingAccessory: some View {
        let chipInset = (DesignTokens.Interactive.large - DesignTokens.Interactive.compact) / 2
        switch item.accessory {
        case .none: EmptyView()
        case .automatic:
            Image(systemName: "chevron.right").font(DesignTokens.Typography.metadata).foregroundStyle(.tertiary)
                .rotationEffect(isExpandable && isExpanded ? .degrees(90) : .zero)
        case .disclosure(let expanded):
            Image(systemName: "chevron.right").font(DesignTokens.Typography.metadata).foregroundStyle(.tertiary)
                .rotationEffect(.degrees(expanded.wrappedValue ? 90 : 0))
        case .menu(let title, let options, let role):
            Menu {
                if options.isEmpty {
                    Text("No Options")
                } else {
                    ForEach(options) { option in
                        MenuSelectionRow(
                            option.title, isSelected: (selectedMenuTitle ?? title) == option.title,
                            identifier: "Settings-menuOption-\(item.id)-\(option.id)"
                        ) { selectedMenuTitle = option.title; option.action() }
                    }
                }
            } label: {
                SettingListActionChip(title: selectedMenuTitle ?? title, systemName: "chevron.up.chevron.down", role: role)
            }
            .buttonStyle(.plain)
            .frame(minHeight: DesignTokens.Interactive.large)
            .enchronHoverContentShape(Capsule(), insets: EdgeInsets(top: chipInset, leading: 0, bottom: chipInset, trailing: 0))
            .contentShape(Capsule())
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(title)
            .accessibilityIdentifier("Settings-menu-\(item.id)")
        case .action(let title, let feedback, let systemName, let role, let action):
            SettingListAccessoryButton(accessibilityLabel: title) {
                action(); showFeedback(feedback)
            } label: {
                SettingListActionChip(title: feedbackTitle ?? title, systemName: feedbackTitle == nil ? systemName : "checkmark", role: role)
            }
            .accessibilityIdentifier("Settings-action-\(item.id)")
        case .boundToggle(let isOn, let isEnabled, let marker):
            HStack(spacing: DesignTokens.Spacing.xs) {
                if let marker {
                    Text(marker).font(DesignTokens.Typography.sectionHeader).foregroundStyle(DesignTokens.Surface.supportingText)
                }
                BoundGlassToggle(isOn: isOn, isEnabled: isEnabled)
                    .accessibilityLabel(item.title)
                    .accessibilityIdentifier("Settings-toggle-\(item.id)")
            }
        case .value(let text):
            Text(text).font(DesignTokens.Typography.sectionHeader).foregroundStyle(DesignTokens.Surface.accessoryText).lineLimit(1)
        case .valueAction(let value, let actionTitle, let feedback, let action):
            HStack(spacing: DesignTokens.Spacing.xs) {
                Text(value).font(DesignTokens.Typography.sectionHeader).foregroundStyle(DesignTokens.Surface.accessoryText).lineLimit(1)
                SettingListAccessoryButton(accessibilityLabel: actionTitle) {
                    action(); showFeedback(feedback)
                } label: {
                    SettingListActionChip(title: feedbackTitle ?? actionTitle, systemName: feedbackTitle == nil ? nil : "checkmark")
                }
                .accessibilityIdentifier("Settings-action-\(item.id)")
            }
        }
    }

    @ViewBuilder
    private func embeddedControlView(_ control: SettingListGroup.EmbeddedControl) -> some View {
        switch control {
        case .detentedSlider(let selectedIndex, let detentCount, let valueText, let accessibilityLabel, let isEnabled):
            SettingListDetentedSliderRow(
                selectedIndex: selectedIndex, detentCount: detentCount, valueText: valueText,
                accessibilityLabel: accessibilityLabel, isEnabled: isEnabled
            )
        case .numberFields(let fields):
            SettingListNumberFieldsRow(fields: fields)
        }
    }

    private func handleTap() {
        if case .disclosure(let expanded) = item.accessory {
            withAnimation(DesignTokens.AnimationToken.selection) { expanded.wrappedValue.toggle() }
            return
        }
        guard isExpandable else { item.action(); return }
        withAnimation(DesignTokens.AnimationToken.selection) { isExpanded.toggle() }
    }

    private func showFeedback(_ feedback: String?) {
        guard let feedback else { return }
        let resetID = UUID()
        feedbackResetID = resetID
        withAnimation(DesignTokens.AnimationToken.selection) { feedbackTitle = feedback }
        Task {
            try? await Task.sleep(for: .milliseconds(1200))
            await MainActor.run {
                guard feedbackResetID == resetID else { return }
                withAnimation(DesignTokens.AnimationToken.selection) { feedbackTitle = nil }
            }
        }
    }
}

private struct SettingListKeyValueDetail: View {
    let rows: [SettingListGroup.KeyValue]
    var singleLine = false

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: DesignTokens.Spacing.md, verticalSpacing: DesignTokens.Spacing.xs) {
            ForEach(rows) { row in
                GridRow(alignment: .firstTextBaseline) {
                    Text(row.key).foregroundStyle(DesignTokens.Surface.supportingText)
                        .frame(minWidth: DesignTokens.Layout.settingsValueColumnWidth, alignment: .leading)
                    Text(row.value).foregroundStyle(DesignTokens.Surface.accessoryText)
                }
                .lineLimit(singleLine ? 1 : nil)
                .minimumScaleFactor(singleLine ? 0.75 : 1)
            }
        }
        .font(DesignTokens.Typography.sectionHeader)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.bottom, DesignTokens.Spacing.md)
    }
}

public struct SettingListGroupDivider: View {
    public init() {}
    public var body: some View {
        Rectangle().fill(DesignTokens.Surface.divider).frame(height: DesignTokens.Stroke.regular).accessibilityHidden(true)
    }
}

private struct SettingListDetentedSliderRow: View {
    @Binding var selectedIndex: Int
    let detentCount: Int
    let valueText: String
    let accessibilityLabel: String
    var isEnabled = true
    @Namespace private var hoverNamespace
    @State private var rowWidth: CGFloat = 0

    var body: some View {
        RangeSlider(
            value: Binding(get: { Double(selectedIndex) }, set: { selectedIndex = Int($0.rounded()) }),
            range: 0...Double(max(detentCount - 1, 1)),
            accessibilityLabel: accessibilityLabel, accessibilityValue: valueText,
            trackWidth: max(rowWidth - DesignTokens.Spacing.lg * 2, 200)
        )
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.bottom, DesignTokens.Spacing.md)
        .frame(maxWidth: .infinity)
        .opacity(isEnabled ? 1 : DesignTokens.Surface.disabledControlOpacity)
        .allowsHitTesting(isEnabled)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { rowWidth = $0 }
        .enchronHoverContentShape(DesignTokens.ShapeToken.element)
        .enchronHoverActivation(in: EnchronHoverGroup(id: "settingListDetentedSliderLabel", in: hoverNamespace, behavior: .activatesGroup))
    }
}

private struct SettingListNumberFieldsRow: View {
    let fields: [SettingListGroup.NumberField]

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            ForEach(fields) { field in
                HStack(spacing: DesignTokens.Spacing.md) {
                    Text(field.title).font(DesignTokens.Typography.metadata).foregroundStyle(DesignTokens.Surface.supportingText)
                    TextField("", text: field.text)
                        .textFieldStyle(.plain).keyboardType(.numberPad).multilineTextAlignment(.trailing)
                        .font(DesignTokens.Typography.selectionHeader).monospacedDigit()
                        .frame(width: DesignTokens.Layout.settingsValueColumnWidth)
                        .accessibilityLabel(field.title)
                        .accessibilityIdentifier("DesignSystem-numberField-\(field.id)")
                    if let suffix = field.suffix {
                        Text(suffix).font(DesignTokens.Typography.metadata).foregroundStyle(DesignTokens.Surface.supportingText)
                    }
                    Spacer(minLength: 0)
                }
                if let message = field.message {
                    Text(message).font(DesignTokens.Typography.metadata).foregroundStyle(DesignTokens.Surface.destructiveAction)
                        .accessibilityIdentifier("DesignSystem-numberField-\(field.id)-message")
                }
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.bottom, DesignTokens.Spacing.md)
    }
}

private struct SettingListActionChip: View {
    let title: String
    var systemName: String?
    var role: SettingListGroup.ActionRole = .normal

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            if let systemName { ButtonSymbol(systemName: systemName, tier: .label) }
            Text(LocalizedStringKey(title)).id(title).transition(.scale(scale: 0.92).combined(with: .opacity))
        }
        .font(DesignTokens.Typography.sectionHeader)
        .foregroundStyle(role == .destructive ? .red : DesignTokens.Surface.accessoryText)
        .lineLimit(1)
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .frame(minHeight: DesignTokens.Interactive.compact)
        .enchronButtonSurface(in: Capsule())
        .enchronHoverContentShape(Capsule())
        .enchronHoverEffect(.automatic)
        .contentShape(.interaction, Capsule())
        .animation(DesignTokens.AnimationToken.selection, value: title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
    }
}

private struct SettingListAccessoryButton<Label: View>: View {
    let accessibilityLabel: String
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        let inset = (DesignTokens.Interactive.large - DesignTokens.Interactive.compact) / 2
        Button(action: action) { label() }
            .buttonStyle(.plain)
            .frame(minHeight: DesignTokens.Interactive.large)
            .enchronHoverContentShape(Capsule(), insets: EdgeInsets(top: inset, leading: 0, bottom: inset, trailing: 0))
            .accessibilityLabel(accessibilityLabel)
    }
}
