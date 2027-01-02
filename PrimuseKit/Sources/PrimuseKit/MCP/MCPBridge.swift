#if os(macOS)
import Foundation

// MARK: - Search & Fetch DTOs

public enum MCPEntityKind: String, Codable, CaseIterable, Hashable, Sendable {
    case song
    case album
    case artist
    case playlist
    case book
    case podcast
    case radio
    case folder
}

public enum MCPResponseFormat: String, Codable, Hashable, Sendable {
    case concise
    case detailed
}

public enum MCPSearchSort: String, Codable, Hashable, Sendable {
    case relevance
    case title
    case dateAddedDesc = "date_added_desc"
    case yearDesc = "year_desc"
    case durationDesc = "duration_desc"
}

public struct MCPSearchFilters: Codable, Equatable, Sendable {
    public var sourceID: String?
    public var genre: String?
    public var artist: String?
    public var format: String?
    public var minSampleRateHz: Int?
    public var downloadedOnly: Bool?
    public var likedOnly: Bool?
    public var unplayedOnly: Bool?
    public var parentPath: String?

    enum CodingKeys: String, CodingKey {
        case sourceID = "source_id"
        case genre
        case artist
        case format
        case minSampleRateHz = "min_sample_rate_hz"
        case downloadedOnly = "downloaded_only"
        case likedOnly = "liked_only"
        case unplayedOnly = "unplayed_only"
        case parentPath = "parent_path"
    }

    public init(
        sourceID: String? = nil,
        genre: String? = nil,
        artist: String? = nil,
        format: String? = nil,
        minSampleRateHz: Int? = nil,
        downloadedOnly: Bool? = nil,
        likedOnly: Bool? = nil,
        unplayedOnly: Bool? = nil,
        parentPath: String? = nil
    ) {
        self.sourceID = sourceID
        self.genre = genre
        self.artist = artist
        self.format = format
        self.minSampleRateHz = minSampleRateHz
        self.downloadedOnly = downloadedOnly
        self.likedOnly = likedOnly
        self.unplayedOnly = unplayedOnly
        self.parentPath = parentPath
    }
}

public struct MCPSearchRequest: Codable, Equatable, Sendable {
    public var kind: MCPEntityKind
    public var query: String?
    public var searchLyrics: Bool
    public var filters: MCPSearchFilters?
    public var sort: MCPSearchSort?
    public var responseFormat: MCPResponseFormat
    public var limit: Int
    public var offset: Int
    public var access: MCPAccessScope

    public init(
        kind: MCPEntityKind,
        query: String? = nil,
        searchLyrics: Bool = false,
        filters: MCPSearchFilters? = nil,
        sort: MCPSearchSort? = nil,
        responseFormat: MCPResponseFormat = .concise,
        limit: Int = MCPBounds.defaultPageLimit,
        offset: Int = 0,
        access: MCPAccessScope = .none
    ) {
        self.kind = kind
        self.query = query
        self.searchLyrics = searchLyrics
        self.filters = filters
        self.sort = sort
        self.responseFormat = responseFormat
        self.limit = MCPBounds.clampedLimit(limit)
        self.offset = max(0, offset)
        self.access = access
    }

    /// Throws, naming the option, when this search asks for something `access` does not cover.
    public func authorizeOptions() throws {
        if searchLyrics { try access.authorize([.lyrics], subject: "search_lyrics=true") }
        if filters?.unplayedOnly == true { try access.authorize([.history], subject: "filters.unplayed_only") }
        if kind == .folder { try access.authorize([.folders], subject: "kind='folder'") }
        if filters?.parentPath != nil { try access.authorize([.folders], subject: "filters.parent_path") }
    }
}

public struct MCPSearchItem: Codable, Equatable, Sendable {
    public var id: String
    public var uri: String
    public var kind: MCPEntityKind
    public var title: String
    public var subtitle: String?
    public var durationSeconds: Double?
    public var audioBadge: String?
    public var extra: [String: MCPJSONValue]?

