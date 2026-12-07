import DesignSystem
import SwiftUI
import UIKit

public struct WindowPlaybackLayout: Equatable {
    public static let fallbackAspectRatio: CGFloat = 16.0 / 9.0
    public static let fallback = WindowPlaybackLayout(aspectRatio: fallbackAspectRatio)

    static let minimumWidth: CGFloat = 750
    static let minimumHeight: CGFloat = 513

    private static let minimumArea: CGFloat = 912 * 513
    private static let defaultArea: CGFloat = 1_280 * 720

    public let aspectRatio: CGFloat

    public init(aspectRatio: CGFloat) {
        self.aspectRatio = aspectRatio.isFinite && aspectRatio > 0
            ? aspectRatio
            : Self.fallbackAspectRatio
    }

    public init(
        resolution: PlaybackModel.MediaProfile.Resolution?,
        pixelAspectRatio: PlaybackModel.MediaProfile.PixelAspectRatio = .square,
        stereoLayout: PlaybackModel.StereoLayout
    ) {
        guard let resolution else {
            self.init(aspectRatio: Self.fallbackAspectRatio)
            return
        }
        let dimensions = stereoLayout.outputDisplayDimensions(
            inputWidth: resolution.width,
            inputHeight: resolution.height,
            pixelAspectRatio: pixelAspectRatio
        )
        guard dimensions.width > 0, dimensions.height > 0 else {
            self.init(aspectRatio: Self.fallbackAspectRatio)
            return
        }
        self.init(
            aspectRatio: CGFloat(dimensions.width) / CGFloat(dimensions.height)
        )
    }

    public var minimumSize: CGSize { size(area: Self.minimumArea) }

    public var defaultSize: CGSize { size(area: Self.defaultArea) }

    func hasPlaybackAspectRatio(
        _ size: CGSize,
        tolerance: CGFloat = 0.001
    ) -> Bool {
        guard size.width > 0, size.height > 0 else { return false }
        return abs(size.width / size.height - aspectRatio) <= tolerance
    }

    public func contains(_ size: CGSize, tolerance: CGFloat = 0.5) -> Bool {
        size.width >= minimumSize.width - tolerance
            && size.height >= minimumSize.height - tolerance
    }

    private func size(area: CGFloat) -> CGSize {
        let width = (area * aspectRatio).squareRoot().rounded()
        return atLeastMinimumSize(sizeFrom(width: width))
    }

    private func sizeFrom(width: CGFloat) -> CGSize {
        CGSize(width: width, height: width / aspectRatio)
    }

    private func atLeastMinimumSize(_ size: CGSize) -> CGSize {
        guard size.width < Self.minimumWidth || size.height < Self.minimumHeight else {
            return size
        }
        return sizeFrom(
            width: max(Self.minimumWidth, Self.minimumHeight * aspectRatio)
        )
    }
}

public struct WindowPlaybackTopChromeLayout: Equatable {
    public static let controlHeight = DesignTokens.Interactive.regular
    public static let regularTopPadding = DesignTokens.Spacing.lg
    public static let compactTopPadding = DesignTokens.Spacing.sm
    public static let regularHorizontalPadding = DesignTokens.Spacing.xl
    public static let maximumOcclusionFraction: Float = 0.5

    /// The tallest a single chrome row can grow, top padding included.
    public static let rowHeight = controlHeight + regularTopPadding
    /// Below this height the chrome drops to its compact top padding.
    public static let compactHeightThreshold = rowHeight * 2

    public let topPadding: CGFloat
    public let horizontalPadding: CGFloat

    public init(containerHeight: CGFloat) {
        let isCompact = containerHeight > 0
            && containerHeight < Self.compactHeightThreshold
        self.topPadding = isCompact
            ? Self.compactTopPadding
            : Self.regularTopPadding
        self.horizontalPadding = Self.regularHorizontalPadding
    }

    /// Height the top chrome occupies for a container height, never more than
    /// one whole surface so the controls stay reachable in short windows.
    public static func chromeHeight(forContainerHeight containerHeight: CGFloat) -> CGFloat {
        guard containerHeight > 0 else { return rowHeight }
        return min(rowHeight, containerHeight)
    }

    public static func occlusionFraction(
        chromeHeight: CGFloat,
        surfaceHeight: CGFloat
    ) -> Float {
        guard chromeHeight > 0, surfaceHeight > 0 else { return 0 }
        let fraction = Float(chromeHeight / surfaceHeight)
        return min(max(fraction, 0), maximumOcclusionFraction)
    }
}

