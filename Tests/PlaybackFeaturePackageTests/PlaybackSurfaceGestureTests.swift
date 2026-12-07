import Testing
@testable import Playback

struct PlaybackSurfaceGestureTests {
    @Test("tap, double-tap, visible-controls dismissal, and vertical rejection contracts")
    func tapVisibleControlsAndRejectionContracts() {
        var s = PlaybackSurfaceGestureState(); let c = ctx()
        #expect(s.begin(at: 0, width: 600, context: c).isEmpty && s.end(at: 0.1, context: c).isEmpty && s.phase == .waitingForSecondTap)
        #expect(s.advance(to: 0.39, context: c).isEmpty && s.advance(to: 0.41, context: c) == [.toggleControls] && s.phase == .idle)

        _ = s.begin(at: 0, width: 600, context: c); _ = s.end(at: 0.05, context: c); _ = s.begin(at: 0.15, width: 600, context: c)
        #expect(s.end(at: 0.2, context: c) == [.togglePlayback] && s.phase == .idle && s.advance(to: 1, context: c).isEmpty)

        _ = s.begin(at: 0, width: 600, context: c); _ = s.end(at: 0.05, context: c); _ = s.begin(at: 0.3, width: 600, context: c)
        #expect(s.advance(to: 0.36, context: c).isEmpty && s.end(at: 0.4, context: c) == [.togglePlayback])

        var vc = ctx(controlsVisible: true)
        _ = s.begin(at: 0, width: 600, context: vc)
        #expect(s.end(at: 0.05, context: vc) == [.dismissControls])
        vc.controlsVisible = false
        _ = s.begin(at: 0.15, width: 600, context: vc)
        #expect(s.end(at: 0.2, context: vc).isEmpty && s.advance(to: 1, context: vc).isEmpty)
        _ = s.begin(at: 2, width: 600, context: vc); _ = s.end(at: 2.05, context: vc)
        #expect(s.advance(to: 2.4, context: vc) == [.toggleControls])

        vc.controlsVisible = true
        _ = s.begin(at: 0, width: 600, context: vc)
        #expect(s.update(horizontal: 100, vertical: 0, at: 0.1, context: vc).isEmpty && s.end(at: 0.2, context: vc).isEmpty)
        _ = s.begin(at: 1, width: 600, context: vc)
        #expect(s.advance(to: 1.4, context: vc).isEmpty && s.end(at: 1.5, context: vc).isEmpty)
        _ = s.begin(at: 2, width: 600, context: vc)
        #expect(s.end(at: 2.1, context: vc) == [.dismissControls])

        _ = s.begin(at: 0, width: 600, context: c); _ = s.update(horizontal: 1, vertical: 15, at: 0.1, context: c)
        #expect(s.phase == .rejected && s.end(at: 0.2, context: c).isEmpty)
        _ = s.begin(at: 1, width: 600, context: c); _ = s.end(at: 1.1, context: c)
        #expect(s.advance(to: 1.5, context: c) == [.toggleControls])
    }

    @Test("hold rate, paused hold fallback to seek, expired hold, and cancel contracts")
    func holdRateAndCancelContracts() {
        var s = PlaybackSurfaceGestureState()
        let hc = ctx(rate: 1.5, holdRate: 3)
        _ = s.begin(at: 0, width: 600, context: hc)
        #expect(s.advance(to: 0.36, context: hc) == [.setRate(3)] && s.phase == .holding)
        #expect(s.update(horizontal: 500, vertical: 0, at: 0.5, context: hc).isEmpty && s.phase == .holding)
        #expect(s.end(at: 0.6, context: hc) == [.setRate(1.5)])

        let pc = ctx(playing: false)
        _ = s.begin(at: 0, width: 600, context: pc)
        #expect(s.advance(to: 0.4, context: pc).isEmpty)
        #expect(s.update(horizontal: 300, vertical: 0, at: 0.5, context: pc) == [.seekPreviewActive(true)] && s.phase == .seeking)
        #expect(s.end(at: 0.6, context: pc) == [.seek(targetSeconds: 130, wasPlaying: false), .seekPreviewActive(false)])

        let c = ctx()
        _ = s.begin(at: 0, width: 600, context: c)
        #expect(s.update(horizontal: 300, vertical: 0, at: 0.36, context: c) == [.setRate(2)] && s.phase == .holding)
        #expect(s.end(at: 0.4, context: c) == [.setRate(1)])

        _ = s.begin(at: 0, width: 600, context: c); _ = s.advance(to: 0.4, context: c)
        #expect(s.cancel() == [.setRate(1)] && s.phase == .idle)
        _ = s.begin(at: 1, width: 600, context: c); _ = s.update(horizontal: 300, vertical: 0, at: 1.1, context: c)
        #expect(s.preview?.targetSeconds == 130 && s.cancel() == [.seekPreviewActive(false)] && s.preview == nil && s.end(at: 1.2, context: c).isEmpty)
    }

