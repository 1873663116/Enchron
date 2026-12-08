import SwiftUI

public struct GridCard: View {
    private enum Variant {
        case video(artworkURL: URL?, fileSize: String, duration: String, badges: [String], watchedProgress: Double?)
        case folder(count: Int?)
        case poster(artworkURL: URL?, watchedProgress: Double?, unplayedCount: Int?)
        case episode(EpisodeState)
    }

    public enum SkeletonVariant { case video, folder, poster, episode }

    struct PosterState: Sendable {
        let artworkURL: URL?
        let watchedProgress: Double?
        let unplayedCount: Int?

        nonisolated init(artworkURL: URL?, watchedProgress: Double?, unplayedCount: Int?) {
            self.artworkURL = artworkURL
            self.watchedProgress = GridCard.clampedProgress(watchedProgress)
            self.unplayedCount = unplayedCount.flatMap { $0 > 0 ? $0 : nil }
        }
    }

    struct EpisodeState {
        let artworkURL: URL?
        let numberLabel, overview, duration: String?
        let watchedProgress: Double?
    }

    @Namespace private var hoverNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isSkeletonPulsing = false

    private let title: String
    private let variant: Variant
    private let explicitIdentifier: String?
    private let selectionEnabled, isSelected, isSkeleton: Bool
    private let action: (() -> Void)?