public enum BrowserWindowLayout {
    public static let minimumSize = CGSize(width: 1_088, height: 612)
    public static let defaultSize = CGSize(width: 1_536, height: 864)
    static let maximumSize = CGSize(width: 1_808, height: 1_017)

}

extension View {
    public func windowSceneReporting(
        _ onWindowSceneChange: @escaping @MainActor (UIWindowScene?) -> Void
    ) -> some View {
        background {
            WindowPlaybackSceneReader(onChange: onWindowSceneChange)
        }
    }

    public func browserWindowGeometry(
        isCompact: Bool = false,
        onWindowSceneChange: (@MainActor (UIWindowScene?) -> Void)? = nil
    ) -> some View {
        modifier(BrowserWindowGeometryModifier(isCompact: isCompact, onWindowSceneChange: onWindowSceneChange))
    }
}

private struct BrowserWindowGeometryModifier: ViewModifier {
    let isCompact: Bool
    let onWindowSceneChange: (@MainActor (UIWindowScene?) -> Void)?
    @State private var scene: UIWindowScene?
    @State private var expandedSize: CGSize?

    func body(content: Content) -> some View {
        content
            .background {
                WindowPlaybackSceneReader { nextScene in
                    Task { @MainActor in
                        scene = nextScene
                        onWindowSceneChange?(nextScene)
                        updateGeometry()
                    }
                }
            }
            .onChange(of: isCompact) { _, compact in
                if compact { expandedSize = scene?.effectiveGeometry.coordinateSpace.bounds.size }
                updateGeometry()
            }
    }

    private func updateGeometry() {
        guard let scene else { return }
        scene.requestGeometryUpdate(
            UIWindowScene.GeometryPreferences.Vision(
                size: isCompact ? DesignTokens.EnvironmentHome.compactSize : expandedSize,
                minimumSize: isCompact ? DesignTokens.EnvironmentHome.compactSize : BrowserWindowLayout.minimumSize,
                maximumSize: isCompact ? DesignTokens.EnvironmentHome.compactSize : BrowserWindowLayout.maximumSize,
                resizingRestrictions: isCompact ? .freeform : .uniform
            )
        )
    }
}

public struct WindowPlaybackGeometryDiagnosticSnapshot: Equatable, Sendable {
    public enum PolicyKind: String, Equatable, Sendable {
        case aspectLocked
        case audioOnly
    }

    public enum ResizingRestriction: String, Equatable, Sendable {
        case uniform
    }

    public let policyKind: PolicyKind
    public let requestedIdealWidth: CGFloat
    public let requestedIdealHeight: CGFloat
    public let minimumWidth: CGFloat
    public let minimumHeight: CGFloat
    /// nil means the window scales without a ceiling.
    public let maximumWidth: CGFloat?
    public let maximumHeight: CGFloat?
    public let resizingRestriction: ResizingRestriction

    public var accessibilityFields: [String] {
        [
            "windowGeometryPolicyKind=\(policyKind.rawValue)",
            "windowGeometryRequestedIdealWidth=\(requestedIdealWidth)",
            "windowGeometryRequestedIdealHeight=\(requestedIdealHeight)",
            "windowGeometryMinimumWidth=\(minimumWidth)",
            "windowGeometryMinimumHeight=\(minimumHeight)",
            "windowGeometryMaximumWidth=\(maximumWidth.map { "\($0)" } ?? "none")",
            "windowGeometryMaximumHeight=\(maximumHeight.map { "\($0)" } ?? "none")",
            "windowGeometryResizingRestriction=\(resizingRestriction.rawValue)"
        ]
    }

    fileprivate var requestedIdealSize: CGSize {
        CGSize(width: requestedIdealWidth, height: requestedIdealHeight)
    }

    fileprivate var minimumSize: CGSize {
        CGSize(width: minimumWidth, height: minimumHeight)
    }

    fileprivate var maximumSize: CGSize? {
        guard let maximumWidth, let maximumHeight else { return nil }
        return CGSize(width: maximumWidth, height: maximumHeight)
    }
}

public enum WindowPlaybackGeometryPolicy: Equatable {
    case aspectLocked(WindowPlaybackLayout)
    case audioOnly

    public init(
        presentation: PlaybackPresentation,
        videoLayout: WindowPlaybackLayout
    ) {
        switch presentation {
        case .portal:
            self = .aspectLocked(.fallback)
        case .window, .docked, .panorama:
            self = .aspectLocked(videoLayout)
        }
    }

