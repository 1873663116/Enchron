import BluRayDisc
import Foundation
@testable import MediaLibrary
import Testing

struct BluRayDiscContentTests {
    @Test("one authored program becomes one source-named film and verified disc names stay visible")
    func singleFilmAndAuthoredNaming() throws {
        let single = try BluRayDiscContent.project(
            BluRayDiscCatalog(titles: [bluRayTitle(7, seconds: 119.911444, clips: [bluRayClip("00001", seconds: 119.911444)])]),
            sourceName: "FEL_test_for_AVS.iso"
        )
        #expect(single.name == "FEL_test_for_AVS")
        #expect(single.primaryTitles.map(\.playlistID.rawValue) == [7])
        #expect(single.primaryTitles.map(\.displayName) == ["FEL_test_for_AVS"])
        #expect(single.groups.isEmpty)
        guard case .feature = single else {
            Issue.record("A single motion program must be a film")
            return
        }

        let authored = try BluRayDiscContent.project(
            BluRayDiscCatalog(titles: [bluRayTitle(4, seconds: 120, name: "  Opening film  ", clips: [bluRayClip("00004", seconds: 120)])], optionalName: "  Author's disc  "),
            sourceName: "Container.iso"
        )
        #expect(authored.name == "Author's disc")
        #expect(authored.primaryTitles.map(\.displayName) == ["Opening film"])
        #expect(authored.primaryTitles.map(\.playlistID.rawValue) == [4])
    }

    @Test("ordered shared clip intervals, split clips, and 90 kHz atom splits match editions")
    func editionMatching() throws {
        let editions = try BluRayDiscContent.project(BluRayDiscCatalog(titles: [
            bluRayTitle(20, seconds: 110, clips: [bluRayClip("A", seconds: 60), bluRayClip("X", seconds: 10, start: 60), bluRayClip("B", seconds: 40, start: 70)]),
            bluRayTitle(10, seconds: 100, isMain: true, clips: [bluRayClip("A", seconds: 60), bluRayClip("B", seconds: 40, start: 60)])
        ]), sourceName: "Feature.iso")
        #expect(editions.name == "Feature")
        #expect(editions.primaryTitles.map(\.playlistID.rawValue) == [10, 20])
        #expect(editions.primaryTitles.map(\.displayName) == ["1m 40s · Feature", "1m 50s · Feature"])
        #expect(editions.groups.isEmpty)

        let splitClip = try BluRayDiscContent.project(BluRayDiscCatalog(titles: [
            bluRayTitle(4, seconds: 160, clips: [
                bluRayClip("A", seconds: 40), bluRayClip("X", seconds: 10, start: 40),
                bluRayClip("A", seconds: 60, start: 50, inPoint: 40), bluRayClip("B", seconds: 50, start: 110)
            ]),
            bluRayTitle(3, seconds: 150, isMain: true, clips: [bluRayClip("A", seconds: 100), bluRayClip("B", seconds: 50, start: 100)])
        ]), sourceName: "Film")
        #expect(splitClip.primaryTitles.map(\.playlistID.rawValue) == [3, 4])
        #expect(splitClip.primaryTitles.map(\.displayName) == ["2m 30s · Film", "2m 40s · Film"])

        let full = Double(90_090) / 90_000
        let half = Double(45_045) / 90_000
        let tickExact = try BluRayDiscContent.project(BluRayDiscCatalog(titles: [
            bluRayTitle(2, seconds: full, clips: [bluRayClip("A", seconds: half), bluRayClip("A", seconds: half, start: half, inPoint: half)]),
            bluRayTitle(1, seconds: full, clips: [bluRayClip("A", seconds: full)])
        ]), sourceName: "Film")
        #expect(tickExact.primaryTitles.map(\.playlistID.rawValue) == [1, 2])
        #expect(tickExact.groups.isEmpty)
    }

