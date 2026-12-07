import Playback
import Testing

@Test("playback panel expansion switches, toggles, ignores redundant requests, and tracks expanded state")
@MainActor
func playbackPanelExpansionContracts() {
    var e = PlaybackPanelExpansion()
    #expect(!e.isExpanded)
    e.request(.timeline)
    #expect(e.layout == .timeline && e.isShowing(.timeline) && !e.isShowing(.collapsed) && e.isExpanded)
    e.toggle(.timeline)
    #expect(e.layout == .collapsed && !e.isExpanded)
    e.request(.timeline); e.toggle(.mediaInformation)
    #expect(e.isShowing(.mediaInformation) && !e.isShowing(.timeline))
    var s = PlaybackPanelExpansion(.settings); s.request(.settings)
    #expect(s == PlaybackPanelExpansion(.settings))
    #expect(PlaybackPanelExpansion(.timeline).isExpanded && PlaybackPanelExpansion(.settings).isExpanded && PlaybackPanelExpansion(.mediaInformation).isExpanded)
}
