import Foundation
import Observation
import PrimuseKit

private struct RealtimeSearchEnvelope<Payload: SubsonicResponseContainer>: Decodable {
    let subsonicResponse: Payload

    enum CodingKeys: String, CodingKey {
        case subsonicResponse = "subsonic-response"
    }
}

private struct RealtimeSearch3Container: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let searchResult3: RealtimeSearchResult3?
    let searchResult2: RealtimeSearchResult3?

    var effectiveResult: RealtimeSearchResult3? {
        searchResult3 ?? searchResult2
    }
}

private struct RealtimeSearch2Container: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let searchResult2: RealtimeSearchResult3?
    let searchResult3: RealtimeSearchResult3?

    var effectiveResult: RealtimeSearchResult3? {
        searchResult2 ?? searchResult3
    }
}

private struct RealtimeSearchResult3: Decodable, Sendable {
    let artist: SubsonicLossyList<SubsonicArtistID3>?
    let album: SubsonicLossyList<AlbumSummary>?
    let song: SubsonicLossyList<SubsonicChild>?

    var isEmpty: Bool {
        (song?.values.isEmpty ?? true)
            && (album?.values.isEmpty ?? true)
            && (artist?.values.isEmpty ?? true)
    }
}

/// 远端专辑详情的宽松解码容器：在线转 Subsonic 桥接源若单首曲目字段异常，仅跳过该条，
/// 不影响整张远端专辑其余曲目的展示与起播（整库严格走查仍用 `AlbumContainer`）。
private struct RealtimeAlbumContainer: SubsonicResponseContainer {
    struct LenientAlbumWithSongs: Decodable, Sendable {
        let releaseTypes: SubsonicReleaseTypes?
        let version: OpenSubsonicAlbumVersion?
        let id: String?
        let name: String?
        let artist: String?
        let coverArt: String?
        let created: String?
        let year: Int?
        let songCount: Int?
        let song: [SubsonicChild]?
        let artists: [SubsonicArtistID3]?

        enum CodingKeys: String, CodingKey {
            case releaseTypes, version, id, name, artist, coverArt, created, year, songCount, song, artists
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            releaseTypes = try? c.decodeIfPresent(SubsonicReleaseTypes.self, forKey: .releaseTypes)
            version = try? c.decodeIfPresent(OpenSubsonicAlbumVersion.self, forKey: .version)
            id = SubsonicFlexibleValue.optionalString(c, forKey: .id)
            name = SubsonicFlexibleValue.optionalString(c, forKey: .name)
            artist = SubsonicFlexibleValue.optionalString(c, forKey: .artist)
            coverArt = SubsonicFlexibleValue.optionalString(c, forKey: .coverArt)
            created = SubsonicFlexibleValue.optionalString(c, forKey: .created)
            year = SubsonicFlexibleValue.optionalInt(c, forKey: .year)
            songCount = SubsonicFlexibleValue.optionalInt(c, forKey: .songCount)
            song = try c.decodeIfPresent(SubsonicLossyList<SubsonicChild>.self, forKey: .song)?.values
            artists = try c.decodeIfPresent(SubsonicLossyList<SubsonicArtistID3>.self, forKey: .artists)?.values
        }
    }

    let status: String
    let error: SubsonicError?
    let album: LenientAlbumWithSongs?
}

private struct SearchFavoriteConfirmation: SubsonicResponseContainer {
    struct Entry: Decodable {
        let child: SubsonicChild
        let starred: String?

        private enum CodingKeys: CodingKey { case starred }

        init(from decoder: Decoder) throws {
            child = try SubsonicChild(from: decoder)
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            starred = try fields.decodeIfPresent(String.self, forKey: .starred)
        }
    }

    let status: String
    let error: SubsonicError?
    let song: Entry?
}

extension SubsonicSource: SubsonicSearchFavoriteConnector {
    func setSearchFavorite(itemID: String, isFavorite: Bool) async throws -> Song? {
        try await submitSongFavorite(itemID: itemID, isFavorite: isFavorite)
        // 只核对这一首，不用可能尚未更新的整份收藏覆盖本地。换了 ID 的歌交给正常同步。
        guard isFavorite, !Task.isCancelled,
              let reply: SearchFavoriteConfirmation = try? await requestJSON(
                  "getSong", query: [URLQueryItem(name: "id", value: itemID)]
              ), let child = reply.song?.child, reply.song?.starred?.isEmpty == false,
              child.id == itemID, child.isDir != true, child.isVideo != true else { return nil }
        return buildSong(from: child)
    }
}

