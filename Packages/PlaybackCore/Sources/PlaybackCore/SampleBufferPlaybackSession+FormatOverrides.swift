@preconcurrency import AVFoundation
import Foundation
import OSLog

extension SampleBufferPlaybackSession {
    private struct FormatOverrideTriple: Equatable {
        let stereoLayout: VideoStereoLayout?
        let projection: VideoProjectionOverride?
        let dynamicRange: VideoDynamicRangeOverride?
    }

    private struct OverrideChange<Value> {
        let previous: Value
        let revision: UInt64
        let awaitsSample: Bool
    }

    private func performFormatOverride<Value: Equatable>(
        target: Value,
        eventPrefix: String,
        baseDetails: [String: String],
        rebuildsRendererInput: Bool,
        unavailableError: @autoclosure () -> Error,
        timedOutError: @escaping () -> Error,
        readCurrent: () -> Value,
        writeValue: (Value) -> Void,
        matches: @escaping (Value, VideoFormatSignalingSummary, VideoFormatSignalingSummary?) -> Bool
    ) async throws -> UInt64 {
        guard !isClosed else { throw PlaybackControlError.mediaSessionClosed }
        if deliveryQueue.sync(execute: readCurrent) == target {
            let state = deliveryQueue.sync { (hasRequestedVideoData, formatRevision) }
            guard state.0 else { return state.1 }
            return try await waitForOverride(minimumRevision: state.1, timedOutError: timedOutError) { signaling, source in
                matches(target, signaling, source)
            }
        }
        if deliveryQueue.sync(execute: { hasRequestedVideoData }), videoProviderHasEnded {
            throw unavailableError()
        }

        let boundaryTime = rebuildsRendererInput ? currentTime() : .zero
        let boundaryStartsPaused = rebuildsRendererInput ? currentRate() == 0 : false
        let change = applyOverrideChange(
            target,
            resumesExistingDelivery: !rebuildsRendererInput,
            readCurrent: readCurrent,
            writeValue: writeValue
        )
        emit(.rendererInputCoordination, "\(eventPrefix).started", baseDetails.merging(["formatRevision": String(change.revision)]) { _, new in new })
        guard change.awaitsSample else {
            emit(.rendererInputCoordination, "\(eventPrefix).completed", baseDetails.merging([
                "formatRevision": String(change.revision),
                "boundary": "beforeFirstSample"
            ]) { _, new in new })
            return change.revision
        }

        let effectiveRevision: UInt64
        do {
            if rebuildsRendererInput {
                try await rebuildRendererInputForFormatOverride(at: boundaryTime, startsPaused: boundaryStartsPaused, revision: change.revision)
            }
            effectiveRevision = try await waitForOverride(minimumRevision: change.revision, timedOutError: timedOutError) { signaling, source in
                matches(target, signaling, source)
            }
        } catch {
            if error is CancellationError || Task.isCancelled {
                emit(.rendererInputCoordination, "\(eventPrefix).cancelled", outcome: .terminatedByCleanup, baseDetails)
                throw error
            }
            let rollback = applyOverrideChange(
                change.previous,
                resumesExistingDelivery: !rebuildsRendererInput,
                readCurrent: readCurrent,
                writeValue: writeValue
            )
            var rollbackState = "restoredBeforeFirstSample"
            if rollback.awaitsSample {
                do {
                    if rebuildsRendererInput {
                        try await rebuildRendererInputForFormatOverride(at: currentTime(), startsPaused: currentRate() == 0, revision: rollback.revision)
                    }
                    _ = try await waitForOverride(minimumRevision: rollback.revision, timedOutError: timedOutError) { signaling, source in
                        matches(change.previous, signaling, source)
                    }
                    rollbackState = "restored"
                } catch {
                    rollbackState = "failed"
                }
            }
            emit(.rendererInputCoordination, "\(eventPrefix).failed", outcome: .failed, baseDetails.merging([
                "rollback": rollbackState,
                "error": error.localizedDescription
            ]) { _, new in new })
            throw error
        }

        emit(.rendererInputCoordination, "\(eventPrefix).completed", baseDetails.merging(["formatRevision": String(effectiveRevision)]) { _, new in new })
        return effectiveRevision
    }

    private func applyOverrideChange<Value>(
        _ value: Value,
        resumesExistingDelivery: Bool,
        readCurrent: () -> Value,
        writeValue: (Value) -> Void
    ) -> OverrideChange<Value> {
        stopVideoDelivery()
        let result: (OverrideChange<Value>, Bool) = deliveryQueue.sync {
            let providerResetIsInFlight = isResetting
            let previous = readCurrent()
            writeValue(value)
            if diagnostics.enqueuedSampleCount > 0 { formatRevision += 1 }
            didRecordFormat = false
            let awaitsSample = hasRequestedVideoData && !videoProviderHasEnded && !isClosed && !isVideoRendererFailed
            return (OverrideChange(previous: previous, revision: formatRevision, awaitsSample: awaitsSample), awaitsSample && !providerResetIsInFlight)
        }
        if result.1 && resumesExistingDelivery { startVideoDelivery() }
        return result.0
    }

