import Foundation
import XCTest

nonisolated final class DockedPlacementUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
#if targetEnvironment(simulator)
        throw XCTSkip("Docked placement regression requires Apple Vision Pro.")
#endif
    }

    @MainActor
    func testDockedLightModeAndDarkModeUseOneStableEnvironmentIdentity() async throws {
        let identifier = try VisionProRegressionConfiguration.mediaCardIdentifiers(minimumCount: 1)[0]
        guard let app = launchRegisteredSpatialMedia(identifier: identifier),
              restoreWindowPlaybackIfSpatialPresentationIsActive(in: app),
              restoreFlatWindowFormatIfNeeded(in: app) else { return }

        let windowState = windowStateElement(in: app)
        let spatialState = app.descendants(matching: .any)["PlayerUI-spatial-state"].firstMatch
        let baseline = try XCTUnwrap(waitForState(windowState, timeout: 30, where: isPlainWindowState))
        let session = try XCTUnwrap(baseline.string("session"))

        guard enterDocked(in: app, effect: "dark") else { return }
        let dark = try XCTUnwrap(waitForState(spatialState, timeout: 30) {
            $0.string("presentation") == "docked" && $0.string("environment") != "none"
                && $0.string("environmentEffect") == "dark" && $0.string("environmentCardResidency") == "closed"
                && $0.bool("surfaceSettled") == true && $0.bool("surfaceAnchorMatched") == true && $0.bool("surfaceRenderingReady") == true
        })
        let environmentIdentity = try XCTUnwrap(dark.string("environment"))
        XCTAssertEqual(dark.string("session"), session)
        attachState(dark, name: "docked-dark-state")
        try await Task.sleep(for: .seconds(2))
        attachScreenshot(from: app, name: "docked-dark")

        guard returnToWindow(in: app) else { return }
        let afterDark = try XCTUnwrap(waitForState(windowState, timeout: 30, where: isPlainWindowState))
        XCTAssertEqual(afterDark.string("session"), session)
        attachState(afterDark, name: "window-after-temporary-dark-environment")

        guard enterDocked(in: app, effect: "light") else { return }
        let light = try XCTUnwrap(waitForState(spatialState, timeout: 30) {
            $0.string("presentation") == "docked" && $0.string("environment") == environmentIdentity
                && $0.string("environmentEffect") == "light" && $0.string("environmentCardResidency") == "closed"
                && $0.bool("surfaceSettled") == true && $0.bool("surfaceAnchorMatched") == true && $0.bool("surfaceRenderingReady") == true
        })
        XCTAssertEqual(light.string("session"), session)
        attachState(light, name: "docked-light-state")
        try await Task.sleep(for: .seconds(2))
        attachScreenshot(from: app, name: "docked-light")

        guard returnToWindow(in: app) else { return }
        let afterLight = try XCTUnwrap(waitForState(windowState, timeout: 30, where: isPlainWindowState))
        XCTAssertEqual(afterLight.string("session"), session)
        attachState(afterLight, name: "window-after-temporary-light-environment")
        attachScreenshot(from: app, name: "window-after-temporary-dock-environments")
        attachHumanReviewBoundary(
            "Compare the Light Mode and Dark Mode recording segments for the same Environment identity and confirm the effect changes the visible environment without obscuring playback.",
            name: "docked-light-dark-environment-human-review"
        )
    }

    @MainActor
    func testDockedPlacementPersistsAcrossSessionsAndProcessRestart() async throws {
        let identifiers = try VisionProRegressionConfiguration.mediaCardIdentifiers(minimumCount: 2)
        guard let app = launchRegisteredSpatialMedia(identifier: identifiers[0]),
              enterDocked(in: app) else { return }

        let spatialState = spatialStateElement(in: app)
        let initial = try XCTUnwrap(waitForState(spatialState, timeout: 30) {
            $0.string("presentation") == "docked" && $0.bool("surfaceSettled") == true && $0.bool("surfaceAnchorMatched") == true
        })
        assertSurfaceMatchesPlacement(initial)
        let initialPlacement = try placementTuple(from: initial)
        guard let adjusted = try adjustDockedPlacement(in: app, spatialState: spatialState, from: initialPlacement, targetHeight: 0.75) else { return }
        assertSurfaceMatchesPlacement(adjusted)
        attachState(adjusted, name: "docked-placement-adjusted")
        attachScreenshot(from: app, name: "docked-placement-01-adjusted")

        let adjustedPlacement = try placementTuple(from: adjusted)
        let firstSession = try XCTUnwrap(adjusted.string("session"))
        guard returnToWindow(in: app),
              tapElement(app.buttons["PlayerUI-InfoBar-button-back"].firstMatch, named: "Back to Media Library") else { return }
        guard let secondCard = waitForHittableRegisteredMediaCard(identifier: identifiers[1], in: app, timeout: 30) else {
            XCTFail("Second registered media was unavailable for placement persistence.")
            return
        }
        secondCard.tap()
        resolveResumeDecisionIfNeeded(in: app)
        _ = try XCTUnwrap(waitForState(windowStateElement(in: app), timeout: 60) {
            $0.string("attached") == "window" && $0.string("session") != firstSession && $0.bool("displayedPixel") == true
        })

        guard enterDocked(in: app) else { return }
        let nextSession = try XCTUnwrap(waitForState(spatialState, timeout: 90) {
            $0.string("presentation") == "docked" && matchesPlacement($0, adjustedPlacement)
        })
        XCTAssertNotEqual(nextSession.string("session"), firstSession)
        assertSurfaceMatchesPlacement(nextSession)
        attachState(nextSession, name: "docked-placement-restored-new-session")

        app.terminate()
        app.launch()
        guard let relaunchedCard = waitForHittableRegisteredMediaCard(identifier: identifiers[0], in: app, timeout: 30) else {
            XCTFail("Registered media was unavailable after the App process restart.")
            return
        }
        relaunchedCard.tap()
        resolveResumeDecisionIfNeeded(in: app)
        guard enterDocked(in: app) else { return }
        let afterProcessRestart = try XCTUnwrap(waitForState(spatialState, timeout: 90) {
            $0.string("presentation") == "docked" && matchesPlacement($0, adjustedPlacement)
        })
        assertSurfaceMatchesPlacement(afterProcessRestart)
        attachState(afterProcessRestart, name: "docked-placement-restored-process-restart")
        attachScreenshot(from: app, name: "docked-placement-02-restored-process-restart")

        guard tapElement(anyElement("PlayerPanel-button-settings", in: app), named: "Docked Settings after return"),
              tapElement(app.buttons["PlayerPanel-DockedPlacement-reset"].firstMatch, named: "Restore Defaults") else { return }
        let resetState = try XCTUnwrap(waitForState(spatialState, timeout: 20) { matchesPlacement($0, initialPlacement) })
        assertSurfaceMatchesPlacement(resetState)
        attachState(resetState, name: "docked-placement-restored-defaults")
        attachScreenshot(from: app, name: "docked-placement-03-restored-defaults")
        attachHumanReviewBoundary(
            "Review adjustment, new Media Session, process restart, and Restore Defaults segments for actual spatial movement and stable placement rather than state-only persistence.",
            name: "docked-placement-persistence-human-review"
        )
    }

    @MainActor
    func testDockedPlacementIsolatedByEnvironmentAndSharedAcrossEffects() async throws {
        let identifier = try VisionProRegressionConfiguration.mediaCardIdentifiers(minimumCount: 1)[0]
        guard let app = launchRegisteredSpatialMedia(identifier: identifier),
              restoreWindowPlaybackIfSpatialPresentationIsActive(in: app),
              restoreFlatWindowFormatIfNeeded(in: app),
              enterDocked(in: app, effect: "light") else { return }

        let spatialState = spatialStateElement(in: app)
        let initial = try XCTUnwrap(waitForState(spatialState, timeout: 30) {
            $0.string("presentation") == "docked" && $0.string("environment") == "ocean"
                && $0.string("environmentEffect") == "light" && $0.bool("surfaceSettled") == true && $0.bool("surfaceAnchorMatched") == true
        })
        let initialPlacement = try placementTuple(from: initial)
        guard let adjusted = try adjustDockedPlacement(in: app, spatialState: spatialState, from: initialPlacement, targetHeight: 0) else { return }
        let adjustedPlacement = try placementTuple(from: adjusted)
        assertSurfaceMatchesPlacement(adjusted)
        attachState(adjusted, name: "docked-placement-ocean-light-adjusted")

        guard returnToWindow(in: app), enterDocked(in: app, effect: "default") else { return }
        let isolated = try XCTUnwrap(waitForState(spatialState, timeout: 60) {
            $0.string("presentation") == "docked" && $0.string("environment") == "quiet-room" && $0.string("environmentEffect") == "none"
                && abs(($0.double("viewerHeight") ?? adjustedPlacement.0) - adjustedPlacement.0) > 0.1
                && abs(($0.double("screenDistance") ?? adjustedPlacement.1) - adjustedPlacement.1) > 0.1
                && $0.bool("surfaceSettled") == true
        })
        assertSurfaceMatchesPlacement(isolated)
        attachState(isolated, name: "docked-placement-quiet-room-isolated")
        attachScreenshot(from: app, name: "docked-placement-04-quiet-room-isolated")

        guard returnToWindow(in: app), enterDocked(in: app, effect: "dark") else { return }
        let sharedAcrossEffects = try XCTUnwrap(waitForState(spatialState, timeout: 60) {
            $0.string("presentation") == "docked" && $0.string("environment") == "ocean"
                && $0.string("environmentEffect") == "dark" && matchesPlacement($0, adjustedPlacement) && $0.bool("surfaceSettled") == true
        })
        assertSurfaceMatchesPlacement(sharedAcrossEffects)
        attachState(sharedAcrossEffects, name: "docked-placement-ocean-dark-restored")
        attachScreenshot(from: app, name: "docked-placement-05-ocean-dark-restored")
        attachHumanReviewBoundary(
            "Review the Ocean Light Mode adjustment, Quiet Room isolation, and Ocean Dark Mode restoration segments for actual spatial placement changes.",
            name: "docked-placement-environment-isolation-human-review"
        )
    }

    private func isPlainWindowState(_ state: RegressionStateSnapshot) -> Bool {
        state.string("presentation") == "window" && state.string("attached") == "window"
            && state.string("environment") == "none" && state.string("environmentEffect") == "none"
            && state.string("immersiveSpaceResidency") == "closed" && state.string("environmentCardResidency") == "closed"
    }

    private func placementTuple(from state: RegressionStateSnapshot) throws -> (Double, Double, Double) {
        (try XCTUnwrap(state.double("viewerHeight")), try XCTUnwrap(state.double("screenDistance")), try XCTUnwrap(state.double("screenElevation")))
    }

    private func matchesPlacement(_ state: RegressionStateSnapshot, _ expected: (Double, Double, Double)) -> Bool {
        abs((state.double("viewerHeight") ?? .nan) - expected.0) < 0.001
            && abs((state.double("screenDistance") ?? .nan) - expected.1) < 0.001
            && abs((state.double("screenElevation") ?? .nan) - expected.2) < 0.001
    }

    @MainActor
    private func adjustDockedPlacement(
        in app: XCUIApplication, spatialState: XCUIElement,
        from initial: (Double, Double, Double), targetHeight: CGFloat
    ) throws -> RegressionStateSnapshot? {
        guard tapElement(anyElement("PlayerPanel-button-settings", in: app), named: "Docked Settings") else { return nil }
        dragDetentedSlider(anyElement("PlayerPanel-Height-slider", in: app), from: normalized(initial.0, lower: -3, upper: 1), to: targetHeight, named: "Height")
        dragDetentedSlider(anyElement("PlayerPanel-Distance-slider", in: app), from: normalized(initial.1, lower: 9, upper: 25), to: 0.75, named: "Distance")
        dragDetentedSlider(anyElement("PlayerPanel-Elevation-slider", in: app), from: normalized(initial.2, lower: 0, upper: 90), to: 0.75, named: "Elevation")
        return try XCTUnwrap(waitForState(spatialState, timeout: 20) {
            abs(($0.double("viewerHeight") ?? initial.0) - initial.0) > 0.1
                && abs(($0.double("screenDistance") ?? initial.1) - initial.1) > 0.1
                && abs(($0.double("screenElevation") ?? initial.2) - initial.2) > 1
                && $0.bool("surfaceSettled") == true
        })
    }

    @MainActor
    private func enterDocked(in app: XCUIApplication, effect: String = "light") -> Bool {
        guard tapElement(anyElement("PlayerUI-TopAction-dock", in: app), named: "Dock", timeout: 30) else { return false }
        let effectButton = button("PlayerUI-DockMenu-\(effect)", in: app)
        guard requireHittable(effectButton, named: "Dock with \(effect.capitalized)") else { return false }
        attachScreenshot(from: app, name: "docked-placement-menu-open")
        effectButton.tap()
        let exit = anyElement("PlayerPanel-button-exit-spatial", in: app)
        let spatialState = spatialStateElement(in: app)
        let windowState = windowStateElement(in: app)
        guard requirePresentationRequest(in: app, windowState: windowState, targetPresentation: "docked") else { return false }
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            if exit.exists, exit.isHittable, spatialState.exists { return true }
            if app.alerts["Failed to Load"].firstMatch.exists || app.alerts["Playback Error"].firstMatch.exists { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        attachCurrentState(of: windowState, name: "docked-entry-window-state-at-failure")
        attachCurrentState(of: spatialState, name: "docked-entry-target-state-at-failure")
        attachScreenshot(from: app, name: "docked-entry-failure")
        XCTFail("Docked playback and its attached controls did not become usable.")
        return false
    }

    @MainActor
    private func returnToWindow(in app: XCUIApplication) -> Bool {
        guard tapElement(anyElement("PlayerPanel-button-exit-spatial", in: app), named: "Return to Window") else { return false }
        let windowState = windowStateElement(in: app)
        guard waitForState(windowState, timeout: 30, where: {
            $0.string("presentation") == "window" && $0.string("transition") == "none"
                && $0.string("pendingSpatialEffect") == "none" && $0.string("attached") == "window"
                && $0.bool("videoVisible") == true && $0.string("chrome") == "on"
        }) != nil else {
            attachCurrentState(of: windowState, name: "light-dark-window-return-state-at-failure")
            attachScreenshot(from: app, name: "light-dark-window-return-failure")
            XCTFail("Window playback did not become usable after leaving Docked playback.")
            return false
        }
        return true
    }

    private func normalized(_ value: Double, lower: Double, upper: Double) -> CGFloat {
        CGFloat((value - lower) / (upper - lower))
    }

    private func assertSurfaceMatchesPlacement(_ state: RegressionStateSnapshot, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(state.double("surfaceWorldDistance") ?? .nan, state.double("screenDistance") ?? .nan, accuracy: 0.03, file: file, line: line)
        XCTAssertEqual(state.double("surfaceWorldElevation") ?? .nan, state.double("screenElevation") ?? .nan, accuracy: 0.5, file: file, line: line)
        let scale = state.double("screenScale") ?? .nan
        for key in ["surfaceLocalScaleX", "surfaceLocalScaleY", "surfaceLocalScaleZ"] {
            XCTAssertEqual(state.double(key) ?? .nan, scale, accuracy: 0.01, "Docked surface scale is not uniform or does not match Screen Size.", file: file, line: line)
        }
        XCTAssertGreaterThan(state.double("surfaceForwardToUserDot") ?? -1, 0.995, "Docked surface is not facing the user.", file: file, line: line)
        XCTAssertEqual(state.bool("surfaceAnchorMatched"), true, file: file, line: line)
        XCTAssertEqual(state.bool("surfaceRenderingReady"), true, file: file, line: line)
    }
}
