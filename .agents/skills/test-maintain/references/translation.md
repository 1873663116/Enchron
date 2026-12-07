# Generated catalog units

A generated catalog unit can pass alone and fail inside the catalog block: the block is sequence sensitive, so a green single run does not prove the tier is green.

Scenario units live under `Config/console/units/` and are declared in `Config/console/features/`. Scenarios that no XCUITest lane can deliver stay listed in `Config/console/skipped-scenarios.json`.

A generated unit may carry `cases`: ordered `{key, start}` entries whose `start` is an action index. `console run UNIT --case KEY` keeps the steps before the first case and the selected case, gives the run its own digest and evidence name, and is the way to reproduce one catalog case in 10–30 seconds.

The e2e tier clears playback, immersive space and media navigation state before every unit, and restarts the UI session after a failed unit so the next unit starts from a fresh app. After an `app.relaunch` action the engine waits until the app publishes a hierarchy again before it runs the next step, so a relaunch cannot race the following command. Emby lifecycle units run last because their server session does not tolerate another lane taking it. A failure costs a sixteen-second session restart plus the recovery commands; a clean unit pays only the state-clear round trip.

The device-state and fixture constraints the generated units depend on — certificate trust injected by `trustCertificate`, host frame capture, wildcard WebDAV bind, the Files-root return after connect, receipt restore, the 180 s receipt cache, structural prefetch and settings `selectMenuItem` — are in docs/UI_TEST_HARNESS_CONSTRAINTS.md, section 端到端档的设备状态与夹具约束.

`Config/console/cold-start-cases.json` records which scenarios require a cold start rather than `leavePlayback`, `resetState`, re-import, and `playMedia`.

Form scenarios fill the product's source connection sheet from `device.source-facts` runtime facts and then tap Connect followed by whichever trust or save-password control appears; the unit never pre-writes the certificate fingerprint, because the point is the product's own connection path. A scenario whose evidence needs the certificate trust prompt does not run on the simulator lane: the simulator trusts the fixture certificate, so the product accepts the first connection silently.

Track rows in the playback menus are not addressable through the XCUITest tree on the simulator, so the translator selects them with the debug app command `selectMenuItem` (`host=playerUI` or `host=playerPanel`, `family=audio|subtitles|speed|episodes`, `target=item id`); confirm through the control plane fields `audioTrack`, `subtitleTrack` and `subtitleCues`. Reopening remote media after a relaunch goes back to the source sidebar before the grid, never through a local library identifier. Two adjacent format applications need the `portal` presentation to land between them, otherwise the second rebuild fails with `rendererTransferPending`.

Typed playback issues come from real server faults, never from a debug switch: activate a WebDAV recipe, force a read by seeking to 92 percent, then wait for the issue title and slot actions. The generic playback failure reports `error=playbackFailed` while its title is `Playback Error`, so units discriminate the typed slot by title plus the presence or absence of primary, secondary and confirm actions; a rotated certificate produces the `Server Certificate Changed` alert whose only action is the secondary `Close`.

Playback menu items render without accessibility identifiers on the simulator while the menu is open, so subtitle rows are selected with `selectMenuItem`; the third-party sidecar labels are the staged file names and the Emby external stream label is `English (SRT)`. Remote sidecar discovery only sees files when the directory PROPFIND URL keeps its collection trailing slash, so the WebDAV adapter appends the slash for listing requests and any reappearing 404 on a directory request means that invariant broke.

Translation keeps three ownership facts that cost runs to rediscover: a remote source is selected by the sidebar row's identifier prefix (`FileBrowsing-SourcesSidebar-source-`, index 1 for the single data source after Local Files) because its label also names the breadcrumb; the settings screen is left through the Files tab, which restores the browsing state where `device.home` would reset it to the library root; and staged fixtures are staged as a folder for folder navigation flows and as files at the library root otherwise, while remote-source media is never staged locally.

The appearance transition in a scene is driven by `EnvironmentScene.advance`; the Tidal scene forwards it to its runtime, and an offscreen renderer calls it directly because it has no frame loop.
