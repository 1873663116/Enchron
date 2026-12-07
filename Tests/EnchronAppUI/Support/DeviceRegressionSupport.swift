import Foundation
import ImageIO
import XCTest

nonisolated struct RegressionStateSnapshot: Equatable {
    let rawValue: String
    private let fields: [String: String]

    init(rawValue: String) {
        self.rawValue = rawValue
        fields = Dictionary(
            uniqueKeysWithValues: rawValue
                .split(separator: ";")
                .compactMap { field -> (String, String)? in
                    let parts = field.split(separator: "=", maxSplits: 1)
                    guard parts.count == 2 else { return nil }
                    return (String(parts[0]), String(parts[1]))
                }
        )
    }

    var lifecycle: String? { fields["lifecycle"] }
    func string(_ key: String) -> String? { fields[key] }
    func string(_ key: String, default defaultValue: String) -> String { fields[key] ?? defaultValue }
    func double(_ key: String) -> Double? { fields[key].flatMap(Double.init) }
    func int64(_ key: String) -> Int64? { fields[key].flatMap(Int64.init) }
    func uint64(_ key: String) -> UInt64? { fields[key].flatMap(UInt64.init) }
    func bool(_ key: String) -> Bool? { fields[key].flatMap(Bool.init) }

    func hasRecognizedPanoramaContentType() -> Bool {
        switch fields["surfaceContentType"] {
        case "equirectangular", "halfEquirectangular", "parametricImmersive": true
        default: false
        }
    }

    func hasConfirmedPanoramaAdoption() -> Bool {
        if hasRecognizedPanoramaContentType() { return true }
        guard fields["formatProvenance"] == "userOverride",
              fields["surfaceActualImmersiveMode"]?.lowercased() == "progressive" else { return false }
        let projectionMatches = switch fields["projection"] {
        case "equirectangular180": fields["rendererProjectionKind"]?.lowercased() == "halfequirectangular"
        case "equirectangular360", "customAngle": fields["rendererProjectionKind"]?.lowercased() == "equirectangular"
        default: false
        }
        let viewingModeMatches = switch fields["stereoLayout"] {
        case "mono": fields["surfaceActualViewingMode"]?.lowercased() == "mono"
        case "multiview", "sideBySide", "topBottom": fields["surfaceActualViewingMode"]?.lowercased() == "stereo"
        default: false
        }
        return projectionMatches && viewingModeMatches
    }
}

enum DeviceRegressionFailure: LocalizedError {
    case targetControlsUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .targetControlsUnavailable(let presentation):
            "The \(presentation) controls did not become usable during the presentation handoff."
        }
    }
}

enum VisionProRegressionConfiguration {
    static let generatedMediaCardIdentifiers = [
        "MediaLibrary-grid-video-sdr-bframe-multiaudio-avsync-30s.mp4",
        "MediaLibrary-grid-video-sdr-bframe-multiaudio-subtitles-30s.mkv"
    ]

    static func mediaCardIdentifiers(minimumCount: Int) throws -> [String] {
        let configured = ProcessInfo.processInfo.environment["ENCHRON_DEVICE_REGRESSION_MEDIA_CARD_IDS"]?
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.isEmpty == false } ?? []
        let identifiers = configured.isEmpty ? generatedMediaCardIdentifiers : configured
        guard identifiers.count >= minimumCount else {
            throw XCTSkip("The regression configuration needs at least \(minimumCount) Media Library accessibility identifiers.")
        }
        return identifiers
    }
}

@MainActor
extension XCTestCase {
    func anyElement(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    func button(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(identifier: identifier).firstMatch
    }

    func windowStateElement(in app: XCUIApplication) -> XCUIElement {
        anyElement("PlayerUI-window-control-plane", in: app)
    }

    func spatialStateElement(in app: XCUIApplication) -> XCUIElement {
        anyElement("PlayerUI-spatial-state", in: app)
    }

    func stateSnapshot(of element: XCUIElement) -> RegressionStateSnapshot {
        RegressionStateSnapshot(rawValue: element.value as? String ?? "")
    }

    func attachText(_ text: String, name: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func attachPNG(_ data: Data, name: String) {
        let attachment = XCTAttachment(uniformTypeIdentifier: "public.png", name: name, payload: data, userInfo: nil)
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func poll(timeout: TimeInterval, interval: TimeInterval = 0.1, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            Thread.sleep(forTimeInterval: interval)
        }
        return false
    }

    func pollValue<T>(timeout: TimeInterval, interval: TimeInterval = 0.1, _ producer: () -> T?) -> T? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let value = producer() { return value }
            Thread.sleep(forTimeInterval: interval)
        }
        return nil
    }

