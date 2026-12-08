import Foundation
import MediaSource

public struct MediaServerTaggedID<Tag>: RawRepresentable, Codable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

public enum MediaServerServerIDTag: Sendable {}
public enum MediaServerUserIDTag: Sendable {}
public enum MediaServerItemIDTag: Sendable {}
public enum MediaServerMediaSourceIDTag: Sendable {}
public enum MediaServerPlaySessionIDTag: Sendable {}
public enum MediaServerImageTagTag: Sendable {}

public typealias MediaServerServerID = MediaServerTaggedID<MediaServerServerIDTag>
public typealias MediaServerUserID = MediaServerTaggedID<MediaServerUserIDTag>
public typealias MediaServerItemID = MediaServerTaggedID<MediaServerItemIDTag>
public typealias MediaServerMediaSourceID = MediaServerTaggedID<MediaServerMediaSourceIDTag>
public typealias MediaServerPlaySessionID = MediaServerTaggedID<MediaServerPlaySessionIDTag>
public typealias MediaServerImageTag = MediaServerTaggedID<MediaServerImageTagTag>

public struct MediaServerClientIdentity: Equatable, Hashable, Sendable {
    public let name, version, deviceName, deviceID: String
    public init(name: String, version: String, deviceName: String, deviceID: String) {
        self.name = name; self.version = version; self.deviceName = deviceName; self.deviceID = deviceID
    }
}

public struct MediaServerAuthenticatedServer: Equatable, Hashable, Sendable {
    public let kind: MediaServerKind
    public let id: MediaServerServerID
    public let name: String
    public let baseAddress: URL
    public let accessToken: String
    public let userID: MediaServerUserID

    public init(
        kind: MediaServerKind = .emby, id: MediaServerServerID, name: String,
        baseAddress: URL, accessToken: String, userID: MediaServerUserID
    ) {
        self.kind = kind; self.id = id; self.name = name
        self.baseAddress = baseAddress; self.accessToken = accessToken; self.userID = userID
    }
}

public struct EmbyPublicSystemInfo: Codable, Equatable, Hashable, Sendable {
    public let id: MediaServerServerID
    public let serverName, version: String
    public let localAddresses, remoteAddresses: [String]

    public init(id: MediaServerServerID, serverName: String, version: String, localAddresses: [String], remoteAddresses: [String]) {
        self.id = id; self.serverName = serverName; self.version = version
        self.localAddresses = localAddresses; self.remoteAddresses = remoteAddresses
    }

    public init(from decoder: any Decoder) throws {
        let v = try decoder.container(keyedBy: CodingKeys.self)
        id = try v.decode(MediaServerServerID.self, forKey: .id)
        serverName = try v.decode(String.self, forKey: .serverName)
        version = try v.decode(String.self, forKey: .version)
        localAddresses = try v.decodeIfPresent([String].self, forKey: .localAddresses) ?? []
        remoteAddresses = try v.decodeIfPresent([String].self, forKey: .remoteAddresses) ?? []
    }

    private enum CodingKeys: String, CodingKey {
        case id = "Id", serverName = "ServerName", version = "Version"
        case localAddresses = "LocalAddresses", remoteAddresses = "RemoteAddresses"
    }
}

public struct EmbyPublicUser: Codable, Equatable, Hashable, Sendable {
    public let id: MediaServerUserID
    public let name: String
    public let serverID: MediaServerServerID
    public let hasPassword, hasConfiguredPassword: Bool

    public init(id: MediaServerUserID, name: String, serverID: MediaServerServerID, hasPassword: Bool, hasConfiguredPassword: Bool) {
        self.id = id; self.name = name; self.serverID = serverID
        self.hasPassword = hasPassword; self.hasConfiguredPassword = hasConfiguredPassword
    }

    private enum CodingKeys: String, CodingKey {
        case id = "Id", name = "Name", serverID = "ServerId"
        case hasPassword = "HasPassword", hasConfiguredPassword = "HasConfiguredPassword"
    }
}

public struct MediaServerImageTags: Equatable, Hashable, Sendable {
    public let primary, logo, thumb: MediaServerImageTag?
    public let backdrops: [MediaServerImageTag]

