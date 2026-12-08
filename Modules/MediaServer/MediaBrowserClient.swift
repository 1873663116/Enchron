import Foundation
import MediaSource

public final class MediaBrowserClient: MediaServerClientProtocol, Sendable {
    private static let itemFields = "Overview,MediaStreams,MediaSources,ProductionYear,OfficialRating,CommunityRating,Genres,Studios,People,ProductionLocations"
    private static let baseItemQuery: [URLQueryItem] = [
        .init(name: "Fields", value: itemFields),
        .init(name: "EnableImages", value: "true"),
        .init(name: "EnableUserData", value: "true")
    ]

    public let dialect: MediaBrowserDialect
    public var kind: MediaServerKind { dialect == .emby ? .emby : .jellyfin }
    private let session: URLSession
    private let clientIdentity: MediaServerClientIdentity
    private let failureDiagnoser: RemoteConnectionFailureDiagnoser

    public init(
        session: URLSession = MediaSourceNetwork.shared.session,
        dialect: MediaBrowserDialect = .emby,
        clientIdentity: MediaServerClientIdentity,
        failureDiagnoser: RemoteConnectionFailureDiagnoser = .live
    ) {
        self.dialect = dialect; self.session = session; self.clientIdentity = clientIdentity; self.failureDiagnoser = failureDiagnoser
    }

    public func publicSystemInfo(at address: URL) async throws -> EmbyPublicSystemInfo {
        try JSONDecoder().decode(EmbyPublicSystemInfo.self, from: await session.mediaServerData(for: try request(address: address, path: "/System/Info/Public")))
    }

    public func publicUsers(at address: URL) async throws -> [EmbyPublicUser] {
        try JSONDecoder().decode([EmbyPublicUser].self, from: await session.mediaServerData(for: try request(address: address, path: "/Users/Public")))
    }

    public func authenticate(_ login: MediaServerLogin) async throws -> MediaServerAuthenticatedServer {
        guard case let .password(address, username, password) = login else { throw MediaServerError.notAuthenticated }
        do {
            return try await MediaSourceNetwork.shared.withConnectionApproval(to: address) { [self] in
                let systemInfo = try await publicSystemInfo(at: address)
                let body = try Self.makeEncoder().encode(AuthenticationRequest(username: username, pw: password))
                let req = try request(address: address, path: "/Users/AuthenticateByName", method: "POST", body: body)
                let result: AuthenticationResultDTO = try await response(for: req)
                guard let token = result.accessToken, !token.isEmpty else { throw MediaServerError.missingRequiredField("AccessToken") }
                guard let userID = result.user?.id, !userID.isEmpty else { throw MediaServerError.missingRequiredField("User.Id") }
                let serverID = result.serverId?.nonEmpty ?? systemInfo.id.rawValue
                return MediaServerAuthenticatedServer(
                    kind: kind, id: .init(rawValue: serverID), name: systemInfo.serverName,
                    baseAddress: try normalizedAddress(address), accessToken: token, userID: .init(rawValue: userID)
                )
            }
        } catch {
            if let failure = error as? RemoteConnectionFailure { throw failure }
            if let mediaError = error as? MediaServerError {
                switch mediaError {
                case .invalidBaseAddress: throw RemoteConnectionFailure.invalidAddress
                case .httpStatus(401), .httpStatus(403): throw RemoteConnectionFailure.credentialsRejected
                default: break
                }
            }
            throw await failureDiagnoser.diagnose(error, attemptedURL: address)
        }
    }

    public func views(on server: MediaServerAuthenticatedServer) async throws -> [MediaServerLibraryView] {
        let req = try authorizedRequest(server: server, path: "/Users/\(server.userID.rawValue)/Views", queryItems: [.init(name: "IncludeExternalContent", value: "false")])
        let result: ItemQueryResultDTO = try await response(for: req)
        return try result.items.map { item in
            guard let id = item.id, !id.isEmpty else { throw MediaServerError.missingRequiredField("Items[].Id") }
            guard let name = item.name, !name.isEmpty else { throw MediaServerError.missingRequiredField("Items[].Name") }
            return MediaServerLibraryView(id: .init(rawValue: id), name: name, collectionType: item.collectionType, imageTags: imageTags(from: item))
        }
    }

