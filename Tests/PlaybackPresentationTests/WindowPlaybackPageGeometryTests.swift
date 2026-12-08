import CoreGraphics
import DesignSystem
@testable import Playback
import RealityKit
import Testing
import simd
@testable import Enchron

@MainActor
@Suite("Window playback page geometry")
struct WindowPlaybackPageGeometryTests {
    @Test("window playback layout bounds, aspect ratios, stereo packing, tiers, and browser/audio/portal policies")
    func windowLayoutAndGeometryPolicies() {
        let portrait = WindowPlaybackLayout(resolution: .init(width: 1_080, height: 1_920), stereoLayout: .mono)
        #expect(abs(portrait.aspectRatio - 0.5625) < 0.001 && portrait.hasPlaybackAspectRatio(portrait.minimumSize) && portrait.hasPlaybackAspectRatio(portrait.defaultSize))
        #expect(portrait.contains(portrait.minimumSize) && portrait.contains(portrait.defaultSize) && portrait.contains(CGSize(width: 4_500, height: 4_500 / 0.5625)))
        #expect(portrait.defaultSize.width == WindowPlaybackLayout.minimumWidth && abs(portrait.defaultSize.height - 1_333.3333) < 0.01)

        let sbs = WindowPlaybackLayout(resolution: .init(width: 3_840, height: 1_080), stereoLayout: .sideBySide)
        let tb = WindowPlaybackLayout(resolution: .init(width: 1_920, height: 2_160), stereoLayout: .topBottom)
        let nonSq = WindowPlaybackLayout(resolution: .init(width: 8_192, height: 4_096), pixelAspectRatio: .init(horizontalSpacing: 1, verticalSpacing: 4), stereoLayout: .topBottom)
        #expect(abs(sbs.aspectRatio - 16.0 / 9.0) < 0.001 && abs(tb.aspectRatio - 16.0 / 9.0) < 0.001 && abs(nonSq.aspectRatio - 1) < 0.001)

        let fallback = WindowPlaybackLayout.fallback
        #expect(fallback.minimumSize == CGSize(width: 912, height: 513) && fallback.defaultSize == CGSize(width: 1_280, height: 720))

        for ratio in stride(from: 0.3, through: 4.0, by: 0.05) {
            let l = WindowPlaybackLayout(aspectRatio: CGFloat(ratio))
            #expect(l.hasPlaybackAspectRatio(l.minimumSize) && l.hasPlaybackAspectRatio(l.defaultSize))
            #expect(l.minimumSize.width <= l.defaultSize.width + 0.001 && l.minimumSize.height <= l.defaultSize.height + 0.001)
            #expect(l.contains(CGSize(width: 9_000, height: 9_000 / CGFloat(ratio))))
        }

        let forcedSBS = WindowPlaybackLayout(resolution: .init(width: 1_920, height: 1_080), stereoLayout: .sideBySide)
        #expect(abs(forcedSBS.aspectRatio - 8.0 / 9.0) < 0.001 && forcedSBS.defaultSize.width == 905 && abs(forcedSBS.defaultSize.height - 1_018.125) < 0.01
            && forcedSBS.hasPlaybackAspectRatio(forcedSBS.defaultSize))

        let flatTB = WindowPlaybackLayout(resolution: .init(width: 1_920, height: 1_080), stereoLayout: .topBottom)
        #expect(abs(flatTB.aspectRatio - 32.0 / 9.0) < 0.001 && flatTB.defaultSize.width > 1_808 && flatTB.hasPlaybackAspectRatio(flatTB.defaultSize))

