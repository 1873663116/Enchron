@preconcurrency import AVFoundation
import Foundation
import OSLog
import PlaybackFFmpegBridge

enum FFmpegSourceLocator {
    static func argument(for url: URL) -> String { url.isFileURL ? url.path : url.absoluteString }
}

protocol FFmpegReaderPointerHandle: Sendable {
    var pointer: OpaquePointer { get }
}

final class FFmpegManagedReader<Handle: FFmpegReaderPointerHandle, Info: Sendable>: @unchecked Sendable {
    let lock = NSLock()
    let queue: DispatchQueue
    let demuxSession: FFmpegDemuxSession?
    private let cancelHandle: @Sendable (Handle) -> Void
    private let destroyHandle: @Sendable (Handle) -> Void
    private let emptyInfo: @Sendable () -> Info
    var storedInfo: Info
    private var reader: Handle?
    private var boundEpoch: UInt64?
    private var generation: UInt64 = 0

    var info: Info { lock.withLock { storedInfo } }

    init(
        initialInfo: Info,
        emptyInfo: @escaping @Sendable () -> Info,
        demuxSession: FFmpegDemuxSession?,
        queue: DispatchQueue,
        cancelHandle: @escaping @Sendable (Handle) -> Void,
        destroyHandle: @escaping @Sendable (Handle) -> Void
    ) {
        self.storedInfo = initialInfo
        self.emptyInfo = emptyInfo
        self.demuxSession = demuxSession
        self.queue = queue
        self.cancelHandle = cancelHandle
        self.destroyHandle = destroyHandle
    }

    func prepare<ResultValue: Sendable>(
        allocate: @escaping @Sendable () -> Handle?,
        allocationError: @escaping @Sendable () -> any Error,
        onEnter: (@Sendable (UInt64) -> Void)? = nil,
        open: @escaping @Sendable (Handle) throws -> (info: Info, result: ResultValue),
        onAccepted: @escaping @Sendable (Handle, UInt64?, ResultValue) -> Void,
        onCancelReset: (@Sendable () -> Void)? = nil
    ) async throws -> (generation: UInt64, result: ResultValue) {
        cancel(onReset: onCancelReset)
        let operationGeneration = lock.withLock { generation }
        let value = try await withTaskCancellationHandler {
            let result = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ResultValue, any Error>) in
                queue.async { [self] in
                    onEnter?(operationGeneration)
                    guard isCurrent(operationGeneration) else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    guard let newReader = allocate() else {
                        continuation.resume(throwing: isCurrent(operationGeneration) ? allocationError() : CancellationError())
                        return
                    }
                    let installed = lock.withLock { () -> Bool in
                        guard generation == operationGeneration, reader == nil else { return false }
                        reader = newReader
                        return true
                    }
                    guard installed else {
                        destroyHandle(newReader)
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        let opened = try open(newReader)
                        let epoch = demuxSession?.currentEpoch()
                        let accepted = lock.withLock { () -> Bool in
                            guard generation == operationGeneration, reader?.pointer == newReader.pointer else { return false }
                            storedInfo = opened.info
                            boundEpoch = epoch
                            onAccepted(newReader, epoch, opened.result)
                            return true
                        }
                        guard accepted else {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        continuation.resume(returning: opened.result)
                    } catch {
                        let removed = lock.withLock { () -> Bool in
                            guard generation == operationGeneration, reader?.pointer == newReader.pointer else { return false }
                            reader = nil
                            return true
                        }
                        guard removed else {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        destroyHandle(newReader)
                        continuation.resume(throwing: error)
                    }
                }
            }
            try Task.checkCancellation()
            return result
        } onCancel: { [weak self] in
            self?.cancel(generation: operationGeneration, onReset: onCancelReset)
        }
        return (operationGeneration, value)
    }