    public func items(in viewID: MediaServerItemID, on server: MediaServerAuthenticatedServer, query: MediaServerItemQuery = .init()) async throws -> MediaServerItemPage {
        try await itemPage(path: "/Users/\(server.userID.rawValue)/Items", server: server, query: query, additionalQueryItems: [.init(name: "ParentId", value: viewID.rawValue)])
    }

    public func item(withID itemID: MediaServerItemID, on server: MediaServerAuthenticatedServer) async throws -> MediaServerLibraryItem {
        let req = try authorizedRequest(server: server, path: "/Users/\(server.userID.rawValue)/Items/\(itemID.rawValue)", queryItems: Self.baseItemQuery)
        let result: ItemDTO = try await response(for: req)
        guard let item = try mapItem(result) else { throw MediaServerError.missingRequiredField("Item.Type") }
        return item
    }

    public func children(of parent: MediaServerLibraryItem, on server: MediaServerAuthenticatedServer, query: MediaServerItemQuery = .init(sortBy: [])) async throws -> MediaServerItemPage {
        let (path, itemTypes, parentQuery): (String, String, [URLQueryItem]) = switch parent {
        case .series: ("/Shows/\(parent.metadata.id.rawValue)/Seasons", "Season", [.init(name: "UserId", value: server.userID.rawValue)])
        case .season(let season):
            ("/Shows/\(season.seriesID.rawValue)/Episodes", "Episode", [.init(name: "UserId", value: server.userID.rawValue), .init(name: "SeasonId", value: season.metadata.id.rawValue)])
        case .boxSet: ("/Users/\(server.userID.rawValue)/Items", "Movie,Series,BoxSet", [.init(name: "ParentId", value: parent.metadata.id.rawValue)])
        case .movie, .episode: throw MediaServerError.childrenUnavailable(parent.metadata.id)
        }
        return try await itemPage(path: path, server: server, query: query, additionalQueryItems: parentQuery, forcedItemTypes: itemTypes)
    }

    public func resumeItems(on server: MediaServerAuthenticatedServer, query: MediaServerItemQuery = .init(sortBy: [.datePlayed], sortOrder: .descending)) async throws -> MediaServerItemPage {
        try await itemPage(path: "/Users/\(server.userID.rawValue)/Items", server: server, query: query, additionalQueryItems: [.init(name: "Filters", value: "IsResumable")])
    }

    public func latestItems(in viewID: MediaServerItemID, on server: MediaServerAuthenticatedServer, limit: Int? = nil) async throws -> [MediaServerLibraryItem] {
        var queryItems = [URLQueryItem(name: "ParentId", value: viewID.rawValue)] + Self.baseItemQuery
        if let limit { queryItems.append(.init(name: "Limit", value: String(limit))) }
        let result: [ItemDTO] = try await response(for: try authorizedRequest(server: server, path: "/Users/\(server.userID.rawValue)/Items/Latest", queryItems: queryItems))
        return try result.compactMap(mapItem)
    }

    public func nextUp(on server: MediaServerAuthenticatedServer, seriesID: MediaServerItemID? = nil, startIndex: Int? = nil, limit: Int? = nil) async throws -> MediaServerItemPage {
        var items = [URLQueryItem(name: "UserId", value: server.userID.rawValue)]
        if let seriesID { items.append(.init(name: "SeriesId", value: seriesID.rawValue)) }
        if let startIndex { items.append(.init(name: "StartIndex", value: String(startIndex))) }
        if let limit { items.append(.init(name: "Limit", value: String(limit))) }
        let result: ItemQueryResultDTO = try await response(for: try authorizedRequest(server: server, path: "/Shows/NextUp", queryItems: items + Self.baseItemQuery))
        return MediaServerItemPage(items: try result.items.compactMap(mapItem), totalRecordCount: result.totalRecordCount)
    }

    public func search(_ searchTerm: String, on server: MediaServerAuthenticatedServer, query: MediaServerItemQuery = .init()) async throws -> MediaServerItemPage {
        try await itemPage(path: "/Users/\(server.userID.rawValue)/Items", server: server, query: query, additionalQueryItems: [.init(name: "SearchTerm", value: searchTerm)])
    }

    public func specialFeatures(for itemID: MediaServerItemID, on server: MediaServerAuthenticatedServer) async throws -> [MediaServerLibraryItem] {
        let req = try authorizedRequest(server: server, path: "/Users/\(server.userID.rawValue)/Items/\(itemID.rawValue)/SpecialFeatures", queryItems: Self.baseItemQuery)
        let data = try await session.mediaServerData(for: req)
        let decoder = Self.makeDecoder()
        if let items = try? decoder.decode([ItemDTO].self, from: data) { return try items.compactMap(mapItem) }
        return try decoder.decode(ItemQueryResultDTO.self, from: data).items.compactMap(mapItem)
    }

