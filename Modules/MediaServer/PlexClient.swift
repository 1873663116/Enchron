import Foundation
import MediaSource

public final class PlexClient: MediaServerClientProtocol, Sendable {
    public let kind = MediaServerKind.plex
    private let session: URLSession
    let clientIdentity: MediaServerClientIdentity

    public init(session: URLSession = MediaSourceNetwork.shared.session, clientIdentity: MediaServerClientIdentity) {
        self.session = session; self.clientIdentity = clientIdentity
    }

    public func authenticate(_ login: MediaServerLogin) async throws -> MediaServerAuthenticatedServer {
        guard case let .plexToken(address, token, userID) = login else { throw MediaServerError.notAuthenticated }
        let provisional = MediaServerAuthenticatedServer(kind: .plex, id: .init(rawValue: ""), name: "Plex", baseAddress: address, accessToken: token, userID: .init(rawValue: userID))
        return try await MediaSourceNetwork.shared.withConnectionApproval(to: address) { [self] in
            let root = try await container(path: "/", server: provisional)
            guard let identifier = root.machineIdentifier, !identifier.isEmpty else { throw MediaServerError.missingRequiredField("machineIdentifier") }
            return MediaServerAuthenticatedServer(
                kind: .plex, id: .init(rawValue: identifier), name: root.friendlyName ?? "Plex",
                baseAddress: address, accessToken: token, userID: .init(rawValue: userID)
            )
        }
    }

    public func views(on server: MediaServerAuthenticatedServer) async throws -> [MediaServerLibraryView] {
        (try await container(path: "/library/sections", server: server).directories ?? []).compactMap { dir in
            guard let id = dir.key, let title = dir.title, let type = dir.type, ["movie", "show"].contains(type) else { return nil }
            return MediaServerLibraryView(id: .init(rawValue: id), name: title, collectionType: type == "movie" ? "movies" : "tvshows", imageTags: .init())
        }
    }

    public func items(in viewID: MediaServerItemID, on server: MediaServerAuthenticatedServer, query: MediaServerItemQuery) async throws -> MediaServerItemPage {
        var parameters = sortParameters(query)
        if let kinds = query.includeItemTypes {
            let plexTypes: [MediaServerItemKind: String] = [.movie: "1", .series: "2", .season: "3", .episode: "4", .boxSet: "18"]
            parameters.append(.init(name: "type", value: kinds.compactMap { plexTypes[$0] }.joined(separator: ",")))
        }
        return try await page(path: "/library/sections/\(viewID.rawValue)/all", server: server, query: query, parameters: parameters)
    }

    public func item(withID itemID: MediaServerItemID, on server: MediaServerAuthenticatedServer) async throws -> MediaServerLibraryItem {
        let result = try await container(path: "/library/metadata/\(itemID.rawValue)", server: server, parameters: [.init(name: "includeExtras", value: "1")])
        guard let value = result.metadata?.first, let item = try mapItem(value) else { throw MediaServerError.missingRequiredField("Metadata") }
        return item
    }

    public func children(of parent: MediaServerLibraryItem, on server: MediaServerAuthenticatedServer, query: MediaServerItemQuery) async throws -> MediaServerItemPage {
        try await page(path: "/library/metadata/\(parent.metadata.id.rawValue)/children", server: server, query: query)
    }

    public func resumeItems(on server: MediaServerAuthenticatedServer, query: MediaServerItemQuery) async throws -> MediaServerItemPage {
        let items = try await allMetadata(path: "/hubs/home/continueWatching", server: server)
            .compactMap(mapItem).filter { ($0.metadata.userData?.playbackPositionTicks ?? 0) > 0 }
        return .sliced(items, startIndex: query.startIndex, limit: query.limit)
    }

    public func latestItems(in viewID: MediaServerItemID, on server: MediaServerAuthenticatedServer, limit: Int?) async throws -> [MediaServerLibraryItem] {
        try await page(path: "/library/sections/\(viewID.rawValue)/recentlyAdded", server: server, query: .init(limit: limit)).items
    }

