import CryptoKit
import Foundation
import MediaLibrary
import XCTest
@testable import Enchron

nonisolated final class LibraryEvidenceSnapshotTests: XCTestCase {
    @MainActor
    func testStagedFolderAndProductStateResetReceipt() throws {
        let inbox = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let root = inbox.appending(path: "Disc")
        let bdmv = root.appending(path: "BDMV")
        try FileManager.default.createDirectory(at: bdmv, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: inbox) }
        try Data([1, 2, 3]).write(to: bdmv.appending(path: "index.bdmv"))
        XCTAssertEqual(try StagedMediaFolder(inbox: inbox, directory: "Disc", entry: .root).url.path, root.path)
        XCTAssertEqual(try StagedMediaFolder(inbox: inbox, directory: "Disc", entry: .bdmv).url.path, bdmv.path)
        XCTAssertEqual(try Data(contentsOf: bdmv.appending(path: "index.bdmv")), Data([1, 2, 3]))
        try FileManager.default.createSymbolicLink(at: inbox.appending(path: "Link"), withDestinationURL: root)
        for name in ["", ".", "..", "../Disc", "Disc/BDMV", "Link", "Missing"] {
            XCTAssertThrowsError(try StagedMediaFolder(inbox: inbox, directory: name, entry: .root))
        }

        let suite = "ProductStateResetReceiptTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("progress", forKey: "enchron.playback.progress")
        defaults.set("fingerprint", forKey: "server-certificate-fingerprint.example")
        defaults.set("preserve", forKey: "unrelated.preference")
        XCTAssertEqual(ProductStateResetReceipt.managedDefaultKeys(in: defaults), ["enchron.playback.progress", "server-certificate-fingerprint.example"])
        let receipt = ProductStateResetReceipt(
            removedReferenceCount: 2, removedFolderCount: 1, removedManagedDefaultKeys: ["z", "a"],
            remainingReferenceCount: 0, remainingFolderCount: 2, remainingManagedDefaultKeys: ["y", "b"], createdFolderNames: ["Second", "First"]
        )
        XCTAssertEqual(receipt.schema, ProductStateResetReceipt.schemaValue)
        XCTAssertEqual(receipt.removedManagedDefaultKeys, ["a", "z"])
        XCTAssertEqual(receipt.remainingManagedDefaultKeys, ["b", "y"])
        XCTAssertEqual(receipt.createdFolderNames, ["First", "Second"])
    }

    @MainActor
    func testSnapshotsAndDirectoryMediaImportReceipts() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let inbox = root.appending(path: "TestMediaInbox", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let source = root.appending(path: "source.mp4")
        let sourceBytes = Data("source-bytes".utf8)
        try sourceBytes.write(to: source)
        let stagedBytes = Data("staged-bytes".utf8)
        try stagedBytes.write(to: inbox.appending(path: "fixture.mp4"))

        var library = FileBrowsingDomain.MediaLibrary()
        let folder = try library.createFolder(named: "Destination")
        let refID = UUID()
        try library.add(.init(
            id: refID, name: source.lastPathComponent,
            locator: .file(bookmark: try source.bookmarkData(options: .minimalBookmark), relativePath: ""),
            sizeInBytes: Int64(sourceBytes.count)
        ), to: folder.id)
        let snapshot = LibraryEvidenceSnapshot(library: library, folders: [folder], inboxURL: inbox, fileManager: .default)
        XCTAssertEqual(snapshot.folders, [.init(id: folder.id.uuidString.lowercased(), parentID: nil, name: "Destination")])
        let ref = try XCTUnwrap(snapshot.references.first)
        XCTAssertEqual(ref.id, refID.uuidString.lowercased())
        XCTAssertEqual(ref.folderID, folder.id.uuidString.lowercased())
        XCTAssertEqual(ref.locatorKind, "file")
        XCTAssertEqual(ref.sourcePath, source.path)
        XCTAssertEqual(ref.sourceExists, true)
        XCTAssertEqual(ref.sourceDigest, digest(sourceBytes))
        XCTAssertEqual(snapshot.stagedFiles, [.init(name: "fixture.mp4", sizeInBytes: Int64(stagedBytes.count), digest: digest(stagedBytes))])

        var remoteLib = FileBrowsingDomain.MediaLibrary()
        let remoteRefID = UUID()
        try remoteLib.add(.init(id: remoteRefID, name: "remote.mkv", locator: .sourceItem(dataSourceID: UUID(), path: "/library/remote.mkv")))
        let remoteRef = try XCTUnwrap(LibraryEvidenceSnapshot(library: remoteLib, folders: [], inboxURL: root, fileManager: .default).references.first)
        XCTAssertEqual(remoteRef.id, remoteRefID.uuidString.lowercased())
        XCTAssertEqual(remoteRef.locatorKind, "sourceItem")
        XCTAssertEqual(remoteRef.sourcePath, "/library/remote.mkv")
        XCTAssertNil(remoteRef.sourceExists)
        XCTAssertNil(remoteRef.sourceDigest)
        XCTAssertTrue(remoteRef.sourceIdentity.hasPrefix("sha256:") && remoteRef.sourceIdentity.count == 71)

        let members = ["Aggregate.mkv", "Aggregate.zh-CN.srt", "Aggregate.styled.ass"]
        for (idx, name) in members.enumerated() { try Data(repeating: UInt8(idx + 1), count: idx + 1).write(to: inbox.appending(path: name)) }
        let dirSource = try TestMediaDirectorySource(directoryName: "Aggregate Source", mediaFileName: "Aggregate.mkv", memberFileNames: members)
        let dir = try dirSource.materialize(in: inbox, fileManager: .default)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), members.sorted())
        XCTAssertTrue(members.allSatisfy { FileManager.default.fileExists(atPath: inbox.appending(path: $0).path) })
        let dirRefID = UUID()
        let receipt = try DirectoryMediaImportReceipt(
            source: dirSource,
            reference: .init(id: dirRefID, name: "Aggregate.mkv", locator: .file(bookmark: try dir.bookmarkData(options: .minimalBookmark), relativePath: "Aggregate.mkv")),
            fileManager: .default
        )
        XCTAssertEqual(receipt.schema, DirectoryMediaImportReceipt.schemaValue)
        XCTAssertEqual(receipt.referenceID, dirRefID.uuidString.lowercased())
        XCTAssertEqual(receipt.bookmarkRootPath, dir.standardizedFileURL.path)
        XCTAssertTrue(receipt.bookmarkRootIsDirectory)
        XCTAssertEqual(receipt.mediaRelativePath, "Aggregate.mkv")
        XCTAssertEqual(receipt.mediaSourcePath, dir.appending(path: "Aggregate.mkv").standardizedFileURL.path)
        XCTAssertEqual(receipt.memberFileNames, members.sorted())
    }

    nonisolated private func digest(_ data: Data) -> String {
        "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
