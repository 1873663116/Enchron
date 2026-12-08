@preconcurrency import AVFoundation
import Darwin
import Foundation

public enum RendererLeadBudget {
    public enum MemoryPressure: Sendable, Equatable {
        case normal
        case warning
        case critical
    }

    static let schedulingSlackFrames = 2

    static let minimumOutputLagFrames = 2

#if DEBUG
    static let localMaximumFrames = environmentInteger("ENCHRON_RENDERER_LEAD_MAX_FRAMES") ?? 32

    static let remoteMaximumFrames = environmentInteger("ENCHRON_RENDERER_LEAD_MAX_FRAMES") ?? 48
#else
    static let localMaximumFrames = 32

    static let remoteMaximumFrames = 48
#endif

    static let rampSeconds = 1.5

    static let warningCeilingFrames = 24

    static let criticalCeilingFrames = 16

#if DEBUG
    private static let overrideLock = NSLock()
    nonisolated(unsafe) private static var fixedFramesOverride: Int?

    public static func setFixedFramesOverride(_ frames: Int?) {
        overrideLock.withLock { fixedFramesOverride = frames.map { max(1, $0) } }
    }

    public static var currentFixedFramesOverride: Int? {
        overrideLock.withLock { fixedFramesOverride }
    }
#endif

    static func outputLagFrames(reorderDepth: Int) -> Int {
        max(reorderDepth, minimumOutputLagFrames)
    }

    static func floorFrames(reorderDepth: Int) -> Int {
        outputLagFrames(reorderDepth: reorderDepth) + schedulingSlackFrames
    }

    static func maximumFrames(isRemoteSource: Bool) -> Int {
        isRemoteSource ? remoteMaximumFrames : localMaximumFrames
    }

    static func ceilingFrames(
        reorderDepth: Int,
        isRemoteSource: Bool,
        memoryPressure: MemoryPressure
    ) -> Int {
        let floor = floorFrames(reorderDepth: reorderDepth)
        let sourceCeiling = max(floor, maximumFrames(isRemoteSource: isRemoteSource))
        let step: Int
        switch memoryPressure {
        case .normal: step = sourceCeiling
        case .warning: step = max(warningCeilingFrames, floor)
        case .critical: step = max(criticalCeilingFrames, floor)
        }
        return min(sourceCeiling, step)
    }

    static func frames(
        reorderDepth: Int,
        isRemoteSource: Bool,
        secondsSinceDeliveryStart: Double?,
        memoryPressure: MemoryPressure
    ) -> Int {
#if DEBUG
        if let fixed = currentFixedFramesOverride {
            return fixed
        }
#endif
        let floor = floorFrames(reorderDepth: reorderDepth)
        let ceiling = ceilingFrames(
            reorderDepth: reorderDepth,
            isRemoteSource: isRemoteSource,
            memoryPressure: memoryPressure
        )
        guard let elapsed = secondsSinceDeliveryStart, elapsed.isFinite, elapsed > 0 else {
            return floor
        }
        let progress = min(1, elapsed / rampSeconds)
        return floor + Int((Double(ceiling - floor) * progress).rounded(.down))
    }

#if DEBUG
    private static func environmentInteger(_ name: String) -> Int? {
        guard let raw = ProcessInfo.processInfo.environment[name],
              let value = Int(raw), value > 0 else { return nil }
        return value
    }
#endif
}

enum ProcessMemory {
    static var availableBytes: Int {
        #if os(iOS) || os(visionOS) || os(tvOS)
        os_proc_available_memory()
        #else
        Int.max
        #endif
    }
}

struct RendererFramesInFlight {
    private var heap: [Double] = []

    mutating func record(presentationEnd: Double) {
        guard presentationEnd.isFinite else { return }
        var index = heap.count
        heap.append(presentationEnd)
        while index > 0 {
            let parent = (index - 1) >> 1
            if heap[parent] <= presentationEnd { break }
            heap[index] = heap[parent]
            index = parent
        }
        heap[index] = presentationEnd
    }

    mutating func count(timelineSeconds: Double) -> Int {
        while let first = heap.first, first <= timelineSeconds {
            popMin()
        }
        return heap.count
    }

    func earliestRetirement() -> Double? {
        heap.first
    }

    mutating func removeAll() {
        heap.removeAll(keepingCapacity: true)
    }

    private mutating func popMin() {
        guard let last = heap.popLast(), !heap.isEmpty else { return }
        var index = 0
        let count = heap.count
        while true {
            let left = (index << 1) + 1
            if left >= count { break }
            let right = left + 1
            let smallest = (right < count && heap[right] < heap[left]) ? right : left
            if last <= heap[smallest] { break }
            heap[index] = heap[smallest]
            index = smallest
        }
        heap[index] = last
    }
}