    private func rebuildRendererInputForFormatOverride(at time: CMTime, startsPaused: Bool, revision: UInt64) async throws {
        emit(.rendererInputCoordination, "rendererInput.formatBoundary.started", [
            "formatRevision": String(revision),
            "targetSeconds": String(time.seconds),
            "rendererIdentity": PlaybackTrace.identity(renderer)
        ])
        try await seek(to: time, startsPaused: startsPaused, removingDisplayedImage: false)
        emit(.rendererInputCoordination, "rendererInput.formatBoundary.completed", [
            "formatRevision": String(revision),
            "streamEpoch": String(streamEpoch),
            "rendererIdentity": PlaybackTrace.identity(renderer)
        ])
    }

    private func waitForOverride(
        minimumRevision: UInt64,
        timedOutError: () -> Error,
        matches: (VideoFormatSignalingSummary, VideoFormatSignalingSummary?) -> Bool
    ) async throws -> UInt64 {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let snapshot = debugStore.snapshot()
            if let sample = snapshot.lastVideoSample,
               let input = snapshot.lastAcceptedRendererInput,
               sample.formatRevision >= minimumRevision,
               input.formatRevision == sample.formatRevision,
               input.sourceEventID == sample.sourceEventID,
               input.outcome == .accepted,
               let rendererSignaling = input.formatSignaling,
               matches(rendererSignaling, snapshot.providerOpen?.formatSignaling) {
                return sample.formatRevision
            }
            if isClosed { throw CancellationError() }
            if videoProviderHasEnded || isVideoRendererFailed { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw timedOutError()
    }

    @discardableResult
    func setFormatOverrides(
        stereoLayout: VideoStereoLayout?,
        projection: VideoProjectionOverride?,
        dynamicRange: VideoDynamicRangeOverride? = nil
    ) async throws -> UInt64 {
        let target = FormatOverrideTriple(stereoLayout: stereoLayout, projection: projection, dynamicRange: dynamicRange)
        return try await performFormatOverride(
            target: target,
            eventPrefix: "control.formatOverrides",
            baseDetails: [
                "stereoLayout": stereoLayout?.rawValue ?? "source",
                "projection": projection?.diagnosticLabel ?? "source",
                "dynamicRange": dynamicRange?.rawValue ?? "source"
            ],
            rebuildsRendererInput: true,
            unavailableError: CorePlaybackError.formatOverridesUnavailable(stereoLayout, projection),
            timedOutError: { CorePlaybackError.formatOverridesTimedOut(stereoLayout, projection) },
            readCurrent: { FormatOverrideTriple(stereoLayout: self.stereoLayoutOverride, projection: self.projectionOverride, dynamicRange: self.dynamicRangeOverride) },
            writeValue: {
                self.stereoLayoutOverride = $0.stereoLayout
                self.projectionOverride = $0.projection
                self.dynamicRangeOverride = $0.dynamicRange
            },
            matches: { value, signaling, source in
                self.stereoLayout(value.stereoLayout, matches: signaling.viewPackingKind.value, source: source?.viewPackingKind.value)
                    && self.projectionOverride(value.projection, matches: signaling.projectionKind.value, source: source?.projectionKind.value)
                    && self.dynamicRangeOverride(value.dynamicRange, matches: signaling, source: source)
            }
        )
    }

    @discardableResult
    func setStereoLayout(_ layout: VideoStereoLayout) async throws -> UInt64 {
        try await setStereoLayoutOverride(layout)
    }

    @discardableResult
    func clearStereoLayoutOverride() async throws -> UInt64 {
        try await setStereoLayoutOverride(nil)
    }

    func setStereoLayoutOverride(_ layout: VideoStereoLayout?) async throws -> UInt64 {
        try await performFormatOverride(
            target: layout,
            eventPrefix: "control.stereo",
            baseDetails: ["layout": layout?.rawValue ?? "source"],
            rebuildsRendererInput: false,
            unavailableError: CorePlaybackError.stereoOverrideUnavailable(layout),
            timedOutError: { CorePlaybackError.stereoOverrideTimedOut(layout) },
            readCurrent: { self.stereoLayoutOverride },
            writeValue: { self.stereoLayoutOverride = $0 },
            matches: { value, signaling, source in
                self.stereoLayout(value, matches: signaling.viewPackingKind.value, source: source?.viewPackingKind.value)
            }
        )
    }

    @discardableResult
    func setProjectionOverride(_ projection: VideoProjectionOverride) async throws -> UInt64 {
        try await setProjectionOverrideValue(projection)
    }

    @discardableResult
    func clearProjectionOverride() async throws -> UInt64 {
        try await setProjectionOverrideValue(nil)
    }

    func setProjectionOverrideValue(_ projection: VideoProjectionOverride?) async throws -> UInt64 {
        try await performFormatOverride(
            target: projection,
            eventPrefix: "control.projection",
            baseDetails: ["projection": projection?.diagnosticLabel ?? "source"],
            rebuildsRendererInput: false,
            unavailableError: CorePlaybackError.projectionOverrideUnavailable(projection),
            timedOutError: { CorePlaybackError.projectionOverrideTimedOut(projection) },
            readCurrent: { self.projectionOverride },
            writeValue: { self.projectionOverride = $0 },
            matches: { value, signaling, source in
                self.projectionOverride(value, matches: signaling.projectionKind.value, source: source?.projectionKind.value)
            }
        )
    }

    private func acceptedVideoSampleSignaling(in snapshot: PlaybackDebugSnapshotV1) -> VideoFormatSignalingSummary? {
        guard let sample = snapshot.lastVideoSample,
              let input = snapshot.lastAcceptedRendererInput,
              input.sourceEventID == sample.sourceEventID,
              input.formatRevision == sample.formatRevision,
              input.outcome == .accepted else { return nil }
        return sample.formatSignaling
    }

    public var effectiveStereoLayout: VideoStereoLayout {
        let snapshot = debugStore.snapshot()
        if let signaling = acceptedVideoSampleSignaling(in: snapshot) {
            return Self.stereoLayout(forViewPackingKind: signaling.viewPackingKind.value)
        }
        if let explicit = deliveryQueue.sync(execute: { stereoLayoutOverride }) { return explicit }
        return Self.stereoLayout(forViewPackingKind: snapshot.providerOpen?.formatSignaling.viewPackingKind.value)
    }

    public var effectiveProjectionKind: String? {
        let snapshot = debugStore.snapshot()
        if let signaling = acceptedVideoSampleSignaling(in: snapshot) {
            return signaling.projectionKind.value
        }
        if let projection = deliveryQueue.sync(execute: { projectionOverride }) {
            return Self.projectionKind(for: projection)
        }
        return snapshot.providerOpen?.formatSignaling.projectionKind.value
    }

    private func dynamicRangeOverride(
        _ override: VideoDynamicRangeOverride?,
        matches signaling: VideoFormatSignalingSummary,
        source: VideoFormatSignalingSummary?
    ) -> Bool {
        switch override {
        case .dolbyVisionFallback:
            signaling.dvcC.availability == .none && signaling.dvvC.availability == .none
        case nil:
            signaling.dvcC.value == source?.dvcC.value && signaling.dvvC.value == source?.dvvC.value
        }
    }

    private func stereoLayout(_ layout: VideoStereoLayout?, matches viewPackingKind: String?, source: String?) -> Bool {
        guard let layout else {
            return Self.normalizedFormatToken(viewPackingKind) == Self.normalizedFormatToken(source)
        }
        switch layout {
        case .mono: return viewPackingKind == nil
        case .sideBySide: return Self.normalizedFormatToken(viewPackingKind).contains("sidebyside")
        case .overUnder: return Self.normalizedFormatToken(viewPackingKind).contains("overunder")
        }
    }

    private func projectionOverride(_ projection: VideoProjectionOverride?, matches projectionKind: String?, source sourceProjectionKind: String?) -> Bool {
        let normalized = Self.normalizedFormatToken(projectionKind)
        switch projection {
        case .rectilinear: return normalized.contains("rectilinear")
        case .equirectangular, .customEquirectangular:
            return normalized.contains("equirectangular") && !normalized.contains("halfequirectangular")
        case .halfEquirectangular: return normalized.contains("halfequirectangular")
        case nil: return normalized == Self.normalizedFormatToken(sourceProjectionKind)
        }
    }

    static func stereoLayout(forViewPackingKind value: String?) -> VideoStereoLayout {
        let normalized = normalizedFormatToken(value)
        if normalized.contains("sidebyside") { return .sideBySide }
        if normalized.contains("overunder") || normalized.contains("topbottom") { return .overUnder }
        return .mono
    }

    static func projectionKind(for projection: VideoProjectionOverride) -> String {
        switch projection {
        case .rectilinear: kCMFormatDescriptionProjectionKind_Rectilinear as String
        case .equirectangular, .customEquirectangular: kCMFormatDescriptionProjectionKind_Equirectangular as String
        case .halfEquirectangular: kCMFormatDescriptionProjectionKind_HalfEquirectangular as String
        }
    }

    private static func normalizedFormatToken(_ value: String?) -> String {
        (value ?? "").lowercased().filter { $0.isLetter || $0.isNumber }
    }
}