    public func similarItems(to itemID: MediaServerItemID, on server: MediaServerAuthenticatedServer, limit: Int? = nil) async throws -> MediaServerItemPage {
        var queryItems = [URLQueryItem(name: "UserId", value: server.userID.rawValue)] + Self.baseItemQuery
        if let limit { queryItems.append(.init(name: "Limit", value: String(limit))) }
        let result: ItemQueryResultDTO = try await response(for: try authorizedRequest(server: server, path: "/Items/\(itemID.rawValue)/Similar", queryItems: queryItems))
        return MediaServerItemPage(items: try result.items.compactMap(mapItem), totalRecordCount: result.totalRecordCount)
    }

    public func imageURL(
        for itemID: MediaServerItemID, type: MediaServerImageType, tag: MediaServerImageTag? = nil,
        size: MediaServerImageSize? = nil, on server: MediaServerAuthenticatedServer
    ) throws -> URL {
        try buildImageURL(path: "/Items/\(itemID.rawValue)/Images/\(type.rawValue)", tag: tag, size: size, on: server)
    }

    public func backdropImageURL(
        for itemID: MediaServerItemID, index: Int, tag: MediaServerImageTag? = nil,
        size: MediaServerImageSize? = nil, on server: MediaServerAuthenticatedServer
    ) throws -> URL {
        try buildImageURL(path: "/Items/\(itemID.rawValue)/Images/Backdrop/\(index)", tag: tag, size: size, on: server)
    }

    private func buildImageURL(path: String, tag: MediaServerImageTag?, size: MediaServerImageSize?, on server: MediaServerAuthenticatedServer) throws -> URL {
        var queryItems = [URLQueryItem(name: "api_key", value: server.accessToken)]
        if let tag { queryItems.append(.init(name: "Tag", value: tag.rawValue)) }
        if let maxWidth = size?.maxWidth { queryItems.append(.init(name: "MaxWidth", value: String(maxWidth))) }
        if let maxHeight = size?.maxHeight { queryItems.append(.init(name: "MaxHeight", value: String(maxHeight))) }
        return try url(address: server.baseAddress, path: path, queryItems: queryItems)
    }

    public func playbackInfo(for item: MediaServerLibraryItem, on server: MediaServerAuthenticatedServer) async throws -> MediaServerPlaybackSession {
        let itemID = item.metadata.id
        let body = try Self.makeEncoder().encode(PlaybackInfoRequestDTO(
            userId: server.userID.rawValue, enableDirectPlay: true, enableDirectStream: false, enableTranscoding: false, isPlayback: true
        ))
        let result: PlaybackInfoResponseDTO = try await response(for: try authorizedRequest(server: server, path: "/Items/\(itemID.rawValue)/PlaybackInfo", method: "POST", body: body))
        guard let playSessionId = result.playSessionId, !playSessionId.isEmpty else { throw MediaServerError.missingRequiredField("PlaySessionId") }
        let mediaSources = try result.mediaSources.compactMap { try mapMediaSource($0, item: item, server: server) }
        guard !mediaSources.isEmpty else { throw MediaServerError.directPlayUnavailable(itemID) }
        return MediaServerPlaybackSession(id: .init(rawValue: playSessionId), mediaSources: mediaSources)
    }

    public func externalSubtitleURL(for stream: MediaServerMediaStream, on server: MediaServerAuthenticatedServer) throws -> URL {
        guard stream.kind == .subtitle, stream.isExternal, let deliveryURL = stream.deliveryURL, !deliveryURL.isEmpty else {
            throw MediaServerError.externalSubtitleUnavailable(stream.index)
        }
        guard var components = URLComponents(string: deliveryURL) else { throw MediaServerError.externalSubtitleUnavailable(stream.index) }
        var queryItems = components.queryItems ?? []
        if !queryItems.contains(where: { $0.name == "api_key" }) { queryItems.append(.init(name: "api_key", value: server.accessToken)) }
        if components.scheme != nil {
            components.queryItems = queryItems
            guard let resolved = components.url else { throw MediaServerError.externalSubtitleUnavailable(stream.index) }
            return resolved
        }
        return try url(address: server.baseAddress, path: components.path, queryItems: queryItems)
    }

