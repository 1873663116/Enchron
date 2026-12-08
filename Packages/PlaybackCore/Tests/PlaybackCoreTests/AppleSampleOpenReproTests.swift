import AudioToolbox
import AVFoundation
import CoreMedia
import Foundation
import PlaybackFFmpegBridge
import Testing
@testable import PlaybackCore

private let reproTestMedia = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("TestMedia")

private func reproFixture(_ relativePath: String) -> URL {
    reproTestMedia.appendingPathComponent(relativePath)
}

private func reproError(_ buffer: [CChar]) -> String {
    String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
}

private let immersiveSample = "Samples/Spatial/Apple-Immersive/Apple-Streaming-Examples/Immersive-Video-example.f99766.mp4"
private let panoramaSample = "Samples/Spatial/Panorama/Apple-Streaming-Examples/APMP-360-example.mp4"
private let cymaticSample = "Samples/DynamicRange/HDR10/LG_2_DEMO_4K_O_H_6_Cymatic Jazz.mkv"

private struct ProbeReport {
    let seconds: Double
    let streamCount: Int
    let audioDescriptions: [String]
}

private func probe(_ url: URL) -> ProbeReport? {
    var error = [CChar](repeating: 0, count: 512)
    let start = Date()
    let information = url.path.withCString {
        PBFFmpegMediaSourceInformationCreate($0, &error, error.count)
    }
    let elapsed = Date().timeIntervalSince(start)
    guard let information else {
        print("PROBE FAIL \(url.lastPathComponent): \(reproError(error))")
        return nil
    }
    defer { PBFFmpegMediaSourceInformationDestroy(information) }
    var descriptions: [String] = []
    let count = Int(PBFFmpegMediaSourceInformationGetStreamCount(information))
    for ordinal in 0..<count {
        var raw = PBFFmpegMediaStreamInfo()
        var codecName = [CChar](repeating: 0, count: 64)
        var language = [CChar](repeating: 0, count: 64)
        var title = [CChar](repeating: 0, count: 256)
        guard PBFFmpegMediaSourceInformationCopyStream(
            information, Int32(ordinal), &raw,
            &codecName, codecName.count,
            &language, language.count,
            &title, title.count,
            nil, 0, nil, 0, nil, 0, nil, 0, nil, 0
        ) else { continue }
        if raw.category == PBFFmpegMediaStreamCategoryAudio {
            descriptions.append(
                "\(reproError(codecName)) sr=\(raw.sampleRate) ch=\(raw.channelCount)"
            )
        }
    }
    print(
        "PROBE \(url.lastPathComponent) seconds=\(String(format: "%.3f", elapsed)) streams=\(count) audio=\(descriptions)"
    )
    return ProbeReport(seconds: elapsed, streamCount: count, audioDescriptions: descriptions)
}

private struct AudioDecode {
    var sampleBuffers = 0
    var frames = 0
    var firstPTS = -1.0
    var lastPTS = -1.0
    var ptsMonotonic = true
    var ptsValues: [Double] = []
    var peakRMS = 0.0
    var silentBuffers = 0
    var didEnd = false
    var error = ""
}

private func sampleBufferRMS(_ sample: CMSampleBuffer) -> Double? {
    guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
    var length = 0
    var pointer: UnsafeMutablePointer<Int8>?
    let status = CMBlockBufferGetDataPointer(
        block,
        atOffset: 0,
        lengthAtOffsetOut: nil,
        totalLengthOut: &length,
        dataPointerOut: &pointer
    )
    guard status == noErr, let pointer, length > 0 else { return nil }
    let count = length / MemoryLayout<Float>.size
    guard count > 0 else { return nil }
    let floats = UnsafeRawPointer(pointer).bindMemory(to: Float.self, capacity: count)
    var sum = 0.0
    for index in 0..<count {
        let value = Double(floats[index])
        sum += value * value
    }
    return (sum / Double(count)).squareRoot()
}

