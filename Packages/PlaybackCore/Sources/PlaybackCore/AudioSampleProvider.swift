@preconcurrency import AVFoundation
import Foundation
import OSLog
import PlaybackFFmpegBridge
import Synchronization

public struct PlaybackAudioTrack: Identifiable, Sendable, Equatable, Codable {
    public let streamIndex: Int
    public let codecName: String
    public let sampleRate: Int
    public let channelCount: Int
    public let language: String?
    public let title: String?

    public var id: Int { streamIndex }
    public var label: String {
        let name = title ?? language.flatMap(PlaybackLanguageName.display) ?? "Track \(streamIndex)"
        return "\(name) · \(codecName) · \(channelCount)ch"
    }
}

struct AudioSampleProviderInfo: Sendable, Equatable {
    var providerKind: String
    var streamIndex: Int
    var codecName: String
    var sampleRate: Int
    var channelCount: Int
}

typealias SendableAudioSampleBuffer = SendableSampleBuffer
typealias FFmpegAudioReadOutcome = FFmpegVideoReadOutcome

struct FFmpegAudioReaderHandle: FFmpegReaderPointerHandle, @unchecked Sendable {
    let pointer: OpaquePointer
}

protocol FFmpegAudioReaderOperations: Sendable {
    func allocate() -> FFmpegAudioReaderHandle?
    func open(_ reader: FFmpegAudioReaderHandle, source: String, startSeconds: Double, streamIndex: Int?) throws -> AudioSampleProviderInfo
    func copyNextSample(from reader: FFmpegAudioReaderHandle) throws -> FFmpegAudioReadOutcome
    func cancel(_ reader: FFmpegAudioReaderHandle)
    func destroy(_ reader: FFmpegAudioReaderHandle)
}

struct SystemFFmpegAudioReaderOperations: FFmpegAudioReaderOperations {
    private let sourceReadMeter: PlaybackSourceReadMeter
    private let demuxSession: FFmpegDemuxSession?

    init(sourceReadMeter: PlaybackSourceReadMeter = PlaybackSourceReadMeter(), demuxSession: FFmpegDemuxSession? = nil) {
        self.sourceReadMeter = sourceReadMeter
        self.demuxSession = demuxSession
    }

    func allocate() -> FFmpegAudioReaderHandle? {
        PBFFmpegAudioReaderAllocate().map(FFmpegAudioReaderHandle.init(pointer:))
    }

    func open(_ reader: FFmpegAudioReaderHandle, source: String, startSeconds: Double, streamIndex: Int?) throws -> AudioSampleProviderInfo {
        PBFFmpegAudioReaderSetSourceReadMonitor(reader.pointer, sourceReadMeter.bridgeMonitor)
        var error = [CChar](repeating: 0, count: 512)
        let opened = if let demuxSession {
            try demuxSession.withSource(argument: source) {
                PBFFmpegAudioReaderOpenWithDemuxSource(reader.pointer, $0, Int32(streamIndex ?? -1), startSeconds, &error, error.count)
            }
        } else {
            source.withCString { PBFFmpegAudioReaderOpen(reader.pointer, $0, startSeconds, Int32(streamIndex ?? -1), &error, error.count) }
        }
        guard opened else {
            let message = ffmpegErrorMessage(error)
            if message == "The selected source has no audio stream" { throw AudioSampleProviderError.noAudioStream }
            throw AudioSampleProviderError.open(message)
        }
        let ptr = reader.pointer
        return AudioSampleProviderInfo(
            providerKind: PBFFmpegAudioReaderOutputsPCM(ptr) ? "FFmpegDecodedPCM" : "FFmpegCompressedAudio",
            streamIndex: Int(PBFFmpegAudioReaderGetStreamIndex(ptr)),
            codecName: String(cString: PBFFmpegAudioReaderGetCodecName(ptr)),
            sampleRate: Int(PBFFmpegAudioReaderGetSampleRate(ptr)),
            channelCount: Int(PBFFmpegAudioReaderGetChannelCount(ptr))
        )
    }

