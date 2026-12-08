import Foundation
@testable import MediaLibrary
import Testing

struct FakeFileDataSourceTests {
    @Test("default demo catalog lists films, folders, empty folders, normalized roots, and playable URLs")
    func defaultCatalogBehavior() async throws {
        let source = FakeFileDataSource()
        let files = try await source.listContents(at: "/")
        #expect(files.count == 9 && files.contains { $0.name == "Interstellar.mkv" } && files.contains { $0.name == "Dune Part Two.mkv" })
        #expect(try await source.listFolders(at: "/").map(\.name).sorted() == ["Documentaries", "Empty"])
        #expect(try await source.listContents(at: "/Documentaries").map(\.name).sorted() == ["Cosmos.mkv", "Planet Earth.mkv"])
        #expect(try await source.listContents(at: "/Empty").isEmpty)
        #expect(try await source.listFolders(at: "/Empty").isEmpty)
        #expect(try await source.listContents(at: ".").count == 9)
        #expect(try await source.listContents(at: "").count == 9)

        let arrival = try #require(files.first { $0.name == "Arrival.mkv" })
        let resolved = try await source.resolvePlayableSource(for: arrival)
        #expect(resolved.url == arrival.url && resolved.url.scheme == "fake" && resolved.accessLease == nil)

        let failing = FakeFileDataSource(failureMode: .listingFails(message: "connection dropped"))
        await #expect(throws: (any Error).self) { _ = try await failing.listContents(at: "/") }
        guard case .failed(let failure) = failing.connectionStatus else {
            Issue.record("The armed failure must leave a typed failed status")
            return
        }
        #expect(failure == .serverUnreachable)
    }

    @Test("demoDeep catalog nests four levels, exposes empty folders, and normalizes root keys")
    func demoDeepCatalogBehavior() async throws {
        let source = FakeFileDataSource(catalog: .demoDeep)
        let rootFolders = try await source.listFolders(at: "/").map(\.name)
        #expect(rootFolders == ["Movies", "Documentaries", "Concerts", "Empty"])
        #expect(try await source.listFolders(at: ".").map(\.name) == rootFolders)
        #expect(try await source.listFolders(at: "/Movies").map(\.name) == ["Sci-Fi", "Drama", "Animation"])
        #expect(try await source.listFolders(at: "/Movies/Sci-Fi").map(\.name) == ["Series"])
        let episodes = try await source.listContents(at: "/Movies/Sci-Fi/Series")
        #expect(episodes.count == 3 && episodes.allSatisfy { $0.name.hasPrefix("Foundation") })
        #expect(try await source.listContents(at: "/Empty").isEmpty)
        #expect(try await source.listFolders(at: "/Empty").isEmpty)
        #expect(try await source.listFolders(at: "/Concerts").map(\.name) == ["Empty Nested"])
        #expect(try await source.listContents(at: "/Concerts/Empty Nested").isEmpty)
        #expect(try await source.listFolders(at: "/Concerts/Empty Nested").isEmpty)
    }
}
