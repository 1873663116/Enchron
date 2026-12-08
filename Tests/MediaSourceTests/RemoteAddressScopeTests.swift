import Foundation
import MediaSource
import Synchronization
import Testing

struct RemoteAddressScopeTests {
    @Test("each address form lands in its expected scope", arguments: [
        ("127.0.0.1", RemoteAddressScope.loopback), ("127.255.255.254", .loopback), ("::1", .loopback),
        ("128.0.0.0", .publicAddress), ("126.255.255.255", .publicAddress), ("fec0::1", .publicAddress),
        ("fe80::1%en0", .linkLocal), ("febf::1", .linkLocal), ("169.254.0.1", .linkLocal), ("fe80::1", .linkLocal),
        ("10.0.0.0", .privateNetwork), ("10.255.255.255", .privateNetwork), ("172.16.0.0", .privateNetwork),
        ("172.31.255.255", .privateNetwork), ("192.168.0.0", .privateNetwork), ("192.168.5.28", .privateNetwork),
        ("fd7a:115c:a1e0::7301:67a9", .privateNetwork), ("fc00::1", .privateNetwork), ("fdff::1", .privateNetwork),
        ("[fd7a:115c:a1e0::7301:67a9]", .privateNetwork), ("::ffff:192.168.5.28", .privateNetwork),
        ("172.15.255.255", .publicAddress), ("172.32.0.0", .publicAddress), ("192.167.255.255", .publicAddress),
        ("192.169.0.0", .publicAddress), ("100.63.255.255", .publicAddress), ("100.128.0.0", .publicAddress),
        ("fe00::1", .publicAddress), ("2001:db8::1", .publicAddress), ("::ffff:203.0.113.92", .publicAddress),
        ("203.0.113.92", .publicAddress), ("203.0.113.8", .publicAddress),
        ("100.64.0.0", .carrierGradeNAT), ("100.100.100.100", .carrierGradeNAT), ("100.127.255.255", .carrierGradeNAT),
        ("mac-mini.local", .multicastDNSName), ("Mac-mini.LOCAL", .multicastDNSName),
        ("mac-mini", .unqualifiedName), ("mac-mini.tailnet.example", .qualifiedName), ("myserver.duckdns.org", .qualifiedName)
    ])
    func scopeOfHost(host: String, expected: RemoteAddressScope) {
        #expect(RemoteAddressScope(host: host) == expected)
    }

    @Test("only public addresses and qualified names let cleartext reach the internet", arguments: [
        (RemoteAddressScope.loopback, true), (.privateNetwork, true), (.linkLocal, true), (.carrierGradeNAT, true),
        (.multicastDNSName, true), (.unqualifiedName, true), (.publicAddress, false), (.qualifiedName, false)
    ])
    func containment(scope: RemoteAddressScope, keepsCleartextOff: Bool) {
        #expect(scope.keepsCleartextOffThePublicInternet == keepsCleartextOff)
    }
}

struct CleartextExposurePolicyTests {
    @Test("decision covers scheme, address scope, and acknowledgement", arguments: [
        ("http://192.168.5.28:8096", CleartextExposureDecision.proceed), ("http://100.100.100.100:8096", .proceed),
        ("http://mac-mini.local:8096", .proceed), ("https://203.0.113.92:8096", .proceed), ("HTTPS://203.0.113.92:8096", .proceed),
        ("http://203.0.113.92:8096", .askBeforeSending(host: "203.0.113.92")),
        ("HTTP://203.0.113.92:8096", .askBeforeSending(host: "203.0.113.92")),
        ("http://myserver.duckdns.org", .askBeforeSending(host: "myserver.duckdns.org"))
    ])
    func decision(address: String, expected: CleartextExposureDecision) throws {
        #expect(try makePolicy().decision(for: try #require(URL(string: address))) == expected)
    }

    @Test("acknowledgement silences any port, handler remembers approval only, and missing handler proceeds")
    func authorizationLifecycle() async throws {
        let exposed = try #require(URL(string: "http://203.0.113.92:8096"))
        let otherPort = try #require(URL(string: "http://203.0.113.92:8920"))
        let contained = try #require(URL(string: "http://192.168.5.28:8096"))

        let ack = try makePolicy()
        #expect(ack.decision(for: exposed) == .askBeforeSending(host: "203.0.113.92"))
        ack.acknowledge(host: "203.0.113.92")
        #expect(ack.decision(for: exposed) == .proceed && ack.decision(for: otherPort) == .proceed)

        let approvedHosts = Mutex<[String]>([])
        let approvePolicy = try makePolicy()
        approvePolicy.approvalHandler = { host in approvedHosts.withLock { $0.append(host) }; return true }
        #expect(await approvePolicy.authorize(exposed))
        #expect(await approvePolicy.authorize(exposed))
        #expect(approvedHosts.withLock { $0 } == ["203.0.113.92"])

        let declinedHosts = Mutex<[String]>([])
        let declinePolicy = try makePolicy()
        declinePolicy.approvalHandler = { host in declinedHosts.withLock { $0.append(host) }; return false }
        #expect(await declinePolicy.authorize(exposed) == false)
        #expect(await declinePolicy.authorize(exposed) == false)
        #expect(declinedHosts.withLock { $0 } == ["203.0.113.92", "203.0.113.92"])

        let unwired = try makePolicy()
        #expect(await unwired.authorize(exposed))
        #expect(await unwired.authorize(contained))
        #expect(unwired.decision(for: exposed) == .askBeforeSending(host: "203.0.113.92"))
    }

    private func makePolicy() throws -> CleartextExposurePolicy {
        CleartextExposurePolicy(defaults: try #require(UserDefaults(suiteName: "cleartext-exposure-policy-tests.\(UUID().uuidString)")))
    }
}
