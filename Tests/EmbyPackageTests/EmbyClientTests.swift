import Foundation
import MediaSource
import Synchronization
import Testing
@testable import MediaServer

@Suite(.serialized)
struct EmbyClientTests {
    @Test("continue watching includes resumable specials without an episode number")
    func resumableSpecialsRemainVisible() async throws {
        EmbyClientStubProtocol.setHandler { request in
            let url = try #require(request.url)
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let resumable = url.path == "/emby/Users/user-1/Items" && query.contains { $0.name == "Filters" && $0.value == "IsResumable" }
            let body = resumable
                ? """
                {"Items":[{"Id":"special","Name":"Special","Type":"Episode","SeriesId":"series","SeasonId":"specials",
                "ParentIndexNumber":0,"UserData":{"PlaybackPositionTicks":12685000725,"Played":false}}],"TotalRecordCount":1}
                """
                : "{\"Items\":[],\"TotalRecordCount\":0}"
            return try domainJSONResponse(request, json: body)
        }
        defer { EmbyClientStubProtocol.setHandler(nil) }
        let page = try await makeClient().resumeItems(on: server)
        #expect(page.items.map(\.metadata.id.rawValue) == ["special"])
        #expect(page.items.first?.metadata.userData?.playbackPositionTicks == 12_685_000_725)
    }

    @Test("zero byte counts remain unknown until the byte source reports its length")
    func zeroByteCountsAreUnknown() async throws {
        EmbyClientStubProtocol.setHandler { request in
            switch request.url?.path {
            case "/emby/Users/user-1/Items/movie-1":
                return try domainJSONResponse(request, json: "{\"Id\":\"movie-1\",\"Name\":\"Feature\",\"Type\":\"Movie\",\"Size\":0}")
            case "/emby/Items/movie-1/PlaybackInfo":
                return try domainJSONResponse(request, json: """
                {"PlaySessionId":"session","MediaSources":[{"Id":"source","Container":"mkv","Size":0,
                "SupportsDirectPlay":true,"MediaStreams":[]}]}
                """)
            default:
                return try domainJSONResponse(request, status: 404, json: "missing")
            }
        }
        defer { EmbyClientStubProtocol.setHandler(nil) }
        let client = makeClient()
        let item = try await client.item(withID: .init(rawValue: "movie-1"), on: server)
        let playback = try await client.playbackInfo(for: item, on: server)
        #expect(item.metadata.sizeInBytes == nil)
        #expect(playback.mediaSources.first?.sizeInBytes == nil)
    }

