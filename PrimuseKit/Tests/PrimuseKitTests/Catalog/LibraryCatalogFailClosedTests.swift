import Foundation
import PrimuseKit
import Testing

@Suite("Wave F4 PrimuseKit Cloud Sync P2")
struct LibraryCatalogFailClosedTests {
    @Test("startedEmptyAndNotYetRefilled fails closed on corrupt or unreadable catalog files")
    func startedEmptyAndNotYetRefilledFailsClosedOnSQLiteError() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("catalog-fail-closed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let missingPath = dir.appendingPathComponent("missing.sqlite").path
        #expect(!LibraryCatalog.startedEmptyAndNotYetRefilled(atCatalogPath: missingPath))

        let corruptURL = dir.appendingPathComponent("corrupt.sqlite")
        try Data("not a valid sqlite database payload".utf8).write(to: corruptURL, options: .atomic)
        #expect(LibraryCatalog.startedEmptyAndNotYetRefilled(atCatalogPath: corruptURL.path))

        let healthyURL = dir.appendingPathComponent("healthy.sqlite")
        let catalog = try LibraryCatalog(path: healthyURL.path)
        try catalog.markAuthoritative()
        #expect(!LibraryCatalog.startedEmptyAndNotYetRefilled(atCatalogPath: healthyURL.path))

        try catalog.markRebuiltAfterCorruption()
        #expect(LibraryCatalog.startedEmptyAndNotYetRefilled(atCatalogPath: healthyURL.path))
    }

    @Test("LANSyncPayload keeps rawLibraryData in memory without polluting JSON wire encoding")
    func lanSyncPayloadRawLibraryDataNotEncoded() throws {
        let raw = Data("{\"songs\":[]}".utf8)
        let payload = LANSyncPayload(
            libraryGz: nil,
            sourcesGz: Data([1, 2, 3]),
            rawLibraryData: raw
        )
        #expect(payload.rawLibraryData == raw)

        let encoded = try payload.jsonData()
        let jsonString = String(decoding: encoded, as: UTF8.self)
        #expect(!jsonString.contains("rawLibraryData"))

        let decoded = try #require(LANSyncPayload.decode(encoded))
        #expect(decoded.rawLibraryData == nil)
        #expect(decoded.sourcesGz == Data([1, 2, 3]))
    }

    @Test("PlaylistCloudSyncEnvelope preserves optional full songIDs for huge-playlist CKAsset sync")
    func playlistEnvelopeSongIDsRoundTrip() throws {
        let now = Date(timeIntervalSince1970: 1_730_000_000)
        let playlist = Playlist(id: "pl-huge", name: "Huge", createdAt: now, updatedAt: now)
        let ids = ["song-1", "song-2", "song-3"]
        let envelope = PlaylistCloudSyncEnvelope(
            playlist: playlist,
            songIdentities: [],
            memberSnapshots: nil,
            songIDs: ids
        )
        let data = try JSONEncoder().encode(envelope)
        let decoded = try JSONDecoder().decode(PlaylistCloudSyncEnvelope.self, from: data)
        #expect(decoded.songIDs == ids)

        let legacyEnvelope = PlaylistCloudSyncEnvelope(playlist: playlist, songIdentities: [])
        let legacyDecoded = try JSONDecoder().decode(
            PlaylistCloudSyncEnvelope.self,
            from: try JSONEncoder().encode(legacyEnvelope)
        )
        #expect(legacyDecoded.songIDs == nil)
    }
}