    func copyNextSample(from reader: FFmpegAudioReaderHandle) throws -> FFmpegAudioReadOutcome {
        var sample: Unmanaged<CMSampleBuffer>?
        var metadata = PBFFmpegAudioSampleMetadata()
        var error = [CChar](repeating: 0, count: 512)
        switch PBFFmpegAudioReaderCopyNextSample(reader.pointer, &sample, &metadata, &error, error.count) {
        case PBFFmpegReadResultSample:
            guard let sample = sample?.takeRetainedValue() else { return .end }
            attachFFmpegAudioDiagnosticMetadata(metadata, to: sample)
            return .sample(SendableAudioSampleBuffer(value: sample))
        case PBFFmpegReadResultEnd: return .end
        case PBFFmpegReadResultCancelled: return .cancelled
        default:
            let message = ffmpegErrorMessage(error)
            if let failure = PlaybackProviderError(bridgeCause: PBFFmpegAudioReaderGetLastActiveFailureCause(reader.pointer), message: message) {
                throw failure
            }
            throw AudioSampleProviderError.read(message)
        }
    }

    func cancel(_ reader: FFmpegAudioReaderHandle) { PBFFmpegAudioReaderCancel(reader.pointer) }
    func destroy(_ reader: FFmpegAudioReaderHandle) { PBFFmpegAudioReaderDestroy(reader.pointer) }
}

protocol AudioSampleProvider: AnyObject {
    var info: AudioSampleProviderInfo? { get }
    func probeTracks(in url: URL, asset: PlaybackAsset?) async throws -> [PlaybackAudioTrack]
    func tracks(in url: URL, asset: PlaybackAsset?, description: PlaybackSourceDescription?) async throws -> [PlaybackAudioTrack]
    func prepare(url: URL, asset: PlaybackAsset?, startTime: CMTime, streamIndex: Int?) async throws
    func copyNextSample() async throws -> CMSampleBuffer?
    func cancel()
    func setPlaybackStartThreshold(_ seconds: Double?)
}

extension AudioSampleProvider {
    func setPlaybackStartThreshold(_ seconds: Double?) {}
    func tracks(in url: URL, asset: PlaybackAsset?, description: PlaybackSourceDescription?) async throws -> [PlaybackAudioTrack] {
        try await probeTracks(in: url, asset: asset)
    }
}

final class NoAudioSampleProvider: AudioSampleProvider {
    var info: AudioSampleProviderInfo? { nil }
    func probeTracks(in url: URL, asset: PlaybackAsset?) async throws -> [PlaybackAudioTrack] { [] }
    func prepare(url: URL, asset: PlaybackAsset?, startTime: CMTime, streamIndex: Int?) async throws { throw AudioSampleProviderError.noAudioStream }
    func copyNextSample() async throws -> CMSampleBuffer? { nil }
    func cancel() {}
    func setPlaybackStartThreshold(_ seconds: Double?) {}
}

final class FFmpegAudioSampleProvider: AudioSampleProvider, @unchecked Sendable {
    private let logger = Logger(subsystem: "com.xiongzhipeng.PlaybackCore", category: "Playback")
    var info: AudioSampleProviderInfo? { managed.info }

    private let demuxSession: FFmpegDemuxSession?
    private let operations: any FFmpegAudioReaderOperations
    private let informationLoader: SystemMediaSourceInformationLoader
    private let managed: FFmpegManagedReader<FFmpegAudioReaderHandle, AudioSampleProviderInfo?>
    private let stallLock = NSLock()
    private let pendingReadStartNanos = Atomic<UInt64>(0)
    private var lastStallReportNanos: UInt64 = 0
    private var stallTimer: DispatchSourceTimer?
    private var playbackStartThreshold: Double?

