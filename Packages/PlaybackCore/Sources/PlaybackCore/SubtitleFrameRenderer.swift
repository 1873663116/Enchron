import CoreMedia
import Foundation
import OSLog
import PlaybackFFmpegBridge

public enum PlaybackSubtitleFrameKind: String, Sendable, Equatable {
    case libass
    case bitmap
    case coreText
}

public struct PlaybackSubtitleFrame: Sendable, Equatable {
    public let kind: PlaybackSubtitleFrameKind
    public let canvasWidth: Int
    public let canvasHeight: Int
    public let contentX: Int
    public let contentY: Int
    public let contentWidth: Int
    public let contentHeight: Int
    public let bytesPerRow: Int
    public let premultipliedBGRA: Data
    public let changeIdentifier: UInt64

    public init(
        kind: PlaybackSubtitleFrameKind,
        canvasWidth: Int,
        canvasHeight: Int,
        contentX: Int,
        contentY: Int,
        contentWidth: Int,
        contentHeight: Int,
        bytesPerRow: Int,
        premultipliedBGRA: Data,
        changeIdentifier: UInt64
    ) {
        self.kind = kind
        self.canvasWidth = canvasWidth
        self.canvasHeight = canvasHeight
        self.contentX = contentX
        self.contentY = contentY
        self.contentWidth = contentWidth
        self.contentHeight = contentHeight
        self.bytesPerRow = bytesPerRow
        self.premultipliedBGRA = premultipliedBGRA
        self.changeIdentifier = changeIdentifier
    }
}

protocol SubtitleFrameRendering: AnyObject, Sendable {
    func frame(at time: CMTime, viewportWidth: Int, viewportHeight: Int) throws -> PlaybackSubtitleFrame?
    func ingestPendingCues(for track: PlaybackSubtitleTrack) throws -> [PlaybackSubtitleCue]
    var stateDescription: String { get }
    var holdsUndecodablePackets: Bool { get }
}

extension SubtitleFrameRendering {
    func ingestPendingCues(for track: PlaybackSubtitleTrack) throws -> [PlaybackSubtitleCue] { [] }
    var stateDescription: String { "" }
    var holdsUndecodablePackets: Bool { false }
}

private let logger = Logger(
    subsystem: "com.xiongzhipeng.PlaybackCore",
    category: "Playback"
)

final class FFmpegSubtitleFrameRenderer: SubtitleFrameRendering, @unchecked Sendable {
    private let renderer: OpaquePointer
    private let lock = NSLock()
    private let demuxSession: FFmpegDemuxSession?
    private let boundEpoch: UInt64?
    private var exportedTextCueCount = 0
    private var lastFrame: PlaybackSubtitleFrame?
    private var lastViewportWidth = 0
    private var lastViewportHeight = 0
    private var errorBuffer = [CChar](repeating: 0, count: 512)

    init(
        url: URL,
        track: PlaybackSubtitleTrack,
        sourceReadMeter: PlaybackSourceReadMeter,
        cancellation: FFmpegReadCancellation
    ) throws {
        var error = [CChar](repeating: 0, count: 512)
        let renderer = FFmpegSourceLocator.argument(for: url).withCString { path in
            PBSubtitleFrameRendererCreate(
                path,
                Int32(track.streamIndex),
                sourceReadMeter.bridgeMonitor,
                cancellation.handle,
                &error,
                error.count
            )
        }
        guard let renderer else {
            throw SubtitleProviderError.open(Self.errorMessage(error))
        }
        self.renderer = renderer
        demuxSession = nil
        boundEpoch = nil
        let start = PBSubtitleFrameRendererGetStartSeconds(renderer)
        logger.info("subtitle.renderer.open path start=\(String(format: "%.3f", start))")
    }