    public func sendPlayingStarted(_ report: MediaServerPlaybackReport, on server: MediaServerAuthenticatedServer) async throws { try await sendReport(report, event: .started, server: server) }
    public func sendProgress(_ report: MediaServerPlaybackReport, on server: MediaServerAuthenticatedServer) async throws { try await sendReport(report, event: .progress, server: server) }
    public func sendStopped(_ report: MediaServerPlaybackReport, on server: MediaServerAuthenticatedServer) async throws { try await sendReport(report, event: .stopped, server: server) }

    private func itemPage(
        path: String, server: MediaServerAuthenticatedServer, query: MediaServerItemQuery,
        additionalQueryItems: [URLQueryItem], forcedItemTypes: String? = nil
    ) async throws -> MediaServerItemPage {
        var queryItems = additionalQueryItems
        if !query.sortBy.isEmpty { queryItems.append(.init(name: "SortBy", value: query.sortBy.map(\.rawValue).joined(separator: ","))) }
        queryItems.append(.init(name: "SortOrder", value: query.sortOrder.rawValue))
        if let startIndex = query.startIndex { queryItems.append(.init(name: "StartIndex", value: String(startIndex))) }
        if let limit = query.limit { queryItems.append(.init(name: "Limit", value: String(limit))) }
        let defaultTypes = (MediaServerItemKind.allCases.map(\.rawValue) + ["Video"]).joined(separator: ",")
        let requestedTypes = query.includeItemTypes?.flatMap { $0 == .movie ? ["Movie", "Video"] : [$0.rawValue] }.joined(separator: ",")
        queryItems.append(.init(name: "IncludeItemTypes", value: forcedItemTypes ?? requestedTypes ?? defaultTypes))
        queryItems.append(.init(name: "Recursive", value: query.recursive ? "true" : "false"))
        let result: ItemQueryResultDTO = try await response(for: try authorizedRequest(server: server, path: path, queryItems: queryItems + Self.baseItemQuery))
        return MediaServerItemPage(items: try result.items.compactMap(mapItem), totalRecordCount: result.totalRecordCount)
    }

    private func mapItem(_ item: ItemDTO) throws -> MediaServerLibraryItem? {
        guard let type = item.type?.lowercased(), ["movie", "video", "series", "season", "episode", "boxset"].contains(type) else { return nil }
        guard let id = item.id, !id.isEmpty else { throw MediaServerError.missingRequiredField("Items[].Id") }
        guard let name = item.name, !name.isEmpty else { throw MediaServerError.missingRequiredField("Items[].Name") }
        let metadata = MediaServerItemMetadata(
            id: .init(rawValue: id), name: name, imageTags: imageTags(from: item), overview: item.overview, runTimeTicks: item.runTimeTicks,
            userData: item.userData.map { .init(playbackPositionTicks: $0.playbackPositionTicks ?? 0, played: $0.played ?? false, unplayedItemCount: $0.unplayedItemCount) },
            entityTag: item.etag, sizeInBytes: Self.positiveByteCount(item.size), productionYear: item.productionYear,
            officialRating: item.officialRating, communityRating: item.communityRating, genres: item.genres ?? [],
            studios: (item.studios ?? []).compactMap { $0.name?.nonEmpty.map(MediaServerStudio.init(name:)) },
            people: (item.people ?? []).compactMap { p in
                guard let name = p.name?.nonEmpty else { return nil }
                return MediaServerPerson(
                    id: p.id?.nonEmpty.map(MediaServerItemID.init(rawValue:)), name: name,
                    role: p.role?.nonEmpty, type: p.type?.nonEmpty,
                    primaryImageTag: p.primaryImageTag?.nonEmpty.map(MediaServerImageTag.init(rawValue:))
                )
            },
            productionLocations: item.productionLocations ?? [],
            mediaSources: (item.mediaSources ?? []).compactMap { source in
                guard let sid = source.id?.nonEmpty else { return nil }
                return MediaServerMediaSourceDescription(
                    id: .init(rawValue: sid),
                    displayName: source.name?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? source.path?.lastPathComponentFromServerPath ?? source.container?.uppercased() ?? "Version",
                    container: source.container, sizeInBytes: Self.positiveByteCount(source.size), bitrate: source.bitrate, mediaStreams: mapStreams(source.mediaStreams)
                )
            }
        )
        switch type {
        case "movie", "video": return .movie(.init(metadata: metadata))
        case "series": return .series(.init(metadata: metadata))
        case "season":
            guard let seriesId = item.seriesId, !seriesId.isEmpty else { throw MediaServerError.missingRequiredField("Season.SeriesId") }
            return .season(.init(metadata: metadata, seriesID: .init(rawValue: seriesId), indexNumber: item.indexNumber))
        case "episode":
            guard let seriesId = item.seriesId, !seriesId.isEmpty else { throw MediaServerError.missingRequiredField("Episode.SeriesId") }
            return .episode(.init(
                metadata: metadata, seriesID: .init(rawValue: seriesId),
                seasonID: item.seasonId.map(MediaServerItemID.init(rawValue:)),
                seasonNumber: item.parentIndexNumber, episodeNumber: item.indexNumber
            ))
        case "boxset": return .boxSet(.init(metadata: metadata))
        default: return nil
        }
    }

