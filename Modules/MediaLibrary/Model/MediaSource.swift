import Foundation
import MediaSource

public nonisolated enum FileBrowsingDomain {}

nonisolated extension FileBrowsingDomain {
    public enum SourceType: String, Sendable, CaseIterable, Codable, Identifiable {
        case local, smb, webDAV

        public enum Presentation: Sendable { case fileImporter, serverConnection }

        public var id: String { rawValue }
        public var presentation: Presentation { self == .local ? .fileImporter : .serverConnection }
        public var title: String {
            switch self {
            case .local: "Local Files"
            case .smb: "SMB"
            case .webDAV: "WebDAV"
            }
        }
        public var sidebarIcon: String {
            switch self {
            case .local: "externaldrive.fill"
            case .smb: "server.rack"
            case .webDAV: "cloud.fill"
            }
        }
        public var connectionIcon: String {
            switch self {
            case .smb: "externaldrive.connected.to.line.below"
            case .webDAV: "network"
            case .local: "folder"
            }
        }
        public var connectionSubtitle: String {
            switch self {
            case .smb: "Local network share · Host name or IP address"
            case .webDAV: "HTTP(S) server · Full server address"
            case .local: ""
            }
        }
        public var addressLabel: String { self == .smb ? "Address" : "Server Address" }
        public var addressPlaceholder: String { self == .smb ? "192.168.1.20" : "https://server.example/dav/" }
        public var allowsGuestAccess: Bool { self == .smb }
        public var alwaysShowsCredentials: Bool { self == .webDAV }
    }

    public struct ConnectionInfo: Sendable, Equatable, Codable {
        public let sourceType: SourceType
        public let address: String?
        public let scheme: String?
        public let host: String?
        public let port: Int?
        public let username: String?
        public let rootPath: String

        public init(
            sourceType: SourceType,
            address: String? = nil,
            scheme: String? = nil,
            host: String? = nil,
            port: Int? = nil,
            username: String? = nil,
            rootPath: String = "/"
        ) {
            self.sourceType = sourceType
            self.address = address?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.scheme = scheme?.lowercased()
            self.host = host
            self.port = port
            self.username = username
            self.rootPath = Self.normalizedPath(rootPath)
        }

        public static func remote(sourceType: SourceType, address: String, username: String? = nil) throws -> ConnectionInfo {
            let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw ConnectionInfoError.emptyAddress }
            let prepared: String
            if trimmed.contains("://") {
                prepared = trimmed
            } else {
                switch sourceType {
                case .smb: prepared = "smb://\(trimmed)"
                case .webDAV: prepared = "http://\(trimmed)"
                case .local: prepared = trimmed
                }
            }
            guard let components = URLComponents(string: prepared), let host = components.host, !host.isEmpty else {
                throw sourceType == .smb ? ConnectionInfoError.invalidSMBAddress : ConnectionInfoError.invalidAddress
            }
            let path = normalizedPath(components.path)
            if sourceType == .smb {
                guard path == "/" else { throw ConnectionInfoError.invalidSMBAddress }
                return ConnectionInfo(sourceType: sourceType, address: trimmed, scheme: "smb", host: host, port: components.port, username: username, rootPath: "/")
            }
            return ConnectionInfo(sourceType: sourceType, address: trimmed, scheme: components.scheme, host: host, port: components.port, username: username, rootPath: path)
        }

        public var credentialSourceID: String { "\(legacyCredentialSourceID):\(accountNamespace)" }

        var legacyCredentialSourceID: String {
            let base = "\(sourceType.rawValue):\(host ?? ""):\(port ?? 0)"
            return sourceType == .smb ? base : "\(base):\(rootPath)"
        }

        public var mediaIdentitySourceKey: String {
            let normalizedScheme = (scheme ?? "").lowercased()
            let defaultPort = switch normalizedScheme {
            case "http": 80
            case "https": 443
            case "smb": 445
            default: 0
            }
            return [sourceType.rawValue, normalizedScheme, (host ?? "").lowercased(), String(port ?? defaultPort), accountNamespace].joined(separator: ":")
        }

        private var accountNamespace: String {
            let value = username?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? "guest" : value
        }

        public var displayAddress: String {
            if let address, !address.isEmpty { return address }
            if sourceType == .local { return rootPath }
            var value = (scheme.flatMap { $0.isEmpty ? nil : "\($0)://" } ?? "") + (host ?? "")
            if let port { value += ":\(port)" }
            if rootPath != "/" { value += rootPath }
            return value
        }

        private static func normalizedPath(_ path: String) -> String {
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return "/" }
            return trimmed.hasPrefix("/") ? trimmed : "/" + trimmed
        }
    }

    public enum ConnectionInfoError: LocalizedError {
        case emptyAddress, invalidAddress, invalidSMBAddress

        public var errorDescription: String? {
            switch self {
            case .emptyAddress: "Server address is required."
            case .invalidAddress: "Invalid server address."
            case .invalidSMBAddress: "SMB address must be an IP address (e.g., 192.168.1.20). Do not include smb://, paths, or share names."
            }
        }
    }

    public enum ConnectionStatus: Sendable {
        case disconnected, connecting, connected
        case failed(RemoteConnectionFailure)
    }

    public struct DataSource: Sendable, Equatable, Identifiable, Codable {
        public let id: UUID
        public let name: String
        public let sourceType: SourceType
        public let connectionInfo: ConnectionInfo

        public init(id: UUID = UUID(), name: String, sourceType: SourceType, connectionInfo: ConnectionInfo) {
            self.id = id
            self.name = name
            self.sourceType = sourceType
            self.connectionInfo = connectionInfo
        }

        public var credentialSourceID: String { connectionInfo.credentialSourceID }
    }
}