    init(
        demuxSession: FFmpegDemuxSession,
        source: String,
        track: PlaybackSubtitleTrack,
        startSeconds: Double
    ) throws {
        var error = [CChar](repeating: 0, count: 512)
        let renderer = try demuxSession.withSource(argument: source) {
            PBSubtitleFrameRendererCreateWithDemuxSource(
                $0,
                Int32(track.streamIndex),
                startSeconds,
                &error,
                error.count
            )
        }
        guard let renderer else {
            throw SubtitleProviderError.open(Self.errorMessage(error))
        }
        self.renderer = renderer
        self.demuxSession = demuxSession
        let start = PBSubtitleFrameRendererGetStartSeconds(renderer)
        logger.info("subtitle.renderer.open shared start=\(String(format: "%.3f", start)) at=\(String(format: "%.3f", startSeconds))")
        self.boundEpoch = demuxSession.currentEpoch()
    }

    deinit {
        PBSubtitleFrameRendererDestroy(renderer)
    }

    func frame(
        at time: CMTime,
        viewportWidth: Int = 1_920,
        viewportHeight: Int = 1_080
    ) throws -> PlaybackSubtitleFrame? {
        guard time.isNumeric else { return nil }
        return try lock.withLock {
            var data: Unmanaged<CFData>?
            var info = PBSubtitleFrameInfo()
            let knownChangeIdentifier = (
                lastViewportWidth == viewportWidth && lastViewportHeight == viewportHeight
            ) ? (lastFrame?.changeIdentifier ?? 0) : 0
            errorBuffer[0] = 0
            let result = PBSubtitleFrameRendererCopyFrameIfChanged(
                renderer,
                time.seconds,
                Int32(viewportWidth),
                Int32(viewportHeight),
                knownChangeIdentifier,
                &data,
                &info,
                &errorBuffer,
                errorBuffer.count
            )
            switch result {
            case PBSubtitleFrameResultUnchanged:
                return lastFrame
            case PBSubtitleFrameResultFrame:
                guard let data else {
                    throw SubtitleProviderError.read("Subtitle frame data is unavailable")
                }
                let bytes = data.takeRetainedValue() as Data
                let producedFrame = PlaybackSubtitleFrame(
                    kind: info.kind == PBSubtitleFrameKindBitmap ? .bitmap : .libass,
                    canvasWidth: Int(info.canvasWidth),
                    canvasHeight: Int(info.canvasHeight),
                    contentX: Int(info.contentX),
                    contentY: Int(info.contentY),
                    contentWidth: Int(info.contentWidth),
                    contentHeight: Int(info.contentHeight),
                    bytesPerRow: Int(info.bytesPerRow),
                    premultipliedBGRA: bytes,
                    changeIdentifier: info.changeIdentifier
                )
                lastFrame = producedFrame
                lastViewportWidth = viewportWidth
                lastViewportHeight = viewportHeight
                let produced = "subtitle.frame.produced at="
                    + String(format: "%.3f", time.seconds)
                    + " range=" + String(format: "%.3f-%.3f", info.startSeconds, info.endSeconds)
                logger.info("\(produced, privacy: .public)")
                return producedFrame
            case PBSubtitleFrameResultEmpty:
                lastFrame = nil
                return nil
            default:
                throw SubtitleProviderError.read(Self.errorMessage(errorBuffer))
            }
        }
    }

    var decodedPacketCount: UInt64 {
        lock.withLock { PBSubtitleFrameRendererGetDecodedPacketCount(renderer) }
    }

    var holdsUndecodablePackets: Bool {
        let state = lock.withLock { PBSubtitleFrameRendererCopyState(renderer) }
        return state.decodedPacketCount > 0 && state.displaySetCount == 0
    }

