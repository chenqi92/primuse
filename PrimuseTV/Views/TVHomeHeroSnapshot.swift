#if os(tvOS)
import SwiftUI
import PrimuseKit

/// 首页封面故事这一屏要的所有值,每次 `TVHomeView.body` 求值只算一遍。
///
/// 以前这些值是一串计算属性,互相引用:一个 body 里 `candidateAlbum`(每次要读专辑曲目、两份整库计数)
/// 被重复求值几十遍。这里按原来同样的规则只算一次,值不变。
struct TVHomeHeroSnapshot {
    let content: TVHomeHeroPolicy.Content
    let albumPick: AlbumRecommendation?
    let candidateAlbum: TVAlbum?
    // crash-pattern: allow song-id-collection-property 候选专辑自己的曲目 id,一张专辑的曲数
    let candidateSongIDs: [String]
    let totalSongCount: Int
    let hero: TVAlbum
    let heroAlbum: TVAlbum?
    let heroSong: TVSong?
    let reason: String?
    let eyebrow: String
    /// 可见专辑数(「最近添加」那一排画不画)。
    let albumCount: Int
    /// 有没有曲库(音乐或专辑)。
    let hasRealLibrary: Bool
    /// 曲库概况还在读(冷启动第一次):首页显示「加载中」,不当成没有曲库。
    var isLoading = false
    /// 画一首歌时那一行数据的总时长:概况里主线程外读好的那一份;nil 时现问(`TVStore.totalMusicDuration`)。
    var musicDuration: TimeInterval?

    @MainActor static let placeholder = TVAlbum(id: "_", title: "Primuse", artist: "", year: 0,
                                     tint: TVColor.brand, tint2: .black, glyph: "♪")

    #if DEBUG
    @MainActor private static var builds = 0
    #endif

    /// 首页 body 用:曲库概况(首数、专辑数、打头的歌与专辑、那张专辑的曲目、画歌时的总时长)取主线程外读好的那一份
    /// (`TVHomeLibrarySummary`),body 里不数目录、不从头解码歌、不取整张专辑。第一份还在读时是「加载中」;目录此刻读不了时
    /// 照旧同步算(那时多半一行都不读),只有曲库还在发布的那一段也显示「加载中」(`showsLoadingWhileUnreadable`)。
    @MainActor
    static func current(store: TVStore) -> TVHomeHeroSnapshot {
        switch store.homeLibrarySummary {
        case .answered(let summary):
            var snapshot = make(
                store: store, totalSongCount: summary.musicSongCount, albumCount: summary.albumCount,
                firstAlbum: { store.firstVisibleAlbum(leading: summary) },
                firstSong: { summary.leadingSong.map(store.songMapper.map) },
                songIDs: { albumID in
                    // 打头那张专辑的曲目在概况里一并读好了,这里只按 id 问一遍可不可见(同 `songIDs(forAlbum:)`)。
                    guard albumID == summary.leadingAlbum?.id, let ids = summary.leadingAlbumSongIDs else {
                        return store.songIDs(forAlbum: albumID)
                    }
                    return ids.filter { store.isVisibleSong($0) }
                }
            )
            snapshot.musicDuration = summary.totalMusicDuration
            return snapshot
        case .pending:
            return loading
        case .unavailable:
            let waits = showsLoadingWhileUnreadable(
                catalogReadable: store.library.catalogHost?.revisions.isReadable,
                libraryReady: store.library.isReady, preparingContent: store.isPreparingLibraryContent
            )
            return waits ? loading : make(store: store)
        }
    }

    /// 曲库概况读不了(`unavailable`)时首页显示「加载中」而不同步算:有目录、目录还没宣布可读、曲库还在发布
    /// (没就绪,或刚就绪、查找表还没跟上)。这一段首页没有曲库时本来就是「加载中」;同步那一路此刻要么一行都读不出,
    /// 要么在主线程上读还没宣布可读的目录(内容随后由概况带来)。曲库发布好以后照旧同步算(目录读不了时多半一行都不读),
    /// 「没有音乐」的空态照旧出现;没有目录(`nil`)时也照旧同步算(不读目录)。
    static func showsLoadingWhileUnreadable(catalogReadable: Bool?, libraryReady: Bool, preparingContent: Bool) -> Bool {
        catalogReadable == false && (!libraryReady || preparingContent)
    }

    @MainActor
    private static var loading: TVHomeHeroSnapshot {
        TVHomeHeroSnapshot(
            content: .empty, albumPick: nil, candidateAlbum: nil, candidateSongIDs: [], totalSongCount: 0,
            hero: placeholder, heroAlbum: nil, heroSong: nil, reason: nil,
            eyebrow: PMString("ext.tv.home.tonightsPick"), albumCount: 0, hasRealLibrary: false, isLoading: true
        )
    }

