import ImageIO
import Vision
import XCTest

nonisolated final class DeviceFixtureImportUITests: XCTestCase {
    private let baselineFixtureName = "sdr-bframe-multiaudio-avsync-30s.mp4"
    private let baselineFixturePickerLabel = "sdr-bframe-multiaudio-avsync-30s"
    private let externalSubRipFixtureName = "sdr-bframe-multiaudio-avsync-30s.zh-CN.srt"
    private let externalASSFixtureName = "sdr-bframe-multiaudio-avsync-30s.styled.ass"
    private let multitrackFixtureName = "sdr-bframe-multiaudio-subtitles-30s.mkv"

    override func setUpWithError() throws { continueAfterFailure = false }

    @MainActor
    func testLocalMediaReferenceCanBeRemovedAndReadded() throws {
        let app = launchVisionProRegressionApp()
        let importedCard = anyElement("MediaLibrary-grid-video-\(baselineFixtureName)", in: app)
        if importedCard.waitForExistence(timeout: 3) {
            guard removeMediaReference(importedCard, in: app) else { return }
        }
        XCTAssertTrue(importedCard.waitForNonExistence(timeout: 10))
        guard addBaselineFile(using: importedCard, in: app) else { return }

        importedCard.tap()
        let controlPlane = windowStateElement(in: app)
        guard let first = waitForState(controlPlane, timeout: 30, where: {
            $0.lifecycle?.lowercased() == "playing" && ($0.double("actualRate") ?? 0) > 0.5
                && $0.bool("displayedPixel") == true && ($0.uint64("videoSamples") ?? 0) > 0
                && ($0.uint64("rendererInputs") ?? 0) > 0
        }) else {
            attachScreenshot(from: app, name: "04-imported-fixture-playback-failure")
            XCTFail("The imported fixture did not produce sustained wearer-visible playback evidence.")
            return
        }
        guard requireContinuousPlayback(after: first, in: controlPlane, app: app, name: "media-reference-01-first-playback") != nil else { return }
        XCTAssertFalse(app.alerts["Failed to Load"].exists)

        guard tapElement(button("PlayerUI-InfoBar-button-back", in: app), named: "Back to Media Library") else { return }
        XCTAssertTrue(importedCard.waitForExistence(timeout: 20))
        guard removeMediaReference(importedCard, in: app) else { return }
        XCTAssertTrue(importedCard.waitForNonExistence(timeout: 10), "Removing the Media Reference must remove only its Media Library card.")
        attachScreenshot(from: app, name: "media-reference-02-removed")

        guard addBaselineFile(using: importedCard, in: app) else { return }
        attachScreenshot(from: app, name: "media-reference-03-readded")
        importedCard.tap()
        let reopened = try XCTUnwrap(waitForState(controlPlane, timeout: 30) {
            $0.lifecycle?.lowercased() == "playing" && $0.bool("displayedPixel") == true && $0.string("session") != first.string("session")
        })
        _ = requireContinuousPlayback(after: reopened, in: controlPlane, app: app, name: "media-reference-04-readded-playback")
    }

    @MainActor
    func testOpeningMediaAutomaticallyAssociatesSiblingSubtitles() throws {
        let app = launchVisionProRegressionApp()
        let importedCard = anyElement("MediaLibrary-grid-video-\(baselineFixtureName)", in: app)
        guard ensureGeneratedFolderImported(for: importedCard, in: app) else { return }
        importedCard.tap()

        let controlPlane = windowStateElement(in: app)
        guard let discovered = waitForState(controlPlane, timeout: 30, where: {
            $0.lifecycle?.lowercased() == "playing" && $0.bool("displayedPixel") == true
                && ($0.uint64("subtitleTracks") ?? 0) >= 2 && $0.string("subtitleTrack") == "off"
        }) else {
            attachScreenshot(from: app, name: "02-automatic-subtitle-association-failure")
            XCTFail("The two matching sidecar files were not added as distinct unselected tracks.")
            return
        }

        openWindowMenu(named: "Subtitles", in: app)
        XCTAssertNotNil(waitForHittableElement(matchingAnyLabel: [externalSubRipFixtureName], in: app, timeout: 5), "The automatically associated SubRip file is missing from Subtitles.")
        XCTAssertNotNil(waitForHittableElement(matchingAnyLabel: [externalASSFixtureName], in: app, timeout: 5), "The automatically associated ASS file is missing from Subtitles.")
        guard requireContinuousPlayback(after: discovered, in: controlPlane, app: app, name: "automatic-subtitle-association-remains-playing") != nil else { return }
        XCTAssertEqual(discovered.string("subtitleTrack"), "off")
        attachScreenshot(from: app, name: "automatic-subtitle-candidates-and-off")
    }

    @MainActor
    func testSelectingAndDisablingSubtitlesPreservesMediaSession() throws {
        let app = launchVisionProRegressionApp()
        let importedCard = anyElement("MediaLibrary-grid-video-\(baselineFixtureName)", in: app)
        guard ensureGeneratedFolderImported(for: importedCard, in: app) else { return }
        importedCard.tap()

        let controlPlane = windowStateElement(in: app)
        guard let discovered = waitForState(controlPlane, timeout: 30, where: {
            $0.lifecycle?.lowercased() == "playing" && $0.bool("displayedPixel") == true
                && ($0.uint64("subtitleTracks") ?? 0) >= 2 && $0.string("subtitleTrack") == "off"
        }) else {
            attachScreenshot(from: app, name: "01-automatic-subrip-discovery-failure")
            XCTFail("The matching external subtitle files were not available for selection.")
            return
        }

        openWindowMenu(named: "Subtitles", in: app)
        let subRipTrack = waitForHittableElement(matchingAnyLabel: [externalSubRipFixtureName], in: app, timeout: 5)
        XCTAssertNotNil(subRipTrack, "The automatically associated SubRip track is missing.")
        subRipTrack?.tap()
        guard let selected = waitForState(controlPlane, timeout: 10, where: {
            $0.string("session") == discovered.string("session") && $0.lifecycle?.lowercased() == "playing"
                && $0.string("subtitleTrack") != "off" && ($0.uint64("subtitleCues") ?? 0) > 0
        }) else {
            attachScreenshot(from: app, name: "02-automatic-subrip-selection-failure")
            XCTFail("Selecting the associated SubRip track did not expose an active cue.")
            return
        }
        XCTAssertEqual(selected.string("session"), discovered.string("session"))
        XCTAssertTrue(
            waitForAccessibilityValue(anyElement("PlayerUI-active-subtitles", in: app), containing: "Enchron 字幕验证", timeout: 5),
            "The active subtitle surface did not receive the Chinese SubRip cue."
        )
        try assertScreenshot(from: app, containsText: "字幕验证", attachmentName: "subtitle-selection-01-subrip-chinese-rendered")

        openWindowMenu(named: "Subtitles", in: app)
        let assTrack = waitForHittableElement(matchingAnyLabel: [externalASSFixtureName], in: app, timeout: 5)
        XCTAssertNotNil(assTrack, "The automatically associated ASS track is missing.")
        assTrack?.tap()
        guard let selectedASS = waitForState(controlPlane, timeout: 10, where: {
            $0.string("session") == discovered.string("session") && $0.lifecycle?.lowercased() == "playing"
                && $0.string("subtitleTrack") != "off" && $0.string("subtitleTrack") != selected.string("subtitleTrack")
                && ($0.uint64("subtitleCues") ?? 0) > 0
        }) else { return }
        XCTAssertTrue(waitForAccessibilityValue(anyElement("PlayerUI-active-subtitles", in: app), containing: "Enchron GPU PIXEL PROOF", timeout: 5))
        attachState(selectedASS, name: "subtitle-selection-02-ass-selected")
        attachScreenshot(from: app, name: "subtitle-selection-02-ass-selected")

        openWindowMenu(named: "Subtitles", in: app)
        let off = waitForHittableElement(matchingAnyLabel: ["Off"], in: app, timeout: 5)
        XCTAssertNotNil(off, "Subtitles did not expose Off.")
        off?.tap()
        guard let disabled = waitForState(controlPlane, timeout: 8, where: {
            $0.string("session") == discovered.string("session") && $0.string("subtitleTrack") == "off"
                && $0.uint64("subtitleCues") == 0 && $0.lifecycle?.lowercased() == "playing"
        }) else { return }
        XCTAssertFalse(anyElement("PlayerUI-active-subtitles", in: app).exists)
        XCTAssertFalse(app.alerts["Subtitle Error"].exists)
        attachState(disabled, name: "subtitle-selection-03-off")
        attachScreenshot(from: app, name: "subtitle-selection-03-off")
        attachHumanReviewBoundary(
            "Review the clear frames for Chinese glyph integrity, ASS styling and placement, readable contrast, and complete disappearance after Off.",
            name: "subtitle-selection-human-review-boundary"
        )
    }

    @MainActor
    func testReopeningMediaRestoresTrackSelections() throws {
        let app = launchVisionProRegressionApp()
        let mediaID = "MediaLibrary-grid-video-\(multitrackFixtureName)"
        let mediaCard = anyElement(mediaID, in: app)
        guard ensureGeneratedFolderImported(for: mediaCard, in: app) else { return }
        mediaCard.tap()

        let controlPlane = windowStateElement(in: app)
        let firstSession = try XCTUnwrap(waitForState(controlPlane, timeout: 30) {
            $0.lifecycle?.lowercased() == "playing" && $0.bool("displayedPixel") == true
                && $0.uint64("audioTracks") == 2 && $0.uint64("subtitleTracks") == 3
        })

        openWindowMenu(named: "Audio Track", in: app)
        let secondAudioTrack = waitForHittableElement(matchingAnyLabel: ["Track 2"], in: app, timeout: 5)
        XCTAssertNotNil(secondAudioTrack, "The second registered audio track was missing.")
        secondAudioTrack?.tap()
        let selectedAudio = try XCTUnwrap(waitForState(controlPlane, timeout: 10) {
            $0.string("session") == firstSession.string("session") && $0.string("audioTrack") == "2"
        })
        guard let selectedAudioContinuous = requireContinuousPlayback(after: selectedAudio, in: controlPlane, app: app, name: "track-preferences-second-audio-output") else { return }
        assertMechanicalAudioOutputAdvanced(from: selectedAudio, to: selectedAudioContinuous, context: "Selected second audio track")

        openWindowMenu(named: "Subtitles", in: app)
        let chineseSubRip = waitForHittableElement(matchingAnyLabel: ["Enchron acceptance subtitles"], in: app, timeout: 5)
        XCTAssertNotNil(chineseSubRip, "The registered Chinese SubRip track was missing.")
        chineseSubRip?.tap()
        let selectedSubtitle = try XCTUnwrap(waitForState(controlPlane, timeout: 10) {
            $0.string("session") == firstSession.string("session") && $0.string("audioTrack") == selectedAudio.string("audioTrack")
                && $0.string("subtitleTrack") == "ffmpeg.subtitle.3" && ($0.uint64("subtitleCues") ?? 0) > 0
        })
        try assertScreenshot(from: app, containsText: "字幕验证", attachmentName: "01-track-preferences-selected")

        try closeAndReopen(mediaIdentifier: mediaID, controlPlane: controlPlane, in: app)
        let restored = try XCTUnwrap(waitForState(controlPlane, timeout: 30) {
            $0.string("session") != selectedSubtitle.string("session") && $0.lifecycle?.lowercased() == "playing"
                && $0.bool("displayedPixel") == true && $0.string("audioTrack") == "2"
                && $0.string("subtitleTrack") == "ffmpeg.subtitle.3" && ($0.uint64("subtitleCues") ?? 0) > 0
        })
        try assertScreenshot(from: app, containsText: "字幕验证", attachmentName: "02-track-preferences-restored")

        openWindowMenu(named: "Subtitles", in: app)
        let off = waitForHittableElement(matchingAnyLabel: ["Off"], in: app, timeout: 5)
        XCTAssertNotNil(off, "The explicit subtitle Off choice was missing.")
        off?.tap()
        _ = try XCTUnwrap(waitForState(controlPlane, timeout: 10) {
            $0.string("session") == restored.string("session") && $0.string("audioTrack") == "2"
                && $0.string("subtitleTrack") == "off" && $0.uint64("subtitleCues") == 0
        })

        try closeAndReopen(mediaIdentifier: mediaID, controlPlane: controlPlane, in: app)
        let subtitleOffRestored = try XCTUnwrap(waitForState(controlPlane, timeout: 30) {
            $0.string("session") != restored.string("session") && $0.lifecycle?.lowercased() == "playing"
                && $0.bool("displayedPixel") == true && $0.bool("componentReady") == true && $0.bool("videoVisible") == true
                && $0.uint64("boundVideoComponentRevision") == $0.uint64("videoComponentRevision")
                && $0.uint64("rendererPixelVideoComponentRevision") == $0.uint64("videoComponentRevision")
                && $0.uint64("rendererPixelStreamEpoch") == $0.uint64("streamEpoch")
                && $0.string("audioTrack") == "2" && $0.string("subtitleTrack") == "off" && $0.uint64("subtitleCues") == 0
        })
        attachState(subtitleOffRestored, name: "03-subtitle-off-restored-state")
        try assertGeneratedColorBarsBecomeVisible(in: app, timeout: 10, attachmentName: "03-subtitle-off-restored")
        attachHumanReviewBoundary(
            "Mechanical state proves that the second audio track remained selected and produced renderer samples. "
                + "Confirm its registered distinct pulse frequency through calibrated acoustic evidence; "
                + "also review restored subtitle pixels and Off disappearance.",
            name: "track-selection-restoration-human-review-boundary"
        )
    }

    @MainActor
    func testH264AutomaticSourcePlaybackOnVisionPro() throws {
        let expectation = AutomaticSourceExpectation(
            filename: "sdr-bframe-multiaudio-avsync-30s.mp4",
            pickerPath: ["TestVectors", "Enchron", "PlaybackBehavior"],
            pickerLabels: ["sdr-bframe-multiaudio-avsync-30s"],
            evidenceSlug: "matrix-h264",
            compressedFormat: .init(providerCodecName: "h264", providerCodecTag: "avc1", sampleMediaSubtype: "avc1")
        )
        let source = try openAutomaticSourcePlayback(expectation)
        let rewound = try performTransportSeek(source, direction: .rewind, evidenceSlug: "matrix-h264-03-rewind")
        let transportVerified = try performTransportSeek(rewound, direction: .forward, evidenceSlug: "matrix-h264-04-forward")
        var audio = try captureAudioSentinel(transportVerified.state, context: "H264 after progress and transport seeks")
        let overridden180 = try applyWindowPanoramaOverride(
            transportVerified, override: .halfEquirectangular,
            sourceContentKind: expectation.sourceContentKind, evidenceSlug: "matrix-h264-05-180-override"
        )
        audio = try requireAudioContinues(from: audio, through: overridden180.state, checkTrack: false, context: "H264 180 override")
        let flatEscape = try escapePanoramaToFlatMonoWindow(
            overridden180, sourceContentKind: expectation.sourceContentKind, evidenceSlug: "matrix-h264-06-flat-window-escape"
        )
        audio = try requireAudioContinues(from: audio, through: flatEscape.state, checkTrack: true, context: "H264 Flat Mono escape")
        let restored = try restoreAutomaticFormat(from: flatEscape, expectation: expectation, evidenceSlug: "matrix-h264-07-automatic-restored")
        _ = try requireAudioContinues(from: audio, through: restored.state, checkTrack: true, context: "H264 Automatic restore")
        _ = try reopenAndVerifyAutomaticSource(after: restored, expectation: expectation, evidenceSlug: "matrix-h264-08-reopened-source")
    }

    @MainActor
    func testHDR10AutomaticSourcePlaybackOnVisionPro() throws {
        _ = try openAutomaticSourcePlayback(.init(
            filename: "HDR10.MP4", pickerPath: ["Samples", "DynamicRange", "HDR10"],
            pickerLabels: ["HDR10", "HDR10.MP4"], evidenceSlug: "matrix-hdr10",
            compressedFormat: .init(
                providerCodecName: "hevc", providerCodecTag: "hvc1", sampleMediaSubtype: "hvc1",
                providerTransferToken: "2084", sampleTransferToken: "2084", requiredProviderConfigurationAtoms: ["hvcC"]
            )
        ))
    }

    @MainActor
    func testOfficialMVHEVCAutomaticMonoOverrideAndRestoreOnVisionPro() throws {
        let expectation = AutomaticSourceExpectation(
            filename: "spatial_lighthouse_flowers_waves_short.mov",
            pickerPath: ["Samples", "Spatial", "MVHEVC-Apple-Official"],
            pickerLabels: ["spatial_lighthouse_flowers_waves_short", "spatial_lighthouse_flowers_waves_short.mov"],
            evidenceSlug: "matrix-mvhevc", sourceContentKind: "spatialVideo", stereoLayout: "multiview",
            contentType: "stereo", actualViewingMode: "stereo", actualSpatialVideoMode: "spatial", isMVHEVC: true
        )
        let source = try openAutomaticSourcePlayback(expectation)
        let overridden = try applyWindowFlatMonoOverride(source, sourceContentKind: expectation.sourceContentKind, evidenceSlug: "matrix-mvhevc-03-mono-override")
        _ = try restoreAutomaticFormat(from: overridden, expectation: expectation, evidenceSlug: "matrix-mvhevc-04-automatic-restored")
    }

    @MainActor
    func testAPMP180AutomaticSourcePlaybackOnVisionPro() throws {
        try exercisePanoramicAutomaticRestore(
            expectation: .init(
                filename: "APMP-180-example.mp4", pickerPath: ["Samples", "Spatial", "Stereo180"],
                pickerLabels: ["APMP-180-example", "APMP-180-example.mp4"], evidenceSlug: "matrix-apmp-180",
                sourceContentKind: "halfEquirectangular", projection: "equirectangular180", stereoLayout: "multiview",
                presentation: "panorama", contentType: "halfEquirectangular", formatSignalingProjectionKind: "HalfEquirectangular",
                actualViewingMode: "stereo", actualImmersiveMode: "progressive", isMVHEVC: true
            ),
            explicitPanoramaOverride: nil
        )
    }

    @MainActor
    func testAPMP360AutomaticSourcePlaybackOnVisionPro() throws {
        try exercisePanoramicAutomaticRestore(
            expectation: .init(
                filename: "APMP-360-example.mp4", pickerPath: ["Samples", "Spatial", "Panorama"],
                pickerLabels: ["APMP-360-example", "APMP-360-example.mp4"], evidenceSlug: "matrix-apmp-360",
                sourceContentKind: "equirectangular", projection: "equirectangular360",
                presentation: "panorama", contentType: "equirectangular", formatSignalingProjectionKind: "Equirectangular",
                actualImmersiveMode: "progressive"
            ),
            explicitPanoramaOverride: nil
        )
    }

    @MainActor
    func testAPMPWideFOVAutomaticSourcePlaybackOnVisionPro() throws {
        try exercisePanoramicAutomaticRestore(
            expectation: .init(
                filename: "APMP-wide-FOV-example.mp4", pickerPath: ["Samples", "Spatial", "Panorama"],
                pickerLabels: ["APMP-wide-FOV-example", "APMP-wide-FOV-example.mp4"], evidenceSlug: "matrix-apmp-wide-fov",
                sourceContentKind: "parametricImmersive", presentation: "panorama",
                contentType: "parametricImmersive", formatSignalingProjectionKind: "ParametricImmersive",
                actualImmersiveMode: "progressive"
            ),
            explicitPanoramaOverride: .equirectangular360
        )
    }

    @MainActor
    func testDolbyVisionProfile5AutomaticSourcePlaybackOnVisionPro() throws {
        _ = try openAutomaticSourcePlayback(.init(
            filename: "Patterns_Of_Nature_DoVi_24_P5_HD_HEVC-2mbps_DD+JOC-768kbps_iOS.mp4",
            pickerPath: ["Samples", "DynamicRange", "DolbyVision", "HD"],
            pickerLabels: ["Patterns_Of_Nature_DoVi_24_P5_HD_HEVC-2mbps"],
            evidenceSlug: "matrix-dolby-vision-p5",
            compressedFormat: .init(
                providerCodecName: "hevc", providerCodecTag: "dvh1", sampleMediaSubtype: "dvh1",
                requiredProviderConfigurationAtoms: ["hvcC", "dvcC"], sampleHasDvcC: true
            )
        ))
    }

    @MainActor
    func testDolbyVisionProfile10AutomaticSourcePlaybackOnVisionPro() throws {
        _ = try openAutomaticSourcePlayback(.init(
            filename: "media-video-dav1-dav1-1.mp4",
            pickerPath: ["Samples", "DynamicRange", "DolbyVision", "Profile10", "OfficialDolby", "P10.0"],
            pickerLabels: ["media-video-dav1-dav1-1"],
            evidenceSlug: "matrix-dolby-vision-p10",
            compressedFormat: .init(
                providerCodecName: "av1", providerCodecTag: "dav1", sampleMediaSubtype: "av01",
                requiredProviderConfigurationAtoms: ["dvvC"], sampleHasDvvC: true
            )
        ))
    }

    @MainActor
    func testAppleImmersiveVideoDecodesOnItsImmersiveSurfaceOnVisionPro() throws {
        _ = try openAutomaticSourcePlayback(.init(
            filename: "Immersive-Video-example.f99766.mp4",
            pickerPath: ["Samples", "Spatial", "Apple-Immersive"],
            pickerLabels: ["Immersive-Video-example.f99766", "Immersive-Video-example.f99766.mp4"],
            evidenceSlug: "matrix-apple-immersive", sourceContentKind: "appleImmersiveVideo",
            stereoLayout: "multiview", presentation: "panorama", contentType: "immersive",
            formatSignalingProjectionKind: "AppleImmersiveVideo", actualViewingMode: "stereo",
            actualImmersiveMode: "progressive", isMVHEVC: true,
            compressedFormat: .init(
                providerCodecName: "hevc", providerCodecTag: "hvc1", sampleMediaSubtype: "hvc1",
                requiredProviderConfigurationAtoms: ["hvcC", "lhvC"],
                sampleHasLhvC: true, rendererHasLhvC: true, rendererInputIsMultiview: true
            ),
            requiresChangingDisplayedFrames: true
        ))
    }

    private struct CompressedFormatExpectation {
        var providerCodecName: String
        var providerCodecTag: String
        var sampleMediaSubtype: String
        var providerTransferToken: String?
        var sampleTransferToken: String?
        var requiredProviderConfigurationAtoms: Set<String> = []
        var sampleHasLhvC: Bool?
        var rendererHasLhvC: Bool?
        var rendererInputIsMultiview: Bool?
        var sampleHasDvcC: Bool?
        var sampleHasDvvC: Bool?
    }

    private struct AutomaticSourceExpectation {
        var filename: String
        var pickerPath: [String]
        var pickerLabels: [String]
        var evidenceSlug: String
        var sourceContentKind = "rectilinear"
        var projection = "flat"
        var stereoLayout = "mono"
        var presentation = "window"
        var contentType = "mono"
        var formatSignalingProjectionKind: String?
        var actualViewingMode: String? = "mono"
        var actualImmersiveMode: String?
        var actualSpatialVideoMode: String? = "screen"
        var isMVHEVC = false
        var compressedFormat: CompressedFormatExpectation?
        var requiresChangingDisplayedFrames = false
    }

    private struct AutomaticSourcePlayback {
        let app: XCUIApplication
        let stateElement: XCUIElement
        let state: RegressionStateSnapshot
    }

    private struct PanoramaOverrideExpectation {
        let projectionLabel: String
        let sampleProjectionKind: String
        let contentType: String
        static let halfEquirectangular = Self(projectionLabel: "180°", sampleProjectionKind: "HalfEquirectangular", contentType: "halfEquirectangular")
        static let equirectangular360 = Self(projectionLabel: "360°", sampleProjectionKind: "Equirectangular", contentType: "equirectangular")
    }

    private struct AudioSentinel {
        let track: String
        let streamEpoch: UInt64
        let audioRendererEpoch: UInt64
        let samples: UInt64
        let rendererSamples: UInt64
    }

    private struct MatrixRequirementFailure: Error {}

    @MainActor
    private func openAutomaticSourcePlayback(_ expectation: AutomaticSourceExpectation) throws -> AutomaticSourcePlayback {
        let app = launchVisionProRegressionApp()
        let identifier = "MediaLibrary-grid-video-\(expectation.filename)"
        let card = button(identifier, in: app)
        try requireMatrix(
            importExactRealMediaReference(
                card: card, identifier: identifier, pickerPath: expectation.pickerPath,
                pickerLabels: expectation.pickerLabels, filename: expectation.filename, in: app
            ),
            "\(expectation.filename) could not be imported from its exact path."
        )
        attachText("Desktop/TestMedia/\(expectation.pickerPath.joined(separator: "/"))/\(expectation.filename)", name: "\(expectation.evidenceSlug)-source-path")

        card.tap()
        resolveResumeDecisionIfNeeded(in: app)
        let firstPresentation = expectation.presentation == "panorama" ? "portal" : expectation.presentation
        let firstStateElement = stateElement(for: firstPresentation, in: app)
        var observedFailures: [String] = []
        _ = try requireMatrix(
            waitForRealMediaSurface(presentation: firstPresentation, timeout: 75, app: app, evidenceName: "\(expectation.evidenceSlug)-01-source-surface", failures: &observedFailures),
            "\(expectation.filename) did not expose its playback surface."
        )
        let stateElement: XCUIElement
        if expectation.presentation == "panorama" {
            let portal = try requireMatrix(
                waitForState(firstStateElement, timeout: 45) { automaticSourceState($0, matches: expectation, presentation: "portal") },
                "\(expectation.filename) did not settle its Automatic source in Portal."
            )
            attachState(portal, name: "\(expectation.evidenceSlug)-01-automatic-portal-state")
            try tapEnterPanorama(in: app, failureMessage: "\(expectation.filename) did not expose explicit Panorama entry.")
            stateElement = spatialStateElement(in: app)
            _ = try requireMatrix(
                waitForRealMediaSurface(presentation: "panorama", timeout: 75, app: app, evidenceName: "\(expectation.evidenceSlug)-01-panorama-surface", failures: &observedFailures),
                "\(expectation.filename) did not enter Panorama."
            )
        } else {
            stateElement = firstStateElement
        }
        let automatic = try requireMatrix(
            waitForState(stateElement, timeout: 45) { automaticSourceState($0, matches: expectation) },
            "\(expectation.filename) did not retain its Automatic source interpretation."
        )
        if automaticSourceState(automatic, matches: expectation) == false {
            attachCurrentState(of: stateElement, name: "\(expectation.evidenceSlug)-automatic-source-mismatch")
            attachScreenshot(from: app, name: "\(expectation.evidenceSlug)-automatic-source-mismatch")
            try requireMatrix(false, "\(expectation.filename) Automatic source facts did not match.")
        }
        assertPlaybackIdentityIsReady(automatic, context: "\(expectation.filename) Automatic source")
        attachState(automatic, name: "\(expectation.evidenceSlug)-01-automatic-source-state")
        attachScreenshot(from: app, name: "\(expectation.evidenceSlug)-01-automatic-source")
        let continuous = try requireMatrix(
            ensureRealMediaPlaybackAdvances(
                in: stateElement, presentation: expectation.presentation, app: app,
                evidenceName: "\(expectation.evidenceSlug)-01-automatic-source",
                requiresChangingDisplayedFrames: expectation.requiresChangingDisplayedFrames,
                failures: &observedFailures
            ),
            "\(expectation.filename) did not continue after Automatic source detection."
        )
        try requireMatrix(observedFailures.isEmpty, observedFailures.joined(separator: "\n"))
        attachHumanReviewBoundary(
            "Review the two retained observations and the full recording for continuously moving, correctly projected \(expectation.filename) video; "
                + "state counters and identity are necessary but do not replace wearer-visible review.",
            name: "\(expectation.evidenceSlug)-wearer-visible-review"
        )
        return AutomaticSourcePlayback(app: app, stateElement: stateElement, state: continuous)
    }

    @MainActor
    private func stateElement(for presentation: String, in app: XCUIApplication) -> XCUIElement {
        presentation == "window" || presentation == "portal" ? windowStateElement(in: app) : spatialStateElement(in: app)
    }

    @MainActor
    private func tapEnterPanorama(in app: XCUIApplication, failureMessage: String) throws {
        let enterPanorama = button("PlayerUI-TopAction-resumePanorama", in: app)
        try requireMatrix(requireHittable(enterPanorama, named: "Enter Panorama"), failureMessage)
        enterPanorama.tap()
    }

    private func requireMatrix<T>(_ value: T?, _ message: String, file: StaticString = #filePath, line: UInt = #line) throws -> T {
        guard let value else {
            XCTFail(message, file: file, line: line)
            throw MatrixRequirementFailure()
        }
        return value
    }

    private func requireMatrix(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #filePath, line: UInt = #line) throws {
        guard condition() else {
            XCTFail(message, file: file, line: line)
            throw MatrixRequirementFailure()
        }
    }

    private enum TransportSeekDirection {
        case rewind, forward
        var offsetSeconds: Double { self == .rewind ? -15 : 15 }
        var buttonIdentifier: String { self == .rewind ? "PlayerPanel-button-rewind" : "PlayerPanel-button-forward" }
        var accessibilityLabel: String { self == .rewind ? "Rewind 15 seconds" : "Forward 15 seconds" }
    }

    private func requireSeekPosition(_ state: RegressionStateSnapshot, expectedPosition: (Double) -> Double, context: String) throws {
        let position = try requireMatrix(state.double("position"), "\(context) did not expose position.")
        let duration = try requireMatrix(state.double("duration"), "\(context) did not expose duration.")
        try requireMatrix(position.isFinite && duration.isFinite && duration > 0, "\(context) exposed an unusable position or duration.")
        let actualRate = try requireMatrix(state.double("actualRate"), "\(context) did not expose actualRate.")
        try requireMatrix(actualRate.isFinite, "\(context) exposed an unusable actualRate.")
        let target = expectedPosition(duration)
        try requireMatrix(target.isFinite, "\(context) produced an unusable seek target.")
        let allowedDelta = duration * 0.02 + abs(actualRate) * 0.1
        try requireMatrix(abs(position - target) <= allowedDelta, "\(context) settled at \(position)s; expected \(target)s within the derived \(allowedDelta)s bound.")
    }

    @MainActor
    private func performTransportSeek(_ playback: AutomaticSourcePlayback, direction: TransportSeekDirection, evidenceSlug: String) throws -> AutomaticSourcePlayback {
        try requireMatrix(playback.state.string("presentation") == "window", "\(evidenceSlug) did not start in Window presentation.")
        try requireMatrix(
            showWindowPlaybackControls(windowState: playback.stateElement, app: playback.app, evidenceName: "\(evidenceSlug)-controls"),
            "\(evidenceSlug) could not expose Window transport controls."
        )
        let seekButton = button(direction.buttonIdentifier, in: playback.app)
        try requireMatrix(requireHittable(seekButton, named: direction.accessibilityLabel), "\(evidenceSlug) did not expose its transport control.")
        try requireMatrix(seekButton.label == direction.accessibilityLabel, "\(evidenceSlug) unexpectedly exposed frame-step mode.")

        let baselineRawValue = try requireMatrix(playback.stateElement.value as? String, "\(evidenceSlug) did not expose current playback state before tap.")
        let baseline = RegressionStateSnapshot(rawValue: baselineRawValue)
        try requireMatrix(baseline.lifecycle?.lowercased() == "playing", "\(evidenceSlug) was not Playing immediately before tap.")
        let baselinePosition = try requireMatrix(baseline.double("position"), "\(evidenceSlug) did not expose its latest baseline position.")
        let baselineDuration = try requireMatrix(baseline.double("duration"), "\(evidenceSlug) did not expose its latest duration.")
        try requireMatrix(baselinePosition.isFinite && baselineDuration.isFinite && baselineDuration > 0, "\(evidenceSlug) exposed an unusable position or duration before tap.")
        let baselineEpoch = try requireMatrix(baseline.uint64("streamEpoch"), "\(evidenceSlug) did not expose its latest streamEpoch.")
        let baselineSession = try requireMatrix(baseline.string("session"), "\(evidenceSlug) did not expose its media session.")
        seekButton.tap()

        let firstAdvancedEpoch = try requireMatrix(
            waitForState(playback.stateElement, timeout: 15) { ($0.uint64("streamEpoch") ?? 0) > baselineEpoch },
            "\(evidenceSlug) did not complete its transport seek."
        )
        attachState(firstAdvancedEpoch, name: "\(evidenceSlug)-state")
        attachScreenshot(from: playback.app, name: evidenceSlug)
        try requireMatrix(firstAdvancedEpoch.lifecycle?.lowercased() == "playing", "\(evidenceSlug) was not Playing at its first advanced epoch.")
        try requireMatrix(firstAdvancedEpoch.string("session") == baselineSession, "\(evidenceSlug) replaced its media session during transport seek.")
        try requireSeekPosition(firstAdvancedEpoch, expectedPosition: { _ in min(max(baselinePosition + direction.offsetSeconds, 0), baselineDuration) }, context: evidenceSlug)
        let continuous = try requireContinuousMatrixPlayback(
            app: playback.app, stateElement: playback.stateElement, presentation: "window",
            evidenceSlug: "\(evidenceSlug)-continuous", requiresCurrentPixelEpoch: false
        )
        assertStablePlaybackIdentity(from: playback.state, to: continuous, expectsSameFormatRevision: true, requiresCurrentPixelEpoch: false, context: evidenceSlug)
        return AutomaticSourcePlayback(app: playback.app, stateElement: playback.stateElement, state: continuous)
    }

    @MainActor
    private func applyVideoFormatInWindow(
        in app: XCUIApplication,
        projectionLabel: String,
        stereoLayoutLabel: String,
        context: String,
        screenshotName: String? = nil
    ) -> Bool {
        guard tapElement(button("PlayerUI-TopAction-videoFormat", in: app), named: "\(context) Video Format"),
              tapElement(anyElement("PlayerUI-VideoFormat-Projection-\(projectionLabel)", in: app), named: "\(projectionLabel) projection"),
              tapElement(anyElement("PlayerUI-VideoFormat-Stereo Layout-\(stereoLayoutLabel)", in: app), named: "\(stereoLayoutLabel) layout") else {
            return false
        }
        let apply = button("PlayerUI-VideoFormat-apply", in: app)
        guard requireHittable(apply, named: "Apply \(context) format") else { return false }
        if let screenshotName { attachScreenshot(from: app, name: screenshotName) }
        apply.tap()
        return true
    }

    @MainActor
    private func submitWindowFormat(from playback: AutomaticSourcePlayback, projectionLabel: String, stereoLayoutLabel: String, evidenceSlug: String) throws {
        try requireMatrix(playback.state.string("presentation") == "window", "\(evidenceSlug) did not start in Window presentation.")
        try requireMatrix(
            showWindowPlaybackControls(windowState: playback.stateElement, app: playback.app, evidenceName: "\(evidenceSlug)-controls"),
            "\(evidenceSlug) could not expose Window controls."
        )
        try requireMatrix(
            applyVideoFormatInWindow(in: playback.app, projectionLabel: projectionLabel, stereoLayoutLabel: stereoLayoutLabel, context: evidenceSlug, screenshotName: "\(evidenceSlug)-draft"),
            "\(evidenceSlug) could not submit format \(projectionLabel) / \(stereoLayoutLabel)."
        )
    }

    @MainActor
    private func requireContinuousMatrixPlayback(
        app: XCUIApplication, stateElement: XCUIElement, presentation: String,
        evidenceSlug: String, requiresCurrentPixelEpoch: Bool = true
    ) throws -> RegressionStateSnapshot {
        var observedFailures: [String] = []
        let continuous = try requireMatrix(
            ensureRealMediaPlaybackAdvances(
                in: stateElement, presentation: presentation, app: app,
                evidenceName: evidenceSlug, requiresCurrentPixelEpoch: requiresCurrentPixelEpoch,
                failures: &observedFailures
            ),
            "\(evidenceSlug) did not produce continuous playback."
        )
        try requireMatrix(observedFailures.isEmpty, observedFailures.joined(separator: "\n"))
        return continuous
    }

    @MainActor
    private func applyWindowFlatMonoOverride(_ playback: AutomaticSourcePlayback, sourceContentKind: String, evidenceSlug: String) throws -> AutomaticSourcePlayback {
        let priorFormatRevision = try requireMatrix(playback.state.uint64("lastRendererInputFormatRevision"), "\(evidenceSlug) did not expose its input format revision.")
        try submitWindowFormat(from: playback, projectionLabel: "Flat", stereoLayoutLabel: "Mono", evidenceSlug: evidenceSlug)
        let overridden = try requireMatrix(
            waitForState(playback.stateElement, timeout: 30) {
                self.matchesFlatMonoOverride($0, session: playback.state.string("session"), sourceContentKind: sourceContentKind, priorFormatRevision: priorFormatRevision)
            },
            "\(evidenceSlug) did not apply Flat and Mono."
        )
        attachState(overridden, name: "\(evidenceSlug)-state")
        attachScreenshot(from: playback.app, name: evidenceSlug)
        let continuous = try requireContinuousMatrixPlayback(app: playback.app, stateElement: playback.stateElement, presentation: "window", evidenceSlug: "\(evidenceSlug)-continuous")
        assertStablePlaybackIdentity(from: playback.state, to: continuous, expectsSameFormatRevision: false, context: evidenceSlug)
        return AutomaticSourcePlayback(app: playback.app, stateElement: playback.stateElement, state: continuous)
    }

    private func matchesFlatMonoOverride(_ state: RegressionStateSnapshot, session: String?, sourceContentKind: String, priorFormatRevision: UInt64) -> Bool {
        state.string("presentation") == "window" && state.string("transition") == "none" && state.string("attached") == "window"
            && state.string("session") == session && state.string("formatProvenance") == "userOverride"
            && state.string("sourceContentKind") == sourceContentKind && state.string("projection") == "flat"
            && state.string("stereoLayout") == "mono" && state.string("windowComponentContentType")?.lowercased() == "mono"
            && state.string("actualViewingMode")?.lowercased() == "mono" && state.string("actualSpatialVideoMode")?.lowercased() == "screen"
            && (state.uint64("lastRendererInputFormatRevision") ?? 0) > priorFormatRevision
    }

    @MainActor
    private func applyWindowPanoramaOverride(
        _ playback: AutomaticSourcePlayback, override: PanoramaOverrideExpectation,
        sourceContentKind: String, evidenceSlug: String
    ) throws -> AutomaticSourcePlayback {
        let priorFormatRevision = try requireMatrix(playback.state.uint64("lastRendererInputFormatRevision"), "\(evidenceSlug) did not expose its input format revision.")
        try submitWindowFormat(from: playback, projectionLabel: override.projectionLabel, stereoLayoutLabel: "Mono", evidenceSlug: evidenceSlug)
        let windowState = windowStateElement(in: playback.app)
        let portal = try requireMatrix(
            waitForState(windowState, timeout: 75) {
                $0.string("presentation") == "portal" && $0.string("transition") == "none" && $0.string("pendingSpatialEffect") == "none"
                    && $0.string("attached") == "portal" && $0.string("session") == playback.state.string("session")
                    && $0.string("formatProvenance") == "userOverride" && $0.string("sourceContentKind") == sourceContentKind
                    && $0.string("sampleProjectionKind")?.lowercased() == override.sampleProjectionKind.lowercased()
                    && $0.string("windowComponentContentType")?.lowercased() == override.contentType.lowercased()
                    && $0.string("actualImmersiveMode")?.lowercased() == "portal" && $0.string("actualSpatialVideoMode")?.lowercased() == "screen"
                    && $0.bool("videoVisible") == true && ($0.uint64("lastRendererInputFormatRevision") ?? 0) > priorFormatRevision
            },
            "\(evidenceSlug) did not settle in Portal after format application."
        )
        attachState(portal, name: "\(evidenceSlug)-portal-state")
        let spatialState = spatialStateElement(in: playback.app)
        try requireMatrix(spatialState.exists == false, "\(evidenceSlug) opened Panorama before explicit entry.")
        try tapEnterPanorama(in: playback.app, failureMessage: "\(evidenceSlug) did not expose explicit Panorama entry.")
        let overridden = try requireMatrix(
            waitForState(spatialState, timeout: 75) {
                $0.string("presentation") == "panorama" && $0.string("transition") == "none" && $0.string("attached") == "panorama"
                    && $0.string("session") == playback.state.string("session") && $0.string("formatProvenance") == "userOverride"
                    && $0.string("sourceContentKind") == sourceContentKind
                    && $0.string("sampleProjectionKind")?.lowercased() == override.sampleProjectionKind.lowercased()
                    && $0.string("surfaceContentType")?.lowercased() == override.contentType.lowercased()
                    && $0.string("surfaceActualViewingMode")?.lowercased() == "mono"
                    && $0.string("surfaceActualImmersiveMode")?.lowercased() == "progressive"
                    && $0.string("surfaceActualSpatialVideoMode")?.lowercased() == "screen"
                    && $0.bool("surfaceSettled") == true && ($0.uint64("lastRendererInputFormatRevision") ?? 0) > priorFormatRevision
            },
            "\(evidenceSlug) did not reach its panoramic override."
        )
        attachState(overridden, name: "\(evidenceSlug)-state")
        attachScreenshot(from: playback.app, name: evidenceSlug)
        let continuous = try requireContinuousMatrixPlayback(app: playback.app, stateElement: spatialState, presentation: "panorama", evidenceSlug: "\(evidenceSlug)-continuous")
        assertStablePlaybackIdentity(from: playback.state, to: continuous, expectsSameFormatRevision: false, context: evidenceSlug)
        return AutomaticSourcePlayback(app: playback.app, stateElement: spatialState, state: continuous)
    }

    @MainActor
    private func escapePanoramaToFlatMonoWindow(_ playback: AutomaticSourcePlayback, sourceContentKind: String, evidenceSlug: String) throws -> AutomaticSourcePlayback {
        try requireMatrix(playback.state.string("presentation") == "panorama", "\(evidenceSlug) did not start in Panorama.")
        let priorFormatRevision = try requireMatrix(playback.state.uint64("lastRendererInputFormatRevision"), "\(evidenceSlug) did not expose its input format revision.")
        let panoramaContentType = try requireMatrix(playback.state.string("surfaceContentType"), "\(evidenceSlug) did not expose its Panorama content type.")
        try requireMatrix(tapElement(button("PlayerPanel-button-exit-spatial", in: playback.app), named: "Return Panorama to Portal"), "\(evidenceSlug) could not return Panorama to Portal.")

        let windowState = windowStateElement(in: playback.app)
        let portal = try requireMatrix(
            waitForState(windowState, timeout: 45) {
                $0.string("presentation") == "portal" && $0.string("transition") == "none" && $0.string("attached") == "portal"
                    && $0.string("session") == playback.state.string("session") && $0.bool("videoVisible") == true && $0.bool("displayedPixel") == true
                    && $0.string("actualImmersiveMode")?.lowercased() == "portal"
                    && $0.string("windowComponentContentType")?.lowercased() == panoramaContentType.lowercased()
                    && $0.uint64("lastRendererInputFormatRevision") == playback.state.uint64("lastRendererInputFormatRevision")
            },
            "\(evidenceSlug) did not reach Portal."
        )
        let continuousPortal = try requireContinuousMatrixPlayback(app: playback.app, stateElement: windowState, presentation: "portal", evidenceSlug: "\(evidenceSlug)-portal-continuous")
        assertStablePlaybackIdentity(from: playback.state, to: continuousPortal, expectsSameFormatRevision: true, context: "\(evidenceSlug) Portal handoff")
        attachState(portal, name: "\(evidenceSlug)-portal-state")
        attachState(continuousPortal, name: "\(evidenceSlug)-portal-continuous-state")
        attachScreenshot(from: playback.app, name: "\(evidenceSlug)-portal")

        try requireMatrix(tapElement(button("PlayerPanel-button-settings", in: playback.app), named: "Portal Advanced Settings"), "\(evidenceSlug) could not open Portal Advanced Settings.")
        try requireMatrix(tapElement(button("PlayerPanel-Advanced-ReturnToMonoWindow", in: playback.app), named: "Return to Mono Window"), "\(evidenceSlug) could not apply the Flat Mono escape.")

        let flat = try requireMatrix(
            waitForState(windowState, timeout: 45) {
                self.matchesFlatMonoOverride($0, session: playback.state.string("session"), sourceContentKind: sourceContentKind, priorFormatRevision: priorFormatRevision)
            },
            "\(evidenceSlug) did not apply Flat Mono in Window."
        )
        attachState(flat, name: "\(evidenceSlug)-window-state")
        attachScreenshot(from: playback.app, name: "\(evidenceSlug)-window")
        let continuous = try requireContinuousMatrixPlayback(app: playback.app, stateElement: windowState, presentation: "window", evidenceSlug: "\(evidenceSlug)-continuous")
        assertStablePlaybackIdentity(from: playback.state, to: continuous, expectsSameFormatRevision: false, context: evidenceSlug)
        return AutomaticSourcePlayback(app: playback.app, stateElement: windowState, state: continuous)
    }

    @MainActor
    private func restoreAutomaticFormat(from playback: AutomaticSourcePlayback, expectation: AutomaticSourceExpectation, evidenceSlug: String) throws -> AutomaticSourcePlayback {
        try requireMatrix(playback.state.string("presentation") == "window", "\(evidenceSlug) did not start in Window.")
        let priorFormatRevision = try requireMatrix(playback.state.uint64("lastRendererInputFormatRevision"), "\(evidenceSlug) did not expose its input format revision.")
        try requireMatrix(
            showWindowPlaybackControls(windowState: playback.stateElement, app: playback.app, evidenceName: "\(evidenceSlug)-controls"),
            "\(evidenceSlug) could not expose Window controls."
        )
        try requireMatrix(tapElement(button("PlayerUI-TopAction-videoFormat", in: playback.app), named: "\(evidenceSlug) Video Format"), "\(evidenceSlug) Video Format action was unavailable.")
        try requireMatrix(tapElement(button("PlayerUI-VideoFormat-automatic", in: playback.app), named: "Restore Automatic Format"), "\(evidenceSlug) did not expose an actionable Automatic button.")

        let (stateElement, restored) = try awaitAutomaticSourcePresentation(
            in: playback.app, expectation: expectation, timeout: 75, evidenceSlug: evidenceSlug,
            predicate: {
                $0.string("session") == playback.state.string("session")
                    && ($0.uint64("lastRendererInputFormatRevision") ?? 0) > priorFormatRevision
            },
            firstFailureMessage: "\(evidenceSlug) did not restore the immutable source interpretation.",
            panoramaFailureMessage: "\(evidenceSlug) did not enter Panorama after source restoration."
        )
        try requireMatrix(anyElement("PlayerUI-VideoFormat", in: playback.app).waitForNonExistence(timeout: 5), "\(evidenceSlug) left the Video Format panel open.")
        attachState(restored, name: "\(evidenceSlug)-state")
        attachScreenshot(from: playback.app, name: evidenceSlug)
        let continuous = try requireContinuousMatrixPlayback(app: playback.app, stateElement: stateElement, presentation: expectation.presentation, evidenceSlug: "\(evidenceSlug)-continuous")
        assertStablePlaybackIdentity(from: playback.state, to: continuous, expectsSameFormatRevision: false, context: evidenceSlug)
        return AutomaticSourcePlayback(app: playback.app, stateElement: stateElement, state: continuous)
    }

    @MainActor
    private func awaitAutomaticSourcePresentation(
        in app: XCUIApplication,
        expectation: AutomaticSourceExpectation,
        timeout: TimeInterval,
        evidenceSlug: String,
        predicate: (RegressionStateSnapshot) -> Bool,
        firstFailureMessage: String,
        panoramaFailureMessage: String
    ) throws -> (XCUIElement, RegressionStateSnapshot) {
        let firstPresentation = expectation.presentation == "panorama" ? "portal" : expectation.presentation
        let firstStateElement = stateElement(for: firstPresentation, in: app)
        let firstState = try requireMatrix(
            waitForState(firstStateElement, timeout: timeout) {
                automaticSourceState($0, matches: expectation, presentation: firstPresentation) && predicate($0)
            },
            firstFailureMessage
        )
        guard expectation.presentation == "panorama" else { return (firstStateElement, firstState) }
        attachState(firstState, name: "\(evidenceSlug)-portal-state")
        try tapEnterPanorama(in: app, failureMessage: "\(evidenceSlug) did not expose explicit Panorama entry.")
        let spatialState = spatialStateElement(in: app)
        let panoramaState = try requireMatrix(
            waitForState(spatialState, timeout: timeout) { automaticSourceState($0, matches: expectation) && predicate($0) },
            panoramaFailureMessage
        )
        return (spatialState, panoramaState)
    }

    @MainActor
    private func exercisePanoramicAutomaticRestore(expectation: AutomaticSourceExpectation, explicitPanoramaOverride: PanoramaOverrideExpectation?) throws {
        let source = try openAutomaticSourcePlayback(expectation)
        var flatEscape = try escapePanoramaToFlatMonoWindow(source, sourceContentKind: expectation.sourceContentKind, evidenceSlug: "\(expectation.evidenceSlug)-03-wrong-flat-override")
        if let explicitPanoramaOverride {
            let panoramicOverride = try applyWindowPanoramaOverride(
                flatEscape, override: explicitPanoramaOverride,
                sourceContentKind: expectation.sourceContentKind, evidenceSlug: "\(expectation.evidenceSlug)-04-explicit-360-override"
            )
            flatEscape = try escapePanoramaToFlatMonoWindow(panoramicOverride, sourceContentKind: expectation.sourceContentKind, evidenceSlug: "\(expectation.evidenceSlug)-05-flat-window-escape")
        }
        let restored = try restoreAutomaticFormat(from: flatEscape, expectation: expectation, evidenceSlug: "\(expectation.evidenceSlug)-06-automatic-restored")
        assertStablePlaybackIdentity(from: source.state, to: restored.state, expectsSameFormatRevision: false, context: "\(expectation.filename) complete format closure")
    }

    @MainActor
    private func captureAudioSentinel(_ state: RegressionStateSnapshot, context: String, requireTrack: Bool = true) throws -> AudioSentinel {
        try requireMatrix(state.bool("hasAudio") == true, "\(context) had no audio.")
        let track: String
        if requireTrack {
            track = try requireMatrix(state.string("audioTrack"), "\(context) did not expose the selected audio track.")
            try requireMatrix(track != "none", "\(context) had no selected audio track.")
        } else {
            track = state.string("audioTrack") ?? ""
        }
        let streamEpoch = try requireMatrix(state.uint64("streamEpoch"), "\(context) did not expose streamEpoch.")
        let audioRendererEpoch = try requireMatrix(state.uint64("audioRendererEpoch"), "\(context) did not expose audioRendererEpoch.")
        if requireTrack { try requireMatrix(audioRendererEpoch == streamEpoch, "\(context) audio and video epochs diverged.") }
        try requireMatrix(state.string("audioRendererStatus") == "rendering", "\(context) audio renderer was not rendering.")
        try requireMatrix(state.string("audioRendererError") == "none", "\(context) audio renderer reported an error.")
        return AudioSentinel(
            track: track, streamEpoch: streamEpoch, audioRendererEpoch: audioRendererEpoch,
            samples: try requireMatrix(state.uint64("audioSamples"), "\(context) did not expose audio samples."),
            rendererSamples: try requireMatrix(state.uint64("audioRendererSamples"), "\(context) did not expose renderer audio samples.")
        )
    }

    @MainActor
    private func requireAudioContinues(from baseline: AudioSentinel, through state: RegressionStateSnapshot, checkTrack: Bool, context: String) throws -> AudioSentinel {
        let current = try captureAudioSentinel(state, context: context, requireTrack: checkTrack)
        if checkTrack { try requireMatrix(current.track == baseline.track, "\(context) rebuilt or changed the selected audio track.") }
        try requireMatrix(
            current.streamEpoch == baseline.streamEpoch && current.audioRendererEpoch == baseline.audioRendererEpoch,
            "\(context) rebuilt the audio/video stream epoch during a format-only change."
        )
        try requireMatrix(current.samples > baseline.samples, "\(context) stopped producing audio samples.")
        try requireMatrix(current.rendererSamples > baseline.rendererSamples, "\(context) stopped submitting audio renderer samples.")
        return AudioSentinel(
            track: checkTrack ? current.track : baseline.track, streamEpoch: current.streamEpoch,
            audioRendererEpoch: current.audioRendererEpoch, samples: current.samples, rendererSamples: current.rendererSamples
        )
    }

    @MainActor
    private func reopenAndVerifyAutomaticSource(after playback: AutomaticSourcePlayback, expectation: AutomaticSourceExpectation, evidenceSlug: String) throws -> AutomaticSourcePlayback {
        let previousSession = try requireMatrix(playback.state.string("session"), "\(evidenceSlug) did not expose the previous session.")
        try requireMatrix(tapElement(button("PlayerUI-InfoBar-button-back", in: playback.app), named: "Back to Media Library"), "\(evidenceSlug) could not exit playback.")
        try requireMatrix(playback.stateElement.waitForNonExistence(timeout: 20), "\(evidenceSlug) did not close the previous playback surface.")
        let card = try requireMatrix(
            waitForHittableRegisteredMediaCard(identifier: "MediaLibrary-grid-video-\(expectation.filename)", in: playback.app, timeout: 30),
            "\(evidenceSlug) could not find the existing Media Reference."
        )
        card.tap()
        resolveResumeDecisionIfNeeded(in: playback.app)
        let (stateElement, reopened) = try awaitAutomaticSourcePresentation(
            in: playback.app, expectation: expectation, timeout: 45, evidenceSlug: evidenceSlug,
            predicate: { $0.string("session") != previousSession },
            firstFailureMessage: "\(evidenceSlug) retained an override or reused the previous session.",
            panoramaFailureMessage: "\(evidenceSlug) did not enter Panorama after reopening."
        )
        attachState(reopened, name: "\(evidenceSlug)-state")
        attachScreenshot(from: playback.app, name: evidenceSlug)
        let continuous = try requireContinuousMatrixPlayback(app: playback.app, stateElement: stateElement, presentation: "window", evidenceSlug: "\(evidenceSlug)-continuous")
        return AutomaticSourcePlayback(app: playback.app, stateElement: stateElement, state: continuous)
    }

    private func automaticSourceState(_ state: RegressionStateSnapshot, matches expectation: AutomaticSourceExpectation, presentation: String? = nil) -> Bool {
        let expectedPresentation = presentation ?? expectation.presentation
        guard state.string("presentation") == expectedPresentation,
              state.string("transition") == "none",
              state.string("formatProvenance") == "source",
              state.string("sourceContentKind") == expectation.sourceContentKind,
              state.string("projection")?.lowercased() == expectation.projection.lowercased(),
              state.string("stereoLayout")?.lowercased() == expectation.stereoLayout.lowercased(),
              state.bool("mvHEVC") == expectation.isMVHEVC else { return false }
        let usesMainWindow = expectedPresentation == "window" || expectedPresentation == "portal"
        if let expected = expectation.formatSignalingProjectionKind,
           state.string("providerProjectionKind")?.lowercased() != expected.lowercased()
            || state.string("sampleProjectionKind")?.lowercased() != expected.lowercased() { return false }
        if let compressed = expectation.compressedFormat, !compressedFormatFactsMatch(state, expectation: compressed) { return false }
        let contentKey = usesMainWindow ? "windowComponentContentType" : "surfaceContentType"
        guard state.string(contentKey)?.lowercased() == expectation.contentType.lowercased() else { return false }
        if let expected = expectation.actualViewingMode,
           state.string(usesMainWindow ? "actualViewingMode" : "surfaceActualViewingMode")?.lowercased() != expected.lowercased() { return false }
        if let expected = expectedPresentation == "portal" ? "portal" : expectation.actualImmersiveMode,
           state.string(usesMainWindow ? "actualImmersiveMode" : "surfaceActualImmersiveMode")?.lowercased() != expected.lowercased() { return false }
        if let expected = expectation.actualSpatialVideoMode,
           state.string(usesMainWindow ? "actualSpatialVideoMode" : "surfaceActualSpatialVideoMode")?.lowercased() != expected.lowercased() { return false }
        return usesMainWindow
            ? state.bool("videoVisible") == true && state.bool("displayedPixel") == true
            : state.bool("surfaceSettled") == true && state.bool("surfaceRenderingReady") == true && state.bool("displayedPixel") == true
    }

    private func compressedFormatFactsMatch(_ state: RegressionStateSnapshot, expectation: CompressedFormatExpectation) -> Bool {
        guard state.string("providerCodecName")?.lowercased() == expectation.providerCodecName.lowercased(),
              state.string("providerCodecTag")?.lowercased() == expectation.providerCodecTag.lowercased(),
              state.string("sampleMediaSubtype")?.lowercased() == expectation.sampleMediaSubtype.lowercased() else { return false }
        if let token = expectation.providerTransferToken, state.string("providerTransferFunction")?.lowercased().contains(token.lowercased()) != true { return false }
        if let token = expectation.sampleTransferToken, state.string("sampleTransferFunction")?.lowercased().contains(token.lowercased()) != true { return false }
        if !expectation.requiredProviderConfigurationAtoms.isEmpty {
            guard let config = state.string("providerCodecConfiguration") else { return false }
            let actual = Set(config.split(separator: ",").map { String($0).lowercased() })
            guard Set(expectation.requiredProviderConfigurationAtoms.map { $0.lowercased() }).isSubset(of: actual) else { return false }
        }
        let boolChecks: [(String, Bool?)] = [
            ("sampleHasDvcC", expectation.sampleHasDvcC), ("sampleHasLhvC", expectation.sampleHasLhvC),
            ("rendererHasLhvC", expectation.rendererHasLhvC), ("rendererInputIsMultiview", expectation.rendererInputIsMultiview),
            ("sampleHasDvvC", expectation.sampleHasDvvC)
        ]
        return boolChecks.allSatisfy { key, expected in expected == nil || state.bool(key) == expected }
    }

    private func assertPlaybackIdentityIsReady(
        _ state: RegressionStateSnapshot, context: String,
        requiresCurrentPixelEpoch: Bool = true, file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let session = state.string("session") else { XCTFail("\(context): session was not exposed.", file: file, line: line); return }
        XCTAssertNotEqual(session, "none", context, file: file, line: line)
        guard let playbackEntity = state.string("playbackEntity") else { XCTFail("\(context): playbackEntity was not exposed.", file: file, line: line); return }
        XCTAssertNotEqual(playbackEntity, "none", context, file: file, line: line)
        let componentRevision = state.uint64("videoComponentRevision")
        XCTAssertNotNil(componentRevision, context, file: file, line: line)
        XCTAssertEqual(state.uint64("boundVideoComponentRevision"), componentRevision, context, file: file, line: line)
        XCTAssertEqual(state.uint64("rendererPixelVideoComponentRevision"), componentRevision, context, file: file, line: line)
        guard let streamEpoch = state.uint64("streamEpoch") else { XCTFail("\(context): streamEpoch was not exposed.", file: file, line: line); return }
        if requiresCurrentPixelEpoch {
            guard let pixelEpoch = state.uint64("rendererPixelStreamEpoch") else {
                XCTFail("\(context): rendererPixelStreamEpoch was not exposed.", file: file, line: line)
                return
            }
            XCTAssertEqual(pixelEpoch, streamEpoch, context, file: file, line: line)
        }
        XCTAssertNotNil(state.uint64("lastRendererInputGraphRevision"), context, file: file, line: line)
        XCTAssertNotNil(state.uint64("lastRendererInputFormatRevision"), context, file: file, line: line)
    }

    private func assertStablePlaybackIdentity(
        from baseline: RegressionStateSnapshot, to current: RegressionStateSnapshot,
        expectsSameFormatRevision: Bool, requiresCurrentPixelEpoch: Bool = true,
        context: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        assertPlaybackIdentityIsReady(current, context: context, requiresCurrentPixelEpoch: requiresCurrentPixelEpoch, file: file, line: line)
        XCTAssertEqual(current.string("session"), baseline.string("session"), context, file: file, line: line)
        XCTAssertEqual(current.string("playbackEntity"), baseline.string("playbackEntity"), context, file: file, line: line)
        XCTAssertEqual(current.uint64("videoComponentRevision"), baseline.uint64("videoComponentRevision"), context, file: file, line: line)
        XCTAssertEqual(current.uint64("lastRendererInputGraphRevision"), baseline.uint64("lastRendererInputGraphRevision"), context, file: file, line: line)
        if expectsSameFormatRevision {
            XCTAssertEqual(current.uint64("lastRendererInputFormatRevision"), baseline.uint64("lastRendererInputFormatRevision"), context, file: file, line: line)
        }
    }

    @MainActor
    private func runCollectingFailures(_ body: (inout [String]) async throws -> Void) async throws {
        continueAfterFailure = true
        var observedFailures: [String] = []
        defer { if observedFailures.isEmpty == false { XCTFail(observedFailures.joined(separator: "\n")) } }
        try await body(&observedFailures)
    }

    @MainActor
    func testRealHEVCMOVAcrossWindowDockedAndPanoramaRoundTrips() async throws {
        try await runCollectingFailures { failures in
            try await exerciseRealMediaAcrossPresentations(
                filename: "applle.MOV", pickerPath: ["Samples", "CameraOriginals", "Apple"],
                pickerLabels: ["applle", "applle.MOV"], projectionLabel: "360°", stereoLayoutLabel: "Mono",
                evidenceSlug: "real-hevc-mov", metadata: "MOV; HEVC Main; 2200x2200; yuvj420p; AAC stereo; 20.533 seconds",
                observedFailures: &failures
            )
        }
    }

    @MainActor
    func testRealHEVC180AcrossWindowDockedAndPanoramaRoundTrips() async throws {
        try await runCollectingFailures { failures in
            try await exerciseRealMediaAcrossPresentations(
                filename: "HNVR-158_H_4096p_8K_LR_180_clip.mp4", pickerPath: ["Samples", "Spatial", "Stereo180"],
                pickerLabels: ["HNVR-158_H_4096p_8K_LR_180_clip", "HNVR-158_H_4096p_8K_LR_180_clip.mp4"],
                projectionLabel: "180°", stereoLayoutLabel: "Side-by-Side", evidenceSlug: "real-hevc-180-side-by-side",
                metadata: "MP4; HEVC Main; 8192x4096; AAC stereo; 60.043 seconds; 180 degrees Side-by-Side",
                observedFailures: &failures
            )
        }
    }

    @MainActor
    func testRealAV1360AcrossWindowDockedAndPanoramaRoundTrips() async throws {
        try await runCollectingFailures { failures in
            try await exerciseRealMediaAcrossPresentations(
                filename: "insta360.mp4", pickerPath: ["Samples", "Spatial", "Panorama"],
                pickerLabels: ["insta360", "insta360.mp4"], projectionLabel: "360°", stereoLayoutLabel: "Mono",
                evidenceSlug: "real-av1-360-mono", metadata: "MP4; AV1 Main; 7680x3840; Opus stereo; 60.026 seconds; 360 degrees Mono",
                observedFailures: &failures
            )
        }
    }

    @MainActor
    func testRealNHVR180ExplicitPanoramaRoundTrip() async throws {
        try await exerciseRealMediaExplicitPanoramaRoundTrip(
            filename: "HNVR-158_H_4096p_8K_LR_180_clip.mp4", pickerPath: ["Samples", "Spatial", "Stereo180"],
            pickerLabels: ["HNVR-158_H_4096p_8K_LR_180_clip", "HNVR-158_H_4096p_8K_LR_180_clip.mp4"],
            projectionLabel: "180°", stereoLayoutLabel: "Side-by-Side", evidenceSlug: "real-nhvr-explicit-panorama"
        )
    }

    @MainActor
    func testRealInsta360ExplicitPanoramaRoundTrip() async throws {
        try await exerciseRealMediaExplicitPanoramaRoundTrip(
            filename: "insta360.mp4", pickerPath: ["Samples", "Spatial", "Panorama"],
            pickerLabels: ["insta360", "insta360.mp4"], projectionLabel: "360°",
            stereoLayoutLabel: "Mono", evidenceSlug: "real-insta360-explicit-panorama"
        )
    }

    @MainActor
    func testRealNHVR180PersistedFormatColdLaunchStartsInPortal() async throws {
        let filename = "HNVR-158_H_4096p_8K_LR_180_clip.mp4"
        let evidenceSlug = "real-nhvr-persisted-portal-cold-launch"
        var observedFailures: [String] = []
        defer { if observedFailures.isEmpty == false { XCTFail(observedFailures.joined(separator: "\n")) } }
        let app = launchVisionProRegressionApp()
        let identifier = "MediaLibrary-grid-video-\(filename)"
        let card = button(identifier, in: app)
        guard ensureRealMediaImported(
            card: card, identifier: identifier, pickerPath: ["Samples", "Spatial", "Stereo180"],
            pickerLabels: ["HNVR-158_H_4096p_8K_LR_180_clip", filename], filename: filename, in: app
        ) else { return }

        let initialPlaybackStartedAt = Date()
        card.tap()
        resolveResumeDecisionIfNeeded(in: app)
        let windowState = windowStateElement(in: app)
        guard waitForRealMediaSurface(presentation: "window", timeout: 45, app: app, evidenceName: "\(evidenceSlug)-initial-window", failures: &observedFailures) != nil,
              showWindowPlaybackControls(windowState: windowState, app: app, evidenceName: "\(evidenceSlug)-initial-controls") else { return }
        attachElapsedTime(since: initialPlaybackStartedAt, name: "\(evidenceSlug)-initial-window-startup")
        guard applyVideoFormatInWindow(in: app, projectionLabel: "180°", stereoLayoutLabel: "Side-by-Side", context: "Persisted Panorama") else { return }

        let spatialState = spatialStateElement(in: app)
        guard waitForRealMediaSurface(presentation: "portal", timeout: 60, app: app, evidenceName: "\(evidenceSlug)-portal-before-first-entry", failures: &observedFailures) != nil,
              tapElement(button("PlayerUI-TopAction-resumePanorama", in: app), named: "Enter persisted Panorama"),
              let firstPanorama = waitForRealMediaSurface(presentation: "panorama", timeout: 60, app: app, evidenceName: "\(evidenceSlug)-before-relaunch", failures: &observedFailures),
              firstPanorama.hasConfirmedPanoramaAdoption() else { return }
        attachState(firstPanorama, name: "\(evidenceSlug)-persisted-state")

        app.terminate()
        let coldAppLaunchStartedAt = Date()
        app.launch()
        let relaunchedCard = button(identifier, in: app)
        guard requireHittable(relaunchedCard, named: "NHVR media after cold app relaunch", timeout: 30) else { return }
        attachElapsedTime(since: coldAppLaunchStartedAt, name: "\(evidenceSlug)-cold-app-launch-to-library")
        let coldPlaybackStartedAt = Date()
        relaunchedCard.tap()
        resolveResumeDecisionIfNeeded(in: app)

        guard let restoredPortal = waitForRealMediaSurface(presentation: "portal", timeout: 75, app: app, evidenceName: "\(evidenceSlug)-after-relaunch", failures: &observedFailures) else { return }
        let restoredApplicationState = RegressionStateSnapshot(rawValue: String(describing: anyElement("PlayerUI-application-state", in: app).value))
        XCTAssertEqual(restoredApplicationState.string("firstTechnicalSessionAttachment"), "portal", "The cold technical session did not attach to Portal.")
        XCTAssertEqual(restoredPortal.string("formatProvenance"), "userOverride")
        XCTAssertEqual(restoredPortal.string("projection"), "equirectangular180")
        XCTAssertEqual(restoredPortal.string("stereoLayout"), "sideBySide")
        guard tapElement(button("PlayerUI-TopAction-resumePanorama", in: app), named: "Enter persisted Panorama after cold launch"),
              let restoredPanorama = waitForRealMediaSurface(
                presentation: "panorama", timeout: 75, app: app, evidenceName: "\(evidenceSlug)-panorama-after-entry", failures: &observedFailures
              ) else { return }
        XCTAssertTrue(restoredPanorama.hasConfirmedPanoramaAdoption())
        attachElapsedTime(since: coldPlaybackStartedAt, name: "\(evidenceSlug)-cold-playback-to-panorama-first-pixel")
        _ = attachRendererFramePerformance(in: spatialState, presentation: "panorama", evidenceName: "\(evidenceSlug)-cold-panorama-frame-performance")
        attachState(restoredPanorama, name: "\(evidenceSlug)-panorama-state")
        attachScreenshot(from: app, name: "\(evidenceSlug)-panorama-frame")

        guard tapElement(button("PlayerPanel-button-exit-spatial", in: app), named: "Return persisted Panorama to Portal"),
              waitForRealMediaSurface(presentation: "portal", timeout: 60, app: app, evidenceName: "\(evidenceSlug)-portal-cleanup", failures: &observedFailures) != nil,
              tapElement(button("PlayerPanel-button-settings", in: app), named: "Portal Advanced Settings cleanup"),
              tapElement(button("PlayerPanel-Advanced-ReturnToMonoWindow", in: app), named: "Restore Flat Window after persistence acceptance") else { return }
        _ = waitForRealMediaSurface(presentation: "window", timeout: 60, app: app, evidenceName: "\(evidenceSlug)-window-cleanup", failures: &observedFailures)
        XCTAssertTrue(observedFailures.isEmpty, observedFailures.joined(separator: "\n"))
    }

    @MainActor
    private func exerciseRealMediaExplicitPanoramaRoundTrip(
        filename: String, pickerPath: [String], pickerLabels: [String],
        projectionLabel: String, stereoLayoutLabel: String, evidenceSlug: String
    ) async throws {
        try await runCollectingFailures { failures in
            let app = launchVisionProRegressionApp()
            let identifier = "MediaLibrary-grid-video-\(filename)"
            let card = button(identifier, in: app)
            guard ensureRealMediaImported(card: card, identifier: identifier, pickerPath: pickerPath, pickerLabels: pickerLabels, filename: filename, in: app) else { return }
            let startedAt = Date()
            card.tap()
            resolveResumeDecisionIfNeeded(in: app)
            let windowState = windowStateElement(in: app)
            guard waitForRealMediaSurface(presentation: "window", timeout: 45, app: app, evidenceName: "\(evidenceSlug)-window-initial", failures: &failures) != nil else { return }
            attachElapsedTime(since: startedAt, name: "\(evidenceSlug)-initial-window-startup")
            _ = try await exercisePanoramaRoundTrip(
                cycle: 1, projectionLabel: projectionLabel, stereoLayoutLabel: stereoLayoutLabel,
                windowState: windowState, app: app, evidenceSlug: evidenceSlug, observedFailures: &failures
            )
        }
    }

    @MainActor
    private func exerciseRealMediaAcrossPresentations(
        filename: String, pickerPath: [String], pickerLabels: [String],
        projectionLabel: String, stereoLayoutLabel: String, evidenceSlug: String,
        metadata: String, observedFailures: inout [String]
    ) async throws {
        let app = launchVisionProRegressionApp()
        let identifier = "MediaLibrary-grid-video-\(filename)"
        let card = button(identifier, in: app)
        guard ensureRealMediaImported(card: card, identifier: identifier, pickerPath: pickerPath, pickerLabels: pickerLabels, filename: filename, in: app) else { return }
        attachText("filename=\(filename)\nffprobe=\(metadata)", name: "\(evidenceSlug)-sample-metadata")

        let startedAt = Date()
        card.tap()
        resolveResumeDecisionIfNeeded(in: app, prefersRestart: true)
        let windowState = windowStateElement(in: app)
        guard waitForRealMediaSurface(presentation: "window", timeout: 45, app: app, evidenceName: "\(evidenceSlug)-window-initial", failures: &observedFailures) != nil else { return }
        attachElapsedTime(since: startedAt, name: "\(evidenceSlug)-initial-window-startup")
        guard ensureRealMediaPlaybackAdvances(in: windowState, presentation: "window", app: app, evidenceName: "\(evidenceSlug)-window-initial", failures: &observedFailures) != nil else { return }
        _ = attachRendererFramePerformance(in: windowState, presentation: "window", evidenceName: "\(evidenceSlug)-window-initial-frame-performance")

        for cycle in 1...2 {
            guard try await exerciseDockedRoundTrip(cycle: cycle, windowState: windowState, app: app, evidenceSlug: evidenceSlug, observedFailures: &observedFailures) else { return }
        }
        for cycle in 1...2 {
            guard try await exercisePanoramaRoundTrip(
                cycle: cycle, projectionLabel: projectionLabel, stereoLayoutLabel: stereoLayoutLabel,
                windowState: windowState, app: app, evidenceSlug: evidenceSlug, observedFailures: &observedFailures
            ) else { return }
        }
        attachHumanReviewBoundary(
            "Review the full recording, contact sheet, and clear frames for the real \(filename) sample. Confirm actual moving video in Window, both Docked round trips, both Panorama round trips, and every return to Window; record black frames, frozen imagery, distortion beyond the intentionally selected projection, duplicate surfaces, alerts, or app termination.",
            name: "\(evidenceSlug)-human-review-boundary"
        )
    }

    @MainActor
    private func prepareWindowForTransition(
        windowState: XCUIElement, app: XCUIApplication, prefix: String, observedFailures: inout [String]
    ) -> Bool {
        rewindRealMediaForNextPresentationTransition(in: windowState, app: app, evidenceName: "\(prefix)-rewind")
            && ensureRealMediaPlaybackAdvances(
                in: windowState, presentation: "window", app: app, evidenceName: "\(prefix)-window-before",
                requiresCurrentPixelEpoch: false, failures: &observedFailures
            ) != nil
            && showWindowPlaybackControls(windowState: windowState, app: app, evidenceName: "\(prefix)-controls")
    }

    @MainActor
    private func exerciseDockedRoundTrip(
        cycle: Int, windowState: XCUIElement, app: XCUIApplication,
        evidenceSlug: String, observedFailures: inout [String]
    ) async throws -> Bool {
        let prefix = "\(evidenceSlug)-dock-\(cycle)"
        guard prepareWindowForTransition(windowState: windowState, app: app, prefix: prefix, observedFailures: &observedFailures),
              tapElement(button("PlayerUI-TopAction-dock", in: app), named: "Dock real media cycle \(cycle)") else { return false }
        let light = button("PlayerUI-DockMenu-light", in: app)
        guard requireHittable(light, named: "Dock real media with Light Mode cycle \(cycle)") else { return false }
        let dockStartedAt = Date()
        light.tap()

        let spatialState = spatialStateElement(in: app)
        guard waitForRealMediaSurface(presentation: "docked", timeout: 45, app: app, evidenceName: "\(prefix)-docked", failures: &observedFailures) != nil else { return false }
        attachElapsedTime(since: dockStartedAt, name: "\(prefix)-transition-to-first-pixel")
        guard ensureRealMediaPlaybackAdvances(in: spatialState, presentation: "docked", app: app, evidenceName: "\(prefix)-docked", failures: &observedFailures) != nil else { return false }
        _ = attachRendererFramePerformance(in: spatialState, presentation: "docked", evidenceName: "\(prefix)-frame-performance")
        try await Task.sleep(for: .seconds(1))
        attachScreenshot(from: app, name: "\(prefix)-docked-clear-frame")

        let exit = button("PlayerPanel-button-exit-spatial", in: app)
        guard requireHittable(exit, named: "Return real media from Docked cycle \(cycle)") else { return false }
        let returnStartedAt = Date()
        exit.tap()
        guard waitForRealMediaSurface(presentation: "window", timeout: 45, app: app, evidenceName: "\(prefix)-window-return", failures: &observedFailures) != nil else { return false }
        attachElapsedTime(since: returnStartedAt, name: "\(prefix)-return-to-window-first-pixel")
        guard ensureRealMediaPlaybackAdvances(in: windowState, presentation: "window", app: app, evidenceName: "\(prefix)-window-return", failures: &observedFailures) != nil else { return false }
        attachScreenshot(from: app, name: "\(prefix)-window-return-clear-frame")
        return true
    }

    @MainActor
    private func exercisePanoramaRoundTrip(
        cycle: Int, projectionLabel: String, stereoLayoutLabel: String,
        windowState: XCUIElement, app: XCUIApplication, evidenceSlug: String, observedFailures: inout [String]
    ) async throws -> Bool {
        let prefix = "\(evidenceSlug)-panorama-\(cycle)"
        guard prepareWindowForTransition(windowState: windowState, app: app, prefix: prefix, observedFailures: &observedFailures),
              applyVideoFormatInWindow(in: app, projectionLabel: projectionLabel, stereoLayoutLabel: stereoLayoutLabel, context: "real media Panorama cycle \(cycle)"),
              waitForRealMediaSurface(presentation: "portal", timeout: 60, app: app, evidenceName: "\(prefix)-portal-after-apply", failures: &observedFailures) != nil else { return false }
        let enterPanorama = button("PlayerUI-TopAction-resumePanorama", in: app)
        guard requireHittable(enterPanorama, named: "Enter real media Panorama cycle \(cycle)") else { return false }
        let panoramaStartedAt = Date()
        enterPanorama.tap()

        let spatialState = spatialStateElement(in: app)
        guard let panorama = waitForRealMediaSurface(presentation: "panorama", timeout: 60, app: app, evidenceName: "\(prefix)-spatial", failures: &observedFailures),
              panorama.hasConfirmedPanoramaAdoption() else {
            attachCurrentState(of: spatialState, name: "\(prefix)-content-type-failure")
            XCTFail("Real media Panorama did not expose confirmed RealityKit adoption.")
            return false
        }
        attachElapsedTime(since: panoramaStartedAt, name: "\(prefix)-transition-to-first-pixel")
        guard ensureRealMediaPlaybackAdvances(in: spatialState, presentation: "panorama", app: app, evidenceName: "\(prefix)-spatial", failures: &observedFailures) != nil else { return false }
        _ = attachRendererFramePerformance(in: spatialState, presentation: "panorama", evidenceName: "\(prefix)-frame-performance")
        try await Task.sleep(for: .seconds(1))
        attachScreenshot(from: app, name: "\(prefix)-clear-frame")

        let exit = button("PlayerPanel-button-exit-spatial", in: app)
        guard requireHittable(exit, named: "Return real media from Panorama to Portal cycle \(cycle)") else { return false }
        let portalStartedAt = Date()
        exit.tap()
        guard waitForRealMediaSurface(presentation: "portal", timeout: 60, app: app, evidenceName: "\(prefix)-portal", failures: &observedFailures) != nil else { return false }
        attachElapsedTime(since: portalStartedAt, name: "\(prefix)-return-to-portal-first-pixel")
        guard ensureRealMediaPlaybackAdvances(in: windowState, presentation: "portal", app: app, evidenceName: "\(prefix)-portal", failures: &observedFailures) != nil else { return false }
        _ = attachRendererFramePerformance(in: windowState, presentation: "portal", evidenceName: "\(prefix)-portal-frame-performance")

        guard tapElement(button("PlayerPanel-button-settings", in: app), named: "Open Portal Advanced Settings cycle \(cycle)") else { return false }
        let returnToWindow = button("PlayerPanel-Advanced-ReturnToMonoWindow", in: app)
        guard requireHittable(returnToWindow, named: "Return Portal to Window cycle \(cycle)") else { return false }
        let windowStartedAt = Date()
        returnToWindow.tap()
        guard waitForRealMediaSurface(presentation: "window", timeout: 60, app: app, evidenceName: "\(prefix)-window-return", failures: &observedFailures) != nil else { return false }
        attachElapsedTime(since: windowStartedAt, name: "\(prefix)-portal-to-window-first-pixel")
        guard ensureRealMediaPlaybackAdvances(in: windowState, presentation: "window", app: app, evidenceName: "\(prefix)-window-return", failures: &observedFailures) != nil else { return false }
        attachScreenshot(from: app, name: "\(prefix)-window-return-clear-frame")
        return true
    }

    @MainActor
    private func rewindRealMediaForNextPresentationTransition(in windowState: XCUIElement, app: XCUIApplication, evidenceName: String) -> Bool {
        guard showWindowPlaybackControls(windowState: windowState, app: app, evidenceName: "\(evidenceName)-controls") else { return false }
        let state = stateSnapshot(of: windowState)
        guard let position = state.double("position"), position.isFinite, position >= 0 else {
            XCTFail("\(evidenceName): playback position was unavailable.")
            return false
        }
        guard position >= 15.0 else { return true }
        let lifecycleAfterSeek = state.lifecycle?.lowercased()
        let shouldResume = lifecycleAfterSeek == "playing"
        guard let baselineEpoch = state.uint64("streamEpoch"),
              let baselinePosition = state.double("position"),
              let baselineVideoSamples = state.uint64("videoSamples") else {
            XCTFail("\(evidenceName): rewind baseline was unavailable.")
            return false
        }
        guard tapElement(button("PlayerPanel-button-rewind", in: app), named: "Rewind real media to beginning") else { return false }
        let targetPosition = max(0, baselinePosition - 15.0)
        guard let rewound = waitForState(windowState, timeout: 15, where: {
            $0.string("presentation") == "window" && ($0.uint64("streamEpoch") ?? 0) > baselineEpoch
                && $0.lifecycle?.lowercased() == lifecycleAfterSeek
                && (!shouldResume || (($0.double("actualRate") ?? 0) > 0.5 && ($0.double("position") ?? 0) >= targetPosition + 0.25 && ($0.uint64("videoSamples") ?? 0) > baselineVideoSamples))
                && $0.bool("seekInProgress") == false
        }) else { return false }
        attachState(rewound, name: "\(evidenceName)-one-step")
        return true
    }

    @MainActor
    private func attachElapsedTime(since startedAt: Date, name: String) {
        let value = String(format: "%.6f", Date().timeIntervalSince(startedAt))
        attachText("elapsedSeconds=\(value)", name: name)
        print("ENCHRON_TIMING name=\(name) elapsedSeconds=\(value)")
    }

    @MainActor
    private func attachRendererFramePerformance(in stateElement: XCUIElement, presentation: String, evidenceName: String) -> RegressionStateSnapshot? {
        guard let initial = waitForState(stateElement, timeout: 10, where: {
            $0.string("presentation") == presentation && ($0.double("sourceFrameRate") ?? 0) > 0
                && ($0.uint64("rendererMetricsObservations") ?? 0) > 0 && $0.uint64("rendererTotalFrames") != nil
                && $0.uint64("rendererDroppedFrames") != nil && $0.uint64("rendererCorruptedFrames") != nil
                && $0.double("rendererAccumulatedFrameDelay") != nil
        }),
        let initialObs = initial.uint64("rendererMetricsObservations"),
        let initialPos = initial.double("position"),
        let fps = initial.double("sourceFrameRate") else {
            XCTFail("\(evidenceName): renderer performance metrics were unavailable.")
            return nil
        }
        let oneSourceSecond = Double(UInt64(ceil(fps))) / fps
        guard let warmup = waitForState(stateElement, timeout: 10, where: {
            $0.string("presentation") == presentation && ($0.uint64("rendererMetricsObservations") ?? 0) > initialObs && ($0.double("position") ?? 0) >= initialPos + oneSourceSecond
        }),
        let warmupObs = warmup.uint64("rendererMetricsObservations"),
        let warmupPos = warmup.double("position"),
        let baseline = waitForState(stateElement, timeout: 10, where: {
            $0.string("presentation") == presentation && ($0.uint64("rendererMetricsObservations") ?? 0) > warmupObs && ($0.double("position") ?? 0) > warmupPos
        }),
        let basePos = baseline.double("position"), let baseObs = baseline.uint64("rendererMetricsObservations"),
        let baseTotal = baseline.uint64("rendererTotalFrames"), let baseDropped = baseline.uint64("rendererDroppedFrames"),
        let baseCorrupted = baseline.uint64("rendererCorruptedFrames"), let baseDelay = baseline.double("rendererAccumulatedFrameDelay") else {
            XCTFail("\(evidenceName): renderer performance metrics were unavailable.")
            return nil
        }
        guard let observed = waitForState(stateElement, timeout: 15, where: {
            $0.string("presentation") == presentation && ($0.uint64("rendererMetricsObservations") ?? 0) > baseObs && ($0.double("position") ?? 0) >= basePos + oneSourceSecond
        }),
        let obsPos = observed.double("position"), let obsObs = observed.uint64("rendererMetricsObservations"),
        let obsTotal = observed.uint64("rendererTotalFrames"), let obsDropped = observed.uint64("rendererDroppedFrames"),
        let obsCorrupted = observed.uint64("rendererCorruptedFrames"), let obsDelay = observed.double("rendererAccumulatedFrameDelay") else {
            XCTFail("\(evidenceName): renderer frame metrics did not advance with playback.")
            return nil
        }
        guard obsTotal >= baseTotal, obsDropped >= baseDropped, obsCorrupted >= baseCorrupted, obsObs >= baseObs else {
            XCTFail("\(evidenceName): renderer metrics reset during observation.")
            return nil
        }
        let processed = obsTotal - baseTotal
        guard processed > 0 else {
            XCTFail("\(evidenceName): renderer frame count did not advance with playback.")
            return nil
        }
        let dropped = obsDropped - baseDropped
        let mediaSeconds = obsPos - basePos
        let report = [
            "presentation=\(presentation)", "sourceFrameRate=\(String(format: "%.6f", fps))",
            "mediaSeconds=\(String(format: "%.6f", mediaSeconds))", "sourceScheduledFrames=\(String(format: "%.6f", fps * mediaSeconds))",
            "rendererMetricsObservations=\(obsObs - baseObs)", "rendererScheduledFrames=\(processed)",
            "rendererDisplayedFrames=\(processed >= dropped ? processed - dropped : 0)",
            "rendererDroppedFrames=\(dropped)", "rendererCorruptedFrames=\(obsCorrupted - baseCorrupted)",
            "lifetimeDroppedFramesAtBaseline=\(baseDropped)", "lifetimeCorruptedFramesAtBaseline=\(baseCorrupted)",
            "accumulatedFrameDelaySeconds=\(String(format: "%.6f", max(0, obsDelay - baseDelay)))"
        ].joined(separator: "\n")
        attachText(report, name: evidenceName)
        print("ENCHRON_FRAME_PERFORMANCE name=\(evidenceName) \(report.replacingOccurrences(of: "\n", with: " "))")
        return observed
    }

    @MainActor
    private func waitForRealMediaSurface(
        presentation: String, timeout: TimeInterval,
        app: XCUIApplication, evidenceName: String, failures observedFailures: inout [String]
    ) -> RegressionStateSnapshot? {
        let usesMainWindow = presentation == "window" || presentation == "portal"
        let stateIdentifier = usesMainWindow ? "PlayerUI-window-control-plane" : "PlayerUI-spatial-state"
        let deadline = Date().addingTimeInterval(timeout)
        var state: RegressionStateSnapshot?
        var terminalFailure: RegressionStateSnapshot?
        var lastObservedStates: [String: RegressionStateSnapshot] = [:]
        var hasObservedActivePlayback = false
        while Date() < deadline {
            if usesMainWindow {
                let appEl = anyElement("PlayerUI-application-state", in: app)
                if appEl.exists, let raw = appEl.value as? String, raw.isEmpty == false {
                    let appState = RegressionStateSnapshot(rawValue: raw)
                    lastObservedStates["PlayerUI-application-state"] = appState
                    if appState.bool("active") == true || appState.string("session") != "none" { hasObservedActivePlayback = true }
                    if appState.string("lastExecutionCheckpoint") == "presentation-conversion-failed" || (hasObservedActivePlayback && appState.bool("active") == false) {
                        terminalFailure = appState
                        break
                    }
                }
            }
            let currentEl = anyElement(stateIdentifier, in: app)
            guard currentEl.exists, let rawValue = currentEl.value as? String, rawValue.isEmpty == false else {
                Thread.sleep(forTimeInterval: 0.1)
                continue
            }
            let current = RegressionStateSnapshot(rawValue: rawValue)
            lastObservedStates[stateIdentifier] = current
            if current.string("presentation") == presentation, current.string("transition") == "none",
               current.string("attached") == presentation, current.bool("componentReady") == true,
               current.bool("displayedPixel") == true, (current.uint64("videoSamples") ?? 0) > 0,
               (current.uint64("rendererInputs") ?? 0) > 0, usesMainWindow || current.bool("surfaceSettled") == true,
               presentation != "portal" || (current.bool("videoVisible") == true && current.string("actualImmersiveMode")?.lowercased() == "portal") {
                state = current
            }
            if current.lifecycle?.lowercased().hasPrefix("failed") == true { terminalFailure = current }
            if state != nil || terminalFailure != nil { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        if let terminalFailure {
            attachState(terminalFailure, name: "\(evidenceName)-terminal-playback-failure")
            attachScreenshot(from: app, name: "\(evidenceName)-terminal-playback-failure")
            attachObservedRealMediaStates(lastObservedStates, evidenceName: evidenceName)
            let desc = terminalFailure.string("error") ?? terminalFailure.lifecycle ?? "Unknown playback failure."
            observedFailures.append("\(evidenceName): playback entered a terminal failure while waiting for the \(presentation) surface. \(desc)")
            XCTAssertEqual(app.state, .runningForeground)
            return nil
        }
        guard let state else {
            XCTFail("The real media \(presentation) surface did not reach its required state within \(timeout) seconds.")
            attachObservedRealMediaStates(lastObservedStates, evidenceName: evidenceName)
            attachScreenshot(from: app, name: "\(evidenceName)-surface-failure")
            XCTAssertTrue(app.state == .runningForeground, "Enchron was no longer running in the foreground.")
            return nil
        }
        attachState(state, name: "\(evidenceName)-state")
        attachScreenshot(from: app, name: "\(evidenceName)-surface-observation")
        if surfaceDidNotRender(state, usesMainWindow: usesMainWindow) {
            observedFailures.append("\(evidenceName): the real media pipeline advanced, but the wearer-visible surface did not display a video frame.")
        }
        XCTAssertFalse(app.alerts["Failed to Load"].exists)
        XCTAssertFalse(app.alerts["Playback Error"].exists)
        XCTAssertEqual(app.state, .runningForeground)
        return state
    }

    private func surfaceDidNotRender(_ state: RegressionStateSnapshot, usesMainWindow: Bool) -> Bool {
        usesMainWindow
            ? state.bool("videoVisible") != true || state.bool("displayedPixel") != true
            : state.bool("surfaceRenderingReady") != true || state.bool("surfaceSettled") != true || state.bool("displayedPixel") != true
    }

    @MainActor
    private func attachObservedRealMediaStates(_ states: [String: RegressionStateSnapshot], evidenceName: String) {
        for (key, suffix) in [
            ("PlayerUI-window-control-plane", "window"), ("PlayerUI-spatial-state", "spatial"), ("PlayerUI-application-state", "application")
        ] {
            if let snapshot = states[key] { attachState(snapshot, name: "\(evidenceName)-\(suffix)-state-at-failure") }
        }
        if states.isEmpty { attachText("No public playback state element was present.", name: "\(evidenceName)-state-elements-absent") }
    }

    @MainActor
    private func ensureRealMediaPlaybackAdvances(
        in stateElement: XCUIElement, presentation: String, app: XCUIApplication,
        evidenceName: String, requiresCurrentPixelEpoch: Bool = true,
        requiresChangingDisplayedFrames: Bool = false, failures observedFailures: inout [String]
    ) -> RegressionStateSnapshot? {
        var state = stateSnapshot(of: stateElement)
        if let position = state.double("position"), let duration = state.double("duration"), duration > 0, duration - position < 5 {
            if state.lifecycle?.lowercased() != "ended" {
                _ = waitForState(stateElement, timeout: 6) { $0.string("presentation") == presentation && $0.lifecycle?.lowercased() == "ended" }
                state = stateSnapshot(of: stateElement)
            }
        }
        if state.lifecycle?.lowercased() != "playing" || (state.double("actualRate") ?? 0) <= 0.1 {
            guard tapElement(button("PlayerPanel-button-play", in: app), named: "Play or Replay real media in \(presentation)"),
                  let playing = waitForState(stateElement, timeout: 15, where: {
                      $0.string("presentation") == presentation && $0.lifecycle?.lowercased() == "playing" && ($0.double("actualRate") ?? 0) > 0.5
                  }) else { return nil }
            state = playing
        }
        guard let baselinePosition = state.double("position"),
              let baselineVideoSamples = state.uint64("videoSamples"),
              let baselineRendererInputs = state.uint64("rendererInputs"),
              let baselineDisplayedFrames = state.uint64("displayedFrameObservations"),
              let baselineSession = state.string("session"),
              let baselineEpoch = state.uint64("streamEpoch") else {
            attachState(state, name: "\(evidenceName)-baseline-state-invalid")
            attachScreenshot(from: app, name: "\(evidenceName)-baseline-invalid")
            XCTFail("\(evidenceName) did not expose a complete playback baseline.")
            return nil
        }
        guard baselineSession != "none" else {
            XCTFail("\(evidenceName) exposed no active media session.")
            return nil
        }
        let usesMainWindow = presentation == "window" || presentation == "portal"
        let minimumObservationTime = ContinuousClock.now.advanced(by: .seconds(1))
        guard let continuous = waitForState(stateElement, timeout: 12, where: {
            ContinuousClock.now >= minimumObservationTime
                && $0.string("presentation") == presentation && $0.lifecycle?.lowercased() == "playing"
                && ($0.double("position") ?? 0) >= baselinePosition + 0.25
                && ($0.uint64("videoSamples") ?? 0) > baselineVideoSamples
                && ($0.uint64("rendererInputs") ?? 0) > baselineRendererInputs
                && (!requiresChangingDisplayedFrames || ($0.uint64("displayedFrameObservations") ?? 0) > baselineDisplayedFrames)
                && $0.string("session") == baselineSession && $0.uint64("streamEpoch") == baselineEpoch
                && $0.bool("displayedPixel") == true
                && (presentation != "portal" || ($0.bool("videoVisible") == true && $0.string("actualImmersiveMode")?.lowercased() == "portal"))
        }) else {
            attachCurrentState(of: stateElement, name: "\(evidenceName)-continuous-state-at-failure")
            attachScreenshot(from: app, name: "\(evidenceName)-continuous-failure")
            return nil
        }
        attachState(continuous, name: "\(evidenceName)-continuous-state")
        attachScreenshot(from: app, name: "\(evidenceName)-continuous-frame")
        assertStablePlaybackIdentity(from: state, to: continuous, expectsSameFormatRevision: true, requiresCurrentPixelEpoch: requiresCurrentPixelEpoch, context: "\(evidenceName) continuous playback")
        if surfaceDidNotRender(continuous, usesMainWindow: usesMainWindow) {
            observedFailures.append("\(evidenceName): playback time and renderer input advanced, but no wearer-visible video frame appeared.")
        }
        return continuous
    }

    @MainActor
    private func showWindowPlaybackControls(windowState: XCUIElement, app: XCUIApplication, evidenceName: String) -> Bool {
        let currentStateElement = windowStateElement(in: app)
        let current = stateSnapshot(of: currentStateElement)
        if current.string("controls") == "shown" && current.string("chrome") == "on" { return true }
        guard current.bool("videoVisible") == true else {
            attachState(current, name: "\(evidenceName)-visible-video-prerequisite-failure")
            attachScreenshot(from: app, name: "\(evidenceName)-visible-video-prerequisite-failure")
            return false
        }
        attachCurrentState(of: currentStateElement, name: "\(evidenceName)-state-failure")
        attachScreenshot(from: app, name: "\(evidenceName)-failure")
        XCTFail(
            "Window controls were hidden and synthetic input cannot summon them: the playback surface is a RealityKit input target that only real gaze plus pinch reaches. "
                + "Keep controls visible via ENCHRON_CONTROLS_AUTO_HIDE_SECONDS or drive toggleControls through the host-side test channel."
        )
        return false
    }

    @MainActor
    private func ensureRealMediaImported(
        card: XCUIElement, identifier: String, pickerPath: [String],
        pickerLabels: [String], filename: String, reuseExistingReference: Bool = true, in app: XCUIApplication
    ) -> Bool {
        if reuseExistingReference, waitForHittableRegisteredMediaCard(identifier: identifier, in: app, timeout: 30) != nil { return true }
        openManageAction("Add Files", in: app)
        guard waitForFilePicker(in: app, timeout: 20) else {
            XCTFail("The system file picker did not open for real media import.")
            return false
        }
        guard navigateToFixturePath(pickerPath.map { [$0] }, selectDirectory: false, in: app) else { return false }
        guard let item = waitForHittableFilePickerItem(matchingAnyLabel: pickerLabels, in: app, timeout: 30) else {
            attachFilePickerState(app, name: "real-media-\(filename)-missing")
            XCTFail("The configured real media file \(filename) was missing from iCloud Drive.")
            return false
        }
        selectFilePickerItem(item, in: app)
        confirmPickerIfNeeded(for: card, in: app)
        guard card.waitForExistence(timeout: 45) else {
            XCTFail("Importing real media \(filename) did not create a Media Library card.")
            return false
        }
        guard waitForHittableRegisteredMediaCard(identifier: identifier, in: app, timeout: 30) != nil else {
            attachScreenshot(from: app, name: "real-media-\(filename)-card-not-hittable")
            XCTFail("Importing real media \(filename) created a card that could not be reached through the Media Library.")
            return false
        }
        return true
    }

    @MainActor
    private func importExactRealMediaReference(
        card: XCUIElement, identifier: String, pickerPath: [String],
        pickerLabels: [String], filename: String, in app: XCUIApplication
    ) -> Bool {
        let matchingCards = app.buttons.matching(identifier: identifier)
        while matchingCards.count > 0 {
            guard let existingCard = waitForHittableRegisteredMediaCard(identifier: identifier, in: app, timeout: 5) else {
                XCTFail("An existing \(filename) Media Reference could not be reached for removal.")
                return false
            }
            let countBeforeRemoval = matchingCards.count
            guard removeMediaReference(existingCard, in: app) else { return false }
            let expectation = XCTNSPredicateExpectation(
                predicate: NSPredicate { object, _ in ((object as? XCUIElementQuery)?.count ?? countBeforeRemoval) < countBeforeRemoval },
                object: matchingCards
            )
            guard XCTWaiter.wait(for: [expectation], timeout: 10) == .completed else {
                XCTFail("Removing an existing \(filename) Media Reference did not reduce its duplicate count.")
                return false
            }
        }
        return ensureRealMediaImported(
            card: card, identifier: identifier, pickerPath: pickerPath,
            pickerLabels: pickerLabels, filename: filename, reuseExistingReference: false, in: app
        )
    }

    @MainActor
    private func addBaselineFile(using mediaCard: XCUIElement, in app: XCUIApplication) -> Bool {
        openManageAction("Add Files", in: app)
        guard waitForFilePicker(in: app, timeout: 20) else {
            XCTFail("The system file picker did not expose a browsable interface.")
            return false
        }
        attachFilePickerState(app, name: "baseline-file-picker-opened")
        guard navigateToFixturePath([["Generated"]], selectDirectory: false, in: app) else { return false }
        guard let fixture = waitForHittableFilePickerItem(matchingAnyLabel: [baselineFixturePickerLabel], in: app, timeout: 30) else {
            attachFilePickerState(app, name: "baseline-source-file-missing")
            XCTFail("The baseline source file no longer exists in its system-owned location.")
            return false
        }
        selectFilePickerItem(fixture, in: app)
        confirmPickerIfNeeded(for: mediaCard, in: app)
        guard mediaCard.waitForExistence(timeout: 30) else {
            XCTFail("The selected file did not create a Media Reference.")
            return false
        }
        return waitForElementHittable(mediaCard, timeout: 10)
    }

    @MainActor
    private func removeMediaReference(_ mediaCard: XCUIElement, in app: XCUIApplication) -> Bool {
        guard waitForElementHittable(mediaCard, timeout: 10) else {
            XCTFail("The Media Reference card was not available for removal.")
            return false
        }
        mediaCard.press(forDuration: 1)
        return tapElement(app.buttons["Remove from Library"].firstMatch, named: "Remove from Library")
    }

    @MainActor
    private func ensureGeneratedFolderImported(for mediaCard: XCUIElement, in app: XCUIApplication) -> Bool {
        if mediaCard.waitForExistence(timeout: 3), mediaCard.isEnabled, mediaCard.isHittable { return true }
        let importedFolder = anyElement("MediaLibrary-grid-folder-Generated", in: app)
        if importedFolder.waitForExistence(timeout: 3) == false {
            openManageAction("Add Folder", in: app)
            guard waitForFilePicker(in: app, timeout: 20) else {
                XCTFail("The folder importer did not expose a browsable interface.")
                return false
            }
            guard navigateToFixturePath([["Generated"]], selectDirectory: true, in: app) else { return false }
            attachFilePickerState(app, name: "generated-folder-visible")
            confirmPickerIfNeeded(for: importedFolder, in: app)
        }
        guard importedFolder.waitForExistence(timeout: 30), waitForElementHittable(importedFolder, timeout: 10) else {
            XCTFail("Importing Generated did not add its folder to the Media Library.")
            return false
        }
        importedFolder.tap()
        guard mediaCard.waitForExistence(timeout: 30) else {
            XCTFail("Opening the imported Generated folder did not show the required media.")
            return false
        }
        return waitForElementHittable(mediaCard, timeout: 10)
    }

    @MainActor
    private func openManageAction(_ actionLabel: String, in app: XCUIApplication) {
        let manage = app.buttons["Manage media library"].firstMatch
        XCTAssertTrue(manage.waitForExistence(timeout: 20))
        XCTAssertTrue(manage.isEnabled)
        manage.tap()
        let action = app.buttons[actionLabel].firstMatch
        XCTAssertTrue(action.waitForExistence(timeout: 12))
        XCTAssertTrue(action.isEnabled)
        action.tap()
    }

    @MainActor
    private func navigateToFixturePath(_ pathComponents: [[String]], selectDirectory: Bool, in app: XCUIApplication) -> Bool {
        let path: [[String]] = [["iCloud Drive", "iCloud云盘", "iCloud 云盘"], ["Desktop", "桌面"], ["TestMedia", "Test Video", "Text Video"]] + pathComponents
        for (index, labels) in path.enumerated() {
            if index == 0 {
                guard let location = waitForHittableElement(matchingAnyLabel: labels, in: app, timeout: 15) else {
                    attachFilePickerState(app, name: "fixture-path-missing-\(labels[0])")
                    XCTFail("The system file picker did not expose \(labels.joined(separator: "/")).")
                    return false
                }
                location.tap()
                guard waitForFilePickerNavigationTitle(matchingAnyLabel: labels, in: app, timeout: 10) else {
                    attachFilePickerState(app, name: "fixture-path-not-entered-\(labels[0])")
                    XCTFail("The system file picker did not enter \(labels.joined(separator: "/")).")
                    return false
                }
            } else {
                guard let folder = waitForHittableFilePickerFolder(matchingAnyLabel: labels, in: app, timeout: 15) else {
                    attachFilePickerState(app, name: "fixture-path-missing-\(labels[0])")
                    XCTFail("The system file picker did not expose \(labels.joined(separator: "/")).")
                    return false
                }
                if selectDirectory, index == path.count - 1 { folder.tap(); return true }
                if isFilePickerFolderExpanded(folder) { continue }
                guard openFilePickerFolder(folder, matchingAnyNavigationTitle: labels, in: app, timeout: 10) else {
                    attachFilePickerState(app, name: "fixture-path-not-opened-\(labels[0])")
                    XCTFail("The system file picker did not open \(labels.joined(separator: "/")).")
                    return false
                }
            }
        }
        return true
    }

    @MainActor
    private func openFilePickerFolder(_ folder: XCUIElement, matchingAnyNavigationTitle labels: [String], in app: XCUIApplication, timeout: TimeInterval) -> Bool {
        folder.tap()
        if waitForFilePickerFolderOpen(folder, matchingAnyNavigationTitle: labels, in: app, timeout: min(2, timeout)) { return true }
        folder.doubleTap()
        if waitForFilePickerFolderOpen(folder, matchingAnyNavigationTitle: labels, in: app, timeout: min(3, timeout)) { return true }
        guard let disclosure = waitForFilePickerDisclosureButton(for: folder, in: app, timeout: max(timeout - 5, 1)) else { return false }
        disclosure.tap()
        return waitForFilePickerFolderOpen(folder, matchingAnyNavigationTitle: labels, in: app, timeout: min(5, timeout))
    }

    @MainActor
    private func waitForFilePickerFolderOpen(_ folder: XCUIElement, matchingAnyNavigationTitle labels: [String], in app: XCUIApplication, timeout: TimeInterval) -> Bool {
        poll(timeout: timeout) {
            waitForFilePickerNavigationTitle(matchingAnyLabel: labels, in: app, timeout: 0.1) || !folder.exists || isFilePickerFolderExpanded(folder)
        }
    }

    @MainActor
    private func isFilePickerFolderExpanded(_ folder: XCUIElement) -> Bool {
        guard folder.exists, let value = (folder.value as? String)?.lowercased() else { return false }
        return value.contains("expanded") || value.contains("已展开")
    }

    @MainActor
    private func waitForFilePickerDisclosureButton(for folder: XCUIElement, in app: XCUIApplication, timeout: TimeInterval) -> XCUIElement? {
        pollValue(timeout: timeout) {
            let folderFrame = folder.frame
            let disclosures = app.buttons.matching(NSPredicate(format: "identifier == 'DisclosureTriangle'"))
            for index in 0..<min(disclosures.count, 50) {
                let disclosure = disclosures.element(boundBy: index)
                if disclosure.exists, folderFrame.contains(CGPoint(x: disclosure.frame.midX, y: disclosure.frame.midY)) { return disclosure }
            }
            return nil
        }
    }

    @MainActor
    private func waitForFilePickerNavigationTitle(matchingAnyLabel labels: [String], in app: XCUIApplication, timeout: TimeInterval) -> Bool {
        poll(timeout: timeout) {
            labels.contains { app.navigationBars.staticTexts.matching(NSPredicate(format: "label == %@", $0)).firstMatch.exists }
        }
    }

    @MainActor
    private func swipeFileViewUp(in app: XCUIApplication) {
        let fileView = app.collectionViews["File View"].firstMatch
        if fileView.exists { fileView.swipeUp(); return }
        let fileScrollView = app.scrollViews["File View"].firstMatch
        if fileScrollView.exists { fileScrollView.swipeUp() }
    }

    @MainActor
    private func waitForHittableFilePickerFolder(matchingAnyLabel labels: [String], in app: XCUIApplication, timeout: TimeInterval) -> XCUIElement? {
        switchFilePickerToListModeIfAvailable(in: app)
        return pollValue(timeout: timeout, interval: 0.5) {
            let fileView = app.collectionViews["File View"].firstMatch
            for label in labels {
                let folder = fileView.cells.matching(NSPredicate(format: "label == %@ OR label BEGINSWITH[c] %@", label, label)).firstMatch
                if folder.exists, folder.isEnabled, folder.isHittable { return folder }
            }
            swipeFileViewUp(in: app)
            return nil
        }
    }

    @MainActor
    private func confirmPickerIfNeeded(for expectedElement: XCUIElement, in app: XCUIApplication) {
        guard expectedElement.waitForExistence(timeout: 3) == false else { return }
        if let confirm = waitForHittableElement(matchingAnyLabel: ["Open", "打开", "Add", "添加", "Done", "完成"], in: app, timeout: 3) {
            confirm.tap()
            return
        }
        if waitForFilePicker(in: app, timeout: 1) {
            attachFilePickerState(app, name: "file-picker-confirmation-missing")
            XCTFail("The file picker remained open without an enabled confirmation action.")
        }
    }

    @MainActor
    private func confirmPickerIfAvailable(in app: XCUIApplication, timeout: TimeInterval) -> Bool {
        if let action = waitForHittableElement(matchingAnyLabel: ["Open", "打开", "Add", "添加", "Done", "完成"], in: app, timeout: timeout) {
            action.tap()
            return true
        }
        let systemAction = anyElement("DOCPicker.actionButton", in: app)
        if systemAction.waitForExistence(timeout: timeout), systemAction.isEnabled, systemAction.isHittable {
            systemAction.tap()
            return true
        }
        return false
    }

    @MainActor
    private func selectFilePickerItem(_ item: XCUIElement?, in app: XCUIApplication) {
        guard let item else { return }
        if waitForElementHittable(item, timeout: 1) == false {
            let fileView = app.collectionViews["File View"].firstMatch
            if fileView.exists { fileView.swipeDown() }
        }
        guard waitForElementHittable(item, timeout: 10) else {
            attachFilePickerState(app, name: "file-picker-row-not-hittable")
            XCTFail("The selected file row did not become hittable.")
            return
        }
        item.tap()
        if item.waitForNonExistence(timeout: 2) { return }
        guard confirmPickerIfAvailable(in: app, timeout: 10) else {
            attachFilePickerState(app, name: "file-picker-selection-not-confirmed")
            XCTFail("The selected file remained in the picker without an enabled confirmation action.")
            return
        }
        XCTAssertTrue(item.waitForNonExistence(timeout: 10), "Confirming the selected file did not close the system file picker.")
    }

    @MainActor
    private func openWindowMenu(named menuName: String, in app: XCUIApplication) {
        let more = anyElement("PlayerUI-TopAction-more", in: app)
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        XCTAssertTrue(more.isEnabled)
        more.tap()
        let labeledMenu = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", menuName)).firstMatch
        let menu: XCUIElement
        if menuName == "Subtitles" {
            let identified = anyElement("PlayerUI-menu-subtitles", in: app)
            menu = identified.waitForExistence(timeout: 1) ? identified : labeledMenu
        } else {
            menu = labeledMenu
        }
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        XCTAssertTrue(menu.isEnabled)
        menu.tap()
    }

    @MainActor
    private func closeAndReopen(mediaIdentifier: String, controlPlane: XCUIElement, in app: XCUIApplication) throws {
        let back = app.buttons["PlayerUI-InfoBar-button-back"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        XCTAssertTrue(back.isEnabled)
        XCTAssertTrue(back.isHittable)
        back.tap()
        let mediaCard = anyElement(mediaIdentifier, in: app)
        XCTAssertTrue(mediaCard.waitForExistence(timeout: 30))
        XCTAssertTrue(controlPlane.waitForNonExistence(timeout: 15))
        mediaCard.tap()
    }

    @MainActor
    private func waitForAccessibilityValue(_ element: XCUIElement, containing expectedText: String, timeout: TimeInterval) -> Bool {
        poll(timeout: timeout) { element.exists && (element.value as? String)?.contains(expectedText) == true }
    }

    @MainActor
    private func assertScreenshot(from app: XCUIApplication, containsText expectedText: String, attachmentName: String) throws {
        let pngRepresentation = app.screenshot().pngRepresentation
        attachPNG(pngRepresentation, name: attachmentName)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = false
        let imageSource = try XCTUnwrap(CGImageSourceCreateWithData(pngRepresentation as CFData, nil))
        let recognitionImage = try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(
            imageSource, 0,
            [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 1_600] as CFDictionary
        ))
        try VNImageRequestHandler(cgImage: recognitionImage, options: [:]).perform([request])
        let candidates = (request.results ?? []).flatMap { $0.topCandidates(3).map(\.string) }
        let recognized = candidates.joined().components(separatedBy: .whitespacesAndNewlines).joined()
        attachText(candidates.joined(separator: "\n"), name: "\(attachmentName)-recognized-text")
        XCTAssertTrue(recognized.contains(expectedText), "The physical-device screenshot did not visibly render \(expectedText). Vision recognized: \(candidates)")
    }

    @MainActor
    private func assertGeneratedColorBarsBecomeVisible(in app: XCUIApplication, timeout: TimeInterval, attachmentName: String) throws {
        let windowSurface = anyElement("WindowPlayback-root", in: app)
        XCTAssertTrue(windowSurface.waitForExistence(timeout: 5), "The Window playback surface was not available for rendered-pixel inspection.")
        let deadline = Date().addingTimeInterval(timeout)
        var lastScreenshot = app.screenshot()
        var lastRatio = 0.0
        while Date() < deadline {
            lastScreenshot = app.screenshot()
            lastRatio = try chromaticPixelRatio(in: lastScreenshot, cropNormalizedTo: windowSurface.frame, applicationFrame: app.frame, sampleWidth: 96, sampleHeight: 64)
            if lastRatio >= 0.20 {
                attachPNG(lastScreenshot.pngRepresentation, name: attachmentName)
                return
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        attachPNG(lastScreenshot.pngRepresentation, name: attachmentName)
        XCTFail("The generated color-bar fixture did not become wearer-visible within \(timeout) seconds; chromatic pixel ratio was \(String(format: "%.3f", lastRatio)).")
    }

    @MainActor
    private func waitForFilePicker(in app: XCUIApplication, timeout: TimeInterval) -> Bool {
        let labels = ["Browse", "浏览", "Recents", "最近项目", "iCloud Drive", "iCloud云盘", "iCloud 云盘"]
        return poll(timeout: timeout) {
            labels.contains { app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", $0)).firstMatch.exists }
        }
    }

    @MainActor
    private func waitForHittableElement(matchingAnyLabel labels: [String], in app: XCUIApplication, timeout: TimeInterval) -> XCUIElement? {
        pollValue(timeout: timeout) {
            for label in labels {
                if let exact = firstHittableElement(in: app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label))) { return exact }
                if let prefixed = firstHittableElement(in: app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH[c] %@", label))) { return prefixed }
            }
            return nil
        }
    }

    @MainActor
    private func waitForHittableFilePickerItem(matchingAnyLabel labels: [String], in app: XCUIApplication, timeout: TimeInterval) -> XCUIElement? {
        switchFilePickerToListModeIfAvailable(in: app)
        return pollValue(timeout: timeout, interval: 0.5) {
            for label in labels {
                let predicate = NSPredicate(format: "label BEGINSWITH[c] %@", label)
                if let cell = firstHittableElement(in: app.cells.matching(predicate)) { return cell }
                if let filename = firstHittableElement(in: app.staticTexts.matching(predicate)) { return filename }
            }
            swipeFileViewUp(in: app)
            return nil
        }
    }

    @MainActor
    private func switchFilePickerToListModeIfAvailable(in app: XCUIApplication) {
        let modeButton = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'DOC.itemCollectionMenuButton.'")).firstMatch
        guard modeButton.exists, !["List", "列表"].contains(modeButton.label) else { return }
        modeButton.tap()
        _ = poll(timeout: 3) {
            for label in ["List", "列表"] {
                let option = app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
                if option.exists, option.isEnabled {
                    option.tap()
                    Thread.sleep(forTimeInterval: 0.5)
                    return true
                }
            }
            return false
        }
    }

    @MainActor
    private func firstHittableElement(in query: XCUIElementQuery) -> XCUIElement? {
        for index in 0..<min(query.count, 20) {
            let element = query.element(boundBy: index)
            if element.exists, element.isEnabled, element.isHittable { return element }
        }
        return nil
    }

    @MainActor
    private func attachFilePickerState(_ app: XCUIApplication, name: String) {
        attachText(app.debugDescription, name: "\(name)-hierarchy")
        attachScreenshot(from: app, name: name)
    }
}
