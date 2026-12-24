import Foundation
import MusicKit
import Observation
import PrimuseKit

/// Apple Music 目录里和一首歌、一张专辑挨着的东西:相似艺人与本人的热门曲、按歌名歌手对上的
/// 同一首、按专辑名艺人对上的专辑和它的全部曲目。只问 MusicKit 目录,不碰曲库;手机、Mac 的
/// 目录续播与专辑补全和电视的同名功能共用这一份。怎么拼成一批在 `AppleMusicCatalogContinuationPolicy`。
enum AppleMusicCatalogNeighbors {
    enum ArtistInsightError: Error { case authorizationRequired }

    static func artistInsight(matchingName name: String) async throws -> LibraryInsightImportedDraft? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !TagCleanupPolicy.isPlaceholder(name) else { return nil }
        try Task.checkCancellation()
        let status = MusicAuthorization.currentStatus == .notDetermined
            ? await MusicAuthorization.request() : MusicAuthorization.currentStatus
        guard status == .authorized else { throw ArtistInsightError.authorizationRequired }
        var search = MusicCatalogSearchRequest(term: name, types: [MusicKit.Artist.self])
        search.limit = 10
        let artists = Array(try await search.response().artists)
        guard let index = AppleMusicCatalogContinuationPolicy.uniqueArtistMatchIndex(name: name, in: artists.map(\.name)) else {
            return nil
        }
        try Task.checkCancellation()
        let request = MusicCatalogResourceRequest<MusicKit.Artist>(matching: \.id, equalTo: artists[index].id)
        guard let artist = try await request.response().items.first else { return nil }
        return artistInsightDraft(standard: artist.editorialNotes?.standard, short: artist.editorialNotes?.short,
                                  genres: artist.genreNames ?? [], url: artist.url)
    }

    static func artistInsightDraft(standard: String?, short: String?, genres: [String], url: URL?) -> LibraryInsightImportedDraft? {
        let summary = [standard, short].compactMap { $0 }.map { text in
            let paragraphs = text.replacingOccurrences(of: #"(?i)</p\s*>"#, with: "\n\n", options: .regularExpression)
            return LibraryInsightEditing.normalizedSummary(
                LibraryInsightNFO.plainText(fromMarkup: paragraphs).replacingOccurrences(of: "&apos;", with: "'")
            )
        }.first { !$0.isEmpty }
        guard let summary else { return nil }
        return LibraryInsightImportedDraft(summary: summary, tags: genres, sourceLabel: "Apple Music", sourceURL: url)
    }

    static func albumInsight(matchingTitle title: String, artist: String) async throws -> LibraryInsightImportedDraft? {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !artist.isEmpty, !TagCleanupPolicy.isPlaceholder(artist) else { return nil }
        try Task.checkCancellation()
        let status = MusicAuthorization.currentStatus == .notDetermined
            ? await MusicAuthorization.request() : MusicAuthorization.currentStatus
        guard status == .authorized else { throw ArtistInsightError.authorizationRequired }
        var search = MusicCatalogSearchRequest(term: "\(title) \(artist)", types: [MusicKit.Album.self])
        search.limit = 10
        let albums = Array(try await search.response().albums)
        guard let index = AppleMusicCatalogContinuationPolicy.uniqueAlbumMatchIndex(
            title: title, artist: artist,
            in: albums.map { .init(id: $0.id.rawValue, title: $0.title, artist: $0.artistName) }
        ) else { return nil }
        try Task.checkCancellation()
        let request = MusicCatalogResourceRequest<MusicKit.Album>(matching: \.id, equalTo: albums[index].id)
        guard let album = try await request.response().items.first else { return nil }
        return artistInsightDraft(standard: album.editorialNotes?.standard, short: album.editorialNotes?.short,
                                  genres: album.genreNames, url: album.url)
    }

    /// 相似艺人(按目录给的顺序)与本人的热门曲,每位一组。本人那组排在第二,
    /// 轮流取时开头是一首别人的,接着才是本人的。`seed` 得是目录曲,资料库条目没有这些关系。
    static func artistTopSongs(around seed: MusicKit.Song) async -> [[MusicKit.Song]] {
        typealias Policy = AppleMusicCatalogContinuationPolicy
        do {
            guard let seedArtist = try await seed.with([.artists]).artists?.first else { return [] }
            let detailed = try await seedArtist.with([.topSongs, .similarArtists])
            let similarIDs = Array((detailed.similarArtists.map { Array($0) } ?? [])
                .prefix(Policy.similarArtistLimit)
                .map(\.id))
            var lists: [[MusicKit.Song]] = []
            if !similarIDs.isEmpty {
                var request = MusicCatalogResourceRequest<MusicKit.Artist>(matching: \.id, memberOf: similarIDs)
                request.properties = [.topSongs]
                let artists = try await request.response().items
                // 一次批量查回来不保证按请求的顺序,按相似度排回去。
                var byID: [MusicItemID: MusicKit.Artist] = [:]
                for artist in artists where byID[artist.id] == nil { byID[artist.id] = artist }
                lists = similarIDs.compactMap { id in
                    guard let songs = byID[id]?.topSongs else { return nil }
                    return Array(songs.prefix(Policy.topSongsPerArtist))
                }
            }
            let own = Array((detailed.topSongs.map { Array($0) } ?? []).prefix(Policy.topSongsPerArtist))
            if !own.isEmpty { lists.insert(own, at: min(1, lists.count)) }
            return lists.filter { !$0.isEmpty }
        } catch {
            plog("♾️ Apple Music artist lookup failed for '\(seed.title)': \(error.localizedDescription)")
            return []
        }
    }

    /// 目录里按「歌名 歌手」搜,只认歌名、歌手都对得上的那一条。
    static func song(matchingTitle title: String, artist: String) async -> MusicKit.Song? {
        var request = MusicCatalogSearchRequest(term: "\(title) \(artist)", types: [MusicKit.Song.self])
        request.limit = 5
        guard let songs = try? await Array(request.response().songs),
              let index = AppleMusicCatalogContinuationPolicy.matchIndex(
                title: title,
                artist: artist,
                in: songs.map(candidate)
              ) else { return nil }
        return songs[index]
    }

    /// 目录里按「专辑名 艺人」搜,只认专辑名、艺人都对得上的那一张。
    static func album(matchingTitle title: String, artist: String) async -> MusicKit.Album? {
        guard !title.isEmpty, !artist.isEmpty else { return nil }
        var request = MusicCatalogSearchRequest(term: "\(title) \(artist)", types: [MusicKit.Album.self])
        request.limit = 5
        guard let albums = try? await Array(request.response().albums),
              let index = AppleMusicCatalogContinuationPolicy.matchIndex(
                title: title,
                artist: artist,
                in: albums.map {
                    AppleMusicCatalogContinuationPolicy.Candidate(
                        id: $0.id.rawValue, title: $0.title, artist: $0.artistName
                    )
                }
              ) else { return nil }
        return albums[index]
    }

    /// 曲库艺人的照片:目录里按名字搜艺人,只认名字完全一样且只有一位的那位
    /// (`uniqueArtistMatchIndex`)。没授权、没搜到、对不上都给 nil。
    static func artistArtworkURL(matchingName name: String, side: Int) async -> URL? {
        guard MusicAuthorization.currentStatus == .authorized,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var request = MusicCatalogSearchRequest(term: name, types: [MusicKit.Artist.self])
        request.limit = 10
        guard let artists = try? await Array(request.response().artists),
              let index = AppleMusicCatalogContinuationPolicy.uniqueArtistMatchIndex(
                name: name,
                in: artists.map(\.name)
              ) else { return nil }
        return artists[index].artwork?.url(width: side, height: side)
    }

    /// 专辑的全部曲目(只要歌,不要 MV)。曲目多的专辑分批给,一批批取完。
    static func tracks(of album: MusicKit.Album) async -> [MusicKit.Song] {
        do {
            guard var batch = try await album.with([.tracks]).tracks else { return [] }
            var songs: [MusicKit.Song] = []
            while true {
                for track in batch {
                    if case .song(let song) = track { songs.append(song) }
                }
                guard batch.hasNextBatch, songs.count < 500,
                      let next = try await batch.nextBatch() else { break }
                batch = next
            }
            return songs
        } catch {
            plog("⚠️Apple Music album tracks failed for '\(album.title)': \(error.localizedDescription)")
            return []
        }
    }

    static func candidate(_ song: MusicKit.Song) -> AppleMusicCatalogContinuationPolicy.Candidate {
        .init(id: song.id.rawValue, title: song.title, artist: song.artistName)
    }
}

