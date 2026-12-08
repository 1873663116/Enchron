import AVFAudio
import Foundation
import Synchronization
import XCTest
@testable import GameStreaming

nonisolated final class StreamAudioChannelLayoutTests: XCTestCase {
    func testChannelLayoutTagsAndSurroundDownmix() throws {
        XCTAssertEqual(StreamAudioOutput.channelLayoutTag(channelCount: 2), kAudioChannelLayoutTag_Stereo)
        XCTAssertEqual(StreamAudioOutput.channelLayoutTag(channelCount: 6), kAudioChannelLayoutTag_WAVE_5_1_B)
        XCTAssertEqual(StreamAudioOutput.channelLayoutTag(channelCount: 8), kAudioChannelLayoutTag_WAVE_7_1)

        for channels in [6, 8] {
            let sampleRate = 48_000.0
            let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: StreamAudioOutput.channelLayoutTag(channelCount: channels)))
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, interleaved: false, channelLayout: layout)
            let engine = AVAudioEngine()
            let node = AVAudioSourceNode(format: format) { _, _, frameCount, bufferList in
                for buffer in UnsafeMutableAudioBufferListPointer(bufferList) {
                    guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                    for frame in 0..<Int(frameCount) { data[frame] = 0.5 }
                }
                return noErr
            }
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            let outFormat = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false))
            try engine.enableManualRenderingMode(.offline, format: outFormat, maximumFrameCount: 1024)
            try engine.start()
            defer { engine.stop() }
            let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 1024))
            var peak: Float = 0
            for _ in 0..<10 {
                guard try engine.renderOffline(1024, to: output) == .success, let data = output.floatChannelData else { continue }
                for ch in 0..<Int(output.format.channelCount) {
                    for frame in 0..<Int(output.frameLength) { peak = max(peak, abs(data[ch][frame])) }
                }
            }
            XCTAssertGreaterThan(peak, 0.01, "channels=\(channels) rendered silence")
        }
    }

    func testStreamAudioRingSPSCPrimingTrimOverflowAndPeak() {
        let ring = StreamAudioRing()
        ring.configure(
            sampleRate: 48_000,
            channels: 2,
            capacityFrames: 4800,
            primeFrames: 480,
            trimAboveFrames: 1440,
            trimToFrames: 720
        )
        XCTAssertEqual(ring.format.0, 48_000)
        XCTAssertEqual(ring.format.1, 2)

        let bufferList = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(bufferList.unsafeMutablePointer) }

        func readStereo(frames: Int) -> (left: [Float], right: [Float], silence: Bool) {
            var left = [Float](repeating: -1, count: frames)
            var right = [Float](repeating: -1, count: frames)
            var isSilence = ObjCBool(false)
            left.withUnsafeMutableBufferPointer { lPtr in
                right.withUnsafeMutableBufferPointer { rPtr in
                    bufferList[0] = AudioBuffer(
                        mNumberChannels: 1,
                        mDataByteSize: UInt32(frames * MemoryLayout<Float>.stride),
                        mData: lPtr.baseAddress
                    )
                    bufferList[1] = AudioBuffer(
                        mNumberChannels: 1,
                        mDataByteSize: UInt32(frames * MemoryLayout<Float>.stride),
                        mData: rPtr.baseAddress
                    )
                    ring.read(into: bufferList, frames: frames, isSilence: &isSilence)
                }
            }
            return (left, right, isSilence.boolValue)
        }

        let chunk240 = (0..<240).flatMap { index -> [Int16] in
            [Int16(index), Int16(-index - 1)]
        }
        chunk240.withUnsafeBufferPointer { ring.write($0, frames: 240) }
        XCTAssertEqual(ring.takePeakAbs(), 240)
        XCTAssertEqual(ring.takePeakAbs(), 0)

        let whilePriming = readStereo(frames: 240)
        XCTAssertTrue(whilePriming.silence)
        XCTAssertEqual(whilePriming.left[0], 0)
        XCTAssertEqual(ring.snapshot().underruns, 0)

        var peakChunk: [Int16] = []
        peakChunk.reserveCapacity(480)
        for index in 0..<240 {
            let leftSample = Int16(index + 240)
            let rightSample: Int16 = index == 100 ? Int16.min : Int16(-(index + 241))
            peakChunk.append(leftSample)
            peakChunk.append(rightSample)
        }
        peakChunk.withUnsafeBufferPointer { ring.write($0, frames: 240) }
        XCTAssertEqual(ring.takePeakAbs(), 32768)

        let firstRead = readStereo(frames: 240)
        XCTAssertFalse(firstRead.silence)
        XCTAssertEqual(firstRead.left[0], 0, accuracy: 1e-6)
        XCTAssertEqual(firstRead.left[239], Float(239) / 32768.0, accuracy: 1e-6)
        XCTAssertEqual(firstRead.right[239], Float(-240) / 32768.0, accuracy: 1e-6)

        for _ in 0..<7 {
            chunk240.withUnsafeBufferPointer { ring.write($0, frames: 240) }
        }
        _ = readStereo(frames: 240)
        let afterTrim = ring.snapshot()
        XCTAssertGreaterThan(afterTrim.trimmedFrames, 0)
        XCTAssertEqual(afterTrim.overflowFrames, 0)

        let hugeChunk = [Int16](repeating: 1000, count: 5000 * 2)
        hugeChunk.withUnsafeBufferPointer { ring.write($0, frames: 5000) }
        XCTAssertGreaterThan(ring.snapshot().overflowFrames, 0)
    }

    func testStreamAudioRingSPSCConcurrentThroughputAndZeroUnderruns() {
        let ring = StreamAudioRing()
        let sampleRate = 48_000
        let channels = 2
        let chunkFrames = 240
        let totalChunks = 2000
        let totalFrames = totalChunks * chunkFrames

        ring.configure(
            sampleRate: sampleRate,
            channels: channels,
            capacityFrames: 4800,
            primeFrames: 960,
            trimAboveFrames: 3600,
            trimToFrames: 1800
        )

        final class SPSCState: @unchecked Sendable {
            let producerDone = Atomic<Bool>(false)
            let mismatchCount = Atomic<Int>(0)
            let consumedFrames = Atomic<Int>(0)
        }
        let spscState = SPSCState()
        let group = DispatchGroup()
        let producerQueue = DispatchQueue(label: "test.spsc.audio.producer", qos: .userInteractive)
        let consumerQueue = DispatchQueue(label: "test.spsc.audio.consumer", qos: .userInteractive)

        var pcm = [Int16](repeating: 0, count: chunkFrames * channels)
        for chunk in 0..<4 {
            for frame in 0..<chunkFrames {
                let seq = chunk * chunkFrames + frame
                let leftSample = Int16(truncatingIfNeeded: (seq % 16_000) + 1)
                let rightSample = Int16(truncatingIfNeeded: -((seq % 16_000) + 1))
                pcm[frame * 2] = leftSample
                pcm[frame * 2 + 1] = rightSample
            }
            pcm.withUnsafeBufferPointer { ring.write($0, frames: chunkFrames) }
        }

        let started = DispatchTime.now().uptimeNanoseconds

        group.enter()
        producerQueue.async {
            var localPCM = [Int16](repeating: 0, count: chunkFrames * channels)
            for chunk in 4..<totalChunks {
                for frame in 0..<chunkFrames {
                    let seq = chunk * chunkFrames + frame
                    let leftSample = Int16(truncatingIfNeeded: (seq % 16_000) + 1)
                    let rightSample = Int16(truncatingIfNeeded: -((seq % 16_000) + 1))
                    localPCM[frame * 2] = leftSample
                    localPCM[frame * 2 + 1] = rightSample
                }
                while ring.snapshot().bufferedMilliseconds >= 50 {
                    sched_yield()
                }
                localPCM.withUnsafeBufferPointer { ring.write($0, frames: chunkFrames) }
            }
            spscState.producerDone.store(true, ordering: .releasing)
            group.leave()
        }

        group.enter()
        consumerQueue.async {
            let bufferList = AudioBufferList.allocate(maximumBuffers: 2)
            defer { free(bufferList.unsafeMutablePointer) }
            var left = [Float](repeating: 0, count: chunkFrames)
            var right = [Float](repeating: 0, count: chunkFrames)
            var expectedSeq = 0
            while expectedSeq < totalFrames {
                let done = spscState.producerDone.load(ordering: .acquiring)
                let bufferedMs = ring.snapshot().bufferedMilliseconds
                if !done && bufferedMs < 10 {
                    sched_yield()
                    continue
                }
                var isSilence = ObjCBool(false)
                left.withUnsafeMutableBufferPointer { lPtr in
                    right.withUnsafeMutableBufferPointer { rPtr in
                        bufferList[0] = AudioBuffer(
                            mNumberChannels: 1,
                            mDataByteSize: UInt32(chunkFrames * MemoryLayout<Float>.stride),
                            mData: lPtr.baseAddress
                        )
                        bufferList[1] = AudioBuffer(
                            mNumberChannels: 1,
                            mDataByteSize: UInt32(chunkFrames * MemoryLayout<Float>.stride),
                            mData: rPtr.baseAddress
                        )
                        ring.read(into: bufferList, frames: chunkFrames, isSilence: &isSilence)
                    }
                }
                if isSilence.boolValue {
                    spscState.mismatchCount.wrappingAdd(1, ordering: .relaxed)
                    continue
                }
                for frame in 0..<chunkFrames {
                    let seq = expectedSeq + frame
                    let expectedLeft = Float(Int16(truncatingIfNeeded: (seq % 16_000) + 1)) / 32768.0
                    let expectedRight = Float(Int16(truncatingIfNeeded: -((seq % 16_000) + 1))) / 32768.0
                    if abs(left[frame] - expectedLeft) > 1e-6 || abs(right[frame] - expectedRight) > 1e-6 {
                        spscState.mismatchCount.wrappingAdd(1, ordering: .relaxed)
                    }
                }
                expectedSeq += chunkFrames
                spscState.consumedFrames.store(expectedSeq, ordering: .relaxed)
            }
            group.leave()
        }

        let waitResult = group.wait(timeout: .now() + .seconds(10))
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- started) / 1_000_000
        XCTAssertEqual(waitResult, .success)
        XCTAssertEqual(spscState.consumedFrames.load(ordering: .relaxed), totalFrames)
        XCTAssertEqual(spscState.mismatchCount.load(ordering: .relaxed), 0)
        let stats = ring.snapshot()
        XCTAssertEqual(stats.underruns, 0)
        XCTAssertEqual(stats.overflowFrames, 0)
        XCTAssertEqual(stats.trimmedFrames, 0)
        XCTAssertLessThan(elapsedMs, 2000)
    }
}
