import Foundation
import Testing
@testable import PrimuseKit

@Suite("Structured track artist credits")
struct TrackArtistCreditTests {
    @Test func explicitCreditsReachOnlyTheirRecording() throws {
        let roles = ["Lead Voice - Vocals", "Lead Voice - Chorus", "Guest - Vocals", "malformed"]
        let embedded = EmbeddedTagMetadataParser.metadata(fromTagValues: [
            "ARTIST": ["Character (CV: Lead Voice)", "Testo/サンプルP"],
            "featuring": ["Guest", "Guest"], "Personnel": roles,
        ])
        #expect(embedded.artistCredits == [.init(name: "Guest", role: "Featuring"),
                                           .init(name: "Lead Voice", role: "Vocals"),
                                           .init(name: "Lead Voice", role: "Chorus"),
                                           .init(name: "Guest", role: "Vocals")])
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let vocal = Song(id: "vocal", title: "Single", artistID: "source-artist", albumTitle: "Compilation",
                         artistName: embedded.artist, sourceArtistNames: embedded.artists, albumArtistName: "Various Artists",
                         duration: 30, fileFormat: .flac, filePath: "a.flac", sourceID: "test",
                         contentMetadata: .init(artistCredits: embedded.artistCredits))
        var instrumental = vocal
        instrumental.id = "instrumental"
        instrumental.title = "Single (feat. Title Guest) [Instrumental]"
        instrumental.contentMetadata = nil
        try catalog.apply(upserts: [instrumental, vocal])
        func ids(on page: String) throws -> [String] {
            let artistID = LibraryGroupingReference.hashID(ArtistIdentityPolicy.groupingKey(page))
            return try catalog.songs(rowids: catalog.artistSongRowList(artistID: artistID).rowids).map(\.id)
        }
        #expect(try ids(on: "Lead Voice") == ["vocal"])
        #expect(try ids(on: "Guest") == ["vocal"])
        #expect(try ids(on: "Character (CV: Lead Voice)").count == 2)
        #expect(try ids(on: "Testo/サンプルP").count == 2)
        #expect(try ids(on: "Character").isEmpty)
        #expect(try ids(on: "Title Guest").isEmpty)
        #expect(try catalog.artistSongRowList(artistID: "source-artist").rowids.count == 2)
        var config = catalog.groupingConfiguration
        config.artistNames.displaySeparator = " · "
        try catalog.setGroupingConfiguration(config)
        #expect(try ids(on: "Guest") == ["vocal"])
        #expect(try catalog.song(id: "vocal")?.artistName == embedded.artist)
        #expect(try catalog.song(id: "vocal")?.contentMetadata?.artistCredits == embedded.artistCredits)
        #expect(try JSONDecoder().decode(Song.self, from: JSONEncoder().encode(vocal)).contentMetadata == vocal.contentMetadata)
        var retagged = vocal
        retagged.contentMetadata = nil
        try catalog.apply(upserts: [retagged])
        #expect(try ids(on: "Lead Voice").isEmpty)
        #expect(try ids(on: "Guest").isEmpty)
    }

    /// 单个原生值可能是旧式拼接标签(本地文件里的「A/B」),照样按分隔符拆;名字本身带分隔符的靠保护名单。
    @Test func aSingleSourceArtistFollowsSeparatorsUnlessProtected() {
        #expect(ArtistNameParser.names(rawName: "陈试声/费样清", sourceNames: ["陈试声/费样清"]) == ["陈试声", "费样清"])
        #expect(ArtistNameParser.names(rawName: "A / B") == ["A", "B"])
        #expect(ArtistNameParser.names(rawName: "AC/DC (Live)", sourceNames: ["AC/DC (Live)"]) == ["AC/DC (Live)"])
        var configuration = ArtistNameConfiguration.defaultValue
        configuration.protectedNames.append("Testo/サンプルP")
        #expect(ArtistNameParser.names(rawName: "Testo/サンプルP", sourceNames: ["Testo/サンプルP"], configuration: configuration)
                    == ["Testo/サンプルP"])
    }

    @Test func sourceIdentitiesAndDisplayCreditSurviveFileTagRefresh() throws {
        let host = try #require(TrackArtistCredit(sourceArtistID: "a1", name: "Host"))
        let guest = try #require(TrackArtistCredit(sourceArtistID: "a2", name: "Guest"))
        let performance = TrackArtistCredit(name: "Voice", role: "Vocals")
        var track = Song(id: "provider", title: "Track", artistName: "Host with Guest", sourceArtistNames: ["Host", "Guest"],
                         duration: 30, fileFormat: .flac, filePath: "track.flac", sourceID: "server",
                         contentMetadata: .init(artistCredits: [host, guest]))
        track.contentMetadata = .mergingTrackMetadata(for: track, incoming: .init(artistCredits: [performance]))
        LibraryGroupingReference.fillDerivedIDs(&track, unknownArtist: "Unknown")
        let temporary = try TemporaryCatalog()
        try temporary.catalog.apply(upserts: [track])
        let stored = try #require(try temporary.catalog.song(id: track.id))
        #expect(stored.displayArtistName() == "Host with Guest")
        #expect(stored.contentMetadata?.artistCredits == [host, guest, performance])
        #expect(LibraryGroupingReference.resolvedArtistNames(for: stored, unknownArtist: "Unknown") == ["Host", "Guest", "Voice"])
    }

    private func serverTrack(_ artists: [TrackArtistCredit], display: String = "Band") -> Song {
        Song(id: "track", title: "Session", artistName: display, sourceArtistNames: artists.map(\.name),
             duration: 180, fileFormat: .flac, filePath: "track.flac", sourceID: "server",
             dateAdded: Date(timeIntervalSince1970: 100), revision: "r1",
             contentMetadata: .init(releaseType: "album", artistCredits: artists))
    }

    @Test func repeatedServerWalksAndFileReadsKeepIndependentRecordingRoles() throws {
        let host = try #require(TrackArtistCredit(sourceArtistID: "a", name: "Host"))
        let partner = try #require(TrackArtistCredit(sourceArtistID: "b", name: "Partner"))
        let server = serverTrack([host, partner])
        let roles = EmbeddedTagMetadataParser.metadata(fromOrderedTagValues: [
            ("FEATURING", "Guest"), ("PERSONNEL", "Guest - Piano"), ("PERSONNEL", "Voice - Vocals")
        ]).artistCredits
        let tags = SongContentMetadata(isFileInspectionComplete: true, releaseType: "album", artistCredits: roles)
        let temporary = try TemporaryCatalog()
        var track = server
        track.contentMetadata = .mergingTrackMetadata(for: track, incoming: tags)
        for _ in 0..<3 {
            try temporary.catalog.apply(upserts: [track])
            let stored = try #require(try temporary.catalog.song(id: track.id))
            let preview = ServerSongCatalogMergePolicy.merged(existing: stored, incoming: server)
            let applied = ServerSongCatalogMergePolicy.merged(existing: stored, incoming: preview)
            #expect(preview == stored)
            #expect(applied == stored)
            #expect(applied.contentMetadata?.artistCredits == [host, partner] + roles)
            track = applied
            track.contentMetadata = .mergingTrackMetadata(for: track, incoming: tags)
            #expect(track == stored)
        }

        track.contentMetadata = .mergingTrackMetadata(for: track, incoming: .init(artistCredits: []))
        let cleared = ServerSongCatalogMergePolicy.merged(existing: track, incoming: server)
        #expect(cleared.contentMetadata?.artistCredits == [host, partner])
    }

    @Test func serverArtistEditsReplaceOnlyLinkedCreditsInServerOrder() throws {
        let first = try #require(TrackArtistCredit(sourceArtistID: "a", name: "First"))
        let second = try #require(TrackArtistCredit(sourceArtistID: "b", name: "Second"))
        let renamed = try #require(TrackArtistCredit(sourceArtistID: "b", name: "Renamed"))
        let added = try #require(TrackArtistCredit(sourceArtistID: "c", name: "New"))
        let guest = TrackArtistCredit(name: "Guest", role: "Featuring")
        var stored = serverTrack([first, second])
        stored.contentMetadata = .mergingTrackMetadata(for: stored, incoming: .init(artistCredits: [guest]))
        var other = serverTrack([first])
        other.id = "other"

        for row in [serverTrack([first, renamed]), serverTrack([renamed, first]),
                    serverTrack([renamed, first, added]), serverTrack([renamed, added]),
                    serverTrack([renamed, added], display: "Renamed with New")] {
            let page = ServerSongCatalogMergePolicy.mergedSnapshot(existing: [stored, other], candidate: [row, other])
            let applied = ServerSongCatalogMergePolicy.merged(existing: stored, incoming: page[0])
            #expect(page[1] == other)
            #expect(applied != stored)
            #expect(applied == page[0])
            #expect(applied.sourceArtistNames == row.sourceArtistNames)
            #expect(applied.displayArtistName() == row.artistName)
            #expect(applied.contentMetadata?.artistCredits == (row.contentMetadata?.artistCredits ?? []) + [guest])
            #expect(ServerSongCatalogMergePolicy.merged(existing: applied, incoming: row) == applied)
            stored = applied
        }
        #expect(LibraryGroupingReference.resolvedArtistNames(for: stored, unknownArtist: "Unknown") == ["Renamed", "New", "Guest"])

        stored.userMetadataEditedAt = Date(timeIntervalSince1970: 200)
        let edited = ServerSongCatalogMergePolicy.merged(existing: stored, incoming: serverTrack([added, renamed]))
        #expect(edited.artistName == stored.artistName)
        #expect(edited.sourceArtistNames == stored.sourceArtistNames)
        #expect(edited.contentMetadata?.artistCredits == [added, renamed, guest])
    }

    @Test func missingArtistIDsAndReplacementsDoNotRevivePreviousMembers() throws {
        let host = try #require(TrackArtistCredit(sourceArtistID: "a", name: "Host"))
        let removed = try #require(TrackArtistCredit(sourceArtistID: "b", name: "Removed"))
        let unknown = TrackArtistCredit(name: "Unlinked", role: "Artist")
        let guest = TrackArtistCredit(name: "Guest", role: "Featuring")
        var stored = serverTrack([host, removed])
        stored.contentMetadata?.artistCredits = [host, removed, unknown, guest]
        let current = serverTrack([host])
        let refreshed = ServerSongCatalogMergePolicy.merged(existing: stored, incoming: current)
        #expect(refreshed.contentMetadata?.artistCredits == [host, guest])
        #expect(refreshed.sourceArtistNames == ["Host"])
        for row in [serverTrack([unknown]), serverTrack([host, unknown]), serverTrack([])] {
            let merged = ServerSongCatalogMergePolicy.merged(existing: stored, incoming: row)
            #expect(merged.contentMetadata?.artistCredits == row.contentMetadata?.artistCredits)
            #expect(merged.sourceArtistNames == row.sourceArtistNames)
        }
        var replacement = current
        replacement.revision = "r2"
        #expect(ServerSongCatalogMergePolicy.merged(existing: stored, incoming: replacement).contentMetadata == current.contentMetadata)
        var anotherSource = current
        anotherSource.sourceID = "another"
        #expect(ServerSongCatalogMergePolicy.merged(existing: stored, incoming: anotherSource).contentMetadata == current.contentMetadata)
    }

    @Test func emptyCreditInspectionStaysInSQLite() throws {
        let catalog = try TemporaryCatalog()
        var song = Song(id: "empty", title: "Track", duration: 20, fileFormat: .flac,
                        filePath: "track.flac", sourceID: "local", dateAdded: .distantPast)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bareBytes = try encoder.encode(song)
        song.contentMetadata = .init(artistCredits: [])
        try catalog.catalog.apply(upserts: [song])
        let stored = try #require(try catalog.catalog.song(id: song.id))
        #expect(stored.contentMetadata?.artistCredits == [])
        let checkedBytes = try encoder.encode(stored)
        #expect(checkedBytes == bareBytes)
        #expect(try JSONDecoder().decode(Song.self, from: checkedBytes).contentMetadata == nil)

        song.contentMetadata = .init(isFileInspectionComplete: true, embeddedChapterCount: 0, comment: "keep")
        let taggedBytes = try encoder.encode(song)
        song.contentMetadata?.artistCredits = []
        #expect(try encoder.encode(song) == taggedBytes)
        let credit = TrackArtistCredit(name: "Guest", role: "Vocals")
        song.contentMetadata?.artistCredits = [credit]
        let transferred = try JSONDecoder().decode(Song.self, from: encoder.encode(song))
        #expect(transferred.contentMetadata?.artistCredits == [credit])
        #expect(transferred.contentMetadata?.comment == "keep")
    }

    @Test func repeatedFieldsKeepCreditOrderAndRecordingRoles() {
        let tags = EmbeddedTagMetadataParser.metadata(fromOrderedTagValues: [
            ("PERSONNEL", "Artist - Vocals"), ("FEATURING", "Guest/Name"),
            ("PERSONNEL", "Artist - Piano"), ("FEATURING", "Guest/Name"),
        ])
        #expect(tags.artistCredits == [.init(name: "Artist", role: "Vocals"), .init(name: "Guest/Name", role: "Featuring"),
                                       .init(name: "Artist", role: "Piano")])
    }

    @Test func naturalReadsPreserveUnknownCreditsAndRespectCueTracks() throws {
        let old = try JSONDecoder().decode(SongContentMetadata.self, from: Data(#"{"isFileInspectionComplete":true,"comment":"keep"}"#.utf8))
        var song = Song(id: "old", title: "Session (Live)", artistName: "AC/DC", duration: 20, fileFormat: .flac,
                        filePath: "session.flac", sourceID: "test", contentMetadata: old)
        #expect(song.contentMetadata?.artistCredits == nil)
        let recorded = SongContentMetadata(artistCredits: [.init(name: "Singer", role: "Vocals")])
        song.contentMetadata = .mergingTrackMetadata(for: song, incoming: recorded)
        #expect(SongContentMetadata.mergingTrackMetadata(for: song, incoming: .init(isFileInspectionComplete: true))?.artistCredits == recorded.artistCredits)
        song.contentMetadata = .mergingTrackMetadata(for: song, incoming: .init(artistCredits: []))
        #expect(song.contentMetadata?.artistCredits == [])
        #expect(song.contentMetadata?.comment == "keep")
        song.cueSheetPath = "album.cue"
        song.cueStartTime = 0
        song.contentMetadata = nil
        #expect(SongContentMetadata.mergingTrackMetadata(for: song, incoming: recorded) == nil)
        song.contentMetadata = recorded
        #expect(SongContentMetadata.mergingTrackMetadata(for: song, incoming: .init(artistCredits: []))?.artistCredits == recorded.artistCredits)
    }
}
