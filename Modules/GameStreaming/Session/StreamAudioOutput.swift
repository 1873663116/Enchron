import AVFAudio
import Foundation
import Synchronization

final class StreamAudioOutput: @unchecked Sendable {
    struct Stats {
        var bufferedMilliseconds: Double
        var underruns: Int64
        var overflowFrames: Int64
        var trimmedFrames: Int64
        var engineRunning: Bool
        var engineStarts: Int64
    }
    private static let capacitySeconds = 0.100
    private static let primeSeconds = 0.020
    private static let trimAboveSeconds = 0.060
    private static let trimToSeconds = 0.030
    static func channelLayoutTag(channelCount: Int) -> AudioChannelLayoutTag {
        switch channelCount {
        case 2: kAudioChannelLayoutTag_Stereo
        case 6: kAudioChannelLayoutTag_WAVE_5_1_B
        case 8: kAudioChannelLayoutTag_WAVE_7_1
        default: kAudioChannelLayoutTag_DiscreteInOrder | AudioChannelLayoutTag(channelCount)
        }
    }
    private let ring = StreamAudioRing()
    private let queue = DispatchQueue(label: "app.enchron.stream-session.audio-output")
    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private var configuredFormat: (sampleRate: Int, channels: Int)?
    private var observers: [NSObjectProtocol] = []
    private var stopped = false
    private let engineStarts = Atomic<Int64>(0)
    private let engineRunning = Atomic<Bool>(false)
    private let lastEngineRecoveryNanoseconds = Atomic<UInt64>(0)
    var onEvent: (@Sendable (String) -> Void)?
    func enqueue(pcm: Data, channels: Int, sampleRate: Int, frameCount: Int) {
        guard channels > 0, sampleRate > 0, frameCount > 0,
              pcm.count == frameCount * channels * MemoryLayout<Int16>.size else { return }
        if ring.format != (sampleRate, channels) {
            ring.configure(
                sampleRate: sampleRate,
                channels: channels,
                capacityFrames: Int(Double(sampleRate) * Self.capacitySeconds),
                primeFrames: Int(Double(sampleRate) * Self.primeSeconds),
                trimAboveFrames: Int(Double(sampleRate) * Self.trimAboveSeconds),
                trimToFrames: Int(Double(sampleRate) * Self.trimToSeconds)
            )
            queue.async { [weak self] in
                self?.configureEngine(sampleRate: sampleRate, channels: channels)
            }
        }
        pcm.withUnsafeBytes { raw in
            ring.write(raw.bindMemory(to: Int16.self), frames: frameCount)
        }
        recoverEngineIfStopped()
    }
    private func recoverEngineIfStopped() {
        guard !engineRunning.load(ordering: .relaxed) else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now &- lastEngineRecoveryNanoseconds.load(ordering: .relaxed) >= 1_000_000_000 else { return }
        lastEngineRecoveryNanoseconds.store(now, ordering: .relaxed)
        queue.async { [weak self] in
            guard let self, !self.stopped, self.sourceNode != nil, !self.engine.isRunning else { return }
            do {
                try AVAudioSession.sharedInstance().setActive(true)
            } catch { self.onEvent?("audio session reactivation failed error=\(error.localizedDescription)") }
            self.startEngine(reason: "framesWithoutEngine")
        }
    }
    func takePeakAbs() -> Int32 {
        ring.takePeakAbs()
    }
    func stats() -> Stats {
        let snapshot = ring.snapshot()
        return Stats(
            bufferedMilliseconds: snapshot.bufferedMilliseconds,
            underruns: snapshot.underruns,
            overflowFrames: snapshot.overflowFrames,
            trimmedFrames: snapshot.trimmedFrames,
            engineRunning: engineRunning.load(ordering: .relaxed),
            engineStarts: engineStarts.load(ordering: .relaxed)
        )
    }
    func stop() {
        queue.sync {
            stopped = true
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
            engine.stop()
            engineRunning.store(false, ordering: .relaxed)
        }
    }
    private func configureEngine(sampleRate: Int, channels: Int) {
        guard !stopped else { return }
        guard configuredFormat.map({ $0 != (sampleRate, channels) }) ?? true else { return }
        let layout = AVAudioChannelLayout(layoutTag: Self.channelLayoutTag(channelCount: channels))
        guard let layout else { return }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate), interleaved: false, channelLayout: layout)
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback)
            try session.setPreferredSampleRate(Double(sampleRate))
            try session.setPreferredIOBufferDuration(0.005)
            try session.setActive(true)
        } catch { onEvent?("audio session activation failed error=\(error.localizedDescription)") }
        if let sourceNode { engine.stop(); engine.detach(sourceNode) }
        let ring = self.ring
        let node = AVAudioSourceNode(format: format) { isSilence, _, frameCount, bufferList in
            ring.read(into: UnsafeMutableAudioBufferListPointer(bufferList), frames: Int(frameCount), isSilence: isSilence)
            return noErr
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        sourceNode = node
        configuredFormat = (sampleRate, channels)
        installObservers()
        startEngine(reason: "configure")
        onEvent?("audio output configured rate=\(sampleRate) channels=\(channels)" + " ioBuffer=\(session.ioBufferDuration) hwRate=\(session.sampleRate)")
    }
    private func startEngine(reason: String) {
        guard !stopped, sourceNode != nil else { return }
        do {
            engine.prepare()
            try engine.start()
            engineStarts.wrappingAdd(1, ordering: .relaxed)
            engineRunning.store(true, ordering: .relaxed)
            onEvent?("audio engine start reason=\(reason)")
        } catch { engineRunning.store(false, ordering: .relaxed); onEvent?("audio engine start failed reason=\(reason) error=\(error.localizedDescription)") }
    }
    private func installObservers() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.startEngine(reason: "configurationChange") }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let self else { return }
            let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let rawReason = notification.userInfo?["AVAudioSessionInterruptionReasonKey"] as? UInt
            self.onEvent?("audio interruption type=\(rawType.map(String.init) ?? "none")" + " reason=\(rawReason.map(String.init) ?? "none")")
            guard rawType.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) == .ended else { self.engineRunning.store(false, ordering: .relaxed); return }
            self.queue.async { try? AVAudioSession.sharedInstance().setActive(true); self.startEngine(reason: "interruptionEnded") }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                guard let format = self.configuredFormat else { return }
                self.configuredFormat = nil
                self.configureEngine(sampleRate: format.sampleRate, channels: format.channels)
            }
        })
    }
}