    var stateDescription: String {
        let state = lock.withLock { PBSubtitleFrameRendererCopyState(renderer) }
        func seconds(_ value: Double) -> String {
            value.isFinite ? String(format: "%.3f", value) : "none"
        }
        let queueState = state.queueHasPackets == 0 ? "empty" : "full"
        let base = "ingested=\(state.ingestedPacketCount)"
            + " polls=\(state.ingestPollCount)"
        let queue = base + " queue=\(queueState)/\(state.queueSubscribers)"
        return queue
            + " dropped=\(state.droppedPacketCount)"
            + " held=\(state.heldPacketCount)"
            + " decoded=\(state.decodedPacketCount)"
            + " displaySets=\(state.displaySetCount)"
            + " cursor=\(state.decodeCursor)"
            + " packetSpan=\(seconds(state.firstPacketSeconds))..\(seconds(state.lastPacketSeconds))"
            + " covered=\(seconds(state.coveredStartSeconds))..\(seconds(state.coveredEndSeconds))"
            + " consumed=\(seconds(state.lastConsumedStartSeconds))"
            + " lastPacket=size:\(state.lastPacketSize)"
            + ",pts:\(state.lastPacketHasPresentationTime != 0)"
            + ",segment:\(state.lastPacketSegmentType)/\(state.lastPacketSegmentLength)"
            + " lastDecode=result:\(state.lastDecodeResult)"
            + ",produced:\(state.lastDecodeProduced)"
            + ",rects:\(state.lastSubtitleRectCount)"
            + ",format:\(state.lastSubtitleFormat)"
            + ",display:\(state.lastSubtitleStartDisplayTime)..\(state.lastSubtitleEndDisplayTime)"
    }

    func textCues(for track: PlaybackSubtitleTrack) throws -> [PlaybackSubtitleCue] {
        try lock.withLock {
            let count = Int(PBSubtitleFrameRendererGetTextCueCount(renderer))
            exportedTextCueCount = count
            return try textCues(for: track, in: 0..<count)
        }
    }

    private func requireCurrentEpoch() throws {
        guard let demuxSession, let boundEpoch else { return }
        guard let current = demuxSession.currentEpoch() else {
            throw SubtitleProviderError.read("subtitle source epoch is gone")
        }
        guard current == boundEpoch else {
            throw SubtitleProviderError.read(
                "subtitle source epoch moved from \(boundEpoch) to \(current)"
            )
        }
    }

    func ingestPendingCues(for track: PlaybackSubtitleTrack) throws -> [PlaybackSubtitleCue] {
        guard demuxSession != nil else { return [] }
        try requireCurrentEpoch()
        return try lock.withLock {
            errorBuffer[0] = 0
            guard PBSubtitleFrameRendererIngestAvailablePackets(
                renderer,
                &errorBuffer,
                errorBuffer.count
            ) >= 0 else {
                throw SubtitleProviderError.read(Self.errorMessage(errorBuffer))
            }
            let count = Int(PBSubtitleFrameRendererGetTextCueCount(renderer))
            guard count > exportedTextCueCount else { return [] }
            defer { exportedTextCueCount = count }
            return try textCues(for: track, in: exportedTextCueCount..<count)
        }
    }

    private func textCues(
        for track: PlaybackSubtitleTrack,
        in indices: Range<Int>
    ) throws -> [PlaybackSubtitleCue] {
        try indices.map { index in
                var startSeconds = 0.0
                var durationSeconds = 0.0
                var text: Unmanaged<CFString>?
                guard PBSubtitleFrameRendererCopyTextCue(
                    renderer,
                    Int32(index),
                    &startSeconds,
                    &durationSeconds,
                    &text
                ), let text else {
                    throw SubtitleProviderError.read(
                        "Subtitle cue \(index) is unavailable"
                    )
                }
                let start = CMTime(seconds: startSeconds, preferredTimescale: 60_000)
                let duration = CMTime(seconds: durationSeconds, preferredTimescale: 60_000)
                return PlaybackSubtitleCue(
                    id: "\(track.id).cue.\(index)",
                    trackID: track.id,
                    timeRange: CMTimeRange(start: start, duration: duration),
                    text: (text.takeRetainedValue() as String)
                        .replacingOccurrences(of: "\r\n", with: "\n")
                        .replacingOccurrences(of: "\r", with: "\n")
                )
        }
    }

    private static func errorMessage(_ buffer: [CChar]) -> String {
        String(
            decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) },
            as: UTF8.self
        )
    }
}
