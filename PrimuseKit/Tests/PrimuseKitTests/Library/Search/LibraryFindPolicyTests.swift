import Foundation
import Testing
@testable import PrimuseKit

struct LibraryFindPolicyTests {
    typealias Policy = LibraryFindPolicy

    private func song(
        title: String,
        artist: String? = nil,
        album: String? = nil,
        albumArtist: String? = nil,
        sourceArtists: [String]? = nil
    ) -> Song {
        Song(
            id: UUID().uuidString,
            title: title,
            albumTitle: album,
            artistName: artist,
            sourceArtistNames: sourceArtists,
            albumArtistName: albumArtist,
            fileFormat: .flac,
            filePath: "/music/\(title).flac",
            sourceID: "local"
        )
    }

    private func matches(_ raw: String, _ song: Song) -> Bool {
        guard let query = Policy.query(raw) else { return true }
        return Policy.matches(query, song: song)
    }

    @Test func blankQueryMeansNoFilter() {
        #expect(Policy.query("") == nil)
        #expect(Policy.query("   \n ") == nil)
    }

    @Test func matchesTitleArtistAndAlbumIgnoringCaseAndWidth() {
        let track = song(title: "Yellow Kite", artist: "Paper Satellites", album: "Parasol Days")
        #expect(matches("yel", track))
        #expect(matches("SATELLITES", track))
        #expect(matches("ｐａｒａ", track))
        #expect(!matches("orbit", track))
    }

    @Test func ignoresDiacritics() {
        #expect(matches("cafe", song(title: "Café Sample")))
        #expect(matches("Téstora", song(title: "Sample Song", artist: "Testora")))
    }

    @Test func everyWordMustMatchButWordsMaySpanFields() {
        let track = song(title: "某首歌", artist: "陈试声", album: "某张专辑")
        #expect(matches("陈试声 某首歌", track))
        #expect(matches("某首歌   某张专辑", track))
        #expect(!matches("陈试声 灯塔", track))
    }

    @Test func matchesAlbumArtistAndEverySourceArtist() {
        let track = song(
            title: "Pressure Sample",
            artist: "Glass Trio & Kieran Vale",
            albumArtist: "Glass Trio",
            sourceArtists: ["Glass Trio", "Kieran Vale"]
        )
        #expect(matches("vale", track))
        #expect(matches("trio", track))
    }

    @Test func wordsMatchAsSubstrings() {
        let track = song(title: "纸船夜航", artist: "Testora", album: "某张专辑")
        #expect(matches("夜航", track))
        #expect(matches("testora 夜航", track))
        #expect(!matches("zhichuan", track))
    }

    @Test func pendingEntriesMatchTitleArtistsAndAlbum() {
        let entry = PlaylistPendingEntry(title: "Tin Clocks", artists: ["Paper Satellites"], album: "Glass Rush Sample")
        let byArtist = Policy.query("satellites")!
        let byAlbum = Policy.query("rush")!
        let other = Policy.query("yellow")!
        #expect(Policy.matches(byArtist, pending: entry))
        #expect(Policy.matches(byAlbum, pending: entry))
        #expect(!Policy.matches(other, pending: entry))
    }

    @Test func smartKeyboardPunctuationPreservesSymbolsAndWordBoundaries() throws {
        let track = song(title: "Mira’s Café‑Blue", sourceArtists: ["Sky‐Fins", "Leaf+Wind"])
        #expect(matches("mira's cafe-blue Sky-Fins +", track))
        #expect(matches("ｍｉｒａ＇ｓ cafe－Ｂｌｕｅ", track))
        #expect(matches("‘ -", track))
        #expect(!matches("miras", track))
        #expect(!matches("cafeblue", track))
        #expect(!matches("cafe—blue", track))
        #expect(!matches("leaf-wind", track))
        #expect(!matches("leafwind", track))
        let entry = PlaylistPendingEntry(title: "Old-Fins", artists: ["Bird's Glass"], album: nil)
        let query = try #require(Policy.query("bird’s old‑fins"))
        #expect(Policy.matches(query, pending: entry))
    }
}