final class StreamAudioRing: @unchecked Sendable {
    struct Snapshot {
        var bufferedMilliseconds: Double
        var underruns: Int64
        var overflowFrames: Int64
        var trimmedFrames: Int64
    }
    private final class BufferSlot: @unchecked Sendable {
        let sampleRate: Int
        let channels: Int
        let logicalCapacity: Int
        let storageCapacity: Int
        let mask: Int
        let primeFrames: Int
        let trimAboveFrames: Int
        let trimToFrames: Int
        let storage: UnsafeMutablePointer<Float>
        let writeIndex = Atomic<Int>(0)
        let readIndex = Atomic<Int>(0)
        let priming = Atomic<Bool>(true)
        let underruns = Atomic<Int64>(0)
        let overflowFrames = Atomic<Int64>(0)
        let trimmedFrames = Atomic<Int64>(0)
        let peakAbs = Atomic<Int32>(0)

        init(sampleRate: Int, channels: Int, capacityFrames: Int, primeFrames: Int, trimAboveFrames: Int, trimToFrames: Int) {
            let logical = max(capacityFrames, 1)
            let storageCap = Self.nextPowerOfTwo(logical)
            self.sampleRate = sampleRate
            self.channels = channels
            self.logicalCapacity = logical
            self.storageCapacity = storageCap
            self.mask = storageCap - 1
            self.primeFrames = min(max(primeFrames, 0), logical)
            self.trimAboveFrames = min(max(trimAboveFrames, 0), logical)
            self.trimToFrames = min(max(trimToFrames, 0), self.trimAboveFrames)
            let totalFloats = max(storageCap * max(channels, 1), 1)
            self.storage = UnsafeMutablePointer<Float>.allocate(capacity: totalFloats)
            self.storage.initialize(repeating: 0, count: totalFloats)
        }

        deinit {
            storage.deinitialize(count: max(storageCapacity * max(channels, 1), 1))
            storage.deallocate()
        }