    @Test("authentication uses the name endpoint and returns a complete server identity")
    func authentication() async throws {
        let recorder = DomainRequestRecorder()
        EmbyClientStubProtocol.setHandler { request in
            recorder.record(request)
            switch request.url?.path {
            case "/emby/System/Info/Public":
                return try domainJSONResponse(request, json: "{\"Id\":\"server-live\",\"ServerName\":\"Live\",\"Version\":\"4.9.5.0\",\"LocalAddresses\":[],\"RemoteAddresses\":[]}")
            case "/emby/Users/AuthenticateByName":
                return try domainJSONResponse(request, json: "{\"User\":{\"Id\":\"user-live\"},\"AccessToken\":\"access-token\",\"ServerId\":\"server-live\"}")
            default:
                return try domainJSONResponse(request, status: 404, json: "missing")
            }
        }
        defer { EmbyClientStubProtocol.setHandler(nil) }
        let authenticated = try await makeClient().authenticate(.password(address: try #require(URL(string: "http://example.test")), username: "TestUser", password: "secret"))
        #expect(authenticated.id.rawValue == "server-live")
        #expect(authenticated.name == "Live")
        #expect(authenticated.accessToken == "access-token")
        #expect(authenticated.userID.rawValue == "user-live")
        let request = try #require(recorder.requests.last)
        #expect(request.httpMethod == "POST")
        let body = try #require(request.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: String])
        #expect(json == ["Username": "TestUser", "Pw": "secret"])
    }

    @Test("authentication reports when an HTTP endpoint accepts TLS")
    func authenticationServerRequiringHTTPS() async throws {
        EmbyClientStubProtocol.setHandler { _ in throw URLError(.cannotConnectToHost) }
        defer { EmbyClientStubProtocol.setHandler(nil) }
        let client = makeClient(failureDiagnoser: RemoteConnectionFailureDiagnoser { _ in true })
        let address = try #require(URL(string: "http://media.local:8096"))
        await #expect(throws: RemoteConnectionFailure.requiresHTTPS) {
            try await client.authenticate(.password(address: address, username: "TestUser", password: "secret"))
        }
    }

    @Test("item queries send typed sorting and parse supported item variants")
    func itemQuery() async throws {
        let recorder = DomainRequestRecorder()
        EmbyClientStubProtocol.setHandler { request in
            recorder.record(request)
            return try domainJSONResponse(request, json: """
            {"Items":[
              {"Id":"movie-1","Name":"Feature","Type":"Movie","Overview":"Overview","RunTimeTicks":10000000,"Etag":"item-etag","Size":123,
               "ImageTags":{"Primary":"primary-tag"},"BackdropImageTags":["backdrop-tag"],
               "UserData":{"PlaybackPositionTicks":5000000,"Played":false,"UnplayedItemCount":2}},
              {"Id":"series-1","Name":"Series","Type":"Series"},
              {"Id":"season-1","Name":"Season 1","Type":"Season","SeriesId":"series-1","IndexNumber":1},
              {"Id":"episode-1","Name":"Episode 1","Type":"Episode","SeriesId":"series-1","SeasonId":"season-1","ParentIndexNumber":1,"IndexNumber":1},
              {"Id":"boxset-1","Name":"Collection","Type":"BoxSet"},
              {"Id":"folder-1","Name":"Folder","Type":"Folder"}
            ],"TotalRecordCount":6}
            """)
        }
        defer { EmbyClientStubProtocol.setHandler(nil) }
        let page = try await makeClient().items(
            in: .init(rawValue: "view-1"), on: server,
            query: .init(sortBy: [.premiereDate, .sortName], sortOrder: .descending, startIndex: 10, limit: 20, includeItemTypes: [.movie, .boxSet], recursive: false)
        )
        #expect(page.items.count == 5)
        #expect(page.totalRecordCount == 6)
        #expect(page.items.first?.metadata.userData?.playbackPositionTicks == 5_000_000)
        #expect(page.items.first?.metadata.imageTags.primary?.rawValue == "primary-tag")
        let (path, query) = try pathAndQuery(recorder.requests.first)
        #expect(path == "/emby/Users/user-1/Items")
        #expect(query["ParentId"] == "view-1")
        #expect(query["SortBy"] == "PremiereDate,SortName")
        #expect(query["SortOrder"] == "Descending")
        #expect(query["StartIndex"] == "10")
        #expect(query["Limit"] == "20")
        #expect(query["IncludeItemTypes"] == "Movie,Video,BoxSet")
        #expect(query["Recursive"] == "false")
    }

    @Test("a single item refresh uses the authenticated user item route")
    func singleItem() async throws {
        let recorder = DomainRequestRecorder()
        EmbyClientStubProtocol.setHandler { request in
            recorder.record(request)
            return try domainJSONResponse(request, json: "{\"Id\":\"movie-1\",\"Name\":\"Fresh\",\"Type\":\"Movie\",\"UserData\":{\"PlaybackPositionTicks\":90000000}}")
        }
        defer { EmbyClientStubProtocol.setHandler(nil) }
        let item = try await makeClient().item(withID: .init(rawValue: "movie-1"), on: server)
        #expect(item.metadata.name == "Fresh")
        #expect(item.metadata.userData?.playbackPositionTicks == 90_000_000)
        #expect(recorder.requests.first?.url?.path == "/emby/Users/user-1/Items/movie-1")
    }

    @Test("detail fields map into domain metadata without exposing response DTOs")
    func detailFields() async throws {
        EmbyClientStubProtocol.setHandler { request in
            try domainJSONResponse(request, json: """
            {"Id":"movie-1","Name":"Feature","Type":"Movie","ProductionYear":2026,"OfficialRating":"PG-13","CommunityRating":8.4,
             "Genres":["Drama","Science Fiction"],"Studios":[{"Name":"Studio One"}],
             "People":[{"Id":"person-1","Name":"Actor One","Role":"Lead","Type":"Actor","PrimaryImageTag":"person-tag"}],
             "ProductionLocations":["Japan"],
             "MediaSources":[{"Id":"source-1","Name":"Director's Cut","Container":"mkv",
               "MediaStreams":[{"Index":1,"Type":"Audio","Language":"eng"},{"Index":2,"Type":"Subtitle","Language":"jpn"}]}]}
            """)
        }
        defer { EmbyClientStubProtocol.setHandler(nil) }
        let metadata = try await makeClient().item(withID: .init(rawValue: "movie-1"), on: server).metadata
        #expect(metadata.productionYear == 2026)
        #expect(metadata.officialRating == "PG-13")
        #expect(metadata.communityRating == 8.4)
        #expect(metadata.genres == ["Drama", "Science Fiction"])
        #expect(metadata.studios.map(\.name) == ["Studio One"])
        #expect(metadata.people.first?.role == "Lead")
        #expect(metadata.productionLocations == ["Japan"])
        #expect(metadata.mediaSources.first?.displayName == "Director's Cut")
        #expect(metadata.mediaSources.first?.mediaStreams.map(\.language) == ["eng", "jpn"])
    }

    @Test("children select the server entity type implied by the parent")
    func typedChildren() async throws {
        let recorder = DomainRequestRecorder()
        EmbyClientStubProtocol.setHandler { request in
            recorder.record(request)
            return try domainJSONResponse(request, json: "{\"Items\":[],\"TotalRecordCount\":0}")
        }
        defer { EmbyClientStubProtocol.setHandler(nil) }
        _ = try await makeClient().children(of: EmbyFixture.series(id: "series-1"), on: server)
        let (path, query) = try pathAndQuery(recorder.requests.first)
        #expect(path == "/emby/Shows/series-1/Seasons")
        #expect(query["UserId"] == "user-1")
        #expect(query["SortBy"] == nil)
        #expect(query["IncludeItemTypes"] == "Season")
    }

    @Test("episodes without index metadata retain the show's server order")
    func episodeServerOrder() async throws {
        let recorder = DomainRequestRecorder()
        EmbyClientStubProtocol.setHandler { request in
            recorder.record(request)
            guard request.url?.path == "/emby/Shows/series-1/Episodes" else { return try domainJSONResponse(request, status: 404, json: "{}") }
            return try domainJSONResponse(request, json: """
            {"Items":[{"Id":"ep-2","Name":"第2话","Type":"Episode","SeriesId":"series-1","SeasonId":"season-1"},
                      {"Id":"ep-10","Name":"第10话","Type":"Episode","SeriesId":"series-1","SeasonId":"season-1"}],"TotalRecordCount":2}
            """)
        }
        defer { EmbyClientStubProtocol.setHandler(nil) }
        let season = MediaServerLibraryItem.season(EmbyFixture.season(id: "season-1", seriesID: "series-1", indexNumber: nil))
        let page = try await makeClient().children(of: season, on: server)
        #expect(page.items.map(\.metadata.id.rawValue) == ["ep-2", "ep-10"])
        #expect(page.items.compactMap(\.episode).allSatisfy { $0.episodeNumber == nil })
        let (_, query) = try pathAndQuery(recorder.requests.first)
        #expect(query["SeasonId"] == "season-1")
        #expect(query["UserId"] == "user-1")
        #expect(query["SortBy"] == nil)
    }

    @Test("views, resume, next up, and search use their Emby 4.9 routes")
    func discoveryRoutes() async throws {
        let recorder = DomainRequestRecorder()
        EmbyClientStubProtocol.setHandler { request in
            recorder.record(request)
            return try domainJSONResponse(request, json: "{\"Items\":[],\"TotalRecordCount\":0}")
        }
        defer { EmbyClientStubProtocol.setHandler(nil) }
        let client = makeClient()
        _ = try await client.views(on: server)
        _ = try await client.resumeItems(on: server)
        _ = try await client.nextUp(on: server, seriesID: .init(rawValue: "series-1"))
        _ = try await client.search("matrix", on: server)
        #expect(recorder.requests.compactMap(\.url?.path) == ["/emby/Users/user-1/Views", "/emby/Users/user-1/Items", "/emby/Shows/NextUp", "/emby/Users/user-1/Items"])
        let (_, resumeQ) = try pathAndQuery(recorder.requests[1])
        #expect(resumeQ["Filters"] == "IsResumable")
        #expect(resumeQ["SortBy"] == "DatePlayed")
        let (_, nextUpQ) = try pathAndQuery(recorder.requests[2])
        #expect(nextUpQ["UserId"] == "user-1")
        #expect(nextUpQ["SeriesId"] == "series-1")
        let (_, searchQ) = try pathAndQuery(recorder.requests[3])
        #expect(searchQ["SearchTerm"] == "matrix")
    }

    @Test("latest, special features, similar, and indexed backdrops use their Emby routes")
    func productSurfaceRoutes() async throws {
        let recorder = DomainRequestRecorder()
        EmbyClientStubProtocol.setHandler { request in
            recorder.record(request)
            let isArray = request.url?.path.hasSuffix("/Latest") == true || request.url?.path.hasSuffix("/SpecialFeatures") == true
            return try domainJSONResponse(request, json: isArray ? "[]" : "{\"Items\":[],\"TotalRecordCount\":0}")
        }
        defer { EmbyClientStubProtocol.setHandler(nil) }
        let client = makeClient()
        _ = try await client.latestItems(in: .init(rawValue: "view-1"), on: server, limit: 12)
        _ = try await client.specialFeatures(for: .init(rawValue: "movie-1"), on: server)
        _ = try await client.similarItems(to: .init(rawValue: "movie-1"), on: server, limit: 20)
        let backdrop = try client.backdropImageURL(for: .init(rawValue: "movie-1"), index: 0, tag: .init(rawValue: "backdrop-tag"), size: try .width(1920), on: server)
        #expect(recorder.requests.compactMap(\.url?.path) == ["/emby/Users/user-1/Items/Latest", "/emby/Users/user-1/Items/movie-1/SpecialFeatures", "/emby/Items/movie-1/Similar"])
        #expect(backdrop.path == "/emby/Items/movie-1/Images/Backdrop/0")
        let (_, latestQ) = try pathAndQuery(recorder.requests.first)
        #expect(latestQ["ParentId"] == "view-1")
        #expect(latestQ["Limit"] == "12")
    }

    @Test("playback info exposes original bytes and typed stream metadata")
    func directPlay() async throws {
        let recorder = DomainRequestRecorder()
        EmbyClientStubProtocol.setHandler { request in
            recorder.record(request)
            return try domainJSONResponse(request, json: """
            {"PlaySessionId":"play-session","MediaSources":[
              {"Id":"source-1","Name":"Director's Cut","Container":"mkv","Size":1234,"SupportsDirectPlay":true,
               "DefaultAudioStreamIndex":1,"DefaultSubtitleStreamIndex":2,"MediaStreams":[
                {"Index":0,"Type":"Video","Codec":"hevc","IsDefault":true},
                {"Index":1,"Type":"Audio","Codec":"aac","Language":"eng","DisplayTitle":"English","Channels":6,"IsDefault":true},
                {"Index":2,"Type":"Subtitle","Codec":"srt","Language":"eng","DisplayTitle":"English SDH","IsForced":false,"IsExternal":true,"DeliveryUrl":"/subtitle"}]},
              {"Id":"source-2","Container":"mp4","SupportsDirectPlay":false,"MediaStreams":[]}]}
            """)
        }
        defer { EmbyClientStubProtocol.setHandler(nil) }
        let client = makeClient()
        let item = MediaServerLibraryItem.movie(.init(metadata: EmbyFixture.metadata(id: "movie-1", entityTag: "etag-1", runTimeTicks: 90_000_000, sizeInBytes: nil)))
        let playback = try await client.playbackInfo(for: item, on: server)
        #expect(playback.id.rawValue == "play-session")
        let source = try #require(playback.mediaSources.first)
        #expect(playback.mediaSources.count == 1)
        #expect(source.displayName == "Director's Cut")
        #expect(source.defaultStreamIndexes.video == 0)
        #expect(source.defaultStreamIndexes.audio == 1)
        #expect(source.defaultStreamIndexes.subtitle == 2)
        #expect(source.mediaStreams[1].language == "eng")
        #expect(source.mediaStreams[2].deliveryURL == "/subtitle")
        let (directPath, directQuery) = try urlPathAndQuery(source.directPlayURL)
        #expect(directPath == "/emby/Videos/movie-1/stream")
        #expect(directQuery["Static"] == "true")
        #expect(directQuery["MediaSourceId"] == "source-1")
        #expect(directQuery["api_key"] == "token")
        #expect(source.versionedIdentity != nil)
        let (subPath, subQuery) = try urlPathAndQuery(try client.externalSubtitleURL(for: source.mediaStreams[2], on: server))
        #expect(subPath == "/emby/subtitle")
        #expect(subQuery["api_key"] == "token")
        let request = try #require(recorder.requests.first)
        #expect(request.url?.path == "/emby/Items/movie-1/PlaybackInfo")
        let body = try #require(request.httpBody)
        let requestJSON = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(requestJSON["EnableDirectPlay"] as? Bool == true)
        #expect(requestJSON["EnableDirectStream"] as? Bool == false)
        #expect(requestJSON["EnableTranscoding"] as? Bool == false)
        #expect(requestJSON["IsPlayback"] as? Bool == true)
    }

    @Test("playback info rejects a source that requires server conversion")
    func transcodingIsRejected() async throws {
        EmbyClientStubProtocol.setHandler { request in
            try domainJSONResponse(request, json: "{\"PlaySessionId\":\"session\",\"MediaSources\":[{\"Id\":\"source\",\"Container\":\"mp4\",\"SupportsDirectPlay\":false,\"MediaStreams\":[]}]}")
        }
        defer { EmbyClientStubProtocol.setHandler(nil) }
        await #expect(throws: MediaServerError.directPlayUnavailable(.init(rawValue: "movie-1"))) {
            try await makeClient().playbackInfo(for: EmbyFixture.movie(id: "movie-1"), on: server)
        }
    }

