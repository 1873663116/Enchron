import MediaSource
import XCTest
@testable import Enchron

nonisolated final class ConnectionSecurityPromptTests: XCTestCase {
    private let certificate = ServerCertificateInfo(address: "media.local:5006", certificateName: "media.local", sha256Fingerprint: "AA:BB", validFrom: nil, validUntil: nil)

    @MainActor
    func testPromptWaitsForModalDismissalAndHandlesCancellation() async {
        let coordinator = AppModalPresentationCoordinator()
        let modal = AppModalPresentationID("source-connection")
        let dismissalRequested = expectation(description: "presented modal dismissal requested")
        coordinator.modalDidPresent(modal) { dismissalRequested.fulfill() }
        let prompt = ConnectionSecurityPrompt(modalPresentationCoordinator: coordinator)
        let question = ConnectionSecurityQuestion.unverifiedCertificate(.firstContact(certificate))

        let approval = Task { await prompt.requestApproval(for: question) }
        await fulfillment(of: [dismissalRequested], timeout: 1)
        XCTAssertNil(prompt.question)
        coordinator.modalDidDismiss(modal)
        let presented = await waitUntil { prompt.question != nil }
        XCTAssertTrue(presented)
        XCTAssertEqual(prompt.question, question)
        prompt.resolve(approved: true)
        let approvedResult = await approval.value
        XCTAssertTrue(approvedResult)

        let cancelPrompt = ConnectionSecurityPrompt(modalPresentationCoordinator: AppModalPresentationCoordinator())
        let cancelTask = Task { await cancelPrompt.requestApproval(for: question) }
        let cancelPresented = await waitUntil { cancelPrompt.question != nil }
        XCTAssertTrue(cancelPresented)
        cancelPrompt.resolve(approved: false)
        let cancelledResult = await cancelTask.value
        XCTAssertFalse(cancelledResult)
        XCTAssertNil(cancelPrompt.question)
    }

    @MainActor
    func testQuestionWordingDistinguishesFirstContactReplacementAndCleartext() {
        let first = ConnectionSecurityQuestion.unverifiedCertificate(.firstContact(certificate))
        let replacement = ConnectionSecurityQuestion.unverifiedCertificate(.replacement(certificate, previousFingerprint: "CC:DD"))
        XCTAssertEqual(String(localized: first.title), "Cannot verify the server certificate")
        XCTAssertEqual(String(localized: replacement.title), "The server certificate has changed")
        XCTAssertFalse(String(describing: first.message).contains("CC:DD"))
        XCTAssertTrue(String(describing: replacement.message).contains("CC:DD") && String(describing: replacement.message).contains("AA:BB"))

        let cleartext = ConnectionSecurityQuestion.cleartextCredentials(host: "203.0.113.92")
        XCTAssertEqual(String(localized: cleartext.title), "This address will not encrypt your password")
        XCTAssertTrue(String(describing: cleartext.message).contains("203.0.113.92") && String(describing: cleartext.message).contains("https://"))
    }

    @MainActor
    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            await Task.yield()
        }
        return true
    }
}
