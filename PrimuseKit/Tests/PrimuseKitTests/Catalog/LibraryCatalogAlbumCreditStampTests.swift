import Foundation
import Testing
@testable import PrimuseKit

/// 专辑艺术家「定没定案」要把整库走两遍。判定的依据没变时同一串字不变，下次启动就不必再走；
/// 依据变了（哪怕只有一首）一定要变，否则该重读的歌永远不会被重读。
@Suite("Album credit verdict stamp")
struct LibraryCatalogAlbumCreditStampTests {
    private typealias Delta = LibraryCatalogMaintenanceDelta

    private static func song(_ index: Int) -> Song {
        Song(
            id: "song-\(index)", title: "Harbor \(index)", albumTitle: "Paper Tides", artistName: index.isMultiple(of: 2) ? "Mira Sol" : "Kieran Vale",
            duration: 180, fileFormat: .flac, filePath: "/Paper Tides/\(index).flac", sourceID: "shelf"
        )
    }

    private static func stamp(_ catalog: LibraryCatalog, _ context: String = "") throws -> String {
        try #require(try catalog.albumCreditVerdictStamp(context: context))
    }

    @Test func onlyWritesTheVerdictReadsMoveTheStamp() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        var songs = (0..<6).map(Self.song)
        try catalog.apply(upserts: songs)

        let quiet: [(String, (inout Song) -> Void)] = [
            ("lyrics", { $0.lyricsText = "a small boat" }),
            ("cover", { $0.coverArtFileName = "tides.jpg" }),
            ("bit rate", { $0.bitRate = 900 }),
            ("genre", { $0.genre = "Folk" }),
            ("title", { $0.title = "Harbor Lights" }),
            ("duration", { $0.duration = 181 }),
        ]
        for (name, change) in quiet {
            let before = try Self.stamp(catalog)
            let revision = try catalog.revision()
            change(&songs[1])
            try catalog.apply(upserts: [songs[1]])
            #expect(try catalog.revision() != revision, "\(name): the row was written")
            #expect(try Self.stamp(catalog) == before, "\(name)")
        }

        let relevant: [(String, (inout Song) -> Void)] = [
            ("album", { $0.albumTitle = "Paper Tides II" }),
            ("album artist", { $0.albumArtistName = "Mira Sol" }),
            ("artist", { $0.artistName = "Ada Wren" }),
            ("year", { $0.year = 2031 }),
            ("disc", { $0.discNumber = 2 }),
            ("track", { $0.trackNumber = 9 }),
            ("path", { $0.filePath = "/Paper Tides/CD2/2.flac" }),
        ]
        for (name, change) in relevant {
            let before = try Self.stamp(catalog)
            change(&songs[2])
            try catalog.apply(upserts: [songs[2]])
            #expect(try Self.stamp(catalog) != before, "\(name)")
        }