/// 仅记录在线搜索和远端专辑返回的曲目身份。服务器受理前不点亮红心，入库后以曲库为准。
@MainActor
final class SubsonicSearchFavorites {
    /// 只折叠大小写和空格。保留现场版、混音、翻唱等能区分录音的字样。
    fileprivate struct Recording: Hashable {
        let title: String
        let artist: String
        let album: String

        init?(_ song: Song) {
            func clean(_ text: String?) -> String {
                (text ?? "").lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            }
            title = clean(song.title)
            artist = clean(song.artistName)
            album = clean(song.albumTitle)
            guard !title.isEmpty, title != "unknown", !artist.isEmpty, !album.isEmpty,
                  song.duration.isFinite, song.duration > 0 else { return nil }
        }
    }

    fileprivate struct PendingImport {
        let recording: Recording
        let duration: TimeInterval
        let requested: Date

        init?(_ song: Song, requested: Date) {
            guard let key = Recording(song) else { return nil }
            recording = key
            duration = song.duration
            // Subsonic 的时间通常只有秒级精度。
            self.requested = Date(timeIntervalSince1970: floor(requested.timeIntervalSince1970))
        }
    }

    @Observable
    final class Target {
        let sourceID: String
        let scope: String
        let itemID: String
        var isLiked = false
        fileprivate var imported: Song?
        @ObservationIgnored fileprivate var pending: PendingImport?
        @ObservationIgnored var isSending = false

        init(sourceID: String, scope: String, itemID: String) {
            self.sourceID = sourceID
            self.scope = scope
            self.itemID = itemID
        }
    }

    private var targets: [String: Target] = [:]
    private var order: [String] = []
    private(set) var confirmationRevisions: [String: UInt64] = [:]

    func register(_ songs: some Sequence<Song>, sources: SourcesStore) {
        var scopes: [String: String] = [:]
        for song in songs.lazy.prefix(LibraryScale.maxMaterializedRows) {
            guard let source = sources.source(id: song.sourceID), source.isEnabled, !source.isDeleted,
                  source.type.isSubsonicFamily,
                  let itemID = ServerFavoriteWritebackPolicy.songID(
                      fromConnectorPath: song.filePath, sourceType: source.type
                  ) else { continue }
            let scope = scopes[source.id] ?? MusicSourceSecurityRevision.scopedFingerprint(for: source)
            scopes[source.id] = scope
            if let old = targets[song.id], old.scope == scope, old.itemID == itemID { continue }
            if targets[song.id] == nil { order.append(song.id) }
            targets[song.id] = Target(sourceID: source.id, scope: scope, itemID: itemID)
        }
        let overflow = order.count - LibraryScale.maxMaterializedRows
        if overflow > 0 {
            for id in order.prefix(overflow) { targets[id] = nil }
            order.removeFirst(overflow)
        }
    }

    func target(for song: Song, library: MusicLibrary) -> Target? {
        guard let target = targets[song.id], target.sourceID == song.sourceID,
              ServerFavoriteWritebackPolicy.songID(fromConnectorPath: song.filePath, sourceType: .subsonic) == target.itemID,
              library.song(id: song.id) == nil else { return nil }
        return target
    }

    func isLiked(_ id: String, library: MusicLibrary) -> Bool {
        guard let target = targets[id], target.isLiked, library.song(id: id) == nil,
              currentSource(target, library: library) != nil else { return false }
        if let imported = target.imported { return library.isLiked(songID: imported.id) }
        return true
    }

    private func currentSource(_ target: Target, library: MusicLibrary) -> MusicSource? {
        guard library.isReady, !library.disabledSourceIDs.contains(target.sourceID),
              let store = library.searchSources, store.hasCompleteSnapshot,
              let source = store.source(id: target.sourceID), source.isEnabled, !source.isDeleted,
              !MusicSourceSecurityRevision.hasPendingChange(for: source.id),
              MusicSourceSecurityRevision.scopedFingerprint(for: source) == target.scope else { return nil }
        return source
    }

