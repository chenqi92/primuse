#if os(macOS)
import Foundation
import PrimuseKit

/// Which sources MCP may speak about.
///
/// Apple Music content belongs to the user's Apple Music account and is never handed to another
/// party, so everything from it is left out: the signed-in Apple Music library and, on the Mac,
/// songs read from the Music app's library. The signed-in library is recognised by its fixed id,
/// so it stays excluded even when its source is missing from the list.
struct MCPSharingPolicy: Equatable, Sendable {
    let excludedSourceIDs: Set<String>
    /// Configured sources that may be shared, including ones the user has since removed.
    let knownSourceIDs: Set<String>

    init(sources: [MusicSource] = []) {
        var excluded: Set<String> = [AppleMusicLibraryIdentity.sourceID]
        var known = Set<String>()
        for source in sources {
            if Self.isAppleMusic(source.type) {
                excluded.insert(source.id)
            } else {
                known.insert(source.id)
            }
        }
        excludedSourceIDs = excluded
        knownSourceIDs = known.subtracting(excluded)
    }

    static func isAppleMusic(_ type: MusicSourceType) -> Bool {
        type == .appleMusic || type == .appleMusicLibrary
    }

    func allows(sourceID: String) -> Bool { !excludedSourceIDs.contains(sourceID) }

    func allows(_ song: Song) -> Bool { allows(sourceID: song.sourceID) }

    /// A play is shared only when its source is known to be shareable. Old records can lack a
    /// source, and the source of a song may be gone: neither can be told apart from Apple Music.
    func allowsHistory(sourceID: String?) -> Bool {
        guard let sourceID, !sourceID.isEmpty else { return false }
        return sourceID == PodcastPlaybackSong.sourceID || knownSourceIDs.contains(sourceID)
    }

    /// Where a play came from as far as its own record says, or nil when it does not.
    static func recordedSourceID(of entry: PlayHistoryStore.Entry) -> String? {
        if let recorded = entry.content?.sourceID, !recorded.isEmpty { return recorded }
        return entry.sourceID.isEmpty ? nil : entry.sourceID
    }
}

extension PrimuseMCPBridge {
    @MainActor
    static func sharingPolicy(services: AppServices) -> MCPSharingPolicy {
        MCPSharingPolicy(sources: services.sourcesStore.sources)
    }

    /// Whether the thing loaded in the player may be described and controlled. Nil with nothing loaded.
    @MainActor
    static func currentItemIsShareable(services: AppServices, policy: MCPSharingPolicy) -> Bool? {
        let player = services.playerService
        if player.isLiveRadio { return true }
        guard let song = player.currentSong else { return nil }
        return !player.isAppleMusicMode && policy.allows(song)
    }

    static func artistSummary(_ artist: Artist) -> String {
        let albums = artist.albumCount == 1 ? "1 album" : "\(artist.albumCount) albums"
        let tracks = artist.songCount == 1 ? "1 track" : "\(artist.songCount) tracks"
        return "\(albums) · \(tracks)"
    }

    static let withheldItemNotice = "The loaded item is not shared over MCP. Apple Music content is never shared; pause and stop still work."
}

/// Row numbers of a catalogue table, sorted for lookup: four bytes each, and no strings or models.
struct MCPKeySet: Sendable {
    private let sorted: ContiguousArray<Int32>

    init(_ lists: [ContiguousArray<Int32>] = []) {
        var keys = ContiguousArray<Int32>()
        keys.reserveCapacity(lists.reduce(0) { $0 + $1.count })
        for list in lists { keys.append(contentsOf: list) }
        keys.sort()
        sorted = keys
    }

    func contains(_ key: Int32) -> Bool {
        var low = 0
        var high = sorted.count
        while low < high {
            let middle = (low + high) / 2
            if sorted[middle] < key { low = middle + 1 } else { high = middle }
        }
        return low < sorted.count && sorted[low] == key
    }
}

/// Catalogue reads with everything `policy` excludes taken out, for use inside one
/// `LibraryCatalogReader.read`.
///
/// Most libraries hold no excluded rows. `sharesEverything` is true then and each read returns the
/// catalogue's own answer, at no extra cost. Otherwise rows are read a chunk at a time, so however
/// many songs an album, artist or playlist has, only one chunk of them is in memory.
struct MCPCatalogView {
    static let chunkSize = 500

