import Foundation
@testable import MediaSource
import Synchronization
import Testing

#if DEBUG
@Suite(.serialized)
struct MediaByteStreamLifecycleTests {
    @Test("retiring one playback stream leaves other streams readable")
    func independentStreamsSurviveRetirement() async throws {
        let source = DomainByteRangeSource(data: Data("0123456789".utf8))
        let first = try await MediaByteStreamServer(readChunkSize: 4).register(source: source, filename: "first.bin")
        let second = try await MediaByteStreamServer(readChunkSize: 4).register(source: source, filename: "second.bin")
        #expect(try await fetchByteRange("bytes=2-6", from: first.url).body == Data("23456".utf8))
        first.release()
        #expect(try await fetchByteRange("bytes=2-6", from: second.url).body == Data("23456".utf8))
        second.release()
    }

    @MainActor
    @Test("cancelling preparation releases its streams without touching unrelated content")
    func preparationRetiresOnlyOwnedStreams() async throws {
        let source = DomainByteRangeSource(data: Data("0123456789".utf8))
        let unrelatedServer = MediaByteStreamServer(readChunkSize: 4)
        let unrelated = try await unrelatedServer.register(source: source, filename: "image.bin")
        let preparation = MediaSourcePreparation()
        let playbackServer = MediaByteStreamServer(readChunkSize: 4)
        var resume: CheckedContinuation<Void, Never>?
        var retiredURLs: [URL] = []
        let old = Task {
            try await preparation.resolve {
                let video = try await playbackServer.register(source: source, filename: "video.bin")
                let subtitle = try await playbackServer.register(source: source, filename: "subtitle.bin")
                retiredURLs = [video.url, subtitle.url]
                await withCheckedContinuation { resume = $0 }
                return [video, subtitle]
            }
        }
        while resume == nil { await Task.yield() }
        preparation.cancel()
        resume?.resume()
        await #expect(throws: CancellationError.self) { _ = try await old.value }
        for url in retiredURLs {
            do {
                _ = try await fetchByteRange("bytes=2-6", from: url)
                Issue.record("The retired playback listener still accepts requests")
            } catch {
                #expect((error as? URLError)?.code == .cannotConnectToHost)
            }
        }
        #expect(try await fetchByteRange("bytes=2-6", from: unrelated.url).body == Data("23456".utf8))
        unrelated.release()
        await playbackServer.stopAndWait()
        await unrelatedServer.stopAndWait()
    }

    @Test("background teardown permits immediate reopen before old handles release")
    func backgroundTeardownPermitsImmediateReopen() async throws {
        let source = DomainByteRangeSource(data: Data("0123456789".utf8))
        let server = MediaByteStreamServer(readChunkSize: 4)
        let before = try await server.register(source: source, filename: "before.bin")
        #expect(try await fetchByteRange("bytes=2-6", from: before.url).body == Data("23456".utf8))
        server.stop()
        server.stop()
        let after = try await server.register(source: source, filename: "after.bin")
        before.release()
        for _ in 0..<3 {
            let served = try await fetchByteRange("bytes=2-6", from: after.url)
            #expect(served.statusCode == 206 && served.body == Data("23456".utf8))
        }
        after.release()
        await server.stopAndWait()
    }

    @Test("an active playback endpoint bundle moves to one fresh listener generation")
    func activeEndpointBundleRefreshesTogether() async throws {
        let source = DomainByteRangeSource(data: Data("0123456789".utf8))
        let server = MediaByteStreamServer(readChunkSize: 4)
        let video = try await server.register(source: source, filename: "video.bin")
        let subtitle = try await server.register(source: source, filename: "subtitle.vtt")
        let refreshed = try await MediaByteStreamHandle.refreshing([video, subtitle], restartingListeners: true)
        #expect(refreshed.count == 2 && refreshed[0].url != video.url && refreshed[1].url != subtitle.url)
        video.release()
        subtitle.release()
        for handle in refreshed {
            #expect(try await fetchByteRange("bytes=2-6", from: handle.url).body == Data("23456".utf8))
            handle.release()
        }
        await server.stopAndWait()
    }
}