    @Test("repeated partials, independent programs, reordered clips, and still programs become collections")
    func collectionClassification() throws {
        let repeated = try BluRayDiscContent.project(BluRayDiscCatalog(titles: [
            bluRayTitle(1, seconds: 100, clips: [bluRayClip("A", seconds: 100)]),
            bluRayTitle(2, seconds: 100, clips: [bluRayClip("A", seconds: 50), bluRayClip("A", seconds: 50, start: 50)])
        ]), sourceName: "Programs")
        #expect(repeated.primaryTitles.isEmpty && repeated.groups.map(\.kind) == [.videos, .sequences])
        #expect(repeated.groups.flatMap(\.titles).map(\.playlistID.rawValue) == [1, 2])

        let independent = try BluRayDiscContent.project(BluRayDiscCatalog(titles: [
            bluRayTitle(3, seconds: 100, isMain: true, clips: [bluRayClip("B", seconds: 100)]),
            bluRayTitle(9, seconds: 100, clips: [bluRayClip("A", seconds: 100)])
        ]), sourceName: "Programs.iso")
        #expect(independent.name == "Programs" && independent.primaryTitles.isEmpty && independent.groups.map(\.kind) == [.videos])
        #expect(independent.groups[0].titles.map(\.playlistID.rawValue) == [9, 3])
        #expect(independent.groups[0].titles.map(\.isMain) == [false, false])
        #expect(independent.groups[0].titles.map(\.displayName) == ["Item 1 · Videos · 1m 40s · H.264 1080p", "Item 2 · Videos · 1m 40s · H.264 1080p"])
        guard case .collection = independent else {
            Issue.record("Independent programs must not appear as editions")
            return
        }

        let reordered = try BluRayDiscContent.project(BluRayDiscCatalog(titles: [
            bluRayTitle(2, seconds: 100, clips: [bluRayClip("B", seconds: 50), bluRayClip("A", seconds: 50, start: 50)]),
            bluRayTitle(1, seconds: 100, clips: [bluRayClip("A", seconds: 50), bluRayClip("B", seconds: 50, start: 50)])
        ]), sourceName: "Programs")
        #expect(reordered.primaryTitles.isEmpty && reordered.groups.map(\.kind) == [.sequences])
        #expect(reordered.groups.flatMap(\.titles).map(\.playlistID.rawValue) == [1, 2])

        let still = try BluRayDiscContent.project(BluRayDiscCatalog(titles: [bluRayTitle(11, seconds: 15, clips: [bluRayClip("S", seconds: 15, stillMode: 2)])]), sourceName: "Gallery")
        #expect(still.primaryTitles.isEmpty && still.groups.map(\.kind) == [.stillImages])
        #expect(still.groups.flatMap(\.titles).map(\.playlistID.rawValue) == [11])
        #expect(still.groups.flatMap(\.titles).map(\.displayName) == ["Still images · 15s · H.264 1080p"])
    }

    @Test("equal-length reordered edits and alternate audio tracks keep distinct version labels")
    func equalLengthVersions() throws {
        let reordered = try BluRayDiscContent.project(BluRayDiscCatalog(titles: [
            bluRayTitle(2, seconds: 120, clips: [bluRayClip("A", seconds: 40), bluRayClip("C", seconds: 40, start: 40), bluRayClip("B", seconds: 40, start: 80)]),
            bluRayTitle(1, seconds: 120, isMain: true, clips: [bluRayClip("A", seconds: 40), bluRayClip("B", seconds: 40, start: 40), bluRayClip("C", seconds: 40, start: 80)])
        ]), sourceName: "Feature")
        #expect(reordered.primaryTitles.map(\.playlistID.rawValue) == [1, 2])
        #expect(reordered.primaryTitles.map(\.displayName) == ["2m 00s · Version 1 · Feature", "2m 00s · Version 2 · Feature"])

        let audio = try BluRayDiscContent.project(BluRayDiscCatalog(titles: [
            bluRayTitle(2, seconds: 100, clips: [bluRayClip("A", seconds: 100, audioLanguage: "fra")]),
            bluRayTitle(1, seconds: 100, clips: [bluRayClip("A", seconds: 100, audioLanguage: "eng")])
        ]), sourceName: "Film")
        #expect(audio.primaryTitles.map(\.playlistID.rawValue) == [1, 2])
        #expect(audio.primaryTitles.map(\.displayName) == ["1m 40s · Version 1 · Film", "1m 40s · Version 2 · Film"])
        #expect(audio.groups.isEmpty)
    }

