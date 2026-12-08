import Accelerate
@preconcurrency import AVFoundation
import Foundation

public struct AudioSpectrumFrame: Equatable, Sendable {
    public let presentationTimeSeconds: Double
    public let bands: [Float]

    public init(presentationTimeSeconds: Double, bands: [Float]) {
        self.presentationTimeSeconds = presentationTimeSeconds
        self.bands = bands
    }

    public static let silent = AudioSpectrumFrame(
        presentationTimeSeconds: 0,
        bands: Array(repeating: 0, count: AudioSpectrumAnalyzer.bandCount)
    )
}

final class AudioSpectrumAnalyzer: @unchecked Sendable {
    static let bandCount = 24

    private let queue = DispatchQueue(
        label: "com.enchron.playbackcore.audio-spectrum",
        qos: .userInteractive
    )
    private let stateLock = NSLock()
    private var isAnalysisPending = false
    private var lastSubmittedTime = -Double.infinity
    private var generation: UInt64 = 0
    private let minimumFrameInterval = 1.0 / 30.0

    private static let fastSampleCount = 512
    private static let dftMatrix512: [Float] = {
        let count = fastSampleCount
        let upperFrequencyRatio = 0.45
        let lowerFrequencyRatio = 2.0 / Double(count)
        let denom = Double(count - 1)
        var matrix = [Float](repeating: 0, count: bandCount * 2 * count)
        for band in 0..<bandCount {
            let progress = Double(band) / Double(max(1, bandCount - 1))
            let frequency = lowerFrequencyRatio
                * pow(upperFrequencyRatio / lowerFrequencyRatio, progress)
            let realRow = (band * 2) * count
            let imagRow = (band * 2 + 1) * count
            for index in 0..<count {
                let window = 0.5 - 0.5 * cos(2.0 * Double.pi * Double(index) / denom)
                let phase = 2.0 * Double.pi * frequency * Double(index)
                matrix[realRow + index] = Float(window * cos(phase))
                matrix[imagRow + index] = Float(-window * sin(phase))
            }
        }
        return matrix
    }()

    func submit(
        _ sampleBuffer: CMSampleBuffer,
        presentationTime: CMTime,
        handler: @escaping @Sendable (AudioSpectrumFrame) -> Void
    ) {
        guard presentationTime.isNumeric,
              CMSampleBufferGetNumSamples(sampleBuffer) >= 32 else { return }
        let presentationTimeSeconds = presentationTime.seconds
        let claimed: (generation: UInt64, previousTime: Double)? = stateLock.withLock {
            guard !isAnalysisPending,
                  presentationTimeSeconds - lastSubmittedTime >= minimumFrameInterval else {
                return nil
            }
            let previous = lastSubmittedTime
            isAnalysisPending = true
            lastSubmittedTime = presentationTimeSeconds
            return (generation, previous)
        }
        guard let claimed else { return }
        guard let samples = Self.copyMonoFloatSamples(from: sampleBuffer, limit: Self.fastSampleCount),
              samples.count >= 32 else {
            stateLock.withLock {
                if generation == claimed.generation {
                    isAnalysisPending = false
                    lastSubmittedTime = claimed.previousTime
                }
            }
            return
        }
        let submissionGeneration = claimed.generation
        queue.async { [weak self] in
            let frame = AudioSpectrumFrame(
                presentationTimeSeconds: presentationTimeSeconds,
                bands: Self.analyze(samples)
            )
            let shouldPublish = self?.stateLock.withLock { () -> Bool in
                guard self?.generation == submissionGeneration else { return false }
                self?.isAnalysisPending = false
                return true
            } ?? false
            if shouldPublish { handler(frame) }
        }
    }

    func reset() {
        stateLock.withLock {
            generation &+= 1
            isAnalysisPending = false
            lastSubmittedTime = -Double.infinity
        }
    }