    public init(primary: MediaServerImageTag? = nil, logo: MediaServerImageTag? = nil, thumb: MediaServerImageTag? = nil, backdrops: [MediaServerImageTag] = []) {
        self.primary = primary; self.logo = logo; self.thumb = thumb; self.backdrops = backdrops
    }
}

public struct MediaServerUserData: Equatable, Hashable, Sendable {
    public let playbackPositionTicks: Int64
    public let played: Bool
    public let unplayedItemCount: Int?

    public init(playbackPositionTicks: Int64, played: Bool, unplayedItemCount: Int?) {
        self.playbackPositionTicks = playbackPositionTicks; self.played = played; self.unplayedItemCount = unplayedItemCount
    }
}

public struct MediaServerStudio: Equatable, Hashable, Sendable {
    public let name: String
    public init(name: String) { self.name = name }
}

public struct MediaServerPerson: Equatable, Hashable, Sendable, Identifiable {
    public let id: MediaServerItemID?
    public let name: String
    public let role, type: String?
    public let primaryImageTag: MediaServerImageTag?

    public init(id: MediaServerItemID?, name: String, role: String?, type: String?, primaryImageTag: MediaServerImageTag?) {
        self.id = id; self.name = name; self.role = role; self.type = type; self.primaryImageTag = primaryImageTag
    }
}

public struct MediaServerMediaSourceDescription: Equatable, Hashable, Sendable, Identifiable {
    public let id: MediaServerMediaSourceID
    public let displayName: String
    public let container: String?
    public let sizeInBytes: Int64?
    public let bitrate: Int?
    public let mediaStreams: [MediaServerMediaStream]

    public init(
        id: MediaServerMediaSourceID, displayName: String, container: String?,
        sizeInBytes: Int64? = nil, bitrate: Int? = nil, mediaStreams: [MediaServerMediaStream]
    ) {
        self.id = id; self.displayName = displayName; self.container = container
        self.sizeInBytes = sizeInBytes; self.bitrate = bitrate; self.mediaStreams = mediaStreams
    }
}

public struct MediaServerItemMetadata: Equatable, Hashable, Sendable {
    public let id: MediaServerItemID
    public let name: String
    public let imageTags: MediaServerImageTags
    public let overview, entityTag, officialRating: String?
    public let runTimeTicks, sizeInBytes: Int64?
    public let userData: MediaServerUserData?
    public let productionYear: Int?
    public let communityRating: Double?
    public let genres, productionLocations: [String]
    public let studios: [MediaServerStudio]
    public let people: [MediaServerPerson]
    public let mediaSources: [MediaServerMediaSourceDescription]

    public init(
        id: MediaServerItemID, name: String, imageTags: MediaServerImageTags, overview: String?,
        runTimeTicks: Int64?, userData: MediaServerUserData?, entityTag: String?, sizeInBytes: Int64?,
        productionYear: Int? = nil, officialRating: String? = nil, communityRating: Double? = nil,
        genres: [String] = [], studios: [MediaServerStudio] = [], people: [MediaServerPerson] = [],
        productionLocations: [String] = [], mediaSources: [MediaServerMediaSourceDescription] = []
    ) {
        self.id = id; self.name = name; self.imageTags = imageTags; self.overview = overview
        self.runTimeTicks = runTimeTicks; self.userData = userData; self.entityTag = entityTag
        self.sizeInBytes = sizeInBytes; self.productionYear = productionYear; self.officialRating = officialRating
        self.communityRating = communityRating; self.genres = genres; self.studios = studios
        self.people = people; self.productionLocations = productionLocations; self.mediaSources = mediaSources
    }
}

public struct MediaServerMovie: Equatable, Hashable, Sendable {
    public let metadata: MediaServerItemMetadata
    public init(metadata: MediaServerItemMetadata) { self.metadata = metadata }
}

public struct MediaServerSeries: Equatable, Hashable, Sendable {
    public let metadata: MediaServerItemMetadata
    public init(metadata: MediaServerItemMetadata) { self.metadata = metadata }
}

public struct MediaServerSeason: Equatable, Hashable, Sendable {
    public let metadata: MediaServerItemMetadata
    public let seriesID: MediaServerItemID
    public let indexNumber: Int?
    public init(metadata: MediaServerItemMetadata, seriesID: MediaServerItemID, indexNumber: Int?) {
        self.metadata = metadata; self.seriesID = seriesID; self.indexNumber = indexNumber
    }
}