private func decodeAudio(_ reader: OpaquePointer, limit: Int = 64) -> AudioDecode {
    var decode = AudioDecode()
    for _ in 0..<limit {
        var reference: Unmanaged<CMSampleBuffer>?
        var metadata = PBFFmpegAudioSampleMetadata()
        var sampleError = [CChar](repeating: 0, count: 512)
        let result = PBFFmpegAudioReaderCopyNextSample(
            reader, &reference, &metadata, &sampleError, sampleError.count
        )
        decode.error = reproError(sampleError)
        if result != PBFFmpegReadResultSample {
            decode.didEnd = result == PBFFmpegReadResultEnd
            break
        }
        guard let sample = reference?.takeRetainedValue() else { continue }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        if decode.firstPTS < 0 { decode.firstPTS = pts }
        if decode.lastPTS >= 0, pts <= decode.lastPTS { decode.ptsMonotonic = false }
        decode.lastPTS = pts
        decode.ptsValues.append(pts)
        decode.sampleBuffers += 1
        decode.frames += CMSampleBufferGetNumSamples(sample)
        if PBFFmpegAudioReaderOutputsPCM(reader) {
            if let rms = sampleBufferRMS(sample) {
                if rms <= 0 { decode.silentBuffers += 1 }
                decode.peakRMS = max(decode.peakRMS, rms)
            } else {
                decode.silentBuffers += 1
            }
        }
    }
    return decode
}

private func describeAudio(
    _ name: String,
    openSeconds: Double,
    openError: String,
    reader: OpaquePointer,
    decode: AudioDecode
) {
    print(
        "AUDIO \(name) seconds=\(String(format: "%.3f", openSeconds)) sr=\(PBFFmpegAudioReaderGetSampleRate(reader)) ch=\(PBFFmpegAudioReaderGetChannelCount(reader)) codec=\(PBFFmpegAudioReaderGetCodecName(reader).map { String(cString: $0) } ?? "nil") pcm=\(PBFFmpegAudioReaderOutputsPCM(reader)) index=\(PBFFmpegAudioReaderGetStreamIndex(reader)) buffers=\(decode.sampleBuffers) frames=\(decode.frames) firstPTS=\(String(format: "%.3f", decode.firstPTS)) lastPTS=\(String(format: "%.3f", decode.lastPTS)) monotonic=\(decode.ptsMonotonic) peakRMS=\(String(format: "%.5f", decode.peakRMS)) silentBuffers=\(decode.silentBuffers) error=\(openError)"
    )
}

private struct DemuxReport {
    let openSeconds: Double
    let audioOpenSeconds: Double
    let videoOpenSeconds: Double
    let audio: AudioDecode
    let audioError: String
    let audioSampleRate: Int
    let audioChannels: Int
    let audioCodec: String
    let audioPCM: Bool
    let audioStreamIndex: Int
    let videoFrames: Int
    let videoDTSMonotonic: Bool
    let videoWidth: Int
    let videoHeight: Int
    let videoCodec: String
    let videoError: String
}

