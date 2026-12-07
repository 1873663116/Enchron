import Foundation
import Testing
@testable import MediaSource

#if DEBUG
@Suite(.serialized)
struct MediaByteStreamContainerIndexDiagnosticsTests {
    @Test("container-index diagnostics distinguish first-open writes from second-open hits")
    func distinguishesFirstAndSecondOpenRanges() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = MediaByteStreamServer(readChunkSize: 4, debugContainerIndexCache: ContainerIndexCache(debugRootURL: root))
        defer { Task { await server.stopAndWait() } }

        let revision = ContentRevision.remote(entityTag: "diagnostic-revision", sizeInBytes: 12)
        let expectedRevision = "sha256:\(revision.storageKey)"
        let expectedRanges = [
            ContainerIndexDebugRange(lowerBound: 0, upperBoundExclusive: 4, bytes: 4),
            ContainerIndexDebugRange(lowerBound: 4, upperBoundExclusive: 8, bytes: 4)
        ]

        let firstSource = ConformanceByteRangeSource(payload: "0123456789ab")
        let firstHandle = try await server.register(source: firstSource, filename: "first.mkv")
        firstHandle.useContainerIndex(for: revision)
        for range in ["bytes=4-7", "bytes=0-3"] {
            let resp = try await sendConformanceRequest(.range(range), to: firstHandle.url)
            #expect(resp.statusCode == 206 && resp.body.count == 4)
        }
        let collecting = try #require(firstHandle.debugCounters()?.containerIndexOpen)
        #expect(collecting.contentRevision == expectedRevision && collecting.containerIndexFinished == false)
        firstHandle.finishContainerIndex()
        let first = try #require(firstHandle.debugCounters()?.containerIndexOpen)
        firstHandle.release()
        #expect(first.scope == collecting.scope && first.contentRevision == expectedRevision && first.containerIndexFinished)
        #expect(first.cacheHitRanges.isEmpty && first.sourceReadRanges == expectedRanges && first.recordedRanges == expectedRanges)

        let secondSource = ConformanceByteRangeSource(payload: "abcdefghijkl")
        let secondHandle = try await server.register(source: secondSource, filename: "second.mkv")
        defer { secondHandle.release() }
        secondHandle.useContainerIndex(for: revision)
        for range in ["bytes=4-7", "bytes=0-3"] {
            let resp = try await sendConformanceRequest(.range(range), to: secondHandle.url)
            #expect(resp.statusCode == 206 && resp.body.count == 4)
        }
        secondHandle.finishContainerIndex()
        let second = try #require(secondHandle.debugCounters()?.containerIndexOpen)
        #expect(second.scope != first.scope && second.contentRevision == expectedRevision && second.containerIndexFinished)
        #expect(second.cacheHitRanges == expectedRanges && second.sourceReadRanges.isEmpty && second.recordedRanges.isEmpty)
        #expect(firstSource.requestedRanges == [4..<8, 0..<4] && secondSource.requestedRanges.isEmpty)
        await server.stopAndWait()
    }
}
#endif