    @discardableResult
    func tapElement(
        _ element: XCUIElement,
        named name: String,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Bool {
        guard requireHittable(element, named: name, timeout: timeout, file: file, line: line) else { return false }
        element.tap()
        return true
    }

    func launchVisionProRegressionApp(
        controlsAutoHideSeconds: Int = 300,
        isolatesPlaybackState: Bool = true
    ) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["ENCHRON_SPATIAL_ACCEPTANCE"] = "1"
        app.launchEnvironment["ENCHRON_DEVICE_REGRESSION_PREFERENCES_SUITE"] = "app.enchron.device-regression"
        app.launchEnvironment["ENCHRON_DEVICE_REGRESSION_PREFERENCES_RESET_TOKEN"] = UUID().uuidString
        if isolatesPlaybackState {
            app.launchEnvironment["ENCHRON_TEST_MEDIA_STATE_SUITE"] = "1"
            app.launchEnvironment["ENCHRON_TEST_MEDIA_STATE_RESET_TOKEN"] = UUID().uuidString
        }
        app.launchEnvironment["ENCHRON_CONTROLS_AUTO_HIDE_SECONDS"] = String(controlsAutoHideSeconds)
        app.launch()
        return app
    }

    func launchSpatialRegressionApp(controlsAutoHideSeconds: Int = 300) -> XCUIApplication {
        launchVisionProRegressionApp(controlsAutoHideSeconds: controlsAutoHideSeconds)
    }

    func launchRegisteredWindowMedia(
        identifier: String,
        controlsAutoHideSeconds: Int = 300,
        isolatesPlaybackState: Bool = true,
        failureScreenshotName: String = "registered-window-media-not-hittable"
    ) -> XCUIApplication? {
        let app = launchVisionProRegressionApp(
            controlsAutoHideSeconds: controlsAutoHideSeconds,
            isolatesPlaybackState: isolatesPlaybackState
        )
        guard let card = waitForHittableRegisteredMediaCard(identifier: identifier, in: app, timeout: 30) else {
            XCTFail("Registered media \(identifier) did not become hittable while scrolling the Media Library.")
            attachScreenshot(from: app, name: failureScreenshotName)
            return nil
        }
        card.tap()
        resolveResumeDecisionIfNeeded(in: app)
        return app
    }

    func launchRegisteredSpatialMedia(
        identifier: String,
        controlsAutoHideSeconds: Int = 300
    ) -> XCUIApplication? {
        launchRegisteredWindowMedia(
            identifier: identifier,
            controlsAutoHideSeconds: controlsAutoHideSeconds,
            failureScreenshotName: "registered-media-card-not-hittable"
        )
    }

    func waitForHittableRegisteredMediaCard(
        identifier: String,
        in app: XCUIApplication,
        timeout: TimeInterval
    ) -> XCUIElement? {
        let deadline = Date().addingTimeInterval(timeout)
        let card = button(identifier, in: app)
        if card.waitForExistence(timeout: min(2, timeout)), card.isEnabled, card.isHittable { return card }
        if card.exists {
            app.activate()
            let reactivated = button(identifier, in: app)
            if reactivated.waitForExistence(timeout: min(2, timeout)), reactivated.isEnabled, reactivated.isHittable {
                return reactivated
            }
        }
        guard let libraryScrollView = largestMediaLibraryScrollView(in: app) else { return nil }
        for _ in 0..<8 where Date() < deadline {
            libraryScrollView.swipeDown()
            if card.exists, card.isEnabled, card.isHittable { return card }
        }
        while Date() < deadline {
            if card.exists, card.isEnabled, card.isHittable { return card }
            libraryScrollView.swipeUp()
        }
        return nil
    }

    func resolveResumeDecisionIfNeeded(in app: XCUIApplication, prefersRestart: Bool = false) {
        let restart = app.buttons["PlayerUI-resumeDecision-secondary"].firstMatch
        if prefersRestart, restart.waitForExistence(timeout: 2) {
            restart.tap()
            return
        }
        let resume = app.buttons["PlayerUI-resumeDecision-primary"].firstMatch
        if resume.waitForExistence(timeout: 2) {
            resume.tap()
            return
        }
        if restart.waitForExistence(timeout: 0.5) { restart.tap() }
    }

