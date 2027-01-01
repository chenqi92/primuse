import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class MCPServerControllerTests: XCTestCase {
    private struct StubBridge: MCPBridge {
        func search(_ request: MCPSearchRequest) async throws -> MCPSearchResponse {
            MCPSearchResponse(totalMatched: 0, items: [], offset: request.offset)
        }
        func fetch(_ request: MCPFetchRequest) async throws -> MCPFetchResponse {
            MCPFetchResponse(id: request.id, kind: request.kind, title: "Stub")
        }
        func status(sections: Set<MCPStatusSection>) async throws -> MCPStatusResponse {
            MCPStatusResponse(playback: MCPPlaybackStateSnapshot())
        }
        func history(_ request: MCPHistoryRequest) async throws -> MCPHistoryResponse {
            MCPHistoryResponse(view: request.view, range: request.range, totalPlayCount: 0, totalListeningSeconds: 0, items: [])
        }
        func modifyQueue(_ request: MCPQueueRequest) async throws -> MCPQueueResponse {
            MCPQueueResponse(action: request.action, affectedCount: 0, summary: "ok", playback: MCPPlaybackStateSnapshot())
        }
        func controlPlayback(_ request: MCPPlaybackRequest) async throws -> MCPPlaybackResponse {
            MCPPlaybackResponse(playback: MCPPlaybackStateSnapshot())
        }
        func editPlaylist(_ request: MCPPlaylistEditRequest) async throws -> MCPPlaylistEditResponse {
            MCPPlaylistEditResponse(playlistID: "p", name: "p", songCount: 0, appliedCount: 0)
        }
        func setFavorite(_ request: MCPFavoriteRequest) async throws -> MCPFavoriteResponse {
            MCPFavoriteResponse(targetType: request.targetType, id: request.id, title: "t", liked: request.liked)
        }
        func performAdmin(_ request: MCPAdminRequest) async throws -> MCPAdminResponse {
            MCPAdminResponse(action: request.action, applied: true, detail: "ok")
        }
    }

    func testDefaultsPersistencePermissionTiersAndTokenRotation() {
        let suiteName = "MCPServerControllerTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var storedToken: String?
        let controller = MCPServerController(
            defaults: defaults,
            tokenReader: { storedToken },
            tokenWriter: { storedToken = $0 }
        )

        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(controller.port, MCPServerConfiguration.defaultPort)
        XCTAssertEqual(controller.allowedTiers, [.read])
        XCTAssertEqual(controller.activeToolCount, 4)
        XCTAssertNotNil(storedToken)
        XCTAssertEqual(controller.authToken, storedToken)

        // Read tier cannot be disabled; playback/curate/admin toggle cleanly.
        controller.setTier(.read, enabled: false)
        XCTAssertTrue(controller.isTierEnabled(.read))
        controller.setTier(.playback, enabled: true)
        XCTAssertEqual(controller.activeToolCount, 6)
        controller.setTier(.curate, enabled: true)
        XCTAssertEqual(controller.activeToolCount, 8)
        controller.setTier(.admin, enabled: true)
        XCTAssertEqual(controller.activeToolCount, 9)

        // Port clamps into valid unprivileged TCP range.
        controller.setPort(80)
        XCTAssertEqual(controller.port, MCPServerConfiguration.minConfigurablePort)
        controller.setPort(19200)
        XCTAssertEqual(controller.port, 19200)

        let previousToken = controller.authToken
        controller.rotateToken()
        XCTAssertNotEqual(controller.authToken, previousToken)
        XCTAssertEqual(storedToken, controller.authToken)
        XCTAssertEqual(controller.activeSessionCount, 0)
        XCTAssertTrue(controller.clientConfigJSON.contains("http://127.0.0.1:19200/mcp"))
        XCTAssertTrue(controller.clientConfigJSON.contains("Bearer \(controller.authToken)"))
        XCTAssertTrue(controller.curlTestCommand.contains("http://127.0.0.1:19200/mcp"))
        XCTAssertTrue(controller.curlTestCommand.contains("Bearer \(controller.authToken)"))

        // Re-instantiating loads persisted port, tiers, and token.
        let reloaded = MCPServerController(
            defaults: defaults,
            tokenReader: { storedToken },
            tokenWriter: { storedToken = $0 }
        )
        XCTAssertEqual(reloaded.port, 19200)
        XCTAssertEqual(reloaded.allowedTiers, Set(MCPPermissionTier.allCases))
        XCTAssertEqual(reloaded.authToken, controller.authToken)
    }

    func testSettingsCatalogRegistersMacOnlyMCPPage() {
        XCTAssertTrue(SettingsPage.mcp.available)
        XCTAssertEqual(SettingsPage.mcp.macTab, .mcp)
        XCTAssertNotNil(SettingsCatalog.byID["mcp.enabled"])
        XCTAssertNotNil(SettingsCatalog.byID["mcp.permissions"])
    }

    func testBridgeCatalogSearchSortFiltersAndPlaylistEditingWithRealSQLite() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MCPBridgeSQLite-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let songs: [Song] = [
            Song(
                id: "s-jazz-hires",
                title: "Autumn Leaves",
                albumID: "alb-portrait",
                artistID: "art-evans",
                albumTitle: "Portrait in Jazz",
                artistName: "Bill Evans",
                duration: 360,
                fileFormat: .flac,
                filePath: "/jazz/autumn.flac",
                sourceID: "src-local",
                sampleRate: 96_000,
                bitDepth: 24,
                genre: "Jazz",
                year: 1959,
                dateAdded: now.addingTimeInterval(-100)
            ),
            Song(
                id: "s-jazz-cd",
                title: "Blue in Green",
                albumID: "alb-kind",
                artistID: "art-davis",
                albumTitle: "Kind of Blue",
                artistName: "Miles Davis",
                duration: 327,
                fileFormat: .flac,
                filePath: "/jazz/blue.flac",
                sourceID: "src-local",
                sampleRate: 44_100,
                bitDepth: 16,
                genre: "Jazz",
                year: 1959,
                dateAdded: now.addingTimeInterval(-50)
            ),
            Song(
                id: "s-rock-new",
                title: "Neon Drive",
                albumID: "alb-neon",
                artistID: "art-midnight",
                albumTitle: "Midnight Signals",
                artistName: "The Midnight",
                duration: 240,
                fileFormat: .mp3,
                filePath: "/rock/neon.mp3",
                sourceID: "src-nas",
                bitRate: 320,
                sampleRate: 44_100,
                genre: "Synthwave",
                year: 2024,
                dateAdded: now
            ),
        ]

        let catalog = try LibraryCatalog(path: tempDir.appendingPathComponent("library-catalog.sqlite").path)
        _ = try catalog.apply(upserts: songs)
        let reader = LibraryCatalogReader(catalog: { catalog })

        // 1. Literal search fast path with detailed extra fields
        let literalRes = try await PrimuseMCPBridge.executeSongSearch(
            request: MCPSearchRequest(kind: .song, query: "Autumn", responseFormat: .detailed, limit: 10),
            reader: reader,
            useSearchIndex: false
        )
        XCTAssertEqual(literalRes.totalMatched, 1)
        XCTAssertEqual(literalRes.items.first?.id, "s-jazz-hires")
        XCTAssertEqual(literalRes.items.first?.extra?["sample_rate_hz"], .int(96_000))

        // 2. Structured filter browse (Hi-Res FLAC + unplayedOnly + likedOnly)
        let filteredRes = try await PrimuseMCPBridge.executeSongSearch(
            request: MCPSearchRequest(
                kind: .song,
                filters: MCPSearchFilters(genre: "jazz", format: "flac", minSampleRateHz: 96_000, likedOnly: true, unplayedOnly: true),
                limit: 10
            ),
            reader: reader,
            likedIDs: ["s-jazz-hires", "s-jazz-cd"],
            playedCounts: ["s-jazz-cd": 3],
            sourceNames: ["src-local": "Local Mac"],
            useSearchIndex: false
        )
        XCTAssertEqual(filteredRes.totalMatched, 1)
        XCTAssertEqual(filteredRes.items.first?.id, "s-jazz-hires")

        // 3. Sort order verification (year_desc & duration_desc) + facet summary when total > limit
        let yearSorted = try await PrimuseMCPBridge.executeSongSearch(
            request: MCPSearchRequest(kind: .song, sort: .yearDesc, limit: 2),
            reader: reader,
            sourceNames: ["src-local": "Local Mac", "src-nas": "NAS"],
            useSearchIndex: false
        )
        XCTAssertEqual(yearSorted.totalMatched, 3)
        XCTAssertEqual(yearSorted.items.count, 2)
        XCTAssertEqual(yearSorted.items[0].id, "s-rock-new")
        XCTAssertTrue(yearSorted.hasMore)
        XCTAssertNotNil(yearSorted.facetSummary)

        let durationSorted = try await PrimuseMCPBridge.executeSongSearch(
            request: MCPSearchRequest(kind: .song, sort: .durationDesc, limit: 3),
            reader: reader,
            useSearchIndex: false
        )
        XCTAssertEqual(durationSorted.items.map(\.id), ["s-jazz-hires", "s-jazz-cd", "s-rock-new"])

        // 4. Chunked album streaming with genre filter & year_desc sort + artist standard name sort
        let jazzAlbums = try await PrimuseMCPBridge.executeAlbumSearch(
            request: MCPSearchRequest(kind: .album, filters: MCPSearchFilters(genre: "jazz"), sort: .title, limit: 10),
            reader: reader
        )
        XCTAssertEqual(jazzAlbums.totalMatched, 2)
        XCTAssertEqual(jazzAlbums.items.map(\.title), ["Kind of Blue", "Portrait in Jazz"])

        let allAlbumsByYear = try await PrimuseMCPBridge.executeAlbumSearch(
            request: MCPSearchRequest(kind: .album, sort: .yearDesc, limit: 1),
            reader: reader
        )
        XCTAssertEqual(allAlbumsByYear.totalMatched, 3)
        XCTAssertEqual(allAlbumsByYear.items.first?.title, "Midnight Signals")

        let allArtists = try await PrimuseMCPBridge.executeArtistSearch(
            request: MCPSearchRequest(kind: .artist, sort: .title, limit: 10),
            reader: reader
        )
        XCTAssertEqual(allArtists.totalMatched, 3)
        XCTAssertEqual(allArtists.items.map(\.title), ["Bill Evans", "Miles Davis", "The Midnight"])

        // 5. Playlist creation, deduplication, invalid ID reporting, reorder, and mirror protection
        let library = MusicLibrary(storageDirectory: tempDir.appendingPathComponent("MusicLib", isDirectory: true))
        library.addSongs(songs)
        let created = try await PrimuseMCPBridge.executeEditPlaylist(
            request: MCPPlaylistEditRequest(
                action: .create,
                name: "Late Night Jazz",
                description: "MCP test",
                songIDs: ["s-jazz-hires", "s-jazz-hires", "s-missing", "s-jazz-cd"]
            ),
            reader: reader,
            library: library
        )
        XCTAssertEqual(created.appliedCount, 2)
        XCTAssertEqual(created.skippedCount, 2)
        XCTAssertEqual(created.invalidIDs, ["s-missing"])
        XCTAssertEqual(created.songCount, 2)

        let reordered = try await PrimuseMCPBridge.executeEditPlaylist(
            request: MCPPlaylistEditRequest(
                action: .reorder,
                playlistID: created.playlistID,
                songIDs: ["s-jazz-cd", "s-jazz-hires"]
            ),
            reader: reader,
            library: library
        )
        XCTAssertEqual(reordered.songCount, 2)
        XCTAssertEqual(library.songIDs(forPlaylist: created.playlistID), ["s-jazz-cd", "s-jazz-hires"])

        // Server-mirrored playlists remain strictly read-only
        let mirrorID = ServerPlaylistIdentity.playlistID(sourceID: "src-nas", serverPlaylistID: "srv-1")
        library.ensurePlaylist(id: mirrorID, name: "Server Mirror")
        do {
            _ = try await PrimuseMCPBridge.executeEditPlaylist(
                request: MCPPlaylistEditRequest(action: .append, playlistID: mirrorID, songIDs: ["s-rock-new"]),
                reader: reader,
                library: library
            )
            XCTFail("Expected readOnlyMirrorPlaylist error")
        } catch let error as MCPToolError {
            XCTAssertEqual(error.code, .readOnlyMirrorPlaylist)
        }
        await library.catalogHost?.mirror.stop()
    }
}
