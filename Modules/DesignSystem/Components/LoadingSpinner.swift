import Foundation
import SwiftUI

private struct SpinnerArc: Shape {
    var start, end: CGFloat
    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addArc(
            center: CGPoint(x: rect.midX, y: rect.midY), radius: min(rect.width, rect.height) * 0.38,
            startAngle: .degrees(Double(start) * 360), endAngle: .degrees(Double(end) * 360), clockwise: false
        )
        return path
    }
}

private enum MaterialCircularIndeterminateAdvance {
    static func segmentFractions(animationFraction: CGFloat) -> (start: CGFloat, end: CGFloat) {
        let t = DesignTokens.LoadingSpinner.self
        let playtime = Double(Int(animationFraction * t.cycleDurationMilliseconds))
        var startDegrees = t.constantRotationDegrees * Double(animationFraction) + t.tailDegreesOffset
        var endDegrees = t.constantRotationDegrees * Double(animationFraction)
        for i in 0..<t.cyclesPerLoop {
            endDegrees += Double(fastOutSlowIn(CGFloat(max(0, min(1, (playtime - t.expandDelaysMilliseconds[i]) / t.expandCollapseDurationMilliseconds))))) * t.extraDegreesPerCycle
            startDegrees += Double(fastOutSlowIn(CGFloat(max(0, min(1, (playtime - t.collapseDelaysMilliseconds[i]) / t.expandCollapseDurationMilliseconds))))) * t.extraDegreesPerCycle
        }
        return (CGFloat(startDegrees / 360), CGFloat(endDegrees / 360))
    }

    private static func fastOutSlowIn(_ t: CGFloat) -> CGFloat {
        guard t > 0 else { return 0 }
        guard t < 1 else { return 1 }
        var s = t
        for _ in 0..<5 {
            let u = 1 - s
            let x = 3 * u * u * s * 0.4 + 3 * u * s * s * 0.2 + s * s * s - t
            let dx = 3 * u * u * 0.4 - 1.2 * u * s + 2.4 * s * s
            if abs(x) < 1e-5 || abs(dx) < 1e-5 { break }
            s -= x / dx
        }
        s = min(1, max(0, s))
        return 3 * (1 - s) * s * s + s * s * s
    }
}

public struct LoadingSpinner: View {
    static let reconnectNoticeThresholdSeconds: Double = 3

    var size: CGFloat = 56
    var showBorder = true
    var sourceReadBytesPerSecond: (@MainActor () -> UInt64)?
    var sourceReadPendingSeconds: (@MainActor () -> Double)?
    var statusProvider: (@MainActor () -> [String])?
    @State private var cycleAnchor = Date()

    public init(
        size: CGFloat = 56, showBorder: Bool = true,
        sourceReadBytesPerSecond: (@MainActor () -> UInt64)? = nil,
        sourceReadPendingSeconds: (@MainActor () -> Double)? = nil,
        statusProvider: (@MainActor () -> [String])? = nil
    ) {
        self.size = size; self.showBorder = showBorder; self.sourceReadBytesPerSecond = sourceReadBytesPerSecond
        self.sourceReadPendingSeconds = sourceReadPendingSeconds; self.statusProvider = statusProvider
    }

    public var body: some View {
        let lineWidth = size * 0.06, inset = size * 0.16, textScale = size / 56
        VStack(spacing: DesignTokens.Spacing.xs * textScale) {
            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: false)) { context in
                let cycleSeconds = DesignTokens.LoadingSpinner.cycleDurationMilliseconds / 1000
                let fraction = CGFloat((context.date.timeIntervalSince(cycleAnchor) / cycleSeconds).truncatingRemainder(dividingBy: 1))
                let segment = MaterialCircularIndeterminateAdvance.segmentFractions(animationFraction: fraction)
                ZStack {
                    SpinnerArc(start: segment.start, end: segment.end)
                        .stroke(DesignTokens.Theme.accent.opacity(DesignTokens.LoadingSpinner.glowOpacity),
                                style: StrokeStyle(lineWidth: lineWidth * 4, lineCap: .round))
                        .blur(radius: lineWidth * 2).blendMode(.screen).padding(inset)
                    SpinnerArc(start: segment.start, end: segment.end)
                        .stroke(.white.opacity(DesignTokens.LoadingSpinner.foregroundOpacity),
                                style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                        .padding(inset)
                }
            }
            .frame(width: size, height: size)
            .overlay {
                if showBorder {
                    Circle().strokeBorder(DesignTokens.Surface.chromeBorder, lineWidth: DesignTokens.Stroke.subtle)
                }
            }
            .clipShape(Circle())
            .enchronButtonSurface(in: Circle())
            .enchronSpatialOffset(z: 1)

            if let sourceReadPendingSeconds {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    if sourceReadPendingSeconds() >= Self.reconnectNoticeThresholdSeconds {
                        Text("Reconnecting…").font(Self.scaledFont(size: size)).foregroundStyle(.secondary).fixedSize()
                            .accessibilityIdentifier("LoadingSpinner-reconnect-notice")
                    }
                }
            }
            if let sourceReadBytesPerSecond {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(Self.sourceReadRateText(bytesPerSecond: sourceReadBytesPerSecond()))
                        .font(Self.scaledMonospacedFont(size: size)).foregroundStyle(.secondary).fixedSize()
                }
            }
            if let statusProvider {
                TimelineView(.periodic(from: cycleAnchor, by: 1.5)) { context in
                    let lines = statusProvider()
                    if !lines.isEmpty {
                        let index = Int(context.date.timeIntervalSince(cycleAnchor) / 1.5) % lines.count
                        Text(lines[index]).font(Self.scaledMonospacedFont(size: size)).foregroundStyle(.secondary).fixedSize()
                            .accessibilityIdentifier("LoadingSpinner-status")
                    }
                }
            }
        }
    }

    static func scaledFont(size: CGFloat) -> Font {
        size == 56 ? DesignTokens.Typography.metadata : .system(size: 12 * size / 56)
    }

    static func scaledMonospacedFont(size: CGFloat) -> Font {
        size == 56 ? DesignTokens.Typography.metadata.monospacedDigit() : .system(size: 12 * size / 56, design: .monospaced)
    }

    static func sourceReadRateText(bytesPerSecond: UInt64) -> String {
        let v = Double(bytesPerSecond)
        switch v {
        case ..<1_000: return "\(bytesPerSecond) B/s"
        case ..<1_000_000: return String(format: "%.1f KB/s", v / 1_000)
        case ..<1_000_000_000: return String(format: "%.1f MB/s", v / 1_000_000)
        default: return String(format: "%.1f GB/s", v / 1_000_000_000)
        }
    }
}