public struct MediaServerEpisode: Equatable, Hashable, Sendable {
    public let metadata: MediaServerItemMetadata
    public let seriesID: MediaServerItemID
    public let seasonID: MediaServerItemID?
    public let seasonNumber, episodeNumber: Int?
    public init(metadata: MediaServerItemMetadata, seriesID: MediaServerItemID, seasonID: MediaServerItemID?, seasonNumber: Int?, episodeNumber: Int?) {
        self.metadata = metadata; self.seriesID = seriesID; self.seasonID = seasonID
        self.seasonNumber = seasonNumber; self.episodeNumber = episodeNumber
    }
}

public struct MediaServerBoxSet: Equatable, Hashable, Sendable {
    public let metadata: MediaServerItemMetadata
    public init(metadata: MediaServerItemMetadata) { self.metadata = metadata }
}

public enum MediaServerLibraryItem: Equatable, Hashable, Sendable {
    case movie(MediaServerMovie)
    case series(MediaServerSeries)
    case season(MediaServerSeason)
    case episode(MediaServerEpisode)
    case boxSet(MediaServerBoxSet)

    public var metadata: MediaServerItemMetadata {
        switch self {
        case .movie(let i): i.metadata
        case .series(let i): i.metadata
        case .season(let i): i.metadata
        case .episode(let i): i.metadata
        case .boxSet(let i): i.metadata
        }
    }

    public var isPlayable: Bool {
        switch self {
        case .movie, .episode: true
        case .series, .season, .boxSet: false
        }
    }

    public var season: MediaServerSeason? { if case .season(let s) = self { s } else { nil } }
    public var episode: MediaServerEpisode? { if case .episode(let e) = self { e } else { nil } }

    var itemKind: MediaServerItemKind {
        switch self {
        case .movie: .movie
        case .series: .series
        case .season: .season
        case .episode: .episode
        case .boxSet: .boxSet
        }
    }

    var evidenceKindName: String {
        switch self {
        case .movie: "movie"
        case .series: "series"
        case .season: "season"
        case .episode: "episode"
        case .boxSet: "boxSet"
        }
    }
}

public struct MediaServerLibraryView: Equatable, Hashable, Sendable {
    public let id: MediaServerItemID
    public let name: String
    public let collectionType: String?
    public let imageTags: MediaServerImageTags

    public init(id: MediaServerItemID, name: String, collectionType: String?, imageTags: MediaServerImageTags) {
        self.id = id; self.name = name; self.collectionType = collectionType; self.imageTags = imageTags
    }

    public var topLevelItemKinds: [MediaServerItemKind] {
        switch collectionType?.lowercased() {
        case "tvshows": [.series]
        case "movies": [.movie, .boxSet]
        default: [.movie, .series, .boxSet]
        }
    }
}

public struct MediaServerItemPage: Equatable, Hashable, Sendable {
    public let items: [MediaServerLibraryItem]
    public let totalRecordCount: Int
    public init(items: [MediaServerLibraryItem], totalRecordCount: Int) { self.items = items; self.totalRecordCount = totalRecordCount }

    static func sliced(_ items: [MediaServerLibraryItem], startIndex: Int?, limit: Int?) -> Self {
        let start = min(max(0, startIndex ?? 0), items.count)
        return Self(items: Array(items.dropFirst(start).prefix(limit ?? items.count)), totalRecordCount: items.count)
    }
}

public enum MediaServerItemSort: String, Codable, CaseIterable, Sendable {
    case sortName = "SortName", indexNumber = "IndexNumber", dateCreated = "DateCreated", datePlayed = "DatePlayed"
    case premiereDate = "PremiereDate", communityRating = "CommunityRating", runtime = "Runtime", random = "Random"
}

public enum MediaServerSortOrder: String, Codable, Sendable { case ascending = "Ascending", descending = "Descending" }

public enum MediaServerItemKind: String, Codable, CaseIterable, Sendable {
    case movie = "Movie", series = "Series", season = "Season", episode = "Episode", boxSet = "BoxSet"
}

public struct MediaServerItemQuery: Equatable, Hashable, Sendable {
    public let sortBy: [MediaServerItemSort]
    public let sortOrder: MediaServerSortOrder
    public let startIndex, limit: Int?
    public let includeItemTypes: [MediaServerItemKind]?
    public let recursive: Bool