    public func nextUp(on server: MediaServerAuthenticatedServer, seriesID: MediaServerItemID?, startIndex: Int?, limit: Int?) async throws -> MediaServerItemPage {
        let items = try await allMetadata(path: "/library/onDeck", server: server).compactMap(mapItem).filter { item in
            guard let episode = item.episode else { return false }
            return (seriesID == nil || episode.seriesID == seriesID) && (item.metadata.userData?.playbackPositionTicks ?? 0) == 0
        }
        return .sliced(items, startIndex: startIndex, limit: limit)
    }

    public func search(_ searchTerm: String, on server: MediaServerAuthenticatedServer, query: MediaServerItemQuery) async throws -> MediaServerItemPage {
        var values = try await allMetadata(path: "/search", server: server, parameters: [.init(name: "query", value: searchTerm)])
        if query.includeItemTypes?.contains(.boxSet) ?? true {
            values += try await allMetadata(path: "/library/all", server: server, parameters: [.init(name: "type", value: "18"), .init(name: "title", value: searchTerm)])
        }
        var seen = Set<MediaServerItemID>()
        let items = try values.compactMap(mapItem)
            .filter { (query.includeItemTypes?.contains($0.itemKind) ?? true) && seen.insert($0.metadata.id).inserted }
            .sorted { l, r in
                let order = l.metadata.name.localizedStandardCompare(r.metadata.name)
                return query.sortOrder == .ascending ? order == .orderedAscending : order == .orderedDescending
            }
        return .sliced(items, startIndex: query.startIndex, limit: query.limit)
    }

    public func specialFeatures(for itemID: MediaServerItemID, on server: MediaServerAuthenticatedServer) async throws -> [MediaServerLibraryItem] {
        let result = try await container(path: "/library/metadata/\(itemID.rawValue)", server: server, parameters: [.init(name: "includeExtras", value: "1")])
        var extras = result.metadata?.first?.extras?.metadata ?? []
        if let key = result.metadata?.first?.primaryExtraKey, !extras.contains(where: { key == "/library/metadata/" + ($0.ratingKey ?? "") }) {
            extras += try await container(path: key, server: server).metadata ?? []
        }
        return try extras.compactMap(mapItem)
    }

    public func similarItems(to itemID: MediaServerItemID, on server: MediaServerAuthenticatedServer, limit: Int?) async throws -> MediaServerItemPage {
        let items = try (try await container(path: "/library/metadata/\(itemID.rawValue)/related", server: server).hubs ?? [])
            .filter { $0.hubIdentifier?.contains("similar") == true }.flatMap { $0.metadata ?? [] }.compactMap(mapItem)
        return .sliced(items, startIndex: 0, limit: limit)
    }

    public func imageURL(for itemID: MediaServerItemID, type: MediaServerImageType, tag: MediaServerImageTag?, size: MediaServerImageSize?, on server: MediaServerAuthenticatedServer) throws -> URL {
        let path = tag?.rawValue ?? "/library/metadata/\(itemID.rawValue)/thumb"
        if let external = URL(string: path), let scheme = external.scheme {
            guard ["http", "https"].contains(scheme), external.host != nil else { throw MediaServerError.invalidResponse }
            return external
        }
        return try url(path: path, server: server)
    }