    init(
        sourceReadMeter: PlaybackSourceReadMeter = PlaybackSourceReadMeter(),
        demuxSession: FFmpegDemuxSession? = nil,
        operations: (any FFmpegAudioReaderOperations)? = nil,
        readerQueue: DispatchQueue = DispatchQueue(label: "com.enchron.playbackcore.ffmpeg-audio-reader", qos: .userInitiated)
    ) {
        self.demuxSession = demuxSession
        self.informationLoader = SystemMediaSourceInformationLoader(sourceReadMeter: sourceReadMeter, demuxSession: demuxSession)
        let resolvedOps = operations ?? SystemFFmpegAudioReaderOperations(sourceReadMeter: sourceReadMeter, demuxSession: demuxSession)
        self.operations = resolvedOps
        self.managed = FFmpegManagedReader(
            initialInfo: nil,
            emptyInfo: { nil },
            demuxSession: demuxSession,
            queue: readerQueue,
            cancelHandle: { resolvedOps.cancel($0) },
            destroyHandle: { resolvedOps.destroy($0) }
        )
    }

    private func ensureStallTimerRunning() {
        stallLock.withLock {
            guard stallTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(
                queue: DispatchQueue.global(qos: .utility)
            )
            timer.schedule(
                deadline: .now() + .seconds(1),
                repeating: .seconds(1),
                leeway: .milliseconds(200)
            )
            timer.setEventHandler { [weak self] in
                self?.reportReadStallIfNeeded()
            }
            timer.resume()
            stallTimer = timer
        }
    }

    private func stopStallTimer() {
        pendingReadStartNanos.store(0, ordering: .relaxed)
        let timer = stallLock.withLock { () -> DispatchSourceTimer? in
            let active = stallTimer
            stallTimer = nil
            lastStallReportNanos = 0
            return active
        }
        timer?.cancel()
    }

    private func beginReadWatch() {
        pendingReadStartNanos.store(DispatchTime.now().uptimeNanoseconds, ordering: .relaxed)
    }

    private func endReadWatch() {
        pendingReadStartNanos.store(0, ordering: .relaxed)
    }

    private func reportReadStallIfNeeded() {
        let started = pendingReadStartNanos.load(ordering: .relaxed)
        guard started != 0 else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now >= started, now - started >= 2_000_000_000 else { return }
        let shouldReport = stallLock.withLock { () -> Bool in
            if lastStallReportNanos != 0 && now >= lastStallReportNanos && now - lastStallReportNanos < 2_000_000_000 {
                return false
            }
            lastStallReportNanos = now
            return true
        }
        guard shouldReport else { return }
        let info = self.info
        let streamIndex = info?.streamIndex ?? -1
        let queued = demuxSession?.queuedPacketCount(streamIndex: streamIndex) ?? -1
        let elapsed = String(format: "%.1f", Double(now - started) / 1_000_000_000.0)
        let summary = "audio.read.stall seconds=\(elapsed) codec=\(info?.codecName ?? "unknown") channels=\(info?.channelCount ?? 0) index=\(streamIndex) queued=\(queued)"
        logger.info("\(summary, privacy: .public)")
    }

    func prepare(url: URL, asset: PlaybackAsset?, startTime: CMTime, streamIndex: Int?) async throws {
        ensureStallTimerRunning()
        let source = FFmpegSourceLocator.argument(for: url)
        _ = try await managed.prepare(
            allocate: { [operations] in operations.allocate() },
            allocationError: { AudioSampleProviderError.open("Unable to allocate FFmpeg audio reader") },
            open: { [operations] newReader in
                let newInfo = try operations.open(newReader, source: source, startSeconds: startTime.seconds, streamIndex: streamIndex)
                return (newInfo, ())
            },
            onAccepted: { [logger] _, epoch, _ in
                logger.info("audio.reader.bind epoch=\(epoch.map(String.init) ?? "none", privacy: .public)")
            }
        )
    }

    func setPlaybackStartThreshold(_ seconds: Double?) {
        managed.lock.withLock { playbackStartThreshold = seconds }
        logger.info("audio.read.threshold seconds=\(seconds.map { String(format: "%.3f", $0) } ?? "none", privacy: .public)")
    }