    public init(
        sortBy: [MediaServerItemSort] = [.sortName], sortOrder: MediaServerSortOrder = .ascending,
        startIndex: Int? = nil, limit: Int? = nil, includeItemTypes: [MediaServerItemKind]? = nil, recursive: Bool = true
    ) {
        self.sortBy = sortBy; self.sortOrder = sortOrder; self.startIndex = startIndex
        self.limit = limit; self.includeItemTypes = includeItemTypes; self.recursive = recursive
    }
}

public enum MediaServerImageType: String, Codable, Sendable {
    case primary = "Primary", backdrop = "Backdrop", logo = "Logo", thumb = "Thumb"
}

public struct MediaServerImageSize: Equatable, Hashable, Sendable {
    public let maxWidth, maxHeight: Int?
    private init(maxWidth: Int?, maxHeight: Int?) { self.maxWidth = maxWidth; self.maxHeight = maxHeight }

    public static func width(_ value: Int) throws -> Self {
        guard value > 0 else { throw MediaServerError.invalidImageSize }
        return Self(maxWidth: value, maxHeight: nil)
    }

    public static func height(_ value: Int) throws -> Self {
        guard value > 0 else { throw MediaServerError.invalidImageSize }
        return Self(maxWidth: nil, maxHeight: value)
    }

    public static func fitting(maxWidth: Int, maxHeight: Int) throws -> Self {
        guard maxWidth > 0, maxHeight > 0 else { throw MediaServerError.invalidImageSize }
        return Self(maxWidth: maxWidth, maxHeight: maxHeight)
    }
}

public enum MediaServerMediaStreamKind: String, Codable, Sendable {
    case video = "Video", audio = "Audio", subtitle = "Subtitle", unknown = "Unknown"
}

public struct MediaServerMediaStream: Equatable, Hashable, Sendable {
    public let index: Int
    public let playbackIndex, channels, width, height, bitRate, bitDepth, sampleRate: Int?
    public let kind: MediaServerMediaStreamKind
    public let codec, language, displayLanguage, displayTitle, channelLayout, videoRange: String?
    public let extendedVideoType, extendedVideoSubTypeDescription, profile, aspectRatio, pixelFormat, title, deliveryURL: String?
    public let averageFrameRate: Double?
    public let isDefault, isForced, isExternal, isHearingImpaired: Bool

    public init(
        index: Int, playbackIndex: Int? = nil, kind: MediaServerMediaStreamKind, codec: String?, language: String?,
        displayLanguage: String? = nil, displayTitle: String?, channels: Int?, channelLayout: String? = nil,
        width: Int? = nil, height: Int? = nil, videoRange: String? = nil, extendedVideoType: String? = nil,
        extendedVideoSubTypeDescription: String? = nil, bitRate: Int? = nil, bitDepth: Int? = nil, sampleRate: Int? = nil,
        profile: String? = nil, averageFrameRate: Double? = nil, aspectRatio: String? = nil, pixelFormat: String? = nil,
        title: String? = nil, isDefault: Bool, isForced: Bool, isExternal: Bool, isHearingImpaired: Bool = false, deliveryURL: String?
    ) {
        self.index = index; self.playbackIndex = isExternal ? nil : (playbackIndex ?? index); self.kind = kind
        self.codec = codec; self.language = language; self.displayLanguage = displayLanguage; self.displayTitle = displayTitle
        self.channels = channels; self.channelLayout = channelLayout; self.width = width; self.height = height
        self.videoRange = videoRange; self.extendedVideoType = extendedVideoType
        self.extendedVideoSubTypeDescription = extendedVideoSubTypeDescription; self.bitRate = bitRate
        self.bitDepth = bitDepth; self.sampleRate = sampleRate; self.profile = profile
        self.averageFrameRate = averageFrameRate; self.aspectRatio = aspectRatio; self.pixelFormat = pixelFormat
        self.title = title; self.isDefault = isDefault; self.isForced = isForced; self.isExternal = isExternal
        self.isHearingImpaired = isHearingImpaired; self.deliveryURL = deliveryURL
    }
}

