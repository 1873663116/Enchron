import MediaLibrary
import XCTest

nonisolated final class SourceConnectionDraftTests: XCTestCase {
    func testDismissalPreservesNonSecretInputAndSuccessClearsDraft() {
        var draft = SourceConnectionDraft(name: "Living Room", address: "media.local:5006", username: "viewer", password: "secret", connectsAsGuest: true)
        draft.clearAfterDismissal()
        XCTAssertEqual([draft.name, draft.address, draft.username], ["Living Room", "media.local:5006", "viewer"])
        XCTAssertTrue(draft.password.isEmpty && draft.connectsAsGuest)
        draft.clearAfterSuccessfulConnection()
        XCTAssertEqual(draft, SourceConnectionDraft())
    }
}
