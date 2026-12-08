import DesignSystem
import SwiftUI

public struct StreamSessionContentView: View {
    @Environment(StreamingModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    public init() {}
    public var body: some View {
        ZStack {
            StreamFocusedInputCapture(
                onKey: { usage, down, flags in
                    model.sendKey(hidUsage: UInt32(usage.rawValue), down: down, modifierFlags: UInt32(flags.rawValue))
                }
            )
        }
        .overlay(alignment: .bottomTrailing) {
            StreamSessionSnapshotOverlay()
        }
        .overlay(alignment: .topLeading) {
            StreamSessionPerformanceOverlay()
        }
        .overlay(alignment: .top) {
            StreamSessionWeakNetworkOverlay()
        }
        .overlay {
            StreamSessionFailureOverlay()
        }
        .onChange(of: scenePhase) { _, phase in
            StreamSessionProbes.record("window scene phase=\(String(describing: phase))" + " session=\(model.session?.id.rawValue ?? "none")", retention: .evidence)
            if phase != .active { model.releaseInputs(cause: "background") }
        }
        .onDisappear { StreamSessionProbes.record("stream content disappeared session=\(model.session?.id.rawValue ?? "none")", retention: .evidence); model.releaseInputs(cause: "disconnect") }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("Stream-Session-content")
    }
}

private struct StreamSessionSnapshotOverlay: View {
    @Environment(StreamingModel.self) private var model
    var body: some View {
        Text(model.session?.state.readableValue ?? "unavailable")
            .font(DesignTokens.Typography.monospacedDetail)
            .foregroundStyle(.clear)
            .accessibilityIdentifier("Stream-Session-snapshot")
            .accessibilityValue(model.session?.readableValue ?? "unavailable")
            .allowsHitTesting(false)
    }
}

private struct StreamSessionPerformanceOverlay: View {
    @Environment(StreamingModel.self) private var model
    var body: some View {
        if model.settings.showPerformanceOverlay,
           let session = model.session,
           session.state == .streaming {
            let negotiated = session.negotiated
            let diagnostics = session.diagnostics
            let lines = Self.overlayLines(negotiated: negotiated, diagnostics: diagnostics)
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line)
                        .font(DesignTokens.Typography.monospacedDetail)
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.sm)
            .padding(.vertical, DesignTokens.Spacing.xs)
            .background(DesignTokens.Surface.hudBackdrop, in: DesignTokens.ShapeToken.element)
            .foregroundStyle(.white)
            .padding(DesignTokens.Spacing.md)
            .allowsHitTesting(false)
            .accessibilityIdentifier("Stream-Session-stats")
        }
    }
    private static func overlayLines(negotiated: NegotiatedStreamConfiguration?, diagnostics: StreamDiagnostics) -> [String] {
        var lines: [String] = []
        if let negotiated {
            lines.append("\(negotiated.width)×\(negotiated.height)@\(negotiated.frameRate)")
            lines.append("\(negotiated.codec.displayName) · \(negotiated.audioChannels) 声道")
        } else { lines.append("协商中") }
        var stats: [String] = []
        if let fps = diagnostics.presentedFramesPerSecond { stats.append("\(fps) fps") }
        if let bitrate = diagnostics.measuredBitrateKbps { stats.append("\(bitrate) kbps") }
        if let rtt = diagnostics.estimatedRttMs { stats.append("RTT \(rtt) ms") }
        if diagnostics.networkDroppedFrames > 0 { stats.append("丢帧 \(diagnostics.networkDroppedFrames)") }
        if !stats.isEmpty { lines.append(stats.joined(separator: " · ")) }
        return lines
    }
}

private struct StreamSessionWeakNetworkOverlay: View {
    @Environment(StreamingModel.self) private var model
    private var showsWeakNetworkHint: Bool {
        guard let session = model.session else { return false }
#if DEBUG
        if let injected = model.debugConnectionQuality { return session.state == .streaming && injected == 1 }
#endif
        return session.state == .streaming && session.diagnostics.connectionQuality == 1
    }
    var body: some View {
        if showsWeakNetworkHint {
            Text(verbatim: "网络不稳：画面与操作可能延迟")
                .font(DesignTokens.Typography.monospacedDetail)
                .padding(.horizontal, DesignTokens.Spacing.sm)
                .padding(.vertical, DesignTokens.Spacing.xs)
                .background(DesignTokens.Surface.hudBackdrop, in: Capsule())
                .foregroundStyle(.white)
                .padding(.top, DesignTokens.Spacing.md)
                .allowsHitTesting(false)
                .accessibilityIdentifier("Stream-Session-networkHint")
        }
    }
}

private struct StreamSessionFailureOverlay: View {
    @Environment(StreamingModel.self) private var model
    private var interruptedFailure: StreamFailure? {
        guard let session = model.session, case .interrupted = session.state else { return nil }
        return session.failure
    }
    var body: some View {
        if let failure = interruptedFailure {
            VStack(spacing: DesignTokens.Spacing.sm) {
                Text(LocalizedStringKey(failure.message))
                    .font(.headline)
                    .multilineTextAlignment(.center)
                if failure.recovery == .reconnect || failure.recovery == .retry {
                    Button {
                        Task { try? await model.reconnect() }
                    } label: { Text(verbatim: "重新连接") }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(DesignTokens.Spacing.xl)
            .background(.orange, in: DesignTokens.ShapeToken.element)
            .padding(DesignTokens.Spacing.xxl)
            .accessibilityIdentifier("Stream-Session-failure")
        }
    }
}
