import Foundation

final class PlaybackDebugRecorder: @unchecked Sendable {
    let directoryURL: URL
    let eventsURL: URL
    let snapshotURL: URL

    private weak var session: SampleBufferPlaybackSession?
    private var observerID: UUID?
    private let queue = DispatchQueue(
        label: "PlaybackCore.PlaybackDebugRecorder",
        qos: .utility
    )
    private var eventsHandle: FileHandle?
    private var pendingEventBytes = Data()
    private var pendingEventFlushWorkItem: DispatchWorkItem?
    private var pendingSnapshotWorkItem: DispatchWorkItem?
    private var snapshotGeneration = 0
    private var diagnosticEventsRing: [PlaybackDebugEvent?] = []
    private var diagnosticEventsHead = 0
    private var diagnosticEventsCount = 0
    private var lastSnapshotWriteTime: UInt64 = 0
    private var isStopped = false
    private let eventEncoder: JSONEncoder
    private let snapshotEncoder: JSONEncoder

    private static let snapshotIntervalNanoseconds: UInt64 = 1_000_000_000
    private static let maxDiagnosticEvents = 2_048
    private static let eventFlushByteThreshold = 32_768
    private static let eventFlushIntervalNanoseconds: UInt64 = 250_000_000

    init(session: SampleBufferPlaybackSession, platform: String) {
        self.session = session
        let eventEncoder = JSONEncoder()
        eventEncoder.dateEncodingStrategy = .iso8601
        eventEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        self.eventEncoder = eventEncoder
        let snapshotEncoder = JSONEncoder()
        snapshotEncoder.dateEncodingStrategy = .iso8601
        snapshotEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.snapshotEncoder = snapshotEncoder
        pendingEventBytes.reserveCapacity(Self.eventFlushByteThreshold)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("playbackcore-live-debug", isDirectory: true)
        directoryURL = root.appendingPathComponent(session.traceID, isDirectory: true)
        eventsURL = directoryURL.appendingPathComponent("events.jsonl")
        snapshotURL = directoryURL.appendingPathComponent("snapshot.json")

        do {
            try FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true
            )
            try Data().write(to: eventsURL, options: .atomic)
            eventsHandle = try FileHandle(forWritingTo: eventsURL)
            try writeCurrentManifest(root: root, platform: platform, session: session)
            try writeSnapshot()
            PlaybackTrace.event(
                "debug.recorder.started id=\(session.traceID) events=\(eventsURL.path) snapshot=\(snapshotURL.path)"
            )
        } catch {
            PlaybackTrace.event(
                "debug.recorder.failed id=\(session.traceID) error=\(error.localizedDescription)"
            )
        }