    let catalog: LibraryCatalog
    let policy: MCPSharingPolicy
    private let excludedWithSongs: [String]

    init(_ catalog: LibraryCatalog, policy: MCPSharingPolicy) throws {
        self.catalog = catalog
        self.policy = policy
        excludedWithSongs = try policy.excludedSourceIDs.sorted().filter { sourceID in
            try catalog.containsSongs(
                LibrarySongScope(sourceID: sourceID, includesDisabledSources: true, includesExcluded: true)
            )
        }
    }

    var sharesEverything: Bool { excludedWithSongs.isEmpty }

    /// Visits the shareable songs of a row list in order until `body` returns false.
    func forEachSong(in rowids: ContiguousArray<Int32>, _ body: (Song) throws -> Bool) throws {
        var start = 0
        while start < rowids.count {
            try Task.checkCancellation()
            let end = min(start + Self.chunkSize, rowids.count)
            for song in try catalog.songs(rowids: rowids[start..<end]) where policy.allows(song) {
                guard try body(song) else { return }
            }
            start = end
        }
    }

    /// One page of a row list, with the number of songs that may be shared.
    func page(
        of rowids: ContiguousArray<Int32>,
        offset: Int,
        limit: Int
    ) throws -> (songs: [Song], total: Int) {
        if sharesEverything {
            return (try catalog.songs(rowids: rowids.dropFirst(offset).prefix(limit)), rowids.count)
        }
        var songs: [Song] = []
        var total = 0
        try forEachSong(in: rowids) { song in
            if total >= offset, songs.count < limit { songs.append(song) }
            total += 1
            return true
        }
        return (songs, total)
    }

    /// Ids of at most `limit` shareable songs of a row list, in order.
    func songIDs(
        in rowids: ContiguousArray<Int32>,
        limit: Int,
        skipping skipped: Set<String> = []
    ) throws -> [String] {
        var ids: [String] = []
        try forEachSong(in: rowids) { song in
            if !skipped.contains(song.id) { ids.append(song.id) }
            return ids.count < limit
        }
        return ids
    }

    func shareableIDs(_ ids: [String], limit: Int = MCPBounds.maxMutationBatchSize) throws -> [String] {
        try memberPage(ids, limit: limit, countAll: false).ids
    }

    /// Count all shareable members without retaining their ids outside the requested page.
    func memberPage(
        _ ids: [String], offset: Int = 0, limit: Int = 0, countAll: Bool = true
    ) throws -> (total: Int, ids: [String]) {
        var kept: [String] = []
        var total = 0
        var start = 0
        while start < ids.count {
            try Task.checkCancellation()
            let chunk = Array(ids[start..<min(start + Self.chunkSize, ids.count)])
            let sources = try catalog.sourceIDs(forIDs: chunk)
            for id in chunk {
                guard let sourceID = sources[id], policy.allows(sourceID: sourceID) else { continue }
                if total >= offset, kept.count < limit { kept.append(id) }
                total += 1
                if !countAll, kept.count == limit { return (total, kept) }
            }
            start += chunk.count
        }
        return (total, kept)
    }

    // MARK: Albums and artists

    /// The album as far as it may be shared: counts cover only shareable songs, and an album with
    /// none of them is nil.
    func album(_ album: Album) throws -> Album? {
        guard !sharesEverything else { return album }
        let rowids = try catalog.albumSongRowList(albumID: album.id).rowids
        var count = 0
        var duration: TimeInterval = 0
        var year: Int?
        var genre: String?
        try forEachSong(in: rowids) { song in
            count += 1
            duration += song.duration
            year = year ?? song.year
            genre = genre ?? song.genre
            return true
        }
        guard count > 0 else { return nil }
        guard count < rowids.count else { return album }
        var shared = album
        shared.songCount = count
        shared.totalDuration = duration
        shared.year = year
        shared.genre = genre
        return shared
    }

