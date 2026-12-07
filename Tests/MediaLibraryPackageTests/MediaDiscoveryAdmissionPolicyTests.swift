import MediaLibrary
import XCTest

nonisolated final class MediaDiscoveryAdmissionPolicyTests: XCTestCase {
    func testDiscoveryAdmissionScopeNormalizationAndPlayableDerivation() {
        let expected: Set<String> = ["mp4", "mkv", "avi", "mov", "m4v", "webm", "ts", "m2ts", "flv", "iso", "m4a", "mp3", "flac", "wav", "ogg", "opus", "aiff"]
        XCTAssertEqual(FileBrowsingDomain.MediaDiscoveryAdmissionPolicy.mediaFiles.allowedExtensions, expected)
        XCTAssertEqual(FileBrowsingDomain.MediaDiscoveryAdmissionPolicy(allowedExtensions: ["MP4", "MkV", "ISO"]).allowedExtensions, ["mp4", "mkv", "iso"])
        XCTAssertEqual(FileBrowsingDomain.FileFilter.playable.allowedExtensions, FileBrowsingDomain.MediaDiscoveryAdmissionPolicy.mediaFiles.allowedExtensions)
    }
}
