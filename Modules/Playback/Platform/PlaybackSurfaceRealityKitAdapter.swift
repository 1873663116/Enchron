import CoreVideo
import EnvironmentSceneContract
import Foundation
import RealityKit

public nonisolated enum EnvironmentLightSpillGammaPolicy {
    public static func resolve(
        hdrType: PlaybackModel.HDRType?,
        videoBitDepth: Int,
        displayedPixelFormat: OSType?
    ) -> Float {
        guard hdrType == .sdr else { return 1 }
        if videoBitDepth > 8 { return 2.2 }
        if let displayedPixelFormat, isTenBitPixelFormat(displayedPixelFormat) { return 2.2 }
        return 1
    }

    public static func isTenBitPixelFormat(_ format: OSType) -> Bool {
        switch format {
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarVideoRange,
             kCVPixelFormatType_Lossy_420YpCbCr10PackedBiPlanarVideoRange:
            return true
        default:
            return false
        }
    }
}

@MainActor
enum PlaybackSurfacePlacement {
    static func window(
        _ entity: Entity,
        sceneCenter: SIMD3<Float> = .zero
    ) {
        entity.position = sceneCenter
        entity.orientation = simd_quatf(angle: 0, axis: [0, 1, 0])
        entity.scale = .one
    }

    @discardableResult
    static func dock(
        _ entity: Entity,
        to anchor: Entity,
        transform: PlaybackSurfaceTransform,
        geometry: EnvironmentSceneGeometry,
        restPose: EnvironmentScreenRestPose,
        roomOrigin: SIMD3<Float> = .zero
    ) -> PlaybackDockedPose {
        if entity.parent !== anchor {
            anchor.addChild(entity)
        }
        let meshSize = entity.components[VideoPlayerComponent.self]?.playerScreenSize ?? .zero
        let pose = PlaybackDockedPoseSolver.solve(
            transform: transform,
            geometry: geometry,
            restPose: restPose,
            meshSize: meshSize,
            roomOrigin: roomOrigin
        )
        let basis = simd_float3x3(pose.right, pose.up, pose.normal)
        entity.setOrientation(simd_quatf(basis), relativeTo: nil)
        entity.setPosition(pose.center, relativeTo: nil)
        entity.scale = .init(repeating: pose.meshScale)
        return pose
    }

    static func screenState(
        pose: PlaybackDockedPose,
        videoTexture: TextureResource?,
        lightSpillGamma: Float = 1
    ) -> EnvironmentScreenState {
        EnvironmentScreenState(
            center: pose.center,
            right: pose.right,
            up: pose.up,
            halfWidth: pose.halfWidth,
            halfHeight: pose.halfHeight,
            videoTexture: videoTexture,
            lightSpillGamma: lightSpillGamma
        )
    }
}
