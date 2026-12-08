import CoreFoundation
import Foundation
import Playback

public nonisolated final class UserDefaultsStore: PreferencesStoring, PlaybackPreferencesProviding, @unchecked Sendable {
    private let defaults: UserDefaults
    private static let resumePolicyKey = "enchron.preferences.resumePolicy"
    private static let endBehaviorKey = "enchron.preferences.endBehavior"
    private static let defaultSpeedKey = "enchron.preferences.defaultSpeed"
    private static let surfaceGesturesKey = "enchron.preferences.surfaceGesturesEnabled"
    private static let holdSpeedKey = "enchron.preferences.holdPlaybackSpeed"
    private static let controlsAutoHideKey = "enchron.preferences.controlsAutoHideSeconds"
    private static let developerModeKey = "enchron.preferences.developerMode"
    private static let surroundingsDimmingKey = "enchron.preferences.surroundingsDimming"
    private static let mediaLibraryTabsKey = "enchron.preferences.mediaLibraryTabs"
    private static let moonlightEnabledKey = "enchron.preferences.moonlightEnabled"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func loadPreferences() -> UserPreferences {
        let policy: ResumePolicy = switch defaults.string(forKey: Self.resumePolicyKey) ?? "askEveryTime" {
        case "alwaysResume": .alwaysResume
        case "alwaysStartFromBeginning": .alwaysStartFromBeginning
        default: .askEveryTime
        }
        let endBehavior: PlaybackEndBehavior = defaults.string(forKey: Self.endBehaviorKey) == "playNext" ? .playNext : .repeatOne
#if DEBUG
        let developerModeEnabled = defaults.bool(forKey: Self.developerModeKey)
#else
        let developerModeEnabled = false
#endif
        let storedTabs = defaults.dictionary(forKey: Self.mediaLibraryTabsKey)
        return UserPreferences(
            resumePolicy: policy,
            playbackEndBehavior: endBehavior,
            defaultPlaybackSpeed: defaults.object(forKey: Self.defaultSpeedKey) as? Double ?? 1.0,
            playbackShortcutsEnabled: preferenceIsEnabled(defaults.object(forKey: Self.surfaceGesturesKey)),
            holdPlaybackSpeed: holdPlaybackSpeed(defaults.object(forKey: Self.holdSpeedKey)),
            controlsAutoHideSeconds: defaults.object(forKey: Self.controlsAutoHideKey) as? Int ?? 8,
            developerModeEnabled: developerModeEnabled,
            surroundingsDimmingEnabled: defaults.object(forKey: Self.surroundingsDimmingKey) as? Bool ?? true,
            mediaLibraryTabs: MediaLibraryTabVisibility(
                emby: preferenceIsEnabled(storedTabs?["emby"]),
                plex: preferenceIsEnabled(storedTabs?["plex"]),
                jellyfin: preferenceIsEnabled(storedTabs?["jellyfin"])
            ),
            moonlightEnabled: defaults.bool(forKey: Self.moonlightEnabledKey)
        )
    }

    public func savePreferences(_ preferences: UserPreferences) {
        let policyString = switch preferences.resumePolicy {
        case .askEveryTime: "askEveryTime"
        case .alwaysResume: "alwaysResume"
        case .alwaysStartFromBeginning: "alwaysStartFromBeginning"
        }
        defaults.set(policyString, forKey: Self.resumePolicyKey)
        defaults.set(preferences.playbackEndBehavior == .playNext ? "playNext" : "repeatOne", forKey: Self.endBehaviorKey)
        defaults.set(preferences.defaultPlaybackSpeed, forKey: Self.defaultSpeedKey)
        defaults.set(preferences.playbackShortcutsEnabled, forKey: Self.surfaceGesturesKey)
        defaults.set(holdPlaybackSpeed(preferences.holdPlaybackSpeed), forKey: Self.holdSpeedKey)
        defaults.set(preferences.controlsAutoHideSeconds, forKey: Self.controlsAutoHideKey)
        defaults.set(preferences.developerModeEnabled, forKey: Self.developerModeKey)
#if !DEBUG
        defaults.removeObject(forKey: Self.developerModeKey)
#endif
        defaults.set(preferences.surroundingsDimmingEnabled, forKey: Self.surroundingsDimmingKey)
        defaults.set([
            "emby": preferences.mediaLibraryTabs.emby,
            "plex": preferences.mediaLibraryTabs.plex,
            "jellyfin": preferences.mediaLibraryTabs.jellyfin
        ], forKey: Self.mediaLibraryTabsKey)
        defaults.set(preferences.moonlightEnabled, forKey: Self.moonlightEnabledKey)
    }

    private func preferenceIsEnabled(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return true }
        return number.boolValue
    }

    private func holdPlaybackSpeed(_ value: Any?) -> Double {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite else { return 2.0 }
        return UserPreferences.normalizedHoldPlaybackSpeed(number.doubleValue)
    }

    public func loadPlaybackPreferences() -> PlaybackPreferences {
        let preferences = loadPreferences()
        return PlaybackPreferences(
            resumePolicy: preferences.resumePolicy,
            endBehavior: preferences.playbackEndBehavior,
            defaultSpeed: preferences.defaultPlaybackSpeed
        )
    }
}
