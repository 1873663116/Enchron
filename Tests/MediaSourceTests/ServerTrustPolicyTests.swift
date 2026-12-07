import Foundation
@testable import MediaSource
import Testing

struct ServerTrustPolicyTests {
    @Test("replaced certificates report without asking, first contact reports no change, and approval is scoped to connection")
    @MainActor
    func untrustedCertificateReportingAndApprovalScope() async throws {
        let suite = "ServerTrustPolicyTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var approvalRequests = 0
        var changes: [ServerCertificateChange] = []
        let policy = ServerTrustPolicy(defaults: defaults)
        policy.approvalHandler = { _ in approvalRequests += 1; return true }
        policy.certificateChangeHandler = { changes.append($0) }

        #expect(policy.reportUntrustedCertificate(address: "media.example:443", currentFingerprint: "DD:EE:FF", previousFingerprint: "AA:BB:CC") == false)
        await Task.yield()
        #expect(approvalRequests == 0)
        #expect(changes == [ServerCertificateChange(address: "media.example:443", previousFingerprint: "AA:BB:CC", currentFingerprint: "DD:EE:FF")])

        changes.removeAll()
        #expect(policy.reportUntrustedCertificate(address: "new.example:443", currentFingerprint: "11:22:33", previousFingerprint: nil) == false)
        await Task.yield()
        #expect(changes.isEmpty)

        let inside = try await policy.withConnectionApproval(to: try #require(URL(string: "https://media.example"))) {
            policy.reportUntrustedCertificate(address: "media.example:443", currentFingerprint: "DD:EE:FF", previousFingerprint: "AA:BB:CC")
        }
        let outside = policy.reportUntrustedCertificate(address: "media.example:443", currentFingerprint: "DD:EE:FF", previousFingerprint: "AA:BB:CC")
        await Task.yield()
        #expect(inside && !outside && changes.count == 2)
    }
}