    public func playbackInfo(for item: MediaServerLibraryItem, on server: MediaServerAuthenticatedServer) async throws -> MediaServerPlaybackSession {
        guard let metadata = try await container(path: "/library/metadata/\(item.metadata.id.rawValue)", server: server).metadata?.first else {
            throw MediaServerError.invalidResponse
        }
        let sources: [MediaServerMediaSource] = try (metadata.media ?? []).compactMap { media in
            guard let mediaID = media.id, let parts = media.parts, parts.count == 1, let part = parts.first, let key = part.key else { return nil }
            let streams = mapStreams(part.streams ?? [])
            return MediaServerMediaSource(
                id: .init(rawValue: String(mediaID)), displayName: mediaLabel(media), container: media.container, sizeInBytes: part.size, mediaStreams: streams,
                defaultStreamIndexes: .init(
                    video: streams.first { $0.kind == .video }?.index,
                    audio: streams.first { $0.kind == .audio && $0.isDefault }?.index,
                    subtitle: streams.first { $0.kind == .subtitle && $0.isDefault }?.index
                ),
                directPlayURL: try url(path: key, server: server),
                versionedIdentity: .mediaServer(
                    provider: "plex", serverID: server.id.rawValue, itemID: item.metadata.id.rawValue, mediaSourceID: String(mediaID),
                    itemEntityTag: metadata.updatedAt.map(String.init), sizeInBytes: part.size, runTimeTicks: metadata.duration.map { $0 * 10_000 }
                )
            )
        }
        guard !sources.isEmpty else { throw MediaServerError.directPlayUnavailable(item.metadata.id) }
        return .init(id: .init(rawValue: UUID().uuidString), mediaSources: sources)
    }

    public func externalSubtitleURL(for stream: MediaServerMediaStream, on server: MediaServerAuthenticatedServer) throws -> URL {
        guard let path = stream.deliveryURL else { throw MediaServerError.externalSubtitleUnavailable(stream.index) }
        return try url(path: path, server: server)
    }

    public func sendPlayingStarted(_ report: MediaServerPlaybackReport, on server: MediaServerAuthenticatedServer) async throws { try await timeline(report, state: "playing", server: server) }

    public func sendProgress(_ report: MediaServerPlaybackReport, on server: MediaServerAuthenticatedServer) async throws {
        if report.progressEvent == .audioTrackChange || report.progressEvent == .subtitleTrackChange {
            try await persistTrackSelection(report, server: server)
        }
        try await timeline(report, state: report.isPaused ? "paused" : "playing", server: server)
    }

    public func sendStopped(_ report: MediaServerPlaybackReport, on server: MediaServerAuthenticatedServer) async throws { try await timeline(report, state: "stopped", server: server) }

    private func persistTrackSelection(_ report: MediaServerPlaybackReport, server: MediaServerAuthenticatedServer) async throws {
        let result = try await container(path: "/library/metadata/\(report.itemID.rawValue)", server: server)
        guard let part = result.metadata?.first?.media?.first(where: { $0.id.map(String.init) == report.mediaSourceID.rawValue })?.parts?.first,
              let partID = part.id else { throw MediaServerError.invalidResponse }
        let parameter: URLQueryItem
        switch report.progressEvent {
        case .audioTrackChange:
            guard let index = report.audioStreamIndex, let id = part.streams?.first(where: { $0.streamType == 2 && $0.index == index })?.id else { return }
            parameter = .init(name: "audioStreamID", value: String(id))
        case .subtitleTrackChange:
            let index = report.subtitleStreamIndex ?? -1
            if index < 0 {
                parameter = .init(name: "subtitleStreamID", value: "0")
            } else {
                guard let id = part.streams?.first(where: { $0.streamType == 3 && ($0.index ?? $0.id) == index })?.id else { return }
                parameter = .init(name: "subtitleStreamID", value: String(id))
            }
        default: return
        }
        _ = try await data(path: "/library/parts/\(partID)", server: server, parameters: [parameter, .init(name: "allParts", value: "1")], method: "PUT")
    }

