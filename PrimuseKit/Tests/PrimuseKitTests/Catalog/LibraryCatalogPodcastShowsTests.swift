import Foundation
import Testing
@testable import PrimuseKit

/// 首页播客那一块读的「资料库节目」:按最新一集的日期排,不混进停用源、有声书与音乐。
@Suite("Catalog recent podcast shows")
struct LibraryCatalogPodcastShowsTests {
    private func song(
        _ id: String, show: String, day: Double, modified: Double? = nil,
        genre: String = "Podcast", sourceID: String = "server"
    ) -> Song {
        var song = Song(
            id: id, title: "About \(id)", albumTitle: show, artistName: "Harbour Studio",
            duration: 1_800, fileFormat: .mp3, filePath: "/\(genre)/\(show)/\(id).mp3",
            sourceID: sourceID, genre: genre
        )
        song.dateAdded = Date(timeIntervalSinceReferenceDate: day * 86_400)
        song.lastModified = modified.map { Date(timeIntervalSinceReferenceDate: $0 * 86_400) }
        return song
    }

    @Test("Shows are ordered by their newest episode, not by when the rows went in")
    func ordersByNewestEpisodeDate() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: [
            // 最新的一集最先入库:按行号取会取错。
            song("tide-new", show: "Tidewater Talks", day: 9_000, modified: 9_400),
            song("tide-old", show: "Tidewater Talks", day: 8_000, modified: 9_400),
            song("lantern-1", show: "Lantern Road", day: 9_200, modified: 9_400),
            // 文件自己的日期更早:按较早的那个算,和节目页的单集列表一致。
            song("attic-1", show: "Attic Radio", day: 9_390, modified: 8_500),
            // 服务端没报修改时间(1970 年):不采用。
            song("cellar-1", show: "Cellar Notes", day: 8_700, modified: -11_322),
            song("hidden-1", show: "Muted Hour", day: 9_399, sourceID: "disabled"),
            song("chapter-1", show: "A Long Winter", day: 9_398, genre: "Audiobook"),
            song("track-1", show: "First Album", day: 9_397, genre: "Pop"),
        ])
        try catalog.setSourceEnabled(false, sourceID: "disabled")

        let shows = try catalog.recentPodcastShows(limit: 10)
        #expect(shows.map(\.title) == ["Lantern Road", "Tidewater Talks", "Cellar Notes", "Attic Radio"])
        #expect(shows.map(\.newestEpisodeIDs) == [["lantern-1"], ["tide-new"], ["cellar-1"], ["attic-1"]])
        #expect(shows.map(\.episodeCount) == [1, 2, 1, 1])

        // 首页点开的节目页与播客页用同一个节目 id。
        let placements = try catalog.visiblePodcastShowPlacements(songIDs: ["tide-new"])
        #expect(shows[1].id == placements["tide-new"]?.showID)

        // 每档最新的一集就是节目页「从新到旧」排在最上面的那一集。
        let tidewater = try catalog.songs(rowids: catalog.podcastShowRowList(showID: shows[1].id).rowids)
        let listed = LocalPodcastEpisodeListPolicy.ordered(tidewater.map { SpokenWordBookItem(song: $0) }, settings: .default)
        #expect(listed.first?.id == shows[1].newestEpisodeIDs.first)
    }

    @Test("The number of shows and of candidate episodes stay within what was asked for")
    func respectsLimits() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        // 节目名不带编号:结尾的数字会被当成集数去掉,几档就并成一档了。
        let names = ["amber", "birch", "cedar", "dune", "ember"]
        try catalog.apply(upserts: names.enumerated().flatMap { index, name in
            (0..<4).map { song("\(name)-\($0)", show: "The \(name) hour", day: 8_000 + Double(index * 10 + $0)) }
        })
        let shows = try catalog.recentPodcastShows(limit: 3, episodesPerShow: 2)
        #expect(shows.map(\.newestEpisodeIDs) == [["ember-3", "ember-2"], ["dune-3", "dune-2"], ["cedar-3", "cedar-2"]])
        #expect(shows.map(\.episodeCount) == [4, 4, 4])
        #expect(try catalog.recentPodcastShows(limit: 0).isEmpty)

        try catalog.apply(upserts: [], deletingIDs: ["ember-3"])
        #expect(try catalog.recentPodcastShows(limit: 1).map(\.newestEpisodeIDs) == [["ember-2"]])
    }

    @Test("A library without podcasts answers with no shows")
    func emptyWithoutPodcasts() throws {
        let temporary = try TemporaryCatalog()
        try temporary.catalog.apply(upserts: [song("track-1", show: "First Album", day: 9_000, genre: "Pop")])
        #expect(try temporary.catalog.recentPodcastShows(limit: 10).isEmpty)
    }
}
