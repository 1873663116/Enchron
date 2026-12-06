import DesignSystem
import SwiftUI
import UIKit

public struct FeaturedEnvironment: Identifiable {
    public let environment: SpatialSceneDomain.CinemaEnvironment
    public let lightImageName: String
    public let darkImageName: String
    public let title: String

    public var id: String { environment.rawValue }

    static func catalogEntry(
        for environment: SpatialSceneDomain.CinemaEnvironment
    ) -> FeaturedEnvironment? {
        catalog.first { $0.environment == environment }
    }

    func imageName(for effect: SpatialSceneDomain.EnvironmentEffect) -> String {
        switch effect {
        case .light: lightImageName
        case .dark: darkImageName
        }
    }

    public static let quietRoomThumbnailName = "EnvironmentQuietRoom"

    public static let catalog: [FeaturedEnvironment] = [
        .init(
            environment: .ocean,
            lightImageName: "EnvironmentOcean",
            darkImageName: "EnvironmentOceanDark",
            title: String(localized: "Ocean")
        ),
        .init(
            environment: .tidal,
            lightImageName: "EnvironmentTidal",
            darkImageName: "EnvironmentTidalDark",
            title: String(localized: "Tidal")
        )
    ]
}

public struct EnvironmentCard: View {
    var environment: FeaturedEnvironment = .catalog[0]
    var effect: SpatialSceneDomain.EnvironmentEffect = .light
    var isEnvironmentActive = false
    var detailVisibility: CGFloat = 1
    var atmosphericFade: CGFloat = 0
    var allowsDetailInteraction = true
    var onEffectChange: (SpatialSceneDomain.EnvironmentEffect) -> Void = { _ in }
    var onExpand: () -> Void = {}
    var controlsEnabled = true
    var isDefault = false
    var onSetDefault: () -> Void = {}
    var scale: CGFloat = 1

    private var metrics: DesignTokens.EnvironmentCard.Metrics {
        DesignTokens.EnvironmentCard.metrics(scale: scale)
    }

    public var body: some View {
        let shape = DesignTokens.ShapeToken.card

        ZStack(alignment: .bottom) {
            backgroundImage
            edgeBlurLayer
            topReadabilityScrim
            environmentInfoPanel
            topControls
        }
        .frame(
            width: metrics.width,
            height: metrics.height
        )
        .clipShape(shape)
        .enchronCardSurface(in: shape)
        .enchronHoverContentShape(shape)
        .contentShape(shape)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("EnvironmentCard-card")
        .accessibilityLabel("Featured environment card, \(environment.title)")
    }

    private var clampedDetailVisibility: CGFloat {
        max(0, min(1, detailVisibility))
    }

    private var clampedAtmosphericFade: CGFloat {
        max(0, min(1, atmosphericFade))
    }

    private var backgroundImage: some View {
        ZStack {
            thumbnail
                .id(thumbnailName)
                .transition(.opacity)
        }
        .animation(DesignTokens.AnimationToken.controlsTransition, value: thumbnailName)
    }

    private var thumbnailName: String {
        environment.imageName(for: effect)
    }

    private var thumbnail: some View {
        Image(thumbnailName)
            .resizable()
            .scaledToFill()
            .frame(
                width: metrics.width,
                height: metrics.height
            )
            .saturation(
                Double(1 - clampedAtmosphericFade * DesignTokens.EnvironmentCard.atmosphericDesaturation)
            )
            .contrast(
                Double(1 - clampedAtmosphericFade * DesignTokens.EnvironmentCard.atmosphericContrastReduction)
            )
            .blur(
                radius: clampedAtmosphericFade * metrics.atmosphericBlurRadius
            )
            .clipped()
    }