    enum CodingKeys: String, CodingKey {
        case id, uri, kind, title, subtitle
        case durationSeconds = "duration_seconds"
        case audioBadge = "audio_badge"
        case extra
    }

    public init(
        id: String,
        kind: MCPEntityKind,
        title: String,
        subtitle: String? = nil,
        durationSeconds: Double? = nil,
        audioBadge: String? = nil,
        extra: [String: MCPJSONValue]? = nil
    ) {
        self.id = id
        self.uri = "primuse://\(kind.rawValue)/\(id)"
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.durationSeconds = durationSeconds
        self.audioBadge = audioBadge
        self.extra = extra
    }
}

public struct MCPFacetCount: Codable, Equatable, Sendable {
    public var value: String
    public var count: Int

    public init(value: String, count: Int) {
        self.value = value
        self.count = count
    }
}

public struct MCPFacetSummary: Codable, Equatable, Sendable {
    public var formats: [MCPFacetCount]
    public var genres: [MCPFacetCount]
    public var sources: [MCPFacetCount]

    public init(
        formats: [MCPFacetCount] = [],
        genres: [MCPFacetCount] = [],
        sources: [MCPFacetCount] = []
    ) {
        self.formats = formats
        self.genres = genres
        self.sources = sources
    }
}

public struct MCPSearchResponse: Codable, Equatable, Sendable {
    public var totalMatched: Int
    public var returned: Int
    public var hasMore: Bool
    public var nextCursor: String?
    public var facetSummary: MCPFacetSummary?
    public var items: [MCPSearchItem]

    enum CodingKeys: String, CodingKey {
        case totalMatched = "total_matched"
        case returned
        case hasMore = "has_more"
        case nextCursor = "next_cursor"
        case facetSummary = "facet_summary"
        case items
    }

    public init(
        totalMatched: Int,
        items: [MCPSearchItem],
        offset: Int,
        facetSummary: MCPFacetSummary? = nil
    ) {
        self.totalMatched = totalMatched
        self.returned = items.count
        let nextOffset = offset + items.count
        self.hasMore = !items.isEmpty && nextOffset < totalMatched
        self.nextCursor = self.hasMore ? MCPCursorCodec.encode(offset: nextOffset) : nil
        self.facetSummary = facetSummary
        self.items = items
    }
}

// MARK: - Fetch DTOs

public enum MCPFetchInclude: String, Codable, CaseIterable, Hashable, Sendable {
    case tracks
    case lyrics
    case stats
    case similar
}

public struct MCPFetchRequest: Codable, Equatable, Sendable {
    public var kind: MCPEntityKind
    public var id: String
    public var include: Set<MCPFetchInclude>
    public var limit: Int
    public var offset: Int
    public var access: MCPAccessScope

    public init(
        kind: MCPEntityKind,
        id: String,
        include: Set<MCPFetchInclude> = [],
        limit: Int = MCPBounds.defaultPageLimit,
        offset: Int = 0,
        access: MCPAccessScope = .none
    ) {
        self.kind = kind
        self.id = id
        self.include = include
        self.limit = MCPBounds.clampedLimit(limit)
        self.offset = max(0, offset)
        self.access = access
    }

    /// Throws, naming the option, when this fetch asks for something `access` does not cover.
    public func authorizeOptions() throws {
        if include.contains(.lyrics) { try access.authorize([.lyrics], subject: "include=['lyrics']") }
        if include.contains(.stats) { try access.authorize([.history], subject: "include=['stats']") }
        if kind == .folder { try access.authorize([.folders], subject: "kind='folder'") }
    }
}

public struct MCPFetchResponse: Codable, Equatable, Sendable {
    public var id: String
    public var uri: String
    public var kind: MCPEntityKind
    public var title: String
    public var subtitle: String?
    public var metadata: [String: MCPJSONValue]
    public var lyrics: String?
    public var lyricsTruncated: Bool?
    public var tracks: [MCPSearchItem]?
    public var tracksTotal: Int?
    public var tracksNextCursor: String?
    public var similar: [MCPSearchItem]?