    private func timeline(_ report: MediaServerPlaybackReport, state: String, server: MediaServerAuthenticatedServer) async throws {
        let duration = if let ticks = report.durationTicks { ticks / 10_000 } else { (try await item(withID: report.itemID, on: server).metadata.runTimeTicks ?? 0) / 10_000 }
        let timeMs = String(report.positionTicks / 10_000)
        _ = try await data(path: "/:/timeline", server: server, parameters: [
            .init(name: "ratingKey", value: report.itemID.rawValue), .init(name: "key", value: "/library/metadata/\(report.itemID.rawValue)"),
            .init(name: "duration", value: String(duration)), .init(name: "state", value: state),
            .init(name: "time", value: timeMs), .init(name: "playbackTime", value: timeMs), .init(name: "session", value: report.playSessionID.rawValue)
        ])
    }

    private func allMetadata(path: String, server: MediaServerAuthenticatedServer, parameters: [URLQueryItem] = []) async throws -> [PlexMetadata] {
        var values: [PlexMetadata] = []
        var offset = 0
        while true {
            try Task.checkCancellation()
            let result = try await container(path: path, server: server, parameters: parameters + [
                .init(name: "X-Plex-Container-Start", value: String(offset)), .init(name: "X-Plex-Container-Size", value: "200")
            ])
            if let actualOffset = result.offset, actualOffset != offset { throw MediaServerError.invalidResponse }
            values += result.metadata ?? []
            let count = result.size ?? ((result.metadata?.count ?? 0) + (result.directories?.count ?? 0))
            offset += count
            guard count > 0, let total = result.totalSize, offset < total else { return values }
        }
    }

    private func page(path: String, server: MediaServerAuthenticatedServer, query: MediaServerItemQuery, parameters: [URLQueryItem] = []) async throws -> MediaServerItemPage {
        let result = try await container(path: path, server: server, parameters: parameters + [
            .init(name: "X-Plex-Container-Start", value: String(query.startIndex ?? 0)),
            .init(name: "X-Plex-Container-Size", value: String(query.limit ?? 200))
        ])
        let items = try (result.metadata ?? []).compactMap(mapItem)
        return .init(items: items, totalRecordCount: result.totalSize ?? result.size ?? items.count)
    }

    private func sortParameters(_ query: MediaServerItemQuery) -> [URLQueryItem] {
        let suffix = query.sortOrder == .descending ? ":desc" : ":asc"
        let plexSortKeys: [MediaServerItemSort: String] = [
            .sortName: "titleSort", .indexNumber: "index", .dateCreated: "addedAt", .datePlayed: "lastViewedAt",
            .premiereDate: "originallyAvailableAt", .communityRating: "rating", .runtime: "duration", .random: "random"
        ]
        let fields = query.sortBy.compactMap { plexSortKeys[$0].map { $0 + suffix } }
        return [.init(name: "sort", value: fields.joined(separator: ","))]
    }

    private func container(path: String, server: MediaServerAuthenticatedServer, parameters: [URLQueryItem] = []) async throws -> PlexContainer {
        try JSONDecoder().decode(PlexEnvelope.self, from: await data(path: path, server: server, parameters: parameters)).mediaContainer
    }

    private func data(path: String, server: MediaServerAuthenticatedServer, parameters: [URLQueryItem], method: String = "GET") async throws -> Data {
        var req = URLRequest(url: try url(path: path, server: server, parameters: parameters))
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(clientIdentity.deviceID, forHTTPHeaderField: "X-Plex-Client-Identifier")
        req.setValue(clientIdentity.name, forHTTPHeaderField: "X-Plex-Product")
        req.setValue(clientIdentity.version, forHTTPHeaderField: "X-Plex-Version")
        return try await session.mediaServerData(for: req)
    }

    private func url(path: String, server: MediaServerAuthenticatedServer, parameters: [URLQueryItem] = []) throws -> URL {
        guard var components = URLComponents(url: server.baseAddress, resolvingAgainstBaseURL: false),
              ["http", "https"].contains(components.scheme?.lowercased() ?? ""), components.host != nil,
              let relative = URLComponents(string: path), relative.host == nil, relative.scheme == nil else {
            throw MediaServerError.invalidBaseAddress
        }
        let joined = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/" + relative.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.path = joined.hasPrefix("/") ? joined : "/" + joined
        components.queryItems = (relative.queryItems ?? []) + parameters + [.init(name: "X-Plex-Token", value: server.accessToken)]
        guard let url = components.url else { throw MediaServerError.invalidBaseAddress }
        return url
    }

