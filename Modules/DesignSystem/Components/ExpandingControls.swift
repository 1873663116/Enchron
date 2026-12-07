import SwiftUI

public struct ExpandingControls<Primary: View, Secondary: View, Trailing: View>: View {
    private let primary: Primary
    private let secondary: Secondary
    private let trailing: Trailing

    public init(@ViewBuilder primary: () -> Primary, @ViewBuilder secondary: () -> Secondary, @ViewBuilder trailing: () -> Trailing) {
        self.primary = primary(); self.secondary = secondary(); self.trailing = trailing()
    }

    public var body: some View {
        HStack(spacing: DesignTokens.EnvironmentHome.controlsSpacing) { secondary; primary; trailing }
            .padding(DesignTokens.EnvironmentHome.controlsPadding)
            .enchronWindowGlassBackground(.always)
            .hoverEffect { effect, active, proxy in
                effect.animation(environmentCapsuleHoverAnimation(active: active)) {
                    $0.clipShape(.capsule.size(width: active ? proxy.size.width : proxy.size.height, height: proxy.size.height, anchor: .center))
                }
            }
            .frame(width: DesignTokens.EnvironmentHome.compactSize.width, height: DesignTokens.EnvironmentHome.compactSize.height)
    }
}

public enum EnvironmentMinimizeCuePhase: Equatable, Sendable { case idle, highlighted, pressed }

public struct WindowMinimizeCapsule: View {
    private let title, accessibilityLabel, accessibilityIdentifier: String
    private let cuePhase: EnvironmentMinimizeCuePhase
    private let action: () -> Void

    @Namespace private var hoverNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulseExpanded = false

    public init(
        title: String, accessibilityLabel: String, accessibilityIdentifier: String,
        cuePhase: EnvironmentMinimizeCuePhase, action: @escaping () -> Void
    ) {
        self.title = title; self.accessibilityLabel = accessibilityLabel
        self.accessibilityIdentifier = accessibilityIdentifier; self.cuePhase = cuePhase; self.action = action
    }

    private var hoverActivateGroup: EnchronHoverGroup { EnchronHoverGroup(in: hoverNamespace, behavior: .activatesGroup) }
    private var hoverFollowGroup: EnchronHoverGroup { EnchronHoverGroup(in: hoverNamespace, behavior: .followsGroup) }

    public var body: some View {
        let cueActive = cuePhase != .idle
        let cuePressed = cuePhase == .pressed
        let restingWidth = DesignTokens.EnvironmentHome.minimizeCapsuleWidth
        let capsuleHeight = DesignTokens.EnvironmentHome.minimizeCapsuleHeight
        Button(action: action) {
            ZStack {
                Capsule().fill(.ultraThickMaterial)
                Capsule()
                    .stroke(DesignTokens.Surface.chromeBorder, lineWidth: DesignTokens.Stroke.subtle)
                    .frame(width: restingWidth, height: capsuleHeight)
                    .hoverEffect(in: hoverFollowGroup.systemValue) { effect, active, _ in
                        let expanded = active && !cueActive
                        return effect.animation(environmentCapsuleHoverAnimation(active: expanded, reduceMotion: reduceMotion)) {
                            $0.opacity(expanded ? 0 : 1)
                        }
                    }
                HStack(spacing: DesignTokens.EnvironmentHome.minimizeExpandedSpacing) {
                    WindowChevronIcon(pointsUp: false)
                        .frame(width: DesignTokens.EnvironmentHome.minimizeChevronWidth, height: DesignTokens.EnvironmentHome.minimizeChevronHeight)
                        .hoverEffect(in: hoverFollowGroup.systemValue) { effect, active, _ in
                            let expanded = active && !cueActive
                            return effect.animation(environmentCapsuleHoverAnimation(active: expanded, reduceMotion: reduceMotion)) {
                                $0.offset(y: expanded || cuePressed ? DesignTokens.EnvironmentHome.minimizeChevronHoverOffsetY : 0)
                            }
                        }
                    Text(title).font(DesignTokens.Typography.badge.weight(.medium)).lineLimit(1)
                        .hoverEffect(in: hoverFollowGroup.systemValue) { effect, active, proxy in
                            let expanded = active && !cueActive
                            return effect.animation(environmentCapsuleHoverAnimation(active: expanded, reduceMotion: reduceMotion)) {
                                $0.offset(x: expanded ? 0 : DesignTokens.EnvironmentHome.minimizeLabelRestingOffsetX)
                                    .opacity(expanded ? 1 : 0)
                                    .clipShape(.rect.size(width: expanded ? proxy.size.width : 0, height: proxy.size.height, anchor: .leading))
                            }
                        }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, DesignTokens.EnvironmentHome.minimizeExpandedPaddingH)
                .hoverEffect(in: hoverFollowGroup.systemValue) { effect, active, proxy in
                    let expanded = active && !cueActive
                    let offset = proxy.size.width / 2 - DesignTokens.EnvironmentHome.minimizeExpandedPaddingH - DesignTokens.EnvironmentHome.minimizeChevronWidth / 2
                    return effect.animation(environmentCapsuleHoverAnimation(active: expanded, reduceMotion: reduceMotion)) {
                        $0.offset(x: expanded ? 0 : offset)
                    }
                }
            }
            .frame(minWidth: restingWidth, minHeight: capsuleHeight, maxHeight: capsuleHeight)
            .fixedSize(horizontal: true, vertical: true)
            .hoverEffect(in: hoverActivateGroup.systemValue) { effect, active, proxy in
                let expanded = active && !cueActive
                return effect.animation(environmentCapsuleHoverAnimation(active: expanded, reduceMotion: reduceMotion)) {
                    $0.clipShape(.capsule.size(width: expanded ? proxy.size.width : restingWidth, height: proxy.size.height, anchor: .center))
                }
            }
            .overlay {
                ZStack {
                    Capsule().fill(DesignTokens.EnvironmentHome.minimizeCueFill).opacity(cueActive ? 1 : 0)
                    Capsule()
                        .stroke(DesignTokens.EnvironmentHome.minimizeCueBorder, lineWidth: DesignTokens.EnvironmentHome.minimizeCueBorderWidth)
                        .shadow(color: DesignTokens.EnvironmentHome.minimizeCueGlow, radius: DesignTokens.EnvironmentHome.minimizeCueGlowRadius)
                        .opacity(cueActive ? 1 : 0)
                    Capsule()
                        .stroke(DesignTokens.EnvironmentHome.minimizeCuePulseBorder, lineWidth: DesignTokens.EnvironmentHome.minimizeCueBorderWidth)
                        .scaleEffect(pulseExpanded ? DesignTokens.EnvironmentHome.minimizeCuePulseEndScale : 1)
                        .opacity(cueActive && !pulseExpanded ? 1 : 0)
                }
                .frame(width: restingWidth, height: capsuleHeight)
                .allowsHitTesting(false)
            }
            .scaleEffect(cuePressed ? DesignTokens.EnvironmentHome.minimizeCuePressedScale : 1)
            .offset(y: cuePressed ? DesignTokens.EnvironmentHome.minimizeCuePressedOffsetY : 0)
            .contentShape(.interaction, Capsule())
        }
        .buttonStyle(EnchronPressFeedbackButtonStyle(.control))
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier(accessibilityIdentifier)
        .onChange(of: cueActive) { _, active in
            pulseExpanded = false
            if active { withAnimation(DesignTokens.AnimationToken.controlsTransition) { pulseExpanded = true } }
        }
    }
}