public struct MediaServerDefaultStreamIndexes: Equatable, Hashable, Sendable {
    public let video, audio, subtitle: Int?
    public init(video: Int?, audio: Int?, subtitle: Int?) { self.video = video; self.audio = audio; self.subtitle = subtitle }
}

public struct MediaServerMediaSource: Equatable, Hashable, Sendable, Identifiable {
    public let id: MediaServerMediaSourceID
    public let displayName: String
    public let container: String?
    public let sizeInBytes: Int64?
    public let mediaStreams: [MediaServerMediaStream]
    public let defaultStreamIndexes: MediaServerDefaultStreamIndexes
    public let directPlayURL: URL
    public let versionedIdentity: VersionedMediaIdentity?

    public init(
        id: MediaServerMediaSourceID, displayName: String, container: String?, sizeInBytes: Int64?,
        mediaStreams: [MediaServerMediaStream], defaultStreamIndexes: MediaServerDefaultStreamIndexes,
        directPlayURL: URL, versionedIdentity: VersionedMediaIdentity?
    ) {
        self.id = id; self.displayName = displayName; self.container = container; self.sizeInBytes = sizeInBytes
        self.mediaStreams = mediaStreams; self.defaultStreamIndexes = defaultStreamIndexes
        self.directPlayURL = directPlayURL; self.versionedIdentity = versionedIdentity
    }
}

public struct MediaServerPlaybackSession: Equatable, Hashable, Sendable {
    public let id: MediaServerPlaySessionID
    public let mediaSources: [MediaServerMediaSource]
    public init(id: MediaServerPlaySessionID, mediaSources: [MediaServerMediaSource]) { self.id = id; self.mediaSources = mediaSources }
}

public struct MediaServerPlaybackReport: Equatable, Hashable, Sendable {
    public enum ProgressEvent: String, Encodable, Sendable {
        case timeUpdate = "TimeUpdate", pause = "Pause", unpause = "Unpause"
        case audioTrackChange = "AudioTrackChange", subtitleTrackChange = "SubtitleTrackChange"
    }

    public let itemID: MediaServerItemID
    public let mediaSourceID: MediaServerMediaSourceID
    public let playSessionID: MediaServerPlaySessionID
    public let positionTicks: Int64
    public let durationTicks: Int64?
    public let audioStreamIndex, subtitleStreamIndex: Int?
    public let isPaused: Bool
    public let progressEvent: ProgressEvent?

    public init(
        itemID: MediaServerItemID, mediaSourceID: MediaServerMediaSourceID, playSessionID: MediaServerPlaySessionID,
        positionTicks: Int64, durationTicks: Int64? = nil, audioStreamIndex: Int? = nil,
        subtitleStreamIndex: Int? = nil, isPaused: Bool = false, progressEvent: ProgressEvent? = nil
    ) {
        self.itemID = itemID; self.mediaSourceID = mediaSourceID; self.playSessionID = playSessionID
        self.positionTicks = positionTicks; self.durationTicks = durationTicks; self.audioStreamIndex = audioStreamIndex
        self.subtitleStreamIndex = subtitleStreamIndex; self.isPaused = isPaused; self.progressEvent = progressEvent
    }
}

public enum MediaServerError: Error, Equatable, Sendable {
    case invalidBaseAddress, invalidImageSize, invalidResponse, notAuthenticated
    case httpStatus(Int), missingRequiredField(String), childrenUnavailable(MediaServerItemID)
    case directPlayUnavailable(MediaServerItemID), externalSubtitleUnavailable(Int)
    case mediaSourceUnavailable(MediaServerItemID, MediaServerMediaSourceID)
}

extension MediaServerError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidBaseAddress: "The media server address is invalid."
        case .invalidImageSize: "The requested media image size is invalid."
        case .invalidResponse: "The media server returned an invalid response."
        case .httpStatus(let s): "The media server returned HTTP status \(s)."
        case .missingRequiredField(let f): "The media response is missing \(f)."
        case .childrenUnavailable: "The requested media collection is unavailable."
        case .directPlayUnavailable: "The server did not provide a direct-play media source."
        case .externalSubtitleUnavailable(let i): "The server did not provide external subtitle track \(i)."
        case .mediaSourceUnavailable: "The selected media media source is unavailable."
        case .notAuthenticated: "Sign in to the media server before playing this item."
        }
    }
}
