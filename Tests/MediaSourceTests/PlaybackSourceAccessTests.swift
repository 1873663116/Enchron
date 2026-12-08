import Foundation
import MediaSource
import Synchronization
import Testing

struct PlaybackSourceAccessTests {
    @Test("leases release idempotently under serial and concurrent teardown, support retry acquisition, and bind to ResolvedMediaSource")
    func leaseLifecycleAndOwnership() throws {
        let serial = Mutex(0)
        let lease = MediaAccessLease { serial.withLock { $0 += 1 } }
        lease.release()
        lease.release()
        #expect(serial.withLock { $0 } == 1)

        let acquired = Mutex(0)
        let released = Mutex(0)
        let candidate = MediaAccessLease(acquire: { acquired.withLock { $0 += 1 }; return true }, release: { released.withLock { $0 += 1 } })
        let retryable = try #require(candidate)
        #expect(acquired.withLock { $0 } == 1)
        retryable.release()
        #expect(released.withLock { $0 } == 1)
        #expect(retryable.ensureActive() && acquired.withLock { $0 } == 2)
        retryable.release()
        #expect(released.withLock { $0 } == 2)

        let concurrent = Mutex(0)
        let shared = MediaAccessLease { concurrent.withLock { $0 += 1 } }
        DispatchQueue.concurrentPerform(iterations: 64) { _ in shared.release() }
        #expect(concurrent.withLock { $0 } == 1)

        let url = try #require(URL(string: "http://127.0.0.1/media"))
        let owned = Mutex(0)
        var weakLease: MediaAccessLease? = MediaAccessLease { owned.withLock { $0 += 1 } }
        var source: ResolvedMediaSource? = ResolvedMediaSource(url: url, accessLease: weakLease)
        weakLease = nil
        #expect(source?.accessLease != nil && owned.withLock { $0 } == 0)
        source = nil
        #expect(owned.withLock { $0 } == 1)

        let manual = Mutex(0)
        var explicitSource: ResolvedMediaSource? = ResolvedMediaSource(url: url, accessLease: MediaAccessLease { manual.withLock { $0 += 1 } })
        let access = try #require(explicitSource?.accessLease)
        access.release()
        access.release()
        explicitSource = nil
        #expect(manual.withLock { $0 } == 1)

        let oneShot = try #require(ResolvedMediaSource(url: url, accessLease: MediaAccessLease {}).accessLease)
        oneShot.release()
        #expect(!oneShot.ensureActive())
    }
}