        private static func nextPowerOfTwo(_ value: Int) -> Int {
            var power = 1
            while power < value { power <<= 1 }
            return power
        }

        private func recordPeak(_ candidate: Int32) {
            var current = peakAbs.load(ordering: .relaxed)
            while candidate > current {
                let (exchanged, original) = peakAbs.compareExchange(
                    expected: current,
                    desired: candidate,
                    ordering: .relaxed
                )
                if exchanged { return }
                current = original
            }
        }

        func write(_ samples: UnsafeBufferPointer<Int16>, frames: Int) {
            guard channels > 0, frames > 0, samples.count >= frames * channels else { return }
            let readPos = readIndex.load(ordering: .acquiring)
            let writePos = writeIndex.load(ordering: .relaxed)
            let buffered = writePos - readPos
            let free = max(0, logicalCapacity - buffered)
            let accepted = min(frames, free)
            if accepted < frames {
                overflowFrames.wrappingAdd(Int64(frames - accepted), ordering: .relaxed)
            }
            let scale: Float = 1.0 / 32768.0
            var localPeak: Int32 = 0
            if accepted > 0 {
                let cap = storageCapacity
                let mask = self.mask
                if channels == 2 {
                    let left = storage
                    let right = storage.advanced(by: cap)
                    var pos = writePos
                    for frame in 0..<accepted {
                        let src = frame &* 2
                        let s0 = Int32(samples[src])
                        let s1 = Int32(samples[src &+ 1])
                        let m0 = s0 < 0 ? -s0 : s0
                        let m1 = s1 < 0 ? -s1 : s1
                        if m0 > localPeak { localPeak = m0 }
                        if m1 > localPeak { localPeak = m1 }
                        let slotIndex = pos & mask
                        left[slotIndex] = Float(s0) * scale
                        right[slotIndex] = Float(s1) * scale
                        pos &+= 1
                    }
                } else {
                    var pos = writePos
                    for frame in 0..<accepted {
                        let src = frame &* channels
                        let slotIndex = pos & mask
                        for channel in 0..<channels {
                            let sample = Int32(samples[src &+ channel])
                            let magnitude = sample < 0 ? -sample : sample
                            if magnitude > localPeak { localPeak = magnitude }
                            storage[channel &* cap &+ slotIndex] = Float(sample) * scale
                        }
                        pos &+= 1
                    }
                }
                writeIndex.store(writePos &+ accepted, ordering: .releasing)
            }
            if accepted < frames {
                let start = accepted &* channels
                let end = frames &* channels
                for index in start..<end {
                    let sample = Int32(samples[index])
                    let magnitude = sample < 0 ? -sample : sample
                    if magnitude > localPeak { localPeak = magnitude }
                }
            }
            recordPeak(localPeak)
        }

        func read(into buffers: UnsafeMutableAudioBufferListPointer, frames: Int, isSilence: UnsafeMutablePointer<ObjCBool>) {
            guard frames > 0 else {
                isSilence.pointee = ObjCBool(true)
                return
            }
            let writePos = writeIndex.load(ordering: .acquiring)
            var readPos = readIndex.load(ordering: .relaxed)
            var buffered = writePos - readPos
            if priming.load(ordering: .relaxed) {
                if buffered >= max(primeFrames, 1) {
                    priming.store(false, ordering: .relaxed)
                } else {
                    StreamAudioRing.fillSilence(buffers: buffers, frames: frames)
                    isSilence.pointee = ObjCBool(true)
                    return
                }
            }
            var didAdvance = false
            if buffered > trimAboveFrames {
                let excess = buffered - trimToFrames
                readPos &+= excess
                buffered = trimToFrames
                trimmedFrames.wrappingAdd(Int64(excess), ordering: .relaxed)
                didAdvance = true
            }
            let available = min(frames, buffered)
            if available < frames, channels > 0 {
                underruns.wrappingAdd(1, ordering: .relaxed)
                priming.store(true, ordering: .relaxed)
            }
            if available > 0 {
                let cap = storageCapacity
                let startSlot = readPos & mask
                let firstSpan = min(available, cap - startSlot)
                let secondSpan = available - firstSpan
                let tailSilence = frames - available
                let floatStride = MemoryLayout<Float>.stride
                for (channel, buffer) in buffers.enumerated() {
                    guard let rawData = buffer.mData else { continue }
                    if channel < channels {
                        let channelStorage = storage.advanced(by: channel &* cap)
                        rawData.copyMemory(from: UnsafeRawPointer(channelStorage.advanced(by: startSlot)), byteCount: firstSpan &* floatStride)
                        if secondSpan > 0 {
                            rawData.advanced(by: firstSpan &* floatStride).copyMemory(from: UnsafeRawPointer(channelStorage), byteCount: secondSpan &* floatStride)
                        }
                        if tailSilence > 0 {
                            rawData.advanced(by: available &* floatStride).assumingMemoryBound(to: Float.self).initialize(repeating: 0, count: tailSilence)
                        }
                    } else {
                        rawData.assumingMemoryBound(to: Float.self).initialize(repeating: 0, count: frames)
                    }
                }
                readPos &+= available
                didAdvance = true
            } else {
                StreamAudioRing.fillSilence(buffers: buffers, frames: frames)
            }
            if didAdvance {
                readIndex.store(readPos, ordering: .releasing)
            }
            isSilence.pointee = ObjCBool(available == 0)
        }

