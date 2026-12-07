import DesignSystem
import RealityKit
import SwiftUI
import simd

@MainActor
public enum ImmersivePlaybackControlsAttachmentPolicy {
    static let breakthroughEffect: BreakthroughEffect = .prominent

    static func isVisible(
        presentation: PlaybackPresentation,
        controlsVisible: Bool,
        transitionIsActive: Bool
    ) -> Bool {
        guard controlsVisible else { return false }
        _ = transitionIsActive
        return switch presentation {
        case .docked, .panorama:
            true
        case .window, .portal:
            false
        }
    }

    static func subtitleReservedBottomFraction(
        presentation: PlaybackPresentation,
        controlsVisible: Bool
    ) -> Float {
        guard presentation.usesImmersiveSpace, controlsVisible else { return 0 }
        return PlaybackSubtitlePlacement.panoramaControlsReservedBottomFraction
    }

    static func hostedPresentation(
        requestedPresentation: PlaybackPresentation,
        transition: PlaybackPresentationTransition?
    ) -> PlaybackPresentation {
        if let transition,
           transition.previousPresentation.usesImmersiveSpace,
           transition.targetPresentation.usesMainWindow {
            return transition.previousPresentation
        }
        return requestedPresentation
    }
}

struct ImmersivePlaybackControlsPlacementState: Equatable {
    enum Action: Equatable {
        case none
        case place(revision: UInt64)
        case hide(lastPlacementRevision: UInt64)
    }

    enum Placement: Equatable {
        case headAnchor(revision: UInt64)
        case fallback(revision: UInt64)
    }

    private(set) var isVisible = false
    private(set) var placementRevision: UInt64 = 0
    private(set) var pendingPlacementRevision: UInt64?

    mutating func setVisible(_ visible: Bool) -> Action {
        guard visible != isVisible else { return .none }
        isVisible = visible
        if visible {
            placementRevision &+= 1
            pendingPlacementRevision = placementRevision
            return .place(revision: placementRevision)
        }
        pendingPlacementRevision = nil
        return .hide(lastPlacementRevision: placementRevision)
    }

    mutating func resolvePlacement(headAnchorIsAvailable: Bool) -> Placement? {
        guard isVisible, let revision = pendingPlacementRevision else {
            return nil
        }
        pendingPlacementRevision = nil
        if headAnchorIsAvailable {
            return .headAnchor(revision: revision)
        }
        return .fallback(revision: revision)
    }
}

enum ImmersivePlaybackControlsPlacementGeometry {
    static let degenerateHorizontalLength: Float = 1e-4

    static func headYaw(_ originFromAnchorTransform: simd_float4x4) -> Float {
        let forward = normalized(-axis(2, of: originFromAnchorTransform))
        let horizontalForward = SIMD2<Float>(forward.x, forward.z)
        if simd_length(horizontalForward) >= degenerateHorizontalLength {
            return yaw(ofHorizontal: horizontalForward)
        }
        let up = normalized(axis(1, of: originFromAnchorTransform))
        let proxy = forward.y < 0 ? up : -up
        let horizontalProxy = SIMD2<Float>(proxy.x, proxy.z)
        guard simd_length(horizontalProxy) >= degenerateHorizontalLength else {
            return 0
        }
        return yaw(ofHorizontal: horizontalProxy)
    }

    static func transform(
        originFromAnchorTransform: simd_float4x4,
        forwardOffsetMeters: Float,
        verticalOffsetMeters: Float,
        tiltRadians: Float,
        panelScale: Float
    ) -> Transform {
        let yaw = simd_quatf(
            angle: headYaw(originFromAnchorTransform),
            axis: SIMD3<Float>(0, 1, 0)
        )
        let forward = normalized(-axis(2, of: originFromAnchorTransform))
        let pitch = simd_quatf(
            angle: asin(min(max(forward.y, -1), 1)),
            axis: SIMD3<Float>(1, 0, 0)
        )
        let gaze = yaw * pitch
        let tilt = simd_quatf(
            angle: -tiltRadians,
            axis: SIMD3<Float>(1, 0, 0)
        )
        let head = axis(3, of: originFromAnchorTransform)
        let offset = gaze.act(
            SIMD3<Float>(0, verticalOffsetMeters, forwardOffsetMeters)
        )
        return Transform(
            scale: SIMD3<Float>(repeating: panelScale),
            rotation: gaze * tilt,
            translation: head + offset
        )
    }

