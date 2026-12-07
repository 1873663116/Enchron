@testable import Playback
import Testing

@Suite("Playback presentation edges")
@MainActor
struct PlaybackPresentationEdgeTests {
    @Test("content families, immersive action targets, and all ordered presentation edges")
    func presentationFamiliesTargetsAndEdges() {
        #expect(PlaybackPresentation.window.contentFamily == .flat && PlaybackPresentation.docked.contentFamily == .flat)
        #expect(PlaybackPresentation.portal.contentFamily == .panoramic && PlaybackPresentation.panorama.contentFamily == .panoramic)

        let targets: [(PlaybackPresentation, PlaybackPresentation?, PlaybackPresentation?)] = [
            (.window, .docked, nil), (.portal, .panorama, nil), (.docked, nil, .window), (.panorama, nil, .portal)
        ]
        for (p, enter, exit) in targets { #expect(p.enterImmersiveTarget == enter && p.exitImmersiveTarget == exit) }

        let edges: [(PlaybackPresentation, PlaybackPresentation, PresentationEdge)] = [
            (.window, .window, .inPlace), (.window, .docked, .enterImmersive), (.window, .portal, .projectionSwap), (.window, .panorama, .illegal),
            (.docked, .window, .exitImmersive), (.docked, .docked, .inPlace), (.docked, .portal, .exitImmersive), (.docked, .panorama, .illegal),
            (.portal, .window, .projectionSwap), (.portal, .docked, .illegal), (.portal, .portal, .inPlace), (.portal, .panorama, .enterImmersive),
            (.panorama, .window, .exitImmersive), (.panorama, .docked, .illegal), (.panorama, .portal, .exitImmersive), (.panorama, .panorama, .inPlace)
        ]
        for (src, dst, expected) in edges { #expect(PlaybackPresentation.edge(from: src, to: dst) == expected) }
    }
}