private func runDemuxPath(
    _ url: URL,
    preferredAudio: Int = -1,
    audioPosition: Double = 0,
    audioLimit: Int = 64
) async throws -> DemuxReport {
    let session = FFmpegDemuxSession(sourceReadMeter: PlaybackSourceReadMeter())
    try await session.configureSource(transport: .localFile)
    return try session.withSource(argument: url.path) { source in
        var error = [CChar](repeating: 0, count: 512)

        let videoStart = Date()
        let videoReader = PBFFmpegReaderAllocate()
        guard let videoReader else { return DemuxReport.empty }
        var videoFrames = 0
        var videoDTSMonotonic = true
        var lastVideoPTS = -1.0
        var videoError = ""
        var width = 0
        var height = 0
        var videoCodec = "nil"
        if PBFFmpegReaderOpenWithDemuxSource(
            videoReader, source, PBFFmpegModeCompressed, &error, error.count
        ) {
            width = Int(PBFFmpegReaderGetWidth(videoReader))
            height = Int(PBFFmpegReaderGetHeight(videoReader))
            videoCodec = PBFFmpegReaderGetCodecName(videoReader).map { String(cString: $0) } ?? "nil"
            for _ in 0..<32 {
                var sample: Unmanaged<CMSampleBuffer>?
                let result = PBFFmpegReaderCopyNextSample(
                    videoReader, &sample, &error, error.count
                )
                videoError = reproError(error)
                guard result == PBFFmpegReadResultSample, let sample else { break }
                let buffer = sample.takeRetainedValue()
                let pts = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
                if lastVideoPTS >= 0, pts <= lastVideoPTS { videoDTSMonotonic = false }
                lastVideoPTS = pts
                videoFrames += 1
            }
        } else {
            videoError = reproError(error)
        }
        let videoOpenSeconds = Date().timeIntervalSince(videoStart)
        PBFFmpegReaderDestroy(videoReader)

        let audioStart = Date()
        let reader = PBFFmpegAudioReaderAllocate()
        guard let reader else { return DemuxReport.empty }
        defer { PBFFmpegAudioReaderDestroy(reader) }
        var audioError = ""
        let opened = PBFFmpegAudioReaderOpenWithDemuxSource(
            reader, source, Int32(preferredAudio), audioPosition, &error, error.count
        )
        let audioOpenSeconds = Date().timeIntervalSince(audioStart)
        if !opened { audioError = reproError(error) }
        let decode = opened ? decodeAudio(reader, limit: audioLimit) : AudioDecode()
        if !decode.error.isEmpty { audioError = decode.error }
        describeAudio(
            url.lastPathComponent,
            openSeconds: audioOpenSeconds,
            openError: audioError,
            reader: reader,
            decode: decode
        )
        print(
            "DEMUX \(url.lastPathComponent) audioOpen=\(String(format: "%.3f", audioOpenSeconds)) videoOpen=\(String(format: "%.3f", videoOpenSeconds)) videoFrames=\(videoFrames) videoSize=\(width)x\(height) videoCodec=\(videoCodec) videoMonotonic=\(videoDTSMonotonic) videoError=\(videoError)"
        )
        return DemuxReport(
            openSeconds: audioOpenSeconds + videoOpenSeconds,
            audioOpenSeconds: audioOpenSeconds,
            videoOpenSeconds: videoOpenSeconds,
            audio: decode,
            audioError: audioError,
            audioSampleRate: Int(PBFFmpegAudioReaderGetSampleRate(reader)),
            audioChannels: Int(PBFFmpegAudioReaderGetChannelCount(reader)),
            audioCodec: PBFFmpegAudioReaderGetCodecName(reader).map { String(cString: $0) } ?? "nil",
            audioPCM: PBFFmpegAudioReaderOutputsPCM(reader),
            audioStreamIndex: Int(PBFFmpegAudioReaderGetStreamIndex(reader)),
            videoFrames: videoFrames,
            videoDTSMonotonic: videoDTSMonotonic,
            videoWidth: width,
            videoHeight: height,
            videoCodec: videoCodec,
            videoError: videoError
        )
    }
}

private extension DemuxReport {
    static let empty = DemuxReport(
        openSeconds: 0, audioOpenSeconds: 0, videoOpenSeconds: 0,
        audio: AudioDecode(), audioError: "allocation failed",
        audioSampleRate: 0, audioChannels: 0, audioCodec: "nil", audioPCM: false,
        audioStreamIndex: -1, videoFrames: 0, videoDTSMonotonic: false,
        videoWidth: 0, videoHeight: 0, videoCodec: "nil", videoError: "allocation failed"
    )
}

@Test func appleImmersiveSampleOpensAndProbes() throws {
    let url = reproFixture(immersiveSample)
    try #require(FileManager.default.fileExists(atPath: url.path))
    let probeReport = try #require(probe(url))
    #expect(probeReport.streamCount > 0)
    #expect(probeReport.seconds < 2.0, "probe took \(probeReport.seconds)s")
    #expect(probeReport.audioDescriptions.contains { $0.contains("apac") })
}

@Test func appleImmersiveSampleOpensThroughDemuxSession() async throws {
    let url = reproFixture(immersiveSample)
    try #require(FileManager.default.fileExists(atPath: url.path))
    let report = try await runDemuxPath(url)
    #expect(report.audioSampleRate > 0 && report.audioChannels > 0, Comment(rawValue: report.audioError))
    #expect(report.audioStreamIndex >= 0, Comment(rawValue: report.audioError))
    #expect(report.audio.sampleBuffers > 0, Comment(rawValue: report.audioError))
    #expect(report.audio.ptsMonotonic, "audio PTS not monotonic: \(report.audio.ptsValues)")
    #expect(report.audioOpenSeconds < 2.0, "audio open took \(report.audioOpenSeconds)s")
    #expect(report.videoFrames > 0, Comment(rawValue: report.videoError))
    #expect(report.videoWidth > 0 && report.videoHeight > 0)
    #expect(report.videoOpenSeconds < 2.0, "video open took \(report.videoOpenSeconds)s")
}

