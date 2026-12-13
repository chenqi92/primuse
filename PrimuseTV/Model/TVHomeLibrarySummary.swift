#if os(tvOS)
import Foundation
import Observation
import PrimuseKit

/// 首页 body 要的曲库概况:可见音乐首数、可见专辑数、库内顺序里第一首音乐与第一张有音乐的专辑(没有推荐专辑时的
/// 封面故事),那张专辑的曲目,画一首歌时那一行数据的总时长。
///
/// 以前首页每求值一次都在主线程上数一遍目录(`songCount`、专辑数)、从头解码歌直到遇到有专辑的那首;冷启动那一连串
/// 重画、动一次焦点都要排着读目录。现在按目录修订在主线程外读一次,body 只读答案:目录变了先给上一份,新的落地再重画。
/// 冷启动还没有任何答案时是「在读」,首页显示「加载中」,不先画「没有音乐」再跳出内容。
/// 打头那张专辑当封面故事时,大封面借哪一首歌在同一次读里一并读好(`TVAlbumArtworkSongs.Seed`)。
@MainActor
@Observable
final class TVHomeLibrarySummary {
    private(set) var answer: Answer?
    @ObservationIgnored private var requested: Token?
    /// 这一版目录上没读出来:不在每次重画时反复重读,目录一变再读。
    @ObservationIgnored private var failed: Token?
    /// 首页「最近添加」「为你推荐」两排的专辑:各排的查询重,与概况分开读(不拖慢封面故事),见 `TVHomeAlbumRow`。
    @ObservationIgnored let recentlyAddedRow = TVHomeAlbumRow(.recentlyAdded)
    @ObservationIgnored let recommendedRow = TVHomeAlbumRow(.lastAlbums)

    init() {}
}

extension TVHomeLibrarySummary {
    struct Token: Equatable, Sendable {
        let host: ObjectIdentifier
        let songs: UInt64
    }

    struct Answer: Equatable, Sendable {
        let token: Token
        let musicSongCount: Int
        let albumCount: Int
        /// 第一首可见音乐(库内顺序),只有歌、没有专辑时的封面故事用它。
        let leadingSong: Song?
        /// 库内顺序里第一首有专辑的可见音乐所在的那张可见专辑;没有时 nil。
        let leadingAlbum: Album?
        /// 那张专辑在目录里的曲目 id(按碟号、曲号,同 `LibraryCatalogReader.albumSongIDs(albumID:)`):它当封面故事时
        /// 首页数曲目、判断画不画专辑都用它,不在 body 里从目录取整张专辑。没有打头的专辑、或它的曲目没读出来时 nil
        /// (首页照旧现问)。
        // crash-pattern: allow song-id-collection-property 一张专辑的曲目,至多 LibraryScale.maxMaterializedRows 首
        let leadingAlbumSongIDs: [String]?
        /// 可见音乐的总时长:有歌、却画不出专辑(没有专辑,或打头那张没有歌)时封面故事画一首歌,那一行数据要它;
        /// 只在这时读(要把歌曲表加一遍),否则 nil。
        let totalMusicDuration: TimeInterval?

        /// 与 `TVStore.musicSongCount`、`visibleAlbumCount`、`firstVisibleMusicSong()`、`firstVisibleAlbum()`、
        /// `songIDs(forAlbum:)`、`totalMusicDuration` 同步读的同一套查询。打头那张专辑的行一并带回,给它的大封面借歌用。
        nonisolated static func read(
            _ catalog: LibraryCatalog, token: Token, rowCache: LibraryRowCache
        ) throws -> (answer: Answer, leadingAlbumRows: [String: [Song]]) {
            let musicSongCount = try catalog.songCount(.visibleMusic)
            let albumCount = try catalog.albumCount(visibleOnly: true)
            var leadingSong: Song?
            var leadingAlbumID: String?
            try catalog.forEachSong(.visibleMusic) { _, song in
                if leadingSong == nil { leadingSong = song }
                guard let id = song.albumID, !id.isEmpty else { return true }
                leadingAlbumID = id
                return false
            }
            let leadingAlbum = try leadingAlbumID.flatMap { try catalog.visibleAlbum(id: $0) }
            // 这一张的行只是顺带读的:读不出来不连累概况本身,首页照旧现问它的曲目、卡片照旧自己借封面。
            let rows = leadingAlbum.flatMap {
                try? TVAlbumArtworkSongs.rows(albumIDs: [$0.id], in: catalog, rowCache: rowCache)
            } ?? [:]
            let leadingAlbumSongIDs = leadingAlbum.flatMap { rows[$0.id] }?.map(\.id)
            // 同 `TVHomeHeroPolicy.content`:有歌、画不出专辑时画歌(打头那张的曲目没读出来时也读上,宁可多读)。
            let drawsSong = musicSongCount > 0 && (albumCount == 0 || leadingAlbumSongIDs?.isEmpty != false)
            let totalMusicDuration: TimeInterval? = try drawsSong ? catalog.aggregates(.visibleMusic).totalDuration : nil
            let answer = Answer(
                token: token, musicSongCount: musicSongCount, albumCount: albumCount,
                leadingSong: leadingSong, leadingAlbum: leadingAlbum, leadingAlbumSongIDs: leadingAlbumSongIDs,
                totalMusicDuration: totalMusicDuration
            )
            return (answer, rows)
        }
    }

