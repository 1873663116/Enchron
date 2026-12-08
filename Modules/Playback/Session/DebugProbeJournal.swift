import Darwin
import Foundation

public enum DebugProbeRetention: Equatable {
    case diagnostic
    case evidence
    case evidenceSession(String)
}

#if DEBUG
private enum DebugProbeRecordRetention: String {
    case diagnostic
    case evidence
}

private struct DebugProbeRecord {
    let sequence: UInt64
    let retention: DebugProbeRecordRetention
    let session: String?
    let line: String

    var byteCount: Int {
        line.utf8.count
    }
}

private struct LoadedDebugProbeState {
    let records: [DebugProbeRecord]
    let currentSession: String?
    let nextSequence: UInt64
    let byteCount: Int
}

@MainActor
public final class DebugProbeJournal {
    public struct Configuration {
        let url: URL
        let byteLimit: Int
        let compactionTarget: Int
        var diagnosticFloor: Int { compactionTarget / 4 }
        let now: () -> Date
        let retainsLoadedEvidence: Bool
        let writesSynchronously: Bool

        public init(
            url: URL,
            byteLimit: Int,
            compactionTarget: Int,
            now: @escaping () -> Date,
            retainsLoadedEvidence: Bool = true,
            writesSynchronously: Bool = true
        ) {
            self.url = url
            self.byteLimit = byteLimit
            self.compactionTarget = compactionTarget
            self.now = now
            self.retainsLoadedEvidence = retainsLoadedEvidence
            self.writesSynchronously = writesSynchronously
        }

        private static var underTestChannel: Bool {
            ProcessInfo.processInfo.environment["ENCHRON_TEST_CHANNEL"] == "1"
        }

        static let product = Configuration(
            url: URL.documentsDirectory.appending(path: "surface-tap-probe.log"),
            byteLimit: underTestChannel ? 4 * 1_024 * 1_024 : 192 * 1_024,
            compactionTarget: underTestChannel ? 3 * 1_024 * 1_024 : 128 * 1_024,
            now: Date.init,
            retainsLoadedEvidence:
                ProcessInfo.processInfo.environment["ENCHRON_TEST_CHANNEL"] == "1",
            writesSynchronously: false
        )
    }

    public struct Status: Equatable {
        public let byteLimit: Int
        public fileprivate(set) var fileBytes: Int
        public fileprivate(set) var peakFileBytes: Int
        public fileprivate(set) var compactionCount: Int
        public fileprivate(set) var evidenceOverflowed: Bool
        public fileprivate(set) var writeFailed: Bool
    }