    enum CodingKeys: String, CodingKey {
        case id, uri, kind, title, subtitle, metadata, lyrics
        case lyricsTruncated = "lyrics_truncated"
        case tracks
        case tracksTotal = "tracks_total"
        case tracksNextCursor = "tracks_next_cursor"
        case similar
    }

    public init(
        id: String,
        kind: MCPEntityKind,
        title: String,
        subtitle: String? = nil,
        metadata: [String: MCPJSONValue] = [:],
        lyrics: String? = nil,
        lyricsTruncated: Bool? = nil,
        tracks: [MCPSearchItem]? = nil,
        tracksTotal: Int? = nil,
        tracksNextCursor: String? = nil,
        similar: [MCPSearchItem]? = nil
    ) {
        self.id = id
        self.uri = "primuse://\(kind.rawValue)/\(id)"
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.metadata = metadata
        self.lyrics = lyrics
        self.lyricsTruncated = lyricsTruncated
        self.tracks = tracks
        self.tracksTotal = tracksTotal
        self.tracksNextCursor = tracksNextCursor
        self.similar = similar
    }
}

// MARK: - Status & History DTOs

public enum MCPStatusSection: String, Codable, CaseIterable, Hashable, Sendable {
    case playback
    case queue
    case outputs
    case library
    case sources
    case settings
}

public struct MCPPlaybackStateSnapshot: Codable, Equatable, Sendable {
    public var isPlaying: Bool
    public var isLoading: Bool
    public var currentItem: MCPSearchItem?
    public var positionSeconds: Double
    public var durationSeconds: Double
    public var shuffle: Bool
    public var repeatMode: String
    public var speed: Double
    public var volumePercent: Int?
    public var isLiked: Bool?
    public var outputMode: String
    public var activeOutputName: String
    public var activeOutputUDN: String?
    public var sleepTimerRemainingSeconds: Int?
    /// Set when something is loaded that MCP does not describe; `currentItem` is nil then.
    public var contentNotice: String?

    enum CodingKeys: String, CodingKey {
        case isPlaying = "is_playing"
        case isLoading = "is_loading"
        case currentItem = "current_item"
        case positionSeconds = "position_seconds"
        case durationSeconds = "duration_seconds"
        case shuffle
        case repeatMode = "repeat_mode"
        case speed
        case volumePercent = "volume_percent"
        case isLiked = "is_liked"
        case outputMode = "output_mode"
        case activeOutputName = "active_output_name"
        case activeOutputUDN = "active_output_udn"
        case sleepTimerRemainingSeconds = "sleep_timer_remaining_seconds"
        case contentNotice = "content_notice"
    }

    public init(
        isPlaying: Bool = false,
        isLoading: Bool = false,
        currentItem: MCPSearchItem? = nil,
        positionSeconds: Double = 0,
        durationSeconds: Double = 0,
        shuffle: Bool = false,
        repeatMode: String = "off",
        speed: Double = 1.0,
        volumePercent: Int? = nil,
        isLiked: Bool? = nil,
        outputMode: String = "effects",
        activeOutputName: String = "Local",
        activeOutputUDN: String? = nil,
        sleepTimerRemainingSeconds: Int? = nil,
        contentNotice: String? = nil
    ) {
        self.isPlaying = isPlaying
        self.isLoading = isLoading
        self.currentItem = currentItem
        self.positionSeconds = positionSeconds
        self.durationSeconds = durationSeconds
        self.shuffle = shuffle
        self.repeatMode = repeatMode
        self.speed = speed
        self.volumePercent = volumePercent
        self.isLiked = isLiked
        self.outputMode = outputMode
        self.activeOutputName = activeOutputName
        self.activeOutputUDN = activeOutputUDN
        self.sleepTimerRemainingSeconds = sleepTimerRemainingSeconds
        self.contentNotice = contentNotice
    }
}

public struct MCPQueueSnapshot: Codable, Equatable, Sendable {
    public var totalCount: Int
    public var currentIndex: Int?
    public var upcoming: [MCPSearchItem]

    enum CodingKeys: String, CodingKey {
        case totalCount = "total_count"
        case currentIndex = "current_index"
        case upcoming
    }

