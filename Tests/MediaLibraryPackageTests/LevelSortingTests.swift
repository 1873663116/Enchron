import Foundation
@testable import MediaLibrary
import Testing

struct LevelSortingTests {
    @Test("folders order by name or modification time with undated items sinking and ties preserving name order")
    func folderOrdering() {
        let sourceID = UUID()
        func folder(_ name: String, _ modifiedAt: Date?) -> FileBrowsingDomain.MediaFolder {
            .init(name: name, dataSourceID: sourceID, path: "/\(name)", url: URL(fileURLWithPath: "/\(name)"), modifiedAt: modifiedAt)
        }
        let folders = [folder("Zeta", Date(timeIntervalSince1970: 100)), folder("alpha", Date(timeIntervalSince1970: 300)), folder("Mid", nil)]
        #expect(FileBrowsingDomain.SortCriteria(key: .size, order: .ascending).sorted(folders).map(\.name) == ["alpha", "Mid", "Zeta"])
        #expect(FileBrowsingDomain.SortCriteria(key: .size, order: .descending).sorted(folders).map(\.name) == ["Zeta", "Mid", "alpha"])
        #expect(FileBrowsingDomain.SortCriteria(key: .modifiedDate, order: .ascending).sorted(folders).map(\.name) == ["Zeta", "alpha", "Mid"])
        #expect(FileBrowsingDomain.SortCriteria(key: .modifiedDate, order: .descending).sorted(folders).map(\.name) == ["alpha", "Zeta", "Mid"])

        let tied = ["Zeta", "alpha", "Mid"].map { folder($0, Date(timeIntervalSince1970: 100)) }
        #expect(FileBrowsingDomain.SortCriteria(key: .modifiedDate, order: .ascending).sorted(tied).map(\.name) == ["alpha", "Mid", "Zeta"])
        #expect(FileBrowsingDomain.SortCriteria(key: .modifiedDate, order: .descending).sorted(tied).map(\.name) == ["alpha", "Mid", "Zeta"])
    }

    @Test("sort key availability and library folder creation date ordering")
    func availabilityAndLibraryFolders() throws {
        let folderOnly = FileBrowsingDomain.SortKeyAvailability(datedItemCount: 2, sizedItemCount: 0)
        #expect(folderOnly.canOrder(by: .name) && folderOnly.canOrder(by: .modifiedDate) && !folderOnly.canOrder(by: .size))
        let undated = FileBrowsingDomain.SortKeyAvailability(datedItemCount: 0, sizedItemCount: 0)
        #expect(undated.canOrder(by: .name) && !undated.canOrder(by: .modifiedDate) && !undated.canOrder(by: .size))
        let mixed = FileBrowsingDomain.SortKeyAvailability(datedItemCount: 5, sizedItemCount: 3)
        #expect(mixed.canOrder(by: .name) && mixed.canOrder(by: .modifiedDate) && mixed.canOrder(by: .size))

        let decoded = try JSONDecoder().decode(FileBrowsingDomain.LibraryFolder.self, from: Data("{\"id\":\"\(UUID().uuidString)\",\"name\":\"Watch Later\"}".utf8))
        #expect(decoded.createdAt == nil && FileBrowsingDomain.LibraryFolder(name: "New").createdAt != nil)

        let folders = [
            FileBrowsingDomain.LibraryFolder(name: "alpha", createdAt: Date(timeIntervalSince1970: 300)),
            .init(name: "Mid", createdAt: nil),
            .init(name: "Zeta", createdAt: Date(timeIntervalSince1970: 100))
        ].sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        #expect(FileBrowsingDomain.SortCriteria.dated(folders, order: .ascending, by: { $0.createdAt }).map(\.name) == ["Zeta", "alpha", "Mid"])
        #expect(FileBrowsingDomain.SortCriteria.dated(folders, order: .descending, by: { $0.createdAt }).map(\.name) == ["alpha", "Zeta", "Mid"])
    }
}