    @Test("image URL size is typed and identity components do not collide")
    func typedURLsAndIdentity() throws {
        let url = try makeClient().imageURL(for: .init(rawValue: "movie-1"), type: .primary, tag: .init(rawValue: "image-tag"), size: try .fitting(maxWidth: 600, maxHeight: 900), on: server)
        let (_, query) = try urlPathAndQuery(url)
        #expect(query["MaxWidth"] == "600")
        #expect(query["MaxHeight"] == "900")
        #expect(query["Tag"] == "image-tag")
        #expect(throws: MediaServerError.invalidImageSize) { try MediaServerImageSize.width(0) }
        #expect(Set([
            MediaIdentity.emby(serverID: "server", itemID: "item", mediaSourceID: "source"),
            .emby(serverID: "other", itemID: "item", mediaSourceID: "source"),
            .emby(serverID: "server", itemID: "other", mediaSourceID: "source"),
            .emby(serverID: "server", itemID: "item", mediaSourceID: "other")
        ]).count == 4)
        #expect(Set([
            ContentRevision.emby(itemEntityTag: "etag", sizeInBytes: 10),
            .emby(itemEntityTag: "etag", sizeInBytes: 11),
            .emby(itemEntityTag: "other", sizeInBytes: 10)
        ]).count == 3)
    }

    @Test("reporting sends awaitable direct-play events")
    func reportingSendsEvents() async throws {
        let recorder = DomainRequestRecorder()
        EmbyClientStubProtocol.setHandler { request in
            recorder.record(request)
            return try domainJSONResponse(request, status: 204, json: "")
        }
        defer { EmbyClientStubProtocol.setHandler(nil) }
        let client = makeClient()
        let report = MediaServerPlaybackReport(
            itemID: .init(rawValue: "movie-1"), mediaSourceID: .init(rawValue: "source-1"), playSessionID: .init(rawValue: "session-1"),
            positionTicks: 42, audioStreamIndex: 1, subtitleStreamIndex: -1, progressEvent: .subtitleTrackChange
        )
        try await client.sendPlayingStarted(report, on: server)
        try await client.sendProgress(report, on: server)
        try await client.sendStopped(report, on: server)
        #expect(recorder.requests.compactMap(\.url?.path) == ["/emby/Sessions/Playing", "/emby/Sessions/Playing/Progress", "/emby/Sessions/Playing/Stopped"])
        for request in recorder.requests {
            let body = try #require(request.httpBody)
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            #expect(json["PositionTicks"] as? Int == 42)
            if request.url?.path == "/emby/Sessions/Playing/Progress" {
                #expect(json["EventName"] as? String == "SubtitleTrackChange")
                #expect(json["SubtitleStreamIndex"] as? Int == -1)
            } else {
                #expect(json["EventName"] == nil)
            }
            #expect(request.url?.path == "/emby/Sessions/Playing/Stopped" ? (json["PlayMethod"] == nil) : (json["PlayMethod"] as? String == "DirectPlay"))
        }
    }

    @Test("Plex sign-in survives a temporarily unavailable PIN until authorization arrives")
    @MainActor
    func plexSignInWaitsForPINAuthorization() async throws {
        let recorder = DomainRequestRecorder()
        EmbyClientStubProtocol.setHandler { request in
            recorder.record(request)
            switch request.url?.path {
            case "/api/v2/pins":
                return try domainJSONResponse(request, status: 201, json: "{\"id\":27,\"code\":\"test-code\",\"expiresIn\":30}")
            case "/api/v2/pins/27":
                let attempts = recorder.requests.filter { $0.url?.path == "/api/v2/pins/27" }.count
                return attempts == 1
                    ? try domainJSONResponse(request, status: 404, json: "{\"errors\":[{\"code\":1020,\"message\":\"Code not found or expired\",\"status\":404}]}")
                    : try domainJSONResponse(request, json: "{\"id\":27,\"code\":\"test-code\",\"authToken\":\"account-token\"}")
            case "/api/v2/user":
                return try domainJSONResponse(request, json: "{\"id\":43}")
            case "/api/v2/resources":
                return try domainJSONResponse(request, json: "[{\"name\":\"Home\",\"clientIdentifier\":\"server-1\",\"provides\":\"server\",\"accessToken\":\"server-token\",\"connections\":[]}]")
            default:
                return try domainJSONResponse(request, status: 400, json: "{}")
            }
        }
        defer { EmbyClientStubProtocol.setHandler(nil) }
        let network = EmbyClientStubProtocol.session()
        let client = PlexClient(session: network, clientIdentity: testIdentity)
        let session = MediaServerSessionViewModel(client: client, store: InMemoryMediaServerStore(saveError: MediaServerError.invalidResponse))
        let account = PlexAccount(client: client, session: session, networkSession: network)
        defer { account.cancel() }
        var opened: [URL] = []
        account.start { opened.append($0) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if account.error != nil { break }
            if case .servers = account.state { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(opened.count == 1)
        #expect(opened.first?.host == "app.plex.tv")
        #expect(account.error == nil)
        guard case .servers(let servers, let userID) = account.state else {
            Issue.record("Authorization must reach server selection after a pending PIN response")
            return
        }
        #expect(userID == "43")
        #expect(servers.map(\.name) == ["Home"])
        #expect(session.server == nil)
    }

    @Test("Plex library browsing includes requested collections")
    func plexCollections() async throws {
        EmbyClientStubProtocol.setHandler { request in
            let query = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
            let body: String = if query.contains(.init(name: "type", value: "18")) {
                "{\"MediaContainer\":{\"size\":1,\"totalSize\":1,\"Metadata\":[{\"ratingKey\":\"45\",\"type\":\"collection\",\"title\":\"Collection\"}]}}"
            } else if query.contains(.init(name: "type", value: "1,18")) {
                """
                {"MediaContainer":{"size":2,"totalSize":2,"Metadata":[
                {"ratingKey":"21","type":"movie","title":"Film"},{"ratingKey":"45","type":"collection","title":"Collection"}]}}
                """
            } else {
                "{\"MediaContainer\":{\"size\":0,\"totalSize\":0,\"Metadata\":[]}}"
            }
            return try domainJSONResponse(request, json: body)
        }
        defer { EmbyClientStubProtocol.setHandler(nil) }
        let client = PlexClient(session: EmbyClientStubProtocol.session(), clientIdentity: testIdentity)
        let page = try await client.items(in: .init(rawValue: "3"), on: server, query: .init(includeItemTypes: [.movie, .boxSet]))
        #expect(page.totalRecordCount == 2)
        #expect(page.items.map(\.metadata.name) == ["Film", "Collection"])
        let search = try await client.search("Collection", on: server, query: .init(includeItemTypes: [.boxSet]))
        #expect(search.items.map(\.metadata.id.rawValue) == ["45"])
        guard case .boxSet = try #require(page.items.last) else {
            Issue.record("Plex collection must remain a browsable collection")
            return
        }
    }

    @Test("Jellyfin authenticates with its current header and maps external subtitle offsets")
    func jellyfinTrackMapping() async throws {
        EmbyClientStubProtocol.setHandler { request in
            #expect(request.value(forHTTPHeaderField: "Authorization")?.contains("Token=\"token\"") == true)
            switch request.url?.path {
            case "/Users/user-1/Items/movie":
                return try domainJSONResponse(request, json: "{\"Id\":\"movie\",\"Name\":\"Film\",\"Type\":\"Movie\",\"RunTimeTicks\":9600000000}")
            case "/Items/movie/PlaybackInfo":
                return try domainJSONResponse(request, json: """
                {"PlaySessionId":"play","MediaSources":[{"Id":"file","SupportsDirectPlay":true,"DefaultAudioStreamIndex":3,"DefaultSubtitleStreamIndex":0,"MediaStreams":[
                  {"Index":0,"Type":"Subtitle","Codec":"srt","IsExternal":true},{"Index":1,"Type":"Subtitle","Codec":"ass","IsExternal":true},
                  {"Index":2,"Type":"Video","Codec":"h264"},{"Index":3,"Type":"Audio","Codec":"aac"},{"Index":4,"Type":"Subtitle","Codec":"srt"}]}]}
                """)
            default:
                return try domainJSONResponse(request, status: 404, json: "{}")
            }
        }
        defer { EmbyClientStubProtocol.setHandler(nil) }
        let client = makeClient(dialect: .jellyfin)
        let item = try await client.item(withID: .init(rawValue: "movie"), on: server)
        let source = try #require(try await client.playbackInfo(for: item, on: server).mediaSources.first)
        #expect(source.mediaStreams.map(\.index) == [0, 1, 2, 3, 4])
        #expect(source.mediaStreams.map(\.playbackIndex) == [nil, nil, 0, 1, 2])
        #expect(try client.externalSubtitleURL(for: #require(source.mediaStreams.first), on: server).path == "/Videos/movie/file/Subtitles/0/Stream.srt")
        #expect(source.defaultStreamIndexes.audio == 3)
    }

    @Test("Plex decodes library metadata and reports progress with a duration")
    func plexPlaybackContract() async throws {
        let recorder = DomainRequestRecorder()
        EmbyClientStubProtocol.setHandler { request in
            recorder.record(request)
            switch request.url?.path {
            case "/library/sections":
                return try domainJSONResponse(request, json: "{\"MediaContainer\":{\"Directory\":[{\"key\":\"3\",\"title\":\"Films\",\"type\":\"movie\"}]}}")
            case "/library/metadata/42/related":
                return try domainJSONResponse(request, json: """
                {"MediaContainer":{"Hub":[{"hubIdentifier":"movie.similar",
                "Metadata":[{"ratingKey":"44","type":"movie","title":"Related Film"}]}]}}
                """)
            case "/library/metadata/42":
                return try domainJSONResponse(request, json: """
                {"MediaContainer":{"size":1,"Metadata":[{"ratingKey":"42","type":"movie","title":"Film","duration":960000,"viewOffset":120000,"updatedAt":100,
                  "Genre":[{"tag":"Drama"}],"Country":[{"tag":"Japan"}],"Role":[{"id":5,"tag":"Actor","role":"Lead"}],
                  "Image":[{"type":"clearLogo","url":"/library/metadata/42/logo"}],
                  "Extras":{"Metadata":[{"ratingKey":"43","type":"clip","title":"Trailer"}]},
                  "Media":[{"id":7,"container":"mkv","Part":[{"key":"/library/parts/8/file.mkv","size":4096,"Stream":[
                    {"id":9,"index":0,"streamType":1,"codec":"h264"},{"id":10,"index":1,"streamType":2,"codec":"aac","default":true},
                    {"id":11,"index":2,"streamType":2,"codec":"aac","selected":true}]}]}]}]}}
                """)
            default:
                return try domainJSONResponse(request, json: "{}")
            }
        }
        defer { EmbyClientStubProtocol.setHandler(nil) }
        let client = PlexClient(session: EmbyClientStubProtocol.session(), clientIdentity: testIdentity)
        #expect(try await client.views(on: server).map(\.name) == ["Films"])
        let item = try await client.item(withID: .init(rawValue: "42"), on: server)
        #expect(item.metadata.name == "Film")
        #expect(item.metadata.genres == ["Drama"])
        #expect(item.metadata.productionLocations == ["Japan"])
        #expect(item.metadata.people.map(\.name) == ["Actor"])
        #expect(item.metadata.imageTags.logo?.rawValue == "/library/metadata/42/logo")
        #expect(item.metadata.runTimeTicks == 9_600_000_000)
        #expect(item.metadata.userData?.playbackPositionTicks == 1_200_000_000)
        #expect(try await client.specialFeatures(for: item.metadata.id, on: server).map(\.metadata.name) == ["Trailer"])
        #expect(try await client.similarItems(to: item.metadata.id, on: server, limit: 5).items.map(\.metadata.name) == ["Related Film"])
        let playback = try await client.playbackInfo(for: item, on: server)
        let source = try #require(playback.mediaSources.first)
        #expect(source.directPlayURL.path == "/library/parts/8/file.mkv")
        #expect(source.defaultStreamIndexes.audio == 2)
        try await client.sendProgress(.init(itemID: item.metadata.id, mediaSourceID: source.id, playSessionID: playback.id,
                                            positionTicks: 1_300_000_000, durationTicks: item.metadata.runTimeTicks, isPaused: true), on: server)
        let (_, query) = try pathAndQuery(recorder.requests.last)
        #expect(query["duration"] == "960000")
        #expect(query["time"] == "130000")
        #expect(query["state"] == "paused")
    }

    private var server: MediaServerAuthenticatedServer {
        .init(id: .init(rawValue: "server-1"), name: "Server", baseAddress: EmbyFixture.url("http://example.test"), accessToken: "token", userID: .init(rawValue: "user-1"))
    }

    private var testIdentity: MediaServerClientIdentity {
        .init(name: "Enchron", version: "1", deviceName: "Tests", deviceID: "tests")
    }

    private func makeClient(dialect: MediaBrowserDialect = .emby, failureDiagnoser: RemoteConnectionFailureDiagnoser = .live) -> MediaBrowserClient {
        MediaBrowserClient(session: EmbyClientStubProtocol.session(), dialect: dialect, clientIdentity: testIdentity, failureDiagnoser: failureDiagnoser)
    }

    private func pathAndQuery(_ request: URLRequest?) throws -> (String, [String: String]) {
        try urlPathAndQuery(try #require(request?.url))
    }

    private func urlPathAndQuery(_ url: URL) throws -> (String, [String: String]) {
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).compactMap { item in item.value.map { (item.name, $0) } })
        return (components.path, query)
    }
}

