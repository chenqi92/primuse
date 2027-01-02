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

    func testConsentStaysLocalAndLegacyPreferencesDoNotGrantAccess() throws {
        let suite = "MCPServerControllerTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "primuse.mcp.server.enabled")
        defaults.set(["read", "admin", "history"], forKey: MCPServerController.tiersDefaultsKey)
        let controller = MCPServerController(
            defaults: defaults,
            tokenReader: { XCTFail("No keychain lookup before consent"); return nil },
            tokenWriter: { _ in XCTFail("No keychain write before consent"); return false }
        )
        controller.attach(bridge: StubBridge())
        controller.setTier(.admin, enabled: true)
        controller.rotateToken()
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(controller.serverState, .stopped)
        XCTAssertEqual(controller.allowedTiers, [.read])
        XCTAssertTrue(controller.clientConfigJSON.isEmpty)
        XCTAssertTrue(controller.curlTestCommand.isEmpty)
        controller.setPort(80)
        XCTAssertEqual(controller.port, MCPServerConfiguration.minConfigurablePort)
        controller.setPort(99_999)
        XCTAssertEqual(controller.port, UInt16.max)
    }

    func testKeychainFailuresKeepServerOffAcrossRestart() throws {
        let suite = "MCPServerControllerTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = MCPServerController(defaults: defaults, tokenReader: { nil }, tokenWriter: { _ in false })
        controller.attach(bridge: StubBridge())
        controller.enableWithConsent()
        XCTAssertFalse(controller.isEnabled)
        XCTAssertTrue(controller.authToken.isEmpty)
        guard case .failed = controller.serverState else { return XCTFail("Expected storage error") }

        defaults.set(true, forKey: MCPServerController.consentKey)
        defaults.set(["history"], forKey: MCPServerController.tiersDefaultsKey)
        let missing = MCPServerController(defaults: defaults, tokenReader: { nil }, tokenWriter: { _ in false })
        XCTAssertFalse(missing.isEnabled)
        XCTAssertEqual(missing.allowedTiers, [.read])
        XCTAssertFalse(defaults.bool(forKey: MCPServerController.consentKey))

        defaults.set(true, forKey: MCPServerController.consentKey)
        let previous = MCPServerController(defaults: defaults, tokenReader: { "prior" }, tokenWriter: { _ in false })
        previous.rotateToken()
        XCTAssertFalse(previous.isEnabled)
        XCTAssertTrue(previous.authToken.isEmpty)
        XCTAssertFalse(defaults.bool(forKey: MCPServerController.consentKey))
    }

    func testConsentRevocationAndRotationOverLoopback() async throws {
        let suite = "MCPServerControllerTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var storedToken: String?
        let controller = MCPServerController(
            defaults: defaults,
            tokenReader: { storedToken },
            tokenWriter: { storedToken = $0; return true }
        )
        controller.attach(bridge: StubBridge())
        controller.setPort(try freeLoopbackPort())
        let url = try XCTUnwrap(URL(string: controller.endpointURL))
        let client = URLSession(configuration: .ephemeral)
        defer {
            controller.disable()
            client.invalidateAndCancel()
        }
        func waitForListener() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while controller.serverState != .running(port: controller.port) {
                if ContinuousClock.now >= deadline { throw URLError(.timedOut) }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        func post(_ method: String, token: String, sessionID: String? = nil, endpoint: URL? = nil) async throws -> (HTTPURLResponse, Data) {
            var request = URLRequest(url: endpoint ?? url, timeoutInterval: 2)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method])
            let (data, response) = try await client.data(for: request)
            return (try XCTUnwrap(response as? HTTPURLResponse), data)
        }

        controller.enableWithConsent()
        try await waitForListener()
        let firstToken = try XCTUnwrap(storedToken)
        XCTAssertFalse(firstToken.isEmpty)
        XCTAssertEqual(controller.allowedTiers, [.read])
        XCTAssertEqual(controller.activeToolCount, 3)
        XCTAssertTrue(controller.clientConfigJSON.contains("Bearer \(firstToken)"))
        let initial = try await post("tools/list", token: firstToken)
        XCTAssertEqual(initial.0.statusCode, 200)
        XCTAssertFalse(String(decoding: initial.1, as: UTF8.self).contains("\"get_history\""))

        controller.setTier(.history, enabled: true)
        try await waitForListener()
        let expanded = try await post("tools/list", token: firstToken)
        XCTAssertTrue(String(decoding: expanded.1, as: UTF8.self).contains("\"get_history\""))
        let restored = MCPServerController(defaults: defaults, tokenReader: { storedToken }, tokenWriter: { _ in false })
        XCTAssertTrue(restored.isEnabled)
        XCTAssertEqual(restored.port, controller.port)
        XCTAssertEqual(restored.allowedTiers, [.read, .history])
        XCTAssertEqual(restored.authToken, firstToken)

        controller.setTier(.history, enabled: false)
        controller.setTier(.history, enabled: true)
        controller.setTier(.history, enabled: false)
        try await waitForListener()
        let reduced = try await post("tools/list", token: firstToken)
        XCTAssertFalse(String(decoding: reduced.1, as: UTF8.self).contains("\"get_history\""))
        let opened = try await post("initialize", token: firstToken)
        let session = try XCTUnwrap(opened.0.value(forHTTPHeaderField: "Mcp-Session-Id"))
        controller.rotateToken()
        try await waitForListener()
        let fresh = try XCTUnwrap(storedToken)
        XCTAssertNotEqual(firstToken, fresh)
        let stale = try await post("ping", token: firstToken)
        XCTAssertEqual(stale.0.statusCode, 401)
        let expired = try await post("ping", token: fresh, sessionID: session)
        XCTAssertEqual(expired.0.statusCode, 404)
        let accepted = try await post("ping", token: fresh)
        XCTAssertEqual(accepted.0.statusCode, 200)
        controller.setTier(.admin, enabled: true)
        controller.disable()
        XCTAssertFalse(defaults.bool(forKey: MCPServerController.consentKey))
        XCTAssertTrue(controller.recentInvocations.isEmpty)
        XCTAssertTrue(controller.clientConfigJSON.isEmpty)
        XCTAssertEqual(controller.allowedTiers, [.read])
        try await Task.sleep(for: .milliseconds(100))
        do {
            _ = try await post("ping", token: fresh)
            XCTFail("The listener remained active after revocation")
        } catch let error as URLError {
            XCTAssertTrue([.cannotConnectToHost, .networkConnectionLost].contains(error.code))
        }
        controller.enableWithConsent()
        try await waitForListener()
        let revoked = try await post("ping", token: fresh)
        XCTAssertEqual(revoked.0.statusCode, 401)
        XCTAssertEqual(controller.allowedTiers, [.read])

        // Changing the listening port must retire the old endpoint even after several
        // access changes that reused the original socket.
        controller.setPort(try freeLoopbackPort())
        try await waitForListener()
        let moved = try XCTUnwrap(URL(string: controller.endpointURL))
        XCTAssertNotEqual(moved, url)
        let relocated = try await post("ping", token: controller.authToken, endpoint: moved)
        XCTAssertEqual(relocated.0.statusCode, 200)
        do {
            _ = try await post("ping", token: controller.authToken)
            XCTFail("Old port was still accepting clients")
        } catch let error as URLError {
            XCTAssertTrue([.cannotConnectToHost, .networkConnectionLost].contains(error.code))
        }
    }

    private func freeLoopbackPort() throws -> Int {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { throw URLError(.cannotConnectToHost) }
        defer { Darwin.close(socket) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                guard Darwin.bind(socket, $0, length) == 0, getsockname(socket, $0, &length) == 0 else {
                    throw URLError(.cannotConnectToHost)
                }
            }
        }
        return Int(UInt16(bigEndian: address.sin_port))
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
