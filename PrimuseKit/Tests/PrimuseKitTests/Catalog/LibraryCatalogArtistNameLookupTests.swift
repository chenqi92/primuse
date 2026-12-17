import Foundation
import GRDB
import Testing
@testable import PrimuseKit

@Suite("Library catalog artist name batched lookup", .serialized)
struct LibraryCatalogArtistNameLookupTests {
    private final class RecordedSQL: @unchecked Sendable {
        private let lock = NSLock()
        private var statements: [String] = []

        func append(_ sql: String) { lock.withLock { statements.append(sql) } }
        var all: [String] { lock.withLock { statements } }
    }

    private static func makeSong(
        id: String,
        artist: String,
        album: String = "Album",
        sourceID: String = "A",
        genre: String? = "Rock"
    ) -> Song {
        Song(
            id: id,
            title: "Track \(id)",
            albumTitle: album,
            artistName: artist,
            albumArtistName: artist,
            trackNumber: 1,
            discNumber: 1,
            duration: 180,
            fileFormat: .flac,
            filePath: "/\(sourceID)/\(artist)/\(id).flac",
            sourceID: sourceID,
            genre: genre
        )
    }

    @Test("Batched lookup preserves candidate order, normalizes case/diacritics/whitespace, and filters disabled/non-music/placeholder artists")
    func batchedLookupMatchesVisibleArtistsInOrder() throws {
        let temporary = try TemporaryCatalog()
        try temporary.catalog.apply(upserts: [
            Self.makeSong(id: "s1", artist: "Harbor Band"),
            Self.makeSong(id: "s2", artist: "Sjöla"),
            Self.makeSong(id: "s3", artist: "Kieran Vale"),
            Self.makeSong(id: "s4", artist: "Mira Sol"),
            Self.makeSong(id: "s5", artist: "Hidden Band", sourceID: "B"),
            Self.makeSong(id: "s6", artist: "Podcast Host", sourceID: "A", genre: "Podcast"),
            Self.makeSong(id: "s7", artist: "Various Artists"),
            Self.makeSong(id: "s8", artist: "Unknown Artist"),
        ])
        try temporary.catalog.setSourceEnabled(false, sourceID: "B")

        let seed = try #require(try temporary.catalog.visibleArtist(
            id: LibraryGroupingReference.hashID(ArtistIdentityPolicy.groupingKey("Harbor Band"))
        ))

        let matches = try temporary.catalog.matchingVisibleArtists(
            candidateNames: [
                "Harbor Band",
                "Not In Library",
                "  kieran   vale  ",
                "Hidden Band",
                "Podcast Host",
                "Various Artists",
                "Unknown Artist",
                "sjola",
                "SJÖLA",
                "MIRA SOL",
            ],
            excludingArtistID: seed.id,
            excludingArtistName: seed.name,
            limit: 12
        )

        #expect(matches.map(\.name) == ["Kieran Vale", "Sjöla", "Mira Sol"])
        for artist in matches {
            #expect(try temporary.catalog.visibleArtist(id: artist.id) == artist)
        }

        let limited = try temporary.catalog.matchingVisibleArtists(
            candidateNames: ["Kieran Vale", "sjola", "Mira Sol"],
            excludingArtistID: seed.id,
            excludingArtistName: seed.name,
            limit: 2
        )
        #expect(limited.map(\.name) == ["Kieran Vale", "Sjöla"])
    }

    @Test("Batched lookup caps candidate processing at 50 and runs a single index-backed query")
    func batchedLookupCapsAtFiftyAndUsesIndexPlan() throws {
        let temporary = try TemporaryCatalog()
        let songs = (1...60).map { index in
            Self.makeSong(id: "a\(index)", artist: "Artist \(index)", sourceID: index == 60 ? "B" : "A")
        }
        try temporary.catalog.apply(upserts: songs)
        try temporary.catalog.setSourceEnabled(false, sourceID: "B")

        let recorded = RecordedSQL()
        SlowStatementLogTesting.install(LibraryCatalogSlowStatementLog(threshold: 0) { _, _, sql in
            recorded.append(sql)
        })
        defer { SlowStatementLogTesting.uninstall() }

        let traced = try LibraryCatalog(path: temporary.path)
        defer { traced.close() }

        let candidates = (1...60).map { "Artist \($0)" }
        let matched = try traced.matchingVisibleArtists(
            candidateNames: candidates,
            excludingArtistName: "Artist 1",
            limit: 60
        )
        #expect(matched.count == 49)
        #expect(matched.first?.name == "Artist 2")
        #expect(matched.last?.name == "Artist 50")

        let batchQueries = recorded.all.filter { $0.contains("FROM artistRef r") && $0.contains("JOIN artist a") }
        #expect(batchQueries.count == 1)

        let sql = try #require(batchQueries.first)
        let unbound = sql.replacingOccurrences(of: "?", with: "NULL")
        let plan = try traced.pool.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(unbound)").map { row -> String in row["detail"] }
        }
        let summary = plan.joined(separator: " | ")
        #expect(!plan.contains { $0.hasPrefix("SCAN artist") || $0.hasPrefix("SCAN artistRef") }, "\(summary)")
    }
}