    private func mapItem(_ value: PlexMetadata) throws -> MediaServerLibraryItem? {
        guard let type = value.type, ["movie", "show", "season", "episode", "collection", "clip"].contains(type) else { return nil }
        guard let id = value.ratingKey, let name = value.title else { throw MediaServerError.missingRequiredField("ratingKey/title") }
        let sources = (value.media ?? []).compactMap { media -> MediaServerMediaSourceDescription? in
            guard let mid = media.id else { return nil }
            return .init(id: .init(rawValue: String(mid)), displayName: mediaLabel(media), container: media.container,
                         sizeInBytes: media.parts?.first?.size, bitrate: media.bitrate.map { $0 * 1000 },
                         mediaStreams: mapStreams(media.parts?.first?.streams ?? []))
        }
        let metadata = MediaServerItemMetadata(
            id: .init(rawValue: id), name: name,
            imageTags: .init(
                primary: value.thumb.map(MediaServerImageTag.init(rawValue:)),
                logo: value.images?.first { $0.type == "clearLogo" }.map { .init(rawValue: $0.url) },
                thumb: value.thumb.map(MediaServerImageTag.init(rawValue:)),
                backdrops: value.art.map { [.init(rawValue: $0)] } ?? []
            ),
            overview: value.summary, runTimeTicks: value.duration.map { $0 * 10_000 },
            userData: .init(playbackPositionTicks: (value.viewOffset ?? 0) * 10_000, played: (value.viewCount ?? 0) > 0,
                            unplayedItemCount: value.leafCount.map { max(0, $0 - (value.viewedLeafCount ?? 0)) }),
            entityTag: value.updatedAt.map(String.init), sizeInBytes: value.media?.first?.parts?.first?.size,
            productionYear: value.year, officialRating: value.contentRating, communityRating: value.rating,
            genres: (value.genres ?? []).compactMap(\.tag), studios: value.studio.map { [.init(name: $0)] } ?? [],
            people: (value.roles ?? []).compactMap { p in
                p.tag.map { .init(id: p.id.map { .init(rawValue: String($0)) }, name: $0, role: p.role, type: "Actor", primaryImageTag: p.thumb.map(MediaServerImageTag.init(rawValue:))) }
            },
            productionLocations: (value.countries ?? []).compactMap(\.tag), mediaSources: sources
        )
        switch type {
        case "movie", "clip": return .movie(.init(metadata: metadata))
        case "show": return .series(.init(metadata: metadata))
        case "season":
            guard let parent = value.parentRatingKey else { throw MediaServerError.missingRequiredField("parentRatingKey") }
            return .season(.init(metadata: metadata, seriesID: .init(rawValue: parent), indexNumber: value.index))
        case "episode":
            guard let series = value.grandparentRatingKey else { throw MediaServerError.missingRequiredField("grandparentRatingKey") }
            return .episode(.init(
                metadata: metadata, seriesID: .init(rawValue: series),
                seasonID: value.parentRatingKey.map(MediaServerItemID.init(rawValue:)),
                seasonNumber: value.parentIndex, episodeNumber: value.index
            ))
        case "collection": return .boxSet(.init(metadata: metadata))
        default: return nil
        }
    }

    private func mediaLabel(_ media: PlexMedia) -> String {
        [media.videoResolution.map { Int($0) == nil ? $0.uppercased() : "\($0)p" }, media.videoCodec?.uppercased(), media.container?.uppercased()].compactMap { $0 }.joined(separator: " · ")
    }

