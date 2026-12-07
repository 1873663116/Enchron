import Foundation
import Playback
import Testing
@testable import MediaServer

private func embyCredentialsAreInstalled() -> Bool {
    Bundle.module.url(forResource: "EmbyServerCredentials", withExtension: "local.json") != nil
}

@Suite(.serialized, .enabled(if: embyCredentialsAreInstalled()))
struct EmbyLiveIntegrationTests {
    @Test("a server-resumable item remains visible through the production client",
          .enabled(if: ProcessInfo.processInfo.environment["ENCHRON_EMBY_RESUME_ITEM_ID"] != nil))
    func expectedResumableItemIsVisible() async throws {
        let (client, server) = try await authenticate()
        let expectedID = try #require(ProcessInfo.processInfo.environment["ENCHRON_EMBY_RESUME_ITEM_ID"])
        let item = try #require(try await client.resumeItems(on: server).items.first { $0.metadata.id.rawValue == expectedID })
        #expect((item.metadata.userData?.playbackPositionTicks ?? 0) > 0)
    }

    @Test("production playback reports persist track selections and reopening reads them back",
          .enabled(if: ProcessInfo.processInfo.environment["ENCHRON_EMBY_TRACK_FIXTURE_ID"] != nil))
    func trackSelectionsRoundTripThroughServer() async throws {
        let (client, server) = try await authenticate()
        let fixtureID = try #require(ProcessInfo.processInfo.environment["ENCHRON_EMBY_TRACK_FIXTURE_ID"])
        let item = try await client.item(withID: .init(rawValue: fixtureID), on: server)
        try #require(item.metadata.name == "Enchron Regression Episode")
        let source = try #require(try await client.playbackInfo(for: item, on: server).mediaSources.first)
        let audio = try #require(source.mediaStreams.first { $0.kind == .audio && $0.index != source.defaultStreamIndexes.audio })
        let subtitle = try #require(source.mediaStreams.first { $0.kind == .subtitle && !$0.isExternal })
        var originalRequest = URLRequest(url: server.baseAddress.appending(path: "Users/\(server.userID.rawValue)/Items/\(fixtureID)"))
        originalRequest.setValue(server.accessToken, forHTTPHeaderField: "X-Emby-Token")
        let (originalData, _) = try await URLSession.shared.data(for: originalRequest)
        let originalJSON = try #require(JSONSerialization.jsonObject(with: originalData) as? [String: Any])
        let originalUserData = try #require(originalJSON["UserData"] as? [String: Any])
        let bridge = MediaServerPlaybackBridge(client: client, server: server)
        let selection = MediaServerPlaybackSelection(item: item, mediaSourceID: source.id, startAction: .fromBeginning)

        func select(audioID: Int?, subtitleID: Int?) async throws -> PlaybackLaunchRequest {
            let reporter = try #require(try await bridge.request(for: selection).sessionReporter as? MediaServerPlaybackSessionReporter)
            let report = PlaybackSessionReport(
                positionSeconds: 0, isPaused: true, selectedAudioTrackID: audioID.map(String.init),
                selectedSubtitleTrackID: subtitleID.flatMap { $0 >= 0 ? "ffmpeg.subtitle.\($0)" : nil }
            )
            reporter.playbackStarted(report)
            reporter.playbackProgressed(report, reason: .audioTrackChange)
            reporter.playbackProgressed(report, reason: .subtitleTrackChange)
            reporter.playbackStopped(report)
            await reporter.waitForPendingReports()
            return try await bridge.request(for: selection)
        }

        func restore() async throws {
            _ = try await select(audioID: source.defaultStreamIndexes.audio, subtitleID: source.defaultStreamIndexes.subtitle)
            var request = originalRequest
            request.url = originalRequest.url?.appending(path: "UserData")
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: originalUserData)
            let (_, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 204)
        }

        do {
            let reopened = try await select(audioID: audio.index, subtitleID: subtitle.index)
            #expect(reopened.initialTrackSelection == .init(audioTrackID: String(audio.index), subtitleTrack: .track(id: "ffmpeg.subtitle.\(subtitle.index)")))
            let disabled = try await select(audioID: audio.index, subtitleID: nil)
            #expect(disabled.initialTrackSelection?.audioTrackID == String(audio.index))
            #expect(disabled.initialTrackSelection?.subtitleTrack == .off)
        } catch {
            try await restore()
            throw error
        }
        try await restore()
    }

    @Test("Emby 4.9 public system info is reachable without authentication")
    func publicSystemInfo() async throws {
        let info = try await makeLiveClient().publicSystemInfo(at: try loadCredentials().address)
        #expect(info.version == "4.9.5.0")
        #expect(info.id.rawValue.isEmpty == false)
    }

    @Test("authenticated Emby endpoints and original-byte streaming work")
    func authenticatedEndpoints() async throws {
        let credentials = try loadCredentials()
        guard credentials.password.isEmpty == false else {
            Issue.record("Fill the password in Tests/EmbyPackageTests/Fixtures/EmbyServerCredentials.local.json to run authenticated Emby integration tests.")
            return
        }
        let (client, server) = try await authenticate(credentials: credentials)
        var libraryItems: [MediaServerLibraryItem] = []
        for view in try await client.views(on: server) {
            libraryItems.append(contentsOf: try await client.items(in: view.id, on: server, query: .init(limit: 50)).items)
        }
        _ = try await client.resumeItems(on: server, query: .init(limit: 20))
        _ = try await client.nextUp(on: server, limit: 20)
        if let first = libraryItems.first { _ = try await client.search(first.metadata.name, on: server, query: .init(limit: 20)) }
        var playableSession: MediaServerPlaybackSession?
        for item in libraryItems where item.isPlayable {
            do {
                playableSession = try await client.playbackInfo(for: item, on: server)
                break
            } catch MediaServerError.directPlayUnavailable { continue }
        }
        let playable = try #require(playableSession)
        let source = try #require(playable.mediaSources.first)
        var request = URLRequest(url: source.directPlayURL)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let (data, response) = try await URLSession.shared.data(for: request)
        #expect((try #require(response as? HTTPURLResponse)).statusCode == 206)
        #expect(data.count == 1)
    }

    private func authenticate(credentials: EmbyServerCredentials? = nil) async throws -> (MediaBrowserClient, MediaServerAuthenticatedServer) {
        let creds = try credentials ?? loadCredentials()
        let client = makeLiveClient()
        let server = try await client.authenticate(.password(address: creds.address, username: creds.username, password: creds.password))
        return (client, server)
    }

    private func loadCredentials() throws -> EmbyServerCredentials {
        let url = try #require(Bundle.module.url(forResource: "EmbyServerCredentials", withExtension: "local.json"))
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(EmbyServerCredentials.self, from: data)
    }

    private func makeLiveClient() -> MediaBrowserClient {
        MediaBrowserClient(clientIdentity: .init(name: "Enchron", version: "1", deviceName: "SwiftPM Tests", deviceID: "enchron-swiftpm-tests"))
    }
}

private struct EmbyServerCredentials: Decodable {
    let address: URL
    let username: String
    let password: String
}
