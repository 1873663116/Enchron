import Playback
import XCTest
@testable import Enchron

nonisolated final class PreferencesPersistenceTests: XCTestCase {
    private func withIsolatedDefaults(_ body: (UserDefaults, String) throws -> Void) throws {
        let suite = "enchron.tests.preferences.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults, suite)
    }

    func testRoundTripDefaultsAndMigration() throws {
        try withIsolatedDefaults { defaults, _ in
            let store = UserDefaultsStore(defaults: defaults)
            let empty = store.loadPreferences()
            XCTAssertEqual(empty.controlsAutoHideSeconds, 8)
            XCTAssertTrue(empty.playbackShortcutsEnabled)
            XCTAssertEqual(empty.holdPlaybackSpeed, 2.0)

            var prefs = UserPreferences()
            prefs.resumePolicy = .alwaysResume
            prefs.playbackEndBehavior = .playNext
            prefs.defaultPlaybackSpeed = 1.5
            prefs.playbackShortcutsEnabled = false
            prefs.holdPlaybackSpeed = 3.0
            prefs.controlsAutoHideSeconds = 15
            store.savePreferences(prefs)
            XCTAssertEqual(UserDefaultsStore(defaults: defaults).loadPreferences(), prefs)
        }

        try withIsolatedDefaults { defaults, _ in
            defaults.set("alwaysResume", forKey: "enchron.preferences.resumePolicy")
            defaults.set(1.5, forKey: "enchron.preferences.defaultSpeed")
            defaults.set(15, forKey: "enchron.preferences.controlsAutoHideSeconds")
            let loaded = UserDefaultsStore(defaults: defaults).loadPreferences()
            XCTAssertTrue(loaded.playbackShortcutsEnabled)
            XCTAssertEqual(loaded.holdPlaybackSpeed, 2.0)
            XCTAssertEqual(loaded.resumePolicy, .alwaysResume)
            XCTAssertEqual(loaded.defaultPlaybackSpeed, 1.5)
            XCTAssertEqual(loaded.controlsAutoHideSeconds, 15)
        }
    }

    func testBoundaryValuesForShortcutsHoldSpeedAndMediaLibraryTabs() throws {
        try withIsolatedDefaults { defaults, suite in
            let store = UserDefaultsStore(defaults: defaults)
            let shortcutCases: [(Any?, Bool)] = [(nil, true), (false, false), (true, true), ("false", true), (0, true), (1, true), (["enabled": false], true)]
            for (stored, expected) in shortcutCases {
                defaults.set(stored, forKey: "enchron.preferences.surfaceGesturesEnabled")
                XCTAssertEqual(store.loadPreferences().playbackShortcutsEnabled, expected)
            }

            let loadSpeedCases: [(Any?, Double)] = [
                (nil, 2.0), ("3", 2.0), (false, 2.0), (true, 2.0), (Double.nan, 2.0), (Double.infinity, 2.0), (-Double.infinity, 2.0),
                (-1.0, 0.25), (0.0, 0.25), (0.25, 0.25), (1.0, 2.0), (2.37, 2.37), (1.5, 1.5), (2, 2.0), (3.0, 3.0), (5.0, 5.0), (100.0, 5.0)
            ]
            for (stored, expected) in loadSpeedCases {
                defaults.set(stored, forKey: "enchron.preferences.holdPlaybackSpeed")
                XCTAssertEqual(store.loadPreferences().holdPlaybackSpeed, expected)
            }

            let saveSpeedCases: [(Double, Double)] = [
                (-1, 0.25), (0.25, 0.25), (0.5, 0.5), (0.75, 0.75), (1, 2), (1.01, 1.01), (0.99, 0.99), (2.37, 2.37),
                (1.25, 1.25), (1.5, 1.5), (1.75, 1.75), (2, 2), (3, 3), (5, 5), (100, 5), (.nan, 2), (.infinity, 2), (-.infinity, 2)
            ]
            for (speed, expected) in saveSpeedCases {
                store.savePreferences(UserPreferences(playbackShortcutsEnabled: false, holdPlaybackSpeed: speed))
                let restored = UserDefaultsStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite))).loadPreferences()
                XCTAssertFalse(restored.playbackShortcutsEnabled)
                XCTAssertEqual(restored.holdPlaybackSpeed, expected)
                XCTAssertEqual(restored.defaultPlaybackSpeed, 1.0)
            }

            let tabCases: [(Any?, Bool, Bool, Bool)] = [
                (nil, true, true, true), ("invalid", true, true, true), (["emby": false], false, true, true),
                (["emby": "false", "plex": false, "jellyfin": 0] as [String: Any], true, false, true),
                (["emby": 1, "plex": "true", "jellyfin": false] as [String: Any], true, true, false),
                (["emby": false, "plex": false, "jellyfin": false, "future": true], false, false, false)
            ]
            for (stored, emby, plex, jellyfin) in tabCases {
                defaults.set(stored, forKey: "enchron.preferences.mediaLibraryTabs")
                let tabs = store.loadPreferences().mediaLibraryTabs
                XCTAssertEqual([tabs.emby, tabs.plex, tabs.jellyfin], [emby, plex, jellyfin])
            }
        }
    }

    @MainActor
    func testSettingsSyncTabSubsetsAndWindowVisibility() throws {
        try withIsolatedDefaults { defaults, _ in
            let store = UserDefaultsStore(defaults: defaults)
            store.savePreferences(UserPreferences(defaultPlaybackSpeed: 1.5, playbackShortcutsEnabled: false, holdPlaybackSpeed: 3.0))
            let session = PlaybackSessionModel()
            let settings = SettingsViewModel(store: store) {
                session.playbackShortcutsEnabled = $0.playbackShortcutsEnabled
                session.holdPlaybackSpeed = $0.holdPlaybackSpeed
            }
            XCTAssertFalse(session.playbackShortcutsEnabled)
            XCTAssertEqual(session.holdPlaybackSpeed, 3.0)
            settings.update { $0.playbackShortcutsEnabled = true }
            XCTAssertTrue(session.playbackShortcutsEnabled)
            settings.update { $0.holdPlaybackSpeed = 1 }
            XCTAssertEqual(session.holdPlaybackSpeed, 2)
            XCTAssertEqual(settings.preferences.holdPlaybackSpeed, 2)
            settings.update { $0.holdPlaybackSpeed = 0.5 }
            XCTAssertEqual(session.holdPlaybackSpeed, 0.5)
            let restored = store.loadPreferences()
            XCTAssertTrue(restored.playbackShortcutsEnabled)
            XCTAssertEqual(restored.holdPlaybackSpeed, 0.5)
            XCTAssertEqual(restored.defaultPlaybackSpeed, 1.5)
        }

        for mask in 0..<8 {
            let (emby, plex, jellyfin) = ((mask & 4) != 0, (mask & 2) != 0, (mask & 1) != 0)
            try withIsolatedDefaults { defaults, _ in
                let model = SettingsViewModel(store: UserDefaultsStore(defaults: defaults))
                model.update { $0.mediaLibraryTabs = MediaLibraryTabVisibility(emby: emby, plex: plex, jellyfin: jellyfin) }
                let reloaded = SettingsViewModel(store: UserDefaultsStore(defaults: defaults)).preferences.mediaLibraryTabs
                XCTAssertEqual([reloaded.emby, reloaded.plex, reloaded.jellyfin], [emby, plex, jellyfin])
            }
            let visibility = MediaLibraryTabVisibility(emby: emby, plex: plex, jellyfin: jellyfin)
            let tabs: [AppModel.NavigationTab] = [.files, .emby, .plex, .jellyfin, .settings, .environment]
            let expected: [AppModel.NavigationTab] = [.files, emby ? .emby : .files, plex ? .plex : .files, jellyfin ? .jellyfin : .files, .settings, .environment]
            XCTAssertEqual(tabs.map { $0.contentDestination(in: visibility) }, expected)
            XCTAssertEqual(tabs.map { $0.contentDestination(in: visibility).contentDestination(in: visibility) }, expected)
        }

        try withIsolatedDefaults { defaults, _ in
            let store = UserDefaultsStore(defaults: defaults)
            let model = SettingsViewModel(store: store)
            model.update {
                $0.mediaLibraryTabs.plex = false
                $0.defaultPlaybackSpeed = 1.5
                $0.playbackEndBehavior = .playNext
                $0.surroundingsDimmingEnabled = false
            }
            model.update { $0.mediaLibraryTabs.emby = false }
            let first = store.loadPreferences()
            XCTAssertEqual([first.mediaLibraryTabs.emby, first.mediaLibraryTabs.plex, first.mediaLibraryTabs.jellyfin], [false, false, true])
            XCTAssertEqual(first.defaultPlaybackSpeed, 1.5)
            model.update { $0.mediaLibraryTabs.jellyfin = false }
            let reloaded = store.loadPreferences()
            XCTAssertEqual([reloaded.mediaLibraryTabs.emby, reloaded.mediaLibraryTabs.plex, reloaded.mediaLibraryTabs.jellyfin], [false, false, false])
            XCTAssertEqual(reloaded.defaultPlaybackSpeed, 1.5)
            XCTAssertEqual(reloaded.playbackEndBehavior, .playNext)
            XCTAssertFalse(reloaded.surroundingsDimmingEnabled)
        }

        let compact = BrowserWindowVisibility(window: .main, playbackResidency: .browsing, isCompact: true)
        XCTAssertEqual(compact.tabBarVisibility, .hidden)
        XCTAssertEqual(compact.systemOverlays, .automatic)
        XCTAssertEqual(BrowserWindowVisibility(window: .main, playbackResidency: .browsing).tabBarVisibility, .automatic)
    }
}
