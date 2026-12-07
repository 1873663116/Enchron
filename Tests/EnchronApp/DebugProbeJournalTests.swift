import Foundation
import XCTest
@testable import Enchron
@testable import Playback

#if DEBUG
nonisolated final class DebugProbeJournalTests: XCTestCase {
    @MainActor
    func testWindowSettlementSignatureIgnoresOnlyFastChangingFields() {
        let first = ["settled=false", "rendererStatus=rendering", "synchronizerTime=1.0", "lastVideoPTS=1.0", "acceptedRendererInputCount=10"]
        let later = ["settled=false", "rendererStatus=rendering", "synchronizerTime=2.0", "lastVideoPTS=2.0", "acceptedRendererInputCount=20"]
        let changed = ["settled=true", "rendererStatus=rendering", "synchronizerTime=2.0", "lastVideoPTS=2.0", "acceptedRendererInputCount=20"]
        XCTAssertEqual(PlaybackSettlementProbeSignature.make(fields: first), PlaybackSettlementProbeSignature.make(fields: later))
        XCTAssertNotEqual(PlaybackSettlementProbeSignature.make(fields: first), PlaybackSettlementProbeSignature.make(fields: changed))
    }

    @MainActor
    func testDiagnosticPressureAndCompactionPreserveEvidenceAndBounds() throws {
        let bounded = try ProbeJournalFixture(byteLimit: 4_096, compactionTarget: 2_048)
        defer { bounded.remove() }
        let boundedJournal = DebugProbeJournal(configuration: bounded.configuration)
        boundedJournal.record("reachability evidence session=bounded-session command=first verb=resetState", retention: .evidenceSession("bounded-session"))
        boundedJournal.record("reachability files delivered action=remote.folder", retention: .evidence)
        for index in 0..<10_000 {
            boundedJournal.record("windowSettlement index=\(index),payload=\(String(repeating: "x", count: 384))", retention: .diagnostic)
            XCTAssertLessThanOrEqual(try bounded.fileBytes(), 4_096)
        }
        let status = boundedJournal.status
        XCTAssertLessThanOrEqual(status.fileBytes, 4_096)
        XCTAssertLessThanOrEqual(status.peakFileBytes, 4_096)
        XCTAssertGreaterThan(status.compactionCount, 0)
        XCTAssertFalse(status.evidenceOverflowed)

        let replay = try ProbeJournalFixture(byteLimit: 4_096, compactionTarget: 2_048)
        defer { replay.remove() }
        let firstJournal = DebugProbeJournal(configuration: replay.configuration)
        let facts = [
            "reachability evidence session=replay-session command=1 verb=resetState",
            "navigation tab delivered tab=files",
            "reachability files delivered action=remote.folder",
            "testcmd selectMenuItem ok",
            "setWindowSize observed=1280x720",
            "worldLoad event=completed anchor=EnchronPlaybackSurfaceAnchor"
        ]
        firstJournal.record(facts[0], retention: .evidenceSession("replay-session"))
        for fact in facts.dropFirst().prefix(2) { firstJournal.record(fact, retention: .evidence) }
        for index in 0..<1_000 { firstJournal.record("windowSettlement beforeReload=\(index),payload=\(String(repeating: "y", count: 256))", retention: .diagnostic) }
        let reloaded = DebugProbeJournal(configuration: replay.configuration)
        for fact in facts.dropFirst(3) { reloaded.record(fact, retention: .evidence) }
        for index in 0..<1_000 { reloaded.record("windowSettlement afterReload=\(index),payload=\(String(repeating: "z", count: 256))", retention: .diagnostic) }
        let durable = try replay.lines().filter { $0.contains("probeRetention=evidence") }
        XCTAssertEqual(durable.count, facts.count)
        for (line, fact) in zip(durable, facts) {
            XCTAssertTrue(line.contains(fact), "Missing durable fact: \(fact)")
            XCTAssertNotNil(ISO8601DateFormatter().date(from: String(line.split(separator: " ")[0])))
        }
        let seqs = try durable.map(Self.sequence)
        XCTAssertEqual(seqs, seqs.sorted())
        XCTAssertEqual(Set(seqs).count, seqs.count)
        XCTAssertLessThanOrEqual(try replay.fileBytes(), 4_096)
        XCTAssertFalse(reloaded.status.evidenceOverflowed)
    }

    @MainActor
    func testSessionReplacementManualLaunchDemotionOverflowAndEvidencePressure() throws {
        let replace = try ProbeJournalFixture(byteLimit: 4_096, compactionTarget: 2_048)
        defer { replace.remove() }
        let replaceJournal = DebugProbeJournal(configuration: replace.configuration)
        replaceJournal.record("reachability evidence session=old command=1 verb=resetState", retention: .evidenceSession("old"))
        replaceJournal.record("reachability files delivered action=library.folder", retention: .evidence)
        replaceJournal.record("reachability evidence session=new command=2 verb=resetState", retention: .evidenceSession("new"))
        let replacedText = try replace.text()
        XCTAssertFalse(replacedText.contains("session=old"))
        XCTAssertFalse(replacedText.contains("action=library.folder"))
        XCTAssertTrue(replacedText.contains("session=new"))

        let manual = try ProbeJournalFixture(byteLimit: 4_096, compactionTarget: 2_048)
        defer { manual.remove() }
        let harness = DebugProbeJournal(configuration: manual.configuration)
        harness.record("reachability evidence session=stale command=1 verb=resetState", retention: .evidenceSession("stale"))
        for index in 0..<40 { harness.record("reachability fileScroll index=\(index)" + String(repeating: "s", count: 64), retention: .evidence) }
        XCTAssertGreaterThan(try manual.fileBytes(), 2_048)
        let manualJournal = DebugProbeJournal(configuration: manual.manualLaunchConfiguration)
        manualJournal.record("playbackWindowHandover pushed incoming=playback outgoing=main", retention: .evidence)
        for index in 0..<200 { manualJournal.record("windowSettlement manual=\(index)" + String(repeating: "m", count: 128), retention: .diagnostic) }
        let manualText = try manual.text()
        XCTAssertTrue(manualText.contains("playbackWindowHandover pushed incoming=playback") && manualText.contains("windowSettlement manual=199"))
        XCTAssertFalse(manualText.contains("session=stale"))
        XCTAssertLessThanOrEqual(try manual.fileBytes(), 4_096)
        XCTAssertFalse(manualJournal.status.evidenceOverflowed)
        let manualDurable = try manual.lines().filter { $0.contains("probeRetention=evidence") }
        XCTAssertEqual(manualDurable.count, 1)
        XCTAssertTrue(manualDurable[0].contains("probeSession=none"))

        let overflow = try ProbeJournalFixture(byteLimit: 512, compactionTarget: 256)
        defer { overflow.remove() }
        let overflowJournal = DebugProbeJournal(configuration: overflow.configuration)
        overflowJournal.record("reachability evidence session=overflow command=1 verb=resetState", retention: .evidenceSession("overflow"))
        let huge = String(repeating: "e", count: 2_048)
        overflowJournal.record(huge, retention: .evidence)
        XCTAssertTrue(overflowJournal.status.evidenceOverflowed)
        XCTAssertLessThanOrEqual(try overflow.fileBytes(), 512)
        XCTAssertFalse(try overflow.text().contains(huge))
        XCTAssertTrue(try overflow.text().contains("verb=resetState"))

        let pressure = try ProbeJournalFixture(byteLimit: 8_192, compactionTarget: 4_096)
        defer { pressure.remove() }
        let pressureJournal = DebugProbeJournal(configuration: pressure.configuration)
        for index in 0..<12 { pressureJournal.record("evidence \(index) " + String(repeating: "v", count: 120), retention: .evidence) }
        for index in 0..<40 { pressureJournal.record("diagnostic \(index) " + String(repeating: "d", count: 120), retention: .diagnostic) }
        XCTAssertFalse(pressureJournal.status.evidenceOverflowed)
        XCTAssertGreaterThan(pressureJournal.status.compactionCount, 0)
        XCTAssertLessThanOrEqual(try pressure.fileBytes(), 8_192)
        XCTAssertTrue(try pressure.text().contains("diagnostic 39 ") && pressure.text().contains("evidence 11 "))
    }

    private static func sequence(from line: String) throws -> UInt64 {
        let token = try XCTUnwrap(line.split(separator: " ").first { $0.hasPrefix("probeSequence=") })
        return try XCTUnwrap(UInt64(token.dropFirst("probeSequence=".count)))
    }
}

@MainActor
private final class ProbeJournalFixture {
    let directory: URL
    let file: URL
    let configuration: DebugProbeJournal.Configuration

    init(byteLimit: Int, compactionTarget: Int) throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "DebugProbeJournalTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        file = directory.appending(path: "surface-tap-probe.log")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var tick: TimeInterval = 0
        configuration = DebugProbeJournal.Configuration(
            url: file, byteLimit: byteLimit, compactionTarget: compactionTarget,
            now: { defer { tick += 0.001 }; return Date(timeIntervalSince1970: 1_787_094_000 + tick) }
        )
    }

    var manualLaunchConfiguration: DebugProbeJournal.Configuration {
        .init(url: configuration.url, byteLimit: configuration.byteLimit, compactionTarget: configuration.compactionTarget, now: configuration.now, retainsLoadedEvidence: false)
    }

    func fileBytes() throws -> Int { try Data(contentsOf: file).count }
    func lines() throws -> [String] { try text().split(separator: "\n").map(String.init) }
    func text() throws -> String { try String(contentsOf: file, encoding: .utf8) }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}
#endif