    func setLiked(
        _ desired: Bool, target: Target, song: Song, library: MusicLibrary,
        readFavorites: @MainActor (MusicSource) async throws -> ServerFavoriteSnapshot? = { _ in nil },
        send: @MainActor (MusicSource, String, Bool) async throws -> Song?
    ) async throws {
        try Task.checkCancellation()
        guard !target.isSending, self.target(for: song, library: library) === target else { throw CancellationError() }
        guard let source = currentSource(target, library: library), !library.isBlockedFromLibrary(song) else {
            throw SourceError.connectionFailed(String(localized: "source_unavailable"))
        }
        guard isLiked(song.id, library: library) != desired else { return }
        target.isSending = true
        defer { target.isSending = false }
        if !desired, target.pending != nil {
            let revision = library.playlistMembershipRevision
            let snapshot: ServerFavoriteSnapshot?
            do {
                snapshot = try await readFavorites(source)
            } catch {
                if OperationCancellationPolicy.isCancellation(error) { throw CancellationError() }
                // 不支持读取收藏的服务器仍可按原始 ID 接受 unstar。
                snapshot = nil
            }
            try Task.checkCancellation()
            guard currentSource(target, library: library) != nil,
                  self.target(for: song, library: library) === target,
                  !library.isBlockedFromLibrary(song) else { throw CancellationError() }
            if let snapshot, target.pending != nil, revision == library.playlistMembershipRevision {
                // 只补本次点击的那一首。读取期间的其它收藏变更不能被快照覆盖。
                try associate(snapshot, sourceID: source.id, library: library, only: target) { imported in
                    try admit(imported, library: library)
                    confirmationRevisions[source.id, default: 0] &+= 1
                    library.setLiked(songID: imported.id, isLiked: true, propagatesServerMutation: false)
                    return library.isLiked(songID: imported.id)
                }
            }
        }
        if let imported = target.imported {
            if desired { try admit(imported, library: library) }
            library.setLiked(songID: imported.id, isLiked: desired, propagatesServerMutation: true)
            return
        }
        let requested = Date()
        let confirmed = try await send(source, target.itemID, desired)
        try Task.checkCancellation()
        guard currentSource(target, library: library) != nil,
              self.target(for: song, library: library) === target,
              !library.isBlockedFromLibrary(song) else { throw CancellationError() }
        guard desired, let confirmed, confirmed.sourceID == song.sourceID, confirmed.id == song.id else {
            target.isLiked = desired
            target.pending = desired ? PendingImport(song, requested: requested) : nil
            return
        }
        // 已回读到同一首，只收进「我喜欢」。不发第二次 star，也不改这个源的其它收藏。
        confirmationRevisions[source.id, default: 0] &+= 1
        library.admitCollectionOnlySongs([confirmed], sourceID: source.id, indexMaintenance: .immediate)
        library.setLiked(songID: confirmed.id, isLiked: true, propagatesServerMutation: false)
    }

    // 仅在收藏中出现的行取消后可能被释放。再次点亮时用已确认的入库 ID，避免重复提交在线歌曲。
    private func admit(_ song: Song, library: MusicLibrary) throws {
        guard !library.isBlockedFromLibrary(song) else { throw CancellationError() }
        if library.song(id: song.id) == nil {
            library.admitCollectionOnlySongs([song], sourceID: song.sourceID, indexMaintenance: .immediate)
        }
        guard let saved = library.song(id: song.id), saved.sourceID == song.sourceID,
              saved.filePath == song.filePath else { throw CancellationError() }
    }

