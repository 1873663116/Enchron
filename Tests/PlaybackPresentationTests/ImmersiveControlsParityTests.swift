import Foundation
import PlaybackCore
@testable import Playback
import RealityKit
import Testing
@testable import Enchron
import simd

@MainActor
@Suite("Immersive controls parity")
struct ImmersiveControlsParityTests {
    @Test("docked and panorama share control visibility and spatial input ownership")
    func controlsVisibilityAndInputOwnershipParity() throws {
        typealias Policy = ImmersivePlaybackControlsAttachmentPolicy
        for controlsVisible in [false, true] {
            for transitionIsActive in [false, true] {
                #expect(
                    Policy.isVisible(
                        presentation: .docked,
                        controlsVisible: controlsVisible,
                        transitionIsActive: transitionIsActive
                    ) == Policy.isVisible(
                        presentation: .panorama,
                        controlsVisible: controlsVisible,
                        transitionIsActive: transitionIsActive
                    )
                )
            }
        }
        #expect(Policy.isVisible(presentation: .panorama, controlsVisible: true, transitionIsActive: true))
        #expect(!Policy.isVisible(presentation: .panorama, controlsVisible: false, transitionIsActive: false))

        let dockedSurface = PlaybackDockedInteractionSurface.makeEntity()
        let panoramaPanel = try #require(PlaybackPanoramaInteractionSurface.makeEntity().children.first)
        for isStreaming in [false, true] {
            #expect((PlaybackSurfaceInputOwnership.owner(for: .docked, isStreamingPlayback: isStreaming) != nil) == !isStreaming)
            #expect((PlaybackSurfaceInputOwnership.owner(for: .panorama, isStreamingPlayback: isStreaming) != nil) == !isStreaming)
            #expect(
                PlaybackSurfaceInputOwnership.acceptsSpatialTapTarget(
                    dockedSurface,
                    for: .docked,
                    isStreamingPlayback: isStreaming
                ) == !isStreaming
            )
            #expect(
                PlaybackSurfaceInputOwnership.acceptsSpatialTapTarget(
                    panoramaPanel,
                    for: .panorama,
                    isStreamingPlayback: isStreaming
                ) == !isStreaming
            )
        }
        #expect(!PlaybackSurfaceInputOwnership.acceptsSpatialTapTarget(dockedSurface, for: .panorama, isStreamingPlayback: false))
        #expect(!PlaybackSurfaceInputOwnership.acceptsSpatialTapTarget(panoramaPanel, for: .docked, isStreamingPlayback: false))
    }

    @Test("panorama subtitles pin above visible controls even outside the gaze cone")
    func panoramaSubtitlesPinAboveControls() {
        typealias Gaze = LazyGazeFollow.Gaze
        let forward = Gaze(yaw: 0, pitch: 0)
        let dock = Gaze(yaw: -40 * .pi / 180, pitch: -10 * .pi / 180)
        #expect(LazyGazeFollow.distance(from: forward, to: dock) > LazyGazeFollow.dockCaptureRadians)

        var pinned = LazyGazeFollow()
        pinned.advance(head: forward, dock: dock, deltaTime: 1 / 90, dockIsPinned: true)
        #expect(pinned.isDocked)
        for _ in 0..<270 {
            pinned.advance(head: forward, dock: dock, deltaTime: 1 / 90, dockIsPinned: true)
        }
        #expect(pinned.isDocked && abs(pinned.pitch - dock.pitch) < LazyGazeFollow.settleRadians)

        var free = LazyGazeFollow()
        for _ in 0..<10 {
            free.advance(head: forward, dock: dock, deltaTime: 1 / 90)
        }
        #expect(!free.isDocked)
    }

    @Test("visible immersive controls reserve panorama subtitle space above them")
    func panoramaSubtitleReservesControlsSpace() {
        typealias Policy = ImmersivePlaybackControlsAttachmentPolicy
        #expect(Policy.subtitleReservedBottomFraction(presentation: .panorama, controlsVisible: false) == 0)
        #expect(
            Policy.subtitleReservedBottomFraction(presentation: .panorama, controlsVisible: true)
                == PlaybackSubtitlePlacement.panoramaControlsReservedBottomFraction
        )
        #expect(Policy.subtitleReservedBottomFraction(presentation: .window, controlsVisible: true) == 0)
        #expect(PlaybackSubtitlePlacement.panoramaControlsReservedBottomFraction > 0)

        let frame = PlaybackSubtitleFrame(
            kind: .coreText,
            canvasWidth: 1_920,
            canvasHeight: 1_080,
            contentX: 928,
            contentY: 1_000,
            contentWidth: 64,
            contentHeight: 16,
            bytesPerRow: 256,
            premultipliedBGRA: Data(count: 0),
            changeIdentifier: 1
        )
        let screenSize = SIMD2<Float>(16.0 / 9.0, 1)
        let lower = PlaybackSubtitlePlacement.resolve(
            frame: frame,
            presentation: .panorama,
            screenSize: screenSize,
            reservedBottomFraction: 0
        )
        let raised = PlaybackSubtitlePlacement.resolve(
            frame: frame,
            presentation: .panorama,
            screenSize: screenSize,
            reservedBottomFraction: PlaybackSubtitlePlacement.panoramaControlsReservedBottomFraction
        )
        let halfHeight = PlaybackSubtitlePlacement.panoramaScreenSize.y / 2
        let screenCenterY = PlaybackSubtitlePlacement.panoramaScreenCenter.y
        let pinnedBottomY = screenCenterY - halfHeight
            + PlaybackSubtitlePlacement.panoramaScreenSize.y * PlaybackSubtitlePlacement.pinnedBottomFraction
        let reservedBottomY = screenCenterY - halfHeight
            + PlaybackSubtitlePlacement.panoramaScreenSize.y
                * PlaybackSubtitlePlacement.panoramaControlsReservedBottomFraction
        #expect(abs((lower.position.y - lower.size.y / 2) - pinnedBottomY) < 0.0001)
        #expect(abs((raised.position.y - raised.size.y / 2) - reservedBottomY) < 0.0001)
        #expect(raised.position.y - lower.position.y > 0)
        #expect(raised.position.y - lower.size.y / 2 > pinnedBottomY)
        #expect(abs(raised.position.z - lower.position.z) < 0.0001)
        #expect(abs(raised.size.y - lower.size.y) < 0.0001)
    }
}