    private var topControls: some View {
        VStack {
            HStack(spacing: DesignTokens.Spacing.sm) {
                if environment.environment.supportsDarkAppearance {
                    AppearanceModeButton(
                        isActive: effect == .dark,
                        accessibilityLabel: effect == .light
                            ? String(localized: "Dark Mode")
                            : String(localized: "Light Mode"),
                        action: {
                            onEffectChange(effect == .light ? .dark : .light)
                        },
                        accessibilityIdentifier:
                            "EnvironmentCard-effect-\(environment.environment.rawValue)"
                    )
                    .disabled(controlsEnabled == false)
                }
                Spacer()
                CircleIconButton.expandCollapse(
                    isExpanded: isEnvironmentActive,
                    accessibilityLabel: isEnvironmentActive
                        ? "Close environment"
                        : "Open environment",
                    action: onExpand,
                    accessibilityIdentifier:
                        "EnvironmentCard-button-environment-\(environment.environment.rawValue)"
                )
                .disabled(controlsEnabled == false)
            }
            .padding(metrics.chromePadding)
            Spacer()
        }
        .frame(
            width: metrics.width,
            height: metrics.height
        )
        .opacity(Double(clampedDetailVisibility))
        .allowsHitTesting(allowsDetailInteraction && clampedDetailVisibility == 1)
        .accessibilityHidden(clampedDetailVisibility < 1)
    }