    /// 在同步写入前关联。收藏前就存在的录音、多个在线请求或多个候选都不能用来改写收藏目标。
    func associate(
        _ snapshot: ServerFavoriteSnapshot, sourceID: String, library: MusicLibrary,
        only: Target? = nil, admitted: (Song) throws -> Bool
    ) rethrows {
        guard !targets.isEmpty, snapshot.isComplete, !snapshot.subsonicStamps.isEmpty,
              snapshot.subsonicStamps.count == snapshot.itemIDs.count,
              snapshot.playableSongs.count == snapshot.itemIDs.count else { return }
        var requests: [Recording: (target: Target, pending: PendingImport)] = [:]
        var conflicts = Set<Recording>()
        for (id, target) in targets {
            guard target.sourceID == sourceID, let pending = target.pending,
                  currentSource(target, library: library) != nil, library.song(id: id) == nil else { continue }
            if requests.updateValue((target, pending), forKey: pending.recording) != nil {
                conflicts.insert(pending.recording)
            }
        }
        guard let earliest = requests.values.lazy.map({ $0.pending.requested }).min() else { return }
        // 只为当前待关联的请求保留候选，不为整份收藏建索引。
        var matches: [Recording: Song] = [:]
        let now = Date()
        for stamp in snapshot.subsonicStamps {
            guard let created = stamp.created, created >= earliest,
                  let starred = stamp.starred, starred >= earliest, let itemID = stamp.id,
                  let song = snapshot.playableSongs[itemID], song.sourceID == sourceID,
                  let key = Recording(song), let (target, pending) = requests[key],
                  !conflicts.contains(key), abs(song.duration - pending.duration) <= 2 else { continue }
            guard created >= pending.requested, starred >= pending.requested,
                  created <= now, starred <= now,
                  max(created, starred).timeIntervalSince(pending.requested) <= 15 * 60,
                  itemID != target.itemID, !library.isLiked(songID: song.id),
                  ServerFavoriteWritebackPolicy.songID(fromConnectorPath: song.filePath, sourceType: .subsonic) == itemID,
                  matches[key] == nil else {
                conflicts.insert(key)
                continue
            }
            matches[key] = song
        }
        for (key, song) in matches {
            guard !conflicts.contains(key), let target = requests[key]?.target,
                  only == nil || only === target, !snapshot.itemIDs.contains(target.itemID),
                  !library.isBlockedFromLibrary(song), try admitted(song) else { continue }
            target.imported = song
            target.pending = nil
        }
    }
}

extension SubsonicSource: ServerAlbumSearchingConnector {
    func searchServerSongs(query: String, limit: Int) async throws -> [Song] {
        let payload = try await searchServerCatalog(
            query: query,
            songLimit: limit,
            albumLimit: 0
        )
        return payload.songs
    }

    func searchServerCatalog(
        query: String,
        songLimit: Int,
        albumLimit: Int
    ) async throws -> ServerCatalogSearchPayload {
        guard let trimmed = ServerSearchAvailabilityPolicy.normalizedQuery(query) else {
            return ServerCatalogSearchPayload()
        }
        let cappedSongs = max(1, min(songLimit, SubsonicCatalogPagingPolicy.pageSize))
        let cappedAlbums = max(0, min(albumLimit, SubsonicCatalogPagingPolicy.pageSize))
        // 即使上层只取单曲，也请求少量专辑候选用于兜底那些 `song` 只匹配曲目标题的 OpenSubsonic 服务。
        let requestedAlbumCount = max(cappedAlbums, SubsonicSearch3Policy.defaultRealtimeAlbumCount)

        try await connect()
        do {
            try await prepareLibraryScope(refreshing: false)
        } catch {
            try Self.checkSearchFallback(error)
        }

        let folderIDs: [String?]
        if let included = libraryScope?.includedLibraryIDs {
            if included.isEmpty { return ServerCatalogSearchPayload() }
            folderIDs = included.map(Optional.some)
        } else {
            folderIDs = [nil]
        }

        var songs: [Song] = []
        var albums: [ServerCatalogSearchPayload.AlbumCandidate] = []
        var fallbackAlbums: [AlbumSummary] = []
        var fallbackArtistIDs: [String] = []
        var seenSongIDs = Set<String>()
        var seenAlbumIDs = Set<String>()
        var seenArtistIDs = Set<String>()

        for folderID in folderIDs {
            try Task.checkCancellation()
            let remainingSongs = max(0, cappedSongs - songs.count)
            let remainingAlbums = max(0, cappedAlbums - albums.count)
            if remainingSongs == 0, remainingAlbums == 0 { break }

            let result = try await requestRealtimeSearch(
                query: trimmed,
                songLimit: max(1, remainingSongs),
                albumLimit: max(remainingAlbums, requestedAlbumCount),
                artistLimit: SubsonicSearch3Policy.defaultRealtimeArtistCount,
                musicFolderID: folderID
            )
            collectRealtimeMatches(
                from: result,
                cappedSongs: cappedSongs,
                cappedAlbums: cappedAlbums,
                songs: &songs,
                albums: &albums,
                fallbackAlbums: &fallbackAlbums,
                fallbackArtistIDs: &fallbackArtistIDs,
                seenSongIDs: &seenSongIDs,
                seenAlbumIDs: &seenAlbumIDs,
                seenArtistIDs: &seenArtistIDs
            )
        }

        // 部分 OpenSubsonic 服务（如 Ampache）的 `search3.song` 只匹配曲目标题，搜艺人或专辑名时
        // `song` 为空而 `album` / `artist` 有命中。此时按需展开前两张命中专辑补齐可播曲目。
        if songs.isEmpty, cappedSongs > 0 {
            songs = try await expandFallbackSongsIfNeeded(
                matchedAlbums: fallbackAlbums,
                matchedArtistIDs: fallbackArtistIDs,
                limit: cappedSongs,
                seenSongIDs: &seenSongIDs
            )
        }

        return ServerCatalogSearchPayload(songs: songs, albums: albums)
    }

