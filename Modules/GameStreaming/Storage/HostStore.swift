import Foundation

public struct StoredHost: Codable, Equatable {
    public var id: String
    public var name: String
    public var address: HostAddress
    public var serverCert: Data?
    public var preferredAppID: AppID?
    public var hiddenAppIDs: [String]?
    public var hasPairingRecord: Bool
    public var nameIsUserProvided: Bool?
    public var alternateAddresses: [HostAddress]?
    public var localAddress: HostAddress?
    public var externalAddress: HostAddress?
    public var macAddress: String?
    public var lastReachability: HostReachability?
    public var lastRemoteState: String?
    public var lastCurrentGame: String?
    public var lastSeenAt: Date?
    public var serverCodecModeSupport: UInt32?
    public var hasUserProvidedName: Bool { nameIsUserProvided ?? false }
    public var hiddenApps: Set<String> { Set(hiddenAppIDs ?? []) }
}

public final class HostStore: @unchecked Sendable {
    private let fileURL: URL
    private let lock = NSLock()
    private let persistQueue = DispatchQueue(label: "app.enchron.stream-host-store.persist", qos: .utility)
    private var cachedHosts: [StoredHost]?
    private var lastPersistedHosts: [StoredHost]?
    private var pendingPersistHosts: [StoredHost]?
    private var persistScheduled = false
    private var diskWriteCountStorage = 0

    internal var diskWriteCount: Int {
        lock.withLock { diskWriteCountStorage }
    }

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.fileURL = base
                .appendingPathComponent("Enchron", isDirectory: true)
                .appendingPathComponent("streaming-hosts.json")
        }
    }

    private func loadLocked() -> [StoredHost] {
        if let cachedHosts { return cachedHosts }
        let decoded: [StoredHost]
        if let data = try? Data(contentsOf: fileURL),
           let hosts = try? JSONDecoder().decode([StoredHost].self, from: data) {
            decoded = hosts
        } else {
            decoded = []
        }
        cachedHosts = decoded
        lastPersistedHosts = decoded
        return decoded
    }

    private func schedulePersistLocked(_ hosts: [StoredHost]) {
        guard hosts != lastPersistedHosts else { return }
        pendingPersistHosts = hosts
        guard !persistScheduled else { return }
        persistScheduled = true
        persistQueue.async { [self] in
            drainPendingPersist()
        }
    }

    private func drainPendingPersist() {
        while true {
            let snapshot: [StoredHost]? = lock.withLock {
                guard let pending = pendingPersistHosts else {
                    persistScheduled = false
                    return nil
                }
                pendingPersistHosts = nil
                if pending == lastPersistedHosts {
                    persistScheduled = false
                    return nil
                }
                return pending
            }
            guard let snapshot else { return }
            do {
                let directory = fileURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(snapshot)
                try data.write(to: fileURL, options: .atomic)
                lock.withLock {
                    lastPersistedHosts = snapshot
                    diskWriteCountStorage += 1
                }
            } catch {
                NSLog("[Moonlight] host store write failed: %@", String(describing: error))
                lock.withLock {
                    if pendingPersistHosts == nil { persistScheduled = false }
                }
                return
            }
        }
    }

    public func flush() {
        persistQueue.sync {}
    }

    public func load() -> [StoredHost] {
        lock.withLock { loadLocked() }
    }

    public func save(_ hosts: [StoredHost]) {
        lock.withLock {
            _ = loadLocked()
            guard hosts != cachedHosts || hosts != lastPersistedHosts else { return }
            cachedHosts = hosts
            schedulePersistLocked(hosts)
        }
    }

    public func upsert(_ host: StoredHost) -> [StoredHost] {
        lock.withLock {
            var hosts = loadLocked()
            if let index = hosts.firstIndex(where: { $0.id == host.id }) {
                guard hosts[index] != host else { return hosts }
                hosts[index] = host
            } else {
                hosts.append(host)
            }
            cachedHosts = hosts
            schedulePersistLocked(hosts)
            return hosts
        }
    }

    public func remove(id: String) -> [StoredHost] {
        lock.withLock {
            let existing = loadLocked()
            let hosts = existing.filter { $0.id != id }
            guard hosts.count != existing.count else { return existing }
            cachedHosts = hosts
            schedulePersistLocked(hosts)
            return hosts
        }
    }

    public func update(id: String, mutate: (inout StoredHost) -> Void) -> [StoredHost] {
        lock.withLock {
            var hosts = loadLocked()
            guard let index = hosts.firstIndex(where: { $0.id == id }) else { return hosts }
            var updated = hosts[index]
            mutate(&updated)
            guard updated != hosts[index] else { return hosts }
            hosts[index] = updated
            cachedHosts = hosts
            schedulePersistLocked(hosts)
            return hosts
        }
    }
}

extension StoredHost {
    public var hostID: HostID { HostID(rawValue: id) }
    /// Everything worth probing for this host, most local first. A machine that
    /// is reachable on the LAN should not be reached over its WAN address, and
    /// an address discovered later should not displace the one that worked.
    public var candidateAddresses: [HostAddress] { StreamAddressPlan.candidates(primary: address, local: localAddress, alternates: alternateAddresses, external: externalAddress) }
}

/// The order addresses are dialed in, kept separate from the record so it can be
/// checked without building a host.
public enum StreamAddressPlan {
    public static func candidates(primary: HostAddress, local: HostAddress?, alternates: [HostAddress]?, external: HostAddress?) -> [HostAddress] {
        var seen = Set<HostAddress>()
        var ordered: [HostAddress] = []
        let seeds = [local, primary] + (alternates ?? []) + [external]
        for address in seeds.compactMap({ $0 }) where seen.insert(address).inserted { ordered.append(address) }
        return ordered
    }
}