    private nonisolated final class DiskWriter: @unchecked Sendable {
        private let url: URL
        private var directoryReady = false
        private var handle: FileHandle?

        init(url: URL) {
            self.url = url
        }

        deinit {
            try? handle?.close()
        }

        func append(_ data: Data) throws {
            try ensureDirectory()
            if let handle {
                do {
                    try handle.write(contentsOf: data)
                    return
                } catch {
                    try? handle.close()
                    self.handle = nil
                }
            }
            if FileManager.default.fileExists(atPath: url.path) == false {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            let opened = try FileHandle(forWritingTo: url)
            try opened.seekToEnd()
            try opened.write(contentsOf: data)
            handle = opened
        }

        func rewrite(lines: [String], totalBytes: Int) throws {
            try? handle?.close()
            handle = nil
            try ensureDirectory()
            var data = Data()
            data.reserveCapacity(totalBytes)
            for line in lines {
                data.append(contentsOf: line.utf8)
            }
            try data.write(to: url, options: .atomic)
        }

        private func ensureDirectory() throws {
            guard directoryReady == false else { return }
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            directoryReady = true
        }
    }

    private let configuration: Configuration
    private let writeQueue = DispatchQueue(label: "app.enchron.probe-journal")
    private let diskWriter: DiskWriter
    private var records: [DebugProbeRecord]
    private var currentSession: String?
    private var nextSequence: UInt64
    private(set) public var status: Status

    public init(configuration: Configuration) {
        precondition(configuration.byteLimit > 0)
        precondition(configuration.compactionTarget > 0)
        precondition(configuration.compactionTarget <= configuration.byteLimit)
        self.configuration = configuration
        self.diskWriter = DiskWriter(url: configuration.url)

        let loaded = Self.loadRecords(
            from: configuration.url,
            retainsEvidence: configuration.retainsLoadedEvidence
        )
        records = loaded.records
        currentSession = loaded.currentSession
        nextSequence = loaded.nextSequence
        status = Status(
            byteLimit: configuration.byteLimit,
            fileBytes: loaded.byteCount,
            peakFileBytes: 0,
            compactionCount: 0,
            evidenceOverflowed: false,
            writeFailed: false
        )

        if loaded.byteCount > configuration.byteLimit {
            compactToTarget()
        }
        status.peakFileBytes = status.fileBytes
    }

    public func record(_ fact: String, retention: DebugProbeRetention) {
        let session: String?
        let storedRetention: DebugProbeRecordRetention
        switch retention {
        case .diagnostic:
            session = currentSession
            storedRetention = .diagnostic
        case .evidence:
            session = currentSession
            storedRetention = .evidence
        case .evidenceSession(let sessionID):
            if currentSession != sessionID {
                records.removeAll(keepingCapacity: true)
                currentSession = sessionID
                rewriteFile()
            }
            session = sessionID
            storedRetention = .evidence
        }

        let record = makeRecord(
            fact: fact,
            retention: storedRetention,
            session: session
        )
        let projectedBytes = status.fileBytes + record.byteCount
        if projectedBytes <= configuration.byteLimit {
            records.append(record)
            append(record)
            return
        }

        if storedRetention == .evidence {
            let evidenceBytes = records
                .filter { $0.retention == .evidence }
                .reduce(record.byteCount) { $0 + $1.byteCount }
            guard evidenceBytes <= configuration.byteLimit else {
                status.evidenceOverflowed = true
                return
            }
        }

        records.append(record)
        compactToTarget()
    }

    private func makeRecord(
        fact: String,
        retention: DebugProbeRecordRetention,
        session: String?
    ) -> DebugProbeRecord {
        let sequence = nextSequence
        nextSequence &+= 1
        let singleLineFact = fact
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        let sessionToken = session.map(Self.encodeSession) ?? "none"
        let line = Self.formatISO8601UTC(configuration.now())
            + " probeSequence=\(sequence)"
            + " probeRetention=\(retention.rawValue)"
            + " probeSession=\(sessionToken)"
            + " \(singleLineFact)\n"
        return DebugProbeRecord(
            sequence: sequence,
            retention: retention,
            session: session,
            line: line
        )
    }

    private static func formatISO8601UTC(_ date: Date) -> String {
        var seconds = time_t(floor(date.timeIntervalSince1970))
        var utc = tm()
        gmtime_r(&seconds, &utc)
        var buffer = [CChar](repeating: 0, count: 24)
        let written = strftime(&buffer, buffer.count, "%Y-%m-%dT%H:%M:%SZ", &utc)
        if written > 0,
           let formatted = String(bytes: buffer.prefix(written).map { UInt8(bitPattern: $0) }, encoding: .utf8) {
            return formatted
        }
        return date.ISO8601Format()
    }

    private func append(_ record: DebugProbeRecord) {
        let data = Data(record.line.utf8)
        status.fileBytes += data.count
        status.peakFileBytes = max(status.peakFileBytes, status.fileBytes)
        let writer = diskWriter
        if configuration.writesSynchronously {
            var failed = false
            writeQueue.sync {
                do {
                    try writer.append(data)
                } catch {
                    failed = true
                }
            }
            if failed {
                status.writeFailed = true
            }
            return
        }
        writeQueue.async { [weak self] in
            do {
                try writer.append(data)
            } catch {
                DispatchQueue.main.async { self?.status.writeFailed = true }
            }
        }
    }

    private func compactToTarget() {
        var evidence = records.filter { $0.retention == .evidence }
        var evidenceBytes = evidence.reduce(0) { $0 + $1.byteCount }
        if evidenceBytes > configuration.compactionTarget {
            status.evidenceOverflowed = true
            var kept: [DebugProbeRecord] = []
            var keptBytes = 0
            for record in evidence.reversed() {
                guard keptBytes + record.byteCount <= configuration.compactionTarget else { continue }
                kept.append(record)
                keptBytes += record.byteCount
            }
            evidence = kept.reversed()
            evidenceBytes = keptBytes
        }

        let target = min(
            configuration.byteLimit,
            max(configuration.compactionTarget, evidenceBytes + configuration.diagnosticFloor)
        )
        var selectedSequences = Set(evidence.map(\.sequence))
        var selectedBytes = evidenceBytes
        for record in records.reversed() where record.retention == .diagnostic {
            guard selectedBytes + record.byteCount <= target else { continue }
            selectedSequences.insert(record.sequence)
            selectedBytes += record.byteCount
        }
        records = records.filter { selectedSequences.contains($0.sequence) }
        status.compactionCount += 1
        rewriteFile()
    }

    private func rewriteFile() {
        var totalBytes = 0
        var lines: [String] = []
        lines.reserveCapacity(records.count)
        for record in records {
            totalBytes += record.byteCount
            lines.append(record.line)
        }
        guard totalBytes <= configuration.byteLimit else {
            status.evidenceOverflowed = true
            return
        }
        status.fileBytes = totalBytes
        status.peakFileBytes = max(status.peakFileBytes, totalBytes)
        let writer = diskWriter
        if configuration.writesSynchronously {
            var failed = false
            writeQueue.sync {
                do {
                    try writer.rewrite(lines: lines, totalBytes: totalBytes)
                } catch {
                    failed = true
                }
            }
            if failed {
                status.writeFailed = true
            }
            return
        }
        writeQueue.async { [weak self] in
            do {
                try writer.rewrite(lines: lines, totalBytes: totalBytes)
            } catch {
                DispatchQueue.main.async { self?.status.writeFailed = true }
            }
        }
    }

    private static func loadRecords(
        from url: URL,
        retainsEvidence: Bool
    ) -> LoadedDebugProbeState {
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else {
            return LoadedDebugProbeState(
                records: [],
                currentSession: nil,
                nextSequence: 0,
                byteCount: 0
            )
        }
        var nextLegacySequence: UInt64 = 0
        var parsed: [DebugProbeRecord] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine) + "\n"
            let tokens = rawLine.split(separator: " ")
            let sequence = tokens
                .first { $0.hasPrefix("probeSequence=") }
                .flatMap { UInt64($0.dropFirst("probeSequence=".count)) }
                ?? nextLegacySequence
            nextLegacySequence = max(nextLegacySequence, sequence &+ 1)
            let storedRetention = tokens
                .first { $0.hasPrefix("probeRetention=") }
                .flatMap {
                    DebugProbeRecordRetention(
                        rawValue: String($0.dropFirst("probeRetention=".count))
                    )
                }
                ?? .diagnostic
            let session = tokens
                .first { $0.hasPrefix("probeSession=") }
                .map { String($0.dropFirst("probeSession=".count)) }
                .flatMap(decodeSession)
            if retainsEvidence {
                parsed.append(
                    DebugProbeRecord(
                        sequence: sequence,
                        retention: storedRetention,
                        session: session,
                        line: line
                    )
                )
            } else {
                parsed.append(
                    DebugProbeRecord(
                        sequence: sequence,
                        retention: .diagnostic,
                        session: nil,
                        line: line.replacingOccurrences(
                            of: " probeRetention=evidence ",
                            with: " probeRetention=diagnostic "
                        )
                    )
                )
            }
        }
        return LoadedDebugProbeState(
            records: parsed,
            currentSession: retainsEvidence
                ? parsed.reversed().compactMap(\.session).first
                : nil,
            nextSequence: nextLegacySequence,
            byteCount: data.count
        )
    }

    private static func encodeSession(_ session: String) -> String {
        Data(session.utf8).base64EncodedString()
    }

    private static func decodeSession(_ token: String) -> String? {
        guard token != "none",
              let data = Data(base64Encoded: token) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}
#endif