        var before = try Self.stamp(catalog)
        try catalog.apply(upserts: [Self.song(7)])
        #expect(try Self.stamp(catalog) != before, "a new song")
        before = try Self.stamp(catalog)
        try catalog.apply(upserts: [], deletingIDs: ["song-7"])
        #expect(try Self.stamp(catalog) != before, "a deleted song")
        before = try Self.stamp(catalog)
        try catalog.apply(upserts: [], renaming: ["song-3": "song-30"])
        #expect(try Self.stamp(catalog) != before, "a renamed song")
        before = try Self.stamp(catalog)
        try catalog.setSourceEnabled(false, sourceID: "shelf")
        #expect(try Self.stamp(catalog) == before, "disabled sources take part in the verdict all the same")
        #expect(try Self.stamp(catalog, "folders") != before, "inputs outside the catalog")
    }

    @Test func askingForARereadMovesTheStamp() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: (0..<4).map(Self.song))
        var before = try Self.stamp(catalog)
        try catalog.applyMaintenance([("song-1", Delta(setFlags: [.albumArtistRechecked, .titleChecked]))])
        #expect(try Self.stamp(catalog) == before, "a finished reread needs no new verdict")
        try catalog.applyMaintenance([("song-1", Delta(clearFlags: .titleChecked))])
        #expect(try Self.stamp(catalog) == before)
        try catalog.applyMaintenance([("song-1", Delta(clearFlags: .albumArtistRechecked))])
        #expect(try Self.stamp(catalog) != before)
        before = try Self.stamp(catalog)
        let none: [(songID: String, delta: Delta)] = []
        try catalog.applyMaintenance(none, clearing: .albumArtistUnconfirmed)
        #expect(try Self.stamp(catalog) == before, "replacing the verdict itself")
        try catalog.applyMaintenance(none, clearing: .albumArtistRechecked)
        #expect(try Self.stamp(catalog) != before)
    }

    @Test func theStampSurvivesReopeningTheCatalog() throws {
        let temporary = try TemporaryCatalog()
        try temporary.catalog.apply(upserts: (0..<4).map(Self.song))
        let stamp = try Self.stamp(temporary.catalog)
        try temporary.catalog.setMaintenanceValues(["albumArtistVerdict": stamp])
        let reopened = try LibraryCatalog(path: temporary.path, locale: .current)
        #expect(try reopened.maintenanceValue("albumArtistVerdict") == stamp)
        #expect(try reopened.albumCreditVerdictStamp(context: "") == stamp)
    }

    @Test func theFirstPassBuildsNoTracksForSettledAlbums() {
        let settled = (0..<50).map { index -> Song in
            var song = Self.song(index)
            song.albumArtistName = "Mira Sol"
            song.artistName = "Kieran Vale"
            return song
        }
        let undecided = (100..<104).map { index -> Song in
            var song = Self.song(index)
            song.albumTitle = "Quiet Compass"
            return song
        }
        var built: [String] = []
        let verdict = AlbumArtistInferencePolicy.unconfirmedAlbumArtistTrackIDs(
            streaming: { body in
                (settled + undecided).forEach(body)
                return true
            },
            credit: {
                .init(sourceID: $0.sourceID, albumTitle: $0.albumTitle, albumArtistName: $0.albumArtistName,
                      trackArtistName: $0.artistName)
            },
            track: { song in
                built.append(song.id)
                return LibraryGroupingReference.albumArtistInferenceTrack(song, folders: .empty)
            }
        )
        #expect(verdict == Set(undecided.map(\.id)))
        #expect(built == undecided.map(\.id))
    }

    @Test func contextFollowsDiscFoldersAndExclusionsOnly() {
        func context(_ parents: [String: [String: String]], _ exclusions: Set<String> = [], _ identities: [String: String] = [:]) -> String {
            AlbumArtistInferencePolicy.verdictContext(
                folders: AlbumArtistFolderIndex(parentsBySource: parents), exclusions: exclusions, sourceIdentities: identities
            )
        }
        let plain = context(["drive": ["item-1": "folder-a", "item-2": "folder-b"]])
        #expect(plain == context(["drive": ["item-2": "folder-b", "item-1": "folder-a"]]))
        #expect(plain == context(["drive": ["item-1": "folder-z", "item-2": "folder-b"]]), "an ID without a path names no disc")
        #expect(plain != context(["drive": ["item-1": "music/CD1", "item-2": "folder-b"]]))
        #expect(plain != context([:]))
        #expect(plain == context(["drive": ["item-1": "folder-a"]], [], ["drive": "account"]))
        let excluded = context(["drive": ["item-1": "folder-a"]], ["one", "two"], ["drive": "account"])
        #expect(excluded != plain)
        #expect(excluded == context(["drive": ["item-1": "folder-a"]], ["two", "one"], ["drive": "account"]))
        #expect(excluded != context(["drive": ["item-1": "folder-a"]], ["one", "two"], ["drive": "other"]))
        #expect(excluded != context(["drive": ["item-1": "folder-a"]], ["one"], ["drive": "account"]))
    }
}