    @Test("seek origin locking, zero return, clipping, fractional duration, elastic damping, transport intent, and presentation travel")
    func seekMappingIntentAndTravelContracts() {
        var s = PlaybackSurfaceGestureState(); var c = ctx()
        _ = s.begin(at: 0, width: 600, context: c)
        c.positionSeconds = 103
        #expect(s.update(horizontal: 12, vertical: 0, at: 0.34, context: c) == [.seekPreviewActive(true)] && s.phase == .seeking && s.advance(to: 0.5, context: c).isEmpty)
        c.positionSeconds = 140
        _ = s.update(horizontal: 300, vertical: 0, at: 0.6, context: c)
        #expect(s.preview?.originSeconds == 103 && s.preview?.offsetSeconds == 30 && s.preview?.targetSeconds == 133)
        #expect(s.end(at: 0.7, context: c) == [.seek(targetSeconds: 133, wasPlaying: true), .seekPreviewActive(false)])

        let d = ctx()
        _ = s.begin(at: 0, width: 600, context: d); _ = s.update(horizontal: 300, vertical: 0, at: 0.1, context: d)
        #expect(s.preview?.targetSeconds == 130)
        _ = s.update(horizontal: 0, vertical: 0, at: 0.5, context: d)
        #expect(s.preview?.offsetSeconds == 0 && s.end(at: 0.6, context: d) == [.seekPreviewActive(false)])

        let clip = ctx(position: 3, duration: 20)
        _ = s.begin(at: 0, width: 600, context: clip); _ = s.update(horizontal: -1_200, vertical: 0, at: 0.1, context: clip)
        #expect(s.preview?.targetSeconds == 0 && s.preview?.offsetSeconds == -3 && s.preview?.lowerReachableOffsetSeconds == -3 && s.preview?.upperReachableOffsetSeconds == 17)
        _ = s.update(horizontal: 1_200, vertical: 0, at: 0.2, context: clip)
        #expect(s.preview?.targetSeconds == 20 && s.end(at: 0.3, context: clip) == [.seek(targetSeconds: 20, wasPlaying: true), .seekPreviewActive(false)])

        let frac = ctx(position: 25.9, duration: 29.6)
        _ = s.begin(at: 0, width: 600, context: frac); _ = s.update(horizontal: 300, vertical: 0, at: 0.1, context: frac)
        #expect(s.preview?.originSeconds == 25 && s.preview?.offsetSeconds == 4 && s.preview?.targetSeconds == 29)
        #expect(s.end(at: 0.2, context: frac) == [.seek(targetSeconds: 29, wasPlaying: true), .seekPreviewActive(false)])

        _ = s.begin(at: 0, width: 600, context: d); _ = s.update(horizontal: 6_000, vertical: 0, at: 0.1, context: d)
        #expect(s.preview?.offsetSeconds == 30 && s.end(at: 0.2, context: d) == [.seek(targetSeconds: 130, wasPlaying: true), .seekPreviewActive(false)])

        var intent = PlaybackSurfaceTransportIntent()
        intent.preservePlayback(isPlaying: true)
        let oldRev = intent.revision
        #expect(intent.toggle(isPlaying: true) == false)
        intent.preservePlayback(isPlaying: true)
        #expect(intent.desiredPlaying == false)
        intent.setRate(2); intent.setRate(1.5)
        #expect(intent.desiredRate == 1.5 && intent.revision != oldRev && intent.toggle(isPlaying: true) == true)
        intent.clear()
        #expect(intent.toggle(isPlaying: false) == true)

        #expect(PlaybackSurfaceSeekTravel.width(for: .window) == 1_200 && PlaybackSurfaceSeekTravel.width(for: .portal) == 1_200)
        #expect(PlaybackSurfaceSeekTravel.width(for: .docked) == 9_600 && PlaybackSurfaceSeekTravel.width(for: .panorama) == 9_600)
        #expect(PlaybackSurfaceGesturePreview(originSeconds: 100, durationSeconds: 1_000, translation: 300, width: PlaybackSurfaceSeekTravel.width(for: .window)).offsetSeconds == 21)
        #expect(PlaybackSurfaceGesturePreview(originSeconds: 100, durationSeconds: 1_000, translation: 2_400, width: PlaybackSurfaceSeekTravel.width(for: .docked)).offsetSeconds == 21)
        #expect(PlaybackSurfaceGesturePreview(originSeconds: 100, durationSeconds: 1_000, translation: 600, width: PlaybackSurfaceSeekTravel.width(for: .window)).offsetSeconds == 30)
        #expect(PlaybackSurfaceGesturePreview(originSeconds: 100, durationSeconds: 1_000, translation: 4_800, width: PlaybackSurfaceSeekTravel.width(for: .panorama)).offsetSeconds == 30)
    }

    private func ctx(
        controlsVisible: Bool = false, playing: Bool = true, position: Double = 100, duration: Double = 1_000, rate: Double = 1, holdRate: Double = 2
    ) -> PlaybackSurfaceGestureContext {
        PlaybackSurfaceGestureContext(
            controlsVisible: controlsVisible, enabled: true, isPlaying: playing,
            positionSeconds: position, durationSeconds: duration, playbackRate: rate, holdPlaybackRate: holdRate
        )
    }
}
