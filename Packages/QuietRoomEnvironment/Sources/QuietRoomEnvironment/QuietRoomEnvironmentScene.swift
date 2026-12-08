import EnvironmentSceneContract
import Foundation
import RealityKit
import simd

public final class QuietRoomEnvironmentScene: EnvironmentScene {
    public static let resourceName = "quiet_room"
    public static let screenCenterParameter = "screen_center"
    public static let screenHalfWidthParameter = "screen_half_width"
    public static let screenHalfHeightParameter = "screen_half_height"
    public static let screenForwardParameter = "screen_forward"
    public static let screenVideoColorParameter = "screen_video_color"
    public static let screenLightGainParameter = "screen_light_gain"
    public static let screenLodNearParameter = "screen_lod_near"
    public static let screenLodFarParameter = "screen_lod_far"
    public static let lightSpillGammaParameter = "LightSpillGamma"
    public static let authoredVideoWidth: Float = 1920
    public static let tileNamePrefixes = ["Floor_", "Ceil_"]
    public static let instancedTilesNamePrefix = "QuietRoomTiles"

    public nonisolated static let descriptor = EnvironmentSceneDescriptor(
        identifier: "quiet-room",
        geometry: EnvironmentSceneGeometry(
            ceilingHeightMeters: 7.75, ceilingClearanceMeters: 0.05, distanceStrategy: .movesViewer,
            defaultDistanceMeters: 12, distanceRangeMeters: 5...18,
            defaultScreenHeightMeters: 8, screenHeightRangeMeters: 8...8,
            defaultViewerHeightMeters: 0.5, viewerHeightRangeMeters: -1...3,
            elevationRangeDegrees: 0...90
        ),
        supportsDarkAppearance: false,
        surroundingsLighting: EnvironmentSurroundingsLighting(
            lightTint: EnvironmentSurroundingsTint(red: 0.220, green: 0.220, blue: 0.220)
        )
    )

    private struct GlowSurface {
        let entity: Entity
        let materialIndex: Int
        let authoredLightGain, authoredLodNear, authoredLodFar: Float
    }

    private struct MaterialWriteSignature: Equatable {
        var hasScreen: Bool
        var center: SIMD3<Float>
        var halfWidth: Float
        var halfHeight: Float
        var normal: SIMD3<Float>
        var lightSpillGamma: Float
        var videoTextureID: ObjectIdentifier?
        var videoTextureWidth: Int?
        var rootID: ObjectIdentifier
    }

    private struct DockingAlignmentSignature: Equatable {
        var center: SIMD3<Float>
        var right: SIMD3<Float>
        var up: SIMD3<Float>
        var normal: SIMD3<Float>
        var halfWidth: Float
        var rootPosition: SIMD3<Float>
        var rootOrientationVector: SIMD4<Float>
        var rootID: ObjectIdentifier
    }

    private struct TileGroupKey: Hashable { let kind, variant: String }
    private struct TileMember { let entity: Entity; let model: ModelComponent; let matrix: simd_float4x4 }

    private var glowSurfaces: [GlowSurface] = []
    private var lastMaterialWrite: MaterialWriteSignature?
    private var lastDockingAlignment: DockingAlignmentSignature?
    internal private(set) var materialWriteCount = 0
    internal private(set) var dockingAlignmentCount = 0
    public private(set) var restPose: EnvironmentScreenRestPose?
    public private(set) var instancedTileCount = 0
    public private(set) var instancedTileGroupCount = 0
    public var descriptor: EnvironmentSceneDescriptor { Self.descriptor }

    public init() {}

    internal func resetWriteCounters() {
        materialWriteCount = 0
        dockingAlignmentCount = 0
    }

    public func load() async throws -> Entity {
        guard let url = Bundle.module.url(forResource: Self.resourceName, withExtension: "reality") else {
            throw EnvironmentSceneLoadingError.resourceMissing(Self.resourceName)
        }
        let root = try await Entity(contentsOf: url)
        guard let pose = EnvironmentScreenRestPose.dockingRegion(
            in: root, screenHeight: Float(Self.descriptor.geometry.defaultScreenHeightMeters)
        ) else {
            throw EnvironmentSceneLoadingError.entityMissing(EnvironmentSceneEntityName.dockingRegion)
        }
        restPose = pose
        root.disableEnvironmentPreviewScreen()
        (instancedTileCount, instancedTileGroupCount) = Self.instanceTiles(in: root)
        glowSurfaces = Self.collectGlowSurfaces(in: root)
        lastMaterialWrite = nil
        lastDockingAlignment = nil
        return root
    }

    public func apply(_ appearance: EnvironmentAppearance, to root: Entity) {}

    public func prepareForReuse(in root: Entity) {
        lastMaterialWrite = nil
        lastDockingAlignment = nil
        update(nil, in: root)
    }

