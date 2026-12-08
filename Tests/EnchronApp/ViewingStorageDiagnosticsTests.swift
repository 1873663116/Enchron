import DesignSystem
import Foundation
import MediaSource
import Playback
import XCTest
@testable import Enchron

#if DEBUG
nonisolated final class ViewingStorageDiagnosticsTests: XCTestCase {
    private func sha(_ char: String) -> String { "sha256:" + String(repeating: char, count: 64) }

    func testSnapshotEncodesOneClosedViewingAndStorageState() throws {
        let resumable = ViewingStateDiagnosticEntry(mediaIdentity: sha("b"), contentRevision: sha("2"), status: .resumable, positionSeconds: 120, durationSeconds: 3_600, completed: false)
        let completed = ViewingStateDiagnosticEntry(mediaIdentity: sha("a"), contentRevision: sha("1"), status: .completed, positionSeconds: 961, durationSeconds: 961, completed: true)
        let viewing = ViewingStateDiagnosticSnapshot(
            storeIdentity: "user-defaults:test", persistedRecordCount: 2, persistedBytes: 512, invalidRecordCount: 0, entries: [resumable, completed],
            protectedEntries: [.init(
                mediaIdentity: resumable.mediaIdentity, contentRevision: resumable.contentRevision,
                formatPreference: .standard, playbackModePreference: .window, trackSelectionPreference: nil
            )]
        )
        let container = ContainerIndexDebugSnapshot(
            cacheIdentity: sha("c"), digest: sha("d"),
            entries: [.init(contentRevision: resumable.contentRevision, digest: sha("e"), bytes: 1_028, contentLength: 10_000,
                            ranges: [.init(lowerBound: 0, upperBoundExclusive: 1_024, bytes: 1_024)], invalidFileCount: 0)]
        )
        let artwork = ArtworkStoreDebugSnapshot(storeIdentity: sha("f"), digest: sha("0"), entries: [], invalidFileCount: 0)
        let open = MediaByteStreamContainerIndexDebugSnapshot(
            scope: "media-byte-stream:open-2", contentRevision: resumable.contentRevision, containerIndexFinished: true,
            cacheHitRanges: [.init(lowerBound: 1_024, upperBoundExclusive: 2_048, bytes: 1_024)],
            sourceReadRanges: [.init(lowerBound: 8_192, upperBoundExclusive: 9_216, bytes: 1_024)], recordedRanges: []
        )
        let folder = ViewingStorageDiagnosticSnapshot.ProtectedState.Folder(id: "folder-b", parentID: nil, name: "Folder")
        let reference = ViewingStorageDiagnosticSnapshot.ProtectedState.Reference(id: "reference-a", folderID: folder.id, name: "fixture.mp4", sizeInBytes: 20_000)
        let protectedState = ViewingStorageDiagnosticSnapshot.ProtectedState(
            folders: [folder], references: [reference],
            playbackPreferences: .init(resumePolicy: "always-resume", endBehavior: "stop", defaultSpeed: 1, controlsAutoHideSeconds: 8)
        )
        let activePlayback = ViewingStorageDiagnosticSnapshot.ActivePlayback(
            sessionID: "session-1", mediaIdentity: resumable.mediaIdentity, contentRevision: resumable.contentRevision,
            viewingStateAuthority: "enchron-persistence", lifecycle: "playing", positionSeconds: 121, durationSeconds: 3_600, actualPlaybackSeconds: 16, endedNaturally: false
        )
        let snapshot = ViewingStorageDiagnosticSnapshot(
            viewingState: viewing, containerIndex: container, containerIndexOpen: open, artwork: artwork, protectedState: protectedState, activePlayback: activePlayback
        )

        XCTAssertEqual(snapshot.schema, ViewingStorageDiagnosticSnapshot.schemaValue)
        XCTAssertEqual([snapshot.viewingState.viewingRecordCount, snapshot.viewingState.resumableCount, snapshot.viewingState.completedCount], [2, 1, 1])
        XCTAssertEqual(snapshot.viewingState.entries.map(\.mediaIdentity), [completed.mediaIdentity, resumable.mediaIdentity])
        XCTAssertEqual(snapshot.containerIndex.totalBytes, 1_028)
        XCTAssertEqual(snapshot.containerIndex.entryCount, 1)
        XCTAssertEqual(snapshot.containerIndex.entries[0].ranges[0].upperBoundExclusive, 1_024)
        XCTAssertEqual(snapshot.containerIndexOpen, open)
        XCTAssertEqual(snapshot.protectedState.references, [reference])
        XCTAssertEqual(snapshot.artwork.entryCount, 0)
        XCTAssertEqual(snapshot.activePlayback?.positionSeconds, 121)

        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
        XCTAssertEqual(object["schema"] as? String, ViewingStorageDiagnosticSnapshot.schemaValue)
        let viewingObj = try XCTUnwrap(object["viewingState"] as? [String: Any])
        XCTAssertEqual(viewingObj["schema"] as? String, ViewingStateDiagnosticSnapshot.schemaValue)
        XCTAssertEqual(viewingObj["storeIdentity"] as? String, "user-defaults:test")
        let containerObj = try XCTUnwrap(object["containerIndex"] as? [String: Any])
        XCTAssertEqual(containerObj["schema"] as? String, ContainerIndexDebugSnapshot.schemaValue)
        XCTAssertEqual(containerObj["cacheIdentity"] as? String, container.cacheIdentity)
        let openObj = try XCTUnwrap(object["containerIndexOpen"] as? [String: Any])
        XCTAssertEqual(openObj["schema"] as? String, MediaByteStreamContainerIndexDebugSnapshot.schemaValue)
        XCTAssertEqual(openObj["scope"] as? String, open.scope)
        XCTAssertEqual(openObj["contentRevision"] as? String, resumable.contentRevision)
        XCTAssertEqual(openObj["containerIndexFinished"] as? Bool, true)
        let artworkObj = try XCTUnwrap(object["artwork"] as? [String: Any])
        XCTAssertEqual(artworkObj["schema"] as? String, ArtworkStoreDebugSnapshot.schemaValue)
        XCTAssertEqual(artworkObj["storeIdentity"] as? String, artwork.storeIdentity)
        let protectedObj = try XCTUnwrap(object["protectedState"] as? [String: Any])
        XCTAssertEqual(protectedObj["schema"] as? String, ViewingStorageDiagnosticSnapshot.ProtectedState.schemaValue)
        XCTAssertEqual(protectedObj["digest"] as? String, protectedState.digest)
        let activeObj = try XCTUnwrap(object["activePlayback"] as? [String: Any])
        XCTAssertEqual(activeObj["mediaIdentity"] as? String, resumable.mediaIdentity)
        XCTAssertEqual(activeObj["contentRevision"] as? String, resumable.contentRevision)
    }

    func testProtectedStateDigestIsOrderIndependentAndValueSensitive() {
        let prefs = ViewingStorageDiagnosticSnapshot.ProtectedState.PlaybackPreferences(resumePolicy: "ask-every-time", endBehavior: "play-next", defaultSpeed: 1.5, controlsAutoHideSeconds: 15)
        let folders: [ViewingStorageDiagnosticSnapshot.ProtectedState.Folder] = [.init(id: "b", parentID: nil, name: "B"), .init(id: "a", parentID: nil, name: "A")]
        let refs: [ViewingStorageDiagnosticSnapshot.ProtectedState.Reference] = [
            .init(id: "2", folderID: "b", name: "two.mp4", sizeInBytes: 2),
            .init(id: "1", folderID: "a", name: "one.mp4", sizeInBytes: 1)
        ]
        let first = ViewingStorageDiagnosticSnapshot.ProtectedState(folders: folders, references: refs, playbackPreferences: prefs)
        let reordered = ViewingStorageDiagnosticSnapshot.ProtectedState(folders: Array(folders.reversed()), references: Array(refs.reversed()), playbackPreferences: prefs)
        let changed = ViewingStorageDiagnosticSnapshot.ProtectedState(
            folders: folders, references: refs,
            playbackPreferences: .init(resumePolicy: prefs.resumePolicy, endBehavior: prefs.endBehavior, defaultSpeed: 2, controlsAutoHideSeconds: prefs.controlsAutoHideSeconds)
        )
        XCTAssertEqual(first, reordered)
        XCTAssertNotEqual(first.digest, changed.digest)
    }
}
#endif
