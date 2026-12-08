import Foundation
import MediaSource
import Testing
@testable import MediaLibrary

struct RemoteSourceMediaIdentityContractTests {
    @Test("equivalent remote entries share identity while distinct accounts do not")
    func remoteMediaIdentityScoping() throws {
        let first = try FileBrowsingDomain.ConnectionInfo.remote(sourceType: .smb, address: "192.0.2.10")
        let recreated = try FileBrowsingDomain.ConnectionInfo.remote(sourceType: .smb, address: "192.0.2.10")
        #expect(MediaIdentity.remote(sourceKey: first.mediaIdentitySourceKey, canonicalPath: "/Share/Episode 01.mkv")
            == MediaIdentity.remote(sourceKey: recreated.mediaIdentitySourceKey, canonicalPath: "/Share/Episode 01.mkv"))

        let tenantOne = try FileBrowsingDomain.ConnectionInfo.remote(sourceType: .webDAV, address: "https://media.example.test/library", username: "tenant-one")
        let tenantTwo = try FileBrowsingDomain.ConnectionInfo.remote(sourceType: .webDAV, address: "https://media.example.test/library", username: "tenant-two")
        #expect(MediaIdentity.remote(sourceKey: tenantOne.mediaIdentitySourceKey, canonicalPath: "/video.mkv")
            != MediaIdentity.remote(sourceKey: tenantTwo.mediaIdentitySourceKey, canonicalPath: "/video.mkv"))
    }
}
