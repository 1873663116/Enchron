import Foundation
import MediaSource
import Testing
@testable import Playback

@MainActor
struct PlaybackDomainContractTests {
    @Test("viewing state, end affordance, custom angle normalization, and playback accumulation contracts")
    func domainPoliciesAndAccumulator() {
        #expect(ViewingStatePolicy.mutation(for: .init(durationSeconds: 0, positionSeconds: 0, actualPlaybackSeconds: 30, endedNaturally: false)) == .unchanged)
        #expect(ViewingStatePolicy.mutation(for: .init(durationSeconds: 3_600, positionSeconds: 120, actualPlaybackSeconds: 14.9, endedNaturally: false)) == .unchanged)
        let resumeEv = PlaybackSessionEvidence(durationSeconds: 3_600, positionSeconds: 1_800, actualPlaybackSeconds: 30, endedNaturally: false)
        #expect(ViewingStatePolicy.mutation(for: resumeEv) == .save(.resumable(positionSeconds: 1_800, durationSeconds: 3_600)))
        #expect(ViewingStatePolicy.mutation(for: .init(durationSeconds: 3_600, positionSeconds: 3_300, actualPlaybackSeconds: 30, endedNaturally: false)) == .remove)
        #expect(ViewingStatePolicy.mutation(for: .init(durationSeconds: 900, positionSeconds: 900, actualPlaybackSeconds: 15, endedNaturally: true)) == .save(.completed(durationSeconds: 900)))

        #expect(PlaybackEndPolicy.affordance(for: .repeatOne, nextAvailable: false) == .replay)
        #expect(PlaybackEndPolicy.affordance(for: .playNext, nextAvailable: true) == .playNext(available: true))
        #expect(PlaybackEndPolicy.affordance(for: .playNext, nextAvailable: false) == .playNext(available: false))

        let snapped = MediaFormatPolicy.normalized(MediaFormat(projection: .customAngle, horizontalFieldOfViewDegrees: 237, stereoLayout: .mono))
        #expect(snapped.horizontalFieldOfViewDegrees == 240)

        var acc = ActualPlaybackAccumulator()
        let start = Date(timeIntervalSince1970: 100)
        acc.record(positionSeconds: 10, at: start, isPlaying: true, playbackRate: 1)
        acc.record(positionSeconds: 11, at: start.addingTimeInterval(1), isPlaying: true, playbackRate: 1)
        acc.markDiscontinuity()
        acc.record(positionSeconds: 3_000, at: start.addingTimeInterval(2), isPlaying: true, playbackRate: 1)
        acc.record(positionSeconds: 3_001, at: start.addingTimeInterval(3), isPlaying: true, playbackRate: 1)
        #expect(abs(acc.seconds - 2) < 0.001)
    }

    @Test("media state store keys viewing state and format by content revision")
    func mediaStateStoreKeysViewingStateAndFormatByContentRevision() async throws {
        let suiteName = "app.domain-checks.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let panoramic = MediaFormat(projection: .equirectangular360, stereoLayout: .mono)
        let id = MediaIdentity.local(resourceIdentifier: Data([0x01]))
        let original = VersionedMediaIdentity(mediaIdentity: id, contentRevision: .file(resourceIdentifier: Data([0x01]), sizeInBytes: 1_000, modifiedAt: Date(timeIntervalSince1970: 100)))
        let replacement = VersionedMediaIdentity(mediaIdentity: id, contentRevision: .file(resourceIdentifier: Data([0x01]), sizeInBytes: 2_000, modifiedAt: Date(timeIntervalSince1970: 200)))
        let store = MediaStateStore(suiteName: suiteName)

        await store.applyViewingMutation(.save(.resumable(positionSeconds: 120, durationSeconds: 3_600)), for: original)
        await store.saveFormat(panoramic, for: original)
        #expect(await store.loadValidated(for: original)?.viewingStatus == .resumable(positionSeconds: 120, durationSeconds: 3_600))

        await store.applyViewingMutation(.remove, for: original)
        let afterStartOver = await store.loadValidated(for: original)
        #expect(afterStartOver?.viewingStatus == nil && afterStartOver?.formatPreference == panoramic)

        await store.applyViewingMutation(.save(.resumable(positionSeconds: 120, durationSeconds: 3_600)), for: original)
        #expect(await store.viewingProjection(for: id) == .resumable(positionSeconds: 120, durationSeconds: 3_600))

        #if DEBUG
        let compID = MediaIdentity.local(resourceIdentifier: Data([0x02]))
        let compVer = VersionedMediaIdentity(mediaIdentity: compID, contentRevision: .file(resourceIdentifier: Data([0x02]), sizeInBytes: 961, modifiedAt: Date(timeIntervalSince1970: 300)))
        await store.applyViewingMutation(.save(.completed(durationSeconds: 961)), for: compVer)
        let before = await store.debugSnapshot()
        #expect(before.schema == ViewingStateDiagnosticSnapshot.schemaValue && before.persistedRecordCount == 2 && before.viewingRecordCount == 2)
        #expect(before.resumableCount == 1 && before.completedCount == 1 && before.invalidRecordCount == 0 && before.protectedEntries.count == 1)
        #expect(before.entries.contains(ViewingStateDiagnosticEntry(
            mediaIdentity: "sha256:\(id.storageKey)", contentRevision: "sha256:\(original.contentRevision.storageKey)",
            status: .resumable, positionSeconds: 120, durationSeconds: 3_600, completed: false
        )))
        #expect(before.entries.contains(ViewingStateDiagnosticEntry(
            mediaIdentity: "sha256:\(compID.storageKey)", contentRevision: "sha256:\(compVer.contentRevision.storageKey)",
            status: .completed, positionSeconds: 961, durationSeconds: 961, completed: true
        )))

        await store.clearViewingStates()
        let after = await store.debugSnapshot()
        #expect(after.storeIdentity == before.storeIdentity && after.persistedRecordCount == 1 && after.viewingRecordCount == 0)
        #expect(after.resumableCount == 0 && after.completedCount == 0 && after.protectedEntries == before.protectedEntries && after.protectedStateDigest == before.protectedStateDigest)
        #endif

        #expect(await store.loadValidated(for: replacement) == nil)
    }
}