    public func update(_ screen: EnvironmentScreenState?, in root: Entity) {
        let rootID = ObjectIdentifier(root)
        if let screen {
            let docking = DockingAlignmentSignature(
                center: screen.center,
                right: screen.right,
                up: screen.up,
                normal: screen.normal,
                halfWidth: screen.halfWidth,
                rootPosition: root.position(relativeTo: nil),
                rootOrientationVector: root.orientation(relativeTo: nil).vector,
                rootID: rootID
            )
            if lastDockingAlignment != docking {
                root.alignDockingRegion(to: screen)
                lastDockingAlignment = docking
                dockingAlignmentCount += 1
            }
        } else {
            lastDockingAlignment = nil
        }

        let signature = MaterialWriteSignature(
            hasScreen: screen != nil,
            center: screen?.center ?? .zero,
            halfWidth: screen?.halfWidth ?? 0,
            halfHeight: screen?.halfHeight ?? 0,
            normal: screen?.normal ?? .zero,
            lightSpillGamma: screen?.lightSpillGamma ?? 1,
            videoTextureID: screen?.videoTexture.map(ObjectIdentifier.init),
            videoTextureWidth: screen?.videoTexture?.width,
            rootID: rootID
        )
        guard lastMaterialWrite != signature else { return }

        for surface in glowSurfaces {
            guard var model = surface.entity.components[ModelComponent.self],
                  surface.materialIndex < model.materials.count,
                  var material = model.materials[surface.materialIndex] as? ShaderGraphMaterial else { continue }
            if let screen {
                try? material.setParameter(name: Self.screenCenterParameter, value: .simd3Float(screen.center))
                try? material.setParameter(name: Self.screenHalfWidthParameter, value: .float(screen.halfWidth))
                try? material.setParameter(name: Self.screenHalfHeightParameter, value: .float(screen.halfHeight))
                try? material.setParameter(name: Self.screenForwardParameter, value: .simd3Float(screen.normal))
                try? material.setParameter(name: Self.screenLightGainParameter, value: .float(surface.authoredLightGain))
                if material.parameterNames.contains(Self.lightSpillGammaParameter) {
                    try? material.setParameter(name: Self.lightSpillGammaParameter, value: .float(screen.lightSpillGamma))
                }
                if let texture = screen.videoTexture {
                    let bias = log2(Self.authoredVideoWidth / Float(max(texture.width, 1)))
                    try? material.setParameter(name: Self.screenLodNearParameter, value: .float(max(surface.authoredLodNear - bias, 0)))
                    try? material.setParameter(name: Self.screenLodFarParameter, value: .float(max(surface.authoredLodFar - bias, 0)))
                    try? material.setParameter(name: Self.screenVideoColorParameter, value: .textureResource(texture))
                }
            } else {
                try? material.setParameter(name: Self.screenLightGainParameter, value: .float(0))
                if material.parameterNames.contains(Self.lightSpillGammaParameter) {
                    try? material.setParameter(name: Self.lightSpillGammaParameter, value: .float(1))
                }
            }
            model.materials[surface.materialIndex] = material
            surface.entity.components.set(model)
            materialWriteCount += 1
        }
        lastMaterialWrite = signature
    }

    private static func tileKey(for name: String) -> TileGroupKey? {
        guard tileNamePrefixes.contains(where: name.hasPrefix),
              let first = name.firstIndex(of: "_"), let last = name.lastIndex(of: "_"), first < last else { return nil }
        return TileGroupKey(kind: String(name[..<first]), variant: String(name[name.index(after: last)...]))
    }

    private static func firstModelEntity(in entity: Entity) -> Entity? {
        if entity.components.has(ModelComponent.self) { return entity }
        for child in entity.children { if let found = firstModelEntity(in: child) { return found } }
        return nil
    }

    private static func matrix(of entity: Entity, upTo root: Entity) -> simd_float4x4 {
        var result = entity.transform.matrix
        var current = entity
        while current !== root, let parent = current.parent, parent !== root {
            result = parent.transform.matrix * result
            current = parent
        }
        return result
    }

    private static func instanceTiles(in root: Entity) -> (tiles: Int, groups: Int) {
        var members: [TileGroupKey: [TileMember]] = [:]
        var order: [TileGroupKey] = []
        func visit(_ entity: Entity) {
            if let key = tileKey(for: entity.name) {
                if let modelEntity = firstModelEntity(in: entity),
                   let model = modelEntity.components[ModelComponent.self] {
                    if members[key] == nil { order.append(key) }
                    members[key, default: []].append(TileMember(entity: entity, model: model, matrix: matrix(of: modelEntity, upTo: root)))
                }
                return
            }
            entity.children.forEach(visit)
        }
        visit(root)
        var instanced = 0
        var groups = 0
        for key in order {
            guard let group = members[key], let first = group.first,
                  let data = try? LowLevelInstanceData(instanceCount: group.count) else { continue }
            data.withMutableTransforms { transforms in
                for (index, member) in group.enumerated() { transforms[index] = member.matrix }
            }
            guard let component = try? MeshInstancesComponent(
                mesh: first.model.mesh, modelID: first.model.mesh.contents.models.first?.id, instances: data
            ) else { continue }
            let host = Entity()
            host.name = "\(instancedTilesNamePrefix)_\(key.kind)_\(key.variant)"
            host.components.set(first.model)
            host.components.set(component)
            root.addChild(host)
            group.forEach { $0.entity.removeFromParent() }
            instanced += group.count
            groups += 1
        }
        return (instanced, groups)
    }

    private static func authoredFloat(_ graph: ShaderGraphMaterial, _ name: String, fallback: Float) -> Float {
        if case .float(let value)? = graph.getParameter(name: name) { return value }
        return fallback
    }

    private static func collectGlowSurfaces(in root: Entity) -> [GlowSurface] {
        var surfaces: [GlowSurface] = []
        func visit(_ entity: Entity) {
            if let model = entity.components[ModelComponent.self] {
                for (index, material) in model.materials.enumerated() {
                    guard let graph = material as? ShaderGraphMaterial,
                          graph.parameterNames.contains(screenCenterParameter) else { continue }
                    surfaces.append(GlowSurface(
                        entity: entity, materialIndex: index,
                        authoredLightGain: authoredFloat(graph, screenLightGainParameter, fallback: 1),
                        authoredLodNear: authoredFloat(graph, screenLodNearParameter, fallback: 6),
                        authoredLodFar: authoredFloat(graph, screenLodFarParameter, fallback: 7)
                    ))
                }
            }
            entity.children.forEach(visit)
        }
        visit(root)
        return surfaces
    }
}