    private nonisolated static func clampedProgress(_ progress: Double?) -> Double? {
        progress.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil }
    }

    public static func video(
        title: String, artworkURL: URL? = nil, fileSize: String, duration: String,
        badges: [String] = [], watchedProgress: Double? = nil, accessibilityIdentifier: String? = nil,
        selectionEnabled: Bool = false, isSelected: Bool = false, action: (() -> Void)? = nil
    ) -> GridCard {
        GridCard(
            title: title,
            variant: .video(artworkURL: artworkURL, fileSize: fileSize, duration: duration, badges: badges, watchedProgress: watchedProgress),
            explicitIdentifier: accessibilityIdentifier, selectionEnabled: selectionEnabled,
            isSelected: isSelected, isSkeleton: false, action: action
        )
    }

    public static func folder(title: String, count: Int?, accessibilityIdentifier: String? = nil, action: (() -> Void)? = nil) -> GridCard {
        GridCard(
            title: title, variant: .folder(count: count), explicitIdentifier: accessibilityIdentifier,
            selectionEnabled: false, isSelected: false, isSkeleton: false, action: action
        )
    }

    public static func poster(
        title: String, artworkURL: URL?, watchedProgress: Double? = nil, unplayedCount: Int? = nil,
        accessibilityIdentifier: String? = nil, selectionEnabled: Bool = false, isSelected: Bool = false, action: (() -> Void)? = nil
    ) -> GridCard {
        GridCard(
            title: title,
            variant: .poster(artworkURL: artworkURL, watchedProgress: clampedProgress(watchedProgress), unplayedCount: unplayedCount.flatMap { $0 > 0 ? $0 : nil }),
            explicitIdentifier: accessibilityIdentifier, selectionEnabled: selectionEnabled,
            isSelected: isSelected, isSkeleton: false, action: action
        )
    }

    public static func episode(
        title: String, numberLabel: String? = nil, overview: String? = nil, duration: String? = nil,
        artworkURL: URL?, watchedProgress: Double? = nil, accessibilityIdentifier: String? = nil, action: (() -> Void)? = nil
    ) -> GridCard {
        GridCard(
            title: title,
            variant: .episode(EpisodeState(artworkURL: artworkURL, numberLabel: numberLabel, overview: overview, duration: duration, watchedProgress: clampedProgress(watchedProgress))),
            explicitIdentifier: accessibilityIdentifier, selectionEnabled: false,
            isSelected: false, isSkeleton: false, action: action
        )
    }

    public static func skeleton(_ variant: SkeletonVariant) -> GridCard {
        let cardVariant: Variant = switch variant {
        case .video: .video(artworkURL: nil, fileSize: "0 GB", duration: "0:00:00", badges: [], watchedProgress: nil)
        case .folder: .folder(count: 0)
        case .poster: .poster(artworkURL: nil, watchedProgress: nil, unplayedCount: nil)
        case .episode: .episode(EpisodeState(artworkURL: nil, numberLabel: "Episode 1", overview: "Placeholder episode overview text.", duration: "30 min", watchedProgress: nil))
        }
        return GridCard(
            title: "Placeholder card title", variant: cardVariant, explicitIdentifier: nil,
            selectionEnabled: false, isSelected: false, isSkeleton: true, action: nil
        )
    }

    private var variantKey: String {
        switch variant {
        case .video: "video"
        case .folder: "folder"
        case .poster: "poster"
        case .episode: "episode"
        }
    }

    private var resolvedIdentifier: String { explicitIdentifier ?? "grid-card-\(variantKey)-\(title)" }
    private var resolvedLabel: String { "\(title), \(variantKey)" }
    private var hoverActivationGroup: EnchronHoverGroup { EnchronHoverGroup(id: "grid-card-thumbnail-info", in: hoverNamespace, behavior: .activatesGroup) }
    private var hoverRevealGroup: EnchronHoverGroup { EnchronHoverGroup(id: "grid-card-thumbnail-info", in: hoverNamespace, behavior: .followsGroup) }

    public var body: some View {
        Group {
            if isSkeleton {
                cardVisual
                    .redacted(reason: .placeholder)
                    .opacity(isSkeletonPulsing ? DesignTokens.Card.skeletonMinimumOpacity : 1)
                    .task(id: reduceMotion) {
                        if reduceMotion { isSkeletonPulsing = false } else { withAnimation(DesignTokens.AnimationToken.skeleton) { isSkeletonPulsing = true } }
                    }
                    .accessibilityHidden(true)
            } else if let action {
                cardVisual
                    .onTapGesture(perform: action)
                    .accessibilityElement(children: .ignore)
                    .accessibilityIdentifier(resolvedIdentifier)
                    .accessibilityLabel(resolvedLabel)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityValue(isSelected ? "Selected" : "Not selected", isEnabled: selectionEnabled)
                    .accessibilityAction { action() }
            } else {
                cardVisual
                    .accessibilityElement(children: .ignore)
                    .accessibilityIdentifier(resolvedIdentifier)
                    .accessibilityLabel(resolvedLabel)
                    .accessibilityAddTraits(.isButton)
            }
        }
        .layoutValue(key: FlowGridItemSizeKey.self, value: cardSize)
    }

    private var cardVisual: some View {
        let shape = DesignTokens.ShapeToken.card
        return ZStack {
            VStack(alignment: .leading, spacing: 0) {
                thumbnailContent(shape)
                    .frame(width: cardWidth, height: thumbnailHeight)
                    .clipShape(shape)
                    .enchronHoverContentShape(shape)
                    .enchronHoverEffect(.highlight, in: hoverActivationGroup)
                    .overlay(alignment: .topTrailing) {
                        if selectionEnabled { selectionIndicator.padding(DesignTokens.Spacing.sm) }
                    }
                if let caption = captionBelowThumbnail {
                    Text(caption)
                        .font(DesignTokens.Typography.headline)
                        .lineLimit(1).truncationMode(.tail)
                        .frame(maxWidth: .infinity, minHeight: DesignTokens.Card.captionLineHeight, maxHeight: DesignTokens.Card.captionLineHeight, alignment: .leading)
                        .padding(.horizontal, DesignTokens.Card.paddingH)
                        .padding(.vertical, DesignTokens.Card.paddingV)
                }
            }
            if selectionEnabled && isSelected {
                shape.strokeBorder(DesignTokens.Theme.accent, lineWidth: DesignTokens.Stroke.bold).allowsHitTesting(false)
            }
        }
        .frame(width: cardWidth)
        .clipShape(shape)
        .contentShape(.contextMenuPreview, shape)
        .contentShape(shape)
        .background { if selectionEnabled && isSelected { shape.fill(DesignTokens.Surface.selected) } }
        .animation(DesignTokens.AnimationToken.selection, value: isSelected)
    }

    private var cardWidth: CGFloat {
        switch variant {
        case .episode: DesignTokens.Card.stillWidth
        case .poster: DesignTokens.Card.posterWidth
        case .video, .folder: DesignTokens.Card.gridMin
        }
    }

    private var thumbnailHeight: CGFloat {
        switch variant {
        case .poster: DesignTokens.Card.posterHeight
        case .episode: DesignTokens.Card.stillHeight
        case .video, .folder: DesignTokens.Card.thumbnailHeight
        }
    }

    private var captionBelowThumbnail: String? {
        if case let .episode(episode) = variant { return episode.numberLabel }
        return title
    }

    private var cardSize: CGSize {
        let captionHeight = captionBelowThumbnail == nil ? 0 : DesignTokens.Card.captionLineHeight + 2 * DesignTokens.Card.paddingV
        return CGSize(width: cardWidth, height: thumbnailHeight + captionHeight)
    }

    private var selectionIndicator: some View {
        ZStack {
            Circle().fill(isSelected ? DesignTokens.Theme.accent : DesignTokens.Surface.overlay)
            Circle().strokeBorder(
                isSelected ? DesignTokens.Theme.accent : DesignTokens.Surface.accessoryText,
                lineWidth: isSelected ? DesignTokens.Stroke.bold : DesignTokens.Stroke.regular
            )
            if isSelected {
                Image(systemName: "checkmark").font(DesignTokens.SymbolSize.compact).foregroundStyle(.white)
            }
        }
        .frame(width: DesignTokens.Interactive.compact, height: DesignTokens.Interactive.compact)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func thumbnailContent(_ shape: RoundedRectangle) -> some View {
        if isSkeleton {
            shape.fill(DesignTokens.Surface.elevated)
        } else {
            switch variant {
            case let .video(artworkURL, fileSize, duration, badges, watchedProgress):
                AsyncArtworkImage(url: artworkURL)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).clipped().background(DesignTokens.Surface.elevated)
                    .overlay(alignment: .topTrailing) {
                        if !badges.isEmpty {
                            HStack(spacing: DesignTokens.Spacing.xxs) { ForEach(badges, id: \.self) { thumbnailBadge($0) } }
                                .padding(DesignTokens.Spacing.sm)
                                .enchronHoverOpacity(active: 1, inactive: 0, in: hoverRevealGroup, animation: DesignTokens.AnimationToken.controlsTransition)
                                .allowsHitTesting(false)
                        }
                    }
                    .overlay { videoCaption(fileSize: fileSize, duration: duration) }
                    .overlay { if let watchedProgress { watchedProgressBar(watchedProgress) } }
            case let .folder(count):
                shape.fill(DesignTokens.Surface.elevated)
                    .overlay(alignment: .center) { thumbnailPlaceholderIcon("folder.fill") }
                    .overlay(alignment: .bottomLeading) {
                        if let count {
                            HStack {
                                Text("\(count) items").font(DesignTokens.Typography.metadata).foregroundStyle(DesignTokens.Surface.supportingText)
                                Spacer(minLength: 0)
                            }
                            .padding(DesignTokens.Spacing.sm)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                            .enchronHoverOpacity(active: 1, inactive: 0, in: hoverRevealGroup, animation: DesignTokens.AnimationToken.controlsTransition)
                            .allowsHitTesting(false)
                        }
                    }
            case let .poster(artworkURL, watchedProgress, unplayedCount):
                AsyncArtworkImage(url: artworkURL)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).clipped().background(DesignTokens.Theme.surfaceContainerHighest)
                    .overlay(alignment: .topTrailing) {
                        if let unplayedCount {
                            thumbnailBadge("\(unplayedCount)").enchronSpatialOffset(z: DesignTokens.Spacing.xs).padding(DesignTokens.Spacing.sm)
                        }
                    }
                    .overlay { if let watchedProgress { watchedProgressBar(watchedProgress) } }
            case let .episode(episode):
                AsyncArtworkImage(url: episode.artworkURL)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).clipped().background(DesignTokens.Theme.surfaceContainerHighest)
                    .overlay { episodeCaption(episode) }
                    .overlay { if let watchedProgress = episode.watchedProgress { watchedProgressBar(watchedProgress) } }
            }
        }
    }

    private func episodeCaption(_ episode: EpisodeState) -> some View {
        thumbnailCaption {
            if let overview = episode.overview, !overview.isEmpty {
                ViewThatFits(in: .vertical) {
                    episodeCaptionText(episode, overviewLineLimit: 5)
                    episodeCaptionText(episode, overviewLineLimit: 3)
                    episodeCaptionText(episode, overviewLineLimit: 1)
                    episodeCaptionText(episode, overviewLineLimit: 0)
                }
            } else {
                episodeCaptionText(episode, overviewLineLimit: 0)
            }
        }
    }

    private func videoCaption(fileSize: String, duration: String) -> some View {
        thumbnailCaption {
            captionBlock {
                HStack(alignment: .firstTextBaseline) {
                    captionDuration(duration)
                    Spacer(minLength: DesignTokens.Spacing.xs)
                    if !fileSize.isEmpty {
                        Text(fileSize).font(DesignTokens.Typography.metadata).foregroundStyle(DesignTokens.Surface.supportingText)
                    }
                }
            }
        }
    }

    private func thumbnailCaption<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .thumbnailTextScrim(maximumHeight: thumbnailHeight)
            .frame(width: cardWidth, height: thumbnailHeight, alignment: .bottomLeading)
            .clipped()
            .enchronHoverOpacity(
                active: 1,
                inactive: 0,
                in: hoverRevealGroup,
                animation: DesignTokens.AnimationToken.controlsTransition
            )
            .allowsHitTesting(false)
    }

    private func episodeCaptionText(_ episode: EpisodeState, overviewLineLimit: Int) -> some View {
        captionBlock {
            captionTitle
            if let overview = episode.overview, overviewLineLimit > 0 {
                Text(overview).font(DesignTokens.Typography.metadata.leading(.tight))
                    .foregroundStyle(DesignTokens.Surface.supportingText).lineLimit(overviewLineLimit)
            }
            if let duration = episode.duration { captionDuration(duration) }
        }
    }

    private func captionBlock<Rows: View>(@ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) { rows() }
            .multilineTextAlignment(.leading)
            .frame(width: cardWidth - 2 * DesignTokens.Spacing.sm, alignment: .leading)
            .padding(.horizontal, DesignTokens.Spacing.sm)
            .padding(.bottom, DesignTokens.Spacing.sm)
            .padding(.top, DesignTokens.Spacing.xs)
    }

    private var captionTitle: some View {
        Text(title).font(DesignTokens.Typography.headline).lineLimit(2).truncationMode(.tail)
    }

    @ViewBuilder
    private func captionDuration(_ duration: String) -> some View {
        if !duration.isEmpty {
            Label(duration, systemImage: "play.fill").labelStyle(.titleAndIcon)
                .font(DesignTokens.Typography.metadata).padding(.top, DesignTokens.Spacing.xxs)
        }
    }

    private func thumbnailBadge(_ text: String) -> some View {
        Text(text).font(DesignTokens.Typography.badge).foregroundStyle(DesignTokens.Surface.supportingText)
            .padding(.horizontal, DesignTokens.Spacing.xs).padding(.vertical, DesignTokens.Spacing.xxs)
            .enchronGlassBadge()
    }

    private func watchedProgressBar(_ progress: Double) -> some View {
        watchedEdgeProgressVisual(progress)
            .enchronHoverOpacity(
                active: 1,
                inactive: 0,
                in: hoverRevealGroup,
                animation: DesignTokens.AnimationToken.controlsTransition
            )
    }

    private func thumbnailPlaceholderIcon(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: DesignTokens.Card.placeholderIconSize))
            .foregroundStyle(DesignTokens.Surface.supportingText)
    }
}