@Test func applePanoramaSampleOpensAndProbes() throws {
    let url = reproFixture(panoramaSample)
    try #require(FileManager.default.fileExists(atPath: url.path))
    let probeReport = try #require(probe(url))
    #expect(probeReport.streamCount > 0)
    #expect(probeReport.seconds < 2.0, "probe took \(probeReport.seconds)s")
}

@Test func applePanoramaSampleOpensThroughDemuxSession() async throws {
    let url = reproFixture(panoramaSample)
    try #require(FileManager.default.fileExists(atPath: url.path))
    let report = try await runDemuxPath(url)
    #expect(report.audioSampleRate == 48000, "sr=\(report.audioSampleRate) \(report.audioError)")
    #expect(report.audioChannels == 2)
    #expect(report.audioPCM)
    #expect(report.audio.sampleBuffers > 0, Comment(rawValue: report.audioError))
    #expect(report.audio.peakRMS > 0, "audio decoded silent")
    #expect(report.audio.silentBuffers < report.audio.sampleBuffers, "all \(report.audio.sampleBuffers) buffers silent")
    #expect(report.audio.ptsMonotonic, "audio PTS not monotonic: \(report.audio.ptsValues)")
    #expect(report.audioOpenSeconds < 2.0, "audio open took \(report.audioOpenSeconds)s")
    #expect(report.videoFrames > 0, Comment(rawValue: report.videoError))
    #expect(report.videoWidth == 7680 && report.videoHeight == 3840)
    #expect(report.videoOpenSeconds < 2.0, "video open took \(report.videoOpenSeconds)s")
    /// Source metadata places the audio track start at 9.956 s while video starts
    /// at 10.066 s; readers report media-relative PTS, so the first sample is 0.
    #expect(abs(report.audio.firstPTS) < 0.05,
            "first audio PTS \(report.audio.firstPTS)")
}

@Test func cymaticMpegTSDisguisedAsMatroskaDecodesAudioThroughDemuxSession() async throws {
    let url = reproFixture(cymaticSample)
    try #require(FileManager.default.fileExists(atPath: url.path))
    let probeReport = try #require(probe(url))
    #expect(probeReport.streamCount > 0)

    /// The source opens with 1.4 s of genuinely silent audio (confirmed with
    /// ffmpeg: RMS 0.000000 at t=0, 0.1108 at t=10), so loudness is proven past
    /// that silent lead-in; this also exercises the seek-back path.
    let report = try await runDemuxPath(url, audioPosition: 10, audioLimit: 64)
    #expect(report.audioSampleRate == 48000, "sr=\(report.audioSampleRate) \(report.audioError)")
    #expect(report.audioChannels == 2, "ch=\(report.audioChannels) \(report.audioError)")
    #expect(report.audioPCM)
    #expect(report.audio.sampleBuffers == 64, "decoded \(report.audio.sampleBuffers) \(report.audioError)")
    #expect(report.audio.frames > 0)
    #expect(report.audio.peakRMS > 0.0001, "RMS=\(report.audio.peakRMS) audio is silent")
    #expect(report.audio.silentBuffers < report.audio.sampleBuffers, "all \(report.audio.sampleBuffers) buffers silent")
    #expect(report.audio.ptsMonotonic, "audio PTS not monotonic: \(report.audio.ptsValues)")
    #expect(abs(report.audio.firstPTS - 10) < 0.1, "first audio PTS \(report.audio.firstPTS)")
    #expect(report.audioOpenSeconds < 2.0, "audio open took \(report.audioOpenSeconds)s")
    #expect(report.videoFrames > 0, Comment(rawValue: report.videoError))
    #expect(report.videoOpenSeconds < 2.0, "video open took \(report.videoOpenSeconds)s")
}
