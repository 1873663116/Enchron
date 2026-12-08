import CryptoKit
import Foundation
import Security

public struct ServerCertificateInfo: Sendable, Equatable, Identifiable {
    public var id: String { address }
    public let address: String
    public let certificateName: String
    public let sha256Fingerprint: String
    public let validFrom: Date?
    public let validUntil: Date?

    public init(address: String, certificateName: String, sha256Fingerprint: String, validFrom: Date?, validUntil: Date?) {
        self.address = address
        self.certificateName = certificateName
        self.sha256Fingerprint = sha256Fingerprint
        self.validFrom = validFrom
        self.validUntil = validUntil
    }
}

public enum ServerCertificateApproval: Sendable, Equatable {
    case firstContact(ServerCertificateInfo)
    case replacement(ServerCertificateInfo, previousFingerprint: String)

    public var certificate: ServerCertificateInfo {
        switch self {
        case .firstContact(let certificate): certificate
        case .replacement(let certificate, _): certificate
        }
    }
}

public struct ServerCertificateChange: Sendable, Equatable, Hashable {
    public let address: String
    public let previousFingerprint: String
    public let currentFingerprint: String

    public init(address: String, previousFingerprint: String, currentFingerprint: String) {
        self.address = address
        self.previousFingerprint = previousFingerprint
        self.currentFingerprint = currentFingerprint
    }
}

public final class ServerTrustPolicy: NSObject, URLSessionDelegate, @unchecked Sendable {
    public typealias ApprovalHandler = @MainActor @Sendable (ServerCertificateApproval) async -> Bool
    public typealias CertificateChangeHandler = @MainActor @Sendable (ServerCertificateChange) -> Void

    public static let shared = ServerTrustPolicy()

    private let lock = NSLock()
    private let defaults: UserDefaults
    private var connectionApprovalDepth: [String: Int] = [:]
    private var storedApprovalHandler: ApprovalHandler?
    private var storedCertificateChangeHandler: CertificateChangeHandler?

    public var approvalHandler: ApprovalHandler? {
        get { lock.withLock { storedApprovalHandler } }
        set { lock.withLock { storedApprovalHandler = newValue } }
    }

    public var certificateChangeHandler: CertificateChangeHandler? {
        get { lock.withLock { storedCertificateChangeHandler } }
        set { lock.withLock { storedCertificateChangeHandler = newValue } }
    }

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func withConnectionApproval<T: Sendable>(to url: URL, operation: @Sendable () async throws -> T) async throws -> T {
        let port = url.port ?? (url.scheme?.lowercased() == "http" ? 80 : 443)
        let address = "\((url.host ?? "").lowercased()):\(port)"
        lock.withLock { connectionApprovalDepth[address, default: 0] += 1 }
        defer {
            lock.withLock {
                let remaining = (connectionApprovalDepth[address] ?? 1) - 1
                connectionApprovalDepth[address] = remaining == 0 ? nil : remaining
            }
        }
        return try await operation()
    }

    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let certificate = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        if SecTrustEvaluateWithError(trust, nil) {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let address = "\(challenge.protectionSpace.host.lowercased()):\(challenge.protectionSpace.port)"
        let fingerprint = SHA256.hash(data: SecCertificateCopyData(certificate) as Data).map { String(format: "%02X", $0) }.joined(separator: ":")
        let key = "server-certificate-fingerprint.\(address)"
        let stored = defaults.string(forKey: key)
        if stored == fingerprint {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        guard reportUntrustedCertificate(address: address, currentFingerprint: fingerprint, previousFingerprint: stored), let approvalHandler else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let validity = Self.validity(of: certificate)
        let info = ServerCertificateInfo(
            address: address,
            certificateName: SecCertificateCopySubjectSummary(certificate) as String? ?? "Unknown",
            sha256Fingerprint: fingerprint,
            validFrom: validity.from,
            validUntil: validity.until
        )
        let approval: ServerCertificateApproval = stored.map { .replacement(info, previousFingerprint: $0) } ?? .firstContact(info)
        Task { @MainActor [defaults] in
            if await approvalHandler(approval) {
                defaults.set(fingerprint, forKey: key)
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }
    }

    @discardableResult
    func reportUntrustedCertificate(address: String, currentFingerprint: String, previousFingerprint: String?) -> Bool {
        if let previousFingerprint {
            let change = ServerCertificateChange(address: address, previousFingerprint: previousFingerprint, currentFingerprint: currentFingerprint)
            let handler = certificateChangeHandler
            Task { @MainActor in handler?(change) }
        }
        return lock.withLock { (connectionApprovalDepth[address] ?? 0) > 0 }
    }

    private struct DERElement {
        let tag: UInt8
        let content: Range<Int>
    }

    private static func validity(of certificate: SecCertificate) -> (from: Date?, until: Date?) {
        let data = SecCertificateCopyData(certificate) as Data
        guard let seq = element(in: data, at: 0), let tbs = children(of: seq, in: data).first else { return (nil, nil) }
        let fields = children(of: tbs, in: data)
        let index = fields.first?.tag == 0xA0 ? 4 : 3
        guard fields.indices.contains(index) else { return (nil, nil) }
        let dates = children(of: fields[index], in: data)
        guard dates.count == 2 else { return (nil, nil) }
        return (date(from: dates[0], in: data), date(from: dates[1], in: data))
    }

    private static func children(of parent: DERElement, in data: Data) -> [DERElement] {
        var offset = parent.content.lowerBound
        var result: [DERElement] = []
        while offset < parent.content.upperBound, let child = element(in: data, at: offset) {
            result.append(child)
            offset = child.content.upperBound
        }
        return result
    }

    private static func element(in data: Data, at offset: Int) -> DERElement? {
        guard offset + 2 <= data.count else { return nil }
        let tag = data[offset]
        let first = Int(data[offset + 1])
        let headerLength: Int
        let contentLength: Int
        if first & 0x80 == 0 {
            headerLength = 2
            contentLength = first
        } else {
            let count = first & 0x7F
            guard count > 0, count <= 4, offset + 2 + count <= data.count else { return nil }
            headerLength = 2 + count
            contentLength = (0..<count).reduce(0) { ($0 << 8) | Int(data[offset + 2 + $1]) }
        }
        let lower = offset + headerLength
        let upper = lower + contentLength
        guard upper <= data.count else { return nil }
        return DERElement(tag: tag, content: lower..<upper)
    }

    private static func date(from element: DERElement, in data: Data) -> Date? {
        guard let value = String(data: data[element.content], encoding: .ascii) else { return nil }
        let normalized: String
        switch element.tag {
        case 0x17:
            guard value.count >= 2, let year = Int(value.prefix(2)) else { return nil }
            normalized = "\(year >= 50 ? "19" : "20")\(value)"
        case 0x18:
            normalized = value
        default:
            return nil
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmmss'Z'"
        return formatter.date(from: normalized)
    }
}

public final class MediaSourceNetwork: @unchecked Sendable {
    public static let shared = MediaSourceNetwork()
    public let session: URLSession

    public init(configuration: URLSessionConfiguration = .default) {
        session = URLSession(configuration: configuration, delegate: ServerTrustPolicy.shared, delegateQueue: nil)
    }

    public func withConnectionApproval<T: Sendable>(to url: URL, operation: @Sendable () async throws -> T) async throws -> T {
        try await ServerTrustPolicy.shared.withConnectionApproval(to: url, operation: operation)
    }
}
