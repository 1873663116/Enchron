import BluRayDiscBridge
import CoreMedia
import Foundation
@testable import PlaybackCore
import PlaybackFFmpegBridge
import Synchronization
import Testing

private struct BenchmarkSummary {
    let name: String
    let workCount: Int
    let samplesMicros: [Double]

    var medianMicros: Double {
        let sorted = samplesMicros.sorted()
        return sorted[sorted.count / 2]
    }

    var minMicros: Double { samplesMicros.min() ?? 0 }
    var maxMicros: Double { samplesMicros.max() ?? 0 }

    func formattedLine() -> String {
        let perItem = workCount > 0 ? medianMicros / Double(workCount) : 0
        return String(
            format: "BENCH %-34s work=%-6d errors=0 median=%.1f us (range %.1f..%.1f us) per_op=%.3f us",
            (name as NSString).utf8String ?? "",
            workCount,
            medianMicros,
            minMicros,
            maxMicros,
            perItem
        )
    }
}

private func measureMicros(
    name: String,
    samples: Int = 7,
    workCount: Int,
    body: () throws -> Int
) throws -> BenchmarkSummary {
    let warmupWork = try body()
    #expect(warmupWork == workCount)
    var results: [Double] = []
    results.reserveCapacity(samples)
    for _ in 0..<samples {
        let start = DispatchTime.now().uptimeNanoseconds
        let count = try body()
        let end = DispatchTime.now().uptimeNanoseconds
        #expect(count == workCount)
        results.append(Double(end - start) / 1_000.0)
    }
    let summary = BenchmarkSummary(name: name, workCount: workCount, samplesMicros: results)
    print(summary.formattedLine())
    return summary
}

private func benchmarkFixtureURL(_ name: String) -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures", isDirectory: true)
        .appendingPathComponent(name)
}

private func materializeBase64Fixture(_ name: String, suffix: String) throws -> URL {
    let encoded = try String(contentsOf: benchmarkFixtureURL(name), encoding: .utf8)
        .filter { !$0.isWhitespace }
    let data = try #require(Data(base64Encoded: encoded))
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("pb-bench-\(UUID().uuidString).\(suffix)")
    try data.write(to: url)
    return url
}

private func materializeSyntheticASSFile() throws -> URL {
    let ass = """
    [Script Info]
    Title: Benchmark
    ScriptType: v4.00+
    PlayResX: 1920
    PlayResY: 1080

    [V4+ Styles]
    Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
    Style: Default,Helvetica,54,&H00FFFFFF,&H000000FF,&H00000000,&H64000000,0,0,0,0,100,100,0,0,1,2,1,2,40,40,40,1

    [Events]
    Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
    Dialogue: 0,0:00:00.00,0:00:30.00,Default,,0,0,0,,Benchmark steady ASS subtitle line with outline and shadow
    Dialogue: 0,0:00:30.00,0:01:00.00,Default,,0,0,0,,Second steady dialogue cue for transition check
    """
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("pb-bench-\(UUID().uuidString).ass")
    try ass.write(to: url, atomically: true, encoding: .utf8)
    return url
}

private func materializeSyntheticSRTFile(cueCount: Int) throws -> URL {
    var lines: [String] = []
    lines.reserveCapacity(cueCount * 4)
    for index in 0..<cueCount {
        let startSec = index * 2
        let endSec = startSec + 1
        let sh = startSec / 3600
        let sm = (startSec % 3600) / 60
        let ss = startSec % 60
        let eh = endSec / 3600
        let em = (endSec % 3600) / 60
        let es = endSec % 60
        lines.append("\(index + 1)")
        lines.append(String(format: "%02d:%02d:%02d,000 --> %02d:%02d:%02d,900", sh, sm, ss, eh, em, es))
        lines.append("Subtitle cue line number \(index + 1)")
        lines.append("")
    }
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("pb-bench-\(UUID().uuidString).srt")
    try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    return url
}

