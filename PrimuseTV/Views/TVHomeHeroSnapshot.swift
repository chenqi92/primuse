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

    @MainActor static let placeholder = TVAlbum(id: "_", title: "Primuse", artist: "", year: 0,
                                     tint: TVColor.brand, tint2: .black, glyph: "♪")

    #if DEBUG
    @MainActor private static var builds = 0
    #endif

    @MainActor
    static func make(store: TVStore) -> TVHomeHeroSnapshot {
        #if DEBUG
        builds += 1
        // 首页每动一次焦点就求值一遍:隔一百次记一行,够看出频率,不刷日志。
        if builds % 100 == 0 { plog("TV tv.homeBody.heroChains=\(builds)") }
        #endif
        let pick = AlbumRecommendationService.shared.currentPick.flatMap {
            store.songIDs(forAlbum: $0.albumID).isEmpty ? nil : $0
        }
        let candidate: TVAlbum? = {
            if let pick, let album = store.album(pick.albumID) { return album }
            return store.firstVisibleAlbum()
        }()
        let songIDs = candidate.map { store.songIDs(forAlbum: $0.id) } ?? []
        let total = store.musicSongCount
        let content = TVHomeHeroPolicy.content(
            totalSongCount: total, albumCount: store.visibleAlbumCount, candidateAlbumSongCount: songIDs.count
        )
        let firstSong = content == .song ? store.firstVisibleMusicSong() : nil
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
            content: content, albumPick: pick, candidateAlbum: candidate, candidateSongIDs: songIDs,
            totalSongCount: total, hero: hero, heroAlbum: content == .album ? candidate : nil,
            heroSong: firstSong, reason: reason, eyebrow: eyebrow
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
        if hero.year > 0 { facts.append("\(hero.year)") }
        facts.append(PMString("ext.tv.songsCount", displayedSongCount))
        let duration: Double
        switch content {
        case .album:
            if let albumDuration = store.library.visibleAlbum(id: hero.id)?.totalDuration, albumDuration > 0 {
                duration = albumDuration
            } else {
                duration = candidateSongIDs.reduce(0) { $0 + (store.library.visibleSong(id: $1)?.duration ?? 0) }
            }
        case .song: duration = store.totalMusicDuration
        case .empty: duration = 0
        }
        let mins = (duration / 60).finiteInt()
        if mins > 0 { facts.append(PMString("ext.tv.minCount", mins)) }
        return facts
    }
}
#endif