    public var diagnosticSnapshot: WindowPlaybackGeometryDiagnosticSnapshot {
        let policyKind: WindowPlaybackGeometryDiagnosticSnapshot.PolicyKind
        let minimumSize: CGSize
        let idealSize: CGSize
        let maximumSize: CGSize?
        switch self {
        case let .aspectLocked(layout):
            policyKind = .aspectLocked
            minimumSize = layout.minimumSize
            idealSize = layout.defaultSize
            maximumSize = nil
        case .audioOnly:
            policyKind = .audioOnly
            minimumSize = CGSize(width: 750, height: 380)
            idealSize = CGSize(width: 800, height: 450)
            maximumSize = CGSize(width: 960, height: 540)
        }
        return WindowPlaybackGeometryDiagnosticSnapshot(
            policyKind: policyKind,
            requestedIdealWidth: idealSize.width,
            requestedIdealHeight: idealSize.height,
            minimumWidth: minimumSize.width,
            minimumHeight: minimumSize.height,
            maximumWidth: maximumSize?.width,
            maximumHeight: maximumSize?.height,
            resizingRestriction: .uniform
        )
    }

    var minimumSize: CGSize? {
        diagnosticSnapshot.minimumSize
    }

    var idealSize: CGSize? {
        diagnosticSnapshot.requestedIdealSize
    }

    var maximumSize: CGSize? {
        diagnosticSnapshot.maximumSize
    }
}

public enum WindowPlaybackGeometryRefreshEvent: Equatable {
    case requested(revision: UInt64, size: CGSize)
    case failed(revision: UInt64, message: String)
}

public struct WindowPlaybackTopChrome<
    NavigationControl: View,
    SpatialActions: View,
    MoreControl: View
>: View {
    private let navigationControl: NavigationControl
    private let spatialActions: SpatialActions
    private let moreControl: MoreControl

    public init(
        @ViewBuilder navigationControl: () -> NavigationControl,
        @ViewBuilder spatialActions: () -> SpatialActions,
        @ViewBuilder moreControl: () -> MoreControl
    ) {
        self.navigationControl = navigationControl()
        self.spatialActions = spatialActions()
        self.moreControl = moreControl()
    }

    public var body: some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            navigationControl
                .enchronSpatialFrame(depth: 0)
                .enchronSpatialOffset(
                    z: WindowPlaybackSurfaceGeometry.coincidentChromeDepth
                )
            spatialActions
                .frame(maxWidth: .infinity)
            moreControl
                .enchronSpatialFrame(depth: 0)
                .enchronSpatialOffset(
                    z: WindowPlaybackSurfaceGeometry.coincidentChromeDepth
                )
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .zIndex(1)
    }
}

struct WindowPlaybackSpatialActions<
    DockControl: View,
    FormatControl: View
>: View {
    private let dockControl: DockControl
    private let formatControl: FormatControl

    init(
        @ViewBuilder dockControl: () -> DockControl,
        @ViewBuilder formatControl: () -> FormatControl
    ) {
        self.dockControl = dockControl()
        self.formatControl = formatControl()
    }

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            dockControl
                .enchronSpatialFrame(depth: 0)
                .enchronSpatialOffset(
                    z: WindowPlaybackSurfaceGeometry.coincidentChromeDepth
                )
            Spacer(minLength: DesignTokens.Spacing.xl)
            formatControl
                .enchronSpatialFrame(depth: 0)
                .enchronSpatialOffset(
                    z: WindowPlaybackSurfaceGeometry.coincidentChromeDepth
                )
        }
    }
}

public struct WindowPlaybackRootView<
    VideoContent: View,
    TopChrome: View
