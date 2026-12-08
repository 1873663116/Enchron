import AVFAudio
import AVFoundation
import CoreMedia
import Foundation
import SampleBufferRendering
import Synchronization

struct PendingVideoRingBuffer<Element> {
    private var storage: [Element?]
    private var headIndex: Int = 0
    private(set) var count: Int = 0

    init(minimumCapacity: Int = 16) {
        let cap = Self.nextPowerOfTwo(max(minimumCapacity, 2))
        self.storage = Array(repeating: nil, count: cap)
    }

    var isEmpty: Bool { count == 0 }

    var first: Element? {
        guard count > 0 else { return nil }
        return storage[headIndex]
    }

    mutating func append(_ element: Element) {
        if count == storage.count { grow() }
        let tailIndex = (headIndex + count) & (storage.count - 1)
        storage[tailIndex] = element
        count += 1
    }

    @discardableResult
    mutating func popFirst() -> Element? {
        guard count > 0 else { return nil }
        let element = storage[headIndex]
        storage[headIndex] = nil
        headIndex = (headIndex + 1) & (storage.count - 1)
        count -= 1
        if count == 0 { headIndex = 0 }
        return element
    }

    mutating func removeFirst(_ k: Int) {
        let toRemove = min(max(k, 0), count)
        guard toRemove > 0 else { return }
        let mask = storage.count - 1
        for _ in 0..<toRemove {
            storage[headIndex] = nil
            headIndex = (headIndex + 1) & mask
        }
        count -= toRemove
        if count == 0 { headIndex = 0 }
    }

    mutating func removeAll() {
        guard count > 0 else { return }
        let mask = storage.count - 1
        for offset in 0..<count {
            storage[(headIndex + offset) & mask] = nil
        }
        headIndex = 0
        count = 0
    }

    @discardableResult
    mutating func removeMatching(_ predicate: (Element) -> Bool) -> Element? {
        guard count > 0 else { return nil }
        if let firstElement = storage[headIndex], predicate(firstElement) {
            return popFirst()
        }
        let mask = storage.count - 1
        for offset in 1..<count {
            let index = (headIndex + offset) & mask
            if let candidate = storage[index], predicate(candidate) {
                for shift in offset..<(count - 1) {
                    let dst = (headIndex + shift) & mask
                    let src = (headIndex + shift + 1) & mask
                    storage[dst] = storage[src]
                }
                storage[(headIndex + count - 1) & mask] = nil
                count -= 1
                return candidate
            }
        }
        return nil
    }

    private mutating func grow() {
        let oldCapacity = storage.count
        let newCapacity = oldCapacity * 2
        var next: [Element?] = Array(repeating: nil, count: newCapacity)
        let mask = oldCapacity - 1
        for offset in 0..<count {
            next[offset] = storage[(headIndex + offset) & mask]
        }
        storage = next
        headIndex = 0
    }

    private static func nextPowerOfTwo(_ value: Int) -> Int {
        var power = 1
        while power < value { power <<= 1 }
        return power
    }
}

public final class StreamSessionCoordinator: @unchecked Sendable {
    public let sessionID: SessionID
    public let hostID: HostID
    public let appID: AppID
    public let hostName: String
    public let appName: String
    private let backend: any BackendSession
    private let options: StreamOptions
    private let stateLock = NSLock()
    private var snapshotStorage: SessionSnapshot
    private var sessionEndRecorded = false
    private var deliverQueue = DispatchQueue(label: "app.enchron.stream-session.deliver", qos: .userInteractive)
    private let audioSessionQueryQueue = DispatchQueue(label: "app.enchron.stream-session.audio-session")
    private let audioSessionCacheLock = NSLock()
    private var audioSessionCache: (volume: Float, channels: Int, route: String, category: String) =
        (1, 2, "none", "playback")
    private var diagnosticsTimer: DispatchSourceTimer?
    public var onSnapshot: (@Sendable (SessionSnapshot) -> Void)?
    public var onBindingChange: (@Sendable (StreamRenderBinding) -> Void)?
    private var synchronizer = AVSampleBufferRenderSynchronizer()
    private var videoRenderer = AVSampleBufferVideoRenderer()
    private var videoSink: AVSampleBufferRendererInputSink
    private var pumpTimer: DispatchSourceTimer?
    private var pumpActive = false
    private weak var readinessRenderer: AVSampleBufferVideoRenderer?
    private var readinessWaitStartNanoseconds: UInt64 = 0
    private var maxPumpGapMilliseconds: Double = 0
    private let audioOutput = StreamAudioOutput()
    private var renderingEventObservationActive = false
    private var graphVersion = 1
    private let videoQueueLock = NSLock()
    private struct PendingVideoFrame {
        let id: UInt64
        let sample: CMSampleBuffer
        let presentationTimeUs: Int64
        let arrivalNanoseconds: UInt64
    }

    private func popHeadLockedIfExpected(id: UInt64) -> Bool {
        guard let current = pendingVideo.first, current.id == id else { return false }
        _ = pendingVideo.popFirst()
        queueDepthAtomic.store(pendingVideo.count, ordering: .releasing)
        return true
    }

    private func removePendingFrame(id: UInt64) {
        videoQueueLock.withLock {
            _ = pendingVideo.removeMatching { $0.id == id }
            queueDepthAtomic.store(pendingVideo.count, ordering: .releasing)
        }
    }

    private var pendingVideo = PendingVideoRingBuffer<PendingVideoFrame>(minimumCapacity: 16)
    private var pendingFrameSequence: UInt64 = 0
    private static let pendingVideoLimit = 8
    private static let pendingVideoKeep = 2
    private var recoveringFromRendererFailure = false
    private var lastSampledPresentedCount: Int64 = 0
    private var lastSampledVideoBytes: Int64 = 0
    private var lastSampledVideoOutcomes: (warnings: Int64, flush: Int64, requiresFlush: Int64, failed: Int64, decodeWarnings: Int64) = (0, 0, 0, 0, 0)
    private var lastSampledReceivedFrames: Int64 = 0
    private var requestedFrameRate = 0
    private var lowDeliverySeconds = 0
    private var streamingStableSeconds = 0
    private var didSignalHostFrameRateMismatch = false
    public var onHostFrameRateMismatch: (@Sendable () -> Void)?
    private var lastSampledAudioOutcomes: (short: Int64, long: Int64, other: Int64, underruns: Int64, overflowFrames: Int64) = (0, 0, 0, 0, 0)
    private var lastSampledGaps: (decoded: Int64, videoGap: Int64, audioGap: Int64, ptsGap: Int64) = (0, 0, 0, 0)
    private var flushingRenderer = false
    private var lastCancelledByFlushIdrAt = Date.distantPast
    private var decodeFailureStreak = 0
    private var lastDecodeFailureAt = Date.distantPast
    private var decodeFailureIdrRequested = false
    private var decodeFailureRebuildRequested = false
    private enum DecodeFailureEscalation {
        case none
        case requestIdr
        case rebuild
    }
    private var videoDeliveryStartedAt: Date?
    private var surfaceBindingRevision: Int?
    private var surfaceHasBound = false
    private var lastAwaitingSurfaceReport = Date.distantPast
    private var frameBufferHoldSeconds: Double { 1.5 / Double(max(options.frameRate, 1)) }
    private var videoStatsTimer: DispatchSourceTimer?
    private var terminatedFallback: DispatchWorkItem?
    private var counters = Counters()
    private let gamepadInput = StreamGamepadInput()
    private let mouseInput = StreamMouseInput()
    private let surfaceBoundAtomic = Atomic<Bool>(false)
    private let activityCodeAtomic = Atomic<UInt8>(0)
    private let queueDepthAtomic = Atomic<Int>(0)
    private let lastReportedQueueDepthAtomic = Atomic<Int>(0)
    private let presentedAtomic = Atomic<Int64>(0)
    private let lastPresentedTimestampMsAtomic = Atomic<Int64>(-1)
    private let framesEnqueuedWithoutSurfaceAtomic = Atomic<Int64>(0)
    private let videoBytesAtomic = Atomic<Int64>(0)
    private let videoFramesDecodedAtomic = Atomic<Int64>(0)
    private let videoEnqueueWarningsAtomic = Atomic<Int64>(0)
    private let videoEnqueueRequiresFlushAtomic = Atomic<Int64>(0)
    private let videoEnqueueFailedAtomic = Atomic<Int64>(0)
    private let staleFramesDroppedAtomic = Atomic<Int64>(0)
    private let framesHeldByBufferAtomic = Atomic<Int64>(0)
    private let bufferHoldMaxMillisecondsAtomic = Atomic<UInt64>(0)
    private let videoGapCountAtomic = Atomic<Int64>(0)
    private let videoGapMaxMillisecondsAtomic = Atomic<UInt64>(0)
    private let videoPTSGapCountAtomic = Atomic<Int64>(0)
    private let videoPTSGapMaxMillisecondsAtomic = Atomic<UInt64>(0)
    private let lastVideoPresentationSecondsAtomic = Atomic<UInt64>(0)
    private let lastVideoSampleNanosecondsAtomic = Atomic<UInt64>(0)
    private let audioFramesReceivedAtomic = Atomic<Int64>(0)
    private let audioFramesEnqueuedAtomic = Atomic<Int64>(0)
    private let audioFramesDroppedAtomic = Atomic<Int64>(0)
    private let audioFramesShortAtomic = Atomic<Int64>(0)
    private let audioFramesLongAtomic = Atomic<Int64>(0)
    private let audioFramesOtherAtomic = Atomic<Int64>(0)
    private let audioGapCountAtomic = Atomic<Int64>(0)
    private let audioGapMaxMillisecondsAtomic = Atomic<UInt64>(0)
    private let lastAudioFrameNanosecondsAtomic = Atomic<UInt64>(0)
    private let audioPeakAbsAtomic = Atomic<Int32>(0)
    private let mouseEventsAtomic = Atomic<Int64>(0)
    private let scrollEventsAtomic = Atomic<Int64>(0)
    private let keyboardEventsAtomic = Atomic<Int64>(0)
    private let gamepadEventsAtomic = Atomic<Int64>(0)
    private let controllerFlagsAtomic = Atomic<Int32>(0)
    private let idrRequestsAtomic = Atomic<Int64>(0)