    private func mapMediaSource(_ source: MediaSourceDTO, item: MediaServerLibraryItem, server: MediaServerAuthenticatedServer) throws -> MediaServerMediaSource? {
        guard source.supportsDirectPlay == true else { return nil }
        guard let id = source.id, !id.isEmpty else { throw MediaServerError.missingRequiredField("MediaSources[].Id") }
        let itemID = item.metadata.id
        let directPlayURL = try url(address: server.baseAddress, path: "/Videos/\(itemID.rawValue)/stream", queryItems: [
            .init(name: "Static", value: "true"), .init(name: "MediaSourceId", value: id), .init(name: "api_key", value: server.accessToken)
        ])
        let streams = mapStreams(source.mediaStreams, subtitlePath: "/Videos/\(itemID.rawValue)/\(id)")
        let videoIndex = streams.first { $0.kind == .video && $0.isDefault }?.index ?? streams.first { $0.kind == .video }?.index
        return MediaServerMediaSource(
            id: .init(rawValue: id),
            displayName: source.name?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? source.path?.lastPathComponentFromServerPath ?? source.container?.uppercased() ?? "Video",
            container: source.container, sizeInBytes: Self.positiveByteCount(source.size), mediaStreams: streams,
            defaultStreamIndexes: .init(video: videoIndex, audio: source.defaultAudioStreamIndex, subtitle: source.defaultSubtitleStreamIndex),
            directPlayURL: directPlayURL,
            versionedIdentity: .mediaServer(
                provider: kind.rawValue, serverID: server.id.rawValue, itemID: itemID.rawValue, mediaSourceID: id,
                itemEntityTag: item.metadata.entityTag, sizeInBytes: Self.positiveByteCount(source.size), runTimeTicks: item.metadata.runTimeTicks
            )
        )
    }

    private func mapStreams(_ sourceStreams: [MediaStreamDTO]?, subtitlePath: String? = nil) -> [MediaServerMediaStream] {
        (sourceStreams ?? []).map { stream in
            MediaServerMediaStream(
                index: stream.index,
                playbackIndex: dialect == .jellyfin ? stream.index - (sourceStreams ?? []).count { $0.isExternal == true && $0.index < stream.index } : stream.index,
                kind: MediaServerMediaStreamKind(rawValue: stream.type ?? "") ?? .unknown,
                codec: stream.codec, language: stream.language, displayLanguage: stream.displayLanguage,
                displayTitle: stream.displayTitle ?? stream.title, channels: stream.channels, channelLayout: stream.channelLayout,
                width: stream.width, height: stream.height, videoRange: stream.videoRange,
                extendedVideoType: stream.extendedVideoType, extendedVideoSubTypeDescription: stream.extendedVideoSubTypeDescription,
                bitRate: stream.bitRate, bitDepth: stream.bitDepth, sampleRate: stream.sampleRate, profile: stream.profile,
                averageFrameRate: stream.averageFrameRate, aspectRatio: stream.aspectRatio, pixelFormat: stream.pixelFormat,
                title: stream.title, isDefault: stream.isDefault ?? false, isForced: stream.isForced ?? false,
                isExternal: stream.isExternal ?? false, isHearingImpaired: stream.isHearingImpaired ?? false,
                deliveryURL: stream.deliveryUrl ?? subtitlePath.flatMap { base in
                    guard stream.isExternal == true, let codec = stream.codec, ["srt", "subrip", "ass", "ssa", "vtt", "webvtt"].contains(codec) else { return nil }
                    let format = codec == "subrip" ? "srt" : codec == "webvtt" ? "vtt" : codec
                    return "\(base)/Subtitles/\(stream.index)/Stream.\(format)"
                }
            )
        }
    }

