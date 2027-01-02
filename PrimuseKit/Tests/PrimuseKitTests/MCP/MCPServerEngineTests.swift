#if os(macOS)
import Foundation
import Testing
@testable import PrimuseKit

private actor MockMCPBridge: MCPBridge {
    var searchRequests: [MCPSearchRequest] = []
    var playbackRequests: [MCPPlaybackRequest] = []
    var queueRequests: [MCPQueueRequest] = []
    var playlistRequests: [MCPPlaylistEditRequest] = []
    var favoriteRequests: [MCPFavoriteRequest] = []
    var adminRequests: [MCPAdminRequest] = []
    var simulateLibraryNotReady = false
    var simulateMirrorPlaylist = false

    func setSimulateLibraryNotReady(_ value: Bool) { simulateLibraryNotReady = value }
    func setSimulateMirrorPlaylist(_ value: Bool) { simulateMirrorPlaylist = value }

    func search(_ request: MCPSearchRequest) async throws -> MCPSearchResponse {
        searchRequests.append(request)
        if simulateLibraryNotReady { throw MCPToolError.libraryNotReady() }
        let items = [
            MCPSearchItem(
                id: "song-1",
                kind: request.kind,
                title: "Kind of Blue",
                subtitle: "Miles Davis",
                durationSeconds: 562,
                audioBadge: "FLAC 24-bit/96kHz"
            ),
        ]
        return MCPSearchResponse(
            totalMatched: 25,
            items: items,
            offset: request.offset,
            facetSummary: MCPFacetSummary(formats: [MCPFacetCount(value: "FLAC", count: 25)])
        )
    }

    func fetch(_ request: MCPFetchRequest) async throws -> MCPFetchResponse {
        MCPFetchResponse(
            id: request.id == "current" ? "song-1" : request.id,
            kind: request.kind,
            title: "So What",
            subtitle: "Miles Davis",
            metadata: ["format": "FLAC"],
            lyrics: request.include.contains(.lyrics) ? "[00:01] Instrumental" : nil,
            lyricsTruncated: false
        )
    }

    func status(sections: Set<MCPStatusSection>) async throws -> MCPStatusResponse {
        MCPStatusResponse(
            playback: sections.contains(.playback)
                ? MCPPlaybackStateSnapshot(isPlaying: true, currentItem: MCPSearchItem(id: "song-1", kind: .song, title: "So What"))
                : nil,
            queue: sections.contains(.queue)
                ? MCPQueueSnapshot(totalCount: 3, currentIndex: 0, upcoming: [])
                : nil,
            outputs: sections.contains(.outputs)
                ? [MCPOutputDevice(udn: "local", name: "Mac", kind: "local", isActive: true)]
                : nil,
            library: sections.contains(.library)
                ? MCPLibraryOverview(isReady: !simulateLibraryNotReady, songs: 1200, music: 1100, albums: 90, artists: 45, playlists: 8)
                : nil,
            sources: sections.contains(.sources)
                ? [MCPSourceSummary(id: "src-1", name: "NAS", type: "smb", enabled: true, songCount: 1200)]
                : nil,
            settings: sections.contains(.settings)
                ? [MCPSettingEntry(id: "playback.gapless", value: "Enabled")]
                : nil
        )
    }

    func history(_ request: MCPHistoryRequest) async throws -> MCPHistoryResponse {
        MCPHistoryResponse(
            view: request.view,
            range: request.range,
            totalPlayCount: 42,
            totalListeningSeconds: 9800,
            items: [MCPHistoryEntryItem(id: "song-1", title: "So What", subtitle: "Miles Davis", playCount: 12)]
        )
    }

    func modifyQueue(_ request: MCPQueueRequest) async throws -> MCPQueueResponse {
        queueRequests.append(request)
        return MCPQueueResponse(
            action: request.action,
            affectedCount: max(1, request.ids.count),
            summary: "Started playback",
            playback: MCPPlaybackStateSnapshot(isPlaying: true)
        )
    }

    func controlPlayback(_ request: MCPPlaybackRequest) async throws -> MCPPlaybackResponse {
        playbackRequests.append(request)
        var warnings: [String] = []
        if request.volumePercent != nil {
            warnings.append("Volume ignored in Direct Passthrough mode.")
        }
        return MCPPlaybackResponse(
            playback: MCPPlaybackStateSnapshot(isPlaying: request.action != .pause, shuffle: request.shuffle ?? false),
            warnings: warnings
        )
    }

    func editPlaylist(_ request: MCPPlaylistEditRequest) async throws -> MCPPlaylistEditResponse {
        playlistRequests.append(request)
        if simulateMirrorPlaylist, let pid = request.playlistID {
            throw MCPToolError.readOnlyMirrorPlaylist(pid)
        }
        return MCPPlaylistEditResponse(
            playlistID: request.playlistID ?? "pl-new",
            name: request.name ?? "Late Night",
            songCount: request.songIDs.count,
            appliedCount: request.songIDs.count
        )
    }

    func setFavorite(_ request: MCPFavoriteRequest) async throws -> MCPFavoriteResponse {
        favoriteRequests.append(request)
        return MCPFavoriteResponse(targetType: request.targetType, id: request.id, title: "So What", liked: request.liked)
    }

    func performAdmin(_ request: MCPAdminRequest) async throws -> MCPAdminResponse {
        adminRequests.append(request)
        return MCPAdminResponse(action: request.action, applied: true, detail: "Applied")
    }
}