private struct ThumbnailTextScrim: ViewModifier {
    let maximumHeight: CGFloat

    func body(content: Content) -> some View {
        content.background {
            GeometryReader { proxy in
                let scrimHeight = maximumHeight * DesignTokens.Surface.textScrimCoverageFraction
                let plateauHeight = proxy.size.height * DesignTokens.Surface.textScrimPlateauFraction
                let leadFraction = 1 - plateauHeight / max(scrimHeight, 1)
                Rectangle()
                    .fill(DesignTokens.Surface.textScrimMaterial)
                    .mask {
                        LinearGradient(
                            stops: DesignTokens.Surface.textScrimStops(leadFraction: leadFraction),
                            startPoint: .top, endPoint: .bottom
                        )
                    }
                    .frame(width: proxy.size.width, height: scrimHeight)
                    .offset(y: proxy.size.height - scrimHeight)
            }
        }
    }
}

extension View {
    func thumbnailTextScrim(maximumHeight: CGFloat) -> some View { modifier(ThumbnailTextScrim(maximumHeight: maximumHeight)) }
}

func watchedEdgeProgressVisual(_ progress: Double) -> some View {
    let clamped = max(0, min(1, progress))
    return GeometryReader { proxy in
        Rectangle()
            .fill(DesignTokens.Theme.accent)
            .frame(width: proxy.size.width * clamped, height: DesignTokens.ProgressBar.watchedEdgeHeight)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            .clipShape(DesignTokens.ShapeToken.card)
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
}