    private func collectRealtimeMatches(
        from result: RealtimeSearchResult3,
        cappedSongs: Int,
        cappedAlbums: Int,
        songs: inout [Song],
        albums: inout [ServerCatalogSearchPayload.AlbumCandidate],
        fallbackAlbums: inout [AlbumSummary],
        fallbackArtistIDs: inout [String],
        seenSongIDs: inout Set<String>,
        seenAlbumIDs: inout Set<String>,
        seenArtistIDs: inout Set<String>
    ) {
        for child in result.song?.values ?? [] {
            guard child.isVideo != true, child.isDir != true else { continue }
            guard seenSongIDs.insert(child.id).inserted else { continue }
            if songs.count < cappedSongs {
                songs.append(buildSong(from: child))
            }
        }

        for summary in result.album?.values ?? [] {
            guard !summary.id.isEmpty else { continue }
            if fallbackAlbums.count < SubsonicSearch3Policy.fallbackAlbumExpansionLimit,
               !fallbackAlbums.contains(where: { $0.id == summary.id }) {
                fallbackAlbums.append(summary)
            }
            guard cappedAlbums > 0, albums.count < cappedAlbums else { continue }
            guard seenAlbumIDs.insert(summary.id).inserted else { continue }
            let title = Self.cleaned(summary.name, unknown: "[Unknown Album]") ?? summary.id
            let artist = Self.cleaned(summary.artist, unknown: "[Unknown Artist]")
                ?? summary.artists?.lazy.compactMap { Self.cleaned($0.name, unknown: "[Unknown Artist]") }.first
            albums.append(
                ServerCatalogSearchPayload.AlbumCandidate(
                    albumID: summary.id,
                    title: title,
                    artistName: artist,
                    year: summary.year,
                    songCount: summary.songCount,
                    coverArtReference: summary.coverArt.flatMap { coverArtURLString(for: $0) }
                )
            )
        }

        for artist in result.artist?.values ?? [] {
            guard let id = artist.id, !id.isEmpty, seenArtistIDs.insert(id).inserted else { continue }
            if fallbackArtistIDs.count < SubsonicSearch3Policy.fallbackAlbumExpansionLimit {
                fallbackArtistIDs.append(id)
            }
        }
    }

    func fetchServerAlbumSongs(albumID: String) async throws -> [Song] {
        let trimmedID = albumID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return [] }
        try await connect()
        let query = [URLQueryItem(name: "id", value: trimmedID)]
        let container: RealtimeAlbumContainer
        if let primary: RealtimeAlbumContainer = try await optionalRealtimeGET(method: "getAlbum", query: query, includeViewSuffix: true),
           let tracks = primary.album?.song, !tracks.isEmpty {
            container = primary
        } else if let extensionless: RealtimeAlbumContainer = try await optionalRealtimeGET(method: "getAlbum", query: query, includeViewSuffix: false),
                  let tracks = extensionless.album?.song, !tracks.isEmpty {
            container = extensionless
        } else {
            container = try await sendRealtimeGET(method: "getAlbum", query: query, includeViewSuffix: true)
        }