>: View {
    @State private var owningWindowScene: UIWindowScene?
    @State private var lastGeometryRefreshRevision: UInt64 = 0
    @State private var surfaceHeight: CGFloat = 0
    @State private var topChromeHeight: CGFloat = 0
    private let geometryPolicy: WindowPlaybackGeometryPolicy
    private let geometryRefreshRevision: UInt64
    private let preferredInitialSize: CGSize?
    private let showsWindowChrome: Bool
    private let onWindowSceneChange: (@MainActor (UIWindowScene?) -> Void)?
    private let onGeometryRefresh: @MainActor (WindowPlaybackGeometryRefreshEvent) -> Void
    private let onTopChromeOcclusionChange: (@MainActor (Float) -> Void)?
    private let onSurfaceHeightChange: (@MainActor (CGFloat) -> Void)?
    private let videoContent: VideoContent
    private let topChrome: TopChrome

    public init(
        geometryPolicy: WindowPlaybackGeometryPolicy,
        geometryRefreshRevision: UInt64 = 0,
        preferredInitialSize: CGSize? = nil,
        showsWindowChrome: Bool,
        onWindowSceneChange: (@MainActor (UIWindowScene?) -> Void)? = nil,
        onGeometryRefresh: @escaping @MainActor (
            WindowPlaybackGeometryRefreshEvent
        ) -> Void = { _ in },
        onTopChromeOcclusionChange: (@MainActor (Float) -> Void)? = nil,
        onSurfaceHeightChange: (@MainActor (CGFloat) -> Void)? = nil,
        @ViewBuilder videoContent: () -> VideoContent,
        @ViewBuilder topChrome: () -> TopChrome
    ) {
        self.geometryPolicy = geometryPolicy
        self.geometryRefreshRevision = geometryRefreshRevision
        self.preferredInitialSize = preferredInitialSize
        self.showsWindowChrome = showsWindowChrome
        self.onWindowSceneChange = onWindowSceneChange
        self.onGeometryRefresh = onGeometryRefresh
        self.onTopChromeOcclusionChange = onTopChromeOcclusionChange
        self.onSurfaceHeightChange = onSurfaceHeightChange
        self.videoContent = videoContent()
        self.topChrome = topChrome()
    }

    public var body: some View {
        layeredContent
            .frame(
                minWidth: geometryPolicy.minimumSize?.width,
                idealWidth: geometryPolicy.idealSize?.width,
                maxWidth: geometryPolicy.maximumSize?.width,
                minHeight: geometryPolicy.minimumSize?.height,
                idealHeight: geometryPolicy.idealSize?.height,
                maxHeight: geometryPolicy.maximumSize?.height,
                alignment: .top
            )
            .background {
                WindowPlaybackSceneReader { windowScene in
                    guard owningWindowScene !== windowScene else { return }
                    owningWindowScene = windowScene
                    onWindowSceneChange?(windowScene)
                    updateWindowGeometry(in: windowScene)
                    requestGeometryRefreshIfNeeded(in: windowScene)
                }
            }
            .onChange(of: geometryPolicy) { _, _ in
                updateWindowGeometry(in: owningWindowScene)
            }
            .onChange(of: geometryRefreshRevision) { _, _ in
                requestGeometryRefreshIfNeeded(in: owningWindowScene)
            }
    }

    private var layeredContent: some View {
        surfaceContent
            .overlay(alignment: .top) {
                topChromePlane
                    .opacity(showsWindowChrome ? 1 : 0)
                    .animation(
                        DesignTokens.AnimationToken.controlsTransition,
                        value: showsWindowChrome
                    )
                    .allowsHitTesting(showsWindowChrome)
                    .accessibilityHidden(!showsWindowChrome)
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                surfaceHeight = size.height
                onSurfaceHeightChange?(size.height)
                SurfaceInputProbes.record(
                    "windowContentGeometry"
                        + " content=\(Int(size.width))x\(Int(size.height))"
                        + " window=\(probeWindowSize)"
                        + " min=\(probeSize(geometryPolicy.minimumSize))"
                        + " ideal=\(probeSize(geometryPolicy.idealSize))",
                    retention: .evidence
                )
            }
            .onChange(of: topChromeOcclusionFraction, initial: true) { _, fraction in
                onTopChromeOcclusionChange?(fraction)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("WindowPlayback-root")
    }

    private var probeWindowSize: String {
        guard let owningWindowScene else { return "none" }
        return probeSize(owningWindowScene.effectiveGeometry.coordinateSpace.bounds.size)
    }

    private func probeSize(_ size: CGSize?) -> String {
        guard let size else { return "none" }
        return "\(Int(size.width))x\(Int(size.height))"
    }

    private var topChromeOcclusionFraction: Float {
        guard showsWindowChrome else { return 0 }
        return WindowPlaybackTopChromeLayout.occlusionFraction(
            chromeHeight: topChromeHeight,
            surfaceHeight: surfaceHeight
        )
    }

    private var topChromeLayout: WindowPlaybackTopChromeLayout {
        WindowPlaybackTopChromeLayout(containerHeight: surfaceHeight)
    }

    private var topChromePlane: some View {
        topChrome
            .padding(.horizontal, topChromeLayout.horizontalPadding)
            .padding(.top, topChromeLayout.topPadding)
            .frame(maxWidth: .infinity, alignment: .top)
            .frame(
                maxHeight: WindowPlaybackTopChromeLayout.chromeHeight(
                    forContainerHeight: surfaceHeight
                ),
                alignment: .top
            )
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                topChromeHeight = $0
            }
            .zIndex(2)
    }

    private var surfaceContent: some View {
        videoContent
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("PlayerUI-window-playback-surface")
    }

    private func updateWindowGeometry(in windowScene: UIWindowScene?) {
        guard let windowScene else {
            SurfaceInputProbes.record(
                "windowGeometryUnasked"
                    + " min=\(probeSize(geometryPolicy.minimumSize))"
                    + " ideal=\(probeSize(geometryPolicy.idealSize))",
                retention: .evidence
            )
            return
        }
        let requestedMinimum = probeSize(geometryPolicy.minimumSize)
        let requestedIdeal = probeSize(geometryPolicy.idealSize)
        let requestedFrom = probeWindowSize
        let currentSize = windowScene.effectiveGeometry.coordinateSpace.bounds.size
        windowScene.requestGeometryUpdate(
            windowGeometryPreferences(size: retainedSize(matching: currentSize))
        ) { error in
            Task { @MainActor in
                SurfaceInputProbes.record(
                    "windowGeometryRefused"
                        + " min=\(requestedMinimum)"
                        + " ideal=\(requestedIdeal)"
                        + " window=\(requestedFrom)"
                        + " reason=\(error.localizedDescription)",
                    retention: .evidence
                )
            }
        }
    }

    /// Keeps the window the operator already sized when it still honours the
    /// policy, so resolving a new format no longer snaps back to the default.
    private func retainedSize(matching currentSize: CGSize) -> CGSize? {
        guard currentSize.width > 0, currentSize.height > 0 else { return nil }
        switch geometryPolicy {
        case let .aspectLocked(layout):
            guard layout.contains(currentSize, tolerance: 1),
                  layout.hasPlaybackAspectRatio(currentSize, tolerance: 0.02) else {
                return nil
            }
            return currentSize
        case .audioOnly:
            guard let minimum = geometryPolicy.minimumSize,
                  let maximum = geometryPolicy.maximumSize else { return nil }
            guard currentSize.width >= minimum.width - 1,
                  currentSize.height >= minimum.height - 1,
                  currentSize.width <= maximum.width + 1,
                  currentSize.height <= maximum.height + 1 else { return nil }
            return currentSize
        }
    }

    private func requestGeometryRefreshIfNeeded(in windowScene: UIWindowScene?) {
        guard geometryRefreshRevision > lastGeometryRefreshRevision,
              let windowScene else { return }
        let revision = geometryRefreshRevision
        let size = windowScene.effectiveGeometry.coordinateSpace.bounds.size
        lastGeometryRefreshRevision = revision
        onGeometryRefresh(.requested(revision: revision, size: size))
        windowScene.requestGeometryUpdate(
            windowGeometryPreferences(size: size)
        ) { error in
            Task { @MainActor in
                onGeometryRefresh(
                    .failed(
                        revision: revision,
                        message: error.localizedDescription
                    )
                )
            }
        }
    }

    private func windowGeometryPreferences(
        size: CGSize?
    ) -> UIWindowScene.GeometryPreferences.Vision {
        switch geometryPolicy {
        case let .aspectLocked(layout):
            return UIWindowScene.GeometryPreferences.Vision(
                size: size ?? preferredInitialSize ?? layout.defaultSize,
                minimumSize: layout.minimumSize,
                maximumSize: nil,
                resizingRestrictions: .uniform
            )
        case .audioOnly:
            return UIWindowScene.GeometryPreferences.Vision(
                size: size ?? preferredInitialSize ?? geometryPolicy.idealSize,
                minimumSize: geometryPolicy.minimumSize,
                maximumSize: geometryPolicy.maximumSize,
                resizingRestrictions: .uniform
            )
        }
    }
}

struct WindowPlaybackSceneReader: UIViewRepresentable {
    let onChange: @MainActor (UIWindowScene?) -> Void

    func makeUIView(context: Context) -> WindowPlaybackSceneReportingView {
        WindowPlaybackSceneReportingView(onChange: onChange)
    }

    func updateUIView(
        _ uiView: WindowPlaybackSceneReportingView,
        context: Context
    ) {
        uiView.onChange = onChange
        uiView.reportOwningScene()
    }
}

final class WindowPlaybackSceneReportingView: UIView {
    var onChange: @MainActor (UIWindowScene?) -> Void
    private weak var reportedScene: UIWindowScene?

    init(onChange: @escaping @MainActor (UIWindowScene?) -> Void) {
        self.onChange = onChange
        super.init(frame: .zero)
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        reportOwningScene()
    }

    func reportOwningScene() {
        let nextScene = window?.windowScene
        guard reportedScene !== nextScene else { return }
        reportedScene = nextScene
        onChange(nextScene)
    }
}