@Suite(.serialized)
struct PlaybackPerformanceBenchmarkTests {
    @Test
    func benchmarkAudioSpectrumAnalyze() throws {
        var samples = [Float](repeating: 0, count: 512)
        for index in 0..<512 {
            let t = Float(index) / 48_000.0
            samples[index] = 0.5 * sin(2 * .pi * 440 * t)
                + 0.3 * sin(2 * .pi * 2_000 * t)
                + 0.2 * sin(2 * .pi * 8_000 * t)
        }
        let iterations = 500
        let summary = try measureMicros(
            name: "audio_spectrum_analyze_512",
            workCount: iterations
        ) {
            var checksum: Float = 0
            for _ in 0..<iterations {
                let bands = AudioSpectrumAnalyzer.analyze(samples)
                checksum += bands[0] + bands[bands.count - 1]
            }
            #expect(checksum.isFinite)
            return iterations
        }
        #expect(summary.medianMicros > 0)
    }

    @Test
    func benchmarkSubtitleSteadyTicks() throws {
        let assURL = try materializeSyntheticASSFile()
        defer { try? FileManager.default.removeItem(at: assURL) }
        let assTrack = PlaybackSubtitleTrack(
            id: "ass.0",
            streamIndex: 0,
            codecName: "ass",
            language: "eng",
            title: nil
        )
        let assRenderer = try FFmpegSubtitleFrameRenderer(
            url: assURL,
            track: assTrack,
            sourceReadMeter: PlaybackSourceReadMeter(),
            cancellation: FFmpegReadCancellation()
        )
        let assTicks = 100
        _ = try measureMicros(name: "subtitle_ass_steady_10hz", workCount: assTicks) {
            var produced = 0
            for tick in 0..<assTicks {
                let t = CMTime(seconds: 1.0 + Double(tick) * 0.1, preferredTimescale: 600)
                if let frame = try assRenderer.frame(at: t, viewportWidth: 1_920, viewportHeight: 1_080) {
                    if frame.contentWidth > 0 { produced += 1 }
                }
            }
            return produced
        }

        let bitmapURL = try materializeBase64Fixture("uhd-with-1080p-bitmap-subtitle.mkv.base64", suffix: "mkv")
        defer { try? FileManager.default.removeItem(at: bitmapURL) }
        var infoError = [CChar](repeating: 0, count: 512)
        let mediaInfo = try #require(bitmapURL.path.withCString {
            PBFFmpegMediaSourceInformationCreate($0, &infoError, infoError.count)
        })
        defer { PBFFmpegMediaSourceInformationDestroy(mediaInfo) }
        var bitmapStreamIndex: Int?
        let streamCount = Int(PBFFmpegMediaSourceInformationGetStreamCount(mediaInfo))
        for ordinal in 0..<streamCount {
            var streamInfo = PBFFmpegMediaStreamInfo()
            var codecBuf = [CChar](repeating: 0, count: 64)
            var langBuf = [CChar](repeating: 0, count: 64)
            var titleBuf = [CChar](repeating: 0, count: 64)
            var c1 = [CChar](repeating: 0, count: 64)
            var c2 = [CChar](repeating: 0, count: 64)
            var c3 = [CChar](repeating: 0, count: 64)
            var c4 = [CChar](repeating: 0, count: 64)
            var c5 = [CChar](repeating: 0, count: 64)
            if PBFFmpegMediaSourceInformationCopyStream(
                mediaInfo,
                Int32(ordinal),
                &streamInfo,
                &codecBuf, codecBuf.count,
                &langBuf, langBuf.count,
                &titleBuf, titleBuf.count,
                &c1, c1.count, &c2, c2.count, &c3, c3.count, &c4, c4.count, &c5, c5.count
            ), streamInfo.category == PBFFmpegMediaStreamCategorySubtitle {
                bitmapStreamIndex = Int(streamInfo.streamIndex)
                break
            }
        }
        let resolvedBitmapStream = try #require(bitmapStreamIndex)
        let bitmapTrack = PlaybackSubtitleTrack(
            id: "pgs.\(resolvedBitmapStream)",
            streamIndex: resolvedBitmapStream,
            codecName: "hdmv_pgs_subtitle",
            language: "eng",
            title: nil
        )
        let bitmapRenderer = try FFmpegSubtitleFrameRenderer(
            url: bitmapURL,
            track: bitmapTrack,
            sourceReadMeter: PlaybackSourceReadMeter(),
            cancellation: FFmpegReadCancellation()
        )
        let activeBitmapTime = 120.5
        let probeFrame = try #require(try bitmapRenderer.frame(
            at: CMTime(seconds: activeBitmapTime, preferredTimescale: 600),
            viewportWidth: 1_920,
            viewportHeight: 1_080
        ))
        #expect(probeFrame.contentWidth > 0)
        let bitmapTicks = 100
        _ = try measureMicros(name: "subtitle_bitmap_steady_10hz", workCount: bitmapTicks) {
            var produced = 0
            for tick in 0..<bitmapTicks {
                let t = CMTime(seconds: activeBitmapTime + Double(tick) * 0.001, preferredTimescale: 6000)
                if let frame = try bitmapRenderer.frame(at: t, viewportWidth: 1_920, viewportHeight: 1_080) {
                    if frame.contentWidth > 0 { produced += 1 }
                }
            }
            return produced
        }

        let srtURL = try materializeSyntheticSRTFile(cueCount: 1_000)
        defer { try? FileManager.default.removeItem(at: srtURL) }
        let srtTrack = PlaybackSubtitleTrack(
            id: "srt.0",
            streamIndex: 0,
            codecName: "subrip",
            language: "eng",
            title: nil
        )
        let srtSource = try FFmpegSubtitleFrameRenderer(
            url: srtURL,
            track: srtTrack,
            sourceReadMeter: PlaybackSourceReadMeter(),
            cancellation: FFmpegReadCancellation()
        )
        let coreTextRenderer = try CoreTextSubtitleFrameRenderer(
            source: srtSource,
            track: srtTrack,
            style: { CoreTextSubtitleStyle() }
        )
        let coreTextTicks = 500
        _ = try measureMicros(name: "subtitle_coretext_1000cues_steady", workCount: coreTextTicks) {
            var produced = 0
            for tick in 0..<coreTextTicks {
                let t = CMTime(seconds: 1000.1 + Double(tick) * 0.001, preferredTimescale: 6000)
                if let frame = try coreTextRenderer.frame(at: t, viewportWidth: 1_920, viewportHeight: 1_080) {
                    if frame.contentWidth > 0 { produced += 1 }
                }
            }
            return produced
        }
    }

    @Test
    func benchmarkCompressedBridgeAndDemux() throws {
        let hevcURL = try materializeBase64Fixture("video-hevc-annexb.base64", suffix: "h265")
        defer { try? FileManager.default.removeItem(at: hevcURL) }
        let h264URL = try materializeBase64Fixture("video-h264-late-start-600s.ts.base64", suffix: "ts")
        defer { try? FileManager.default.removeItem(at: h264URL) }
        let trueHDURL = benchmarkFixtureURL("audio-truehd-5.1.mka")

        func countVideoSamples(_ url: URL) throws -> Int {
            var error = [CChar](repeating: 0, count: 512)
            let reader = try #require(url.path.withCString {
                PBFFmpegReaderCreate($0, PBFFmpegModeCompressed, 0, &error, error.count)
            })
            defer { PBFFmpegReaderDestroy(reader) }
            var count = 0
            while true {
                var sample: Unmanaged<CMSampleBuffer>?
                let result = PBFFmpegReaderCopyNextSample(reader, &sample, &error, error.count)
                if result == PBFFmpegReadResultSample {
                    if let buffer = sample?.takeRetainedValue() {
                        _ = CMSampleBufferGetTotalSampleSize(buffer)
                        count += 1
                    }
                } else {
                    break
                }
            }
            return count
        }

        let hevcPerPass = try countVideoSamples(hevcURL)
        #expect(hevcPerPass > 0)
        _ = try measureMicros(name: "bridge_hevc_annexb_20x", workCount: hevcPerPass * 20) {
            var total = 0
            for _ in 0..<20 {
                total += try countVideoSamples(hevcURL)
            }
            return total
        }

        let h264PerPass = try countVideoSamples(h264URL)
        #expect(h264PerPass > 0)
        _ = try measureMicros(name: "bridge_h264_ts_5x", workCount: h264PerPass * 5) {
            var total = 0
            for _ in 0..<5 {
                total += try countVideoSamples(h264URL)
            }
            return total
        }

        func countAudioSamples(_ url: URL) throws -> Int {
            var error = [CChar](repeating: 0, count: 512)
            let reader = try #require(url.path.withCString {
                PBFFmpegAudioReaderCreate($0, 0, -1, &error, error.count)
            })
            defer { PBFFmpegAudioReaderDestroy(reader) }
            var count = 0
            while true {
                var sample: Unmanaged<CMSampleBuffer>?
                var metadata = PBFFmpegAudioSampleMetadata()
                let result = PBFFmpegAudioReaderCopyNextSample(reader, &sample, &metadata, &error, error.count)
                if result == PBFFmpegReadResultSample {
                    if let buffer = sample?.takeRetainedValue() {
                        _ = CMSampleBufferGetTotalSampleSize(buffer)
                        count += 1
                    }
                } else {
                    break
                }
            }
            return count
        }

        let trueHDPerPass = try countAudioSamples(trueHDURL)
        #expect(trueHDPerPass > 0)
        _ = try measureMicros(name: "bridge_truehd_pcm_10x", workCount: trueHDPerPass * 10) {
            var total = 0
            for _ in 0..<10 {
                total += try countAudioSamples(trueHDURL)
            }
            return total
        }

        let demuxSession = FFmpegDemuxSession(
            sourceReadMeter: PlaybackSourceReadMeter()
        )
        defer { demuxSession.interrupt() }
        try demuxSession.withSource(argument: h264URL.path) { _ in }
        let diagCalls = 10_000
        _ = try measureMicros(name: "demux_buffer_diagnostics_10k", workCount: diagCalls) {
            var sum: Int64 = 0
            for _ in 0..<diagCalls {
                if let diag = demuxSession.bufferDiagnostics() {
                    sum &+= diag.forwardLimitBytes
                }
            }
            #expect(sum != 0)
            return diagCalls
        }
    }

    @Test
    func benchmarkDeliveryDiagnosticsLoop6000Frames() throws {
        let store = PlaybackDiagnosticsStore()
        let frames = 6_000
        _ = try measureMicros(name: "delivery_6000_emit_unobserved", workCount: frames * 7) {
            var count = 0
            for frame in 0..<frames {
                let pts = String(Double(frame) / 60.0)
                store.emit(mediaSessionID: "bench", node: .rendererInputCoordination, kind: "playbackDelivery.stage.video.read", details: ["pts": pts, "frame": String(frame)])
                store.emit(mediaSessionID: "bench", node: .rendererInputCoordination, kind: "playbackDelivery.stage.video.lead", details: ["pts": pts, "lead": "12"])
                store.emit(mediaSessionID: "bench", node: .rendererInputCoordination, kind: "playbackDelivery.stage.video.format", details: ["pts": pts])
                store.emit(mediaSessionID: "bench", node: .rendererInputCoordination, kind: "playbackDelivery.stage.video.enqueueBegin", details: ["pts": pts])
                store.emit(mediaSessionID: "bench", node: .rendererInputCoordination, kind: "playbackDelivery.stage.video.enqueueEnd", details: ["pts": pts])
                store.emit(mediaSessionID: "bench", node: .rendererInputCoordination, kind: "playbackDelivery.stage.video.record", details: ["pts": pts])
                store.emit(mediaSessionID: "bench", node: .rendererInputCoordination, kind: "playbackDelivery.stage.video.complete", details: ["pts": pts])
                count += 7
            }
            return count
        }

        _ = try measureMicros(name: "lead_budget_in_flight_6000", workCount: frames) {
            var inFlight = RendererFramesInFlight()
            var total = 0
            for frame in 0..<frames {
                let now = Double(frame) / 60.0
                inFlight.record(presentationEnd: now + 32.0 / 60.0)
                let count = inFlight.count(timelineSeconds: now)
                if let earliest = inFlight.earliestRetirement(), earliest > now, count > 0 {
                    total += 1
                }
            }
            return total
        }
    }

    @Test
    func audioSpectrumAnalyzeMatchesReferenceDFT() {
        func referenceAnalyze(_ samples: [Float]) -> [Float] {
            let count = samples.count
            let upper = 0.45
            let lower = 2.0 / Double(count)
            return (0..<AudioSpectrumAnalyzer.bandCount).map { band in
                let progress = Double(band) / Double(max(1, AudioSpectrumAnalyzer.bandCount - 1))
                let frequency = lower * pow(upper / lower, progress)
                var real = 0.0
                var imaginary = 0.0
                for index in samples.indices {
                    let window = 0.5 - 0.5 * cos(2 * Double.pi * Double(index) / Double(count - 1))
                    let phase = 2 * Double.pi * frequency * Double(index)
                    let value = Double(samples[index]) * window
                    real += value * cos(phase)
                    imaginary -= value * sin(phase)
                }
                let magnitude = hypot(real, imaginary) / Double(count)
                return Float(min(1, max(0, log10(1 + magnitude * 80))))
            }
        }
        for sampleCount in [512, 256, 64] {
            var samples = [Float](repeating: 0, count: sampleCount)
            for index in 0..<sampleCount {
                let t = Float(index) / 48_000.0
                samples[index] = 0.5 * sin(2 * .pi * 440 * t)
                    + 0.3 * sin(2 * .pi * 2_000 * t)
                    + 0.2 * sin(2 * .pi * 8_000 * t)
            }
            let expected = referenceAnalyze(samples)
            let actual = AudioSpectrumAnalyzer.analyze(samples)
            #expect(actual.count == expected.count)
            for index in expected.indices {
                #expect(abs(actual[index] - expected[index]) < 1e-4)
            }
        }
    }

    @Test
    func rendererFramesInFlightMinHeapMatchesOrdering() {
        var inFlight = RendererFramesInFlight()
        for value in [5.0, 2.0, 4.0, 1.0, 3.0, 2.5] {
            inFlight.record(presentationEnd: value)
        }
        #expect(inFlight.earliestRetirement() == 1.0)
        #expect(inFlight.count(timelineSeconds: 2.0) == 4)
        #expect(inFlight.earliestRetirement() == 2.5)
        #expect(inFlight.count(timelineSeconds: 4.5) == 1)
        #expect(inFlight.earliestRetirement() == 5.0)
        inFlight.removeAll()
        #expect(inFlight.earliestRetirement() == nil)
        #expect(inFlight.count(timelineSeconds: 0) == 0)
    }

    @Test
    func diagnosticsStoreFastPathSkipsAutoclosureWhenUnobserved() {
        let store = PlaybackDiagnosticsStore()
        #expect(!store.hasEventListeners)
        var evaluated = false
        store.emit(kind: "bench.unobserved", details: {
            evaluated = true
            return ["k": "v"]
        }())
        #expect(!evaluated)
        let received = Mutex<[PlaybackDebugEvent]>([])
        let observerID = store.addEventObserver { event in
            received.withLock { $0.append(event) }
        }
        #expect(store.hasEventListeners)
        store.emit(kind: "bench.observed", details: {
            evaluated = true
            return ["k": "v"]
        }())
        #expect(evaluated)
        #expect(received.withLock { $0.count } == 1)
        #expect(received.withLock { $0.first?.details["k"] } == "v")
        store.removeEventObserver(observerID)
        #expect(!store.hasEventListeners)
    }

    @Test
    func zeroCopySamplesRemainValidAfterReaderDestruction() throws {
        let h264URL = try materializeBase64Fixture("video-h264-late-start-600s.ts.base64", suffix: "ts")
        defer { try? FileManager.default.removeItem(at: h264URL) }
        var retained: [CMSampleBuffer] = []
        var expectedSizes: [Int] = []
        do {
            var error = [CChar](repeating: 0, count: 512)
            let reader = try #require(h264URL.path.withCString {
                PBFFmpegReaderCreate($0, PBFFmpegModeCompressed, 0, &error, error.count)
            })
            defer { PBFFmpegReaderDestroy(reader) }
            for _ in 0..<10 {
                var sample: Unmanaged<CMSampleBuffer>?
                let result = PBFFmpegReaderCopyNextSample(reader, &sample, &error, error.count)
                if result == PBFFmpegReadResultSample, let buffer = sample?.takeRetainedValue() {
                    retained.append(buffer)
                    expectedSizes.append(CMSampleBufferGetTotalSampleSize(buffer))
                } else {
                    break
                }
            }
        }
        #expect(!retained.isEmpty)
        for (buffer, expectedSize) in zip(retained, expectedSizes) {
            let block = try #require(CMSampleBufferGetDataBuffer(buffer))
            let length = CMBlockBufferGetDataLength(block)
            #expect(length == expectedSize)
            var bytes = [UInt8](repeating: 0, count: length)
            let status = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: &bytes)
            #expect(status == noErr)
        }
    }

    @Test
    func realProfile7AndBluRayVerifyWhenTestMediaPresent() throws {
        let mediaRoot = URL(fileURLWithPath: "/Volumes/Cortisol/DevSpace/EnchronWorkspace/TestMedia")
        guard FileManager.default.fileExists(atPath: mediaRoot.path) else { return }

        for relative in [
            "Samples/DynamicRange/DolbyVision/Profile7.6/FEL_test_for_AVS.mp4",
            "Samples/DynamicRange/DolbyVision/Profile7.6/FEL_test_for_AVS.mkv",
            "Samples/DynamicRange/DolbyVision/Profile7.6/FEL_test_for_AVS.m2ts"
        ] {
            let fileURL = mediaRoot.appendingPathComponent(relative)
            guard FileManager.default.fileExists(atPath: fileURL.path) else { continue }
            var error = [CChar](repeating: 0, count: 512)
            let reader = try #require(fileURL.path.withCString {
                PBFFmpegReaderCreate($0, PBFFmpegModeCompressed, 0, &error, error.count)
            })
            defer { PBFFmpegReaderDestroy(reader) }
            var decodedCount = 0
            for _ in 0..<30 {
                var sample: Unmanaged<CMSampleBuffer>?
                let result = PBFFmpegReaderCopyNextSample(reader, &sample, &error, error.count)
                if result == PBFFmpegReadResultSample, let buffer = sample?.takeRetainedValue() {
                    #expect(CMSampleBufferGetTotalSampleSize(buffer) > 0)
                    decodedCount += 1
                } else {
                    break
                }
            }
            #expect(decodedCount > 0)
        }

        let isoURL = mediaRoot.appendingPathComponent("Samples/DiscImages/AVS-HD-709/HDMV-2d.iso")
        if FileManager.default.fileExists(atPath: isoURL.path) {
            var error = [CChar](repeating: 0, count: 512)
            let disc = try #require(isoURL.path.withCString {
                PBBlurayOpen($0, 99, &error, error.count)
            }, Comment(rawValue: String(decoding: error.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)))
            let source = try #require(isoURL.path.withCString {
                PBFFmpegDemuxSourceCreateWithDisc(
                    $0,
                    disc,
                    false,
                    PBFFmpegDemuxBufferConfigurationMake(PBFFmpegDemuxBufferModeNone, 0),
                    nil,
                    &error,
                    error.count
                )
            })
            defer { PBFFmpegDemuxSourceDestroy(source) }
            let reader = try #require(PBFFmpegReaderAllocate())
            defer { PBFFmpegReaderDestroy(reader) }
            #expect(PBFFmpegReaderOpenWithDemuxSource(reader, source, PBFFmpegModeCompressed, &error, error.count))
            var sample: Unmanaged<CMSampleBuffer>?
            #expect(PBFFmpegReaderCopyNextSample(reader, &sample, &error, error.count) == PBFFmpegReadResultSample)
            let first = try #require(sample?.takeRetainedValue())
            #expect(CMSampleBufferGetTotalSampleSize(first) > 0)
        }
    }
}
