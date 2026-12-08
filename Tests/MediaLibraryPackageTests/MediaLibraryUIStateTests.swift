import Foundation
import Testing
@testable import MediaLibrary

struct MediaLibraryUIStateTests {
    @MainActor
    @Test("view mode and sort criteria persist across reconstruction and default safely on empty or corrupt storage")
    func persistenceAndDefaults() throws {
        let suiteName = "app.enchron.tests.media-library-ui-state.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let empty = MediaLibraryFeature(defaultsSuiteName: suiteName, onPlay: { _ in })
        #expect(empty.uiState.viewMode == .grid && empty.uiState.sortCriteria == .nameAscending)

        empty.uiState.viewMode = .list
        let expected = FileBrowsingDomain.SortCriteria(key: .modifiedDate, order: .descending)
        empty.uiState.sortCriteria = expected
        let reloaded = MediaLibraryFeature(defaultsSuiteName: suiteName, onPlay: { _ in })
        #expect(reloaded.uiState.viewMode == .list && reloaded.uiState.sortCriteria == expected)

        UserDefaultsMediaLibraryPreferencesStore(defaults: defaults).savePreferences(Data("not valid JSON".utf8))
        let corrupted = MediaLibraryFeature(defaultsSuiteName: suiteName, onPlay: { _ in })
        #expect(corrupted.uiState.viewMode == .grid && corrupted.uiState.sortCriteria == .nameAscending)
    }

    @MainActor
    @Test("shared sort state immediately orders files and folders in the browser")
    func sharedSortStateUpdatesBrowser() throws {
        let suiteName = "app.enchron.tests.media-library-ui-state.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let feature = MediaLibraryFeature(defaultsSuiteName: suiteName, onPlay: { _ in })
        feature.browser.files = [
            .init(name: "Small.mkv", sizeInBytes: 10, modifiedAt: .distantPast, fileExtension: "mkv", url: URL(fileURLWithPath: "/Small.mkv")),
            .init(name: "Large.mkv", sizeInBytes: 20, modifiedAt: .distantPast, fileExtension: "mkv", url: URL(fileURLWithPath: "/Large.mkv"))
        ]
        let sourceID = UUID()
        feature.browser.folders = ["Zeta", "alpha", "Mid"].map {
            .init(name: $0, dataSourceID: sourceID, path: "/\($0)", url: URL(fileURLWithPath: "/\($0)"))
        }
        let sizeDesc = FileBrowsingDomain.SortCriteria(key: .size, order: .descending)
        feature.uiState.sortCriteria = sizeDesc
        #expect(feature.browser.sortCriteria == sizeDesc && feature.browser.files.map(\.sizeInBytes) == [20, 10])
        #expect(feature.browser.folders.map(\.name) == ["Zeta", "Mid", "alpha"])

        feature.uiState.sortCriteria = .init(key: .name, order: .descending)
        #expect(feature.browser.folders.map(\.name) == ["Zeta", "Mid", "alpha"])
        feature.uiState.sortCriteria = .init(key: .name, order: .ascending)
        #expect(feature.browser.folders.map(\.name) == ["alpha", "Mid", "Zeta"])
    }
}