    private func mapStreams(_ streams: [PlexStream]) -> [MediaServerMediaStream] {
        streams.compactMap { stream in
            let streamKinds: [Int: MediaServerMediaStreamKind] = [1: .video, 2: .audio, 3: .subtitle]
            guard let kind = stream.streamType.flatMap({ streamKinds[$0] }) else { return nil }
            guard let index = stream.index ?? (stream.key != nil ? stream.id : nil) else { return nil }
            let isDefault = stream.selected == true || (stream.streamType != 3 && stream.default == true && !streams.contains { $0.streamType == stream.streamType && $0.selected == true })
            return .init(
                index: index, kind: kind, codec: stream.codec, language: stream.languageCode, displayLanguage: stream.language,
                displayTitle: stream.displayTitle, channels: stream.channels, width: stream.width, height: stream.height,
                bitRate: stream.bitrate.map { $0 * 1000 }, isDefault: isDefault, isForced: stream.forced == true,
                isExternal: stream.key != nil, deliveryURL: stream.key
            )
        }
    }
}

private struct PlexEnvelope: Decodable {
    let mediaContainer: PlexContainer
    enum CodingKeys: String, CodingKey { case mediaContainer = "MediaContainer" }
}

private struct PlexContainer: Decodable {
    let machineIdentifier, friendlyName: String?
    let size, totalSize, offset: Int?
    let directories: [PlexDirectory]?
    let metadata: [PlexMetadata]?
    let hubs: [PlexHub]?
    enum CodingKeys: String, CodingKey {
        case machineIdentifier, friendlyName, size, totalSize, offset
        case directories = "Directory", metadata = "Metadata", hubs = "Hub"
    }
}

private struct PlexDirectory: Decodable { let key, title, type: String? }
private struct PlexHub: Decodable {
    let hubIdentifier: String?; let metadata: [PlexMetadata]?
    enum CodingKeys: String, CodingKey { case hubIdentifier, metadata = "Metadata" }
}
private struct PlexExtras: Decodable {
    let metadata: [PlexMetadata]?
    enum CodingKeys: String, CodingKey { case metadata = "Metadata" }
}
private struct PlexTag: Decodable { let id: Int?; let tag, role, thumb: String? }
private struct PlexImage: Decodable { let type, url: String }

private struct PlexMetadata: Decodable {
    let ratingKey, type, title, parentRatingKey, grandparentRatingKey, summary, thumb, art, contentRating, studio, primaryExtraKey: String?
    let parentIndex, index, viewCount, leafCount, viewedLeafCount, year: Int?
    let duration, viewOffset, updatedAt: Int64?
    let rating: Double?
    let genres, countries, roles: [PlexTag]?
    let media: [PlexMedia]?
    let extras: PlexExtras?
    let images: [PlexImage]?
    enum CodingKeys: String, CodingKey {
        case ratingKey, type, title, parentRatingKey, grandparentRatingKey, parentIndex, index
        case summary, thumb, art, duration, viewOffset, viewCount, leafCount, viewedLeafCount
        case updatedAt, year, rating, contentRating, studio, primaryExtraKey
        case genres = "Genre", countries = "Country", roles = "Role", media = "Media", extras = "Extras", images = "Image"
    }
}

private struct PlexMedia: Decodable {
    let id, bitrate: Int?; let container, videoCodec, videoResolution: String?; let parts: [PlexPart]?
    enum CodingKeys: String, CodingKey { case id, container, bitrate, videoCodec, videoResolution, parts = "Part" }
}

private struct PlexPart: Decodable {
    let id: Int?; let key: String?; let size: Int64?; let streams: [PlexStream]?
    enum CodingKeys: String, CodingKey { case id, key, size, streams = "Stream" }
}

private struct PlexStream: Decodable {
    let id, index, streamType, channels, width, height, bitrate: Int?
    let codec, language, languageCode, displayTitle, key: String?
    let selected, `default`, forced: Bool?
}