    public init(totalCount: Int = 0, currentIndex: Int? = nil, upcoming: [MCPSearchItem] = []) {
        self.totalCount = totalCount
        self.currentIndex = currentIndex
        self.upcoming = upcoming
    }
}

public struct MCPOutputDevice: Codable, Equatable, Sendable {
    public var udn: String
    public var name: String
    public var kind: String
    public var model: String?
    public var supportsNativeDSD: Bool
    public var isActive: Bool

    enum CodingKeys: String, CodingKey {
        case udn, name, kind, model
        case supportsNativeDSD = "supports_native_dsd"
        case isActive = "is_active"
    }

    public init(
        udn: String,
        name: String,
        kind: String,
        model: String? = nil,
        supportsNativeDSD: Bool = false,
        isActive: Bool = false
    ) {
        self.udn = udn
        self.name = name
        self.kind = kind
        self.model = model
        self.supportsNativeDSD = supportsNativeDSD
        self.isActive = isActive
    }
}

public struct MCPLibraryOverview: Codable, Equatable, Sendable {
    public var isReady: Bool
    public var songs: Int
    public var music: Int
    public var spokenWord: Int
    public var podcasts: Int
    public var ambient: Int
    public var albums: Int
    public var artists: Int
    /// Nil when the count would include content MCP does not share.
    public var genres: Int?
    public var playlists: Int
    public var radioStations: Int

    enum CodingKeys: String, CodingKey {
        case isReady = "is_ready"
        case songs, music
        case spokenWord = "spoken_word"
        case podcasts, ambient, albums, artists, genres, playlists
        case radioStations = "radio_stations"
    }

    public init(
        isReady: Bool = false,
        songs: Int = 0,
        music: Int = 0,
        spokenWord: Int = 0,
        podcasts: Int = 0,
        ambient: Int = 0,
        albums: Int = 0,
        artists: Int = 0,
        genres: Int? = nil,
        playlists: Int = 0,
        radioStations: Int = 0
    ) {
        self.isReady = isReady
        self.songs = songs
        self.music = music
        self.spokenWord = spokenWord
        self.podcasts = podcasts
        self.ambient = ambient
        self.albums = albums
        self.artists = artists
        self.genres = genres
        self.playlists = playlists
        self.radioStations = radioStations
    }
}

public struct MCPSourceSummary: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var type: String
    public var enabled: Bool
    public var songCount: Int
    public var lastScannedISO8601: String?

    enum CodingKeys: String, CodingKey {
        case id, name, type, enabled
        case songCount = "song_count"
        case lastScannedISO8601 = "last_scanned_at"
    }

    public init(
        id: String,
        name: String,
        type: String,
        enabled: Bool,
        songCount: Int,
        lastScannedISO8601: String? = nil
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.enabled = enabled
        self.songCount = songCount
        self.lastScannedISO8601 = lastScannedISO8601
    }
}

public struct MCPSettingEntry: Codable, Equatable, Sendable {
    public var id: String
    public var value: String?
    public var reason: String?

    public init(id: String, value: String?, reason: String? = nil) {
        self.id = id
        self.value = value
        self.reason = reason
    }
}

public struct MCPStatusResponse: Codable, Equatable, Sendable {
    public var playback: MCPPlaybackStateSnapshot?
    public var queue: MCPQueueSnapshot?
    public var outputs: [MCPOutputDevice]?
    public var library: MCPLibraryOverview?
    public var sources: [MCPSourceSummary]?
    public var settings: [MCPSettingEntry]?

    public init(
        playback: MCPPlaybackStateSnapshot? = nil,
        queue: MCPQueueSnapshot? = nil,
        outputs: [MCPOutputDevice]? = nil,
        library: MCPLibraryOverview? = nil,
        sources: [MCPSourceSummary]? = nil,
        settings: [MCPSettingEntry]? = nil
    ) {
        self.playback = playback
        self.queue = queue
        self.outputs = outputs
        self.library = library
        self.sources = sources
        self.settings = settings
    }
}