        observerID = session.debugStore.addEventObserver { [weak self] event in
            self?.record(event)
        }
    }

    func writeSnapshot() throws {
        try queue.sync {
            guard !isStopped, let session else { return }
            cancelPendingSnapshotLocked()
            try writeSnapshotLocked(session: session)
        }
    }

    private func writeSnapshotLocked(session: SampleBufferPlaybackSession) throws {
        flushPendingEventBytesLocked()
        let data = try snapshotEncoder.encode(session.debugSnapshot())
        try data.write(to: snapshotURL, options: .atomic)
        lastSnapshotWriteTime = DispatchTime.now().uptimeNanoseconds
    }

    func stop() {
        if let observerID, let session {
            session.debugStore.removeEventObserver(observerID)
        }
        observerID = nil
        queue.sync {
            guard !isStopped else { return }
            cancelPendingSnapshotLocked()
            pendingEventFlushWorkItem?.cancel()
            pendingEventFlushWorkItem = nil
            flushPendingEventBytesLocked()
            if let session {
                try? writeSnapshotLocked(session: session)
            }
            try? eventsHandle?.close()
            eventsHandle = nil
            isStopped = true
        }
    }

    func writeSnapshotIgnoringErrors() {
        try? writeSnapshot()
    }

    func diagnosticEvidenceJSON() -> String? {
        queue.sync {
            guard let session else { return nil }
            flushPendingEventBytesLocked()
            struct Evidence: Codable {
                let snapshot: PlaybackDebugSnapshotV1
                let events: [PlaybackDebugEvent]
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            return try? String(
                decoding: encoder.encode(Evidence(
                    snapshot: session.debugSnapshot(),
                    events: orderedDiagnosticEventsLocked()
                )),
                as: UTF8.self
            )
        }
    }

    private func record(_ event: PlaybackDebugEvent) {
        queue.async { [self] in
            guard !isStopped else { return }
            appendLocked(event)
            if Self.requiresImmediateSnapshot(event.kind) {
                cancelPendingSnapshotLocked()
                if let session {
                    try? writeSnapshotLocked(session: session)
                }
            } else {
                refreshSnapshotLocked()
            }
        }
    }

    private static func requiresImmediateSnapshot(_ kind: String) -> Bool {
        kind == "audioRenderer.firstEnqueue"
            || kind.hasPrefix("deliveryContinuity.")
            || kind == "renderer.firstEnqueue"
            || kind == "audioRenderer.prerollCompleted"
            || kind == "audioRenderer.rateActivated"
            || kind == "audioRenderer.statusChanged"
            || kind == "playbackActivation.observation"
            || kind.contains("flushed")
            || kind.contains("outputConfiguration")
    }

    private func appendLocked(_ event: PlaybackDebugEvent) {
        if Self.isDiagnosticEvent(event.kind) {
            appendDiagnosticEventLocked(event)
        }
        guard let data = try? eventEncoder.encode(event) else { return }
        pendingEventBytes.append(data)
        pendingEventBytes.append(0x0A)
        if pendingEventBytes.count >= Self.eventFlushByteThreshold {
            flushPendingEventBytesLocked()
        } else {
            schedulePendingEventFlushLocked()
        }
    }

    private func appendDiagnosticEventLocked(_ event: PlaybackDebugEvent) {
        if diagnosticEventsRing.isEmpty {
            diagnosticEventsRing = Array(repeating: nil, count: Self.maxDiagnosticEvents)
        }
        let capacity = diagnosticEventsRing.count
        let writeIndex = (diagnosticEventsHead + diagnosticEventsCount) % capacity
        diagnosticEventsRing[writeIndex] = event
        if diagnosticEventsCount < capacity {
            diagnosticEventsCount += 1
        } else {
            diagnosticEventsHead = (diagnosticEventsHead + 1) % capacity
        }
    }

    private func orderedDiagnosticEventsLocked() -> [PlaybackDebugEvent] {
        guard diagnosticEventsCount > 0 else { return [] }
        let capacity = diagnosticEventsRing.count
        var result: [PlaybackDebugEvent] = []
        result.reserveCapacity(diagnosticEventsCount)
        for offset in 0..<diagnosticEventsCount {
            if let event = diagnosticEventsRing[(diagnosticEventsHead + offset) % capacity] {
                result.append(event)
            }
        }
        return result
    }

    private func schedulePendingEventFlushLocked() {
        guard pendingEventFlushWorkItem == nil else { return }
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, !self.isStopped else { return }
            self.pendingEventFlushWorkItem = nil
            self.flushPendingEventBytesLocked()
        }
        pendingEventFlushWorkItem = workItem
        queue.asyncAfter(
            deadline: DispatchTime(
                uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds + Self.eventFlushIntervalNanoseconds
            ),
            execute: workItem
        )
    }

    private func flushPendingEventBytesLocked() {
        pendingEventFlushWorkItem?.cancel()
        pendingEventFlushWorkItem = nil
        guard !pendingEventBytes.isEmpty else { return }
        do {
            try eventsHandle?.write(contentsOf: pendingEventBytes)
        } catch {
            PlaybackTrace.event(
                "debug.recorder.appendFailed error=\(error.localizedDescription)"
            )
        }
        pendingEventBytes.removeAll(keepingCapacity: true)
    }

    private static func isDiagnosticEvent(_ kind: String) -> Bool {
        kind == "audioRenderer.firstEnqueue"
            || kind.hasPrefix("deliveryContinuity.")
            || kind == "audioRenderer.prerollCompleted"
            || kind == "audioRenderer.rateActivated"
            || kind == "audioRenderer.statusChanged"
            || kind.hasPrefix("playbackActivation.")
            || kind.hasPrefix("playbackDelivery.stage.")
            || kind.contains("flush")
            || kind.contains("outputConfiguration")
            || kind.contains("warning")
    }

    private func refreshSnapshotLocked() {
        let now = DispatchTime.now().uptimeNanoseconds
        let deadline = lastSnapshotWriteTime + Self.snapshotIntervalNanoseconds
        if now >= deadline {
            cancelPendingSnapshotLocked()
            if let session {
                try? writeSnapshotLocked(session: session)
            }
            return
        }

        guard pendingSnapshotWorkItem == nil else { return }
        snapshotGeneration += 1
        let generation = snapshotGeneration
        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  !self.isStopped,
                  self.snapshotGeneration == generation,
                  let session = self.session else { return }
            self.pendingSnapshotWorkItem = nil
            try? self.writeSnapshotLocked(session: session)
        }
        pendingSnapshotWorkItem = workItem
        queue.asyncAfter(
            deadline: DispatchTime(uptimeNanoseconds: deadline),
            execute: workItem
        )
    }

    private func cancelPendingSnapshotLocked() {
        snapshotGeneration += 1
        pendingSnapshotWorkItem?.cancel()
        pendingSnapshotWorkItem = nil
    }

    private func writeCurrentManifest(
        root: URL,
        platform: String,
        session: SampleBufferPlaybackSession
    ) throws {
        let manifest: [String: String] = [
            "mediaSessionID": session.traceID,
            "platform": platform,
            "events": eventsURL.path,
            "snapshot": snapshotURL.path
        ]
        let data = try JSONSerialization.data(
            withJSONObject: manifest,
            options: [.prettyPrinted, .sortedKeys]
        )
        try data.write(to: root.appendingPathComponent("current.json"), options: .atomic)
    }
}