    enum Lookup: Equatable {
        /// 这一版目录的答案,或新的一版还在读时的上一份。
        case answered(Answer)
        /// 第一份还在读。
        case pending
        /// 目录此刻读不了,或这一版没读出来、也没有上一份:调用方照旧同步算(目录读不了时多半一行都不读)。
        case unavailable
    }

    /// body 里调用:有答案给答案;对不上当前这一版目录时在主线程外读,读完 `answer` 一变,读了它的视图重画。
    /// 同一时刻只有一份在读:读完时目录又变了(扫描入库一批一变),等一会儿接着读最新的一版,不叠着读。
    func lookup(library: MusicLibrary) -> Lookup {
        let last = answer
        guard let host = library.catalogHost, host.revisions.isReadable else {
            return last.map(Lookup.answered) ?? .unavailable
        }
        let token = Token(host: ObjectIdentifier(host), songs: host.revisions.songs)
        // 换了一个曲库(不会发生在同一个 `TVStore` 上)时不拿别的曲库的数。
        let usable = last?.token.host == token.host ? last : nil
        if let usable, usable.token == token { return .answered(usable) }
        if failed != token, requested == nil {
            requested = token
            Task { [weak self] in await self?.read(library: library, host: host, startingAt: token) }
        }
        if let usable { return .answered(usable) }
        return failed == token ? .unavailable : .pending
    }

    private func read(library: MusicLibrary, host: LibraryCatalogHost, startingAt first: Token) async {
        var token = first
        defer { requested = nil }
        while true {
            let asked = token
            let rowCache = host.reader.rowCache
            // 打头那张专辑的大封面借哪一首:读之前记下待写登记与曲库此刻的代(见 `TVAlbumArtworkSongs.Seed`)。
            let seed = TVAlbumArtworkSongs.Seed(library: library)
            let read: (answer: Answer, leadingAlbumRows: [String: [Song]])?
            do {
                read = try await host.reader.read { catalog in try Answer.read(catalog, token: asked, rowCache: rowCache) }
            } catch {
                plog("TV home library summary read failed (\(error))")
                read = nil
            }
            guard let read else {
                failed = token
                return
            }
            if answer?.token.host != token.host || (answer?.token.songs ?? 0) < token.songs {
                // 先记卡片借封面的那首,再换答案:封面故事第一次画出来就命中。
                seed?.plant(read.leadingAlbumRows, library: library)
                answer = read.answer
            }
            let latest = Token(host: token.host, songs: host.revisions.songs)
            guard host.revisions.isReadable, latest != token else { return }
            try? await Task.sleep(for: .milliseconds(300))
            token = Token(host: token.host, songs: host.revisions.songs)
            requested = token
        }
    }
}

extension TVStore {
    /// 首页的曲库概况(见 `TVHomeLibrarySummary`)。body 里读,不读目录。
    var homeLibrarySummary: TVHomeLibrarySummary.Lookup {
        homeLibrarySummaryCache.lookup(library: library)
    }

    /// 同 `firstVisibleAlbum()`,只是「库内顺序里第一首有专辑的歌所在的专辑」用主线程外读好的那张,body 里不从头解码歌。
    func firstVisibleAlbum(leading summary: TVHomeLibrarySummary.Answer) -> TVAlbum? {
        _ = libraryContentRevision
        _ = albumArtworkPaletteRevision
        if let wall = catalogAlbumWall?.wall, wall.rows.count > 0 {
            let first = wall.rows.element(at: 0)
            if first.songCount > 0 { return albumMapper.map(first) }
        }
        if let album = summary.leadingAlbum { return albumMapper.map(album) }
        // 一首有专辑的音乐都没有(或那张专辑此刻不可见):照旧在专辑墙里找,这时专辑墙多半是空的。
        return albums.first(where: { !songIDs(forAlbum: $0.id).isEmpty }) ?? albums.first
    }
}
#endif