    private static func positiveByteCount(_ count: Int64?) -> Int64? { count.flatMap { $0 > 0 ? $0 : nil } }

    private func imageTags(from item: ItemDTO) -> MediaServerImageTags {
        MediaServerImageTags(
            primary: item.imageTags?["Primary"].map(MediaServerImageTag.init(rawValue:)),
            logo: item.imageTags?["Logo"].map(MediaServerImageTag.init(rawValue:)),
            thumb: item.imageTags?["Thumb"].map(MediaServerImageTag.init(rawValue:)),
            backdrops: (item.backdropImageTags ?? []).map(MediaServerImageTag.init(rawValue:))
        )
    }

    private enum ReportEvent: String {
        case started = "/Sessions/Playing"
        case progress = "/Sessions/Playing/Progress"
        case stopped = "/Sessions/Playing/Stopped"
    }

    private func sendReport(_ report: MediaServerPlaybackReport, event: ReportEvent, server: MediaServerAuthenticatedServer) async throws {
        let body: Data = switch event {
        case .started, .progress:
            try Self.makeEncoder().encode(PlaybackStatusReportDTO(
                itemId: report.itemID.rawValue, mediaSourceId: report.mediaSourceID.rawValue,
                playSessionId: report.playSessionID.rawValue, playMethod: "DirectPlay",
                positionTicks: report.positionTicks, audioStreamIndex: report.audioStreamIndex,
                subtitleStreamIndex: report.subtitleStreamIndex, isPaused: report.isPaused,
                eventName: event == .progress ? report.progressEvent ?? .timeUpdate : nil
            ))
        case .stopped:
            try Self.makeEncoder().encode(PlaybackStoppedReportDTO(
                itemId: report.itemID.rawValue, mediaSourceId: report.mediaSourceID.rawValue,
                playSessionId: report.playSessionID.rawValue, positionTicks: report.positionTicks
            ))
        }
        _ = try await session.mediaServerData(for: try authorizedRequest(server: server, path: event.rawValue, method: "POST", body: body))
    }

    private func response<Response: Decodable>(for request: URLRequest) async throws -> Response {
        try Self.makeDecoder().decode(Response.self, from: await session.mediaServerData(for: request))
    }

    private func authorizedRequest(server: MediaServerAuthenticatedServer, path: String, method: String = "GET", queryItems: [URLQueryItem] = [], body: Data? = nil) throws -> URLRequest {
        var req = try request(address: server.baseAddress, path: path, method: method, queryItems: queryItems, body: body)
        req.setValue(server.accessToken, forHTTPHeaderField: "X-Emby-Token")
        req.setValue(authorizationValue(userID: server.userID.rawValue, token: server.accessToken), forHTTPHeaderField: dialect == .jellyfin ? "Authorization" : "X-Emby-Authorization")
        return req
    }

    private func request(address: URL, path: String, method: String = "GET", queryItems: [URLQueryItem] = [], body: Data? = nil) throws -> URLRequest {
        var req = URLRequest(url: try url(address: address, path: path, queryItems: queryItems))
        req.httpMethod = method
        req.httpBody = body
        req.setValue(authorizationValue(userID: nil, token: nil), forHTTPHeaderField: dialect == .jellyfin ? "Authorization" : "X-Emby-Authorization")
        if body != nil { req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return req
    }

    private func authorizationValue(userID: String?, token: String?) -> String {
        var values = ["Client=\"\(clientIdentity.name)\"", "Device=\"\(clientIdentity.deviceName)\"", "DeviceId=\"\(clientIdentity.deviceID)\"", "Version=\"\(clientIdentity.version)\""]
        if let userID { values.insert("UserId=\"\(userID)\"", at: 0) }
        if let token { values.append("Token=\"\(token)\"") }
        return "MediaBrowser " + values.joined(separator: ", ")
    }

    private func url(address: URL, path: String, queryItems: [URLQueryItem] = []) throws -> URL {
        guard var components = URLComponents(url: try normalizedAddress(address), resolvingAgainstBaseURL: false) else { throw MediaServerError.invalidBaseAddress }
        var basePath = components.path
        while basePath.hasSuffix("/") { basePath.removeLast() }
        if dialect == .emby, !basePath.lowercased().hasSuffix("/emby") { basePath += "/emby" }
        components.path = basePath + (path.hasPrefix("/") ? path : "/" + path)
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        guard let result = components.url else { throw MediaServerError.invalidBaseAddress }
        return result
    }

    private func normalizedAddress(_ address: URL) throws -> URL {
        guard let scheme = address.scheme?.lowercased(), ["http", "https"].contains(scheme), address.host != nil,
              var components = URLComponents(url: address, resolvingAgainstBaseURL: false) else { throw MediaServerError.invalidBaseAddress }
        components.query = nil; components.fragment = nil
        while components.path.count > 1, components.path.hasSuffix("/") { components.path.removeLast() }
        guard let result = components.url else { throw MediaServerError.invalidBaseAddress }
        return result
    }

    private static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .custom { MediaServerCodingKey(stringValue: ($0.last?.stringValue ?? "").withFirstLowercased) }
        d.dateDecodingStrategy = .iso8601
        return d
    }