    private static func yaw(ofHorizontal horizontal: SIMD2<Float>) -> Float {
        atan2(-horizontal.x, -horizontal.y)
    }

    private static func axis(
        _ index: Int,
        of matrix: simd_float4x4
    ) -> SIMD3<Float> {
        let column = matrix[index]
        return SIMD3<Float>(column.x, column.y, column.z)
    }

    private static func normalized(_ vector: SIMD3<Float>) -> SIMD3<Float> {
        let length = simd_length(vector)
        guard length > 0 else { return vector }
        return vector / length
    }
}

@MainActor
final class ImmersivePlaybackControlsAttachmentController {
    static let attachmentID = "immersivePlaybackControlsAttachment"
    static let forwardOffsetMeters: Float = -2
    static let verticalOffsetMeters: Float = -0.8
    static let panelTiltRadians: Float = 7 * .pi / 180
    static let panelScale: Float = 2.43

    var lockedControlsTransform: Transform? {
        placementState.isVisible ? lockedTransform : nil
    }

    private weak var appModel: PlaybackSessionModel?
    private var attachmentEntity: Entity?
    private var headPoseSource: HeadPoseSource?
    private var placementState = ImmersivePlaybackControlsPlacementState()
    private var lockedTransform: Transform?

    func attach(
        _ entity: Entity,
        appModel: PlaybackSessionModel,
        headPoseSource: HeadPoseSource
    ) {
        self.appModel = appModel
        if self.headPoseSource !== headPoseSource {
            self.headPoseSource?.release(self)
            self.headPoseSource = headPoseSource
        }
        if attachmentEntity !== entity {
            if let attachmentEntity {
                setEnabled(
                    false,
                    on: attachmentEntity,
                    writer: "ImmersivePlaybackControlsAttachmentController.attach.replaced"
                )
            }
            attachmentEntity = entity
            entity.name = "EnchronImmersivePlaybackControls"
            setEnabled(
                false,
                on: entity,
                writer: "ImmersivePlaybackControlsAttachmentController.attach.initial"
            )
            entity.components.set(OpacityComponent(opacity: 0))
            if placementState.isVisible, let lockedTransform {
                applyLockedTransform(lockedTransform, to: entity)
            }
        }
        retainHeadPoseIfNeeded()
        placeForPendingVisibilityRiseIfPossible()
    }

    func setVisible(_ visible: Bool) {
        switch placementState.setVisible(visible) {
        case .none:
            break
        case let .place(revision):
            lockedTransform = nil
            hideAttachment(
                writer: "ImmersivePlaybackControlsAttachmentController.setVisible.place"
            )
            appModel?.recordSurfaceInputProbe(
                "immersiveControlsAttachment placementRequested revision=\(revision)",
                retention: .evidence
            )
            retainHeadPoseIfNeeded()
            placeForPendingVisibilityRiseIfPossible()
        case let .hide(lastPlacementRevision):
            lockedTransform = nil
            fadeOutAttachment(revision: lastPlacementRevision)
            appModel?.recordSurfaceInputProbe(
                "immersiveControlsAttachment placementStopped"
                    + " revision=\(lastPlacementRevision) reason=hidden",
                retention: .evidence
            )
        }
    }

    func contains(_ entity: Entity) -> Bool {
        var current: Entity? = entity
        while let candidate = current {
            if candidate === attachmentEntity { return true }
            current = candidate.parent
        }
        return false
    }

    func stop() {
        headPoseSource?.release(self)
        headPoseSource = nil
        lockedTransform = nil
        placementState = ImmersivePlaybackControlsPlacementState()
        hideAttachment(writer: "ImmersivePlaybackControlsAttachmentController.stop")
        attachmentEntity = nil
    }

    private func retainHeadPoseIfNeeded() {
        guard attachmentEntity != nil, let headPoseSource else { return }
        headPoseSource.retain(
            self,
            onReady: { [weak self] in
                self?.placeForPendingVisibilityRiseIfPossible()
            },
            onFailure: { [weak self] reason in
                self?.appModel?.recordSurfaceInputProbe(
                    "immersiveControlsAttachment trackingFailed=\(reason)"
                )
            }
        )
    }