    func read<Outcome: Sendable>(
        staleEpochError: (UInt64, UInt64) -> any Error,
        isCancelledOutcome: @escaping @Sendable (Outcome) -> Bool,
        beforeRead: (@Sendable () -> Void)? = nil,
        afterRead: (@Sendable () -> Void)? = nil,
        onEnter: (@Sendable (UInt64) -> Void)? = nil,
        onExit: (@Sendable () -> Void)? = nil,
        copyNext: @escaping @Sendable (Handle) throws -> Outcome,
        onCancelReset: (@Sendable () -> Void)? = nil
    ) async throws -> Outcome? {
        let bound = lock.withLock { boundEpoch }
        if let bound, let current = demuxSession?.currentEpoch(), current != bound {
            throw staleEpochError(bound, current)
        }
        guard let operation = lock.withLock({ reader.map { ($0, generation) } }) else { return nil }
        beforeRead?()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    guard isCurrent(operation.1, reader: operation.0) else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    defer { afterRead?() }
                    do {
                        onEnter?(operation.1)
                        let outcome = try copyNext(operation.0)
                        onExit?()
                        guard isCurrent(operation.1, reader: operation.0) else {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        if isCancelledOutcome(outcome) {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(returning: outcome)
                        }
                    } catch {
                        guard isCurrent(operation.1, reader: operation.0) else {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: { [weak self] in
            self?.cancel(generation: operation.1, onReset: onCancelReset)
        }
    }

    func mutateIfCurrent(_ expectedGeneration: UInt64, _ mutation: (inout Info) -> Void) -> Bool {
        lock.withLock {
            guard generation == expectedGeneration else { return false }
            mutation(&storedInfo)
            return true
        }
    }

    func cancel(generation expectedGeneration: UInt64? = nil, onReset: (@Sendable () -> Void)? = nil) {
        let cancelledReader: Handle? = lock.withLock {
            if let expectedGeneration, generation != expectedGeneration { return nil }
            generation &+= 1
            let existing = reader
            reader = nil
            storedInfo = emptyInfo()
            onReset?()
            return existing
        }
        guard let cancelledReader else { return }
        cancelHandle(cancelledReader)
        queue.async { [destroyHandle] in destroyHandle(cancelledReader) }
    }

    private func isCurrent(_ expectedGeneration: UInt64, reader expectedReader: Handle? = nil) -> Bool {
        lock.withLock {
            guard generation == expectedGeneration else { return false }
            guard let expectedReader else { return true }
            return reader?.pointer == expectedReader.pointer
        }
    }
}

struct VideoSampleProviderInfo: Sendable {
    var providerKind = "unknown"
    var containerFormat = "unknown"
    var durationSeconds = 0.0
    var nominalFrameRate = 0.0
    var codecName = "unknown"
    var codecTag = "unknown"
    var isMVHEVC = false
    var dimensions = "unknown"
    var colorPrimaries = "unknown"
    var transferFunction = "unknown"
    var yCbCrMatrix = "unknown"
    var range = "unknown"
    var seekability = ObservedStringFact(.unknown)
    var selectedRawTrackMapping = ObservedStringFact(.notExposed)
    var timebase = ObservedStringFact(.notExposed)
    var codecConfigurationSummary = ObservedStringFact(.notExposed)
    var formatSignaling = VideoFormatSignalingSummary(provenance: "providerOpen")
    var trackFormatHasMasteringDisplayMetadata = false
    var trackFormatHasContentLightLevelMetadata = false
}

protocol VideoSampleProvider: AnyObject {
    var info: VideoSampleProviderInfo { get }
    func prepare(url: URL, asset: PlaybackAsset?, sourceInformation: MediaSourceInformation?, startTime: CMTime) async throws
    func start() throws
    func nextEvent() async throws -> VideoSampleProviderEvent
    func cancel()
}

extension VideoSampleProvider {
    func prepare(url: URL, asset: PlaybackAsset?, startTime: CMTime) async throws {
        try await prepare(url: url, asset: asset, sourceInformation: nil, startTime: startTime)
    }
}

enum VideoSampleProviderEvent {
    case sample(CMSampleBuffer)
    case formatChanged
    case flush
    case end
}

struct SendableSampleBuffer: @unchecked Sendable {
    let value: CMSampleBuffer
}

struct SendableVideoFormatDescription: @unchecked Sendable {
    let value: CMVideoFormatDescription
}

struct FFmpegVideoReaderHandle: FFmpegReaderPointerHandle, @unchecked Sendable {
    let pointer: OpaquePointer
}

enum FFmpegVideoReadOutcome: @unchecked Sendable {
    case sample(SendableSampleBuffer)
    case end
    case cancelled
}

protocol FFmpegVideoReaderOperations: Sendable {
    func allocate() -> FFmpegVideoReaderHandle?
    func open(_ reader: FFmpegVideoReaderHandle, source: String, startSeconds: Double) throws -> VideoSampleProviderInfo
    func copyNextSample(from reader: FFmpegVideoReaderHandle) throws -> FFmpegVideoReadOutcome
    func copyCompressedFormatDescription(from reader: FFmpegVideoReaderHandle) -> SendableVideoFormatDescription?
    func copyMediaSourceInformation(from reader: FFmpegVideoReaderHandle) -> MediaSourceInformation?
    func cancel(_ reader: FFmpegVideoReaderHandle)
    func destroy(_ reader: FFmpegVideoReaderHandle)
}

extension FFmpegVideoReaderOperations {
    func copyCompressedFormatDescription(from reader: FFmpegVideoReaderHandle) -> SendableVideoFormatDescription? { nil }
    func copyMediaSourceInformation(from reader: FFmpegVideoReaderHandle) -> MediaSourceInformation? { nil }
}

struct SystemFFmpegVideoReaderOperations: FFmpegVideoReaderOperations {
    private let sourceReadMeter: PlaybackSourceReadMeter
    private let demuxSession: FFmpegDemuxSession?

    init(sourceReadMeter: PlaybackSourceReadMeter = PlaybackSourceReadMeter(), demuxSession: FFmpegDemuxSession? = nil) {
        self.sourceReadMeter = sourceReadMeter
        self.demuxSession = demuxSession
    }

    func allocate() -> FFmpegVideoReaderHandle? {
        PBFFmpegReaderAllocate().map(FFmpegVideoReaderHandle.init(pointer:))
    }

    func open(_ reader: FFmpegVideoReaderHandle, source: String, startSeconds: Double) throws -> VideoSampleProviderInfo {
        PBFFmpegReaderSetSourceReadMonitor(reader.pointer, sourceReadMeter.bridgeMonitor)
        var error = [CChar](repeating: 0, count: 512)
        let opened = if let demuxSession {
            try demuxSession.withSource(argument: source) {
                PBFFmpegReaderOpenWithDemuxSource(reader.pointer, $0, PBFFmpegModeCompressed, &error, error.count)
            }
        } else {
            source.withCString { PBFFmpegReaderOpen(reader.pointer, $0, PBFFmpegModeCompressed, startSeconds, &error, error.count) }
        }
        guard opened else {
            if PBFFmpegReaderOpenFailedWithUnsupportedVideoCodec(reader.pointer) {
                throw PlaybackControlError.unsupportedVideoCodec(codecName: String(cString: PBFFmpegReaderGetCodecName(reader.pointer)))
            }
            throw PlaybackProviderError.ffmpeg(ffmpegErrorMessage(error))
        }
        let ptr = reader.pointer
        let hasHvcC = PBFFmpegReaderFormatHasHvcC(ptr)
        let hasDvcC = PBFFmpegReaderFormatHasDvcC(ptr)
        let hasDvvC = PBFFmpegReaderFormatHasDvvC(ptr)
        let configurationAtoms = [hasHvcC ? "hvcC" : nil, hasDvcC ? "dvcC" : nil, hasDvvC ? "dvvC" : nil].compactMap(\.self)
        let primaries = String(cString: PBFFmpegReaderGetColorPrimaries(ptr))
        let transfer = String(cString: PBFFmpegReaderGetTransferFunction(ptr))
        let matrix = String(cString: PBFFmpegReaderGetYCbCrMatrix(ptr))
        let range = String(cString: PBFFmpegReaderGetColorRange(ptr))
        return VideoSampleProviderInfo(
            providerKind: "FFmpegCompressed",
            containerFormat: String(cString: PBFFmpegReaderGetContainerFormat(ptr)),
            durationSeconds: PBFFmpegReaderGetDurationSeconds(ptr),
            nominalFrameRate: PBFFmpegReaderGetNominalFrameRate(ptr),
            codecName: String(cString: PBFFmpegReaderGetCodecName(ptr)),
            codecTag: String(cString: PBFFmpegReaderGetCodecTag(ptr)),
            isMVHEVC: PBFFmpegReaderIsMVHEVC(ptr),
            dimensions: "\(PBFFmpegReaderGetWidth(ptr))x\(PBFFmpegReaderGetHeight(ptr))",
            colorPrimaries: primaries,
            transferFunction: transfer,
            yCbCrMatrix: matrix,
            range: range,
            seekability: .init(known: "providerRebuild"),
            selectedRawTrackMapping: .init(known: "stream:\(PBFFmpegReaderGetVideoStreamIndex(ptr))"),
            timebase: .init(known: "\(PBFFmpegReaderGetTimeBaseNumerator(ptr))/\(PBFFmpegReaderGetTimeBaseDenominator(ptr))"),
            codecConfigurationSummary: configurationAtoms.isEmpty ? .init(.none) : .init(known: configurationAtoms.joined(separator: ",")),
            formatSignaling: VideoFormatSignalingSummary(
                provenance: "FFmpeg.codecParameters",
                colorPrimaries: ffmpegStringFact(primaries),
                transferFunction: ffmpegStringFact(transfer),
                yCbCrMatrix: ffmpegStringFact(matrix),
                range: ffmpegStringFact(range),
                projectionKind: ffmpegStringFact(String(cString: PBFFmpegReaderGetProjectionKind(ptr))),
                viewPackingKind: ffmpegStringFact(String(cString: PBFFmpegReaderGetViewPackingKind(ptr))),
                hvcC: hasHvcC ? .init(known: true) : .init(.none),
                dvcC: hasDvcC ? .init(known: true) : .init(.none),
                dvvC: hasDvvC ? .init(known: true) : .init(.none)
            )
        )
    }

    func copyNextSample(from reader: FFmpegVideoReaderHandle) throws -> FFmpegVideoReadOutcome {
        var sample: Unmanaged<CMSampleBuffer>?
        var error = [CChar](repeating: 0, count: 512)
        switch PBFFmpegReaderCopyNextSample(reader.pointer, &sample, &error, error.count) {
        case PBFFmpegReadResultSample:
            guard let sample else { return .end }
            return .sample(SendableSampleBuffer(value: sample.takeRetainedValue()))
        case PBFFmpegReadResultEnd: return .end
        case PBFFmpegReadResultCancelled: return .cancelled
        default:
            let message = ffmpegErrorMessage(error)
            throw PlaybackProviderError(bridgeCause: PBFFmpegReaderGetLastActiveFailureCause(reader.pointer), message: message) ?? PlaybackProviderError.ffmpeg(message)
        }
    }

    func copyCompressedFormatDescription(from reader: FFmpegVideoReaderHandle) -> SendableVideoFormatDescription? {
        var format: Unmanaged<CMVideoFormatDescription>?
        guard PBFFmpegVideoFormatDescriptionCreate(reader.pointer, nil, nil, nil, &format) == noErr, let format else { return nil }
        return SendableVideoFormatDescription(value: format.takeRetainedValue())
    }

    func copyMediaSourceInformation(from reader: FFmpegVideoReaderHandle) -> MediaSourceInformation? {
        guard let handle = PBFFmpegReaderCopyMediaSourceInformation(reader.pointer) else { return nil }
        defer { PBFFmpegMediaSourceInformationDestroy(handle) }
        return try? SystemMediaSourceInformationLoader.copy(handle)
    }

    func cancel(_ reader: FFmpegVideoReaderHandle) { PBFFmpegReaderCancel(reader.pointer) }
    func destroy(_ reader: FFmpegVideoReaderHandle) { PBFFmpegReaderDestroy(reader.pointer) }

    private func ffmpegStringFact(_ value: String) -> ObservedStringFact {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty, normalized != "unknown", normalized != "unspecified" else { return .init(.unknown) }
        return .init(known: value)
    }
}

final class FFmpegSampleProvider: VideoSampleProvider, @unchecked Sendable {
    var info: VideoSampleProviderInfo { managed.info }

    private struct CachedSourceFormatProbe {
        let url: URL
        let assetIdentity: ObjectIdentifier?
        let bridgeFormat: CMVideoFormatDescription
        let preservedFormat: CMFormatDescription?
        let appleImmersiveMismatch: Bool
    }

    private let logger = Logger(subsystem: "com.xiongzhipeng.PlaybackCore", category: "Playback")
    private let operations: any FFmpegVideoReaderOperations
    private let managed: FFmpegManagedReader<FFmpegVideoReaderHandle, VideoSampleProviderInfo>
    private let formatSubstitution = VideoSampleFormatOverride()
    private var bridgeFormatDescription: CMVideoFormatDescription?
    private var sourceFormatDescription: CMFormatDescription?
    private var cachedSourceFormatProbe: CachedSourceFormatProbe?

    init(
        sourceReadMeter: PlaybackSourceReadMeter = PlaybackSourceReadMeter(),
        demuxSession: FFmpegDemuxSession? = nil,
        operations: (any FFmpegVideoReaderOperations)? = nil,
        readerQueue: DispatchQueue = DispatchQueue(label: "com.enchron.playbackcore.ffmpeg-video-reader")
    ) {
        let resolvedOps = operations ?? SystemFFmpegVideoReaderOperations(sourceReadMeter: sourceReadMeter, demuxSession: demuxSession)
        self.operations = resolvedOps
        self.managed = FFmpegManagedReader(
            initialInfo: VideoSampleProviderInfo(),
            emptyInfo: { VideoSampleProviderInfo() },
            demuxSession: demuxSession,
            queue: readerQueue,
            cancelHandle: { resolvedOps.cancel($0) },
            destroyHandle: { resolvedOps.destroy($0) }
        )
    }

    private struct VideoOpenPayload: Sendable {
        let bridgeFormat: SendableVideoFormatDescription?
        let sourceInformation: MediaSourceInformation?
    }

    func prepare(
        url: URL,
        asset: PlaybackAsset?,
        sourceInformation suppliedSourceInformation: MediaSourceInformation?,
        startTime: CMTime
    ) async throws {
        let source = FFmpegSourceLocator.argument(for: url)
        let (operationGeneration, payload) = try await managed.prepare(
            allocate: { [operations] in operations.allocate() },
            allocationError: { PlaybackProviderError.ffmpeg("Unable to allocate FFmpeg reader") },
            onEnter: { generation in
                PlaybackTrace.event("provider.prepare.begin host=\(url.host ?? "?") port=\(url.port ?? 0) generation=\(generation)")
                PlaybackTrace.event("provider.prepare.block.enter generation=\(generation)")
            },
            open: { [operations] newReader in
                let newInfo = try operations.open(newReader, source: source, startSeconds: startTime.seconds)
                let bridgeFormat = operations.copyCompressedFormatDescription(from: newReader)
                let sourceInfo = operations.copyMediaSourceInformation(from: newReader)
                return (newInfo, VideoOpenPayload(bridgeFormat: bridgeFormat, sourceInformation: sourceInfo))
            },
            onAccepted: { [self] newReader, epoch, payload in
                bridgeFormatDescription = payload.bridgeFormat?.value
                let epochLabel = epoch.map(String.init) ?? "none"
                let originLabel = String(format: "%.3f", PBFFmpegReaderGetStartSeconds(newReader.pointer))
                let extradataBytes = PBFFmpegReaderGetExtradataSize(newReader.pointer)
                logger.info("video.reader.bind epoch=\(epochLabel, privacy: .public) start=\(originLabel, privacy: .public) extradata=\(extradataBytes)")
            },
            onCancelReset: { [self] in
                bridgeFormatDescription = nil
                sourceFormatDescription = nil
            }
        )

        try await withTaskCancellationHandler {
            let sourceInformation = suppliedSourceInformation ?? payload.sourceInformation
            let (openedInfo, bridgeFormat) = managed.lock.withLock { (managed.storedInfo, bridgeFormatDescription) }
            if Self.shouldConsultAVFoundation(suppliedAsset: asset, sourceInformation: sourceInformation), let bridgeFormat {
                let assetIdentity = asset.map { ObjectIdentifier($0.value) }
                let cachedHit = managed.lock.withLock { () -> CachedSourceFormatProbe? in
                    guard let cached = cachedSourceFormatProbe,
                          cached.url == url,
                          cached.assetIdentity == assetIdentity,
                          CMFormatDescriptionEqual(cached.bridgeFormat, otherFormatDescription: bridgeFormat) else {
                        return nil
                    }
                    return cached
                }
                if let cachedHit {
                    if let preservedFormat = cachedHit.preservedFormat {
                        guard managed.mutateIfCurrent(operationGeneration, { info in
                            self.sourceFormatDescription = preservedFormat
                            info = Self.infoByPreservingSourceFormat(info, sourceFormat: preservedFormat)
                        }) else { throw CancellationError() }
                    } else {
                        if cachedHit.appleImmersiveMismatch { throw PlaybackProviderError.appleImmersivePayloadMismatch }
                        guard managed.mutateIfCurrent(operationGeneration, { info in
                            info = Self.infoByClassifyingDeliveredDescription(info, format: bridgeFormat)
                        }) else { throw CancellationError() }
                    }
                } else {
                    let sourceAsset = asset?.value ?? AVURLAsset(url: url, options: Self.avFoundationAssetOptions(for: sourceInformation))
                    let sourceFormat: CMFormatDescription?
                    do {
                        sourceFormat = try await Self.uniqueSourceVideoFormatDescription(
                            in: sourceAsset,
                            matching: bridgeFormat,
                            allowsSourceOnlyLhvC: openedInfo.isMVHEVC,
                            allowsSameFileHvcCReconstruction: asset == nil && openedInfo.isMVHEVC
                        )
                    } catch {
                        if openedInfo.isMVHEVC { throw error }
                        sourceFormat = nil
                    }
                    let appleImmersiveClassificationFormat: CMFormatDescription?
                    if sourceFormat == nil, asset == nil {
                        do {
                            appleImmersiveClassificationFormat = try await Self.uniqueAppleImmersiveSourceFormatMetadata(in: sourceAsset, matching: bridgeFormat)
                        } catch {
                            if openedInfo.isMVHEVC { throw error }
                            appleImmersiveClassificationFormat = nil
                        }
                    } else {
                        appleImmersiveClassificationFormat = nil
                    }
                    if let sourceFormat {
                        let preservedFormat = try Self.formatByPreservingSourceSignals(sourceFormat, on: bridgeFormat)
                        guard managed.mutateIfCurrent(operationGeneration, { info in
                            self.sourceFormatDescription = preservedFormat
                            self.cachedSourceFormatProbe = CachedSourceFormatProbe(
                                url: url,
                                assetIdentity: assetIdentity,
                                bridgeFormat: bridgeFormat,
                                preservedFormat: preservedFormat,
                                appleImmersiveMismatch: false
                            )
                            info = Self.infoByPreservingSourceFormat(info, sourceFormat: preservedFormat)
                        }) else { throw CancellationError() }
                    } else {
                        let isMismatch = appleImmersiveClassificationFormat != nil
                        managed.lock.withLock {
                            self.cachedSourceFormatProbe = CachedSourceFormatProbe(
                                url: url,
                                assetIdentity: assetIdentity,
                                bridgeFormat: bridgeFormat,
                                preservedFormat: nil,
                                appleImmersiveMismatch: isMismatch
                            )
                        }
                        if isMismatch { throw PlaybackProviderError.appleImmersivePayloadMismatch }
                        guard managed.mutateIfCurrent(operationGeneration, { info in
                            info = Self.infoByClassifyingDeliveredDescription(info, format: bridgeFormat)
                        }) else { throw CancellationError() }
                    }
                }
            }
            try Task.checkCancellation()
        } onCancel: { [weak self] in
            self?.cancel(generation: operationGeneration)
        }
    }

    func start() throws {}

    func nextEvent() async throws -> VideoSampleProviderEvent {
        let outcome = try await managed.read(
            staleEpochError: { [logger] bound, current in
                let message = "source epoch moved from \(bound) to \(current)"
                logger.error("video.read.staleEpoch \(message, privacy: .public)")
                return PlaybackProviderError.ffmpeg(message)
            },
            isCancelledOutcome: { if case .cancelled = $0 { return true }; return false },
            onEnter: { PlaybackTrace.event("provider.read.block.enter generation=\($0)") },
            onExit: { PlaybackTrace.event("provider.read.block.exit") },
            copyNext: { [operations] in try operations.copyNextSample(from: $0) },
            onCancelReset: { [self] in
                bridgeFormatDescription = nil
                sourceFormatDescription = nil
            }
        )
        switch outcome {
        case .sample(let sample):
            let sourceFormat = managed.lock.withLock { sourceFormatDescription }
            guard let sourceFormat else { return .sample(sample.value) }
            return .sample(try formatSubstitution.replacingFormatDescription(of: sample.value, with: sourceFormat))
        case .end, nil: return .end
        case .cancelled: throw CancellationError()
        }
    }

    func cancel() { cancel(generation: nil) }
    deinit { cancel() }

    private func cancel(generation expectedGeneration: UInt64?) {
        managed.cancel(generation: expectedGeneration) { [self] in
            bridgeFormatDescription = nil
            sourceFormatDescription = nil
        }
    }

    private static func uniqueSourceVideoFormatDescription(
        in asset: AVAsset,
        matching bridgeFormat: CMVideoFormatDescription,
        allowsSourceOnlyLhvC: Bool,
        allowsSameFileHvcCReconstruction: Bool
    ) async throws -> CMFormatDescription? {
        var match: CMFormatDescription?
        for track in try await asset.loadTracks(withMediaType: .video) {
            for format in try await track.load(.formatDescriptions) {
                guard sourceVideoFormat(format, matches: bridgeFormat, allowsSourceOnlyLhvC: allowsSourceOnlyLhvC, allowsSameFileHvcCReconstruction: allowsSameFileHvcCReconstruction) else { continue }
                guard match == nil else { return nil }
                match = format
            }
        }
        return match
    }

    private static func shouldConsultAVFoundation(
        suppliedAsset: PlaybackAsset?,
        sourceInformation: MediaSourceInformation?
    ) -> Bool {
        suppliedAsset != nil || sourceInformation?.containerSupportsSourceFormatDescription == true
    }

    private static func uniqueAppleImmersiveSourceFormatMetadata(
        in asset: AVAsset,
        matching bridgeFormat: CMVideoFormatDescription
    ) async throws -> CMFormatDescription? {
        var match: CMFormatDescription?
        for track in try await asset.loadTracks(withMediaType: .video) {
            for format in try await track.load(.formatDescriptions) {
                guard sourceVideoFormatHasSameSubtypeAndDimensions(format, as: bridgeFormat) else { continue }
                let extensions = CMFormatDescriptionGetExtensions(format) as? [String: Any]
                let projection = extensions?[kCMFormatDescriptionExtension_ProjectionKind as String] as? String
                guard projection?.localizedCaseInsensitiveContains("AppleImmersiveVideo") == true else { continue }
                guard match == nil else { return nil }
                match = format
            }
        }
        return match
    }

    static func avFoundationAssetOptions(for sourceInformation: MediaSourceInformation?) -> [String: Any] {
        sourceInformation?.containerSupportsSourceFormatDescription == true ? [AVURLAssetOverrideMIMETypeKey: "video/mp4"] : [:]
    }

    private static func sourceVideoFormat(
        _ sourceFormat: CMVideoFormatDescription,
        matches bridgeFormat: CMVideoFormatDescription,
        allowsSourceOnlyLhvC: Bool,
        allowsSameFileHvcCReconstruction: Bool
    ) -> Bool {
        let sourceDimensions = CMVideoFormatDescriptionGetDimensions(sourceFormat)
        let bridgeDimensions = CMVideoFormatDescriptionGetDimensions(bridgeFormat)
        guard sourceDimensions.width == bridgeDimensions.width, sourceDimensions.height == bridgeDimensions.height else { return false }
        let sourceAtoms = decoderConfigurationAtoms(in: sourceFormat)
        let bridgeAtoms = decoderConfigurationAtoms(in: bridgeFormat)
        for atom in ["avcC", "av1C"] where sourceAtoms[atom] != bridgeAtoms[atom] { return false }
        let hvcCMatches = sourceAtoms["hvcC"] == bridgeAtoms["hvcC"]
        let sameFileMVHEVCReconstruction = allowsSameFileHvcCReconstruction
            && sourceAtoms["hvcC"]?.isEmpty == false
            && bridgeAtoms["hvcC"]?.isEmpty == false
            && sourceAtoms["lhvC"]?.isEmpty == false
            && bridgeAtoms["lhvC"] == nil
        guard hvcCMatches || sameFileMVHEVCReconstruction else { return false }
        let sourceSubtype = CMFormatDescriptionGetMediaSubType(sourceFormat)
        let bridgeSubtype = CMFormatDescriptionGetMediaSubType(bridgeFormat)
        if sourceSubtype != bridgeSubtype {
            return allowsSourceOnlyLhvC
                && sourceSubtype == kCMVideoCodecType_DolbyVisionHEVC
                && bridgeSubtype == kCMVideoCodecType_HEVC
                && sourceAtoms["dvcC"] == nil
                && sourceAtoms["dvvC"] == nil
                && sourceAtoms["lhvC"]?.isEmpty == false
        }
        for atom in ["dvcC", "dvvC"] where sourceAtoms[atom] != bridgeAtoms[atom] { return false }
        if let bridgeLhvC = bridgeAtoms["lhvC"] { return sourceAtoms["lhvC"] == bridgeLhvC }
        return sourceAtoms["lhvC"] == nil || allowsSourceOnlyLhvC
    }

    private static func formatByPreservingSourceSignals(
        _ sourceFormat: CMVideoFormatDescription,
        on bridgeFormat: CMVideoFormatDescription
    ) throws -> CMVideoFormatDescription {
        var preserved: Unmanaged<CMVideoFormatDescription>?
        let status = PBFFmpegVideoFormatDescriptionCreate(nil, sourceFormat, bridgeFormat, nil, &preserved)
        guard status == noErr, let preserved else {
            throw VideoSampleFormatOverrideError.formatDescriptionCreationFailed(status)
        }
        return preserved.takeRetainedValue()
    }

    private static func sourceVideoFormatHasSameSubtypeAndDimensions(
        _ sourceFormat: CMVideoFormatDescription,
        as bridgeFormat: CMVideoFormatDescription
    ) -> Bool {
        let sourceDimensions = CMVideoFormatDescriptionGetDimensions(sourceFormat)
        let bridgeDimensions = CMVideoFormatDescriptionGetDimensions(bridgeFormat)
        return CMFormatDescriptionGetMediaSubType(sourceFormat) == CMFormatDescriptionGetMediaSubType(bridgeFormat)
            && sourceDimensions.width == bridgeDimensions.width
            && sourceDimensions.height == bridgeDimensions.height
    }

    private static func decoderConfigurationAtoms(in format: CMFormatDescription) -> [String: Data] {
        (CMFormatDescriptionGetExtensions(format) as? [String: Any])?[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Data] ?? [:]
    }

    private static func infoByPreservingSourceFormat(_ info: VideoSampleProviderInfo, sourceFormat: CMFormatDescription) -> VideoSampleProviderInfo {
        var updated = info
        let extensions = CMFormatDescriptionGetExtensions(sourceFormat) as? [String: Any] ?? [:]
        let atoms = extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Data] ?? [:]
        updated.isMVHEVC = atoms["lhvC"]?.isEmpty == false
        let configurationAtoms = ["avcC", "hvcC", "lhvC", "dvcC", "dvvC", "av1C"].filter { atoms[$0]?.isEmpty == false }
        if !configurationAtoms.isEmpty {
            updated.codecConfigurationSummary = .init(known: configurationAtoms.joined(separator: ","))
        }
        updated.formatSignaling = VideoFormatSignalingSummary(
            provenance: "AVAssetTrack.sourceFormatDescription",
            colorPrimaries: updated.formatSignaling.colorPrimaries,
            transferFunction: updated.formatSignaling.transferFunction,
            yCbCrMatrix: updated.formatSignaling.yCbCrMatrix,
            range: updated.formatSignaling.range,
            projectionKind: (extensions[kCMFormatDescriptionExtension_ProjectionKind as String] as? String).map { .init(known: $0) } ?? .init(.none),
            viewPackingKind: (extensions[kCMFormatDescriptionExtension_ViewPackingKind as String] as? String).map { .init(known: $0) } ?? .init(.none),
            hasLeftStereoEyeView: (extensions[kCMFormatDescriptionExtension_HasLeftStereoEyeView as String] as? Bool).map { .init(known: $0) } ?? .init(.none),
            hasRightStereoEyeView: (extensions[kCMFormatDescriptionExtension_HasRightStereoEyeView as String] as? Bool).map { .init(known: $0) } ?? .init(.none),
            hvcC: atoms["hvcC"]?.isEmpty == false ? .init(known: true) : .init(.none),
            lhvC: atoms["lhvC"]?.isEmpty == false ? .init(known: true) : .init(.none),
            dvcC: atoms["dvcC"]?.isEmpty == false ? .init(known: true) : .init(.none),
            dvvC: atoms["dvvC"]?.isEmpty == false ? .init(known: true) : .init(.none)
        )
        return updated
    }

    private static func infoByClassifyingDeliveredDescription(_ info: VideoSampleProviderInfo, format: CMFormatDescription) -> VideoSampleProviderInfo {
        var updated = info
        updated.isMVHEVC = decoderConfigurationAtoms(in: format)["lhvC"]?.isEmpty == false
        return updated
    }
}

func ffmpegErrorMessage(_ buffer: [CChar]) -> String {
    let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    return String(decoding: bytes, as: UTF8.self)
}

enum PlaybackProviderError: LocalizedError {
    case noVideoTrack
    case readerDidNotStart
    case readerFailed(String)
    case ffmpeg(String)
    case appleImmersivePayloadMismatch
    case activeFailure(PlaybackCoreActiveFailureCause, String)

    init?(bridgeCause: PBFFmpegActiveFailureCause, message: String) {
        switch bridgeCause {
        case PBFFmpegActiveFailureCauseConnectionInterrupted: self = .activeFailure(.connectionInterrupted, message)
        case PBFFmpegActiveFailureCauseSourceFileMissing: self = .activeFailure(.sourceFileMissing, message)
        case PBFFmpegActiveFailureCauseSourceAccessDenied: self = .activeFailure(.sourceAccessDenied, message)
        case PBFFmpegActiveFailureCauseMediaDataCorrupt: self = .activeFailure(.mediaDataCorrupt, message)
        default: return nil
        }
    }

    var activeFailureCause: PlaybackCoreActiveFailureCause? {
        guard case .activeFailure(let cause, _) = self else { return nil }
        return cause
    }

    var errorDescription: String? {
        switch self {
        case .noVideoTrack: "The selected file has no video track."
        case .readerDidNotStart: "AVAssetReader could not start reading."
        case .readerFailed(let message): "AVAssetReader failed: \(message)"
        case .ffmpeg(let message): "FFmpeg: \(message)"
        case .appleImmersivePayloadMismatch: "Apple Immersive Video payload metadata could not be preserved."
        case .activeFailure(_, let message): "FFmpeg: \(message)"
        }
    }
}
