import AudioToolbox
import RealityKit
import Testing
@testable import Playback
@testable import PlaybackCore

@MainActor
struct PlaybackSpatialAudioTests {
    @Test("window and docked renderer replacement keep the same front-anchored movie sound stage")
    func presentationChangesPreserveMovieSoundStage() async throws {
        let session = SampleBufferPlaybackSession(traceID: "spatial-audio-placement")
        let audioRenderer = session.audioRenderer
        defer { session.close() }
        for presentation: PlaybackPresentation in [.window, .docked, .window] {
            let renderer = try await session.replaceVideoRendererGraph()
            let entity = Entity()
            PlaybackRealityPresenter.configure(entity, renderer: renderer, presentation: presentation, requestsSpatialVideoMode: false)
            for distance: Float in [12, 13, 47] {
                entity.position = [0, 10, -distance]
                let exp = try #require(session.synchronizer.intendedSpatialAudioExperience as? HeadTrackedSpatialAudio)
                #expect(exp.anchoringStrategy == .front && exp.soundStageSize == .large && session.audioRenderer === audioRenderer)
                #expect(audioRenderer.volume == 1 && entity.components[SpatialAudioComponent.self] == nil && entity.components[VideoPlayerComponent.self]?.videoRenderer === renderer)
            }
            await session.retireDepartingVideoRendererGraph()
        }
    }
}
