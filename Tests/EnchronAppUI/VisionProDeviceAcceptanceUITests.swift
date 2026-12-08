import XCTest

nonisolated final class VisionProDeviceAcceptanceUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
#if targetEnvironment(simulator)
        throw XCTSkip("Final spatial presentation requires Apple Vision Pro.")
#endif
    }

    @MainActor
    private func launchToPlaybackControlPlane(
        extraEnvironment: [String: String] = [:],
        missingMediaMessage: String = "The installed device library has no media available for playback diagnostics."
    ) -> (app: XCUIApplication, controlPlane: XCUIElement) {
        let app = XCUIApplication()
        app.launchEnvironment["ENCHRON_CONTROLS_AUTO_HIDE_SECONDS"] = "300"
        for (key, value) in extraEnvironment { app.launchEnvironment[key] = value }
        app.launch()
        let controlPlane = windowStateElement(in: app)
        if controlPlane.waitForExistence(timeout: 3) == false {
            let media = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH 'MediaLibrary-grid-video-'")).firstMatch
            XCTAssertTrue(media.waitForExistence(timeout: 20), missingMediaMessage)
            media.tap()
        }
        XCTAssertTrue(controlPlane.waitForExistence(timeout: 30), "Real playback never exposed the Window control plane.")
        return (app, controlPlane)
    }

    @MainActor
    func testRealPlaybackCapturesPhysicalScreenAndState() throws {
        let (app, controlPlane) = launchToPlaybackControlPlane()
        let rewind = app.buttons["PlayerPanel-button-rewind"].firstMatch
        let playPause = app.buttons["PlayerPanel-button-play"].firstMatch
        let forward = app.buttons["PlayerPanel-button-forward"].firstMatch
        let progress = anyElement("PlayerPanel-progress", in: app)
        for element in [rewind, playPause, forward, progress] { XCTAssertTrue(element.waitForExistence(timeout: 10)) }

        waitForLifecycle("playing", in: controlPlane)
        Thread.sleep(forTimeInterval: 0.5)
        let startupA = attachCheckpoint(name: "01-startup-a", controlPlane: controlPlane, app: app)
        Thread.sleep(forTimeInterval: 1)
        let startupB = attachCheckpoint(name: "02-startup-b", controlPlane: controlPlane, app: app)
        assertContinuousPlayback(from: startupA, to: startupB, context: "startup")

        playPause.tap()
        waitForLifecycle("paused", in: controlPlane)
        let paused = attachCheckpoint(name: "03-paused", controlPlane: controlPlane, app: app)
        XCTAssertEqual(paused.lifecycle?.lowercased(), "paused")
        XCTAssertEqual(paused.double("actualRate") ?? .nan, 0, accuracy: 0.01)

        playPause.tap()
        waitForLifecycle("playing", in: controlPlane)
        let resumedA = attachCheckpoint(name: "04-resumed-a", controlPlane: controlPlane, app: app)
        Thread.sleep(forTimeInterval: 1)
        let resumedB = attachCheckpoint(name: "05-resumed-b", controlPlane: controlPlane, app: app)
        assertContinuousPlayback(from: resumedA, to: resumedB, context: "resume")

        forward.tap()
        waitForStreamEpoch(after: resumedB.uint64("streamEpoch"), in: controlPlane)
        let seekA = attachCheckpoint(name: "06-forward-seek-a", controlPlane: controlPlane, app: app)
        Thread.sleep(forTimeInterval: 1)
        let seekB = attachCheckpoint(name: "07-forward-seek-b", controlPlane: controlPlane, app: app)
        assertContinuousPlayback(from: seekA, to: seekB, context: "playing seek")

        playPause.tap()
        waitForLifecycle("paused", in: controlPlane)
        _ = attachCheckpoint(name: "08-forward-seek-paused", controlPlane: controlPlane, app: app)
    }

    @MainActor
    func testRealPlaybackSeekToEndDoesNotPresentLoadError() throws {
        let (app, controlPlane) = launchToPlaybackControlPlane()
        let progress = anyElement("PlayerPanel-progress", in: app)
        let thumb = anyElement("PlayerPanel-thumb", in: app)
        XCTAssertTrue(progress.waitForExistence(timeout: 10))
        XCTAssertTrue(thumb.waitForExistence(timeout: 10))
        waitForLifecycle("playing", in: controlPlane)

        let before = stateSnapshot(of: controlPlane)
        thumb.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.5, thenDragTo: progress.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)))

        waitForStreamEpoch(after: before.uint64("streamEpoch"), in: controlPlane)
        Thread.sleep(forTimeInterval: 1)
        XCTAssertFalse(app.staticTexts["Failed to Load"].firstMatch.exists, "Seeking to the media end presented the playback error overlay.")
        let after = attachCheckpoint(name: "seek-to-end-after", controlPlane: controlPlane, app: app)
        XCTAssertNotEqual(after.lifecycle?.lowercased(), "failed")
    }

    @MainActor
    func testRealVideoAACDiagnostic() throws {
        let (app, controlPlane) = launchToPlaybackControlPlane(
            extraEnvironment: ["ENCHRON_VERIFICATION_DISABLE_PLAYBACK_DEBUG_RECORDER": "1"],
            missingMediaMessage: "The installed device library has no reusable real-video diagnostic entry."
        )
        waitForLifecycle("playing", in: controlPlane)
        waitForPreRateMediaEvidence(in: controlPlane)
        _ = attachCheckpoint(name: "real-video-aac-00-pre-rate", controlPlane: controlPlane, app: app)
        Thread.sleep(forTimeInterval: 2.2)
        let tailCheckpoint = attachCheckpoint(name: "real-video-aac-00-tail", controlPlane: controlPlane, app: app)
        XCTAssertGreaterThan(tailCheckpoint.double("actualRate") ?? 0, 0.5, "Playback timebase did not start after the fixed observation window.")
        guard tailCheckpoint.double("actualRate") ?? 0 > 0.5 else { return }
        assertTwoSecondAudioVideoContinuation(controlPlane: controlPlane, app: app, context: "real AAC")
    }

    @MainActor
    func testRealVideoSufficientRateReapplyDiagnostic() throws {
        let (app, controlPlane) = launchToPlaybackControlPlane(
            extraEnvironment: [
                "ENCHRON_VERIFICATION_DISABLE_PLAYBACK_DEBUG_RECORDER": "1",
                "ENCHRON_VERIFY_SUFFICIENT_RATE_REAPPLY": "1"
            ],
            missingMediaMessage: "The installed device library has no reusable real-video diagnostic entry."
        )
        waitForLifecycle("playing", in: controlPlane)
        waitForPreRateMediaEvidence(in: controlPlane)
        let preRate = attachCheckpoint(name: "real-video-aac-00-pre-rate", controlPlane: controlPlane, app: app)
        XCTAssertEqual(preRate.double("actualRate") ?? .nan, 0, accuracy: 0.01, "The causal experiment did not capture the stopped pre-reapply timebase.")

        let terminal = waitForReapplyTerminalState(in: controlPlane)
        if terminal.bool("reapplyVideoSufficient") != true {
            _ = attachCheckpoint(name: "real-video-aac-00-tail", controlPlane: controlPlane, app: app)
            XCTFail("classification=videoNeverSufficient; the rate-reapply hypothesis was not evaluated.")
            return
        }
        if terminal.bool("hasAudio") == true, terminal.bool("reapplyAudioSufficient") != true {
            _ = attachCheckpoint(name: "real-video-aac-00-tail", controlPlane: controlPlane, app: app)
            XCTFail("classification=audioNeverSufficient; the rate-reapply hypothesis was not evaluated.")
            return
        }

        _ = poll(timeout: 5, interval: 0.05) {
            let s = stateSnapshot(of: controlPlane)
            return (s.double("actualRate") ?? 0) > 0.5 && (s.double("effectiveRate") ?? 0) > 0.5
        }
        let tail = attachCheckpoint(name: "real-video-aac-00-tail", controlPlane: controlPlane, app: app)
        XCTAssertNotNil(tail.uint64("reapplyActivationSequence"))
        XCTAssertNotNil(tail.int64("reapplyAnchorValue"))
        XCTAssertNotNil(tail.int64("reapplyAnchorTimescale"))
        XCTAssertNotNil(tail.int64("reapplyAnchorEpoch"))
        XCTAssertNotNil(tail.uint64("reapplyAnchorFlags"))
        XCTAssertGreaterThan(tail.double("reapplyRequestedRate") ?? 0, 0)
        XCTAssertEqual(tail.bool("reapplyVideoSufficient"), true)
        if tail.bool("hasAudio") == true {
            XCTAssertEqual(tail.bool("reapplyAudioRequired"), true)
            XCTAssertEqual(tail.bool("reapplyAudioSufficient"), true)
        }
        XCTAssertEqual(tail.double("reapplyDirectRate") ?? .nan, 0, accuracy: 0.01)
        XCTAssertEqual(tail.double("reapplyEffectiveRate") ?? .nan, 0, accuracy: 0.01)
        XCTAssertEqual(tail.uint64("reapplyAttemptCount"), 1)
        XCTAssertEqual(tail.uint64("reapplyClaimCount"), 1)
        XCTAssertEqual(tail.string("reapplyOutcome"), "reapplied")
        XCTAssertGreaterThan(tail.double("actualRate") ?? 0, 0.5)
        XCTAssertGreaterThan(tail.double("effectiveRate") ?? 0, 0.5)
        guard tail.double("actualRate") ?? 0 > 0.5, tail.double("effectiveRate") ?? 0 > 0.5,
              tail.uint64("reapplyAttemptCount") == 1, tail.uint64("reapplyClaimCount") == 1,
              tail.string("reapplyOutcome") == "reapplied" else { return }
        assertTwoSecondAudioVideoContinuation(controlPlane: controlPlane, app: app, context: "sufficient-media rate reapply")
    }

    @MainActor
    private func assertTwoSecondAudioVideoContinuation(controlPlane: XCUIElement, app: XCUIApplication, context: String) {
        Thread.sleep(forTimeInterval: 1)
        let checkpointA = attachCheckpoint(name: "real-video-aac-01-a", controlPlane: controlPlane, app: app)
        Thread.sleep(forTimeInterval: 1)
        let checkpointB = attachCheckpoint(name: "real-video-aac-02-b", controlPlane: controlPlane, app: app)
        assertContinuousPlayback(from: checkpointA, to: checkpointB, context: context)
        XCTAssertGreaterThan(checkpointB.uint64("audioRendererSamples") ?? 0, checkpointA.uint64("audioRendererSamples") ?? 0)
    }

    @MainActor
    func testUR12AcousticCalibrationTone() throws {
        runAudioEngineCalibration(sessionMode: "default", markerPrefix: "audioengine-default-calibration", label: "Audio-engine default tone")
    }

    @MainActor
    func testAudioEngineMoviePlaybackAcousticCalibrationTone() throws {
        runAudioEngineCalibration(sessionMode: "moviePlayback", markerPrefix: "audioengine-movie-calibration", label: "Audio-engine moviePlayback tone")
    }

    @MainActor
    private func runAudioEngineCalibration(sessionMode: String, markerPrefix: String, label: String) {
        let app = XCUIApplication()
        app.launchEnvironment["ENCHRON_ACOUSTIC_CALIBRATION"] = "1"
        app.launchEnvironment["ENCHRON_ACOUSTIC_SESSION_MODE"] = sessionMode
        app.launchEnvironment["ENCHRON_ACOUSTIC_ARMING_DELAY_SECONDS"] = "2"
        app.launch()
        let status = anyElement("AcousticCalibration-status", in: app)
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        expectElementValue(status, equals: "playing", timeout: 10, message: "\(label) never began. Current state: \(String(describing: status.value))")
        attachAcousticStatusMarker("\(markerPrefix)-start", status: status)
        expectElementValue(status, equals: "finished", timeout: 15, message: "\(label) did not finish. Current state: \(String(describing: status.value))")
        attachAcousticStatusMarker("\(markerPrefix)-end", status: status)
    }

    @MainActor
    func testAudioEngineDefaultManualPhaseAcousticCalibrationTone() throws {
        let app = XCUIApplication()
        app.launchEnvironment["ENCHRON_ACOUSTIC_CALIBRATION"] = "1"
        app.launchEnvironment["ENCHRON_ACOUSTIC_SESSION_MODE"] = "default"
        app.launchEnvironment["ENCHRON_ACOUSTIC_MANUAL_START"] = "1"
        app.launch()

        let status = anyElement("AcousticCalibration-status", in: app)
        let engineSnapshot = anyElement("AcousticCalibration-engine-snapshot", in: app)
        let toneManifest = anyElement("AcousticCalibration-tone-manifest", in: app)
        let sourceEvidence = anyElement("AcousticCalibration-source-evidence", in: app)
        let runtimeTimeline = anyElement("AcousticCalibration-runtime-timeline", in: app)
        let mixerTapEnvelope = anyElement("AcousticCalibration-mixer-tap-envelope", in: app)
        let mixerTapEnvelopeHash = anyElement("AcousticCalibration-mixer-tap-envelope-sha256", in: app)
        let start = app.buttons["AcousticCalibration-start"].firstMatch
        for element in [status, engineSnapshot, toneManifest, sourceEvidence, runtimeTimeline, mixerTapEnvelope, mixerTapEnvelopeHash, start] {
            XCTAssertTrue(element.waitForExistence(timeout: 10))
        }

        attachAcousticStatusMarker("audioengine-default-calibration-manual-phase-start", status: status, rendererSnapshot: engineSnapshot)
        start.tap()
        expectElementValue(status, equals: "playing", timeout: 10, message: "Manual audio-engine tone never began. Current state: \(String(describing: status.value))")
        let finishedResult = waitForElementValue(status, equals: "finished", timeout: 15)
        attachAcousticStatusMarker("audioengine-default-calibration-manual-phase-end", status: status, rendererSnapshot: engineSnapshot)

        let observedEngine = engineSnapshot.value as? String ?? ""
        attachToneManifest(toneManifest.value as? String ?? "")
        let observedSource = sourceEvidence.value as? String ?? ""
        let observedTimeline = runtimeTimeline.value as? String ?? ""
        let observedMixerEnvelope = mixerTapEnvelope.value as? String ?? ""
        let observedMixerEnvelopeHash = mixerTapEnvelopeHash.value as? String ?? ""
        attachAcousticJSONEvidence(name: "acoustic-source-envelope", json: observedSource)
        attachAcousticJSONEvidence(name: "acoustic-runtime-timeline", json: observedTimeline)
        attachAcousticJSONEvidence(name: "acoustic-mixer-tap-envelope", json: observedMixerEnvelope)
        XCTAssertFalse(observedMixerEnvelopeHash.isEmpty, "acoustic-mixer-tap-envelope-sha256 accessibility value is empty")
        attachText(observedMixerEnvelopeHash, name: "acoustic-mixer-tap-envelope-sha256")

        let sourceObject = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(observedSource.utf8)) as? [String: Any])
        XCTAssertEqual(sourceObject["frameLength"] as? Int, 384_000)
        XCTAssertEqual(sourceObject["formatSampleRate"] as? Double, 48_000)
        XCTAssertEqual((sourceObject["sourcePCMHash"] as? String)?.count, 64)
        XCTAssertEqual((sourceObject["scannedBursts"] as? [[String: Any]])?.count, 11)
        let timelineObject = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(observedTimeline.utf8)) as? [String: Any])
        XCTAssertEqual(timelineObject["expectedFinalSampleTime"] as? Int, 384_000)
        XCTAssertGreaterThanOrEqual((timelineObject["samples"] as? [[String: Any]])?.count ?? 0, 30)
        let calibrationSessionID = try XCTUnwrap(timelineObject["calibrationSessionID"] as? String)
        let mixerObject = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(observedMixerEnvelope.utf8)) as? [String: Any])
        XCTAssertEqual(mixerObject["calibrationSessionID"] as? String, calibrationSessionID)
        let preStartBusFormat = try XCTUnwrap(mixerObject["preStartBusFormat"] as? [String: Any])
        XCTAssertGreaterThan(preStartBusFormat["sampleRate"] as? Double ?? 0, 0)
        let callbacks = try XCTUnwrap(mixerObject["callbacks"] as? [[String: Any]])
        XCTAssertGreaterThan(callbacks.count, 0)
        let callbackRates = Set(callbacks.compactMap { $0["bufferSampleRate"] as? Double })
        let callbackChannels = Set(callbacks.compactMap { $0["bufferChannelCount"] as? Int })
        let audioTimeRates = Set(callbacks.compactMap { $0["audioTimeSampleRate"] as? Double })
        XCTAssertEqual(callbackRates.count, 1)
        XCTAssertEqual(callbackChannels.count, 1)
        XCTAssertEqual(audioTimeRates, callbackRates)
        XCTAssertGreaterThan(mixerObject["callbackCount"] as? Int ?? 0, 0)
        XCTAssertGreaterThanOrEqual(mixerObject["totalFrames"] as? Int ?? 0, 384_000)
        XCTAssertEqual(observedMixerEnvelopeHash.count, 64)
        XCTAssertTrue(observedEngine.contains("calibrationSessionID=\(calibrationSessionID)"))
        XCTAssertEqual(finishedResult, .completed, "Manual audio-engine tone did not finish. Current state: \(String(describing: status.value))")
        XCTAssertTrue(observedEngine.contains("engineError=none"), "Audio engine reported an error: \(observedEngine)")
        XCTAssertTrue(observedEngine.contains("audioSessionMode=AVAudioSessionModeDefault"), "Audio-engine session mode did not remain default: \(observedEngine)")
    }

    @MainActor
    func testSampleBufferAudioRendererAcousticCalibrationTone() throws {
        try runSampleBufferAcousticCalibration(audioSessionMode: "moviePlayback", markerPrefix: "sample-buffer-calibration")
    }

    @MainActor
    func testSampleBufferDefaultAudioSessionAcousticCalibrationTone() throws {
        try runSampleBufferAcousticCalibration(audioSessionMode: "default", markerPrefix: "sample-buffer-default-calibration")
    }

    @MainActor
    private func runSampleBufferAcousticCalibration(audioSessionMode: String, markerPrefix: String) throws {
        let app = XCUIApplication()
        app.launchEnvironment["ENCHRON_SAMPLE_BUFFER_ACOUSTIC_CALIBRATION"] = "1"
        app.launchEnvironment["ENCHRON_SAMPLE_BUFFER_ACOUSTIC_SESSION_MODE"] = audioSessionMode
        app.launchEnvironment["ENCHRON_SAMPLE_BUFFER_ACOUSTIC_ARMING_DELAY_SECONDS"] = "2"
        app.launchEnvironment["ENCHRON_SAMPLE_BUFFER_ACOUSTIC_MANUAL_START"] = "1"
        app.launch()

        let status = anyElement("SampleBufferAcousticCalibration-status", in: app)
        let rendererSnapshot = anyElement("SampleBufferAcousticCalibration-renderer-snapshot", in: app)
        let start = app.buttons["SampleBufferAcousticCalibration-start"].firstMatch
        for element in [status, rendererSnapshot, start] { XCTAssertTrue(element.waitForExistence(timeout: 10)) }
        attachAcousticStatusMarker("\(markerPrefix)-start", status: status, rendererSnapshot: rendererSnapshot)
        start.tap()
        expectElementValue(status, equals: "playing", timeout: 10, message: "Sample-buffer tone never began. Current state: \(String(describing: status.value))")
        let finishedResult = waitForElementValue(status, equals: "finished", timeout: 15)
        attachAcousticStatusMarker("\(markerPrefix)-end", status: status, rendererSnapshot: rendererSnapshot)
        let observedRenderer = rendererSnapshot.value as? String ?? ""
        XCTAssertEqual(finishedResult, .completed, "Sample-buffer tone did not finish. Current state: \(String(describing: status.value))")
        XCTAssertTrue(observedRenderer.contains("rendererError=none"), "Sample-buffer renderer reported an error: \(observedRenderer)")
        XCTAssertFalse(observedRenderer.contains("rendererStatus=failed"), "Sample-buffer renderer failed: \(observedRenderer)")
        let expectedMode = audioSessionMode == "default" ? "AVAudioSessionModeDefault" : "AVAudioSessionModeMoviePlayback"
        XCTAssertTrue(observedRenderer.contains("audioSessionMode=\(expectedMode)"), "Sample-buffer session mode did not match C/D matrix input: \(observedRenderer)")
    }

    @MainActor
    func testRealPlaybackAcousticTimeline() throws {
        let (app, controlPlane) = launchToPlaybackControlPlane()
        let playPause = app.buttons["PlayerPanel-button-play"].firstMatch
        let forward = app.buttons["PlayerPanel-button-forward"].firstMatch
        XCTAssertTrue(playPause.waitForExistence(timeout: 10))
        XCTAssertTrue(forward.waitForExistence(timeout: 10))

        waitForLifecycle("playing", in: controlPlane)
        waitForActualRate(above: 0.5, in: controlPlane)
        _ = attachAcousticMarker("initial-play-start", controlPlane: controlPlane)
        Thread.sleep(forTimeInterval: 6)
        _ = attachAcousticMarker("initial-play-end", controlPlane: controlPlane)

        playPause.tap()
        waitForLifecycle("paused", in: controlPlane)
        _ = attachAcousticMarker("pause-start", controlPlane: controlPlane)
        Thread.sleep(forTimeInterval: 4)
        _ = attachAcousticMarker("pause-end", controlPlane: controlPlane)

        playPause.tap()
        waitForLifecycle("playing", in: controlPlane)
        waitForActualRate(above: 0.5, in: controlPlane)
        _ = attachAcousticMarker("resume-start", controlPlane: controlPlane)
        Thread.sleep(forTimeInterval: 6)
        let resumed = attachAcousticMarker("resume-end", controlPlane: controlPlane)

        forward.tap()
        waitForStreamEpoch(after: resumed.uint64("streamEpoch"), in: controlPlane)
        waitForActualRate(above: 0.5, in: controlPlane)
        _ = attachAcousticMarker("seek-play-start", controlPlane: controlPlane)
        Thread.sleep(forTimeInterval: 6)
        _ = attachAcousticMarker("seek-play-end", controlPlane: controlPlane)

        playPause.tap()
        waitForLifecycle("paused", in: controlPlane)
        _ = attachAcousticMarker("final-pause-start", controlPlane: controlPlane)
        Thread.sleep(forTimeInterval: 4)
        _ = attachAcousticMarker("final-pause-end", controlPlane: controlPlane)
    }

    @MainActor
    private func waitForElementValue(_ element: XCUIElement, equals value: String, timeout: TimeInterval) -> XCTWaiter.Result {
        XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: element)], timeout: timeout)
    }

    @MainActor
    private func expectElementValue(_ element: XCUIElement, equals value: String, timeout: TimeInterval, message: String) {
        XCTAssertEqual(waitForElementValue(element, equals: value, timeout: timeout), .completed, message)
    }

    @MainActor
    private func attachCheckpoint(name: String, controlPlane: XCUIElement, app: XCUIApplication) -> RegressionStateSnapshot {
        let state = controlPlane.value as? String ?? "<missing control-plane value>"
        attachText(state, name: "\(name)-state")
        attachText(app.debugDescription, name: "\(name)-hierarchy")
        let screenshotAttachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot(), quality: .original)
        screenshotAttachment.name = "\(name)-screen"
        screenshotAttachment.lifetime = .keepAlways
        add(screenshotAttachment)
        return RegressionStateSnapshot(rawValue: state)
    }

    @MainActor
    private func attachAcousticMarker(_ name: String, controlPlane: XCUIElement) -> RegressionStateSnapshot {
        let state = controlPlane.value as? String ?? "<missing control-plane value>"
        attachText("wallClock=\(Date().timeIntervalSince1970);state=\(state)", name: "acoustic-\(name)")
        return RegressionStateSnapshot(rawValue: state)
    }

    @MainActor
    private func attachAcousticStatusMarker(_ name: String, status: XCUIElement, rendererSnapshot: XCUIElement? = nil) {
        let observedStatus = status.value as? String ?? "<missing calibration status>"
        let observedRenderer = rendererSnapshot?.value as? String ?? "rendererSnapshot=notRequested"
        attachText("wallClock=\(Date().timeIntervalSince1970);state=status=\(observedStatus);\(observedRenderer)", name: "acoustic-\(name)")
    }

    @MainActor
    private func attachToneManifest(_ manifest: String) {
        XCTAssertFalse(manifest.isEmpty, "AcousticToneManifest accessibility value is empty")
        attachText(manifest, name: "acoustic-tone-manifest")
        let sourceHash = (try? JSONSerialization.jsonObject(with: Data(manifest.utf8)) as? [String: Any])?["sourceHash"] as? String ?? "missing"
        XCTAssertNotEqual(sourceHash, "missing", "AcousticToneManifest sourceHash is missing")
        attachText(sourceHash, name: "acoustic-tone-manifest-sha256")
    }

    @MainActor
    private func attachAcousticJSONEvidence(name: String, json: String) {
        XCTAssertFalse(json.isEmpty, "\(name) accessibility value is empty")
        XCTAssertNoThrow(try JSONSerialization.jsonObject(with: Data(json.utf8)))
        attachText(json, name: name)
    }

    @MainActor
    private func waitForLifecycle(_ lifecycle: String, in controlPlane: XCUIElement) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS[c] %@", "lifecycle=\(lifecycle)"), object: controlPlane)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 10), .completed, "Playback never reached \(lifecycle). Current state: \(String(describing: controlPlane.value))")
    }

    @MainActor
    private func waitForStreamEpoch(after previousEpoch: UInt64?, in controlPlane: XCUIElement) {
        guard let previousEpoch else { XCTFail("The pre-seek checkpoint did not expose streamEpoch."); return }
        if !poll(timeout: 10, { (stateSnapshot(of: controlPlane).uint64("streamEpoch") ?? 0) > previousEpoch }) {
            XCTFail("Seek did not establish a new stream epoch. Current state: \(String(describing: controlPlane.value))")
        }
    }

    @MainActor
    private func waitForActualRate(above minimumRate: Double, in controlPlane: XCUIElement) {
        if !poll(timeout: 10, { (stateSnapshot(of: controlPlane).double("actualRate") ?? 0) > minimumRate }) {
            XCTFail("Playback timebase did not start. Current state: \(String(describing: controlPlane.value))")
        }
    }

    @MainActor
    private func waitForPreRateMediaEvidence(in controlPlane: XCUIElement) {
        let reached = poll(timeout: 20) {
            let s = stateSnapshot(of: controlPlane)
            return s.bool("displayedPixel") == true && (s.uint64("videoSamples") ?? 0) > 0
                && (s.uint64("audioSamples") ?? 0) > 0 && (s.uint64("audioRendererSamples") ?? 0) > 0
        }
        if !reached {
            XCTFail("Real-video pre-rate media evidence did not become observable. Current state: \(String(describing: controlPlane.value))")
        }
    }

    @MainActor
    private func waitForReapplyTerminalState(in controlPlane: XCUIElement) -> RegressionStateSnapshot {
        let terminalOutcomes: Set<String> = [
            "reapplied", "rateAlreadyActive", "timedOut", "staleBeforeReapply", "invalidatedByNewActivation",
            "invalidatedBySeek", "invalidatedByPause", "invalidatedByRateChange", "invalidatedByEpochChange",
            "invalidatedByStop", "invalidatedByClose"
        ]
        var latest = RegressionStateSnapshot(rawValue: "")
        if let matched = pollValue(timeout: 5, interval: 0.05, { () -> RegressionStateSnapshot? in
            latest = stateSnapshot(of: controlPlane)
            return latest.string("reapplyOutcome").map(terminalOutcomes.contains) == true ? latest : nil
        }) {
            return matched
        }
        XCTFail("Rate-reapply verification did not reach a terminal state. Current state: \(String(describing: controlPlane.value))")
        return latest
    }

    private func assertContinuousPlayback(from previous: RegressionStateSnapshot, to current: RegressionStateSnapshot, context: String) {
        XCTAssertEqual(current.lifecycle?.lowercased(), "playing", context)
        XCTAssertEqual(current.string("session"), previous.string("session"), context)
        XCTAssertEqual(current.uint64("streamEpoch"), previous.uint64("streamEpoch"), context)
        XCTAssertGreaterThan(current.double("actualRate") ?? 0, 0.5, context)
        XCTAssertGreaterThan(current.double("position") ?? 0, (previous.double("position") ?? 0) + 0.25, context)
        XCTAssertGreaterThan(current.uint64("videoSamples") ?? 0, previous.uint64("videoSamples") ?? 0, context)
        XCTAssertGreaterThan(current.uint64("rendererInputs") ?? 0, previous.uint64("rendererInputs") ?? 0, context)
        XCTAssertEqual(current.bool("bootstrapComplete"), true, context)
        XCTAssertEqual(current.bool("componentReady"), true, context)
        XCTAssertEqual(current.bool("displayedPixel"), true, context)
        if current.bool("hasAudio") == true {
            XCTAssertGreaterThan(current.uint64("audioSamples") ?? 0, previous.uint64("audioSamples") ?? 0, context)
            XCTAssertGreaterThan(current.uint64("audioRendererSamples") ?? 0, previous.uint64("audioRendererSamples") ?? 0, context)
            XCTAssertEqual(current.string("audioRendererStatus"), "rendering", context)
            XCTAssertEqual(current.double("audioRendererVolume") ?? 0, 1, accuracy: 0.01)
            XCTAssertEqual(current.bool("audioRendererMuted"), false, context)
            XCTAssertEqual(current.string("audioRendererError"), "none", context)
            XCTAssertEqual(current.bool("audioSessionActive"), true, context)
            XCTAssertEqual(current.string("audioSessionCategory"), "AVAudioSessionCategoryPlayback", context)
            XCTAssertEqual(current.string("audioSessionMode"), "AVAudioSessionModeMoviePlayback", context)
            XCTAssertFalse(current.string("audioOutputPorts", default: "").isEmpty, context)
            XCTAssertGreaterThan(current.double("systemOutputVolume") ?? 0, 0, context)
        }
    }
}