/// 曲库里 Apple Music 各行的身份索引:正在放的目录歌在曲库里是哪一行。播放页、迷你条、车机每次重绘都会问好几遍。
/// 只跟这个源自己的行走,别的源扫描入库、读标签都不动它;在主线程外重建,建好之前用旧的那份,
/// 还没落库的几行按批次补进去。
@MainActor
@Observable
final class AppleMusicLibraryRowIndex {
    /// 索引换了一份或刚落后时加一:读过它的页面据此重算一次。
    private(set) var revision = 0
    @ObservationIgnored private var index = AppleMusicTrackIdentityIndex()
    @ObservationIgnored private var hasBuilt = false
    @ObservationIgnored private var isStale = true
    @ObservationIgnored private var rebuildsAtOnce = false
    @ObservationIgnored private var overlaidSequence: UInt64?
    @ObservationIgnored private var rebuild: Task<Void, Never>?
    @ObservationIgnored private weak var revisions: LibraryCatalogRevisions?

    init() {}
}

extension AppleMusicLibraryRowIndex {
    /// 还没落库的行多于这个数(整库同步正在入库)时不逐行补,等落库后那次重建。
    nonisolated private static let overlaidRowLimit = 1_000
    /// 这个源正一批一批入库时,两次重建之间至少隔这么久。
    nonisolated private static let rebuildInterval: Duration = .seconds(2)