    /// 同步读目录的那一版(各个数、打头的专辑当场读):目录读不了时首页用它,测试拿它对照。
    @MainActor
    static func make(store: TVStore) -> TVHomeHeroSnapshot {
        make(
            store: store, totalSongCount: store.musicSongCount, albumCount: store.visibleAlbumCount,
            firstAlbum: { store.firstVisibleAlbum() }, firstSong: { store.firstVisibleMusicSong() },
            songIDs: { store.songIDs(forAlbum: $0) }
        )
    }

    @MainActor
    private static func make(
        store: TVStore, totalSongCount total: Int, albumCount: Int,
        firstAlbum: () -> TVAlbum?, firstSong visibleSong: () -> TVSong?, songIDs: (String) -> [String]
    ) -> TVHomeHeroSnapshot {
        #if DEBUG
        builds += 1
        // 首页每动一次焦点就求值一遍:隔一百次记一行,够看出频率,不刷日志。
        if builds % 100 == 0 { plog("TV tv.homeBody.heroChains=\(builds)") }
        #endif
        let pick = AlbumRecommendationService.shared.currentPick.flatMap {
            songIDs($0.albumID).isEmpty ? nil : $0
        }
        let candidate: TVAlbum? = {
            if let pick, let album = store.album(pick.albumID) { return album }
            return firstAlbum()
        }()
        let candidateSongIDs = candidate.map { songIDs($0.id) } ?? []
        let content = TVHomeHeroPolicy.content(
            totalSongCount: total, albumCount: albumCount, candidateAlbumSongCount: candidateSongIDs.count
        )
        let firstSong = content == .song ? visibleSong() : nil
        let hero: TVAlbum
        switch content {
        case .album:
            hero = candidate ?? placeholder
        case .song:
            if let song = firstSong {
                let palette = store.artworkColors(forSongID: song.id)
                hero = TVAlbum(
                    id: "song:\(song.id)",
                    title: song.title,
                    artist: song.artist,
                    year: 0,
                    tint: palette?.primary ?? TVColor.brand,
                    tint2: palette?.secondary ?? Color(hex: "#1f3a5b"),
                    glyph: song.title.isEmpty ? "♪" : String(song.title.prefix(1))
                )
            } else {
                hero = placeholder
            }
        case .empty:
            hero = placeholder
        }
        let reason: String? = {
            guard content == .album, let pick, pick.albumID == candidate?.id else { return nil }
            return pick.reason.text
        }()
        let eyebrow: String = {
            guard content == .album, pick != nil, let moment = AlbumRecommendationService.shared.moment else {
                return PMString("ext.tv.home.tonightsPick")
            }
            return moment.title
        }()
        return TVHomeHeroSnapshot(
            content: content, albumPick: pick, candidateAlbum: candidate, candidateSongIDs: candidateSongIDs,
            totalSongCount: total, hero: hero, heroAlbum: content == .album ? candidate : nil,
            heroSong: firstSong, reason: reason, eyebrow: eyebrow, albumCount: albumCount,
            hasRealLibrary: VisibleLibraryPresencePolicy.hasContent(songCount: total, albumCount: albumCount)
        )
    }

    var displayedSongCount: Int {
        TVHomeHeroPolicy.displayedSongCount(
            for: content, totalSongCount: totalSongCount, candidateAlbumSongCount: candidateSongIDs.count
        )
    }

    /// 封面故事下面那一行数据:年份、首数、时长。只在这一屏真的画出来时才算(时长要逐首读)。
    @MainActor
    func facts(store: TVStore) -> [String] {
        var facts: [String] = []
        if let date = hero.releaseDateText { facts.append(date) }
        facts.append(PMString("ext.tv.songsCount", displayedSongCount))
        let duration: Double
        switch content {
        case .album:
            if let albumDuration = store.library.visibleAlbum(id: hero.id)?.totalDuration, albumDuration > 0 {
                duration = albumDuration
            } else {
                duration = candidateSongIDs.reduce(0) { $0 + (store.library.visibleSong(id: $1)?.duration ?? 0) }
            }
        case .song: duration = musicDuration ?? store.totalMusicDuration
        case .empty: duration = 0
        }
        let mins = (duration / 60).finiteInt()
        if mins > 0 { facts.append(PMString("ext.tv.minCount", mins)) }
        return facts
    }
}
#endif