public enum MCPHistoryView: String, Codable, CaseIterable, Hashable, Sendable {
    case recent
    case summary
    case topSongs = "top_songs"
    case topArtists = "top_artists"
    case topAlbums = "top_albums"
}

public enum MCPHistoryRange: String, Codable, CaseIterable, Hashable, Sendable {
    case today
    case week
    case month
    case year
    case all
}

public enum MCPHistorySpace: String, Codable, CaseIterable, Hashable, Sendable {
    case all
    case music
    case spokenWord = "spoken_word"
    case podcast
}

public struct MCPHistoryRequest: Codable, Equatable, Sendable {
    public var view: MCPHistoryView
    public var range: MCPHistoryRange
    public var space: MCPHistorySpace
    public var limit: Int

    public init(
        view: MCPHistoryView = .recent,
        range: MCPHistoryRange = .week,
        space: MCPHistorySpace = .all,
        limit: Int = MCPBounds.defaultPageLimit
    ) {
        self.view = view
        self.range = range
        self.space = space
        self.limit = MCPBounds.clampedLimit(limit)
    }
}

public struct MCPHistoryEntryItem: Codable, Equatable, Sendable {
    public var id: String?
    public var title: String
    public var subtitle: String?
    public var playCount: Int?
    public var totalSeconds: Double?
    public var playedAtISO8601: String?

    enum CodingKeys: String, CodingKey {
        case id, title, subtitle
        case playCount = "play_count"
        case totalSeconds = "total_seconds"
        case playedAtISO8601 = "played_at"
    }

    public init(
        id: String? = nil,
        title: String,
        subtitle: String? = nil,
        playCount: Int? = nil,
        totalSeconds: Double? = nil,
        playedAtISO8601: String? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.playCount = playCount
        self.totalSeconds = totalSeconds
        self.playedAtISO8601 = playedAtISO8601
    }
}

public struct MCPHistoryResponse: Codable, Equatable, Sendable {
    public var view: MCPHistoryView
    public var range: MCPHistoryRange
    public var totalPlayCount: Int
    public var totalListeningSeconds: Double
    public var items: [MCPHistoryEntryItem]

    enum CodingKeys: String, CodingKey {
        case view, range
        case totalPlayCount = "total_play_count"
        case totalListeningSeconds = "total_listening_seconds"
        case items
    }

    public init(
        view: MCPHistoryView,
        range: MCPHistoryRange,
        totalPlayCount: Int,
        totalListeningSeconds: Double,
        items: [MCPHistoryEntryItem]
    ) {
        self.view = view
        self.range = range
        self.totalPlayCount = totalPlayCount
        self.totalListeningSeconds = totalListeningSeconds
        self.items = items
    }
}

// MARK: - Playback, Queue, Curate & Admin DTOs

public enum MCPQueueAction: String, Codable, CaseIterable, Hashable, Sendable {
    case playNow = "play_now"
    case playNext = "play_next"
    case append
    case remove
    case clearUpcoming = "clear_upcoming"
}

public enum MCPQueueTargetType: String, Codable, CaseIterable, Hashable, Sendable {
    case song
    case album
    case artist
    case playlist
    case smartPlaylist = "smart_playlist"
    case book
    case podcast
    case radio
    case genre
    case songRadio = "song_radio"
    case shuffleLibrary = "shuffle_library"
}

public struct MCPQueueRequest: Codable, Equatable, Sendable {
    public var action: MCPQueueAction
    public var targetType: MCPQueueTargetType?
    public var ids: [String]
    public var shuffled: Bool?
    public var startIndex: Int?
    public var outputUDN: String?
    public var access: MCPAccessScope

    public init(
        action: MCPQueueAction,
        targetType: MCPQueueTargetType? = nil,
        ids: [String] = [],
        shuffled: Bool? = nil,
        startIndex: Int? = nil,
        outputUDN: String? = nil,
        access: MCPAccessScope = .none
    ) {
        self.action = action
        self.targetType = targetType
        self.ids = Array(ids.prefix(MCPBounds.maxMutationBatchSize))
        self.shuffled = shuffled
        self.startIndex = startIndex
        self.outputUDN = outputUDN
        self.access = access
    }
}

