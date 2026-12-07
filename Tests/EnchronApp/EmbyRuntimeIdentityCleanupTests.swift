import Foundation
import XCTest
@testable import Enchron

#if DEBUG
nonisolated final class EmbyRuntimeIdentityCleanupTests: XCTestCase {
    private enum OpFailure: Error, Equatable {
        case invalidArguments
        case missingIdentity
        case downstreamPreparation
    }

    func testCleanupOnSuccessFailureMissingFileAndRemovalError() async throws {
        let okURL = try makeIdentityFile()
        let okReceipt = try await perform(EmbyRuntimeIdentityCleanup(fileURL: okURL, fileManager: .default)) { "prepared" }
        XCTAssertEqual(okReceipt, "prepared")
        XCTAssertFalse(FileManager.default.fileExists(atPath: okURL.path))

        for failure in [OpFailure.invalidArguments, .downstreamPreparation] {
            let url = try makeIdentityFile()
            await expectFailure(failure) { try await self.perform(EmbyRuntimeIdentityCleanup(fileURL: url, fileManager: .default)) { throw failure } }
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }

        let missingURL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .notDirectory)
        await expectFailure(.missingIdentity) { try await self.perform(EmbyRuntimeIdentityCleanup(fileURL: missingURL, fileManager: .default)) { throw OpFailure.missingIdentity } }

        let protectedURL = URL(filePath: "/Documents/Regression/emby-runtime-identity.json")
        var removedURL: URL?
        let failingCleanup = EmbyRuntimeIdentityCleanup(fileURL: protectedURL) { url in
            removedURL = url
            throw CocoaError(.fileWriteNoPermission)
        }
        do {
            _ = try await perform(failingCleanup) { "prepared" }
            XCTFail("Expected cleanup failure.")
        } catch {
            XCTAssertEqual(error.localizedDescription, "The staged Emby runtime identity could not be removed.")
        }
        XCTAssertEqual(removedURL, protectedURL)
    }

    private func makeIdentityFile() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "emby-runtime-identity.json", directoryHint: .notDirectory)
        try Data([0x65, 0x6D, 0x62, 0x79]).write(to: file)
        return file
    }

    private func expectFailure(_ expected: OpFailure, operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Expected \(expected).")
        } catch let failure as OpFailure {
            XCTAssertEqual(failure, expected)
        } catch {
            XCTFail("Unexpected failure: \(type(of: error)).")
        }
    }

    private func perform<T: Sendable>(_ cleanup: EmbyRuntimeIdentityCleanup, operation: @escaping @MainActor () async throws -> T) async throws -> T {
        try await Task { @MainActor in try await cleanup.perform(operation) }.value
    }
}
#endif