    static func analyze(_ samples: [Float]) -> [Float] {
        guard samples.count >= 2 else { return Array(repeating: 0, count: bandCount) }
        let count = samples.count
        if count == fastSampleCount {
            var components = [Float](repeating: 0, count: bandCount * 2)
            vDSP_mmul(
                dftMatrix512,
                1,
                samples,
                1,
                &components,
                1,
                vDSP_Length(bandCount * 2),
                1,
                vDSP_Length(fastSampleCount)
            )
            let invCount = 1.0 / Float(fastSampleCount)
            return [Float](unsafeUninitializedCapacity: bandCount) { buffer, initializedCount in
                for band in 0..<bandCount {
                    let real = components[band * 2]
                    let imag = components[band * 2 + 1]
                    let magnitude = hypotf(real, imag) * invCount
                    let scaled = log10f(1.0 + magnitude * 80.0)
                    buffer[band] = min(1.0, max(0.0, scaled))
                }
                initializedCount = bandCount
            }
        }
        var windowed = [Float](repeating: 0, count: count)
        let denom = Double(count - 1)
        for index in 0..<count {
            let w = Float(0.5 - 0.5 * cos(2.0 * Double.pi * Double(index) / denom))
            windowed[index] = samples[index] * w
        }
        let upperFrequencyRatio = 0.45
        let lowerFrequencyRatio = 2.0 / Double(count)
        let invCount = 1.0 / Double(count)
        return [Float](unsafeUninitializedCapacity: bandCount) { buffer, initializedCount in
            windowed.withUnsafeBufferPointer { ptr in
                for band in 0..<bandCount {
                    let progress = Double(band) / Double(max(1, bandCount - 1))
                    let frequency = lowerFrequencyRatio
                        * pow(upperFrequencyRatio / lowerFrequencyRatio, progress)
                    let omega = 2.0 * Double.pi * frequency
                    let cosW = cos(omega)
                    let sinW = sin(omega)
                    let coeff = 2.0 * cosW
                    var s1 = 0.0
                    var s2 = 0.0
                    for index in 0..<count {
                        let s0 = Double(ptr[index]) + coeff * s1 - s2
                        s2 = s1
                        s1 = s0
                    }
                    let real = s1 - s2 * cosW
                    let imag = s2 * sinW
                    let magnitude = hypot(real, imag) * invCount
                    buffer[band] = Float(min(1.0, max(0.0, log10(1.0 + magnitude * 80.0))))
                }
            }
            initializedCount = bandCount
        }
    }

    private static func copyMonoFloatSamples(
        from sampleBuffer: CMSampleBuffer,
        limit: Int
    ) -> [Float]? {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let description = CMAudioFormatDescriptionGetStreamBasicDescription(format),
              description.pointee.mFormatID == kAudioFormatLinearPCM,
              description.pointee.mBitsPerChannel == 32,
              description.pointee.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return nil
        }
        let channelCount = max(1, Int(description.pointee.mChannelsPerFrame))
        let frameCount = min(limit, CMSampleBufferGetNumSamples(sampleBuffer))
        guard frameCount > 0 else { return nil }
        var lengthAtOffset = 0
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        ) == noErr,
        let dataPointer,
        totalLength >= frameCount * channelCount * MemoryLayout<Float>.size else {
            return nil
        }
        let floats = UnsafeRawPointer(dataPointer).assumingMemoryBound(to: Float.self)
        return (0..<frameCount).map { frame in
            let base = frame * channelCount
            let total = (0..<channelCount).reduce(Float.zero) { sum, channel in
                sum + floats[base + channel]
            }
            return total / Float(channelCount)
        }
    }
}

extension SampleBufferPlaybackSession {
    func enqueueAudioSpectrumFrame(_ frame: AudioSpectrumFrame) {
        audioSpectrumFramesLock.withLock {
            audioSpectrumFrames.append(frame)
            if audioSpectrumFrames.count > 90 {
                audioSpectrumFrames.removeFirst(audioSpectrumFrames.count - 90)
            }
        }
    }

    func publishAudioSpectrumFrame(at time: CMTime) {
        guard mediaKind == .audioOnly, time.isNumeric else { return }
        let frame = audioSpectrumFramesLock.withLock { () -> AudioSpectrumFrame? in
            guard let index = audioSpectrumFrames.lastIndex(where: {
                $0.presentationTimeSeconds <= time.seconds + 0.03
            }) else { return nil }
            let frame = audioSpectrumFrames[index]
            if index > 0 {
                audioSpectrumFrames.removeFirst(index)
            }
            return frame
        }
        if let frame { onAudioSpectrumFrameChange?(frame) }
    }

    func resetAudioSpectrum() {
        audioSpectrumAnalyzer.reset()
        audioSpectrumFramesLock.withLock { audioSpectrumFrames.removeAll(keepingCapacity: true) }
        onAudioSpectrumFrameChange?(.silent)
    }
}