    private static func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.keyEncodingStrategy = .custom { MediaServerCodingKey(stringValue: ($0.last?.stringValue ?? "").withFirstUppercased) }
        return e
    }
}

private struct MediaServerCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int? = nil
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { stringValue = String(intValue) }
}

private struct AuthenticationRequest: Encodable { let username, pw: String }
private struct AuthenticationResultDTO: Decodable { let user: AuthenticationUserDTO?; let accessToken, serverId: String? }
private struct AuthenticationUserDTO: Decodable { let id: String? }
private struct ItemQueryResultDTO: Decodable { let items: [ItemDTO]; let totalRecordCount: Int }
private struct StudioDTO: Decodable { let name: String? }
private struct PersonDTO: Decodable { let id, name, role, type, primaryImageTag: String? }
private struct UserDataDTO: Decodable { let playbackPositionTicks: Int64?; let played: Bool?; let unplayedItemCount: Int? }
private struct PlaybackInfoRequestDTO: Encodable { let userId: String; let enableDirectPlay, enableDirectStream, enableTranscoding, isPlayback: Bool }
private struct PlaybackInfoResponseDTO: Decodable { let mediaSources: [MediaSourceDTO]; let playSessionId: String? }
private struct PlaybackStoppedReportDTO: Encodable { let itemId, mediaSourceId, playSessionId: String; let positionTicks: Int64 }

private struct ItemDTO: Decodable {
    let id, name, type, collectionType, overview, etag, seriesId, seasonId, officialRating: String?
    let imageTags: [String: String]?
    let backdropImageTags, genres, productionLocations: [String]?
    let runTimeTicks, size: Int64?
    let userData: UserDataDTO?
    let indexNumber, parentIndexNumber, productionYear: Int?
    let communityRating: Double?
    let studios: [StudioDTO]?
    let people: [PersonDTO]?
    let mediaSources: [MediaSourceDTO]?
}

private struct MediaSourceDTO: Decodable {
    let id, name, path, container: String?
    let size: Int64?
    let bitrate, defaultAudioStreamIndex, defaultSubtitleStreamIndex: Int?
    let supportsDirectPlay: Bool?
    let mediaStreams: [MediaStreamDTO]?
}

private struct MediaStreamDTO: Decodable {
    let index: Int
    let type, codec, language, displayLanguage, displayTitle, title, channelLayout, videoRange: String?
    let extendedVideoType, extendedVideoSubTypeDescription, profile, aspectRatio, pixelFormat, deliveryUrl: String?
    let channels, width, height, bitRate, bitDepth, sampleRate: Int?
    let averageFrameRate: Double?
    let isDefault, isForced, isExternal, isHearingImpaired: Bool?
}

private struct PlaybackStatusReportDTO: Encodable {
    let itemId, mediaSourceId, playSessionId, playMethod: String
    let positionTicks: Int64
    let audioStreamIndex, subtitleStreamIndex: Int?
    let isPaused: Bool
    let eventName: MediaServerPlaybackReport.ProgressEvent?
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
    var withFirstLowercased: String { prefix(1).lowercased() + dropFirst() }
    var withFirstUppercased: String { prefix(1).uppercased() + dropFirst() }
    var lastPathComponentFromServerPath: String? { replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map(String.init)?.nonEmpty }
}