@Suite("MCP Server Engine")
struct MCPServerEngineTests {

    @Test("Paging cannot reuse an empty page or overflow the next offset")
    func paginationBoundaries() throws {
        let page = MCPSearchResponse(totalMatched: 70_000, items: [], offset: 5_000)
        #expect(!page.hasMore)
        #expect(page.nextCursor == nil)
        #expect(throws: MCPToolError.self) {
            try MCPCursorCodec.decode(MCPCursorCodec.encode(offset: .max))
        }
    }

    @Test("The activity list contains no request text or library data")
    func privateCallHistory() async throws {
        let engine = MCPServerEngine(bridge: MockMCPBridge(), configuration: MCPServerConfiguration(isEnabled: true))
        let response = try #require(await engine.handle(MCPJSONRPCRequest(
            id: .int(55), method: "tools/call",
            params: ["name": "search", "arguments": ["kind": "song", "query": "private request"]]
        )))
        let result = try #require(try response.result?.decode(MCPCallToolResult.self))
        #expect(!result.isError)
        let records = await engine.recentInvocations()
        #expect(records.count == 1)
        let log = String(decoding: try JSONEncoder().encode(records), as: UTF8.self)
        #expect(log.contains("search"))
        #expect(!log.contains("private request"))
        #expect(!log.contains("Kind of Blue"))
        #expect(!log.contains("song-1"))
    }

    @Test("Initialize negotiates version, creates session, and tracks lifecycle")
    func sessionLifecycle() async throws {
        let bridge = MockMCPBridge()
        let engine = MCPServerEngine(
            bridge: bridge,
            configuration: MCPServerConfiguration(isEnabled: true, allowedTiers: [.read], serverVersion: "1.15.3")
        )

        let initBody = try JSONEncoder().encode(
            MCPJSONRPCRequest(
                id: .int(1),
                method: "initialize",
                params: ["protocolVersion": "2025-06-18"]
            )
        )
        let initOutcome = await engine.handleHTTPPost(body: initBody, sessionID: nil, protocolVersionHeader: nil)
        #expect(initOutcome.statusCode == 200)
        #expect(initOutcome.negotiatedProtocolVersion == "2025-06-18")
        let initDecoded = try JSONDecoder().decode(MCPJSONRPCResponse.self, from: try #require(initOutcome.body))
        #expect(initDecoded.result?["capabilities"]?["tools"]?["listChanged"] == .bool(false))
        let sessionID = try #require(initOutcome.sessionID)
        #expect(await engine.activeSessionCount() == 1)

        // Unsupported MCP-Protocol-Version header returns 400 Bad Request.
        let pingBody = try JSONEncoder().encode(MCPJSONRPCRequest(id: .int(2), method: "ping"))
        let badVersion = await engine.handleHTTPPost(body: pingBody, sessionID: sessionID, protocolVersionHeader: "2099-01-01")
        #expect(badVersion.statusCode == 400)

        // JSON-RPC batching is rejected under MCP 2025-06-18 and accepted under 2025-03-26.
        let batchBody = try JSONEncoder().encode([MCPJSONRPCRequest(id: .int(3), method: "ping")])
        let rejectedBatch = await engine.handleHTTPPost(body: batchBody, sessionID: sessionID, protocolVersionHeader: "2025-06-18")
        #expect(rejectedBatch.statusCode == 400)
        let legacyBatch = await engine.handleHTTPPost(body: batchBody, sessionID: sessionID, protocolVersionHeader: "2025-03-26")
        #expect(legacyBatch.statusCode == 200)

        // Notification returns 202 Accepted with empty body.
        let notifBody = try JSONEncoder().encode(MCPJSONRPCRequest(id: nil, method: "notifications/initialized"))
        let notifOutcome = await engine.handleHTTPPost(body: notifBody, sessionID: sessionID, protocolVersionHeader: "2025-06-18")
        #expect(notifOutcome.statusCode == 202)
        #expect(notifOutcome.body == nil)

        // Closing session invalidates subsequent calls with 404.
        #expect(await engine.closeSession(sessionID) == true)
        let staleOutcome = await engine.handleHTTPPost(body: pingBody, sessionID: sessionID, protocolVersionHeader: "2025-06-18")
        #expect(staleOutcome.statusCode == 404)
    }

    @Test("Permission tier gate blocks unauthorized tool calls without touching bridge")
    func permissionGateBlocksWrites() async throws {
        let bridge = MockMCPBridge()
        let engine = MCPServerEngine(
            bridge: bridge,
            configuration: MCPServerConfiguration(isEnabled: true, allowedTiers: [.read])
        )

        let call = MCPJSONRPCRequest(
            id: .int(10),
            method: "tools/call",
            params: [
                "name": "control_playback",
                "arguments": ["action": "pause"],
            ]
        )
        let response = try #require(await engine.handle(call))
        let result = try #require(try response.result?.decode(MCPCallToolResult.self))
        #expect(result.isError == true)
        #expect(result.structuredContent?["error_code"] == .string("PERMISSION_DENIED"))
        #expect(await bridge.playbackRequests.isEmpty)
    }

    @Test("Search enforces limit bounds, cursor decoding, resource links, and actionable errors")
    func searchClampingAndErrors() async throws {
        let bridge = MockMCPBridge()
        let engine = MCPServerEngine(
            bridge: bridge,
            configuration: MCPServerConfiguration(isEnabled: true, allowedTiers: [.read])
        )

        let cursor = MCPCursorCodec.encode(offset: 10)
        let searchReq = MCPJSONRPCRequest(
            id: .int(11),
            method: "tools/call",
            params: [
                "name": "search",
                "arguments": [
                    "kind": "song",
                    "query": "Blue",
                    "limit": 9999,
                    "cursor": .string(cursor),
                ],
            ]
        )
        let response = try #require(await engine.handle(searchReq))
        let result = try #require(try response.result?.decode(MCPCallToolResult.self))
        #expect(result.isError == false)
        #expect(result.structuredContent?["total_matched"] == .int(25))
        #expect(result.content.contains(where: { $0.type == "resource_link" && $0.uri == "primuse://song/song-1" }))

        let recorded = try #require(await bridge.searchRequests.last)
        #expect(recorded.limit == MCPBounds.maxPageLimit)
        #expect(recorded.offset == 10)

        // Library not ready surfaces structured actionable error.
        await bridge.setSimulateLibraryNotReady(true)
        let notReadyResp = try #require(await engine.handle(searchReq))
        let notReadyResult = try #require(try notReadyResp.result?.decode(MCPCallToolResult.self))
        #expect(notReadyResult.isError == true)
        #expect(notReadyResult.structuredContent?["error_code"] == .string("LIBRARY_NOT_READY"))
        #expect(notReadyResult.structuredContent?["hint"]?.stringValue?.contains("get_status") == true)
    }

    @Test("Curate and playback tools route arguments and preserve mirror playlist protection")
    func writeToolsAndMirrorGuard() async throws {
        let bridge = MockMCPBridge()
        let engine = MCPServerEngine(
            bridge: bridge,
            configuration: MCPServerConfiguration(isEnabled: true, allowedTiers: [.read, .playback, .curate])
        )

        let playResp = try #require(await engine.handle(MCPJSONRPCRequest(
            id: .int(20),
            method: "tools/call",
            params: [
                "name": "control_playback",
                "arguments": ["action": "play", "shuffle": true, "volume_percent": 60],
            ]
        )))
        let playResult = try #require(try playResp.result?.decode(MCPCallToolResult.self))
        #expect(playResult.isError == false)
        #expect(playResult.structuredContent?["warnings"]?.arrayValue?.count == 1)

        await bridge.setSimulateMirrorPlaylist(true)
        let editResp = try #require(await engine.handle(MCPJSONRPCRequest(
            id: .int(21),
            method: "tools/call",
            params: [
                "name": "edit_playlist",
                "arguments": ["action": "append", "playlist_id": "mirror-1", "song_ids": ["song-1"]],
            ]
        )))
        let editResult = try #require(try editResp.result?.decode(MCPCallToolResult.self))
        #expect(editResult.isError == true)
        #expect(editResult.structuredContent?["error_code"] == .string("READ_ONLY_MIRROR_PLAYLIST"))
    }

    @Test("Resources list and read work for named and entity URIs")
    func resourceRead() async throws {
        let bridge = MockMCPBridge()
        let engine = MCPServerEngine(
            bridge: bridge,
            configuration: MCPServerConfiguration(isEnabled: true, allowedTiers: [.read])
        )

        let listResp = try #require(await engine.handle(MCPJSONRPCRequest(id: .int(30), method: "resources/list")))
        #expect(listResp.result?["resources"]?.arrayValue?.count == MCPToolCatalog.resources.count - 1)

        let templatesResp = try #require(await engine.handle(MCPJSONRPCRequest(id: .int(33), method: "resources/templates/list")))
        let templates = try #require(templatesResp.result?["resourceTemplates"]?.arrayValue)
        #expect(templates.count == MCPEntityKind.allCases.count - 1)
        #expect(templates.contains(where: { $0["uriTemplate"] == .string("primuse://song/{id}") }))

        let readNamed = try #require(await engine.handle(MCPJSONRPCRequest(
            id: .int(31),
            method: "resources/read",
            params: ["uri": "primuse://library/overview"]
        )))
        let contents = try #require(readNamed.result?["contents"]?.arrayValue?.first)
        #expect(contents["text"]?.stringValue?.contains("1200") == true)

        let readEntity = try #require(await engine.handle(MCPJSONRPCRequest(
            id: .int(32),
            method: "resources/read",
            params: ["uri": "primuse://song/song-1"]
        )))
        let entityText = readEntity.result?["contents"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        #expect(entityText.contains("So What"))
    }

    @Test("Search rejects empty query when search_lyrics is true and tracks activity/session clearing")
    func lyricsValidationActivityLogAndSessionClear() async throws {
        let bridge = MockMCPBridge()
        let engine = MCPServerEngine(
            bridge: bridge,
            configuration: MCPServerConfiguration(isEnabled: true, allowedTiers: [.read, .lyrics])
        )

        let initPayload = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#.utf8)
        let initRes = await engine.handleHTTPPost(body: initPayload, sessionID: nil, protocolVersionHeader: nil)
        let sid = try #require(initRes.sessionID)
        #expect(await engine.activeSessionCount() == 1)

        // search_lyrics=true without query -> structured INVALID_ARGUMENT error recorded in activity log.
        let badLyricsResp = try #require(await engine.handle(MCPJSONRPCRequest(
            id: .int(40),
            method: "tools/call",
            params: ["name": "search", "arguments": ["kind": "song", "search_lyrics": true]]
        )))
        let badLyricsResult = try #require(try badLyricsResp.result?.decode(MCPCallToolResult.self))
        #expect(badLyricsResult.isError == true)
        #expect(badLyricsResult.structuredContent?["error_code"] == .string("INVALID_ARGUMENT"))

        // Successful tool call recorded after error (most recent first).
        _ = await engine.handle(MCPJSONRPCRequest(
            id: .int(41),
            method: "tools/call",
            params: ["name": "get_status", "arguments": [:]]
        ))
        let history = await engine.recentInvocations()
        #expect(history.count == 2)
        #expect(history[0].toolName == "get_status")
        #expect(history[0].succeeded == true)
        #expect(history[1].toolName == "search")
        #expect(history[1].succeeded == false)
        #expect(history[1].errorCode == "INVALID_ARGUMENT")

        await engine.clearInvocations()
        #expect(await engine.recentInvocations().isEmpty)

        // Clearing all sessions revokes existing session IDs (used on token rotation).
        await engine.clearAllSessions()
        #expect(await engine.activeSessionCount() == 0)
        let pingAfterClear = await engine.handleHTTPPost(
            body: Data(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#.utf8),
            sessionID: sid,
            protocolVersionHeader: "2025-06-18"
        )
        #expect(pingAfterClear.statusCode == 404)
    }
}
#endif