        #expect(BrowserWindowLayout.minimumSize == CGSize(width: 1_088, height: 612) && BrowserWindowLayout.defaultSize == CGSize(width: 1_536,
            height: 864) && BrowserWindowLayout.maximumSize == CGSize(width: 1_808, height: 1_017))

        let sq = WindowPlaybackLayout(aspectRatio: 1)
        #expect(WindowPlaybackGeometryPolicy(presentation: .portal, videoLayout: sq) == .aspectLocked(.fallback))
        #expect(WindowPlaybackGeometryPolicy(presentation: .portal, videoLayout: sq) != WindowPlaybackGeometryPolicy(presentation: .window, videoLayout: sq))
        #expect(WindowPlaybackGeometryPolicy(presentation: .portal, videoLayout: .fallback) == WindowPlaybackGeometryPolicy(presentation: .window, videoLayout: .fallback))
        #expect(WindowPlaybackGeometryPolicy(presentation: .window, videoLayout: sbs) == .aspectLocked(sbs))

        let audio = WindowPlaybackGeometryPolicy.audioOnly
        #expect(audio.minimumSize == CGSize(width: 750, height: 380) && audio.idealSize == CGSize(width: 800, height: 450) && audio.maximumSize == CGSize(width: 960, height: 540))
        #expect((audio.idealSize?.width ?? .infinity) < fallback.defaultSize.width)

        let fourByThree = WindowPlaybackLayout(aspectRatio: 4.0 / 3.0)
        #expect(fourByThree.minimumSize.width == 790 && fourByThree.defaultSize.width == 1_109 && fourByThree.hasPlaybackAspectRatio(fourByThree.minimumSize)
            && fourByThree.hasPlaybackAspectRatio(fourByThree.defaultSize))
        #expect(fourByThree.contains(CGSize(width: 1_566, height: 1_174.5)))
        let snap = WindowPlaybackGeometryPolicy.aspectLocked(fourByThree).diagnosticSnapshot
        #expect(snap.policyKind == .aspectLocked && snap.requestedIdealWidth == fourByThree.defaultSize.width && snap.requestedIdealHeight == fourByThree.defaultSize.height)
        #expect(snap.minimumWidth == fourByThree.minimumSize.width && snap.minimumHeight == fourByThree.minimumSize.height && snap.maximumWidth == nil && snap.maximumHeight == nil
            && snap.resizingRestriction == .uniform)
        #expect(audio.diagnosticSnapshot.accessibilityFields == [
            "windowGeometryPolicyKind=audioOnly", "windowGeometryRequestedIdealWidth=800.0", "windowGeometryRequestedIdealHeight=450.0",
            "windowGeometryMinimumWidth=750.0", "windowGeometryMinimumHeight=380.0", "windowGeometryMaximumWidth=960.0",
            "windowGeometryMaximumHeight=540.0", "windowGeometryResizingRestriction=uniform"
        ])
    }

    @Test("wide and extreme window ratios keep the minimum height floor and an unclipped top chrome")
    func wideWindowRatiosKeepTopChromeVisible() {
        let topBottom180 = WindowPlaybackLayout(resolution: .init(width: 8_192, height: 8_192), stereoLayout: .topBottom)
        #expect(abs(topBottom180.aspectRatio - 2) < 0.001 && topBottom180.minimumSize.height >= WindowPlaybackLayout.minimumHeight)
        #expect(topBottom180.minimumSize == CGSize(width: WindowPlaybackLayout.minimumHeight * 2, height: WindowPlaybackLayout.minimumHeight))

        let extremeTopBottom = WindowPlaybackLayout(resolution: .init(width: 8_192, height: 4_096), stereoLayout: .topBottom)
        #expect(abs(extremeTopBottom.aspectRatio - 4) < 0.001 && extremeTopBottom.minimumSize.height >= WindowPlaybackLayout.minimumHeight)

        for ratio in [1.0, 16.0 / 9.0, 2.0, 2.4, 3.0, 4.0, 32.0 / 9.0] as [CGFloat] {
            let layout = WindowPlaybackLayout(aspectRatio: ratio)
            #expect(layout.minimumSize.height >= WindowPlaybackLayout.minimumHeight - 0.001 && layout.defaultSize.height >= WindowPlaybackLayout.minimumHeight - 0.001)
            #expect(layout.hasPlaybackAspectRatio(layout.minimumSize) && layout.hasPlaybackAspectRatio(layout.defaultSize))
            #expect(layout.contains(layout.minimumSize) && layout.contains(layout.defaultSize) && layout.minimumSize.width <= layout.defaultSize.width + 0.001)
            #expect(layout.minimumSize.width >= WindowPlaybackLayout.minimumWidth - 0.001)
            for size in [layout.minimumSize, layout.defaultSize] {
                let chrome = WindowPlaybackTopChromeLayout(containerHeight: size.height)
                #expect(chrome.topPadding + WindowPlaybackTopChromeLayout.controlHeight <= size.height)
                #expect(chrome.topPadding == WindowPlaybackTopChromeLayout.regularTopPadding && chrome.horizontalPadding == WindowPlaybackTopChromeLayout.regularHorizontalPadding)
                #expect(WindowPlaybackTopChromeLayout.chromeHeight(forContainerHeight: size.height) + WindowPlaybackTopChromeLayout.controlHeight <= size.height)
                let fraction = WindowPlaybackTopChromeLayout.occlusionFraction(chromeHeight: WindowPlaybackTopChromeLayout.rowHeight, surfaceHeight: size.height)
                #expect(fraction > 0 && fraction <= WindowPlaybackTopChromeLayout.maximumOcclusionFraction)
            }
        }

        let snapshot = WindowPlaybackGeometryPolicy.aspectLocked(topBottom180).diagnosticSnapshot
        #expect(snapshot.minimumHeight == WindowPlaybackLayout.minimumHeight && snapshot.minimumWidth == WindowPlaybackLayout.minimumHeight * 2)

        let shortened = WindowPlaybackTopChromeLayout(containerHeight: WindowPlaybackTopChromeLayout.compactHeightThreshold / 2)
        #expect(shortened.topPadding == WindowPlaybackTopChromeLayout.compactTopPadding && shortened.topPadding < WindowPlaybackTopChromeLayout.regularTopPadding)
        #expect(WindowPlaybackTopChromeLayout.chromeHeight(forContainerHeight: WindowPlaybackTopChromeLayout.controlHeight) == WindowPlaybackTopChromeLayout.controlHeight)
        #expect(WindowPlaybackTopChromeLayout.occlusionFraction(chromeHeight: WindowPlaybackTopChromeLayout.rowHeight, surfaceHeight: WindowPlaybackTopChromeLayout.controlHeight)
            == WindowPlaybackTopChromeLayout.maximumOcclusionFraction)
        #expect(WindowPlaybackTopChromeLayout.occlusionFraction(chromeHeight: 0, surfaceHeight: 0) == 0)
    }

    @Test("immersive controls attachment visibility, hosted presentation, placement state, and roll-free sphere geometry")
    func immersiveControlsAttachmentAndPlacementGeometry() {
        typealias Pol = ImmersivePlaybackControlsAttachmentPolicy
        #expect(!Pol.isVisible(presentation: .window, controlsVisible: true, transitionIsActive: false))
        #expect(!Pol.isVisible(presentation: .portal, controlsVisible: true, transitionIsActive: false))
        #expect(!Pol.isVisible(presentation: .docked, controlsVisible: false, transitionIsActive: false))
        #expect(Pol.isVisible(presentation: .docked, controlsVisible: true, transitionIsActive: true))
        #expect(Pol.isVisible(presentation: .docked, controlsVisible: true, transitionIsActive: false))
        #expect(Pol.isVisible(presentation: .panorama, controlsVisible: true, transitionIsActive: true))
        #expect(Pol.isVisible(presentation: .panorama, controlsVisible: true, transitionIsActive: false))

        let dockExit = PlaybackPresentationTransition(previousPresentation: .docked, targetPresentation: .window, previousEnvironment: .none, targetEnvironment: .none)
        let panExit = PlaybackPresentationTransition(previousPresentation: .panorama, targetPresentation: .window, previousEnvironment: .none, targetEnvironment: .none)
        let dockToPan = PlaybackPresentationTransition(previousPresentation: .docked, targetPresentation: .panorama, previousEnvironment: .none, targetEnvironment: .none)
        let winToDock = PlaybackPresentationTransition(previousPresentation: .window, targetPresentation: .docked, previousEnvironment: .none, targetEnvironment: .none)
        #expect(Pol.hostedPresentation(requestedPresentation: .docked, transition: dockExit) == .docked)
        #expect(Pol.hostedPresentation(requestedPresentation: .window, transition: dockExit) == .docked)
        #expect(Pol.hostedPresentation(requestedPresentation: .window, transition: panExit) == .panorama)
        #expect(Pol.hostedPresentation(requestedPresentation: .panorama, transition: dockToPan) == .panorama)
        #expect(Pol.hostedPresentation(requestedPresentation: .docked, transition: winToDock) == .docked)
        #expect(Pol.hostedPresentation(requestedPresentation: .window, transition: nil) == .window)

        var ps = ImmersivePlaybackControlsPlacementState()
        #expect(ps.setVisible(false) == .none && ps.setVisible(true) == .place(revision: 1) && ps.setVisible(true) == .none)
        #expect(ps.setVisible(false) == .hide(lastPlacementRevision: 1) && ps.setVisible(false) == .none && ps.setVisible(true) == .place(revision: 2) && ps.setVisible(true) == .none)
        var fb = ImmersivePlaybackControlsPlacementState()
        #expect(fb.setVisible(true) == .place(revision: 1) && fb.resolvePlacement(headAnchorIsAvailable: false) == .fallback(revision: 1)
            && fb.resolvePlacement(headAnchorIsAvailable: true) == nil && fb.setVisible(true) == .none)
        #expect(fb.setVisible(false) == .hide(lastPlacementRevision: 1) && fb.setVisible(true) == .place(revision: 2) && fb.resolvePlacement(headAnchorIsAvailable: true) == .headAnchor(revision: 2))

        let fwd = ImmersivePlaybackControlsAttachmentController.forwardOffsetMeters
        let vert = ImmersivePlaybackControlsAttachmentController.verticalOffsetMeters
        let tilt = ImmersivePlaybackControlsAttachmentController.panelTiltRadians
        let scale = ImmersivePlaybackControlsAttachmentController.panelScale
        let headPos = SIMD3<Float>(0.4, 1.5, -0.3)
        let offset = SIMD3<Float>(0, vert, fwd)
        for yaw: Float in [-.pi, -.pi / 3, 0, .pi / 3, .pi] {
            for pitch: Float in [-.pi / 2, -.pi / 2 + 1e-6, -.pi / 5, 0, .pi / 5, .pi / 2 - 1e-6, .pi / 2] {
                for roll: Float in [-.pi / 2, -.pi / 6, 0, .pi / 6, .pi / 2] {
                    let p = ImmersivePlaybackControlsPlacementGeometry.transform(originFromAnchorTransform: headTransform(yaw: yaw, pitch: pitch, roll: roll, position: headPos),
                        forwardOffsetMeters: fwd, verticalOffsetMeters: vert, tiltRadians: tilt, panelScale: scale)
                    #expect(simd_distance(p.scale, SIMD3<Float>(repeating: scale)) < 1e-4)
                    let right = p.rotation.act([1, 0, 0])
                    #expect(abs(right.y) < 1e-4 && abs(simd_length(right) - 1) < 1e-4 && abs(simd_distance(p.translation, headPos) - simd_length(offset)) < 1e-4)
                    guard abs(pitch) < .pi / 2 - 1e-4 else { continue }
                    let gaze = simd_quatf(angle: yaw, axis: [0, 1, 0]) * simd_quatf(angle: pitch, axis: [1, 0, 0])
                    #expect(simd_distance(p.rotation.act([0, 0, 1]), gaze.act([0, sin(tilt), cos(tilt)])) < 1e-4)
                    #expect(simd_distance(p.translation, headPos + gaze.act(offset)) < 1e-4)
                }
            }
        }

        let supine = ImmersivePlaybackControlsPlacementGeometry.transform(originFromAnchorTransform: headTransform(yaw: 0, pitch: .pi / 2, roll: 0, position: [0, 0.4, 0]),
            forwardOffsetMeters: fwd, verticalOffsetMeters: vert, tiltRadians: tilt, panelScale: scale)
        #expect(abs(supine.translation.x) < 1e-4 && abs(supine.translation.y - (0.4 - fwd)) < 1e-4 && abs(supine.translation.z - vert) < 1e-4)
        #expect(simd_distance(supine.rotation.act([0, 1, 0]), [0, sin(tilt), cos(tilt)]) < 1e-4)

        let level = ImmersivePlaybackControlsPlacementGeometry.transform(originFromAnchorTransform: headTransform(yaw: 0, pitch: 0, roll: 0, position: [0, 1.5, 0]), forwardOffsetMeters: fwd,
            verticalOffsetMeters: vert, tiltRadians: tilt, panelScale: scale)
        #expect(abs(level.translation.y - (1.5 + vert)) < 1e-4 && vert < -0.22 && atan(-vert / -fwd) < 23 * .pi / 180 && atan(-vert / -fwd) > 20 * .pi / 180)
    }

    @Test("video format editing state, top actions composition, menu switching, and dock target selection")
    func videoFormatEditingAndTopActionsContracts() {
        var ed = PlaybackVideoFormatEditingState(projection: .customAngle, horizontalFieldOfViewDegrees: 220, stereoLayout: .sideBySide)
        ed.beginEditing(); ed.projection = .equirectangular360; ed.horizontalFieldOfViewDegrees = 280; ed.stereoLayout = .mono; ed.discard()
        #expect(ed.projection == .customAngle && ed.horizontalFieldOfViewDegrees == 220 && ed.stereoLayout == .sideBySide)

        let comp = PlaybackTopActionsComposition(immersiveEntryTarget: .panorama)
        #expect(comp.showsPanoramaEntry && comp.showsVideoFormat && !comp.showsDock)

        var ed2 = PlaybackVideoFormatEditingState()
        ed2.beginEditing(); ed2.projection = .customAngle; ed2.horizontalFieldOfViewDegrees = 240; ed2.stereoLayout = .topBottom
        #expect(ed2.commit() == .init(projection: .customAngle, horizontalFieldOfViewDegrees: 240, stereoLayout: .topBottom))
        ed2.beginEditing(); ed2.projection = .flat; ed2.stereoLayout = .mono; ed2.discard()
        #expect(ed2.projection == .customAngle && ed2.horizontalFieldOfViewDegrees == 240 && ed2.stereoLayout == .topBottom)

        var ed3 = PlaybackVideoFormatEditingState(projection: .equirectangular180, stereoLayout: .sideBySide)
        ed3.synchronizeCommittedVideoFormat(.init(projection: .flat, horizontalFieldOfViewDegrees: nil, stereoLayout: .mono))
        #expect(ed3.projection == .flat && ed3.stereoLayout == .mono)
        ed3.beginEditing(); ed3.projection = .equirectangular360
        ed3.synchronizeCommittedVideoFormat(.init(projection: .equirectangular180, horizontalFieldOfViewDegrees: nil, stereoLayout: .sideBySide))
        #expect(ed3.projection == .equirectangular360)
        ed3.discard(); #expect(ed3.projection == .flat && ed3.stereoLayout == .mono)

        var top = PlaybackTopActionsState()
        top.toggleMenu(.videoFormat); top.projection = .equirectangular360; top.stereoLayout = .sideBySide
        #expect(top.finishVideoFormatEditing(.cancel) == nil && top.presentedMenu == nil && top.projection == .flat && top.stereoLayout == .mono)

        var syncTop = PlaybackTopActionsState(projection: .equirectangular180, stereoLayout: .sideBySide)
        syncTop.toggleMenu(.videoFormat); syncTop.projection = .equirectangular360
        syncTop.synchronizeCommittedVideoFormat(.init(projection: .flat, horizontalFieldOfViewDegrees: nil, stereoLayout: .mono))
        #expect(syncTop.projection == .equirectangular360)
        _ = syncTop.finishVideoFormatEditing(.cancel)
        syncTop.synchronizeCommittedVideoFormat(.init(projection: .flat, horizontalFieldOfViewDegrees: nil, stereoLayout: .mono))
        #expect(syncTop.projection == .flat && syncTop.stereoLayout == .mono)

        var dockTop = PlaybackTopActionsState()
        dockTop.toggleMenu(.dock)
        let req = dockTop.selectDockTarget(environment: .tidal, effect: .dark)
        #expect(req.0 == .tidal && req.1 == .dark && dockTop.selectedDockEnvironment == .tidal && dockTop.selectedEffect == .dark && dockTop.presentedMenu == nil)

        var switchTop = PlaybackTopActionsState()
        switchTop.toggleMenu(.videoFormat); switchTop.projection = .equirectangular360; switchTop.toggleMenu(.dock)
        #expect(switchTop.presentedMenu == .dock && switchTop.projection == .flat)
        switchTop.toggleMenu(.dock); #expect(switchTop.presentedMenu == nil)

        var quietTop = PlaybackTopActionsState()
        let qr = quietTop.selectDockTarget(environment: .quietRoom, effect: nil)
        #expect(qr.0 == .quietRoom && qr.1 == nil && quietTop.selectedDockEnvironment == .quietRoom && quietTop.selectedEffect == nil && !quietTop.selectedDockEnvironment.supportsDarkAppearance)
    }

    private func headTransform(yaw: Float, pitch: Float, roll: Float, position: SIMD3<Float>) -> simd_float4x4 {
        let r = simd_quatf(angle: yaw, axis: [0, 1, 0]) * simd_quatf(angle: pitch, axis: [1, 0, 0]) * simd_quatf(angle: roll, axis: [0, 0, 1])
        var m = simd_float4x4(r); m.columns.3 = SIMD4<Float>(position.x, position.y, position.z, 1); return m
    }
}