        func snapshot() -> Snapshot {
            let writePos = writeIndex.load(ordering: .relaxed)
            let readPos = readIndex.load(ordering: .relaxed)
            let bufferedFrames = max(0, writePos - readPos)
            return Snapshot(
                bufferedMilliseconds: sampleRate > 0
                    ? Double(bufferedFrames) * 1000 / Double(sampleRate)
                    : 0,
                underruns: underruns.load(ordering: .relaxed),
                overflowFrames: overflowFrames.load(ordering: .relaxed),
                trimmedFrames: trimmedFrames.load(ordering: .relaxed)
            )
        }
    }

    private let activeSlotAddress = Atomic<Int>(0)
    private let configLock = NSLock()
    private var ownedSlots: [BufferSlot] = []

    private func currentSlot() -> BufferSlot? {
        let address = activeSlotAddress.load(ordering: .acquiring)
        guard address != 0, let pointer = UnsafeRawPointer(bitPattern: address) else { return nil }
        return Unmanaged<BufferSlot>.fromOpaque(pointer).takeUnretainedValue()
    }

    private static func fillSilence(buffers: UnsafeMutableAudioBufferListPointer, frames: Int) {
        guard frames > 0 else { return }
        for buffer in buffers {
            guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            data.initialize(repeating: 0, count: frames)
        }
    }

    var format: (Int, Int) {
        guard let slot = currentSlot() else { return (0, 0) }
        return (slot.sampleRate, slot.channels)
    }

    func configure(sampleRate: Int, channels: Int, capacityFrames: Int, primeFrames: Int, trimAboveFrames: Int, trimToFrames: Int) {
        let slot = BufferSlot(
            sampleRate: sampleRate,
            channels: channels,
            capacityFrames: capacityFrames,
            primeFrames: primeFrames,
            trimAboveFrames: trimAboveFrames,
            trimToFrames: trimToFrames
        )
        let address = Int(bitPattern: Unmanaged.passUnretained(slot).toOpaque())
        configLock.withLock {
            ownedSlots.append(slot)
            activeSlotAddress.store(address, ordering: .releasing)
        }
    }

    func write(_ samples: UnsafeBufferPointer<Int16>, frames: Int) {
        currentSlot()?.write(samples, frames: frames)
    }

    func read(into buffers: UnsafeMutableAudioBufferListPointer, frames: Int, isSilence: UnsafeMutablePointer<ObjCBool>) {
        guard let slot = currentSlot() else {
            Self.fillSilence(buffers: buffers, frames: frames)
            isSilence.pointee = ObjCBool(true)
            return
        }
        slot.read(into: buffers, frames: frames, isSilence: isSilence)
    }

    func takePeakAbs() -> Int32 {
        currentSlot()?.peakAbs.exchange(0, ordering: .relaxed) ?? 0
    }

    func snapshot() -> Snapshot {
        currentSlot()?.snapshot() ?? Snapshot(bufferedMilliseconds: 0, underruns: 0, overflowFrames: 0, trimmedFrames: 0)
    }
}