public struct MCPQueueResponse: Codable, Equatable, Sendable {
    public var action: MCPQueueAction
    public var affectedCount: Int
    public var summary: String
    public var playback: MCPPlaybackStateSnapshot
    public var warnings: [String]

    enum CodingKeys: String, CodingKey {
        case action
        case affectedCount = "affected_count"
        case summary, playback, warnings
    }

    public init(
        action: MCPQueueAction,
        affectedCount: Int,
        summary: String,
        playback: MCPPlaybackStateSnapshot,
        warnings: [String] = []
    ) {
        self.action = action
        self.affectedCount = affectedCount
        self.summary = summary
        self.playback = playback
        self.warnings = warnings
    }
}

public enum MCPPlaybackAction: String, Codable, CaseIterable, Hashable, Sendable {
    case play
    case pause
    case stop
    case next
    case previous
    case skipForward = "skip_forward"
    case skipBackward = "skip_backward"
}

public struct MCPPlaybackRequest: Codable, Equatable, Sendable {
    public var action: MCPPlaybackAction?
    public var seekSeconds: Double?
    public var seekDeltaSeconds: Double?
    public var shuffle: Bool?
    public var repeatMode: String?
    public var speed: Double?
    public var volumePercent: Int?
    public var sleepTimerMinutes: Int?
    public var outputUDN: String?

    public init(
        action: MCPPlaybackAction? = nil,
        seekSeconds: Double? = nil,
        seekDeltaSeconds: Double? = nil,
        shuffle: Bool? = nil,
        repeatMode: String? = nil,
        speed: Double? = nil,
        volumePercent: Int? = nil,
        sleepTimerMinutes: Int? = nil,
        outputUDN: String? = nil
    ) {
        self.action = action
        self.seekSeconds = seekSeconds
        self.seekDeltaSeconds = seekDeltaSeconds
        self.shuffle = shuffle
        self.repeatMode = repeatMode
        self.speed = speed
        self.volumePercent = volumePercent
        self.sleepTimerMinutes = sleepTimerMinutes
        self.outputUDN = outputUDN
    }
}

public struct MCPPlaybackResponse: Codable, Equatable, Sendable {
    public var playback: MCPPlaybackStateSnapshot
    public var warnings: [String]

    public init(playback: MCPPlaybackStateSnapshot, warnings: [String] = []) {
        self.playback = playback
        self.warnings = warnings
    }
}

public enum MCPPlaylistAction: String, Codable, CaseIterable, Hashable, Sendable {
    case create
    case append
    case remove
    case reorder
    case pin
    case unpin
    case updateMeta = "update_meta"
}

public struct MCPPlaylistEditRequest: Codable, Equatable, Sendable {
    public var action: MCPPlaylistAction
    public var playlistID: String?
    public var name: String?
    public var description: String?
    // crash-pattern: allow song-id-collection-property bounded by MCPBounds.maxMutationBatchSize (500) per single MCP call
    public var songIDs: [String]

    public init(
        action: MCPPlaylistAction,
        playlistID: String? = nil,
        name: String? = nil,
        description: String? = nil,
        songIDs: [String] = []
    ) {
        self.action = action
        self.playlistID = playlistID
        self.name = name
        self.description = description
        self.songIDs = Array(songIDs.prefix(MCPBounds.maxMutationBatchSize))
    }
}

public struct MCPPlaylistEditResponse: Codable, Equatable, Sendable {
    public var playlistID: String
    public var name: String
    public var songCount: Int
    public var appliedCount: Int
    public var skippedCount: Int
    public var invalidIDs: [String]
    // crash-pattern: allow song-id-collection-property bounded by MCPBounds.maxMutationBatchSize (500) per single MCP call
    public var removedSongIDs: [String]

    enum CodingKeys: String, CodingKey {
        case playlistID = "playlist_id"
        case name
        case songCount = "song_count"
        case appliedCount = "applied_count"
        case skippedCount = "skipped_count"
        case invalidIDs = "invalid_ids"
        case removedSongIDs = "removed_song_ids"
    }

