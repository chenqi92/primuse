import Foundation
import Testing
@testable import PrimuseKit

@Suite("Player year and genre line")
struct PlayerYearGenreLineTests {
    private func song(year: Int?, genre: String?, format: AudioFormat = .flac) -> Song {
        Song(id: "s", title: "Paper Boats", albumTitle: "Harbour", artistName: "Mira", duration: 200,
             fileFormat: format, filePath: "/Music/Paper Boats.flac", sourceID: "a", genre: genre, year: year)
    }

    @Test func showsWhatTheTagsSay() {
        let line = PlayerYearGenreLine(song: song(year: 2018, genre: "Folk"))
        #expect(line.year == "2018")
        #expect(line.genreText == "Folk")
    }

    @Test func missingTagsLeaveThatPartOut() {
        #expect(PlayerYearGenreLine(song: song(year: nil, genre: "Folk")).year == nil)
        #expect(PlayerYearGenreLine(song: song(year: 0, genre: "Folk")).year == nil)
        for genre in [nil, "", "   "] as [String?] {
            let line = PlayerYearGenreLine(song: song(year: 1994, genre: genre))
            #expect(line.genres.isEmpty)
            #expect(line.genreText == nil)
            #expect(line.year == "1994")
        }
    }

    /// 几个流派各开各的页:拆法和 id 都要和资料库的流派索引一样,不然点开是空的。
    @Test func genresMatchTheLibraryIndex() {
        for genre in ["Folk; Ambient", "Folk", "folk", "R&B", "Città Vecchia"] {
            let track = song(year: 2018, genre: genre)
            let indexed = LibraryGenreIndexBuilder.build(from: [track])
            let line = PlayerYearGenreLine(song: track)
            #expect(Set(line.genres.map(\.id)) == Set(indexed.genres.map(\.id)), "\(genre)")
            #expect(Set(line.genres.map(\.name)) == Set(indexed.genres.map(\.name)), "\(genre)")
        }
        #expect(PlayerYearGenreLine(song: song(year: nil, genre: "Folk; Ambient")).genreText == "Folk, Ambient")
    }

    @Test func allThreeOptionsHaveTheirOwnKey() {
        #expect(Set(PlayerTitleAreaPreferences.keys).count == 3)
    }
}
