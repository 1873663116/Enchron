import SwiftUI

public enum EnchronHoverStyle {
    case automatic, lift, highlight

    var systemEffect: HoverEffect {
        switch self {
        case .automatic: .automatic
        case .lift: .lift
        case .highlight: .highlight
        }
    }
}

public struct EnchronHoverGroup {
    public enum Behavior { case activatesGroup, followsGroup, ignoresGroup, preservesGroup }
    let systemValue: HoverEffectGroup

    public init(id: String? = nil, in namespace: Namespace.ID, behavior: Behavior = .activatesGroup) {
        let systemBehavior: HoverEffectGroup.Behavior = switch behavior {
        case .activatesGroup: .activatesGroup
        case .followsGroup: .followsGroup
        case .ignoresGroup: .ignoresGroup
        case .preservesGroup: .preservesGroup
        }
        systemValue = HoverEffectGroup(id: id, in: namespace, behavior: systemBehavior)
    }
}

public struct EnchronHoverRegion<Base: Shape>: Shape {
    let base: Base
    let insets: EdgeInsets
    public init(_ base: Base, insets: EdgeInsets) { self.base = base; self.insets = insets }

    public func path(in rect: CGRect) -> Path {
        base.path(in: CGRect(
            x: rect.minX + insets.leading, y: rect.minY + insets.top,
            width: max(rect.width - insets.leading - insets.trailing, 0),
            height: max(rect.height - insets.top - insets.bottom, 0)
        ))
    }
}

public extension View {
    func enchronGlassBackground<S: InsettableShape>(in shape: S, displayMode: GlassBackgroundDisplayMode = .always) -> some View {
        glassBackgroundEffect(in: shape, displayMode: displayMode)
    }

    func enchronWindowGlassBackground(_ displayMode: GlassBackgroundDisplayMode) -> some View {
        glassBackgroundEffect(displayMode: displayMode)
    }

    func enchronHoverContentShape<S: Shape>(_ shape: S) -> some View { contentShape(.hoverEffect, shape) }

    @ViewBuilder
    func enchronHoverContentShape<S: InsettableShape>(_ shape: S, insets: EdgeInsets) -> some View {
        if insets.top == insets.leading && insets.leading == insets.bottom && insets.bottom == insets.trailing {
            clipShape(shape.inset(by: insets.top))
                .contentShape(.interaction, shape)
                .contentShape(.hoverEffect, shape.inset(by: insets.top))
        } else {
            let visual = EnchronHoverRegion(shape, insets: insets)
            clipShape(visual).contentShape(.interaction, shape).contentShape(.hoverEffect, visual)
        }
    }

    func enchronHoverTarget<Visual: Shape, Interaction: Shape>(visual: Visual, interaction: Interaction, insets: EdgeInsets) -> some View {
        let hover = EnchronHoverRegion(visual, insets: insets)
        return self
            .padding(insets)
            .clipShape(hover)
            .contentShape(.interaction, interaction)
            .contentShape(.hoverEffect, hover)
            .enchronHoverEffect(.highlight)
    }

    func enchronHoverEffect(_ style: EnchronHoverStyle = .automatic, in group: EnchronHoverGroup? = nil, isEnabled: Bool = true) -> some View {
        hoverEffect(style.systemEffect, in: group?.systemValue, isEnabled: isEnabled)
    }

    func enchronHoverScale(active activeScale: CGFloat, inactive inactiveScale: CGFloat = 1, in group: EnchronHoverGroup? = nil) -> some View {
        hoverEffect(in: group?.systemValue) { effect, isActive, _ in effect.scaleEffect(isActive ? activeScale : inactiveScale) }
    }

    @ViewBuilder
    func enchronHoverOpacity(active activeOpacity: Double, inactive inactiveOpacity: Double, in group: EnchronHoverGroup? = nil, forcedActive: Bool = false, animation: Animation? = nil) -> some View {
        if let animation {
            hoverEffect(in: group?.systemValue) { effect, isActive, _ in effect.animation(animation) { $0.opacity(isActive || forcedActive ? activeOpacity : inactiveOpacity) } }
        } else {
            hoverEffect(in: group?.systemValue) { effect, isActive, _ in effect.opacity(isActive || forcedActive ? activeOpacity : inactiveOpacity) }
        }
    }

    @ViewBuilder
    func enchronHoverOffset(activeY: CGFloat, inactiveY: CGFloat = 0, in group: EnchronHoverGroup? = nil, forcedActive: Bool = false, animation: Animation? = nil) -> some View {
        if let animation {
            hoverEffect(in: group?.systemValue) { effect, isActive, _ in effect.animation(animation) { $0.offset(y: isActive || forcedActive ? activeY : inactiveY) } }
        } else {
            hoverEffect(in: group?.systemValue) { effect, isActive, _ in effect.offset(y: isActive || forcedActive ? activeY : inactiveY) }
        }
    }

    func enchronHoverActivation(in group: EnchronHoverGroup?) -> some View { hoverEffect(in: group?.systemValue) { effect, _, _ in effect } }
    func enchronHoverEffectDisabled(_ disabled: Bool = true) -> some View { hoverEffectDisabled(disabled) }
    func enchronSpatialOffset(z: CGFloat) -> some View { offset(z: z) }
    func enchronSpatialFrame(depth: CGFloat) -> some View { frame(depth: depth) }
    func enchronScreenAppearance() -> some View { modifier(EnchronScreenAppearance()) }
    func enchronLiteralTextInput() -> some View { textInputAutocapitalization(.never).autocorrectionDisabled() }
}

private struct EnchronScreenAppearance: ViewModifier {
    @State private var hasAppeared = false
    func body(content: Content) -> some View {
        content
            .opacity(hasAppeared ? 1 : 0)
            .onAppear { withAnimation(DesignTokens.AnimationToken.controlsTransition) { hasAppeared = true } }
            .onDisappear { hasAppeared = false }
    }
}