    public init(
        playlistID: String,
        name: String,
        songCount: Int,
        appliedCount: Int,
        skippedCount: Int = 0,
        invalidIDs: [String] = [],
        removedSongIDs: [String] = []
    ) {
        self.playlistID = playlistID
        self.name = name
        self.songCount = songCount
        self.appliedCount = appliedCount
        self.skippedCount = skippedCount
        self.invalidIDs = invalidIDs
        self.removedSongIDs = removedSongIDs
    }
}

public enum MCPFavoriteTargetType: String, Codable, CaseIterable, Hashable, Sendable {
    case song
    case album
    case artist
}

public struct MCPFavoriteRequest: Codable, Equatable, Sendable {
    public var targetType: MCPFavoriteTargetType
    public var id: String
    public var liked: Bool

    public init(targetType: MCPFavoriteTargetType, id: String, liked: Bool) {
        self.targetType = targetType
        self.id = id
        self.liked = liked
    }
}

public struct MCPFavoriteResponse: Codable, Equatable, Sendable {
    public var targetType: MCPFavoriteTargetType
    public var id: String
    public var title: String
    public var liked: Bool

    enum CodingKeys: String, CodingKey {
        case targetType = "target_type"
        case id, title, liked
    }

    public init(targetType: MCPFavoriteTargetType, id: String, title: String, liked: Bool) {
        self.targetType = targetType
        self.id = id
        self.title = title
        self.liked = liked
    }
}

public enum MCPAdminAction: String, Codable, CaseIterable, Hashable, Sendable {
    case setSetting = "set_setting"
    case triggerScan = "trigger_scan"
}

public struct MCPAdminRequest: Codable, Equatable, Sendable {
    // Keep this list independent of settings available to Siri and other in-app actions.
    public static let writableSettingIDs: Set<String> = [
        "playback.gapless", "playback.crossfade", "playback.previousRestarts", "playback.queueKeepsOrder",
        "playback.keepAlbums", "playback.skipLeadingSilence", "playback.skipTrailingSilence", "playback.replayGain",
        "lyrics.tapToSeek", "lyrics.blurInactive", "lyrics.interludeDots", "appearance.volumeBar",
        "appearance.playerAlbumInSubtitle", "library.showRowNumbers",
    ]

    public var action: MCPAdminAction
    public var settingID: String?
    public var boolValue: Bool?
    public var sourceID: String?

    public init(
        action: MCPAdminAction,
        settingID: String? = nil,
        boolValue: Bool? = nil,
        sourceID: String? = nil
    ) {
        self.action = action
        self.settingID = settingID
        self.boolValue = boolValue
        self.sourceID = sourceID
    }
}

public struct MCPAdminResponse: Codable, Equatable, Sendable {
    public var action: MCPAdminAction
    public var applied: Bool
    public var detail: String

    public init(action: MCPAdminAction, applied: Bool, detail: String) {
        self.action = action
        self.applied = applied
        self.detail = detail
    }
}

// MARK: - Domain Bridge Protocol

/// Decouples PrimuseKit's MCP engine from host App services (`AppServices`, `AudioPlayerService`, `MusicLibrary`).
public protocol MCPBridge: Sendable {
    func search(_ request: MCPSearchRequest) async throws -> MCPSearchResponse
    func fetch(_ request: MCPFetchRequest) async throws -> MCPFetchResponse
    func status(sections: Set<MCPStatusSection>) async throws -> MCPStatusResponse
    func history(_ request: MCPHistoryRequest) async throws -> MCPHistoryResponse
    func modifyQueue(_ request: MCPQueueRequest) async throws -> MCPQueueResponse
    func controlPlayback(_ request: MCPPlaybackRequest) async throws -> MCPPlaybackResponse
    func editPlaylist(_ request: MCPPlaylistEditRequest) async throws -> MCPPlaylistEditResponse
    func setFavorite(_ request: MCPFavoriteRequest) async throws -> MCPFavoriteResponse
    func performAdmin(_ request: MCPAdminRequest) async throws -> MCPAdminResponse
}
#endif