    func artist(_ artist: Artist) throws -> Artist? {
        guard !sharesEverything else { return artist }
        let isMixed = try excludedWithSongs.contains { sourceID in
            try catalog.artistSourcePresence(artistID: artist.id, sourceID: sourceID).songsInSource
        }
        let rowids = try catalog.artistSongRowList(artistID: artist.id).rowids
        guard isMixed else { return rowids.isEmpty ? nil : artist }
        var count = 0
        var albumKeys = ContiguousArray<Int32>()
        var start = 0
        while start < rowids.count {
            try Task.checkCancellation()
            let end = min(start + Self.chunkSize, rowids.count)
            let songs = try catalog.songs(rowids: rowids[start..<end]).filter(policy.allows)
            count += songs.count
            // A scan or regrouping can give an album a different ID from the source tag.
            let effectiveAlbums = try catalog.visibleAlbumIDs(forSongIDs: songs.map(\.id))
            albumKeys.append(contentsOf: try catalog.albumKeys(forIDs: effectiveAlbums.values))
            start = end
        }
        albumKeys.sort()
        guard count > 0 else { return nil }
        var shared = artist
        shared.songCount = count
        shared.albumCount = albumKeys.indices.reduce(0) { total, index in
            index == 0 || albumKeys[index] != albumKeys[index - 1] ? total + 1 : total
        }
        return shared
    }

    /// Keys that have shareable music, in the given order, and those among them whose counts also
    /// include excluded songs and have to be worked out again.
    struct Keys {
        let shared: ContiguousArray<Int32>
        let mixed: MCPKeySet
    }

    func albumKeys(_ keys: ContiguousArray<Int32>) throws -> Keys {
        try split(keys) { try catalog.albumKeys(withMusicFrom: $0).keys }
    }

    func artistKeys(_ keys: ContiguousArray<Int32>) throws -> Keys {
        try split(keys) { try catalog.artistKeys(withMusicFrom: $0).keys }
    }

    private func split(
        _ keys: ContiguousArray<Int32>,
        keysOfSource: (String) throws -> ContiguousArray<Int32>
    ) throws -> Keys {
        guard !sharesEverything else { return Keys(shared: keys, mixed: MCPKeySet()) }
        let sources = try catalog.songCountsBySource(.visibleMusic).keys.filter(policy.allows(sourceID:))
        let shareable = MCPKeySet(try sources.map(keysOfSource))
        var shared = ContiguousArray<Int32>()
        for key in keys where shareable.contains(key) { shared.append(key) }
        return Keys(shared: shared, mixed: MCPKeySet(try excludedWithSongs.map(keysOfSource)))
    }

    /// Albums for a slice of `keys.shared`, in order.
    func albums(_ slice: ArraySlice<Int32>, of keys: Keys) throws -> [Album] {
        guard !slice.isEmpty else { return [] }
        let albums = try catalog.albums(keys: slice, visibleCounts: true)
        let mixedKeys = slice.filter(keys.mixed.contains)
        guard !mixedKeys.isEmpty else { return albums }
        let mixedIDs = Set(try catalog.albums(keys: mixedKeys, visibleCounts: true).map(\.id))
        return try albums.compactMap { try mixedIDs.contains($0.id) ? album($0) : $0 }
    }

    /// Artists for a slice of `keys.shared`, in order.
    func artists(_ slice: ArraySlice<Int32>, of keys: Keys) throws -> [Artist] {
        guard !slice.isEmpty else { return [] }
        let artists = try catalog.artists(keys: slice, visibleCounts: true)
        let mixedKeys = slice.filter(keys.mixed.contains)
        guard !mixedKeys.isEmpty else { return artists }
        let mixedIDs = Set(try catalog.artists(keys: mixedKeys, visibleCounts: true).map(\.id))
        return try artists.compactMap { try mixedIDs.contains($0.id) ? artist($0) : $0 }
    }

    // MARK: Books and counts

    /// A book is shared only when none of its chapters is excluded.
    func allows(_ book: SpokenWordBook) -> Bool {
        book.items.allSatisfy { policy.allows(sourceID: $0.sourceID) }
    }

    /// How many excluded songs a count over `kinds` includes.
    func excludedCount(kinds: Set<LibraryCatalogContentKind>? = nil) throws -> Int {
        try excludedWithSongs.reduce(0) { total, sourceID in
            try total + catalog.songCount(LibrarySongScope(kinds: kinds, sourceID: sourceID))
        }
    }
}
#endif