    /// 此刻的答案,不等重建。
    func rowID(for identity: AppleMusicTrackIdentity, in library: MusicLibrary) -> String? {
        _ = revision
        refresh(in: library)
        return index.canonicalID(for: identity)
    }

    /// 系统播放器只给了歌名和副标题时查:副标题可能是歌手、「歌手 — 专辑」,也可能没有。只剩一首对得上才算。
    func rowID(named title: String, subtitle: String?, in library: MusicLibrary) -> String? {
        _ = revision
        refresh(in: library)
        let found = index.plausibleIDs(for: AppleMusicTrackIdentity(itemID: "", title: title, artist: subtitle))
        return found.agrees && found.ids.count == 1 ? found.ids.first : nil
    }

    /// 查不到时等索引跟上曲库再查一次:用户点了喜欢、刮削,不能因为索引落后就当曲库里没有这首。
    func settledRowID(for identity: AppleMusicTrackIdentity, in library: MusicLibrary) async -> String? {
        // 正在跑的那一趟可能起步早于最近的改动,落空时再等一趟。
        for _ in 0..<2 {
            if let found = rowID(for: identity, in: library) { return found }
            guard let running = rebuild else { return nil }
            rebuildsAtOnce = true
            await running.value
        }
        return rowID(for: identity, in: library)
    }

    /// 曲库刚被整份换过,通知还没到:当作落后。
    func invalidate() {
        isStale = true
    }

    private func refresh(in library: MusicLibrary) {
        guard let host = library.catalogHost else { return }
        if revisions !== host.revisions { follow(host.revisions) }
        if isStale, rebuild == nil,
           let catalog = library.authoritativeCatalogLookup?.catalog
            ?? library.lookupOutsideTheModel?.catalog ?? host.mirror.caughtUpCatalog {
            startRebuild(from: catalog)
        }
        overlayUnwrittenRows(host.pendingWrites)
    }

    private func follow(_ revisions: LibraryCatalogRevisions) {
        self.revisions = revisions
        isStale = true
        revisions.addListener { [weak self] change in
            guard let self else { return false }
            guard change.invalidatesEverything
                    || change.touchedSourceIDs?.contains(AppleMusicLibraryIdentity.sourceID) != false,
                  !self.isStale else { return true }
            self.isStale = true
            self.revision &+= 1
            return true
        }
    }

    private func startRebuild(from catalog: LibraryCatalog) {
        let waits = hasBuilt
        rebuild = Task { [weak self] in
            let start = ContinuousClock.now
            while waits, self?.rebuildsAtOnce == false, start.duration(to: .now) < Self.rebuildInterval {
                try? await Task.sleep(for: .milliseconds(100))
            }
            self?.isStale = false
            let fresh = await Task.detached(priority: .utility) { () -> AppleMusicTrackIdentityIndex? in
                var index = AppleMusicTrackIdentityIndex()
                do {
                    try catalog.forEachSong(.source(AppleMusicLibraryIdentity.sourceID)) { _, song in
                        index.upsert(Self.identity(song))
                        return true
                    }
                    return index
                } catch {
                    return nil
                }
            }.value
            guard let self else { return }
            self.rebuild = nil
            self.rebuildsAtOnce = false
            guard let fresh else {
                self.isStale = true
                return
            }
            self.index = fresh
            self.hasBuilt = true
            self.overlaidSequence = nil
            self.revision &+= 1
        }
    }

    private func overlayUnwrittenRows(_ pending: LibraryPendingSongWrites) {
        let sequence = pending.lastSequence
        guard sequence != overlaidSequence else { return }
        let count = pending.pendingCount
        guard count > 0, count <= Self.overlaidRowLimit else { return }
        overlaidSequence = sequence
        for case .present(let song) in pending.pendingLookups().values
        where song.sourceID == AppleMusicLibraryIdentity.sourceID {
            index.upsert(Self.identity(song))
        }
    }

    nonisolated static func identity(_ song: PrimuseKit.Song) -> AppleMusicTrackIdentity {
        AppleMusicTrackIdentity(
            itemID: song.id,
            alternateIDs: [song.filePath],
            title: song.title,
            artist: song.artistName,
            album: song.albumTitle,
            duration: song.duration > 0 ? song.duration : nil
        )
    }
}