        guard let detail = container.album else { return [] }
        let summary = makeSummary(from: detail, fallbackSummary: nil)
        var seen = Set<String>()
        return (detail.song ?? []).compactMap { child -> Song? in
            guard child.isVideo != true, child.isDir != true,
                  !child.id.isEmpty, seen.insert(child.id).inserted else { return nil }
            return buildSong(from: child, album: summary)
        }
    }

    private func expandFallbackSongsIfNeeded(
        matchedAlbums: [AlbumSummary],
        matchedArtistIDs: [String],
        limit: Int,
        seenSongIDs: inout Set<String>
    ) async throws -> [Song] {
        var candidateAlbums = matchedAlbums
        if candidateAlbums.isEmpty, let firstArtistID = matchedArtistIDs.first {
            let artistQuery = [URLQueryItem(name: "id", value: firstArtistID)]
            if let artistDetail: SubsonicArtistAlbumsContainer = try await optionalRealtimeGET(
                method: "getArtist",
                query: artistQuery
            ) {
                candidateAlbums = Array(
                    (artistDetail.artist?.album?.values ?? [])
                        .prefix(SubsonicSearch3Policy.fallbackAlbumExpansionLimit)
                )
            }
        }

        var collected: [Song] = []
        for summary in candidateAlbums.prefix(SubsonicSearch3Policy.fallbackAlbumExpansionLimit) {
            try Task.checkCancellation()
            guard collected.count < limit else { break }
            let albumQuery = [URLQueryItem(name: "id", value: summary.id)]
            guard let detail: RealtimeAlbumContainer = try await optionalRealtimeGET(
                method: "getAlbum",
                query: albumQuery
            ),
                  let album = detail.album else { continue }

            let mergedSummary = makeSummary(from: album, fallbackSummary: summary)
            for child in album.song ?? [] {
                guard child.isVideo != true, child.isDir != true,
                      !child.id.isEmpty, seenSongIDs.insert(child.id).inserted else { continue }
                collected.append(buildSong(from: child, album: mergedSummary))
                if collected.count >= limit { break }
            }
        }
        return collected
    }

    private func makeSummary(
        from detail: RealtimeAlbumContainer.LenientAlbumWithSongs,
        fallbackSummary: AlbumSummary?
    ) -> AlbumSummary? {
        if var summary = fallbackSummary {
            if detail.releaseTypes?.value != nil { summary.releaseTypes = detail.releaseTypes }
            if detail.version?.value != nil { summary.version = detail.version }
            if let artists = detail.artists, !artists.isEmpty { summary.artists = artists }
            return summary
        }
        return nil
    }

    private func requestRealtimeSearch(
        query: String,
        songLimit: Int,
        albumLimit: Int,
        artistLimit: Int,
        musicFolderID: String?
    ) async throws -> RealtimeSearchResult3 {
        let items = SubsonicSearch3Policy.realtimeQueryItems(
            query: query,
            songLimit: songLimit,
            albumLimit: albumLimit,
            artistLimit: artistLimit,
            musicFolderID: musicFolderID
        )
        // 仅在查询词确实超长或含特殊分隔符时才探测 `formPost`，省去普通查询额外的 `getOpenSubsonicExtensions` 往返。
        let useFormPost: Bool
        if SubsonicSearch3Policy.queryRequiresFormPostCandidate(query) {
            useFormPost = SubsonicSearch3Policy.prefersFormPost(
                query: query,
                supportsFormPost: await supportsFormPost()
            )
        } else {
            useFormPost = false
        }

        do {
            let container: RealtimeSearch3Container = try await sendRealtimeSearchRequest(
                method: "search3",
                query: items,
                useFormPost: useFormPost
            )
            if let result = container.effectiveResult, !result.isEmpty {
                return result
            }
            // 部分在线桥接代理（如 octo-fiesta 或自建反代网关）仅拦截不带 `.view` 的 `/rest/search3`，
            // 而把 `/rest/search3.view` 透传给本地空库或忽略 POST 表单体；为空时补试一次无 `.view` 的 GET。
            if let extensionless: RealtimeSearch3Container = try await optionalRealtimeGET(
                method: "search3",
                query: items,
                includeViewSuffix: false
            ), let result = extensionless.effectiveResult, !result.isEmpty {
                return result
            }
            if container.effectiveResult != nil
                || !SubsonicSearch3Policy.shouldFallbackToSearch2(
                    isOpenSubsonic: isOpenSubsonic,
                    serverType: serverType
                ) {
                return container.effectiveResult ?? RealtimeSearchResult3(artist: nil, album: nil, song: nil)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch {
            try Self.checkSearchFallback(error)
            // 若 `.view` 或 `POST` 因网关只认 `/rest/search3` (GET) 报 404/405/非包络错误，先试无 `.view` 的 GET `search3`。
            if let extensionless: RealtimeSearch3Container = try await optionalRealtimeGET(
                method: "search3",
                query: items,
                includeViewSuffix: false
            ), let result = extensionless.effectiveResult {
                return result
            }
            guard shouldFallbackRealtimeSearchErrorToSearch2(error) else {
                throw mapRealtimeSearchError(error)
            }
        }

        let fallback: RealtimeSearch2Container = try await sendRealtimeGETWithExtensionlessFallback(
            method: "search2",
            query: items
        )
        return fallback.effectiveResult ?? RealtimeSearchResult3(artist: nil, album: nil, song: nil)
    }

    private func shouldFallbackRealtimeSearchErrorToSearch2(_ error: Error) -> Bool {
        if let failure = error as? HTTPResponseFailure {
            return SubsonicSearch3Policy.shouldFallbackToSearch2(
                isOpenSubsonic: isOpenSubsonic,
                serverType: serverType,
                httpStatusCode: failure.statusCode
            )
        }
        if case let SourceError.connectionFailed(message) = error {
            return SubsonicSearch3Policy.shouldFallbackToSearch2(
                isOpenSubsonic: isOpenSubsonic,
                serverType: serverType,
                errorMessage: message
            )
        }
        return !isOpenSubsonic && !SubsonicSearch3Policy.isNavidromeServer(serverType)
    }

    private func mapRealtimeSearchError(_ error: Error) -> Error {
        if let failure = error as? HTTPResponseFailure {
            if [401, 403].contains(failure.statusCode) {
                return SourceError.authenticationFailed
            }
            return SourceError.connectionFailed("HTTP \(failure.statusCode)")
        }
        return error
    }

    private static func checkSearchFallback(_ error: Error) throws {
        if OperationCancellationPolicy.isCancellation(error) { throw CancellationError() }
        if case SourceError.authenticationFailed = error { throw error }
        let status = (error as? HTTPResponseFailure)?.statusCode ?? (error as? SubsonicHTTPStatusError)?.statusCode
        if status == 401 || status == 403 { throw SourceError.authenticationFailed }
    }

    private func sendRealtimeSearchRequest<C: SubsonicResponseContainer>(
        method: String,
        query: [URLQueryItem],
        useFormPost: Bool
    ) async throws -> C {
        if useFormPost {
            do {
                let posted: C = try await formPostResponseJSON(method, form: query)
                if posted.status == "ok" { return posted }
                if SubsonicResponseCompatibility.isAuthenticationError(posted.error?.code) {
                    throw SourceError.authenticationFailed
                }
            } catch {
                try Self.checkSearchFallback(error)
            }
        }
        return try await sendRealtimeGET(method: method, query: query, includeViewSuffix: true)
    }

    private func optionalRealtimeGET<C: SubsonicResponseContainer>(
        method: String, query: [URLQueryItem], includeViewSuffix: Bool? = nil
    ) async throws -> C? {
        do {
            if let includeViewSuffix {
                return try await sendRealtimeGET(method: method, query: query, includeViewSuffix: includeViewSuffix)
            }
            return try await sendRealtimeGETWithExtensionlessFallback(method: method, query: query)
        } catch {
            try Self.checkSearchFallback(error)
            return nil
        }
    }

    private func sendRealtimeGETWithExtensionlessFallback<C: SubsonicResponseContainer>(
        method: String,
        query: [URLQueryItem]
    ) async throws -> C {
        do {
            return try await sendRealtimeGET(method: method, query: query, includeViewSuffix: true)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Self.checkSearchFallback(error)
            if let fallback: C = try await optionalRealtimeGET(method: method, query: query, includeViewSuffix: false) {
                return fallback
            }
            throw error
        }
    }

    private func sendRealtimeGET<C: SubsonicResponseContainer>(
        method: String,
        query: [URLQueryItem],
        includeViewSuffix: Bool
    ) async throws -> C {
        guard let viewURL = buildRESTURL(method: method, query: query) else {
            throw SourceError.connectionFailed("Invalid URL for \(method)")
        }
        let targetURL: URL
        if includeViewSuffix {
            targetURL = viewURL
        } else if var components = URLComponents(url: viewURL, resolvingAgainstBaseURL: false),
                  components.path.hasSuffix("/\(method).view") {
            components.path = String(components.path.dropLast(".view".count))
            targetURL = FormSafeQueryURLBuilder.url(from: components) ?? viewURL
        } else {
            targetURL = viewURL
        }

        let executor = ServerRequestScheduler.shared.executor(baseURL: baseURL, account: "subsonic:" + username)
        let (data, response) = try await executor.execute(replay: .idempotent) { [session] in
            try await TrustedHTTPTransport.data(from: targetURL, session: session)
        }
        try validate(response)
        let normalized = SubsonicRealtimePayloadNormalizer.normalizeData(data)
        let envelope = try JSONDecoder().decode(RealtimeSearchEnvelope<C>.self, from: normalized)
        let container = envelope.subsonicResponse
        guard container.status == "ok" else {
            throw Self.error(from: container.error)
        }
        return container
    }
}

private struct SubsonicArtistAlbumsContainer: SubsonicResponseContainer {
    struct ArtistWithAlbums: Decodable {
        let album: SubsonicLossyList<AlbumSummary>?
    }
    let status: String
    let error: SubsonicError?
    let artist: ArtistWithAlbums?
}

extension SubsonicSource: ServerSongPathProvidingConnector {
    func fetchServerFilePath(for path: String) async throws -> String? {
        guard let id = SubsonicStreamResolver.songID(from: path) else { return nil }
        try await connect()
        if !profile.usesAPIKey, serverType?.lowercased() == "navidrome" {
            do {
                if let nativePath = try await withNavidromeAdmin({ session, url, load in
                    try await NavidromeAdmin.songPath(id: id, baseURL: url, session: &session, load: load)
                }) {
                    return nativePath
                }
            } catch where OperationCancellationPolicy.isCancellation(error) {
                throw error
            } catch {
                // 原生接口不可达、未开放或响应结构不符时回退标准 Subsonic getSong。
            }
        }
        let response: GetSongContainer = try await requestJSON(
            "getSong",
            query: [URLQueryItem(name: "id", value: id)]
        )
        return SongPathPresentationPolicy.providerPath(response.song?.path)
    }

    /// 对未开启 `ReportRealPath` 的密码登录 Navidrome,按当前批次从 `/api/song` 读取真实路径;
    /// 已返回绝对路径、使用 API Key 或原生接口不可用时原样回退 `child.path`。
    func resolvingNavidromeRealPaths(in children: [SubsonicChild]) async -> [SubsonicChild] {
        let pathsByID = await navidromeRealPaths(for: children)
        guard !pathsByID.isEmpty else { return children }
        var resolved = children
        for index in resolved.indices {
            if let realPath = pathsByID[resolved[index].id] {
                resolved[index].path = realPath
            }
        }
        return resolved
    }

    func navidromeRealPaths(for children: [SubsonicChild]) async -> [String: String] {
        guard !children.isEmpty,
              !profile.usesAPIKey,
              !navidromeNativeSongPathsUnavailable,
              serverType?.lowercased() == "navidrome" else {
            return [:]
        }
        let targetIDs = children.compactMap { child -> String? in
            guard child.isVideo != true,
                  !child.id.isEmpty,
                  !SongPathPresentationPolicy.isAbsoluteServerPath(child.path) else {
                return nil
            }
            return child.id
        }
        guard !targetIDs.isEmpty else { return [:] }
        do {
            return try await withNavidromeAdmin { session, url, load in
                try await NavidromeAdmin.songPaths(ids: targetIDs, baseURL: url, session: &session, load: load)
            }
        } catch where OperationCancellationPolicy.isCancellation(error) || Task.isCancelled {
            return [:]
        } catch {
            navidromeNativeSongPathsUnavailable = true
            return [:]
        }
    }
}

extension SubsonicSource {
    func fetchNowPlaying() async throws -> [ServerNowPlayingEntry] {
        try await connect()
        guard let url = buildRESTURL(method: "getNowPlaying", query: []) else {
            throw SourceError.connectionFailed("Invalid URL for getNowPlaying")
        }
        let executor = ServerRequestScheduler.shared.executor(baseURL: baseURL, account: "subsonic:" + username)
        let (data, response) = try await executor.execute(replay: .idempotent) { [session] in
            try await TrustedHTTPTransport.data(from: url, session: session)
        }
        try validate(response)
        return try ServerNowPlayingParser.parse(data: data)
    }
}