private final class EmbyClientStubProtocol: DomainStubURLProtocol {}

func domainHTTPResponse(_ request: URLRequest, status: Int = 200, headers: [String: String]? = nil, data: Data = Data()) throws -> (HTTPURLResponse, Data) {
    let url = try #require(request.url)
    let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers))
    return (response, data)
}

func domainJSONResponse(_ request: URLRequest, status: Int = 200, json: String) throws -> (HTTPURLResponse, Data) {
    try domainHTTPResponse(request, status: status, headers: ["Content-Type": "application/json"], data: Data(json.utf8))
}

final class DomainRequestRecorder: Sendable {
    private let storage = Mutex<[URLRequest]>([])
    var requests: [URLRequest] { storage.withLock { $0 } }
    func record(_ request: URLRequest) { storage.withLock { $0.append(request) } }
}

class DomainStubURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let handlers = Mutex<[ObjectIdentifier: Handler]>([:])

    static func setHandler(_ handler: Handler?) {
        handlers.withLock { $0[ObjectIdentifier(self)] = handler }
    }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [self]
        config.urlCache = nil
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let key = ObjectIdentifier(type(of: self))
        guard let handler = Self.handlers.withLock({ $0[key] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        do {
            let (response, data) = try handler(Self.materialized(request))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private static func materialized(_ request: URLRequest) throws -> URLRequest {
        guard request.httpBody == nil, let stream = request.httpBodyStream else { return request }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { throw stream.streamError ?? URLError(.cannotDecodeContentData) }
            if count == 0 { break }
            data.append(buffer, count: count)
        }
        var copy = request
        copy.httpBodyStream = nil
        copy.httpBody = data
        return copy
    }
}