@Suite(.serialized)
struct CapacityProbeTests {
    @Test("block size, prefetch depth, and cache limits derive from bandwidth and latency")
    func blockSizeAndPrefetchDerivation() async {
        let clock = SimulatedTestClock(step: 0.42)
        let largeCache = makeSimulatedPipeline(clock: clock, configuration: .init(cacheCapacityBytes: 512 * 1_024 * 1_024))
        _ = await largeCache.measureLatency()
        let snap1 = await largeCache.snapshot()
        let expected = Double(snap1.throughputBytesPerSecond) * 0.42
        #expect(snap1.blockSize > 64 * 1_024 && Double(snap1.blockSize) <= 512 * 1_024 * 1_024 / 8)
        if expected > 64 * 1_024 { #expect(abs(Double(snap1.blockSize) - expected) < expected * 0.5 + 1) }

        let smallCache = makeSimulatedPipeline(clock: SimulatedTestClock(step: 1.0), configuration: .init(blockSize: 256 * 1_024, cacheCapacityBytes: 16 * 1_024 * 1_024))
        _ = await smallCache.measureLatency()
        let snap2 = await smallCache.snapshot()
        #expect(snap2.blockSize > 0 && Int64(snap2.prefetchBlocks) * snap2.blockSize <= 16 * 1_024 * 1_024)

        let defaultPipeline = makeSimulatedPipeline(clock: SimulatedTestClock(step: 0.42))
        _ = await defaultPipeline.measureLatency()
        let snap3 = await defaultPipeline.snapshot()
        #expect((1...4).contains(snap3.prefetchBlocks))
    }

    @Test("capacity floor, latency round trip, and simulated bandwidth division")
    func capacityAndLatencyProbes() async throws {
        let floorClock = SimulatedTestClock(step: 0.262144)
        let floorPipeline = makeSimulatedPipeline(clock: floorClock)
        _ = await floorPipeline.measureCapacity(blocks: 2)
        let fast = await floorPipeline.snapshot().throughputBytesPerSecond
        #expect(fast > 10_000_000)
        floorClock.setStep(0.786432)
        _ = await floorPipeline.measureCapacity(blocks: 2)
        #expect(await floorPipeline.snapshot().throughputBytesPerSecond < fast)

        let latency = try #require(await makeSimulatedPipeline(clock: SimulatedTestClock(step: 0.12)).measureLatency())
        #expect(abs(latency - 0.12) < 0.02)

        let rate = try #require(await makeSimulatedPipeline(clock: SimulatedTestClock(step: 0.524288)).measureCapacity(blocks: 4))
        #expect(abs(rate - 8_000_000) < 8_000_000 * 0.05)
    }
}

@Suite(.serialized)
struct SourceProbeTests {
    @Test("probe separates latency and throughput across mixed sizes, concurrency, and small reads")
    func probeSeparation() throws {
        let latency = 0.3
        let throughput = 8_000_000.0

        var mixed = MediaReadPipeline.SourceProbe()
        var cursor = 0.0
        for size in [4_096, 262_144, 1_048_576, 4_194_304] {
            let duration = latency + Double(size) / throughput
            mixed.record(bytes: size, start: cursor, end: cursor + duration)
            cursor += duration
        }
        let mixedEst = try #require(mixed.estimate)
        #expect(abs(mixedEst.latencySeconds - latency) < latency * 0.1)
        #expect(abs(mixedEst.throughputBytesPerSecond - throughput) < throughput * 0.1)
        #expect(mixedEst.sampleCount == 4)

        var concurrent = MediaReadPipeline.SourceProbe()
        let block = 4_194_304.0
        concurrent.record(bytes: Int(block), start: 0, end: latency + block / throughput)
        let parallel = latency + block * 2 / throughput
        concurrent.record(bytes: Int(block), start: 1, end: 1 + parallel)
        concurrent.record(bytes: Int(block), start: 1, end: 1 + parallel)
        let concEst = try #require(concurrent.estimate)
        #expect(abs(concEst.latencySeconds - latency) < latency * 0.1 && abs(concEst.throughputBytesPerSecond - throughput) < throughput * 0.1)

        var smallReads = MediaReadPipeline.SourceProbe()
        cursor = latency + block / throughput
        smallReads.record(bytes: Int(block), start: 0, end: cursor)
        for _ in 0..<3 {
            let dur = latency + 4_096.0 / throughput
            smallReads.record(bytes: 4_096, start: cursor, end: cursor + dur)
            cursor += dur
        }
        let smallEst = try #require(smallReads.estimate)
        #expect(abs(smallEst.throughputBytesPerSecond - throughput) < throughput * 0.2 && abs(smallEst.latencySeconds - latency) < latency * 0.2)
    }

    @Test("recent rate, error rate, aggregate fallback, and minimum sample count")
    func probeEdgeCases() throws {
        var windowed = MediaReadPipeline.SourceProbe()
        windowed.record(bytes: 4_194_304, start: 0, end: 0.524)
        windowed.record(bytes: 4_194_304, start: 0.524, end: 1.048)
        #expect(abs(try #require(windowed.recentRate(window: 10, now: 1.048)) - 8_000_000) < 8_000_000 * 0.05)

        var pruned = MediaReadPipeline.SourceProbe()
        pruned.record(bytes: 8_388_608, start: 0, end: 1)
        pruned.record(bytes: 4_194_304, start: 10, end: 10.524)
        #expect(abs(try #require(pruned.recentRate(window: 2, now: 10.524)) - 8_000_000) < 8_000_000 * 0.05)

        var errors = MediaReadPipeline.SourceProbe()
        errors.record(bytes: 1_024, seconds: 0.2)
        #expect(errors.estimate == nil)
        errors.recordFailure()
        #expect(errors.estimate == nil)
        errors.record(bytes: 2_048, seconds: 0.3)
        errors.recordFailure()
        #expect(errors.estimate?.errorRate == 0.5)

        var identical = MediaReadPipeline.SourceProbe()
        for idx in 0..<4 { identical.record(bytes: 1_048_576, start: Double(idx) * 0.431, end: Double(idx + 1) * 0.431) }
        let idEst = try #require(identical.estimate)
        let expected = 4.0 * 1_048_576.0 / (4.0 * 0.431)
        #expect(abs(idEst.throughputBytesPerSecond - expected) < expected * 0.1 && idEst.latencySeconds >= 0 && idEst.latencySeconds < 0.1)
    }
}

final class SimulatedTestClock: Sendable {
    private let state: Mutex<(value: Double, step: Double, calls: Int)>
    private let stepTransform: (@Sendable (Int, Double) -> Double)?