    private struct Counters {
        var decodeRecoveries: Int64 = 0
        var packetsReceived: Int64 = 0
        var networkDroppedFrames: Int64 = 0
        var duplicatedFrames: Int64 = 0
        var framesAwaitingSurface: Int64 = 0
        var videoEnqueueCancelledByFlush: Int64 = 0
        var videoDecodeWarnings: Int64 = 0
    }
    private var pressedKeys: Set<UInt32> = []
    private var pressedButtons: Set<Int32> = []
    public init(sessionID: SessionID, hostID: HostID, appID: AppID, hostName: String, appName: String, options: StreamOptions, backend: any BackendSession) {
        self.sessionID = sessionID; self.hostID = hostID; self.appID = appID; self.hostName = hostName; self.appName = appName; self.options = options; self.backend = backend
        let sink = AVSampleBufferRendererInputSink(receiver: synchronizer.sampleBufferReceiver(adding: videoRenderer))
        videoSink = sink
        snapshotStorage = SessionSnapshot(id: sessionID, hostID: hostID, appID: appID, hostName: hostName, appName: appName, state: .connecting(stage: "starting"), requested: options)
    }
    public var binding: StreamRenderBinding { StreamRenderBinding(sessionID: sessionID, version: graphVersion, videoRenderer: videoRenderer) }
    public var snapshot: SessionSnapshot {
        stateLock.withLock { materializedSnapshotLocked() }
    }
    private func materializedSnapshotLocked() -> SessionSnapshot {
        var copy = snapshotStorage
        copy.diagnostics.framesPresented = presentedAtomic.load(ordering: .relaxed)
        let lastPts = lastPresentedTimestampMsAtomic.load(ordering: .relaxed)
        copy.diagnostics.lastPresentedTimestampMs = lastPts >= 0 ? lastPts : nil
        copy.diagnostics.duplicatedFrames = counters.duplicatedFrames
        copy.diagnostics.queueDepth = queueDepthAtomic.load(ordering: .relaxed)
        copy.diagnostics.idrRequests = idrRequestsAtomic.load(ordering: .relaxed)
        copy.diagnostics.audioFramesReceived = audioFramesReceivedAtomic.load(ordering: .relaxed)
        copy.diagnostics.audioFramesEnqueued = audioFramesEnqueuedAtomic.load(ordering: .relaxed)
        copy.diagnostics.audioFramesDropped = audioFramesDroppedAtomic.load(ordering: .relaxed)
        copy.input.mouseEventsSent = mouseEventsAtomic.load(ordering: .relaxed)
        copy.input.scrollEventsSent = scrollEventsAtomic.load(ordering: .relaxed)
        copy.input.keyboardEventsSent = keyboardEventsAtomic.load(ordering: .relaxed)
        copy.input.gamepadEventsSent = gamepadEventsAtomic.load(ordering: .relaxed)
        return copy
    }
    private static func activityCode(_ activity: StreamSessionActivity) -> UInt8 {
        switch activity {
        case .connecting: 0
        case .launching: 1
        case .waitingForVideo: 2
        case .requestingKeyframe: 3
        case .buffering: 4
        case .streaming: 5
        }
    }
    private static func atomicMaxDouble(_ atomic: borrowing Atomic<UInt64>, _ value: Double) {
        let candidateBits = value.bitPattern
        var currentBits = atomic.load(ordering: .relaxed)
        while Double(bitPattern: currentBits) < value {
            let (exchanged, original) = atomic.compareExchange(
                expected: currentBits,
                desired: candidateBits,
                ordering: .relaxed
            )
            if exchanged { return }
            currentBits = original
        }
    }
    private static func atomicMaxInt32(_ atomic: borrowing Atomic<Int32>, _ value: Int32) {
        var current = atomic.load(ordering: .relaxed)
        while value > current {
            let (exchanged, original) = atomic.compareExchange(
                expected: current,
                desired: value,
                ordering: .relaxed
            )
            if exchanged { return }
            current = original
        }
    }
    public func start() {
        backend.videoSampleHandler = { [weak self] sample in
            self?.handleVideoSample(sample)
        }
        backend.audioFrameHandler = { [weak self] frame in
            self?.handleAudioFrame(frame)
        }
        backend.eventHandler = { [weak self] event in
            self?.handleEvent(event)
        }
        observeRenderingEvents()
        startDiagnosticsTimer()
        publishActivity(.launching)
        StreamSessionProbes.record("session start session=\(sessionID.rawValue) host=\(hostName) app=\(appName)", retention: .evidence)
        StreamSessionProbes.record("renderer group create session=\(sessionID.rawValue)", retention: .evidence)
        stateLock.withLock { videoDeliveryStartedAt = Date() }
        synchronizer.setRate(1.0, time: .zero, atHostTime: CMClockGetTime(CMClockGetHostTimeClock()))
        stateLock.withLock { snapshotStorage.diagnostics.hostAudioPlaying = options.playAudioOnPC; snapshotStorage.diagnostics.clientAudioOutput = options.playsAudioLocally }
        let probeSessionID = sessionID
        audioOutput.onEvent = { message in
            StreamSessionProbes.record("\(message) session=\(probeSessionID.rawValue)", retention: .evidence)
        }
        backend.controllerFeedbackHandler = { [weak self] feedback in
            self?.gamepadInput.handle(feedback)
        }
        gamepadInput.configureFeedback(
            sendMotion: { [weak self] controllerNumber, motionType, x, y, z in
                self?.backend.sendControllerMotion(controllerNumber: controllerNumber, motionType: motionType, x: x, y: y, z: z)
            },
            sendBattery: { [weak self] controllerNumber, state, percentage in
                self?.backend.sendControllerBattery(controllerNumber: controllerNumber, state: state, percentage: percentage)
            }
        )
        gamepadInput.start(
            onState: { [weak self] state in self?.sendGamepad(state) },
            onProfile: { [weak self] arrival in self?.handleControllerProfile(arrival) },
            onTouch: { [weak self] eventType, pointerId, x, y, pressure in
                self?.backend.sendControllerTouch(controllerNumber: 0, eventType: eventType, pointerId: pointerId, x: x, y: y, pressure: pressure)
            }
        )
        Task { @MainActor in StreamInputCapture.shared.start() }
        mouseInput.start(
            trackingMode: options.mouseTrackingMode,
            streamWidth: options.streamWidth,
            streamHeight: options.streamHeight,
            onMove: { [weak self] dx, dy in self?.sendMouseMove(dx: dx, dy: dy) },
            onPosition: { [weak self] x, y in
                self?.sendMousePosition(normalizedX: x, normalizedY: y)
            },
            onButton: { [weak self] code, down in self?.sendMouseButton(code: code, down: down) },
            onHighResScroll: { [weak self] vertical, horizontal in
                self?.backend.sendHighResScroll(vertical: Int16(clamping: vertical),
                                                horizontal: Int16(clamping: horizontal))
            },
            onPresence: { [weak self] attached in self?.handleMousePresence(attached) }
        )
        backend.start()
    }
    /// Stops the session and records the end here as well as in the teardown,
    /// because the teardown's delayed fallback dies with this coordinator once
    /// the model drops the session.
    public func stop(reason: String = "user") {
        stateLock.withLock {
            guard !isStopped(snapshotStorage.state) else { return }
            snapshotStorage.state = .stopping
        }
        publishSnapshot()
        StreamSessionProbes.record("input release session=\(sessionID.rawValue) cause=\(reason)", retention: .evidence)
        recordSessionEnd(reason: reason)
        gamepadInput.stop()
        mouseInput.stop()
        Task { @MainActor in StreamInputCapture.shared.stop() }
        backend.releaseAllInput()
        clearPressed()
        videoStatsTimer?.cancel()
        videoStatsTimer = nil
        synchronizer.setRate(0, time: synchronizer.currentTime())
        backend.stop()
        let fallback = DispatchWorkItem { [weak self] in
            self?.finishTeardown(reason: reason)
        }
        terminatedFallback = fallback
        deliverQueue.asyncAfter(deadline: .now() + 5, execute: fallback)
    }
    private func isStopped(_ state: StreamSessionState) -> Bool {
        switch state {
        case .stopping, .ended: true
        default: false
        }
    }
    private func finishTeardown(reason: String) {
        let alreadyEnded = stateLock.withLock {
            if case .ended = snapshotStorage.state { return true }
            return false
        }
        guard !alreadyEnded else { return }
        terminatedFallback?.cancel()
        terminatedFallback = nil
        cancelPumpTimer()
        stopRenderingEventObservation()
        videoSink.stopRenderingEventObservation()
        audioOutput.stop()
        videoQueueLock.withLock {
            pendingVideo.removeAll()
            queueDepthAtomic.store(0, ordering: .releasing)
        }
        synchronizer.setRate(0, time: synchronizer.currentTime())
        synchronizer.removeRenderer(videoRenderer, at: synchronizer.currentTime())
        StreamSessionProbes.record("audio stop session=\(sessionID.rawValue)", retention: .evidence)
        recordSessionEnd(reason: reason)
        stateLock.withLock { snapshotStorage.state = .ended(reason: reason); snapshotStorage.diagnostics.queueDepth = 0 }
        publishSnapshot()
    }
    private func recordSessionEnd(reason: String) {
        let alreadyRecorded = stateLock.withLock {
            if sessionEndRecorded { return true }
            sessionEndRecorded = true
            return false
        }
        guard !alreadyRecorded else { return }
        StreamSessionProbes.record("session end session=\(sessionID.rawValue) reason=\(reason)", retention: .evidence)
    }
    private func handleVideoSample(_ sample: CMSampleBuffer) {
        let sampleBytes = CMSampleBufferGetDataBuffer(sample).map {
            Int64(CMBlockBufferGetDataLength($0))
        } ?? Int64(CMSampleBufferGetTotalSampleSize(sample))
        videoBytesAtomic.wrappingAdd(max(0, sampleBytes), ordering: .relaxed)
        guard videoSampleDeliveryIsOpen else { noteFrameAwaitingSurface(); return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let ptsSeconds = pts.seconds
        let ptsUs = max(0, Int64((ptsSeconds * 1_000_000).rounded()))
        let sampleTime = DispatchTime.now().uptimeNanoseconds
        videoQueueLock.lock()
        pendingFrameSequence &+= 1
        pendingVideo.append(
            PendingVideoFrame(id: pendingFrameSequence, sample: sample, presentationTimeUs: ptsUs, arrivalNanoseconds: sampleTime)
        )
        queueDepthAtomic.store(pendingVideo.count, ordering: .releasing)
        videoQueueLock.unlock()
        videoFramesDecodedAtomic.wrappingAdd(1, ordering: .relaxed)
        recordVideoTimingSample(ptsSeconds: ptsSeconds, sampleTime: sampleTime)
        reportQueueDepthIfNeeded()
        deliverQueue.async { [weak self] in
            self?.pumpVideoQueue()
        }
    }
    private func recordVideoTimingSample(ptsSeconds: Double, sampleTime: UInt64) {
        let previousPtsBits = lastVideoPresentationSecondsAtomic.exchange(ptsSeconds.bitPattern, ordering: .relaxed)
        let previousPts = Double(bitPattern: previousPtsBits)
        if previousPts > 0 {
            let ptsGapMs = (ptsSeconds - previousPts) * 1000
            let nominalMs = 1000.0 / Double(max(options.frameRate, 1))
            if ptsGapMs > nominalMs * 1.5 {
                videoPTSGapCountAtomic.wrappingAdd(1, ordering: .relaxed)
                Self.atomicMaxDouble(videoPTSGapMaxMillisecondsAtomic, ptsGapMs)
            }
        }
        let previousSampleTime = lastVideoSampleNanosecondsAtomic.exchange(sampleTime, ordering: .relaxed)
        if previousSampleTime != 0 {
            let gapMs = Double(sampleTime &- previousSampleTime) / 1_000_000
            if gapMs > 50 {
                videoGapCountAtomic.wrappingAdd(1, ordering: .relaxed)
                Self.atomicMaxDouble(videoGapMaxMillisecondsAtomic, gapMs)
            }
        }
    }
    private func observeReadiness() {
        let renderer = videoRenderer
        if readinessRenderer === renderer { return }
        readinessRenderer?.stopRequestingMediaData()
        readinessRenderer = renderer
        readinessWaitStartNanoseconds = DispatchTime.now().uptimeNanoseconds
        renderer.requestMediaDataWhenReady(on: deliverQueue) { [weak self] in
            guard let self else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            if self.readinessWaitStartNanoseconds != 0 {
                let gapMs = Double(now &- self.readinessWaitStartNanoseconds) / 1_000_000
                if gapMs > self.maxPumpGapMilliseconds { self.maxPumpGapMilliseconds = gapMs }
                self.readinessWaitStartNanoseconds = 0
            }
            self.readinessRenderer?.stopRequestingMediaData()
            self.readinessRenderer = nil
            self.pumpVideoQueue()
        }
    }
    private func scheduleHoldTimer(remainingSeconds: Double) {
        guard !pumpActive else { return }
        pumpActive = true
        let delayNanoseconds = max(Int(remainingSeconds * 1_000_000_000), 100_000)
        let timer = DispatchSource.makeTimerSource(queue: deliverQueue)
        timer.schedule(deadline: .now() + .nanoseconds(delayNanoseconds), leeway: .microseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.pumpTimer?.cancel()
            self.pumpTimer = nil
            self.pumpActive = false
            self.pumpVideoQueue()
        }
        pumpTimer = timer
        timer.resume()
    }
    private func ensurePumpScheduled() {
        deliverQueue.async { [weak self] in
            self?.pumpVideoQueue()
        }
    }
    private func cancelPumpTimer() {
        deliverQueue.async { [weak self] in
            guard let self else { return }
            self.pumpTimer?.cancel()
            self.pumpTimer = nil
            self.pumpActive = false
            self.readinessRenderer?.stopRequestingMediaData()
            self.readinessRenderer = nil
            self.readinessWaitStartNanoseconds = 0
        }
    }
    private func observeRenderingEvents() {
        guard !renderingEventObservationActive else { return }
        renderingEventObservationActive = true
        videoSink.observeRenderingEventsAfterFinishedEnqueuing { [weak self] fact in
            guard let self else { return }
            switch fact {
            case .failure:
                self.recoverFromRendererFailure(reason: "renderer failure event")
            case .warning(_, let message):
                let now = Date()
                let count: Int64 = self.stateLock.withLock {
                    self.counters.videoDecodeWarnings += 1
                    if now.timeIntervalSince(self.lastDecodeFailureAt) > 1 {
                        self.decodeFailureStreak = 0; self.decodeFailureIdrRequested = false; self.decodeFailureRebuildRequested = false
                    }
                    self.lastDecodeFailureAt = now
                    self.decodeFailureStreak += 1
                    return self.counters.videoDecodeWarnings
                }
                if count <= 5 || count % 100 == 0 { StreamSessionProbes.record("video decode warning session=\(self.sessionID.rawValue)" + " count=\(count) message=\(message)", retention: .evidence) }
            }
        }
    }
    private func stopRenderingEventObservation() { renderingEventObservationActive = false; videoSink.stopRenderingEventObservation() }
    private static let surfaceBindingGrace: TimeInterval = 5
    private var videoSampleDeliveryIsOpen: Bool {
        if surfaceBoundAtomic.load(ordering: .acquiring) { return true }
        return stateLock.withLock {
            if surfaceBindingRevision != nil { return true }
            guard !surfaceHasBound, let videoDeliveryStartedAt else { return false }
            return Date().timeIntervalSince(videoDeliveryStartedAt)
                >= Self.surfaceBindingGrace
        }
    }
    private func noteFrameAwaitingSurface() {
        let report: (dropped: Int64, due: Bool) = stateLock.withLock {
            counters.framesAwaitingSurface += 1
            let dropped = counters.framesAwaitingSurface
            let now = Date()
            let due = dropped == 1
                || now.timeIntervalSince(lastAwaitingSurfaceReport) >= 1
            if due { lastAwaitingSurfaceReport = now }
            return (dropped, due)
        }
        guard report.due else { return }
        StreamSessionProbes.record("frame awaiting surface session=\(sessionID.rawValue) dropped=\(report.dropped)", retention: .evidence)
    }
    public func videoSurfaceDidBind(revision: Int) {
        var firstBind = false
        let counts: (awaitingSurface: Int64, enqueuedWithoutSurface: Int64) =
            stateLock.withLock {
                firstBind = !surfaceHasBound
                surfaceHasBound = true
                surfaceBindingRevision = revision
                surfaceBoundAtomic.store(true, ordering: .releasing)
                return (counters.framesAwaitingSurface, framesEnqueuedWithoutSurfaceAtomic.load(ordering: .relaxed))
            }
        let droppedBacklog = videoQueueLock.withLock { () -> Int in
            let count = pendingVideo.count
            pendingVideo.removeAll()
            queueDepthAtomic.store(0, ordering: .releasing)
            return count
        }
        StreamSessionProbes.record(
            "video surface bind session=\(sessionID.rawValue) revision=\(revision)"
                + " firstBind=\(firstBind)"
                + " droppedBacklog=\(droppedBacklog)"
                + " framesAwaitingSurface=\(counts.awaitingSurface)"
                + " framesEnqueuedWithoutSurface=\(counts.enqueuedWithoutSurface)",
            retention: .evidence
        )
        publishActivity(.requestingKeyframe)
        requestIdrFrame(reason: "surfaceBound")
    }
    public func videoSurfaceDidUnbind(revision: Int) {
        let wasBound: Bool = stateLock.withLock {
            guard surfaceBindingRevision == revision else { return false }
            surfaceBindingRevision = nil
            surfaceBoundAtomic.store(false, ordering: .releasing)
            return true
        }
        guard wasBound else { return }
        StreamSessionProbes.record("video surface unbind session=\(sessionID.rawValue) revision=\(revision)", retention: .evidence)
    }
    private func pumpVideoQueue() {
        while true {
            let readySnapshot = videoRenderer.isReadyForMoreMediaData
            let nowNanoseconds = DispatchTime.now().uptimeNanoseconds
            videoQueueLock.lock()
            guard let head = pendingVideo.first else { videoQueueLock.unlock(); return }
            let holdElapsedSeconds = Double(nowNanoseconds &- head.arrivalNanoseconds) / 1_000_000_000
            if options.frameBuffer,
               pendingVideo.count <= 1,
               holdElapsedSeconds < frameBufferHoldSeconds {
                videoQueueLock.unlock()
                framesHeldByBufferAtomic.wrappingAdd(1, ordering: .relaxed)
                Self.atomicMaxDouble(bufferHoldMaxMillisecondsAtomic, holdElapsedSeconds * 1000)
                scheduleHoldTimer(remainingSeconds: frameBufferHoldSeconds - holdElapsedSeconds)
                return
            }
            let poppedOnPeek = readySnapshot && popHeadLockedIfExpected(id: head.id)
            videoQueueLock.unlock()
            if !poppedOnPeek {
                guard videoRenderer.isReadyForMoreMediaData else {
                    if synchronizer.rate == 0 { rearmSynchronizerIfStalled() }
                    observeReadiness()
                    return
                }
            }
            if pumpTimer != nil {
                pumpTimer?.cancel()
                pumpTimer = nil
                pumpActive = false
            }
            let sampleToEnqueue = Self.immediateTimingSample(head.sample, presentationTime: synchronizer.currentTime()) ?? head.sample
            let outcome: RendererEnqueueOutcome
            do {
                outcome = try videoSink.enqueueImmediately(RendererInputSample(sampleBuffer: sampleToEnqueue))
            } catch { recoverFromRendererFailure(reason: "enqueue threw"); return }
            switch outcome {
            case .accepted:
                if !poppedOnPeek { removePendingFrame(id: head.id) }
                publishActivity(.streaming)
                presentedAtomic.wrappingAdd(1, ordering: .relaxed)
                lastPresentedTimestampMsAtomic.store(head.presentationTimeUs / 1000, ordering: .relaxed)
                if !surfaceBoundAtomic.load(ordering: .relaxed) {
                    framesEnqueuedWithoutSurfaceAtomic.wrappingAdd(1, ordering: .relaxed)
                }
                reportQueueDepthIfNeeded()
                if queueDepthAtomic.load(ordering: .acquiring) == 0 { return }
            case .acceptedWithWarnings:
                if !poppedOnPeek { removePendingFrame(id: head.id) }
                presentedAtomic.wrappingAdd(1, ordering: .relaxed)
                videoEnqueueWarningsAtomic.wrappingAdd(1, ordering: .relaxed)
                lastPresentedTimestampMsAtomic.store(head.presentationTimeUs / 1000, ordering: .relaxed)
                reportQueueDepthIfNeeded()
                if queueDepthAtomic.load(ordering: .acquiring) == 0 { return }
            case .cancelledByFlush:
                if !poppedOnPeek { removePendingFrame(id: head.id) }
                let flushDrop: (count: Int64, shouldRequestIDR: Bool) = stateLock.withLock {
                    counters.videoEnqueueCancelledByFlush += 1
                    let now = Date()
                    let shouldRequest = now.timeIntervalSince(lastCancelledByFlushIdrAt) >= 0.5
                    if shouldRequest { lastCancelledByFlushIdrAt = now }
                    return (counters.videoEnqueueCancelledByFlush, shouldRequest)
                }
                if flushDrop.count <= 5 || flushDrop.count % 100 == 0 {
                    StreamSessionProbes.record("video enqueue cancelled by flush session=\(sessionID.rawValue)" + " count=\(flushDrop.count)", retention: .evidence)
                }
                if flushDrop.shouldRequestIDR { requestIdrFrame(reason: "cancelledByFlush") }
                if queueDepthAtomic.load(ordering: .acquiring) == 0 { return }
            case .requiresFlush:
                videoEnqueueRequiresFlushAtomic.wrappingAdd(1, ordering: .relaxed)
                recoverFromFlushRequirement(reason: "enqueue outcome \(outcome)")
                return
            case .failed:
                videoEnqueueFailedAtomic.wrappingAdd(1, ordering: .relaxed)
                recoverFromRendererFailure(reason: "enqueue outcome \(outcome)")
                return
            }
        }
    }
    private static func immediateTimingSample(_ sample: CMSampleBuffer, presentationTime: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: presentationTime, decodeTimeStamp: .invalid)
        var copy: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: sample, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &copy)
        guard status == noErr else { return nil }
        return copy
    }
    private func reportQueueDepthIfNeeded() {
        let depth = queueDepthAtomic.load(ordering: .relaxed)
        let previousDepth = lastReportedQueueDepthAtomic.load(ordering: .relaxed)
        let crossed = abs(depth - previousDepth) >= 8
        if crossed || (depth == 0 && previousDepth > 0) {
            lastReportedQueueDepthAtomic.store(depth, ordering: .relaxed)
            StreamSessionProbes.record("frame queue depth session=\(sessionID.rawValue) depth=\(depth)")
        }
        guard depth > Self.pendingVideoLimit else { return }
        let dropped: Int = videoQueueLock.withLock {
            let excess = pendingVideo.count - Self.pendingVideoKeep
            guard excess > 0 else { return 0 }
            pendingVideo.removeFirst(excess)
            queueDepthAtomic.store(pendingVideo.count, ordering: .releasing)
            return excess
        }
        guard dropped > 0 else { return }
        staleFramesDroppedAtomic.wrappingAdd(Int64(dropped), ordering: .relaxed)
        StreamSessionProbes.record("frame queue shed session=\(sessionID.rawValue) dropped=\(dropped) depth=\(depth)", retention: .evidence)
    }
    private func recoverFromFlushRequirement(reason: String) {
        let alreadyFlushing = videoQueueLock.withLock { () -> Bool in
            if flushingRenderer { return true }
            flushingRenderer = true
            pendingVideo.removeAll()
            queueDepthAtomic.store(0, ordering: .releasing)
            return false
        }
        guard !alreadyFlushing else { return }
        StreamSessionProbes.record("renderer flush session=\(sessionID.rawValue) reason=\(reason)", retention: .evidence)
        requestIdrFrame(reason: "flushRequired")
        Task { [weak self] in
            guard let self else { return }
            await self.videoSink.flush(removingDisplayedImage: false)
            self.videoQueueLock.withLock { self.flushingRenderer = false }
            self.ensurePumpScheduled()
        }
    }
    private func recoverFromRendererFailure(reason: String) {
        stateLock.withLock { counters.decodeRecoveries += 1; snapshotStorage.diagnostics.decodeRecoveries = counters.decodeRecoveries }
        _ = rebuildRendererGraph(reason: reason)
    }
    @discardableResult
    public func rebuildRendererGraph(reason: String) -> AVSampleBufferVideoRenderer {
        let departing = videoQueueLock.withLock { () -> AVSampleBufferVideoRenderer? in
            guard recoveringFromRendererFailure == false else { return nil }
            recoveringFromRendererFailure = true
            pendingVideo.removeAll()
            queueDepthAtomic.store(0, ordering: .releasing)
            return videoRenderer
        }
        guard let departing else { return videoRenderer }
        cancelPumpTimer()
        let surfaceWasBound = stateLock.withLock { () -> Bool in
            let bound = surfaceBindingRevision != nil
            surfaceBindingRevision = nil
            surfaceBoundAtomic.store(false, ordering: .releasing)
            return bound
        }
        StreamSessionProbes.record("renderer rebuild session=\(sessionID.rawValue) reason=\(reason)" + " surfaceWasBound=\(surfaceWasBound)", retention: .evidence)
        let replacement = AVSampleBufferVideoRenderer()
        stopRenderingEventObservation()
        videoRenderer = replacement
        videoSink = AVSampleBufferRendererInputSink(receiver: synchronizer.sampleBufferReceiver(adding: replacement))
        graphVersion += 1
        observeRenderingEvents()
        let newBinding = binding
        deliverQueue.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self else { return }
            departing.stopRequestingMediaData()
            self.synchronizer.removeRenderer(departing, at: self.synchronizer.currentTime())
        }
        onBindingChange?(newBinding)
        requestIdrFrame(reason: "rendererRebuild")
        videoQueueLock.withLock { recoveringFromRendererFailure = false }
        let presentedAtRebuild = presentedAtomic.load(ordering: .relaxed)
        deliverQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            let presented = self.presentedAtomic.load(ordering: .relaxed)
            guard presented == presentedAtRebuild else { return }
            guard self.videoSampleDeliveryIsOpen else { return }
            StreamSessionProbes.record("renderer rebuild stalled session=\(self.sessionID.rawValue)" + " reason=\(reason)" + " presented=\(presented)", retention: .evidence)
            self.requestIdrFrame(reason: "rebuildStalled")
        }
        publishSnapshot()
        return replacement
    }
    private func handleAudioFrame(_ frame: BackendAudioFrame) {
        let received = audioFramesReceivedAtomic.wrappingAdd(1, ordering: .relaxed).newValue
        let frameTime = DispatchTime.now().uptimeNanoseconds
        let previousTime = lastAudioFrameNanosecondsAtomic.exchange(frameTime, ordering: .relaxed)
        if previousTime != 0 {
            let gapMs = Double(frameTime &- previousTime) / 1_000_000
            if gapMs > 50 {
                audioGapCountAtomic.wrappingAdd(1, ordering: .relaxed)
                Self.atomicMaxDouble(audioGapMaxMillisecondsAtomic, gapMs)
            }
        }
        switch frame.frameCount {
        case 240: audioFramesShortAtomic.wrappingAdd(1, ordering: .relaxed)
        case 480: audioFramesLongAtomic.wrappingAdd(1, ordering: .relaxed)
        default: audioFramesOtherAtomic.wrappingAdd(1, ordering: .relaxed)
        }
        if received == 1 { StreamSessionProbes.record("audio frames begin session=\(sessionID.rawValue) rate=\(frame.sampleRate) channels=\(frame.channels)", retention: .evidence) }
        if options.playsAudioLocally {
            audioOutput.enqueue(pcm: frame.pcm, channels: Int(frame.channels), sampleRate: Int(frame.sampleRate), frameCount: Int(frame.frameCount))
            audioFramesEnqueuedAtomic.wrappingAdd(1, ordering: .relaxed)
        } else {
            var peak: Int32 = 0
            frame.pcm.withUnsafeBytes { raw in
                let samples = raw.bindMemory(to: Int16.self)
                for value in samples {
                    let s = Int32(value)
                    let magnitude = s < 0 ? -s : s
                    if magnitude > peak { peak = magnitude }
                }
            }
            if peak > 0 { Self.atomicMaxInt32(audioPeakAbsAtomic, peak) }
        }
    }
    private func handleEvent(_ event: BackendSessionEvent) {
        switch event {
        case .stage(let name, let phase):
            switch phase {
            case .starting:
                stateLock.withLock {
                    if case .ended = snapshotStorage.state {} else { snapshotStorage.state = .connecting(stage: name) }
                }
            case .complete, .failed:
                break
            }
            publishSnapshot()
        case .connected:
            stateLock.withLock { snapshotStorage.state = .connecting(stage: "connected") }
            DispatchQueue.main.async { [weak self] in
                self?.gamepadInput.resendProfile()
                self?.gamepadInput.reportCurrentBattery()
            }
            publishSnapshot()
        case .firstFramePresented:
            stateLock.withLock {
                if case .connecting = snapshotStorage.state { snapshotStorage.state = .streaming }
            }
            publishSnapshot()
        case .decoderConfigured(let width, let height, let frameRate, let codec):
            stateLock.withLock {
                let codecValue = StreamVideoCodec(rawValue: codec) ?? .h264
                self.requestedFrameRate = frameRate
                snapshotStorage.negotiated = NegotiatedStreamConfiguration(
                    width: width,
                    height: height,
                    frameRate: frameRate,
                    bitrateKbps: options.bitrateKbps,
                    codec: codecValue,
                    hostHdrActive: snapshotStorage.negotiated?.hostHdrActive
                        ?? snapshotStorage.hdrModeReported,
                    audioChannels: snapshotStorage.negotiated?.audioChannels ?? 2
                )
                snapshotStorage.adjustments = Self.adjustments(requested: options, negotiated: snapshotStorage.negotiated)
            }
            publishSnapshot()
        case .hdrMode(let active):
            stateLock.withLock {
                snapshotStorage.hdrModeReported = active
                if var negotiated = snapshotStorage.negotiated {
                    negotiated.hostHdrActive = active
                    snapshotStorage.negotiated = negotiated
                    snapshotStorage.adjustments = Self.adjustments(requested: options, negotiated: negotiated)
                }
            }
            publishSnapshot()
        case .audioStarted(let sampleRate, let channels, _):
            StreamSessionProbes.record("audio start session=\(sessionID.rawValue) rate=\(sampleRate) channels=\(channels)", retention: .evidence)
            stateLock.withLock {
                snapshotStorage.diagnostics.clientAudioOutput = options.playsAudioLocally
                if var negotiated = snapshotStorage.negotiated { negotiated.audioChannels = Int(channels); snapshotStorage.negotiated = negotiated }
            }
            publishSnapshot()
        case .audioStopped:
            StreamSessionProbes.record("audio stop session=\(sessionID.rawValue)", retention: .evidence)
            publishSnapshot()
        case .statusUpdate(let status):
            stateLock.withLock { snapshotStorage.diagnostics.connectionQuality = status }
            StreamSessionProbes.record("connection quality status=\(status)", retention: .evidence)
            publishSnapshot()
        case .launchFailed(let message):
            fail(stage: .launch, kind: .applicationLaunchFailed, message: message, recovery: .retry)
        case .terminated(let errorCode):
            if errorCode == 0 {
                finishTeardown(reason: "remote")
            } else { fail(stage: .network, kind: .connectionLost, message: Self.disconnectReason(for: errorCode), recovery: .reconnect, upstreamDetail: "termination code \(errorCode)") }
        }
    }
    /// The host closes the session with one of the protocol's termination codes.
    /// Naming the cause turns a bare number into something a player can act on.
    private static func disconnectReason(for errorCode: Int32) -> String {
        switch errorCode {
        case -100: "主机不再发送画面数据"
        case -101: "主机长时间没有新画面"
        case -102: "连接被提前关闭"
        case -103: "受保护内容无法解码"
        case -104: "画面格式转换失败"
        default: "连接中断（代码 \(errorCode)）"
        }
    }
    private func fail(stage: StreamFailureStage, kind: StreamFailureKind, message: String, recovery: StreamRecoveryAction, upstreamDetail: String? = nil) {
        let failure = StreamFailure(stage: stage, kind: kind, message: message, recovery: recovery, upstreamDetail: upstreamDetail)
        stateLock.withLock { snapshotStorage.failure = failure; snapshotStorage.state = .interrupted(reason: message) }
        publishSnapshot()
    }
    private func rearmSynchronizerIfStalled() {
        let state = stateLock.withLock { snapshotStorage.state }
        guard !isStopped(state), synchronizer.rate == 0 else { return }
        rearmSynchronizer()
    }
    private func rearmSynchronizer() {
        let stalledTime = synchronizer.currentTime()
        synchronizer.setRate(1.0, time: stalledTime, atHostTime: CMClockGetTime(CMClockGetHostTimeClock()))
        StreamSessionProbes.record("synchronizer rearm session=\(sessionID.rawValue)" + " stalledTime=\(stalledTime.seconds)" + " rate=\(synchronizer.rate)", retention: .evidence)
    }
    private func startDiagnosticsTimer() {
        let timer = DispatchSource.makeTimerSource(queue: deliverQueue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            self?.sampleDiagnostics()
        }
        diagnosticsTimer = timer
        timer.resume()
    }
    private func refreshAudioSessionCache() {
        audioSessionQueryQueue.async { [weak self] in
            guard let self else { return }
            let session = AVAudioSession.sharedInstance()
            let cache: (volume: Float, channels: Int, route: String, category: String) = (
                session.outputVolume,
                session.outputNumberOfChannels,
                session.currentRoute.outputs.first?.portType.rawValue ?? "none",
                session.category.rawValue
            )
            self.audioSessionCacheLock.withLock { self.audioSessionCache = cache }
        }
    }
    private func recoverFromSustainedDecodeFailures() {
        let escalation: DecodeFailureEscalation = stateLock.withLock {
            guard decodeFailureStreak >= 12 else { return .none }
            if !decodeFailureIdrRequested { decodeFailureIdrRequested = true; return .requestIdr }
            guard decodeFailureStreak >= 30, !decodeFailureRebuildRequested else { return .none }
            decodeFailureRebuildRequested = true
            return .rebuild
        }
        switch escalation {
        case .requestIdr:
            requestIdrFrame(reason: "decodeFailures")
        case .rebuild:
            recoverFromRendererFailure(reason: "sustained decode failures")
        case .none:
            break
        }
    }
    private func sampleDiagnostics() {
        let diagnosticStartedAt = DispatchTime.now().uptimeNanoseconds
        recoverFromSustainedDecodeFailures()
        let stats = backend.videoStats()
        let audioPendingPeakMs = backend.audioPendingPeakMs()
        let rtt = backend.estimatedRTT()
        let pendingDepth = queueDepthAtomic.load(ordering: .relaxed)
        let readyForMore = videoRenderer.isReadyForMoreMediaData
        let presentedNow = presentedAtomic.load(ordering: .relaxed)
        let deliveredThisSample = presentedNow - lastSampledPresentedCount
        lastSampledPresentedCount = presentedNow
        let bytesNow = videoBytesAtomic.load(ordering: .relaxed)
        let bytesThisSample = max(0, bytesNow - lastSampledVideoBytes)
        lastSampledVideoBytes = bytesNow
        let measuredBitrateKbps = bytesThisSample * 8 / 1000
        rearmSynchronizerIfStalled()
        let syncRate: Float = synchronizer.rate
        let syncSeconds: Double = synchronizer.currentTime().seconds
        let audioPeak = max(audioPeakAbsAtomic.exchange(0, ordering: .relaxed), audioOutput.takePeakAbs())
        let audioCounters: (received: Int64, enqueued: Int64, dropped: Int64, peak: Int32) = (
            audioFramesReceivedAtomic.load(ordering: .relaxed),
            audioFramesEnqueuedAtomic.load(ordering: .relaxed),
            audioFramesDroppedAtomic.load(ordering: .relaxed),
            audioPeak
        )
        let audioStats = audioOutput.stats()
        refreshAudioSessionCache()
        let audioSessionInfo = audioSessionCacheLock.withLock { audioSessionCache }
        let outVolume: Float = audioSessionInfo.volume
        let outChannels = audioSessionInfo.channels
        let routeName = audioSessionInfo.route
        let audioMessage = "audio pump received=\(audioCounters.received)"
            + " enqueued=\(audioCounters.enqueued)"
            + " dropped=\(audioCounters.dropped)"
            + " peak=\(audioCounters.peak)"
            + " bufferedMs=\(String(format: "%.1f", audioStats.bufferedMilliseconds))"
            + " underruns=\(audioStats.underruns)"
            + " overflowFrames=\(audioStats.overflowFrames)"
            + " trimmedFrames=\(audioStats.trimmedFrames)"
            + " engine=\(audioStats.engineRunning)"
            + " engineStarts=\(audioStats.engineStarts)"
            + " syncRate=\(syncRate)"
            + " syncTime=\(syncSeconds)"
            + " volumeOut=\(outVolume)"
            + " outChannels=\(outChannels)"
            + " route=\(routeName)"
            + " cat=\(audioSessionInfo.category)"
        StreamSessionProbes.record(audioMessage, retention: .evidence)
        StreamSessionProbes.record(
            "video pump delivered=\(deliveredThisSample)"
                + " total=\(presentedNow)"
                + " pending=\(pendingDepth)"
                + " ready=\(readyForMore)"
                + " buffer=\(options.frameBuffer)",
            retention: .evidence
        )
        let videoGapMax = Double(bitPattern: videoGapMaxMillisecondsAtomic.exchange(0, ordering: .relaxed))
        let videoPTSGapMax = Double(bitPattern: videoPTSGapMaxMillisecondsAtomic.exchange(0, ordering: .relaxed))
        let bufferHoldMax = Double(bitPattern: bufferHoldMaxMillisecondsAtomic.exchange(0, ordering: .relaxed))
        let audioGapMax = Double(bitPattern: audioGapMaxMillisecondsAtomic.exchange(0, ordering: .relaxed))
        let videoEnqueueWarnings = videoEnqueueWarningsAtomic.load(ordering: .relaxed)
        let videoEnqueueRequiresFlush = videoEnqueueRequiresFlushAtomic.load(ordering: .relaxed)
        let videoEnqueueFailed = videoEnqueueFailedAtomic.load(ordering: .relaxed)
        let audioShort = audioFramesShortAtomic.load(ordering: .relaxed)
        let audioLong = audioFramesLongAtomic.load(ordering: .relaxed)
        let audioOther = audioFramesOtherAtomic.load(ordering: .relaxed)
        let videoFramesDecoded = videoFramesDecodedAtomic.load(ordering: .relaxed)
        let videoGapCount = videoGapCountAtomic.load(ordering: .relaxed)
        let audioGapCount = audioGapCountAtomic.load(ordering: .relaxed)
        let videoPTSGapCount = videoPTSGapCountAtomic.load(ordering: .relaxed)
        let staleFramesDropped = staleFramesDroppedAtomic.load(ordering: .relaxed)
        let framesHeldByBuffer = framesHeldByBufferAtomic.load(ordering: .relaxed)
        let details = stateLock.withLock {
            () -> (video: String, audio: String) in
            let videoNow = (videoEnqueueWarnings, counters.videoEnqueueCancelledByFlush, videoEnqueueRequiresFlush, videoEnqueueFailed, counters.videoDecodeWarnings)
            let videoDelta = (
                videoNow.0 - lastSampledVideoOutcomes.warnings,
                videoNow.1 - lastSampledVideoOutcomes.flush,
                videoNow.2 - lastSampledVideoOutcomes.requiresFlush,
                videoNow.3 - lastSampledVideoOutcomes.failed,
                videoNow.4 - lastSampledVideoOutcomes.decodeWarnings
            )
            lastSampledVideoOutcomes = videoNow
            let audioNow = (audioShort, audioLong, audioOther, audioStats.underruns, audioStats.overflowFrames)
            let audioDelta = (
                audioNow.0 - lastSampledAudioOutcomes.short,
                audioNow.1 - lastSampledAudioOutcomes.long,
                audioNow.2 - lastSampledAudioOutcomes.other,
                audioNow.3 - lastSampledAudioOutcomes.underruns,
                audioNow.4 - lastSampledAudioOutcomes.overflowFrames
            )
            lastSampledAudioOutcomes = audioNow
            let statsText: String
            if let stats {
                statsText = "packets=\(stats.receivedFrames)"
                    + " totalFrames=\(stats.totalFrames)"
                    + " netDrop=\(stats.networkDroppedFrames)"
                    + " interval=\(stats.measuredIntervalSeconds)"
            } else { statsText = "packets=none" }
            let gapTotals = (decoded: videoFramesDecoded, videoGap: videoGapCount, audioGap: audioGapCount, ptsGap: videoPTSGapCount)
            let gapDelta = (
                decoded: gapTotals.decoded - lastSampledGaps.decoded,
                videoGap: gapTotals.videoGap - lastSampledGaps.videoGap,
                audioGap: gapTotals.audioGap - lastSampledGaps.audioGap,
                ptsGap: gapTotals.ptsGap - lastSampledGaps.ptsGap
            )
            lastSampledGaps = gapTotals
            let receivedNow = Int64(stats?.receivedFrames ?? 0)
            let receivedDelta = receivedNow - lastSampledReceivedFrames
            let sampledInterval = stats?.measuredIntervalSeconds ?? 1
            let deliveredFps = sampledInterval > 0 ? Double(receivedDelta) / sampledInterval : 0
            let videoText = "video detail \(statsText)"
                + " enqWarn=\(videoDelta.0)"
                + " flushDrop=\(videoDelta.1)"
                + " reqFlush=\(videoDelta.2)"
                + " enqFail=\(videoDelta.3)"
                + " decodeWarn=\(videoDelta.4)"
                + " rebuilds=\(counters.decodeRecoveries)"
                + " awaitingSurface=\(counters.framesAwaitingSurface)"
                + " pumpGapMaxMs=\(String(format: "%.1f", maxPumpGapMilliseconds))"
                + " decoded=\(gapDelta.decoded)"
                + " vgap=\(gapDelta.videoGap)"
                + " vgapMaxMs=\(String(format: "%.0f", videoGapMax))"
                + " submitGap=\(stats?.submitGapCount ?? 0)"
                + " submitGapMax=\(stats?.submitGapMaxMs ?? 0)"
                + " zcFail=\(stats?.zeroCopyFallbacks ?? 0)"
                + " zcFrames=\(stats?.zeroCopyFrames ?? 0)"
                + " assembleMaxMs=\(stats?.assembleMaxMs ?? 0)"
                + " queueWaitMaxMs=\(stats?.queueWaitMaxMs ?? 0)"
                + " callbackMaxMs=\(stats?.callbackMaxMs ?? 0)"
                + " pendingMax=\(stats?.pendingMax ?? 0)"
                + " decoderQos=0x\(String(stats?.decoderQos ?? 0, radix: 16))"
                + " ptsGap=\(gapDelta.ptsGap)"
                + " ptsGapMaxMs=\(String(format: "%.0f", videoPTSGapMax))"
                + " shed=\(staleFramesDropped)"
                + " held=\(framesHeldByBuffer)"
                + " holdMaxMs=\(String(format: "%.1f", bufferHoldMax))"
                + " hostLatMs=\(String(format: "%.1f", stats?.averageHostProcessingLatencyMs ?? 0))"
                + " hostLatFrames=\(stats?.framesWithHostProcessingLatency ?? 0)"
                + " rttMs=\(backend.estimatedRTT()?.milliseconds ?? 0)"
                + " rttVar=\(backend.estimatedRTT()?.variance ?? 0)"
                + " reqFps=\(requestedFrameRate)"
                + " gotFps=\(String(format: "%.1f", deliveredFps))"
            maxPumpGapMilliseconds = 0
            lastSampledReceivedFrames = receivedNow
            if case .streaming = snapshotStorage.state {
                streamingStableSeconds += 1
            } else { streamingStableSeconds = 0 }
            if requestedFrameRate >= 100,
               sampledInterval > 0,
               streamingStableSeconds >= 4,
               videoGapMax < 40,
               deliveredFps >= Double(requestedFrameRate) * 0.6,
               deliveredFps < Double(requestedFrameRate) * 0.95 {
                lowDeliverySeconds += 1
            } else { lowDeliverySeconds = 0 }
            if lowDeliverySeconds >= 3, !didSignalHostFrameRateMismatch {
                didSignalHostFrameRateMismatch = true
                StreamSessionProbes.record(
                    "video host frame rate mismatch session=\(sessionID.rawValue)"
                        + " requested=\(requestedFrameRate)"
                        + " received=\(receivedDelta)"
                        + " interval=\(sampledInterval)",
                    retention: .evidence
                )
                onHostFrameRateMismatch?()
            }
            let audioText = "audio detail"
                + " underruns=\(audioDelta.3)"
                + " overflowFrames=\(audioDelta.4)"
                + " f240=\(audioDelta.0)"
                + " f480=\(audioDelta.1)"
                + " fOther=\(audioDelta.2)"
                + " agap=\(gapDelta.audioGap)"
                + " agapMaxMs=\(String(format: "%.0f", audioGapMax))"
                + " pendingPeakMs=\(audioPendingPeakMs)"
            return (videoText, audioText)
        }
        StreamSessionProbes.record(details.video, retention: .evidence)
        StreamSessionProbes.record(details.audio, retention: .evidence)
        let diagnosticMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - diagnosticStartedAt) / 1_000_000
        StreamSessionProbes.record("diagnostics tick ms=\(String(format: "%.1f", diagnosticMilliseconds))", retention: .evidence)
        stateLock.withLock {
            if let stats {
                counters.packetsReceived = Int64(stats.receivedFrames)
                counters.networkDroppedFrames = Int64(stats.networkDroppedFrames)
                snapshotStorage.diagnostics.packetsReceived = counters.packetsReceived
                snapshotStorage.diagnostics.networkDroppedFrames = counters.networkDroppedFrames
            }
            if let rtt { snapshotStorage.diagnostics.estimatedRttMs = Int(rtt.milliseconds); snapshotStorage.diagnostics.estimatedRttVarianceMs = Int(rtt.variance) }
            snapshotStorage.diagnostics.decodeRecoveries = counters.decodeRecoveries
            snapshotStorage.diagnostics.idrRequests = idrRequestsAtomic.load(ordering: .relaxed)
            if bytesNow > 0 { snapshotStorage.diagnostics.measuredBitrateKbps = Int(measuredBitrateKbps); snapshotStorage.diagnostics.presentedFramesPerSecond = Int(deliveredThisSample) }
            snapshotStorage.input.pressedKeyCount = pressedKeys.count
            snapshotStorage.input.pressedButtonCount = pressedButtons.count
        }
        publishSnapshot()
    }
    private func publishActivity(_ activity: StreamSessionActivity) {
        let code = Self.activityCode(activity)
        if activityCodeAtomic.load(ordering: .relaxed) == code { return }
        let changed = stateLock.withLock { () -> Bool in
            guard snapshotStorage.activity != activity else { return false }
            snapshotStorage.activity = activity
            activityCodeAtomic.store(code, ordering: .relaxed)
            return true
        }
        guard changed else { return }
        StreamSessionProbes.record("activity session=\(sessionID.rawValue) value=\(activity.rawValue)", retention: .evidence)
        publishSnapshot()
    }
    private func publishSnapshot() {
        let copy = stateLock.withLock { materializedSnapshotLocked() }
        onSnapshot?(copy)
    }
    public func sendMousePosition(normalizedX: Float, normalizedY: Float) {
        backend.sendMousePosition(normalizedX: normalizedX, normalizedY: normalizedY)
        mouseEventsAtomic.wrappingAdd(1, ordering: .relaxed)
    }
    private func handleMousePresence(_ attached: Bool) {
        let released: Set<Int32> = stateLock.withLock {
            snapshotStorage.input.hardwareMouse = attached
            guard !attached else { return [] }
            let pressed = pressedButtons
            pressedButtons.removeAll()
            return pressed
        }
        for code in released where !attached { backend.sendMouseButton(code: code, down: false) }
        StreamSessionProbes.record("mouse \(attached ? "attached" : "detached")", retention: .evidence)
    }
    public func sendMouseMove(dx: Int32, dy: Int32) {
        backend.sendMouseMove(dx: dx, dy: dy)
        mouseEventsAtomic.wrappingAdd(1, ordering: .relaxed)
    }
    public func sendMouseButton(code: Int32, down: Bool) {
        backend.sendMouseButton(code: code, down: down)
        mouseEventsAtomic.wrappingAdd(1, ordering: .relaxed)
        stateLock.withLock {
            if down {
                pressedButtons.insert(code)
            } else { pressedButtons.remove(code) }
        }
    }
    public func sendScroll(amount: Int32) {
        backend.sendScroll(amount: amount)
        scrollEventsAtomic.wrappingAdd(1, ordering: .relaxed)
    }
    public func sendHighResScroll(vertical: Int32, horizontal: Int32) {
        guard vertical != 0 || horizontal != 0 else { return }
        backend.sendHighResScroll(vertical: Int16(clamping: vertical), horizontal: Int16(clamping: horizontal))
        scrollEventsAtomic.wrappingAdd(1, ordering: .relaxed)
    }
    @discardableResult
    public func sendGamepad(_ state: StreamGamepadState) -> Int32 {
        let flags = StreamGamepadMapping.buttonFlags(mask: state.buttonMask, swapABXYButtons: options.swapABXYButtons)
        backend.sendControllerState(
            buttonFlags: flags,
            leftTrigger: state.leftTrigger,
            rightTrigger: state.rightTrigger,
            leftStickX: state.sticks.leftX,
            leftStickY: state.sticks.leftY,
            rightStickX: state.sticks.rightX,
            rightStickY: state.sticks.rightY
        )
        gamepadEventsAtomic.wrappingAdd(1, ordering: .relaxed)
        let previous = controllerFlagsAtomic.exchange(flags, ordering: .relaxed)
        if previous != flags { StreamSessionProbes.record("controller flags=\(flags) lt=\(state.leftTrigger) rt=\(state.rightTrigger)", retention: .evidence) }
        return flags
    }

