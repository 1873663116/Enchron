import SwiftUI

public enum EnchronPressSensoryFeedback {
    case button, iconOnly, slider, sliderRelease, increase, decrease, selectionMinimum, selectionMaximum, selectionOn

    var systemFeedback: SensoryFeedback {
        switch self {
        case .button: .press(.button)
        case .iconOnly: .press(.buttonIconOnly)
        case .slider: .press(.slider)
        case .sliderRelease: .release(.slider)
        case .increase: .increase
        case .decrease: .decrease
        case .selectionMinimum: .selection(.minimum)
        case .selectionMaximum: .selection(.maximum)
        case .selectionOn: .selection(.on)
        }
    }
}

public enum EnchronScrubBoundary: Equatable, Sendable {
    case none, minimum, maximum

    public static func from(normalized: Double) -> EnchronScrubBoundary {
        normalized <= 0 ? .minimum : normalized >= 1 ? .maximum : .none
    }
}

public extension View {
    func enchronPressSensoryFeedback<T: Equatable>(_ feedback: EnchronPressSensoryFeedback, trigger: T) -> some View {
        sensoryFeedback(feedback.systemFeedback, trigger: trigger)
    }

    func enchronScrubSensoryFeedback(pressTrigger: Int, releaseTrigger: Int, boundary: EnchronScrubBoundary, boundariesEnabled: Bool) -> some View {
        enchronPressSensoryFeedback(.slider, trigger: pressTrigger)
            .enchronPressSensoryFeedback(.sliderRelease, trigger: releaseTrigger)
            .sensoryFeedback(trigger: boundary) { old, new in
                guard boundariesEnabled, new != old else { return nil }
                switch new {
                case .minimum: return .selection(.minimum)
                case .maximum: return .selection(.maximum)
                case .none: return nil
                }
            }
    }
}

public enum EnchronPressFeedbackStyle {
    case card, row, control, icon

    var spec: DesignTokens.PressFeedbackSpec {
        switch self {
        case .card: DesignTokens.PressFeedback.card
        case .row: DesignTokens.PressFeedback.row
        case .control: DesignTokens.PressFeedback.control
        case .icon: DesignTokens.PressFeedback.icon
        }
    }

    var sensoryFeedback: EnchronPressSensoryFeedback { self == .icon ? .iconOnly : .button }
}

public struct EnchronPressFeedbackButtonStyle: ButtonStyle {
    let style: EnchronPressFeedbackStyle
    let playsSensoryFeedback: Bool

    public init(_ style: EnchronPressFeedbackStyle, playsSensoryFeedback: Bool = false) {
        self.style = style; self.playsSensoryFeedback = playsSensoryFeedback
    }

    public static func menuIcon() -> EnchronPressFeedbackButtonStyle { EnchronPressFeedbackButtonStyle(.icon, playsSensoryFeedback: true) }

    public func makeBody(configuration: Configuration) -> some View {
        EnchronPressFeedbackButtonStyleBody(label: configuration.label, isPressed: configuration.isPressed, style: style, playsSensoryFeedback: playsSensoryFeedback)
    }
}

private struct EnchronPressFeedbackButtonStyleBody<Label: View>: View {
    let label: Label
    let isPressed: Bool
    let style: EnchronPressFeedbackStyle
    let playsSensoryFeedback: Bool

    @State private var measuredSize: CGSize = .zero
    @State private var isVisuallyPressed = false
    @State private var pressStartedAt: ContinuousClock.Instant?
    @State private var transitionGeneration = 0
    @State private var sensoryTrigger = 0

    var body: some View {
        let spec = style.spec
        label
            .scaleEffect(isVisuallyPressed ? spec.effectivePressedScale(for: measuredSize) : 1.0)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { measuredSize = $0 }
            .onChange(of: isPressed, initial: true) { _, newValue in
                transitionGeneration += 1
                let generation = transitionGeneration
                let clock = ContinuousClock()
                if newValue {
                    if playsSensoryFeedback { sensoryTrigger += 1 }
                    pressStartedAt = clock.now
                    withAnimation(spec.pressAnimation) { isVisuallyPressed = true }
                } else if isVisuallyPressed {
                    let elapsed = pressStartedAt?.duration(to: clock.now) ?? spec.holdDuration
                    let remaining = elapsed < spec.holdDuration ? spec.holdDuration - elapsed : .zero
                    pressStartedAt = nil
                    Task { @MainActor in
                        if remaining > .zero { try? await Task.sleep(for: remaining) }
                        guard generation == transitionGeneration else { return }
                        withAnimation(spec.releaseAnimation) { isVisuallyPressed = false }
                    }
                }
            }
            .sensoryFeedback(trigger: sensoryTrigger) { _, _ in playsSensoryFeedback ? style.sensoryFeedback.systemFeedback : nil }
    }
}