    @Test("subsets, duplicates, misleading menus, interactive movies, and bonus routes stay separated")
    func primaryAndAdditionalSeparation() throws {
        let subset = try BluRayDiscContent.project(BluRayDiscCatalog(titles: [
            bluRayTitle(2, seconds: 10, clips: [bluRayClip("A", seconds: 10)]),
            bluRayTitle(1, seconds: 100, clips: [bluRayClip("A", seconds: 60), bluRayClip("B", seconds: 40, start: 60)])
        ]), sourceName: "Film")
        #expect(subset.primaryTitles.map(\.playlistID.rawValue) == [1] && subset.groups.map(\.kind) == [.additional])
        #expect(subset.groups.flatMap(\.titles).map(\.playlistID.rawValue) == [2])
        #expect(subset.groups.flatMap(\.titles).map(\.displayName) == ["Videos · 10s · H.264 1080p"])

        let misleading = try BluRayDiscContent.project(BluRayDiscCatalog(titles: [
            bluRayTitle(4, seconds: 2, isMain: true, clips: [bluRayClip("M", seconds: 2, interactive: true)]),
            bluRayTitle(8, seconds: 100, clips: [bluRayClip("F", seconds: 100)])
        ]), sourceName: "Film.iso")
        #expect(misleading.primaryTitles.map(\.playlistID.rawValue) == [8] && misleading.primaryTitles.map(\.displayName) == ["Film"])
        #expect(misleading.groups.map(\.kind) == [.additional] && misleading.groups.flatMap(\.titles).map(\.playlistID.rawValue) == [4])

        let withBonus = try BluRayDiscContent.project(BluRayDiscCatalog(titles: [
            bluRayTitle(2_001, seconds: 45, name: "Production notes", clips: [bluRayClip("BONUS", seconds: 45)]),
            bluRayTitle(1_900, seconds: 0.458777, clips: [bluRayClip("MENU", seconds: 0.458777, interactive: true)]),
            bluRayTitle(0, seconds: 888, isMain: true, clips: [bluRayClip("MOVIE", seconds: 888)])
        ]), sourceName: "Sintel.iso")
        #expect(withBonus.name == "Sintel" && withBonus.primaryTitles.map(\.playlistID.rawValue) == [0] && withBonus.primaryTitles.map(\.displayName) == ["Sintel"])
        #expect(withBonus.groups.map(\.kind) == [.additional] && withBonus.groups.flatMap(\.titles).map(\.playlistID.rawValue) == [2_001, 1_900])
        #expect(withBonus.groups.flatMap(\.titles).map(\.displayName) == ["Production notes", "Videos · 0.459s · H.264 1080p"])

        let dup = try BluRayDiscContent.project(BluRayDiscCatalog(titles: [
            bluRayTitle(2, seconds: 100, clips: [bluRayClip("A", seconds: 100)]),
            bluRayTitle(1, seconds: 100, clips: [bluRayClip("A", seconds: 100)])
        ]), sourceName: "Film")
        #expect(dup.primaryTitles.map(\.playlistID.rawValue) == [1] && dup.groups.map(\.kind) == [.additional] && dup.groups.flatMap(\.titles).map(\.playlistID.rawValue) == [2])

        let interactive = try BluRayDiscContent.project(BluRayDiscCatalog(titles: [
            bluRayTitle(2, seconds: 0.458777, clips: [bluRayClip("MENU", seconds: 0.458777, interactive: true)]),
            bluRayTitle(1, seconds: 888, isMain: true, clips: [bluRayClip("MOVIE", seconds: 888, interactive: true, audioLanguage: "eng")])
        ]), sourceName: "Film")
        #expect(interactive.primaryTitles.map(\.playlistID.rawValue) == [1] && interactive.primaryTitles.map(\.displayName) == ["Film"])
        #expect(interactive.groups.map(\.kind) == [.additional] && interactive.groups.flatMap(\.titles).map(\.playlistID.rawValue) == [2])
    }

    @Test("source fallbacks, order independence, and empty catalog rejection")
    func fallbacksOrderAndEmpty() throws {
        let catalog = BluRayDiscCatalog(titles: [bluRayTitle(1, seconds: 60, clips: [bluRayClip("A", seconds: 60)])], optionalName: "  ")
        let image = try BluRayDiscContent.project(catalog, sourceName: "  My Film.ISO  ")
        #expect(image == (try BluRayDiscContent.project(catalog, sourceName: "My Film")))
        #expect(image.name == "My Film")
        let unnamed = try BluRayDiscContent.project(catalog, sourceName: "   ")
        #expect(unnamed.name == "Blu-ray disc" && unnamed.primaryTitles.map(\.displayName) == ["Blu-ray disc"])

        let titles = [
            bluRayTitle(12, seconds: 60, clips: [bluRayClip("B", seconds: 60)]),
            bluRayTitle(4, seconds: 60, clips: [bluRayClip("A", seconds: 60)]),
            bluRayTitle(9, seconds: 2, clips: [bluRayClip("C", seconds: 2, stillMode: 1)])
        ]
        let forward = try BluRayDiscContent.project(BluRayDiscCatalog(titles: titles), sourceName: "Programs")
        #expect(forward == (try BluRayDiscContent.project(BluRayDiscCatalog(titles: Array(titles.reversed())), sourceName: "Programs")))
        #expect(forward.primaryTitles.isEmpty && forward.groups.map(\.kind) == [.videos, .stillImages])
        #expect(forward.groups.flatMap(\.titles).map(\.playlistID.rawValue) == [4, 12, 9])

        #expect(throws: BluRayDiscError.self) { try BluRayDiscContent.project(BluRayDiscCatalog(titles: []), sourceName: "Empty") }
    }

