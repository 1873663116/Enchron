@preconcurrency import AVFoundation
import Foundation
import SampleBufferRendering

extension SampleBufferPlaybackSession {
    func replaceVideoRendererGraph() async throws -> AVSampleBufferVideoRenderer {
        guard !isClosed else { throw PlaybackControlError.noActiveMediaSession }
        let departing = renderer
        await suspendVideoSampleDelivery(flushingRenderer: true)

        let replacement = AVSampleBufferVideoRenderer()
        let revision = adoptVideoRendererGraph(
            renderer: replacement,
            sink: AVSampleBufferRendererInputSink(
                receiver: synchronizer.sampleBufferReceiver(adding: replacement)
            ),
            departing: departing
        )
        emit(.rendererInputCoordination, "rendererGraph.replaced", [
            "graphRevision": String(revision),
            "departingRenderer": PlaybackTrace.identity(departing),
            "renderer": PlaybackTrace.identity(replacement),
            "currentSeconds": String(currentTime().seconds)
        ])
        return replacement
    }

    func retireDepartingVideoRendererGraph() async {
        guard let departing = takeDepartingVideoRenderer() else { return }
        await synchronizer.removeRenderer(departing, at: currentTime())
        #if DEBUG
            deliveryQueue.async { [weak self] in
                self?.recordPlaybackSwitchRendererSample(
                    trigger: .graphChanged,
                    observesDisplayProgress: true
                )
            }
        #endif
        emit(.rendererInputCoordination, "rendererGraph.departingRetired", ["graphRevision": String(graphRevision), "departingRenderer": PlaybackTrace.identity(departing)])
    }
}