    func copyNextSample() async throws -> CMSampleBuffer? {
        var dropped = 0
        while true {
            guard let sample = try await readNextSampleOnce() else { return nil }
            guard let threshold = managed.lock.withLock({ playbackStartThreshold }) else { return sample }
            let start = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            let duration = CMSampleBufferGetDuration(sample).seconds
            let end = duration.isFinite ? start + duration : start
            if end <= threshold {
                dropped += 1
                continue
            }
            managed.lock.withLock { playbackStartThreshold = nil }
            logger.info("audio.read.thresholdCleared dropped=\(dropped) pts=\(String(format: "%.3f", start), privacy: .public)")
            return sample
        }
    }

    private func readNextSampleOnce() async throws -> CMSampleBuffer? {
        let outcome = try await managed.read(
            staleEpochError: { [logger] bound, current in
                let message = "source epoch moved from \(bound) to \(current)"
                logger.error("audio.read.staleEpoch \(message, privacy: .public)")
                return AudioSampleProviderError.read(message)
            },
            isCancelledOutcome: { if case .cancelled = $0 { return true }; return false },
            beforeRead: { [self] in beginReadWatch() },
            afterRead: { [self] in endReadWatch() },
            copyNext: { [operations] in try operations.copyNextSample(from: $0) }
        )
        switch outcome {
        case .sample(let sample): return sample.value
        case .end, nil: return nil
        case .cancelled: throw CancellationError()
        }
    }

    func cancel() {
        stopStallTimer()
        managed.cancel()
    }
    deinit { cancel() }

    func probeTracks(in url: URL, asset: PlaybackAsset?) async throws -> [PlaybackAudioTrack] {
        (try? await informationLoader.load(from: url))?.playbackAudioTracks ?? []
    }

    func tracks(in url: URL, asset: PlaybackAsset?, description: PlaybackSourceDescription?) async throws -> [PlaybackAudioTrack] {
        if let description { return description.audioTracks }
        return try await probeTracks(in: url, asset: asset)
    }
}

enum FFmpegAudioMetadataCodec {
    static let attachmentKey: CFString = "com.enchron.playbackcore.ffmpegAudioMetadata" as CFString

    static func encode(_ metadata: PBFFmpegAudioSampleMetadata) -> CFData {
        var value = metadata
        return withUnsafeBytes(of: &value) { bytes in
            CFDataCreate(kCFAllocatorDefault, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
        }
    }

    static func decode(_ attachment: CFTypeRef?) -> PBFFmpegAudioSampleMetadata? {
        guard let data = attachment as? Data,
              data.count == MemoryLayout<PBFFmpegAudioSampleMetadata>.size else {
            return nil
        }
        return data.withUnsafeBytes { bytes in
            bytes.loadUnaligned(as: PBFFmpegAudioSampleMetadata.self)
        }
    }

    static func decodeAttachment(from sample: CMSampleBuffer) -> PBFFmpegAudioSampleMetadata? {
        decode(
            CMGetAttachment(
                sample,
                key: attachmentKey,
                attachmentModeOut: nil
            )
        )
    }

    static func cookieSourceLabel(for metadata: PBFFmpegAudioSampleMetadata) -> String {
        switch metadata.cookieSource {
        case PBFFmpegAudioCookieSourceExtradata: "extradata"
        case PBFFmpegAudioCookieSourceSynthesized: "synthesized"
        case PBFFmpegAudioCookieSourceFilterOutput: "filterOutput"
        default: "unavailable"
        }
    }
}

private func attachFFmpegAudioDiagnosticMetadata(_ metadata: PBFFmpegAudioSampleMetadata, to sample: CMSampleBuffer) {
    CMSetAttachment(
        sample,
        key: FFmpegAudioMetadataCodec.attachmentKey,
        value: FFmpegAudioMetadataCodec.encode(metadata),
        attachmentMode: kCMAttachmentMode_ShouldNotPropagate
    )
}

enum AudioSampleProviderError: LocalizedError {
    case noAudioStream
    case open(String)
    case read(String)

    var errorDescription: String? {
        switch self {
        case .noAudioStream: "The selected source has no audio stream"
        case .open(let message): "Audio open failed: \(message)"
        case .read(let message): "Audio read failed: \(message)"
        }
    }
}