    @Test("authored calibration, FEL, Sintel, and controlled edition discs project consistently")
    func authoredCorpusProjections() throws {
        let collection = try BluRayDiscContent.project(try BluRayDisc.catalog(at: bluRaySampleRoot.appending(path: "AVS-HD-709/HDMV-2d.iso")), sourceName: "HDMV-2d.iso")
        let film = try BluRayDiscContent.project(try BluRayDisc.catalog(at: bluRaySampleRoot.appending(path: "DolbyVision-Profile7-FEL/FEL_test_for_AVS.iso")), sourceName: "FEL_test_for_AVS.iso")
        #expect(collection.name == "HDMV-2d" && collection.primaryTitles.isEmpty)
        #expect(collection.groups.map(\.kind) == [.videos, .sequences, .stillImages] && collection.groups.map(\.titles.count) == [97, 2, 11])
        let all = collection.groups.flatMap(\.titles)
        #expect(all.count == 110 && all.map(\.playlistID.rawValue).contains(99) && all.map(\.playlistID.rawValue).contains(109))
        #expect(all.allSatisfy { !$0.displayName.contains("Playlist") })
        #expect(film.name == "FEL_test_for_AVS" && film.primaryTitles.map(\.playlistID.rawValue) == [0] && film.primaryTitles.map(\.displayName) == ["FEL_test_for_AVS"])

        let sintel = try ["Sintel/Sintel-Bluray.iso", "Sintel/Sintel-Bluray"].map {
            try BluRayDiscContent.project(BluRayDisc.catalog(at: bluRaySampleRoot.appending(path: $0)), sourceName: "Sintel-Bluray")
        }
        #expect(sintel[0] == sintel[1] && sintel[0].name == "Sintel-Bluray")
        #expect(sintel[0].primaryTitles.map(\.playlistID.rawValue) == [0] && sintel[0].primaryTitles.map(\.displayName) == ["Sintel-Bluray"])
        #expect(sintel[0].groups.map(\.kind) == [.additional] && sintel[0].groups.flatMap(\.titles).map(\.playlistID.rawValue) == [1_900])

        let editions = try ["Sintel-Editions/Sintel-Editions.iso", "Sintel-Editions/Sintel-Editions"].map {
            try BluRayDiscContent.project(BluRayDisc.catalog(at: bluRaySampleRoot.appending(path: $0)), sourceName: "Sintel-Editions")
        }
        #expect(editions[0] == editions[1] && editions[0].name == "Sintel – Edition tests")
        #expect(editions[0].primaryTitles.map(\.playlistID.rawValue) == [1, 0])
        #expect(editions[0].primaryTitles.map(\.displayName) == ["1m 15s · Sintel – Edition tests", "1m 00s · Sintel – Edition tests"])
        #expect(editions[0].groups.map(\.kind) == [.additional] && editions[0].groups.flatMap(\.titles).map(\.playlistID.rawValue) == [2])
    }
}

var bluRaySampleRoot: URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appending(path: "TestMedia/Samples/DiscImages")
}

func bluRayTitle(_ id: UInt32, seconds: Double, name: String? = nil, isMain: Bool = false, clips: [BluRayClip]) -> BluRayDiscTitle {
    BluRayDiscTitle(playlistID: .init(rawValue: id), ordinal: Int(id), optionalName: name, durationSeconds: seconds, isMain: isMain, clips: clips)
}

func bluRayClip(_ id: String, seconds: Double, start: Double = 0, inPoint: Double = 0, stillMode: UInt8 = 0, interactive: Bool = false, audioLanguage: String? = nil) -> BluRayClip {
    var streams = [BluRayStream(pid: 4_113, codingType: 27, kind: .video, language: nil, format: 6)]
    if let audioLanguage { streams.append(.init(pid: 4_352, codingType: 129, kind: .audio, language: audioLanguage)) }
    return BluRayClip(
        clipID: id, startTimeSeconds: start, inTimeSeconds: inPoint, outTimeSeconds: inPoint + seconds,
        byteStart: 0, byteEnd: 192_000, packetCount: 1_000, streams: streams, stillMode: stillMode, hasInteractiveGraphics: interactive
    )
}
