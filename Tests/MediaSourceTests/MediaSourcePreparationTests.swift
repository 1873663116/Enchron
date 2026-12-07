import Foundation
@testable import MediaSource
import Synchronization
import Testing

@MainActor
struct MediaSourcePreparationTests {
    @Test("suspension rejects work, and cancellation or replacement rejects late results and failures")
    func preparationLifecycle() async throws {
        let preparation = MediaSourcePreparation()
        var didRun = false
        preparation.suspend()
        await #expect(throws: CancellationError.self) { _ = try await preparation.resolve { didRun = true; return "unexpected" } }
        #expect(!didRun)
        preparation.resume()
        #expect(try await preparation.resolve { "ready" } == "ready")

        for shouldThrow in [false, true] {
            let gate = PreparationGate()
            let old = Task {
                try await preparation.resolve { () -> String in
                    await gate.wait()
                    if shouldThrow { throw URLError(.cannotConnectToHost) }
                    return "old"
                }
            }
            while !gate.waiting { await Task.yield() }
            if !shouldThrow { preparation.cancel() }
            let next = try await preparation.resolve { "new" }
            gate.release()
            #expect(next == "new")
            await #expect(throws: CancellationError.self) { _ = try await old.value }
        }
    }
}

@MainActor
struct ExternalSubtitleDiscoveryTests {
    @Test("successful discovery transfers access while deadline and cancellation release late leases")
    func discoveryAccessLifecycle() async throws {
        let readyCount = Mutex(0)
        let ready = ExternalSubtitleDiscovery {
            [ResolvedExternalSubtitleSource(id: "ready", url: URL(fileURLWithPath: "/Movie.srt"), displayName: "Movie.srt", accessLease: MediaAccessLease { readyCount.withLock { $0 += 1 } })]
        }
        let sources = try await ready.resolve()
        #expect(sources.map(\.id) == ["ready"] && readyCount.withLock { $0 } == 0)
        sources.first?.accessLease?.release()
        #expect(readyCount.withLock { $0 } == 1)

        for useDeadline in [true, false] {
            let gate = PreparationGate()
            let releases = Mutex(0)
            let discovery = ExternalSubtitleDiscovery {
                await gate.wait()
                return [ResolvedExternalSubtitleSource(id: "late", url: URL(fileURLWithPath: "/Movie.srt"), displayName: "Movie.srt", accessLease: MediaAccessLease { releases.withLock { $0 += 1 } })]
            }
            let resolving = Task { useDeadline ? try await discovery.resolve(deadline: .milliseconds(30)) : try await discovery.resolve() }
            while !gate.waiting { await Task.yield() }
            if !useDeadline { resolving.cancel() }
            do {
                _ = try await resolving.value
                Issue.record("Timed out or cancelled subtitle discovery returned a source")
            } catch {
                if useDeadline {
                    #expect(error as? ExternalSubtitleDiscovery.DiscoveryError == .deadlineExceeded)
                    #expect(releases.withLock { $0 } == 0)
                } else {
                    #expect(error is CancellationError)
                }
            }
            gate.release()
            let deadline = ContinuousClock.now + .seconds(1)
            while releases.withLock({ $0 }) == 0, ContinuousClock.now < deadline { await Task.yield() }
            #expect(releases.withLock { $0 } == 1)
        }
    }
}

@MainActor
private final class PreparationGate {
    private var continuation: CheckedContinuation<Void, Never>?
    var waiting: Bool { continuation != nil }
    func wait() async { await withCheckedContinuation { continuation = $0 } }
    func release() {
        continuation?.resume()
        continuation = nil
    }
}
