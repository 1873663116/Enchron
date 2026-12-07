import DesignSystem
import SwiftUI

public struct NavBackForwardCapsuleControl: View {
    let canGoBack: Bool
    let canGoForward: Bool
    var onBack: () -> Void
    var onForward: () -> Void
    var accessibilityIdentifier: String

    public init(canGoBack: Bool, canGoForward: Bool, onBack: @escaping () -> Void = {}, onForward: @escaping () -> Void = {}, accessibilityIdentifier: String = "DesignSystem-control-navBackForward") {
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        self.onBack = onBack
        self.onForward = onForward
        self.accessibilityIdentifier = accessibilityIdentifier
    }

    private let iconColor: Color = .white
    private let disabledOpacity: Double = 0.45

    public var body: some View {
        let capsuleWidth = DesignTokens.Interactive.regular * 2

        HStack(spacing: 0) {
            navButton("chevron.left", label: "Back", id: "\(accessibilityIdentifier)-back", enabled: canGoBack, action: onBack)
            navButton("chevron.right", label: "Forward", id: "\(accessibilityIdentifier)-forward", enabled: canGoForward, action: onForward)
        }
        .frame(width: capsuleWidth, height: DesignTokens.Interactive.large)
        .background {
            Capsule().fill(.clear).frame(height: DesignTokens.Interactive.regular).enchronGlassControlSurface()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(accessibilityIdentifier)
    }

    private func navButton(_ systemName: String, label: LocalizedStringKey, id: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ButtonSymbol(systemName: systemName)
                .foregroundStyle(iconColor.opacity(enabled ? 1 : disabledOpacity))
                .frame(width: DesignTokens.Interactive.regular, height: DesignTokens.Interactive.regular)
                .enchronHoverTarget(
                    visual: Circle(), interaction: Rectangle(),
                    insets: EdgeInsets(top: DesignTokens.Spacing.xs, leading: 0, bottom: DesignTokens.Spacing.xs, trailing: 0)
                )
        }
        .buttonStyle(EnchronPressFeedbackButtonStyle(.icon, playsSensoryFeedback: true))
        .disabled(!enabled)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }
}
