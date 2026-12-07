import Foundation
import XCTest

nonisolated final class SpatialHandoffUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
#if targetEnvironment(simulator)
        throw XCTSkip("Spatial handoff regression requires Apple Vision Pro.")
#endif
    }

    @MainActor
    func testWindowPlaybackInputOwnership() throws {
        let identifier = try VisionProRegressionConfiguration.mediaCardIdentifiers(minimumCount: 1)[0]
        guard let app = launchRegisteredSpatialMedia(identifier: identifier) else { return }

        XCTAssertFalse(app.descendants(matching: .any)["PlayerUI-spatial-state"].firstMatch.exists, "This Window-only regression must not enter an Immersive Space.")
        XCTAssertFalse(anyElement("PlayerPanel-button-exit-spatial", in: app).exists, "The registered diagnostic media must begin in Window presentation.")

        let windowState = windowStateElement(in: app)
        let initial = try XCTUnwrap(waitForState(windowState, timeout: 45) {
            $0.string("presentation") == "window" && $0.string("transition") == "none"
                && $0.string("attached") == "window" && $0.string("controls") == "shown"
                && $0.string("chrome") == "on" && $0.bool("videoVisible") == true && $0.lifecycle?.lowercased() == "playing"
        })
        attachState(initial, name: "window-input-01-initial-shown")
        attachScreenshot(from: app, name: "window-input-01-initial-shown")
        let initialProjection = try XCTUnwrap(initial.string("projection"))
        let initialStereoLayout = try XCTUnwrap(initial.string("stereoLayout"))
        attachText(app.debugDescription, name: "window-input-current-accessibility-hierarchy")
        assertControlsVisibility("shown", remainsStableFor: 0.8, in: windowState, context: "initial Window controls")

        XCTAssertTrue(
            app.buttons["PlayerUI-window-playback-surface"].firstMatch.waitForExistence(timeout: 5),
            "The playback surface accessibility node must stay published for the harness."
        )

        let playPause = anyElement("PlayerPanel-button-play", in: app)
        guard requireHittable(playPause, named: "Window Play/Pause") else { return }
        XCTAssertEqual(playPause.label, "Pause")
        playPause.tap()
        let paused = try XCTUnwrap(waitForState(windowState, timeout: 8) {
            $0.lifecycle?.lowercased() == "paused" && ($0.double("actualRate") ?? 1) == 0 && $0.string("controls") == "shown"
        })
        attachState(paused, name: "window-input-03a-paused")
        XCTAssertEqual(playPause.label, "Play")
        assertControlsVisibility("shown", remainsStableFor: 0.8, in: windowState, context: "Pause action")

        let format = anyElement("PlayerUI-TopAction-videoFormat", in: app)
        guard tapElement(format, named: "Window Video Format") else { return }
        let cancelFormat = app.buttons["PlayerUI-VideoFormat-cancel"].firstMatch
        guard requireHittable(cancelFormat, named: "Cancel Video Format") else { return }
        _ = try XCTUnwrap(waitForState(windowState, timeout: 5) { $0.string("controls") == "shown" })
        attachScreenshot(from: app, name: "window-input-04a-video-format-open")
        format.tap()
        XCTAssertTrue(cancelFormat.waitForNonExistence(timeout: 5), "Video Format panel remained visible after tapping its top action again.")
        assertControlsVisibility("shown", remainsStableFor: 0.8, in: windowState, context: "closing Video Format with its top action")
        guard tapElement(format, named: "Window Video Format after closing its panel"),
              requireHittable(cancelFormat, named: "Cancel reopened Video Format"),
              tapElement(anyElement("PlayerUI-VideoFormat-Projection-360°", in: app), named: "360° Video Format"),
              tapElement(anyElement("PlayerUI-VideoFormat-Stereo Layout-Side-by-Side", in: app), named: "Side-by-Side Video Format") else { return }
        assertControlsVisibility("shown", remainsStableFor: 0.8, in: windowState, context: "Video Format action")
        attachScreenshot(from: app, name: "window-input-04-video-format")
        cancelFormat.tap()
        let cancelledFormat = try XCTUnwrap(waitForState(windowState, timeout: 5) {
            $0.string("projection") == initialProjection && $0.string("stereoLayout") == initialStereoLayout
                && $0.string("presentation") == "window" && $0.string("transition") == "none" && $0.string("controls") == "shown"
        })
        attachState(cancelledFormat, name: "window-input-05-video-format-cancelled")
        XCTAssertTrue(cancelFormat.waitForNonExistence(timeout: 5), "Video Format state closed but its accessibility element remained visible.")
        assertControlsVisibility("shown", remainsStableFor: 0.8, in: windowState, context: "closing Video Format")

        let dock = anyElement("PlayerUI-TopAction-dock", in: app)
        guard tapElement(dock, named: "Window Dock") else { return }
        let dockMenu = anyElement("PlayerUI-DockMenu", in: app)
        XCTAssertTrue(dockMenu.waitForExistence(timeout: 5))
        attachScreenshot(from: app, name: "window-input-05a-dock-menu")
        dock.tap()
        XCTAssertTrue(dockMenu.waitForNonExistence(timeout: 5))

        guard tapElement(anyElement("PlayerUI-TopAction-more", in: app), named: "Window More") else { return }
        let subtitlesMenu = app.buttons["PlayerUI-menu-subtitles"].firstMatch
        guard requireHittable(subtitlesMenu, named: "Subtitles in system More menu") else { return }
        attachScreenshot(from: app, name: "window-input-06-more")
        subtitlesMenu.tap()
        guard tapElement(app.buttons["Off"].firstMatch, named: "Turn subtitles off") else { return }
        XCTAssertTrue(windowState.waitForExistence(timeout: 5), "Window playback state did not return after choosing a system menu item.")
        assertControlsVisibility("shown", remainsStableFor: 0.8, in: windowState, context: "selecting a More menu item")

        XCTAssertEqual(playPause.label, "Play")
        playPause.tap()
        let playingAgain = try XCTUnwrap(waitForState(windowState, timeout: 8) {
            $0.lifecycle?.lowercased() == "playing" && ($0.double("actualRate") ?? 0) > 0 && $0.string("controls") == "shown"
        })
        XCTAssertEqual(playPause.label, "Pause")
        assertControlsVisibility("shown", remainsStableFor: 0.8, in: windowState, context: "Play action")
        attachState(playingAgain, name: "window-input-08-playing-again")
        attachScreenshot(from: app, name: "window-input-08-playing-again")

        let progress = anyElement("PlayerPanel-progress", in: app)
        guard requireHittable(progress, named: "Playback progress") else { return }
        progress.doubleTap()
        let precisionTimeline = anyElement("PlayerPanel-precision-timeline", in: app)
        XCTAssertTrue(precisionTimeline.waitForExistence(timeout: 5), "Double activation must expand the Precision Timeline.")
        attachScreenshot(from: app, name: "window-input-09-timeline-expanded")
        Thread.sleep(forTimeInterval: 1.2)
        precisionTimeline.doubleTap()
        XCTAssertTrue(precisionTimeline.waitForNonExistence(timeout: 5), "Double activation must close the Precision Timeline.")
        XCTAssertTrue(progress.waitForExistence(timeout: 5))
        attachScreenshot(from: app, name: "window-input-10-timeline-closed")
        attachHumanReviewBoundary(
            "Window surface summon and dismiss now ride the RealityKit input target, which synthetic XCUI taps cannot reach: verify the toggle with real gaze plus pinch (Device Hub canvas on the simulator, wearer on device). Review the recording for control hit-through and any visible layering conflict between the SwiftUI chrome and video surface.",
            name: "window-input-human-review-boundary"
        )
    }

    @MainActor
    private func assertControlsVisibility(_ expected: String, remainsStableFor duration: TimeInterval, in stateElement: XCUIElement, context: String) {
        let deadline = Date().addingTimeInterval(duration)
        var observations: [String] = []
        repeat {
            let snapshot = stateSnapshot(of: stateElement)
            let observed = snapshot.string("controls") ?? "missing"
            observations.append(observed)
            XCTAssertEqual(observed, expected, "\(context) caused an unexpected controls visibility change. state=\(snapshot.rawValue)")
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < deadline
        attachText("duration=\(duration); expected=\(expected); observations=\(observations.joined(separator: ","))", name: "\(context)-visibility-stability")
    }

    @MainActor
    func testWindowAndDockedCompleteRoundTrip() async throws {
        let identifier = try VisionProRegressionConfiguration.mediaCardIdentifiers(minimumCount: 1)[0]
        guard let app = launchRegisteredSpatialMedia(identifier: identifier),
              restoreWindowPlaybackIfSpatialPresentationIsActive(in: app),
              restoreFlatWindowFormatIfNeeded(in: app) else { return }

        let windowState = windowStateElement(in: app)
        let playingWindow = try XCTUnwrap(waitForState(windowState, timeout: 45) {
            $0.string("presentation") == "window" && $0.string("attached") == "window"
                && $0.lifecycle?.lowercased() == "playing" && ($0.double("actualRate") ?? 0) > 0.5
        })
        let session = try XCTUnwrap(playingWindow.string("session"))
        let playbackEntity = try XCTUnwrap(playingWindow.string("playbackEntity"))
        let videoComponentRevision = try XCTUnwrap(playingWindow.uint64("videoComponentRevision"))
        let rendererGraphRevision = try XCTUnwrap(playingWindow.uint64("lastRendererInputGraphRevision"))
        attachState(playingWindow, name: "dock-return-01-window-playing")
        let windowPlayPause = anyElement("PlayerPanel-button-play", in: app)
        guard requireHittable(windowPlayPause, named: "Window Play/Pause before Dock"),
              tapElement(anyElement("PlayerUI-TopAction-dock", in: app), named: "Dock"),
              tapElement(app.buttons["PlayerUI-DockMenu-light"].firstMatch, named: "Dock with Light Mode") else { return }

        let pausedAtTransitionStart = try XCTUnwrap(waitForState(windowState, timeout: 8) {
            $0.string("transition") == "docked" && $0.lifecycle?.lowercased() == "paused" && abs($0.double("actualRate") ?? 1) < 0.001
        })
        attachState(pausedAtTransitionStart, name: "dock-return-02-paused-before-window-release")

        let spatialState = spatialStateElement(in: app)
        let docked = try observeTransitionToSpatialPresentation(
            app: app, originalSurface: windowState, originalTransportControl: windowPlayPause, targetPresentation: "docked"
        )
        XCTAssertEqual(docked.lifecycle?.lowercased(), "paused")
        XCTAssertLessThan(abs(docked.double("actualRate") ?? 1), 0.001)
        XCTAssertEqual(docked.string("session"), session)
        let dockedPlaybackEntity = try XCTUnwrap(docked.string("playbackEntity"))
        XCTAssertNotEqual(dockedPlaybackEntity, playbackEntity)
        XCTAssertEqual(docked.uint64("videoComponentRevision"), videoComponentRevision)
        XCTAssertEqual(docked.uint64("lastRendererInputGraphRevision"), rendererGraphRevision)
        XCTAssertEqual(docked.string("rendererConsumer"), "docked")
        XCTAssertEqual(docked.string("rendererConsumerEntity"), "present")
        XCTAssertEqual(docked.bool("surfaceRenderingReady"), true)
        XCTAssertEqual(docked.bool("surfaceAnchorMatched"), true)
        XCTAssertEqual(docked.string("surfaceParent"), "EnchronPlaybackSurfaceAnchor")
        XCTAssertTrue(windowState.waitForNonExistence(timeout: 15))
        attachState(docked, name: "dock-return-03-docked-paused")

        let deckPlayPause = anyElement("PlayerPanel-button-play", in: app)
        guard requireHittable(deckPlayPause, named: "Docked Player Controls deck") else { return }
        try await Task.sleep(for: .seconds(1))
        let dockedAfterObservation = stateSnapshot(of: spatialState)
        attachState(dockedAfterObservation, name: "dock-return-04-docked-still-paused")
        assertPausedOutputDidNotAdvance(from: docked, to: dockedAfterObservation, context: "settled Docked presentation")
        attachScreenshot(from: app, name: "dock-return-04-docked-still-paused")
        attachText(app.debugDescription, name: "dock-return-docked-accessibility-hierarchy")

        deckPlayPause.tap()
        guard let dockedPlaying = waitForState(spatialState, timeout: 12, where: {
            $0.string("presentation") == "docked" && $0.string("transition") == "none"
                && $0.lifecycle?.lowercased() == "playing" && ($0.double("actualRate") ?? 0) > 0.5 && $0.string("session") == session
        }),
        let dockedContinuous = requireContinuousPlayback(after: dockedPlaying, in: spatialState, app: app, name: "dock-return-05-docked-explicit-play") else { return }
        assertMechanicalAudioOutputAdvanced(from: dockedPlaying, to: dockedContinuous, context: "Docked explicit Play")

        guard tapElement(button("PlayerPanel-button-exit-spatial", in: app), named: "Return to Window") else { return }
        let returned = try XCTUnwrap(waitForState(windowState, timeout: 45) {
            $0.string("presentation") == "window" && $0.string("attached") == "window" && $0.string("transition") == "none"
                && $0.lifecycle?.lowercased() == "paused" && abs($0.double("actualRate") ?? 1) < 0.001
        })
        XCTAssertEqual(returned.string("session"), session)
        let returnedPlaybackEntity = try XCTUnwrap(returned.string("playbackEntity"))
        XCTAssertNotEqual(returnedPlaybackEntity, dockedPlaybackEntity)
        XCTAssertEqual(returned.uint64("videoComponentRevision"), videoComponentRevision)
        XCTAssertEqual(returned.uint64("lastRendererInputGraphRevision"), rendererGraphRevision)
        attachState(returned, name: "dock-return-06-window-returned-paused")
        attachScreenshot(from: app, name: "dock-return-06-window-returned-paused")

        try await Task.sleep(for: .seconds(1))
        let returnedAfterObservation = stateSnapshot(of: windowState)
        attachState(returnedAfterObservation, name: "dock-return-07-window-still-paused")
        assertPausedOutputDidNotAdvance(from: returned, to: returnedAfterObservation, context: "returned Window presentation")

        guard tapElement(button("PlayerPanel-button-play", in: app), named: "Window Play") else { return }
        let resumed = try XCTUnwrap(waitForState(windowState, timeout: 12) {
            $0.string("presentation") == "window" && $0.string("transition") == "none" && $0.lifecycle?.lowercased() == "playing"
                && ($0.double("actualRate") ?? 0) > 0.5 && ($0.uint64("displayedFrameObservations") ?? 0) >= 2
                && $0.bool("displayedPixel") == true && $0.string("videoRendererStatus") == "ready" && $0.string("error") == "none"
        })
        XCTAssertEqual(resumed.string("session"), session)
        XCTAssertEqual(resumed.string("playbackEntity"), returnedPlaybackEntity)
        XCTAssertEqual(resumed.uint64("videoComponentRevision"), videoComponentRevision)
        XCTAssertEqual(resumed.uint64("lastRendererInputGraphRevision"), rendererGraphRevision)
        guard let continued = requireContinuousPlayback(after: resumed, in: windowState, app: app, name: "dock-return-08-window-explicit-play") else { return }
        assertMechanicalAudioOutputAdvanced(from: resumed, to: continued, context: "Window explicit Play after Docked")
        attachHumanReviewBoundary(
            "Review the full recording for transient black frames, duplicated surfaces, abrupt visual faults, and actual audible continuity across the Window and Docked handoff.",
            name: "window-docked-human-review-boundary"
        )
    }

    private func assertPausedOutputDidNotAdvance(
        from first: RegressionStateSnapshot, to second: RegressionStateSnapshot,
        context: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(second.lifecycle?.lowercased(), "paused", "\(context) did not remain paused.", file: file, line: line)
        XCTAssertLessThan(abs(second.double("actualRate") ?? 1), 0.001, "\(context) restarted the shared audio/video timebase.", file: file, line: line)
        XCTAssertLessThan(abs((second.double("position") ?? 0) - (first.double("position") ?? 0)), 0.05, "\(context) advanced media time while paused.", file: file, line: line)
        XCTAssertEqual(second.uint64("displayedFrameObservations"), first.uint64("displayedFrameObservations"), "\(context) displayed a later frame while paused.", file: file, line: line)
        if first.bool("hasAudio") == true {
            XCTAssertEqual(second.string("audioRendererError"), "none", "\(context) reported an audio renderer failure.", file: file, line: line)
        }
    }

    @MainActor
    func testWindowAndPanoramaCompleteRoundTrip() async throws {
        let identifier = try VisionProRegressionConfiguration.mediaCardIdentifiers(minimumCount: 1)[0]
        guard let app = launchRegisteredSpatialMedia(identifier: identifier),
              restoreWindowPlaybackIfSpatialPresentationIsActive(in: app),
              restoreFlatWindowFormatIfNeeded(in: app) else { return }

        let windowState = windowStateElement(in: app)
        let before = try XCTUnwrap(waitForState(in: app, identifier: "PlayerUI-window-control-plane", timeout: 45) {
            $0.lifecycle?.lowercased() == "playing" && $0.string("attached") == "window"
                && $0.string("environment") == "none" && $0.string("environmentEffect") == "none"
                && $0.string("immersiveSpaceResidency") == "closed" && $0.string("environmentCardResidency") == "closed"
                && $0.bool("skyboxActive") == false
        })
        let session = try XCTUnwrap(before.string("session"))
        let technicalSession = try XCTUnwrap(before.string("technicalSession"))
        let playbackEntity = try XCTUnwrap(before.string("playbackEntity"))
        let videoComponentRevision = try XCTUnwrap(before.uint64("videoComponentRevision"))
        let rendererGraphRevision = try XCTUnwrap(before.uint64("lastRendererInputGraphRevision"))
        let formatRevision = try XCTUnwrap(before.uint64("lastRendererInputFormatRevision"))
        let initialProjection = try XCTUnwrap(before.string("projection"))
        let initialStereoLayout = try XCTUnwrap(before.string("stereoLayout"))
        let windowPlay = anyElement("PlayerPanel-button-play", in: app)
        guard requireHittable(windowPlay, named: "Window Play/Pause") else { return }
        attachScreenshot(from: app, name: "panorama-handoff-01-window")

        let format = anyElement("PlayerUI-TopAction-videoFormat", in: app)
        let panorama = anyElement("PlayerUI-VideoFormat-Projection-360°", in: app)
        guard tapElement(format, named: "Video Format"), tapElement(panorama, named: "360 degree projection") else { return }
        let formatMenu = anyElement("PlayerUI-VideoFormat", in: app)
        XCTAssertTrue(formatMenu.waitForExistence(timeout: 5), "Video Format panel did not remain visible while editing.")
        let cancel = app.buttons["PlayerUI-VideoFormat-cancel"].firstMatch
        guard requireHittable(cancel, named: "Cancel video format") else { return }
        let draft = try XCTUnwrap(waitForState(windowState, timeout: 8) {
            $0.string("presentation") == "window" && $0.string("transition") == "none"
                && $0.lifecycle?.lowercased() == "playing" && $0.string("session") == session
        })
        attachState(draft, name: "panorama-handoff-02-uncommitted-draft")
        attachScreenshot(from: app, name: "panorama-handoff-02-uncommitted-draft")
        cancel.tap()
        _ = try XCTUnwrap(waitForState(windowState, timeout: 8) {
            $0.string("projection") == initialProjection && $0.string("stereoLayout") == initialStereoLayout
                && $0.string("presentation") == "window" && $0.lifecycle?.lowercased() == "playing"
        })
        XCTAssertTrue(formatMenu.waitForNonExistence(timeout: 5), "Video Format panel remained visible after Cancel.")

        let rewind = app.buttons["PlayerPanel-button-rewind"].firstMatch
        guard requireHittable(rewind, named: "Rewind before handoff") else { return }
        let beforeRewind = try XCTUnwrap(waitForState(windowState, timeout: 5) { $0.lifecycle?.lowercased() == "playing" })
        rewind.tap()
        _ = try XCTUnwrap(waitForState(windowState, timeout: 8) {
            ($0.uint64("streamEpoch") ?? 0) > (beforeRewind.uint64("streamEpoch") ?? 0)
                && ($0.double("position") ?? .infinity) < (beforeRewind.double("position") ?? 0)
                && $0.lifecycle?.lowercased() == "playing"
        })

        guard tapElement(format, named: "Video Format after Cancel"),
              tapElement(panorama, named: "360 degree projection after Cancel") else { return }
        let apply = app.buttons["PlayerUI-VideoFormat-apply"].firstMatch
        guard requireHittable(apply, named: "Apply video format") else {
            attachCurrentState(of: windowState, name: "panorama-format-selection-window-state-at-failure")
            attachScreenshot(from: app, name: "panorama-format-selection-failure")
            return
        }
        attachScreenshot(from: app, name: "panorama-handoff-format-open")
        apply.tap()

        let spatialState = spatialStateElement(in: app)
        let portal = try XCTUnwrap(waitForState(windowState, timeout: 30) {
            $0.string("presentation") == "portal" && $0.string("transition") == "none" && $0.string("pendingSpatialEffect") == "none"
                && $0.string("attached") == "portal" && $0.string("projection") == "equirectangular360"
                && $0.string("stereoLayout") == initialStereoLayout
                && ($0.uint64("lastRendererInputFormatRevision") ?? 0) > formatRevision
                && $0.bool("videoVisible") == true && $0.string("immersiveSpaceResidency") == "closed"
        })
        XCTAssertFalse(spatialState.exists)
        XCTAssertFalse(anyElement("PlayerPanel-button-exit-spatial", in: app).exists)
        let portalComponentRevision = try XCTUnwrap(portal.uint64("videoComponentRevision"))
        XCTAssertEqual(portalComponentRevision, videoComponentRevision + 1)
        guard tapElement(anyElement("PlayerUI-TopAction-resumePanorama", in: app), named: "Enter Panorama"),
              requirePresentationRequest(in: app, windowState: windowState, targetPresentation: "panorama") else { return }

        let spatial = try observeTransitionToSpatialPresentation(
            app: app, originalSurface: windowState, originalTransportControl: windowPlay, targetPresentation: "panorama"
        )
        XCTAssertEqual(spatial.string("session"), session)
        XCTAssertNotEqual(spatial.string("technicalSession"), technicalSession)
        let panoramaPlaybackEntity = try XCTUnwrap(spatial.string("playbackEntity"))
        XCTAssertNotEqual(panoramaPlaybackEntity, playbackEntity)
        let panoramaComponentRevision = try XCTUnwrap(spatial.uint64("videoComponentRevision"))
        let panoramaRendererGraphRevision = try XCTUnwrap(spatial.uint64("lastRendererInputGraphRevision"))
        XCTAssertEqual(panoramaComponentRevision, portalComponentRevision + 1, "The Panorama conversion must install one fresh technical playback session.")
        XCTAssertEqual(panoramaRendererGraphRevision, rendererGraphRevision)
        XCTAssertEqual(spatial.uint64("boundVideoComponentRevision"), panoramaComponentRevision)
        XCTAssertEqual(spatial.uint64("rendererPixelVideoComponentRevision"), panoramaComponentRevision)
        XCTAssertEqual(spatial.string("attached"), "panorama")
        XCTAssertEqual(spatial.string("rendererConsumer"), "panorama")
        XCTAssertEqual(spatial.string("rendererConsumerEntity"), "present")
        XCTAssertEqual(spatial.string("environment"), "none")
        XCTAssertEqual(spatial.string("environmentEffect"), "none")
        XCTAssertEqual(spatial.string("panoramaReturnEnvironment"), "none")
        XCTAssertEqual(spatial.string("panoramaReturnEnvironmentEffect"), "none")
        XCTAssertEqual(spatial.string("environmentCardResidency"), "closed")
        XCTAssertEqual(spatial.bool("skyboxActive"), false)
        XCTAssertEqual(spatial.string("skyboxOpacity"), "none")
        XCTAssertEqual(spatial.bool("surfaceSettled"), true)
        XCTAssertEqual(spatial.bool("surfaceRenderingReady"), true)
        XCTAssertEqual(spatial.string("rendererProjectionKind")?.lowercased(), "equirectangular")
        XCTAssertEqual(spatial.string("surfaceContentType"), "equirectangular")
        let panoramaPlaying = try XCTUnwrap(waitForState(spatialState, timeout: 12) {
            $0.string("presentation") == "panorama" && $0.string("transition") == "none"
                && $0.lifecycle?.lowercased() == "playing" && ($0.double("actualRate") ?? 0) > 0.5
        })
        XCTAssertFalse(anyElement("PlayerPanel-button-back", in: app).exists)
        XCTAssertTrue(windowState.waitForNonExistence(timeout: 15))
        attachState(panoramaPlaying, name: "panorama-handoff-state")

        guard requireHittable(anyElement("PlayerPanel-button-play", in: app), named: "Panorama Play/Pause"),
              let panoramaContinuous = requireContinuousPlayback(after: panoramaPlaying, in: spatialState, app: app, name: "panorama-handoff-03-explicit-play") else { return }
        assertMechanicalAudioOutputAdvanced(from: panoramaPlaying, to: panoramaContinuous, context: "Panorama explicit Play")
        guard try requireGeneratedColorBarsAreWearerVisible(in: app, timeout: 5, attachmentName: "panorama-handoff-03-playing-visible-video"),
              tapElement(anyElement("PlayerPanel-button-exit-spatial", in: app), named: "Return to Portal") else { return }
        try observeTransitionToMainWindow(app: app, windowSurface: windowState, sourcePresentation: "panorama", targetPresentation: "portal", expectedChrome: "off")

        let restored = try XCTUnwrap(waitForState(in: app, identifier: "PlayerUI-window-control-plane", timeout: 30) {
            $0.string("presentation") == "portal" && $0.string("transition") == "none" && $0.string("pendingSpatialEffect") == "none"
                && $0.string("attached") == "portal" && $0.string("environment") == "none" && $0.string("environmentEffect") == "none"
                && $0.string("panoramaReturnEnvironment") == "inactive" && $0.string("immersiveSpaceResidency") == "closed"
                && $0.string("environmentCardResidency") == "closed" && $0.bool("skyboxActive") == false && $0.bool("videoVisible") == true
                && $0.lifecycle?.lowercased() == "playing" && ($0.double("actualRate") ?? 0) > 0.5
                && $0.string("desiredImmersiveMode") == "portal" && $0.string("actualImmersiveMode") == "portal"
                && $0.string("desiredSpatialVideoMode") == "screen" && $0.string("actualSpatialVideoMode") == "screen"
        })
        XCTAssertEqual(restored.string("session"), session)
        XCTAssertNotEqual(restored.string("technicalSession"), spatial.string("technicalSession"))
        XCTAssertNotEqual(restored.string("playbackEntity"), panoramaPlaybackEntity)
        XCTAssertEqual(restored.uint64("videoComponentRevision"), panoramaComponentRevision + 1)
        XCTAssertEqual(restored.uint64("lastRendererInputGraphRevision"), panoramaRendererGraphRevision)
        XCTAssertEqual(restored.string("projection"), spatial.string("projection"))
        XCTAssertEqual(restored.string("stereoLayout"), spatial.string("stereoLayout"))
        attachState(restored, name: "panorama-none-environment-window-return-state")
        attachScreenshot(from: app, name: "panorama-none-environment-window-return")

        let windowTopOverlay = anyElement("PlayerUI-window-top-overlay", in: app)
        XCTAssertTrue(windowTopOverlay.waitForNonExistence(timeout: 5), "Portal Playback Mode must keep the Window Playback overlay hidden.")
        guard tapElement(anyElement("PlayerPanel-button-settings", in: app), named: "Portal Playback Advanced Settings"),
              tapElement(anyElement("PlayerPanel-Advanced-ReturnToMonoWindow", in: app), named: "Window video format from Portal Playback") else { return }
        try? await Task.sleep(for: .seconds(2))
        if spatialState.exists, let rawValue = spatialState.value as? String {
            attachState(RegressionStateSnapshot(rawValue: rawValue), name: "panorama-flat-replacement-pending-state")
        }
        guard let windowFormatApplied = waitForState(in: app, identifier: "PlayerUI-window-control-plane", timeout: 30, where: {
            $0.string("presentation") == "window" && $0.string("attached") == "window" && $0.string("projection") == "flat"
                && $0.string("stereoLayout") == "mono" && $0.bool("videoVisible") == true && $0.string("chrome") == "on"
        }) else {
            attachScreenshot(from: app, name: "panorama-flat-window-format-failure")
            XCTFail("Flat Window format did not finish applying.")
            return
        }
        let windowComponentRevision = try XCTUnwrap(windowFormatApplied.uint64("videoComponentRevision"))
        let windowRendererGraphRevision = try XCTUnwrap(windowFormatApplied.uint64("lastRendererInputGraphRevision"))
        let windowPlaybackEntity = try XCTUnwrap(windowFormatApplied.string("playbackEntity"))
        XCTAssertNotEqual(windowPlaybackEntity, panoramaPlaybackEntity)
        XCTAssertEqual(windowComponentRevision, panoramaComponentRevision + 2)
        XCTAssertEqual(windowRendererGraphRevision, panoramaRendererGraphRevision)
        XCTAssertEqual(windowFormatApplied.uint64("boundVideoComponentRevision"), windowComponentRevision)
        XCTAssertEqual(windowFormatApplied.uint64("rendererPixelVideoComponentRevision"), windowComponentRevision)
        XCTAssertTrue(windowTopOverlay.waitForExistence(timeout: 5), "Window Playback Mode must show its Window controls after applying Window format.")

        guard requireHittable(windowPlay, named: "Window Play/Pause after Panorama"),
              let windowPlaying = waitForState(windowState, timeout: 12, where: {
                  $0.string("presentation") == "window" && $0.string("transition") == "none"
                      && $0.lifecycle?.lowercased() == "playing" && ($0.double("actualRate") ?? 0) > 0.5 && $0.string("session") == session
              }) else { return }
        XCTAssertEqual(windowPlaying.string("playbackEntity"), windowPlaybackEntity)
        XCTAssertEqual(windowPlaying.uint64("videoComponentRevision"), windowComponentRevision)
        XCTAssertEqual(windowPlaying.uint64("lastRendererInputGraphRevision"), windowRendererGraphRevision)
        guard let windowContinuous = requireContinuousPlayback(after: windowPlaying, in: windowState, app: app, name: "panorama-handoff-04-window-explicit-play") else { return }
        assertMechanicalAudioOutputAdvanced(from: windowPlaying, to: windowContinuous, context: "Window explicit Play after Panorama")
        attachHumanReviewBoundary(
            "Review the recording for Panorama projection direction, scale, field of view, transient black frames, duplicated surfaces, and actual audible continuity.",
            name: "window-panorama-human-review-boundary"
        )
    }

    @MainActor
    func testPanoramaSuspendsAnActiveEnvironmentAndRestoresItOnReturn() async throws {
        let identifiers = try VisionProRegressionConfiguration.mediaCardIdentifiers(minimumCount: 1)
        guard let app = launchRegisteredMediaAfterOpeningDarkEnvironment(identifiers: identifiers),
              requireHittable(anyElement("EnvironmentHome-page", in: app), named: "Environment Card Volume", timeout: 20) else { return }

        let windowState = windowStateElement(in: app)
        let window = try XCTUnwrap(waitForState(in: app, identifier: "PlayerUI-window-control-plane", timeout: 45) {
            $0.string("presentation") == "window" && $0.string("attached") == "window"
                && $0.string("environment") != "none" && $0.string("environmentEffect") == "dark" && $0.bool("videoVisible") == true
        })
        let session = try XCTUnwrap(window.string("session"))
        let environmentID = try XCTUnwrap(window.string("environment"))
        let immersionAmount = try XCTUnwrap(window.double("immersionAmount"))
        let formatRevision = try XCTUnwrap(window.uint64("lastRendererInputFormatRevision"))
        attachState(window, name: "active-environment-window-state")

        guard tapElement(anyElement("PlayerUI-TopAction-videoFormat", in: app), named: "Video Format"),
              tapElement(anyElement("PlayerUI-VideoFormat-Projection-360°", in: app), named: "360 degree projection"),
              tapElement(app.buttons["PlayerUI-VideoFormat-apply"].firstMatch, named: "Apply video format") else { return }
        let portal = try XCTUnwrap(waitForState(windowState, timeout: 30) {
            $0.string("presentation") == "portal" && $0.string("transition") == "none" && $0.string("pendingSpatialEffect") == "none"
                && $0.string("attached") == "portal" && $0.string("projection") == "equirectangular360"
                && ($0.uint64("lastRendererInputFormatRevision") ?? 0) > formatRevision
                && $0.string("environment") == environmentID && $0.string("environmentEffect") == "dark" && $0.bool("videoVisible") == true
        })
        let portalComponentRevision = try XCTUnwrap(portal.uint64("videoComponentRevision"))
        guard tapElement(anyElement("PlayerUI-TopAction-resumePanorama", in: app), named: "Enter Panorama"),
              requirePresentationRequest(in: app, windowState: windowState, targetPresentation: "panorama") else { return }

        let spatialState = spatialStateElement(in: app)
        let panoramaState = try XCTUnwrap(waitForState(spatialState, timeout: 30) {
            $0.string("presentation") == "panorama" && $0.string("attached") == "panorama"
                && $0.string("environment") == "none" && $0.string("environmentEffect") == "none"
                && $0.string("panoramaReturnEnvironment") == environmentID && $0.string("panoramaReturnEnvironmentEffect") == "dark"
                && $0.string("environmentCardResidency") == "closed" && $0.bool("surfaceSettled") == true
                && $0.bool("surfaceRenderingReady") == true && $0.string("surfaceContentType") == "equirectangular"
        })
        XCTAssertTrue(anyElement("EnvironmentHome-page", in: app).waitForNonExistence(timeout: 10), "Environment Card must close before Panorama becomes the active presentation.")
        XCTAssertEqual(panoramaState.string("session"), session)
        XCTAssertEqual(panoramaState.double("immersionAmount") ?? .nan, immersionAmount, accuracy: 0.001)
        let panoramaComponentRevision = try XCTUnwrap(panoramaState.uint64("videoComponentRevision"))
        XCTAssertEqual(panoramaComponentRevision, portalComponentRevision + 1)
        let panoramaRendererGraphRevision = try XCTUnwrap(panoramaState.uint64("lastRendererInputGraphRevision"))
        try await Task.sleep(for: .seconds(2))
        attachState(panoramaState, name: "panorama-suspended-environment-state")
        guard try requireGeneratedColorBarsAreWearerVisible(in: app, timeout: 5, attachmentName: "panorama-suspended-environment-visible-video"),
              tapElement(anyElement("PlayerPanel-button-exit-spatial", in: app), named: "Return to Portal") else { return }
        try observeTransitionToMainWindow(app: app, windowSurface: windowState, sourcePresentation: "panorama-active-environment", targetPresentation: "portal", expectedChrome: "off")

        let restored = try XCTUnwrap(waitForState(in: app, identifier: "PlayerUI-window-control-plane", timeout: 30) {
            $0.string("presentation") == "portal" && $0.string("attached") == "portal"
                && $0.string("environment") == environmentID && $0.string("environmentEffect") == "dark"
                && $0.string("panoramaReturnEnvironment") == "inactive" && $0.bool("videoVisible") == true
                && $0.bool("componentReady") == true && $0.bool("displayedPixel") == true
                && $0.string("desiredImmersiveMode") == "portal" && $0.string("actualImmersiveMode") == "portal"
                && $0.string("desiredSpatialVideoMode") == "screen" && $0.string("actualSpatialVideoMode") == "screen"
                && $0.uint64("videoComponentRevision") == panoramaComponentRevision
                && $0.uint64("boundVideoComponentRevision") == $0.uint64("videoComponentRevision")
                && $0.uint64("rendererPixelVideoComponentRevision") == $0.uint64("videoComponentRevision")
                && $0.uint64("rendererPixelStreamEpoch") == $0.uint64("streamEpoch")
                && $0.uint64("lastRendererInputGraphRevision") == panoramaRendererGraphRevision
        })
        XCTAssertEqual(restored.string("session"), session)
        try await Task.sleep(for: .seconds(2))
        attachState(restored, name: "panorama-restored-environment-state")
        attachScreenshot(from: app, name: "panorama-restored-environment")
        XCTAssertEqual(restored.double("immersionAmount") ?? .nan, immersionAmount, accuracy: 0.001)
        XCTAssertTrue(windowState.waitForExistence(timeout: 10), "Window playback must be visible after returning from Panorama.")
    }

    @MainActor
    func testDockedTemporarilyUsesDefaultEnvironmentAndRestoresActiveEnvironmentOnReturn() async throws {
        let identifiers = try VisionProRegressionConfiguration.mediaCardIdentifiers(minimumCount: 1)
        let activeEnvironmentID = "ocean"
        let dockedEnvironmentID = "quiet-room"
        guard let app = launchRegisteredMediaAfterOpeningDarkEnvironment(identifiers: identifiers, activeEnvironmentID: activeEnvironmentID),
              requireHittable(anyElement("EnvironmentHome-page", in: app), named: "Environment Card Volume", timeout: 20) else { return }

        let windowState = windowStateElement(in: app)
        let windowPlay = anyElement("PlayerPanel-button-play", in: app)
        let window = try XCTUnwrap(waitForState(in: app, identifier: "PlayerUI-window-control-plane", timeout: 45) {
            $0.string("presentation") == "window" && $0.string("attached") == "window"
                && $0.string("environment") == activeEnvironmentID && $0.string("environmentEffect") == "dark"
                && $0.string("environmentCardResidency") == "open" && $0.bool("videoVisible") == true
        })
        let session = try XCTUnwrap(window.string("session"))
        let environmentID = try XCTUnwrap(window.string("environment"))
        let immersionAmount = try XCTUnwrap(window.double("immersionAmount"))
        guard requireHittable(windowPlay, named: "Window Play/Pause"),
              tapElement(anyElement("PlayerUI-TopAction-dock", in: app), named: "Dock"),
              tapElement(app.buttons["PlayerUI-DockMenu-default"].firstMatch, named: "Dock into Quiet Room"),
              requirePresentationRequest(in: app, windowState: windowState, targetPresentation: "docked") else { return }

        let docked = try observeTransitionToSpatialPresentation(
            app: app, originalSurface: windowState, originalTransportControl: windowPlay, targetPresentation: "docked"
        )
        XCTAssertEqual(docked.string("session"), session)
        XCTAssertEqual(docked.string("attached"), "docked")
        XCTAssertEqual(docked.string("environment"), dockedEnvironmentID)
        XCTAssertNotEqual(docked.string("environment"), environmentID)
        XCTAssertEqual(docked.string("environmentEffect"), "none")
        XCTAssertEqual(docked.string("environmentCardResidency"), "closed")
        XCTAssertEqual(docked.bool("surfaceSettled"), true)
        XCTAssertEqual(docked.bool("surfaceRenderingReady"), true)
        XCTAssertEqual(docked.bool("surfaceAnchorMatched"), true)
        XCTAssertEqual(docked.string("surfaceParent"), "EnchronPlaybackSurfaceAnchor")
        XCTAssertEqual(docked.double("immersionAmount") ?? .nan, immersionAmount, accuracy: 0.001)
        XCTAssertTrue(anyElement("EnvironmentHome-page", in: app).waitForNonExistence(timeout: 10), "Environment Card must close before Docked becomes the active presentation.")
        try await Task.sleep(for: .seconds(2))
        attachState(docked, name: "docked-temporary-quiet-room-environment-state")
        attachScreenshot(from: app, name: "docked-temporary-quiet-room-environment")

        guard tapElement(anyElement("PlayerPanel-button-exit-spatial", in: app), named: "Return to Window") else { return }
        try observeTransitionToMainWindow(app: app, windowSurface: windowState, sourcePresentation: "docked-temporary-quiet-room-environment", targetPresentation: "window", expectedChrome: "on")
        let restored = try XCTUnwrap(waitForState(in: app, identifier: "PlayerUI-window-control-plane", timeout: 30) {
            $0.string("presentation") == "window" && $0.string("attached") == "window"
                && $0.string("environment") == environmentID && $0.string("environmentEffect") == "dark"
                && $0.string("environmentCardResidency") == "closed" && $0.bool("videoVisible") == true
        })
        XCTAssertEqual(restored.string("session"), session)
        XCTAssertEqual(restored.double("immersionAmount") ?? .nan, immersionAmount, accuracy: 0.001)
        XCTAssertTrue(windowState.waitForExistence(timeout: 10), "Window playback must be visible after returning from Docked.")
        try await Task.sleep(for: .seconds(2))
        attachState(restored, name: "docked-restored-active-environment-state")
        attachScreenshot(from: app, name: "docked-restored-active-environment")
    }

    @MainActor
    private func launchRegisteredMediaAfterOpeningDarkEnvironment(identifiers: [String], activeEnvironmentID: String = "ocean") -> XCUIApplication? {
        guard let identifier = identifiers.first else { return nil }
        let app = launchVisionProRegressionApp()
        guard let initialCard = waitForHittableRegisteredMediaCard(identifier: identifier, in: app, timeout: 30) else {
            XCTFail("Registered media was unavailable before format normalization.")
            return nil
        }
        initialCard.tap()
        resolveResumeDecisionIfNeeded(in: app)
        guard restoreWindowPlaybackIfSpatialPresentationIsActive(in: app),
              restoreFlatWindowFormatIfNeeded(in: app),
              tapElement(app.buttons["PlayerUI-InfoBar-button-back"].firstMatch, named: "Return to Files after format normalization"),
              filterMediaLibrary(to: identifier, in: app),
              tapElement(anyElement("Navigation-Ornament-tab-environment", in: app), named: "Environments"),
              requireHittable(anyElement("EnvironmentHome-page", in: app), named: "Environment Card Volume", timeout: 20) else { return nil }

        let carousel = anyElement("EnvironmentCard-carousel", in: app)
        guard requireHittable(carousel, named: "Environment Card carousel") else { return nil }
        let openIdentifier = "EnvironmentCard-button-environment-\(activeEnvironmentID)"
        var focused: XCUIElement?
        for attempt in 0..<5 {
            if let open = firstHittableElement(matching: openIdentifier, in: app.buttons, timeout: 2) { focused = open; break }
            if attempt < 4 { carousel.swipeLeft(velocity: .slow) }
        }
        guard let open = focused else {
            attachScreenshot(from: app, name: "active-environment-card-not-focused")
            XCTFail("Environment Card carousel did not expose \(activeEnvironmentID).")
            return nil
        }
        open.tap()
        guard waitForState(in: app, identifier: "PlayerUI-application-state", timeout: 30, where: {
            $0.string("environment") == activeEnvironmentID && $0.string("environmentEffect") == "light" && $0.string("immersiveSpaceResidency") == "open"
        }) != nil else { return nil }
        guard let effect = firstHittableElement(matching: "EnvironmentCard-effect-\(activeEnvironmentID)", in: app.buttons, timeout: 3) else {
            XCTFail("Switch Environment to Dark Mode did not become hittable.")
            return nil
        }
        effect.tap()
        guard waitForState(in: app, identifier: "PlayerUI-application-state", timeout: 30, where: {
            $0.string("environment") == activeEnvironmentID && $0.string("environmentEffect") == "dark" && $0.string("immersiveSpaceResidency") == "open"
        }) != nil,
        tapElement(anyElement("Navigation-Ornament-tab-files", in: app), named: "Files") else { return nil }

        let card = button(identifier, in: app)
        guard requireHittable(card, named: "Filtered media while the Environment Card is open", timeout: 10) else {
            attachScreenshot(from: app, name: "active-environment-media-card-not-hittable")
            return nil
        }
        card.tap()
        let resume = app.buttons["PlayerUI-resumeDecision-primary"].firstMatch
        let windowState = windowStateElement(in: app)
        if resume.waitForExistence(timeout: 3) == false, windowState.exists == false {
            attachScreenshot(from: app, name: "active-environment-media-first-spatial-tap-did-not-launch")
            card.tap()
        }
        if resume.waitForExistence(timeout: 5) { resume.tap() }
        return app
    }

    @MainActor
    private func filterMediaLibrary(to mediaCardIdentifier: String, in app: XCUIApplication) -> Bool {
        let prefix = "MediaLibrary-grid-video-"
        guard mediaCardIdentifier.hasPrefix(prefix) else {
            XCTFail("Configured media identifier was not a video card.")
            return false
        }
        let visibleName = (String(mediaCardIdentifier.dropFirst(prefix.count)) as NSString).deletingPathExtension
        guard tapElement(app.buttons["FileBrowsing-FilesScreen-search-button"].firstMatch, named: "Media Library search button") else { return false }
        let search = app.textFields["FileBrowsing-FilesScreen-search"].firstMatch
        guard tapElement(search, named: "Media Library search") else { return false }
        search.typeText(visibleName)
        guard requireHittable(button(mediaCardIdentifier, in: app), named: "Media filtered by its full filename") else {
            attachScreenshot(from: app, name: "active-environment-media-search-did-not-filter")
            return false
        }
        return true
    }

    @MainActor
    private func observeTransitionToSpatialPresentation(
        app: XCUIApplication, originalSurface: XCUIElement, originalTransportControl: XCUIElement, targetPresentation: String
    ) throws -> RegressionStateSnapshot {
        let exitSpatial = anyElement("PlayerPanel-button-exit-spatial", in: app)
        let spatialState = spatialStateElement(in: app)
        let deadline = Date().addingTimeInterval(20)
        var samples: [String] = []
        var observedTwoUsableInterfaces = false
        var observedTargetPreparation = false
        var observedMediaLoadingSpinner = false
        var twoUsableStartedAt: Date?
        var lastWindowSnapshot = RegressionStateSnapshot(rawValue: "element-absent")
        var settledTargetSnapshot: RegressionStateSnapshot?

        while Date() < deadline {
            let targetStateExists = spatialState.exists
            let targetSnapshot = targetStateExists ? RegressionStateSnapshot(rawValue: spatialState.value as? String ?? "value-unavailable") : nil
            let windowExists = originalSurface.exists
            let windowValue = windowExists && !targetStateExists
                ? (originalSurface.value as? String ?? "value-unavailable")
                : (windowExists ? "not-read-after-target-appeared" : "element-absent")
            if windowExists && !targetStateExists { lastWindowSnapshot = RegressionStateSnapshot(rawValue: windowValue) }
            let windowUsable = windowExists && originalTransportControl.exists && originalTransportControl.isHittable
            let exitExists = exitSpatial.exists
            let exitFrame = exitExists ? exitSpatial.frame : .zero
            let targetUsable = exitExists && exitSpatial.isEnabled && exitFrame.width > 0 && exitFrame.height > 0 && targetSnapshot?.bool("controlsInteractive") == true
            let targetSettled = targetSnapshot?.string("presentation") == targetPresentation
                && targetSnapshot?.string("attached") == targetPresentation && targetSnapshot?.bool("surfaceSettled") == true
                && (targetPresentation != "panorama" || targetSnapshot?.string("surfaceContentType") == "equirectangular")
            if lastWindowSnapshot.string("surfacePresentation") == targetPresentation || targetSnapshot?.string("attached") == targetPresentation {
                observedTargetPreparation = true
            }
            if lastWindowSnapshot.string("loadingSpinner") == "on" || targetSnapshot?.string("loadingSpinner") == "on" {
                observedMediaLoadingSpinner = true
            }
            samples.append(
                "\(Date().timeIntervalSince1970):windowExists=\(windowExists);windowUsable=\(windowUsable);targetUsable=\(targetUsable);windowState=\(windowValue);targetState=\(targetSnapshot?.rawValue ?? "element-absent")"
            )
            let now = Date()
            if windowUsable && targetUsable {
                let startedAt = twoUsableStartedAt ?? now
                twoUsableStartedAt = startedAt
                if now.timeIntervalSince(startedAt) >= 0.5 { observedTwoUsableInterfaces = true; break }
            } else {
                twoUsableStartedAt = nil
            }
            if targetUsable && !windowUsable && targetSettled { settledTargetSnapshot = targetSnapshot; break }
            Thread.sleep(forTimeInterval: 0.1)
        }

        attachText(samples.joined(separator: "\n"), name: "\(targetPresentation)-handoff-timeline")
        if !exitSpatial.exists || !spatialState.exists {
            attachCurrentState(of: originalSurface, name: "\(targetPresentation)-handoff-window-state-at-failure")
            attachCurrentState(of: spatialState, name: "\(targetPresentation)-handoff-target-state-at-failure")
            attachScreenshot(from: app, name: "\(targetPresentation)-handoff-failure")
        }
        XCTAssertFalse(observedTwoUsableInterfaces, "Window playback and the target attached controls were usable at the same time.")
        XCTAssertFalse(observedMediaLoadingSpinner, "A Presentation Transition must not show the media loading spinner.")
        XCTAssertTrue(observedTargetPreparation, "The target playback surface did not begin preparing while the source was fading.")
        let exitActionName = targetPresentation == "panorama" ? "Return to Portal" : "Return to Window"
        guard requireHittable(exitSpatial, named: exitActionName, timeout: 5) else {
            throw DeviceRegressionFailure.targetControlsUnavailable(targetPresentation)
        }
        XCTAssertFalse(
            app.descendants(matching: .any)["PlayerUI-TopAction-dock"].firstMatch.isHittable,
            "The Window and spatial playback interfaces must not both accept Presentation input."
        )
        return try XCTUnwrap(
            settledTargetSnapshot,
            "The target never produced one complete RealityKit settlement confirmation."
        )
    }

    @MainActor
    private func observeTransitionToMainWindow(
        app: XCUIApplication, windowSurface: XCUIElement, sourcePresentation: String, targetPresentation: String, expectedChrome: String
    ) throws {
        var samples: [String] = []
        let reached = poll(timeout: 20) {
            let windowValue = windowSurface.exists ? (windowSurface.value as? String ?? "value-unavailable") : "element-absent"
            let snapshot = RegressionStateSnapshot(rawValue: windowValue)
            let usable = windowSurface.exists && snapshot.string("presentation") == targetPresentation
                && snapshot.string("transition") == "none" && snapshot.string("chrome") == expectedChrome
                && snapshot.bool("windowInteractive") == true && snapshot.bool("videoVisible") == true
            samples.append("\(Date().timeIntervalSince1970):windowUsable=\(usable);windowState=\(windowValue)")
            return usable
        }
        attachText(samples.joined(separator: "\n"), name: "\(sourcePresentation)-return-handoff-timeline")
        if !reached {
            attachCurrentState(of: windowSurface, name: "\(sourcePresentation)-return-window-state-at-failure")
            attachScreenshot(from: app, name: "\(sourcePresentation)-return-handoff-failure")
        }
        XCTAssertTrue(reached, "The \(targetPresentation) main-window presentation did not become the only usable interface after the Presentation Transition.")
    }
}