#if DEBUG
    /// Test-channel hooks. Each one enters the same function the real controller
    /// and the real host feedback enter, so a simulator exercises the production
    /// path rather than a copy of it.
    public func simulateControllerProfile(_ arrival: StreamControllerArrival?) { handleControllerProfile(arrival) }
    public func simulateControllerFeedback(_ feedback: StreamControllerFeedback) { gamepadInput.handle(feedback) }
    public func simulateTouchpad(index: Int, x: Float, y: Float) { gamepadInput.simulateTouch(index: index, x: x, y: y) }
    public func setSimulatedMotion(_ enabled: Bool) { gamepadInput.setSimulatedMotion(enabled) }
    public func simulateBattery(state: UInt8, percentage: UInt8) { gamepadInput.simulateBattery(state: state, percentage: percentage) }
#endif
    public func handleControllerProfile(_ arrival: StreamControllerArrival?) {
        guard let arrival else {
            backend.sendControllerRemoval(controllerNumber: 0)
            StreamSessionProbes.record("controller removed", retention: .evidence)
            return
        }
        backend.sendControllerArrival(arrival)
        let afterConnection = stateLock.withLock { snapshotStorage.state == .streaming }
        StreamSessionProbes.record(
            "gamepad arrival type=\(arrival.kind.rawValue)"
                + " caps=0x\(String(arrival.capabilities.rawValue, radix: 16))"
                + " buttons=0x\(String(arrival.supportedButtons, radix: 16))",
            retention: .evidence
        )
        StreamSessionProbes.record("gamepad arrival sent afterConnection=\(afterConnection)", retention: .evidence)
    }
    public func sendKey(hidUsage: UInt32, down: Bool, modifierFlags: UInt32) {
        backend.sendKey(hidUsage: hidUsage, down: down, modifierFlags: modifierFlags)
        keyboardEventsAtomic.wrappingAdd(1, ordering: .relaxed)
        stateLock.withLock {
            if down {
                pressedKeys.insert(hidUsage)
            } else { pressedKeys.remove(hidUsage) }
        }
    }
    public func releaseAllInput(cause: String) {
        if controllerFlagsAtomic.load(ordering: .relaxed) != 0 { sendGamepad(.neutral) }
        backend.releaseAllInput()
        clearPressed()
        StreamSessionProbes.record("input release session=\(sessionID.rawValue) cause=\(cause)", retention: .evidence)
        publishSnapshot()
    }
    private func clearPressed() {
        stateLock.withLock {
            pressedKeys.removeAll()
            pressedButtons.removeAll()
            snapshotStorage.input.pressedKeyCount = 0
            snapshotStorage.input.pressedButtonCount = 0
        }
    }
    public func requestIdrFrame(reason: String) {
        idrRequestsAtomic.wrappingAdd(1, ordering: .relaxed)
        backend.requestIdrFrame()
        StreamSessionProbes.record("keyframe request session=\(sessionID.rawValue) reason=\(reason)")
    }
    private static func adjustments(requested: StreamOptions, negotiated: NegotiatedStreamConfiguration?) -> [StreamAdjustmentNotice] {
        guard let negotiated else { return [] }
        var notices: [StreamAdjustmentNotice] = []
        if requested.hdrEnabled && !negotiated.hostHdrActive {
            notices.append(StreamAdjustmentNotice(
                summary: "主机当前输出 SDR",
                detail: "已请求 HDR，但主机没有提供 HDR 视频信号；画面按 SDR 解释。"
            ))
        }
        if requested.resolution.width != negotiated.width || requested.resolution.height != negotiated.height {
            notices.append(StreamAdjustmentNotice(
                summary: "分辨率与请求不一致",
                detail: "请求 \(requested.resolution.width)×\(requested.resolution.height)，实际 \(negotiated.width)×\(negotiated.height)。"
            ))
        }
        return notices
    }
}