    func requireContinuousPlayback(
        after baseline: RegressionStateSnapshot,
        in stateElement: XCUIElement,
        app: XCUIApplication,
        name: String,
        timeout: TimeInterval = 15,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> RegressionStateSnapshot? {
        let baselinePosition = baseline.double("position") ?? 0
        let baselineVideoSamples = baseline.uint64("videoSamples") ?? 0
        let baselineRendererInputs = baseline.uint64("rendererInputs") ?? 0
        let baselineSession = baseline.string("session")
        let baselineEpoch = baseline.uint64("streamEpoch")
        let minimumObservationTime = ContinuousClock.now.advanced(by: .seconds(1))
        guard let continuous = waitForState(stateElement, timeout: timeout, file: file, line: line, where: {
            ContinuousClock.now >= minimumObservationTime
                && $0.string("lifecycle")?.lowercased() == "playing"
                && ($0.double("position") ?? 0) >= baselinePosition + 0.25
                && ($0.uint64("videoSamples") ?? 0) > baselineVideoSamples
                && ($0.uint64("rendererInputs") ?? 0) > baselineRendererInputs
                && $0.bool("displayedPixel") == true
                && $0.string("session") == baselineSession
                && $0.uint64("streamEpoch") == baselineEpoch
        }) else {
            attachCurrentState(of: stateElement, name: "\(name)-state-at-failure")
            attachScreenshot(from: app, name: "\(name)-failure")
            return nil
        }
        attachState(continuous, name: "\(name)-state")
        attachScreenshot(from: app, name: name)
        return continuous
    }

    func assertMechanicalAudioOutputAdvanced(
        from baseline: RegressionStateSnapshot,
        to current: RegressionStateSnapshot,
        context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard current.bool("hasAudio") == true else { return }
        XCTAssertGreaterThan(current.uint64("audioSamples") ?? 0, baseline.uint64("audioSamples") ?? 0, "\(context) did not deliver additional audio samples.", file: file, line: line)
        XCTAssertGreaterThan(
            current.uint64("audioRendererSamples") ?? 0, baseline.uint64("audioRendererSamples") ?? 0,
            "\(context) did not deliver additional audio renderer samples.", file: file, line: line
        )
        XCTAssertEqual(current.bool("audioSessionActive"), true, "\(context) did not keep the system audio session active.", file: file, line: line)
        XCTAssertNotEqual(current.string("audioOutputPorts"), "", "\(context) did not expose an active audio output route.", file: file, line: line)
        XCTAssertEqual(current.string("audioRendererError"), "none", "\(context) reported an audio renderer error.", file: file, line: line)
    }

    func attachHumanReviewBoundary(_ description: String, name: String) {
        attachText(description, name: name)
    }

    func largestMediaLibraryScrollView(in app: XCUIApplication) -> XCUIElement? {
        let filesScreen = anyElement("FileBrowsing-FilesScreen", in: app)
        guard filesScreen.waitForExistence(timeout: 10) else { return nil }
        var result: XCUIElement?
        var resultArea: CGFloat = 0
        for index in 0..<8 {
            let candidate = filesScreen.scrollViews.element(boundBy: index)
            guard candidate.exists else { break }
            let area = candidate.frame.width * candidate.frame.height
            if area > resultArea {
                result = candidate
                resultArea = area
            }
        }
        return result
    }

    func restoreWindowPlaybackIfSpatialPresentationIsActive(
        in app: XCUIApplication,
        timeout: TimeInterval = 20
    ) -> Bool {
        let exitSpatial = anyElement("PlayerPanel-button-exit-spatial", in: app)
        guard exitSpatial.exists else { return true }
        let spatialState = spatialStateElement(in: app)
        guard let settledSpatialState = waitForState(in: app, identifier: "PlayerUI-spatial-state", timeout: timeout, where: {
            let presentation = $0.string("presentation")
            return (presentation == "docked" || presentation == "panorama")
                && $0.string("transition") == "none"
                && $0.string("immersiveSpaceResidency") == "open"
                && $0.string("attached") == presentation
                && $0.bool("surfaceSettled") == true
                && $0.bool("surfaceRenderingReady") == true
                && (presentation != "panorama" || $0.hasRecognizedPanoramaContentType())
        }) else {
            attachCurrentState(of: spatialState, name: "spatial-baseline-before-window-restoration-failure")
            attachScreenshot(from: app, name: "spatial-baseline-before-window-restoration-failure")
            return false
        }
        attachState(settledSpatialState, name: "spatial-baseline-before-window-restoration")
        let lifecycleBeforeReturn = settledSpatialState.uint64("immersiveSpaceLifecycleRevision") ?? 0
        let isPanorama = settledSpatialState.string("presentation") == "panorama"
        let targetPresentation = isPanorama ? "portal" : "window"
        let actionName = isPanorama
            ? "Return to Portal before restoring Flat Window playback"
            : "Return to Window before starting a Window handoff test"
        guard tapElement(exitSpatial, named: actionName, timeout: timeout) else { return false }

        let windowState = windowStateElement(in: app)
        guard waitForState(windowState, timeout: timeout, where: {
            $0.string("presentation") == targetPresentation
                && $0.string("transition") == "none"
                && $0.string("pendingSpatialEffect") == "none"
                && $0.string("attached") == targetPresentation
                && $0.bool("videoVisible") == true
                && $0.string("chrome") == (targetPresentation == "window" ? "on" : "off")
                && ($0.uint64("immersiveSpaceLifecycleRevision") ?? 0) > lifecycleBeforeReturn
        }) != nil else {
            attachCurrentState(of: windowState, name: "window-baseline-state-at-failure")
            attachCurrentState(of: spatialState, name: "spatial-state-during-window-restoration-failure")
            attachScreenshot(from: app, name: "window-baseline-restoration-failure")
            return false
        }
        return true
    }

    func restoreFlatWindowFormatIfNeeded(in app: XCUIApplication, timeout: TimeInterval = 25) -> Bool {
        let dock = anyElement("PlayerUI-TopAction-dock", in: app)
        let format = anyElement("PlayerUI-TopAction-videoFormat", in: app)
        if dock.exists, format.exists { return true }

        let applicationState = anyElement("PlayerUI-application-state", in: app)
        let spatialState = spatialStateElement(in: app)
        let loadFailure = app.alerts["Failed to Load"].firstMatch
        let settings = anyElement("PlayerPanel-button-settings", in: app)
        let windowState = windowStateElement(in: app)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if dock.exists, format.exists { return true }
            if settings.exists, let rawValue = windowState.value as? String {
                let state = RegressionStateSnapshot(rawValue: rawValue)
                if state.string("presentation") == "portal", state.string("transition") == "none", state.string("attached") == "portal" {
                    break
                }
            }
            if loadFailure.exists {
                attachCurrentState(of: applicationState, name: "persisted-portal-readiness-application-state-at-failure")
                attachCurrentState(of: spatialState, name: "persisted-portal-readiness-spatial-state-at-failure")
                attachScreenshot(from: app, name: "persisted-portal-readiness-failure")
                XCTFail("The persisted panoramic format could not settle in Portal.")
                return false
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        if settings.exists == false {
            attachCurrentState(of: applicationState, name: "window-format-restoration-application-state-at-failure")
            attachCurrentState(of: spatialState, name: "window-format-restoration-spatial-state-at-failure")
            attachScreenshot(from: app, name: "window-format-restoration-controls-unavailable")
            XCTFail("Playback controls did not reach Flat Window or Portal readiness.")
            return false
        }
        guard tapElement(settings, named: "Advanced Settings for restoring Flat video format"),
              tapElement(anyElement("PlayerPanel-Advanced-ReturnToMonoWindow", in: app), named: "Window video format") else {
            return false
        }
        let restored = waitForState(windowState, timeout: timeout) {
            $0.string("presentation") == "window"
                && $0.string("attached") == "window"
                && $0.string("projection") == "flat"
                && $0.string("stereoLayout") == "mono"
                && $0.bool("videoVisible") == true
                && $0.string("chrome") == "on"
        }
        guard restored != nil,
              requireHittable(dock, named: "Dock after restoring Flat video format"),
              requireHittable(format, named: "Video Format after restoring Flat video format") else {
            attachCurrentState(of: windowState, name: "flat-window-format-restoration-state-at-failure")
            attachScreenshot(from: app, name: "flat-window-format-restoration-failure")
            return false
        }
        return true
    }

    @discardableResult
    func requireHittable(
        _ element: XCUIElement,
        named name: String,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Bool {
        let exists = element.waitForExistence(timeout: timeout)
        XCTAssertTrue(exists, "\(name) did not appear.", file: file, line: line)
        guard exists else { return false }
        if element.isEnabled == false || element.isHittable == false {
            attachText(
                "name=\(name)\nexists=\(exists)\nenabled=\(element.isEnabled)\nhittable=\(element.isHittable)\nframe=\(element.frame)\n\n\(element.debugDescription)",
                name: "\(name)-accessibility-hit-diagnostic"
            )
        }
        XCTAssertTrue(element.isEnabled, "\(name) is disabled.", file: file, line: line)
        XCTAssertTrue(element.isHittable, "\(name) is not hittable.", file: file, line: line)
        return element.isEnabled && element.isHittable
    }

    func waitForElementHittable(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        poll(timeout: timeout) { element.exists && element.isEnabled && element.isHittable }
    }

    func firstHittableElement(
        matching identifier: String,
        in query: XCUIElementQuery,
        timeout: TimeInterval
    ) -> XCUIElement? {
        let matches = query.matching(identifier: identifier)
        return pollValue(timeout: timeout) {
            for index in 0..<matches.count {
                let candidate = matches.element(boundBy: index)
                if candidate.exists, candidate.isEnabled, candidate.isHittable { return candidate }
            }
            return nil
        }
    }

    func waitForState(
        _ element: XCUIElement,
        timeout: TimeInterval,
        file: StaticString = #filePath,
        line: UInt = #line,
        where predicate: (RegressionStateSnapshot) -> Bool
    ) -> RegressionStateSnapshot? {
        var latest = RegressionStateSnapshot(rawValue: "")
        let matched: RegressionStateSnapshot? = pollValue(timeout: timeout) {
            guard element.exists, let rawValue = element.value as? String, rawValue.isEmpty == false else { return nil }
            latest = RegressionStateSnapshot(rawValue: rawValue)
            return predicate(latest) ? latest : nil
        }
        if let matched { return matched }
        XCTFail("State did not reach the required condition. Latest value: \(latest.rawValue)", file: file, line: line)
        return nil
    }

    func waitForState(
        in app: XCUIApplication,
        identifier: String,
        timeout: TimeInterval,
        file: StaticString = #filePath,
        line: UInt = #line,
        where predicate: (RegressionStateSnapshot) -> Bool
    ) -> RegressionStateSnapshot? {
        var latestValues: [String] = []
        let matched: RegressionStateSnapshot? = pollValue(timeout: timeout) {
            let element = anyElement(identifier, in: app)
            guard element.exists, let rawValue = element.value as? String, rawValue.isEmpty == false else { return nil }
            latestValues = [rawValue]
            let snapshot = RegressionStateSnapshot(rawValue: rawValue)
            return predicate(snapshot) ? snapshot : nil
        }
        if let matched { return matched }
        XCTFail("No current \(identifier) value reached the required condition. Latest values: \(latestValues)", file: file, line: line)
        return nil
    }

    func attachScreenshot(from app: XCUIApplication, name: String) {
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        writeAcceptanceShot(screenshot, name: name)
    }

    func writeAcceptanceShot(_ screenshot: XCUIScreenshot, name: String) {
        let shots = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".scratch/acceptance-shots", isDirectory: true)
        try? FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
        let slug = name.lowercased().replacingOccurrences(of: " ", with: "-").replacingOccurrences(of: "/", with: "-")
        try? screenshot.pngRepresentation.write(to: shots.appendingPathComponent("\(slug)-screen.png"))
    }

    func chromaticPixelRatio(
        in screenshot: XCUIScreenshot,
        cropNormalizedTo surfaceFrame: CGRect? = nil,
        applicationFrame: CGRect? = nil,
        sampleWidth: Int = 192,
        sampleHeight: Int = 108
    ) throws -> Double {
        let imageSource = try XCTUnwrap(CGImageSourceCreateWithData(screenshot.pngRepresentation as CFData, nil))
        let baseImage = try XCTUnwrap(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
        let drawImage: CGImage
        if let surfaceFrame, let applicationFrame {
            guard applicationFrame.width > 0, applicationFrame.height > 0 else { return 0 }
            let inspected = CGRect(
                x: surfaceFrame.minX + surfaceFrame.width * 0.08,
                y: surfaceFrame.minY + surfaceFrame.height * 0.08,
                width: surfaceFrame.width * 0.84,
                height: surfaceFrame.height * 0.58
            )
            let rect = CGRect(
                x: (inspected.minX - applicationFrame.minX) / applicationFrame.width * CGFloat(baseImage.width),
                y: (inspected.minY - applicationFrame.minY) / applicationFrame.height * CGFloat(baseImage.height),
                width: inspected.width / applicationFrame.width * CGFloat(baseImage.width),
                height: inspected.height / applicationFrame.height * CGFloat(baseImage.height)
            ).integral.intersection(CGRect(x: 0, y: 0, width: CGFloat(baseImage.width), height: CGFloat(baseImage.height)))
            drawImage = try XCTUnwrap(baseImage.cropping(to: rect))
        } else {
            drawImage = baseImage
        }
        var pixels = [UInt8](repeating: 0, count: sampleWidth * sampleHeight * 4)
        let drew = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress,
                width: sampleWidth,
                height: sampleHeight,
                bitsPerComponent: 8,
                bytesPerRow: sampleWidth * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .low
            context.draw(drawImage, in: CGRect(x: 0, y: 0, width: sampleWidth, height: sampleHeight))
            return true
        }
        guard drew else { return 0 }
        var chromatic = 0
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            let red = Int(pixels[offset]), green = Int(pixels[offset + 1]), blue = Int(pixels[offset + 2])
            let hi = max(red, max(green, blue)), lo = min(red, min(green, blue))
            if hi >= 140, hi - lo >= 80 { chromatic += 1 }
        }
        return Double(chromatic) / Double(sampleWidth * sampleHeight)
    }

    func requireGeneratedColorBarsAreWearerVisible(
        in app: XCUIApplication,
        timeout: TimeInterval,
        attachmentName: String,
        minimumChromaticPixelRatio: Double = 0.05,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var lastScreenshot = app.screenshot()
        var lastRatio = 0.0
        while Date() < deadline {
            lastScreenshot = app.screenshot()
            lastRatio = try chromaticPixelRatio(in: lastScreenshot)
            if lastRatio >= minimumChromaticPixelRatio {
                attachPNG(lastScreenshot.pngRepresentation, name: attachmentName)
                attachText("chromaticPixelRatio=\(String(format: "%.4f", lastRatio));minimum=\(String(format: "%.4f", minimumChromaticPixelRatio))", name: "\(attachmentName)-pixel-measurement")
                return true
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        attachPNG(lastScreenshot.pngRepresentation, name: attachmentName)
        attachText("chromaticPixelRatio=\(String(format: "%.4f", lastRatio));minimum=\(String(format: "%.4f", minimumChromaticPixelRatio))", name: "\(attachmentName)-pixel-measurement")
        let ratioText = String(format: "%.4f", lastRatio)
        let minText = String(format: "%.4f", minimumChromaticPixelRatio)
        XCTFail(
            "The generated color-bar fixture did not become wearer-visible within \(timeout) seconds; chromatic pixel ratio was \(ratioText), below the required \(minText).",
            file: file, line: line
        )
        return false
    }

    func attachState(_ snapshot: RegressionStateSnapshot, name: String) {
        attachText(snapshot.rawValue, name: name)
    }

    func attachCurrentState(of element: XCUIElement, name: String) {
        let rawValue = element.exists ? (element.value as? String ?? "element=present;value=unavailable") : "element=absent"
        attachText(rawValue, name: name)
    }

    func requirePresentationRequest(
        in app: XCUIApplication,
        windowState: XCUIElement,
        targetPresentation: String,
        timeout: TimeInterval = 5
    ) -> Bool {
        let spatialState = spatialStateElement(in: app)
        let exitSpatial = anyElement("PlayerPanel-button-exit-spatial", in: app)
        if poll(timeout: timeout, {
            if exitSpatial.exists || spatialState.exists { return true }
            guard windowState.exists else { return false }
            let snapshot = stateSnapshot(of: windowState)
            return snapshot.string("transition") == targetPresentation || snapshot.string("presentation") == targetPresentation
        }) {
            return true
        }
        attachCurrentState(of: windowState, name: "\(targetPresentation)-request-window-state-at-failure")
        attachCurrentState(of: spatialState, name: "\(targetPresentation)-request-target-state-at-failure")
        attachScreenshot(from: app, name: "\(targetPresentation)-request-failure")
        XCTFail("Selecting \(targetPresentation) did not start the requested presentation.")
        return false
    }

    func dragDetentedSlider(
        _ element: XCUIElement,
        from currentPosition: CGFloat,
        to targetPosition: CGFloat,
        named name: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard requireHittable(element, named: name, file: file, line: line) else { return }
        let start = element.coordinate(withNormalizedOffset: CGVector(dx: min(max(currentPosition, 0), 1), dy: 0.35))
        let end = element.coordinate(withNormalizedOffset: CGVector(dx: min(max(targetPosition, 0), 1), dy: 0.35))
        start.press(forDuration: 0.2, thenDragTo: end)
    }
}