    private func placeForPendingVisibilityRiseIfPossible() {
        guard placementState.isVisible,
              placementState.pendingPlacementRevision != nil,
              let attachmentEntity else {
            return
        }

        let revision = placementState.pendingPlacementRevision!
        let headPose: (originTransform: simd_float4x4?, fallbackReason: String)
        if let headPoseSource, headPoseSource.isRunning {
            let reading = headPoseSource.pose()
            appModel?.recordSurfaceInputProbe(
                "immersiveControlsAttachment headPoseQueried revision=\(revision)",
                retention: .evidence
            )
            switch reading {
            case let .pose(originFromAnchorTransform):
                headPose = (originFromAnchorTransform, "")
            case let .unavailable(reason):
                headPose = (nil, reason)
            }
        } else {
            headPose = (nil, HeadPoseSource.Reading.trackingUnavailableReason)
        }
        guard let placement = placementState.resolvePlacement(
            headAnchorIsAvailable: headPose.originTransform != nil
        ) else {
            return
        }

        let originFromAnchorTransform: simd_float4x4
        switch placement {
        case .headAnchor:
            originFromAnchorTransform = headPose.originTransform!
        case .fallback:
            originFromAnchorTransform = matrix_identity_float4x4
            appModel?.recordSurfaceInputProbe(
                "immersiveControlsAttachment placementFallback"
                    + " reason=\(headPose.fallbackReason) revision=\(revision)",
                retention: .evidence
            )
        }

        let transform = ImmersivePlaybackControlsPlacementGeometry.transform(
            originFromAnchorTransform: originFromAnchorTransform,
            forwardOffsetMeters: Self.forwardOffsetMeters,
            verticalOffsetMeters: Self.verticalOffsetMeters,
            tiltRadians: Self.panelTiltRadians,
            panelScale: Self.panelScale
        )
        lockedTransform = transform
        applyLockedTransform(transform, to: attachmentEntity)
        appModel?.recordSurfaceInputProbe(
            "immersiveControlsAttachment placementApplied revision=\(revision)",
            retention: .evidence
        )
        appModel?.recordSurfaceInputProbe(
            "immersiveControlsAttachment placementStopped"
                + " revision=\(revision) reason=worldLocked",
            retention: .evidence
        )
    }

    private func applyLockedTransform(_ transform: Transform, to entity: Entity) {
        entity.transform = transform
        setEnabled(
            true,
            on: entity,
            writer: "ImmersivePlaybackControlsAttachmentController.applyLockedTransform"
        )
        Entity.animate(DesignTokens.AnimationToken.controlsTransition) {
            entity.components[OpacityComponent.self]?.opacity = 1
        }
    }

    private func fadeOutAttachment(revision: UInt64) {
        guard let entity = attachmentEntity else { return }
        Entity.animate(DesignTokens.AnimationToken.controlsTransition) {
            entity.components[OpacityComponent.self]?.opacity = 0
        } completion: { [weak self, weak entity] in
            guard let self, let entity,
                  self.attachmentEntity === entity,
                  self.placementState.isVisible == false,
                  self.placementState.placementRevision == revision else { return }
            self.setEnabled(
                false,
                on: entity,
                writer: "ImmersivePlaybackControlsAttachmentController.fadeOutAttachment"
            )
        }
    }

    private func hideAttachment(writer: String) {
        attachmentEntity?.components.set(OpacityComponent(opacity: 0))
        if let attachmentEntity {
            setEnabled(false, on: attachmentEntity, writer: writer)
        }
    }

    private func setEnabled(
        _ value: Bool,
        on entity: Entity,
        writer: String
    ) {
        let previous = entity.isEnabled
        entity.isEnabled = value
        guard previous != entity.isEnabled else { return }
        appModel?.recordSurfaceInputProbe(
            "entityEnablementWrite writer=\(writer)"
                + " entity=\(ObjectIdentifier(entity))"
                + " name=\(entity.name.isEmpty ? "unnamed" : entity.name)"
                + " value=\(value)"
                + " activeAfterWrite=\(entity.isActive)"
        )
    }
}