private func environmentCapsuleHoverAnimation(active: Bool, reduceMotion: Bool = false) -> Animation {
    reduceMotion ? .linear(duration: 0) : DesignTokens.AnimationToken.environmentControlsHover.delay(active ? 0 : DesignTokens.EnvironmentHome.hoverDismissDelay)
}

public struct WindowRestoreIcon: View {
    public init() {}
    public var body: some View { WindowChevronIcon(pointsUp: true) }
}

private struct WindowChevronIcon: View {
    let pointsUp: Bool
    var body: some View {
        WindowChevronGlyph(pointsUp: pointsUp)
            .stroke(.foreground, style: StrokeStyle(lineWidth: DesignTokens.EnvironmentHome.minimizeChevronStrokeWidth, lineCap: .round, lineJoin: .round))
            .accessibilityHidden(true)
    }
}

private struct WindowChevronGlyph: Shape {
    let pointsUp: Bool
    func path(in rect: CGRect) -> Path {
        let hw = rect.width * 0.42, hh = min(rect.height * 0.34, rect.width * 0.19)
        let tipY = pointsUp ? rect.midY - hh : rect.midY + hh
        let tailY = pointsUp ? rect.midY + hh : rect.midY - hh
        var path = Path()
        path.move(to: CGPoint(x: rect.midX - hw, y: tailY))
        path.addLine(to: CGPoint(x: rect.midX, y: tipY))
        path.addLine(to: CGPoint(x: rect.midX + hw, y: tailY))
        return path
    }
}

public struct CenteredRevealShape: InsettableShape {
    public var size: CGSize
    public var cornerRadius: CGFloat
    public init(size: CGSize, cornerRadius: CGFloat) { self.size = size; self.cornerRadius = cornerRadius }

    public nonisolated var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, CGFloat> {
        get { AnimatablePair(AnimatablePair(size.width, size.height), cornerRadius) }
        set { size = CGSize(width: newValue.first.first, height: newValue.first.second); cornerRadius = newValue.second }
    }

    public nonisolated func path(in rect: CGRect) -> Path {
        let clamped = CGSize(width: min(size.width, rect.width), height: min(size.height, rect.height))
        let centered = CGRect(x: rect.midX - clamped.width / 2, y: rect.midY - clamped.height / 2, width: clamped.width, height: clamped.height)
        return Path(roundedRect: centered, cornerRadius: cornerRadius, style: .continuous)
    }

    public nonisolated func inset(by amount: CGFloat) -> CenteredRevealShape {
        CenteredRevealShape(size: CGSize(width: max(size.width - amount * 2, 0), height: max(size.height - amount * 2, 0)), cornerRadius: cornerRadius)
    }
}