    @ViewBuilder
    private var edgeBlurLayer: some View {
        if clampedDetailVisibility > 0 {
            backgroundImage
                .blur(radius: metrics.scrimBlurRadius, opaque: true)
                .mask(edgeBlurMask)
                .opacity(Double(clampedDetailVisibility))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private var edgeBlurMask: some View {
        VStack(spacing: 0) {
            topReadabilityMask
                .frame(height: metrics.topScrimHeight)
            Spacer(minLength: 0)
            infoMaterialFadeMask
                .frame(height: metrics.informationHeight)
        }
        .frame(
            width: metrics.width,
            height: metrics.height
        )
    }

    private var topReadabilityScrim: some View {
        VStack(spacing: 0) {
            topReadabilityMask
                .frame(height: metrics.topScrimHeight)
            Spacer(minLength: 0)
        }
        .frame(
            width: metrics.width,
            height: metrics.height
        )
        .opacity(DesignTokens.EnvironmentCard.scrimTintOpacity * Double(clampedDetailVisibility))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var environmentInfoPanel: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(environment.title)
                .font(DesignTokens.Typography.title)
                .foregroundStyle(.white)
            Spacer(minLength: DesignTokens.Spacing.md)
            Button(action: onSetDefault) {
                Label(isDefault ? "Default" : "Set as default",
                      systemImage: isDefault ? "checkmark.circle.fill" : "circle")
            }
            .font(DesignTokens.Typography.metadata)
            .fixedSize()
            .disabled(isDefault)
            .accessibilityIdentifier("EnvironmentCard-default-\(environment.id)")
        }
        .padding(.horizontal, metrics.informationPaddingH)
        .padding(.bottom, metrics.informationPaddingBottom)
        .frame(width: metrics.width,
               height: metrics.informationHeight,
               alignment: .bottomLeading)
        .background {
            infoMaterialFadeMask
                .opacity(DesignTokens.EnvironmentCard.scrimTintOpacity)
        }
        .opacity(Double(clampedDetailVisibility))
        .allowsHitTesting(allowsDetailInteraction && clampedDetailVisibility == 1)
        .accessibilityHidden(clampedDetailVisibility < 1)
    }

    private var infoMaterialFadeMask: some View {
        LinearGradient(
            stops: readabilityScrimStops,
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var topReadabilityMask: some View {
        LinearGradient(
            stops: readabilityScrimStops,
            startPoint: .bottom,
            endPoint: .top
        )
    }

    private var readabilityScrimStops: [Gradient.Stop] {
        DesignTokens.Surface.textScrimStops(
            leadFraction: 1 - Double(DesignTokens.Surface.textScrimPlateauFraction)
        )
    }

    public init(
        environment: FeaturedEnvironment = .catalog[0],
        effect: SpatialSceneDomain.EnvironmentEffect = .light,
        isEnvironmentActive: Bool = false,
        detailVisibility: CGFloat = 1,
        atmosphericFade: CGFloat = 0,
        allowsDetailInteraction: Bool = true,
        onEffectChange: @escaping (SpatialSceneDomain.EnvironmentEffect) -> Void = { _ in },
        onExpand: @escaping () -> Void = {},
        controlsEnabled: Bool = true,
        isDefault: Bool = false,
        onSetDefault: @escaping () -> Void = {},
        scale: CGFloat = 1
    ) {
        self.environment = environment
        self.effect = effect
        self.isEnvironmentActive = isEnvironmentActive
        self.detailVisibility = detailVisibility
        self.atmosphericFade = atmosphericFade
        self.allowsDetailInteraction = allowsDetailInteraction
        self.onEffectChange = onEffectChange
        self.onExpand = onExpand
        self.controlsEnabled = controlsEnabled
        self.isDefault = isDefault
        self.onSetDefault = onSetDefault
        self.scale = scale
    }
}

struct EnvironmentCarouselRenderSlot: Identifiable, Equatable {
    struct ID: Hashable {
        let environmentIndex: Int
        let cycle: Int
    }

    let id: ID
    let environmentIndex: Int
    let visualPosition: CGFloat
}

enum EnvironmentCarouselLayout {
    static func initialPosition(
        environments: [FeaturedEnvironment],
        cardDefaultEnvironment: SpatialSceneDomain.CinemaEnvironment
    ) -> CGFloat {
        CGFloat(environments.firstIndex { $0.environment == cardDefaultEnvironment } ?? 0)
    }

    static func renderSlots(
        environmentCount: Int,
        scrollPosition: CGFloat,
        maximumDistance: CGFloat
    ) -> [EnvironmentCarouselRenderSlot] {
        guard environmentCount > 0 else { return [] }
        if environmentCount == 1 {
            return [
                EnvironmentCarouselRenderSlot(
                    id: .init(environmentIndex: 0, cycle: 0),
                    environmentIndex: 0,
                    visualPosition: 0
                )
            ]
        }

        let count = CGFloat(environmentCount)

        return (0..<environmentCount).flatMap { index -> [EnvironmentCarouselRenderSlot] in
            let basePosition = CGFloat(index) - scrollPosition
            let minimumCycle = Int(ceil((-maximumDistance - basePosition) / count))
            let maximumCycle = Int(floor((maximumDistance - basePosition) / count))
            guard minimumCycle <= maximumCycle else { return [] }

            return (minimumCycle...maximumCycle).map { cycle in
                EnvironmentCarouselRenderSlot(
                    id: .init(environmentIndex: index, cycle: cycle),
                    environmentIndex: index,
                    visualPosition: basePosition + CGFloat(cycle) * count
                )
            }
        }
    }
}

nonisolated enum EnvironmentCarouselMotion {
    static func clamped(_ value: CGFloat, lowerBound: CGFloat, upperBound: CGFloat) -> CGFloat {
        max(lowerBound, min(upperBound, value))
    }

    static func smoothstep(_ progress: CGFloat) -> CGFloat {
        let clampedProgress = clamped(progress, lowerBound: 0, upperBound: 1)
        return clampedProgress * clampedProgress * (3 - 2 * clampedProgress)
    }

    static func xOffset(
        for position: CGFloat,
        metrics: DesignTokens.EnvironmentCarousel.Metrics
    ) -> CGFloat {
        let distance = abs(position)
        let sign: CGFloat = position < 0 ? -1 : 1
        let baseOffset = distance <= 1
            ? distance * metrics.centerCardGap
            : metrics.centerCardGap + (distance - 1) * metrics.outerCardGap
        return sign * (baseOffset + edgeExitProgress(for: distance) * metrics.edgeSlideOutDistance)
    }

    static func zOffset(
        for position: CGFloat,
        metrics: DesignTokens.EnvironmentCarousel.Metrics
    ) -> CGFloat {
        let distance = abs(position)
        let baseOffset = metrics.centerDepthOffset - distance * metrics.sideDepthOffset
        let edgeExitOffset = edgeExitProgress(for: distance) * metrics.edgeDepthRetreat
        return max(metrics.windowFrontClearance, baseOffset - edgeExitOffset)
    }

    static func cardOpacity(for position: CGFloat) -> CGFloat {
        let distance = abs(position)
        if distance <= DesignTokens.EnvironmentCarousel.fullOpacityDistance {
            return 1
        }
        if distance <= DesignTokens.EnvironmentCarousel.firstSideOpacityDistance {
            return interpolatedOpacity(
                from: 1,
                to: DesignTokens.EnvironmentCarousel.firstSideOpacity,
                distance: distance,
                start: DesignTokens.EnvironmentCarousel.fullOpacityDistance,
                end: DesignTokens.EnvironmentCarousel.firstSideOpacityDistance
            )
        }
        if distance <= DesignTokens.EnvironmentCarousel.fullFadeDistance {
            return interpolatedOpacity(
                from: DesignTokens.EnvironmentCarousel.firstSideOpacity,
                to: 0,
                distance: distance,
                start: DesignTokens.EnvironmentCarousel.firstSideOpacityDistance,
                end: DesignTokens.EnvironmentCarousel.fullFadeDistance
            )
        }
        return 0
    }

    static func detailVisibility(for position: CGFloat) -> CGFloat {
        let distance = abs(position)
        let start = DesignTokens.EnvironmentCarousel.detailRevealStart
        let complete = DesignTokens.EnvironmentCarousel.detailRevealComplete
        guard distance < start else { return 0 }
        let revealRange = start - complete
        guard revealRange > 0 else { return 1 }
        return smoothstep((start - distance) / revealRange)
    }

    static func atmosphericFade(for position: CGFloat) -> CGFloat {
        let distance = abs(position)
        let start = DesignTokens.EnvironmentCarousel.atmosphericFadeStart
        let end = DesignTokens.EnvironmentCarousel.atmosphericFadeEnd
        guard distance > start else { return 0 }
        let fadeRange = end - start
        guard fadeRange > 0 else { return DesignTokens.EnvironmentCarousel.atmosphericFadeMaxOpacity }
        let progress = smoothstep((distance - start) / fadeRange)
        let edgeBoost = edgeExitProgress(for: distance) * DesignTokens.EnvironmentCarousel.edgeAtmosphericBoost
        return min(1, progress * DesignTokens.EnvironmentCarousel.atmosphericFadeMaxOpacity + edgeBoost)
    }

    static func edgeExitProgress(for distance: CGFloat) -> CGFloat {
        let start = DesignTokens.EnvironmentCarousel.edgeExitStart
        let end = DesignTokens.EnvironmentCarousel.edgeExitEnd
        guard distance > start else { return 0 }
        let exitRange = end - start
        guard exitRange > 0 else { return 1 }
        let rawProgress = clamped((distance - start) / exitRange, lowerBound: 0, upperBound: 1)
        return rawProgress * rawProgress
    }

    static func zIndex(for position: CGFloat) -> Double {
        DesignTokens.EnvironmentCarousel.zIndexBase
            - Double(abs(position)) * DesignTokens.EnvironmentCarousel.zIndexDistanceStep
    }

    private static func interpolatedOpacity(
        from startOpacity: CGFloat,
        to endOpacity: CGFloat,
        distance: CGFloat,
        start: CGFloat,
        end: CGFloat
    ) -> CGFloat {
        let range = end - start
        guard range > 0 else { return endOpacity }
        let easedProgress = smoothstep((distance - start) / range)
        return startOpacity + (endOpacity - startOpacity) * easedProgress
    }
}

private struct EnvironmentCarouselCardSlot: View, Animatable {
    var visualPosition: CGFloat
    let environment: FeaturedEnvironment
    let effect: SpatialSceneDomain.EnvironmentEffect
    let isEnvironmentActive: Bool
    let isDragging: Bool
    let controlsEnabled: Bool
    let isDefault: Bool
    let scale: CGFloat
    let metrics: DesignTokens.EnvironmentCarousel.Metrics
    let onEffectChange: (SpatialSceneDomain.EnvironmentEffect) -> Void
    let onExpand: () -> Void
    let onSetDefault: () -> Void

    nonisolated var animatableData: CGFloat {
        get { visualPosition }
        set { visualPosition = newValue }
    }

    var body: some View {
        let distance = abs(visualPosition)
        let isCentered = distance < DesignTokens.EnvironmentCarousel.centerHitTestingDistance
        let detailVisibility = EnvironmentCarouselMotion.detailVisibility(for: visualPosition)
        let atmosphericFade = EnvironmentCarouselMotion.atmosphericFade(for: visualPosition)

        EnvironmentCard(
            environment: environment,
            effect: effect,
            isEnvironmentActive: isEnvironmentActive,
            detailVisibility: detailVisibility,
            atmosphericFade: atmosphericFade,
            allowsDetailInteraction: !isDragging,
            onEffectChange: onEffectChange,
            onExpand: onExpand,
            controlsEnabled: controlsEnabled,
            isDefault: isDefault,
            onSetDefault: onSetDefault,
            scale: scale
        )
        .allowsHitTesting(!isDragging && isCentered)
        .opacity(Double(EnvironmentCarouselMotion.cardOpacity(for: visualPosition)))
        .enchronSpatialOffset(z: EnvironmentCarouselMotion.zOffset(for: visualPosition, metrics: metrics))
        .offset(x: EnvironmentCarouselMotion.xOffset(for: visualPosition, metrics: metrics))
        .accessibilityHidden(!isCentered)
    }
}

struct EnvironmentCardCarousel: View {
#if DEBUG
    @Environment(PlaybackSessionModel.self) private var appModel
#endif
    var environments: [FeaturedEnvironment]
    var activeEnvironment: SpatialSceneDomain.CinemaEnvironment?
    var cardDefaultEnvironment: SpatialSceneDomain.CinemaEnvironment
    var isPresented: Bool
    var onSetDefault: (SpatialSceneDomain.CinemaEnvironment) -> Void
    var effect: SpatialSceneDomain.EnvironmentEffect
    var controlsEnabled: Bool
    var onCenterChange: (SpatialSceneDomain.CinemaEnvironment) -> Void
    var onEffectChange: (SpatialSceneDomain.EnvironmentEffect) -> Void
    var onToggle: () -> Void
    var availableWidth: CGFloat

    @State private var scrollPosition: CGFloat
    @State private var dragTranslation: CGFloat = 0
    @State private var isDragging = false
    @State private var isSettling = false
    @State private var motionGeneration = 0

    init(
        environments: [FeaturedEnvironment] = FeaturedEnvironment.catalog,
        activeEnvironment: SpatialSceneDomain.CinemaEnvironment? = nil,
        cardDefaultEnvironment: SpatialSceneDomain.CinemaEnvironment = .defaultCardEnvironment,
        isPresented: Bool = true,
        onSetDefault: @escaping (SpatialSceneDomain.CinemaEnvironment) -> Void = { _ in },
        effect: SpatialSceneDomain.EnvironmentEffect = .inactiveFallback,
        controlsEnabled: Bool = true,
        onCenterChange: @escaping (SpatialSceneDomain.CinemaEnvironment) -> Void = { _ in },
        onEffectChange: @escaping (SpatialSceneDomain.EnvironmentEffect) -> Void = { _ in },
        onToggle: @escaping () -> Void = {},
        availableWidth: CGFloat = DesignTokens.EnvironmentCarousel.referenceWindowWidth
    ) {
        self.environments = environments
        self.activeEnvironment = activeEnvironment
        self.cardDefaultEnvironment = cardDefaultEnvironment
        self.isPresented = isPresented
        self.onSetDefault = onSetDefault
        self.effect = effect
        self.controlsEnabled = controlsEnabled
        self.onCenterChange = onCenterChange
        self.onEffectChange = onEffectChange
        self.onToggle = onToggle
        self.availableWidth = availableWidth
        _scrollPosition = State(
            initialValue: EnvironmentCarouselLayout.initialPosition(
                environments: environments,
                cardDefaultEnvironment: cardDefaultEnvironment
            )
        )
    }

    private var compositionScale: CGFloat {
        availableWidth / DesignTokens.EnvironmentCarousel.referenceWindowWidth
    }

    private var metrics: DesignTokens.EnvironmentCarousel.Metrics {
        DesignTokens.EnvironmentCarousel.metrics(scale: compositionScale)
    }

    var body: some View {
        ZStack {
            Rectangle()
                .fill(.clear)
                .contentShape(Rectangle())
                .accessibilityElement(children: .ignore)
                .accessibilityIdentifier("EnvironmentCard-carousel")
                .accessibilityLabel("Environment carousel")
                .accessibilityValue(renderItems.min { abs($0.visualPosition) < abs($1.visualPosition) }?.environment.id ?? "")

            if environments.isEmpty {
                EmptyView()
            } else {
                ForEach(renderItems) { item in
                    EnvironmentCarouselCardSlot(
                        visualPosition: item.visualPosition,
                        environment: item.environment,
                        effect: effect,
                        isEnvironmentActive: activeEnvironment != nil,
                        isDragging: isDragging,
                        controlsEnabled: controlsEnabled,
                        isDefault: item.environment.environment == cardDefaultEnvironment,
                        scale: compositionScale,
                        metrics: metrics,
                        onEffectChange: onEffectChange,
                        onExpand: onToggle,
                        onSetDefault: { onSetDefault(item.environment.environment) }
                    )
                    .zIndex(EnvironmentCarouselMotion.zIndex(for: item.visualPosition))
                }
            }
        }
        .frame(width: metrics.stageWidth, height: metrics.stageHeight)
        .contentShape(Rectangle())
        .simultaneousGesture(dragGesture)
        .onAppear(perform: centerDefaultEnvironment)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            EnvironmentSceneMapping.evictAll()
        }
        .onChange(of: centeredEnvironment, initial: true) { _, environment in
            onCenterChange(environment)
        }
        .onChange(of: idlePrefetchEnvironment, initial: true) { _, environment in
            guard let environment else { return }
            EnvironmentSceneMapping.prefetchCardEnvironments(
                prioritizing: environment,
                owner: .app
            )
        }
        .onChange(of: isPresented) { _, presented in
            if presented {
                centerDefaultEnvironment()
            }
        }
    }

    private var centeredEnvironment: SpatialSceneDomain.CinemaEnvironment {
        renderItems.min { abs($0.visualPosition) < abs($1.visualPosition) }?
            .environment.environment ?? cardDefaultEnvironment
    }

    private var idlePrefetchEnvironment: SpatialSceneDomain.CinemaEnvironment? {
        guard isPresented, !isDragging, !isSettling else { return nil }
        return centeredEnvironment
    }

    private func centerDefaultEnvironment() {
        motionGeneration += 1
        dragTranslation = 0
        isDragging = false
        isSettling = false
        scrollPosition = EnvironmentCarouselLayout.initialPosition(
            environments: environments, cardDefaultEnvironment: cardDefaultEnvironment
        )
    }

    private var renderItems: [RenderItem] {
        EnvironmentCarouselLayout.renderSlots(
            environmentCount: environments.count,
            scrollPosition: currentScrollPosition,
            maximumDistance: activeRenderCardDistance
        ).map { slot in
            RenderItem(
                id: slot.id,
                visualPosition: slot.visualPosition,
                environment: environments[slot.environmentIndex]
            )
        }
    }

    private var activeRenderCardDistance: CGFloat {
        isDragging || isSettling ? Metrics.motionRenderCardDistance : Metrics.stableRenderCardDistance
    }

    private var currentScrollPosition: CGFloat {
        guard !environments.isEmpty else { return 0 }
        let gestureProgress = -dragTranslation / metrics.dragDistance
        return scrollPosition + gestureProgress
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: DesignTokens.Stroke.regular)
            .onChanged { value in
                if !isDragging {
#if DEBUG
                    appModel.recordSurfaceInputProbe("environmentHome drag=began", retention: .evidence)
#endif
                    motionGeneration += 1
                    isDragging = true
                    isSettling = false
                }
                dragTranslation = value.translation.width
            }
            .onEnded { value in
#if DEBUG
                appModel.recordSurfaceInputProbe("environmentHome drag=ended translation=\(value.translation.width)", retention: .evidence)
#endif
                let actualProgress = -value.translation.width / metrics.dragDistance
                let projectedProgress = -value.predictedEndTranslation.width / metrics.dragDistance
                let actualPosition = scrollPosition + actualProgress
                let projectedPosition = scrollPosition + projectedProgress
                let targetPosition = targetScrollPosition(
                    actualPosition: actualPosition,
                    projectedPosition: projectedPosition
                )
                let generation = motionGeneration

                isDragging = false
                isSettling = true
                withAnimation(
                    DesignTokens.AnimationToken.sceneCarouselSettle,
                    completionCriteria: .logicallyComplete
                ) {
                    dragTranslation = 0
                    scrollPosition = targetPosition
                } completion: {
                    guard generation == motionGeneration else {
                        return
                    }
                    isSettling = false
                }
            }
    }

    private func targetScrollPosition(actualPosition: CGFloat, projectedPosition: CGFloat) -> CGFloat {
        let actualDelta = actualPosition - scrollPosition
        let rawProjectedDelta = projectedPosition - scrollPosition
        let projectedDelta = EnvironmentCarouselMotion.clamped(
            rawProjectedDelta,
            lowerBound: actualDelta - Metrics.maximumPredictedStepLead,
            upperBound: actualDelta + Metrics.maximumPredictedStepLead
        )
        let dominantDelta = abs(projectedDelta) > abs(actualDelta) ? projectedDelta : actualDelta
        let boundedDelta = EnvironmentCarouselMotion.clamped(
            dominantDelta,
            lowerBound: -Metrics.maximumStepPerGesture,
            upperBound: Metrics.maximumStepPerGesture
        )
        let roundedDelta = boundedDelta.rounded()

        if roundedDelta == 0, abs(boundedDelta) > Metrics.snapThreshold {
            return scrollPosition + (boundedDelta > 0 ? 1 : -1)
        }

        return scrollPosition + roundedDelta
    }

    private enum Metrics {
        static let snapThreshold: CGFloat = DesignTokens.EnvironmentCarousel.snapThreshold
        static let maximumPredictedStepLead: CGFloat = DesignTokens.EnvironmentCarousel.maximumPredictedStepLead
        static let maximumStepPerGesture: CGFloat = DesignTokens.EnvironmentCarousel.maximumStepPerGesture
        static let stableRenderCardDistance: CGFloat = DesignTokens.EnvironmentCarousel.stableRenderCardDistance
        static let motionRenderCardDistance: CGFloat = DesignTokens.EnvironmentCarousel.motionRenderCardDistance
    }

    private struct RenderItem: Identifiable {
        let id: EnvironmentCarouselRenderSlot.ID
        let visualPosition: CGFloat
        let environment: FeaturedEnvironment
    }
}