    init(step: Double, stepTransform: (@Sendable (Int, Double) -> Double)? = nil) {
        state = Mutex((0.0, step, 0))
        self.stepTransform = stepTransform
    }

    func now() -> Double { state.withLock(\.value) }
    func setStep(_ next: Double) { state.withLock { $0.step = next } }
    func advance() {
        state.withLock {
            $0.value += stepTransform?($0.calls, $0.step) ?? $0.step
            $0.calls += 1
        }
    }
}

func makeSimulatedPipeline(
    clock: SimulatedTestClock,
    configuration: MediaReadPipeline.Configuration = .init(),
    contentLength: Int64 = 512 * 1_024 * 1_024,
    shouldAdvance: (@Sendable (Range<Int64>) -> Bool)? = nil
) -> MediaReadPipeline {
    MediaReadPipeline(
        configuration: configuration, contentLength: contentLength, clock: { clock.now() },
        backendRead: { range in
            if shouldAdvance?(range) ?? true { clock.advance() }
            return MediaByteRangeRead(data: Data(count: Int(range.count)), contentLength: nil, supportsSeeking: true)
        }
    )
}

func fetchByteRange(_ value: String, from url: URL, timeout: TimeInterval = 3) async throws -> (statusCode: Int, body: Data) {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = timeout
    config.timeoutIntervalForResource = timeout
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    var request = URLRequest(url: url)
    request.setValue(value, forHTTPHeaderField: "Range")
    let (body, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
    return (http.statusCode, body)
}
#endif

@Suite(.serialized)
struct MediaReadPipelineTests {
    private final class RangeCounter: Sendable {
        let len: Int64 = 4 * 1_024 * 1_024
        private let ranges = Mutex<[Range<Int64>]>([])
        var count: Int { ranges.withLock(\.count) }
        func count(of range: Range<Int64>) -> Int { ranges.withLock { $0.filter { $0 == range }.count } }
        func read(_ range: Range<Int64>) -> MediaByteRangeRead {
            ranges.withLock { $0.append(range) }
            return MediaByteRangeRead(data: Data((range.lowerBound..<range.upperBound).map { UInt8(truncatingIfNeeded: $0) }), contentLength: len, supportsSeeking: true)
        }
    }

    @Test("cached blocks, deduplicated concurrent reads, cross-block assembly, and miss prefetch")
    func pipelineCachingDeduplicationAssemblyAndPrefetch() async throws {
        let s1 = RangeCounter()
        let p1 = MediaReadPipeline(configuration: .init(blockSize: 262_144, maxConcurrentReads: 2, maxPrefetchBlocks: 1, prefetchTargetSeconds: 0.05), contentLength: s1.len, backendRead: s1.read)
        let first = try await p1.read(0..<1_024)
        let second = try await p1.read(0..<1_024)
        #expect(first.data == second.data && first.contentLength == s1.len && s1.count(of: 0..<262_144) == 1)

        let s2 = RangeCounter()
        let p2 = MediaReadPipeline(configuration: .init(blockSize: 262_144, maxConcurrentReads: 4, maxPrefetchBlocks: 1, prefetchTargetSeconds: 0.05), contentLength: s2.len, backendRead: s2.read)
        async let a = p2.read(0..<1_024)
        async let b = p2.read(1_024..<2_048)
        _ = try await (a, b)
        #expect(s2.count(of: 0..<262_144) == 1)

        let s3 = RangeCounter()
        let p3 = MediaReadPipeline(configuration: .init(blockSize: 4_096, maxConcurrentReads: 2, maxPrefetchBlocks: 1, prefetchTargetSeconds: 0.05), contentLength: s3.len, backendRead: s3.read)
        #expect(try await p3.read(4_000..<4_200).data == Data((4_000..<4_200).map { UInt8(truncatingIfNeeded: $0) }))
        #expect(s3.count(of: 0..<4_096) == 1 && s3.count(of: 4_096..<8_192) == 1)

        let s4 = RangeCounter()
        let p4 = MediaReadPipeline(configuration: .init(blockSize: 4_096, maxConcurrentReads: 2, maxPrefetchBlocks: 2, prefetchTargetSeconds: 0.05), contentLength: s4.len, backendRead: s4.read)
        _ = try await p4.read(0..<1_024)
        try await Task.sleep(for: .milliseconds(150))
        let cachedBlocks = await p4.snapshot().cachedBlocks
        #expect(s4.count >= 2 && cachedBlocks >= 2)
    }
}
