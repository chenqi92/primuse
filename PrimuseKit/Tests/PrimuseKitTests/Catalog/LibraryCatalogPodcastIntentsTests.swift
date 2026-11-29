import Foundation
import Testing
@testable import PrimuseKit

/// Siri 播客起播计划用的目录查询:一档本机节目的可见可播单集(库内顺序)与有进度单集的可见节目归属,
/// 停用的源、不可播条目、删掉的行、同标题的有声书都不混入。
@Suite("Catalog podcast intent queries")
struct LibraryCatalogPodcastIntentsTests {
    @Test("Show episodes and visible placements match decoded visible podcast songs")
    func showEpisodesAndPlacementsMatchVisiblePodcasts() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog

        var ep1 = Song(
            id: "pod-1", title: "Episode 1", albumTitle: "Tech Weekly", artistName: "Alice",
            trackNumber: 1, duration: 1_800, fileFormat: .mp3, filePath: "/Podcasts/Tech/01.mp3",
            sourceID: "src-a", genre: "Podcast"
        )
        ep1.dateAdded = Date(timeIntervalSince1970: 1_700_000_100)

        var ep2Unplayable = Song(
            id: "pod-2-unplayable", title: "Episode 2 Broken", albumTitle: "Tech Weekly", artistName: "Alice",
            trackNumber: 2, duration: 0, fileFormat: .mp3, filePath: "",
            sourceID: "src-a", genre: "Podcast"
        )
        ep2Unplayable.dateAdded = Date(timeIntervalSince1970: 1_700_000_200)

        var ep3 = Song(
            id: "pod-3", title: "Episode 3", albumTitle: "Tech Weekly", artistName: "Alice",
            trackNumber: 3, duration: 2_100, fileFormat: .mp3, filePath: "/Podcasts/Tech/03.mp3",
            sourceID: "src-a", genre: "Podcast"
        )
        ep3.dateAdded = Date(timeIntervalSince1970: 1_700_000_300)

        let hiddenEp = Song(
            id: "pod-hidden", title: "Episode 4 Hidden", albumTitle: "Tech Weekly", artistName: "Alice",
            trackNumber: 4, duration: 1_500, fileFormat: .mp3, filePath: "/Podcasts/Tech/04.mp3",
            sourceID: "src-disabled", genre: "Podcast"
        )

        let deletedEp = Song(
            id: "pod-deleted", title: "Episode 5 Deleted", albumTitle: "Tech Weekly", artistName: "Alice",
            trackNumber: 5, duration: 1_500, fileFormat: .mp3, filePath: "/Podcasts/Tech/05.mp3",
            sourceID: "src-a", genre: "Podcast"
        )

        // 同标题的有声书章节:分在 `.spokenWord` 下,不能当成本机播客单集返回。
        let audiobookChapter = Song(
            id: "book-same-title", title: "Chapter 1", albumTitle: "Tech Weekly", artistName: "Alice",
            trackNumber: 1, duration: 3_600, fileFormat: .m4a, filePath: "/Audiobooks/Tech/01.m4b",
            sourceID: "src-a", genre: "Audiobook"
        )

        let musicSong = Song(
            id: "music-1", title: "Song 1", albumTitle: "Tech Weekly", artistName: "Alice",
            trackNumber: 1, duration: 240, fileFormat: .flac, filePath: "/Music/01.flac",
            sourceID: "src-a", genre: "Pop"
        )

        try catalog.apply(upserts: [ep3, ep1, ep2Unplayable, hiddenEp, deletedEp, audiobookChapter, musicSong])
        try catalog.setSourceEnabled(false, sourceID: "src-disabled")
        try catalog.apply(upserts: [], deletingIDs: [deletedEp.id])

        let allAsked = [ep1.id, ep2Unplayable.id, ep3.id, hiddenEp.id, deletedEp.id, audiobookChapter.id, musicSong.id, "missing"]

        let visibleAll = try catalog.visiblePodcastShowPlacements(songIDs: allAsked, playableOnly: false)
        #expect(Set(visibleAll.keys) == [ep1.id, ep2Unplayable.id, ep3.id])

        let visiblePlayable = try catalog.visiblePodcastShowPlacements(songIDs: allAsked, playableOnly: true)
        #expect(Set(visiblePlayable.keys) == [ep1.id, ep3.id])

        let showID = try #require(visiblePlayable[ep1.id]?.showID)
        #expect(visiblePlayable[ep3.id]?.showID == showID)
        #expect(visiblePlayable[ep1.id]?.title == "Tech Weekly")

        // 可播单集按库内插入顺序(`ep3` 先插入,`ep1` 后插入)。
        let playableRows = try catalog.podcastShowRowList(showID: showID, playableOnly: true)
        let playableSongs = try catalog.songs(rowids: playableRows.rowids)
        #expect(playableSongs.map(\.id) == [ep3.id, ep1.id])

        let allShowRows = try catalog.podcastShowRowList(showID: showID, playableOnly: false)
        let allShowSongs = try catalog.songs(rowids: allShowRows.rowids)
        #expect(allShowSongs.map(\.id) == [ep3.id, ep1.id, ep2Unplayable.id])

        // 同一个读事务里的版本读与外层接口逐项一致。
        let oneVersion = try catalog.readingOneVersion { read -> ([String], [String: LibraryCatalogShowPlacement]) in
            let rowids = try read.podcastShowRowids(showID: showID, playableOnly: true)
            let songs = try read.songs(rowids: rowids).map(\.id)
            let placements = try read.visiblePodcastShowPlacements(songIDs: allAsked, playableOnly: true)
            return (songs, placements)
        }.value
        #expect(oneVersion.0 == [ep3.id, ep1.id])
        #expect(oneVersion.1 == visiblePlayable)
        #expect(try catalog.podcastShowRowList(showID: "", playableOnly: true).rowids.isEmpty)
    }
}
