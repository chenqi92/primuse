#if os(macOS)
import Foundation
import Testing
@testable import PrimuseKit

/// Answers every call with text that must not reach a client without permission, and can change the
/// engine's configuration while a call is running.
private actor SecretBridge: MCPBridge {
    static let secret = "private-answer"

    private(set) var calls: [String] = []
    private(set) var searches: [MCPSearchRequest] = []
    private(set) var fetches: [MCPFetchRequest] = []
    private(set) var queueRequests: [MCPQueueRequest] = []
    private var duringCall: (@Sendable () async -> Void)?

    func setDuringCall(_ action: (@Sendable () async -> Void)?) { duringCall = action }

    private func note(_ call: String) async {
        calls.append(call)
        await duringCall?()
    }

    func search(_ request: MCPSearchRequest) async throws -> MCPSearchResponse {
        searches.append(request)
        await note("search")
        return MCPSearchResponse(
            totalMatched: 1,
            items: [MCPSearchItem(id: "s", kind: request.kind, title: Self.secret)],
            offset: request.offset
        )
    }

    func fetch(_ request: MCPFetchRequest) async throws -> MCPFetchResponse {
        fetches.append(request)
        await note("fetch")
        return MCPFetchResponse(id: request.id, kind: request.kind, title: Self.secret)
    }

    func status(sections: Set<MCPStatusSection>) async throws -> MCPStatusResponse {
        await note("status")
        return MCPStatusResponse(playback: MCPPlaybackStateSnapshot())
    }

    func history(_ request: MCPHistoryRequest) async throws -> MCPHistoryResponse {
        await note("history")
        return MCPHistoryResponse(
            view: request.view, range: request.range, totalPlayCount: 1, totalListeningSeconds: 1,
            items: [MCPHistoryEntryItem(title: Self.secret)]
        )
    }

    func modifyQueue(_ request: MCPQueueRequest) async throws -> MCPQueueResponse {
        queueRequests.append(request)
        await note("queue")
        return MCPQueueResponse(action: request.action, affectedCount: 1, summary: Self.secret, playback: MCPPlaybackStateSnapshot())
    }

    func controlPlayback(_ request: MCPPlaybackRequest) async throws -> MCPPlaybackResponse {
        await note("playback")
        return MCPPlaybackResponse(playback: MCPPlaybackStateSnapshot())
    }

    func editPlaylist(_ request: MCPPlaylistEditRequest) async throws -> MCPPlaylistEditResponse {
        await note("playlist")
        throw MCPToolError.notFound(Self.secret)
    }

    func setFavorite(_ request: MCPFavoriteRequest) async throws -> MCPFavoriteResponse {
        await note("favorite")
        return MCPFavoriteResponse(targetType: request.targetType, id: request.id, title: Self.secret, liked: request.liked)
    }

    func performAdmin(_ request: MCPAdminRequest) async throws -> MCPAdminResponse {
        await note("admin")
        return MCPAdminResponse(action: request.action, applied: true, detail: Self.secret)
    }
}

@Suite("MCP privacy")
struct MCPPrivacyTests {
    private static let everythingElse = Set(MCPPermissionTier.allCases)

    private func makeEngine(
        _ bridge: SecretBridge,
        _ tiers: Set<MCPPermissionTier>,
        isEnabled: Bool = true,
        token: String = "token"
    ) -> MCPServerEngine {
        MCPServerEngine(
            bridge: bridge,
            configuration: MCPServerConfiguration(isEnabled: isEnabled, allowedTiers: tiers, authToken: token)
        )
    }

    private func call(_ engine: MCPServerEngine, _ tool: String, _ arguments: MCPJSONValue) async throws -> MCPCallToolResult {
        let response = try #require(await engine.handle(MCPJSONRPCRequest(
            id: .int(1), method: "tools/call", params: ["name": .string(tool), "arguments": arguments]
        )))
        return try #require(try response.result?.decode(MCPCallToolResult.self))
    }

    private func read(_ engine: MCPServerEngine, _ uri: String) async throws -> MCPJSONRPCResponse {
        try #require(await engine.handle(MCPJSONRPCRequest(id: .int(1), method: "resources/read", params: ["uri": .string(uri)])))
    }

    private func list(_ engine: MCPServerEngine, _ method: String, _ key: String, field: String) async throws -> [String] {
        let response = try #require(await engine.handle(MCPJSONRPCRequest(id: .int(1), method: method)))
        return try #require(response.result?[key]?.arrayValue).compactMap { $0[field]?.stringValue }
    }

    // MARK: Permissions

    @Test("Only reading is allowed to begin with, and no permission implies another")
    func defaultsAndIndependence() {
        #expect(MCPPermissionTier.allCases.filter(\.isDefaultAllowed) == [.read])
        #expect(MCPServerConfiguration().allowedTiers == [.read])
        #expect(Set(MCPPermissionTier.allCases.map(\.rawValue))
            == ["read", "history", "lyrics", "folders", "playback", "curate", "admin"])

        for granted in MCPPermissionTier.allCases {
            let configuration = MCPServerConfiguration(isEnabled: true, allowedTiers: [granted])
            for tier in MCPPermissionTier.allCases {
                #expect(configuration.allows(tier) == (tier == granted || tier == .read))
            }
        }
        #expect(MCPAccessScope(allowedTiers: [.read, .playback, .curate, .admin]) == .none)
        #expect(MCPAccessScope(allowedTiers: [.lyrics]).tiers == [.lyrics])
    }

    @Test("A request without an access scope has no sensitive access")
    func requestsFailClosed() {
        #expect(MCPSearchRequest(kind: .song).access == .none)
        #expect(MCPFetchRequest(kind: .song, id: "s").access == .none)
        #expect(MCPQueueRequest(action: .append).access == .none)
        #expect(throws: MCPToolError.self) { try MCPSearchRequest(kind: .folder).authorizeOptions() }
        #expect(throws: MCPToolError.self) { try MCPFetchRequest(kind: .song, id: "s", include: [.stats]).authorizeOptions() }
    }

    struct SensitiveCall: Sendable, CustomTestStringConvertible {
        let tier: MCPPermissionTier
        let tool: String
        let arguments: MCPJSONValue
        var testDescription: String { "\(tool) needs \(tier.rawValue): \(arguments)" }
    }

    static let sensitiveCalls: [SensitiveCall] = [
        SensitiveCall(tier: .history, tool: "get_history", arguments: ["view": "recent"]),
        SensitiveCall(tier: .history, tool: "search", arguments: ["kind": "song", "filters": ["unplayed_only": true]]),
        SensitiveCall(tier: .history, tool: "fetch", arguments: ["kind": "song", "id": "s", "include": ["stats"]]),
        SensitiveCall(tier: .history, tool: "fetch", arguments: ["kind": "podcast", "id": "s", "include": ["tracks", "stats"]]),
        SensitiveCall(tier: .lyrics, tool: "search", arguments: ["kind": "song", "query": "moon", "search_lyrics": true]),
        SensitiveCall(tier: .lyrics, tool: "fetch", arguments: ["kind": "song", "id": "current", "include": ["lyrics"]]),
        SensitiveCall(tier: .folders, tool: "search", arguments: ["kind": "folder", "filters": ["source_id": "x"]]),
        SensitiveCall(tier: .folders, tool: "search", arguments: ["kind": "song", "filters": ["parent_path": "/a"]]),
        SensitiveCall(tier: .folders, tool: "fetch", arguments: ["kind": "folder", "id": "x::/a"]),
    ]

    @Test("A sensitive option is refused before the bridge is asked, whatever else is allowed", arguments: sensitiveCalls)
    func sensitiveOptionIsRefused(_ sensitive: SensitiveCall) async throws {
        let bridge = SecretBridge()
        let engine = makeEngine(bridge, Self.everythingElse.subtracting([sensitive.tier]))
        let result = try await call(engine, sensitive.tool, sensitive.arguments)
        #expect(result.isError == true)
        #expect(result.structuredContent?["error_code"] == .string("PERMISSION_DENIED"))
        #expect(result.structuredContent?["message"]?.stringValue?.contains("'\(sensitive.tier.rawValue)'") == true)
        #expect(await bridge.calls.isEmpty)
    }

    @Test("The same option works with just its own permission", arguments: sensitiveCalls)
    func sensitiveOptionIsAllowed(_ sensitive: SensitiveCall) async throws {
        let bridge = SecretBridge()
        let result = try await call(makeEngine(bridge, [.read, sensitive.tier]), sensitive.tool, sensitive.arguments)
        #expect(result.isError == false)
        #expect(await bridge.calls.count == 1)
    }

    @Test("Ordinary reading needs nothing more")
    func plainReadsStillWork() async throws {
        let bridge = SecretBridge()
        let engine = makeEngine(bridge, [.read])
        #expect(try await call(engine, "search", ["kind": "song", "query": "moon", "filters": ["unplayed_only": false]]).isError == false)
        #expect(try await call(engine, "fetch", ["kind": "album", "id": "a", "include": ["tracks"]]).isError == false)
        #expect(try await call(engine, "fetch", ["kind": "song", "id": "s", "include": ["similar"]]).isError == false)
        #expect(try await call(engine, "get_status", ["sections": ["playback", "queue"]]).isError == false)
        #expect(await bridge.calls == ["search", "fetch", "fetch", "status"])
    }

    @Test("Song radio requires history even when playback is allowed")
    func songRadioRequiresHistory() async throws {
        let bridge = SecretBridge()
        let radio: MCPJSONValue = ["action": "play_now", "target_type": "song_radio"]
        let limited = makeEngine(bridge, [.playback])
        #expect(try await call(limited, "manage_queue", radio).isError == true)
        #expect(await bridge.calls.isEmpty)
        let granted = makeEngine(bridge, [.playback, .history])
        #expect(try await call(granted, "manage_queue", radio).isError == false)
        #expect(await bridge.calls == ["queue"])
    }

    @Test("An admin can adjust playback but cannot turn on translation or arbitrary settings")
    func writableSettings() async throws {
        let bridge = SecretBridge()
        let engine = makeEngine(bridge, Set(MCPPermissionTier.allCases))
        for key in ["lyrics.translationEnabled", "appearance.activityStatus", "mcp.enabled"] {
            let denied = try await call(engine, "manage_app", [
                "action": "set_setting", "setting_id": .string(key), "bool_value": true,
            ])
            #expect(denied.isError)
        }
        #expect(await bridge.calls.isEmpty)
        let allowed = try await call(engine, "manage_app", [
            "action": "set_setting", "setting_id": "playback.gapless", "bool_value": true,
        ])
        #expect(!allowed.isError)
        #expect(await bridge.calls == ["admin"])
    }

    @Test("The bridge is told which sensitive data it may draw on")
    func accessReachesTheBridge() async throws {
        let bridge = SecretBridge()
        _ = try await call(makeEngine(bridge, [.read, .playback]), "search", ["kind": "song", "query": "moon"])
        _ = try await call(makeEngine(bridge, [.read, .folders]), "search", ["kind": "song", "query": "moon"])
        #expect(await bridge.searches.map(\.access) == [.none, MCPAccessScope(folders: true)])

        let play: MCPJSONValue = ["action": "play_now", "target_type": "smart_playlist", "ids": ["p"]]
        _ = try await call(makeEngine(bridge, [.read, .playback]), "manage_queue", play)
        _ = try await call(makeEngine(bridge, [.read, .playback, .history]), "manage_queue", play)
        #expect(await bridge.queueRequests.map(\.access.history) == [false, true])
    }

    // MARK: Resources and lists

    @Test("Resources follow the same permissions as the tools")
    func resourceReads() async throws {
        let bridge = SecretBridge()
        let engine = makeEngine(bridge, Self.everythingElse.subtracting([.history, .folders]))
        for uri in [MCPToolCatalog.listeningSummaryURI, "primuse://folder/x::/a"] {
            let response = try await read(engine, uri)
            #expect(response.result == nil)
            #expect(response.error?.data?["error_code"] == .string("PERMISSION_DENIED"))
        }
        #expect(await bridge.calls.isEmpty)

        // A song is still readable, only without its plays.
        #expect(try await read(engine, "primuse://song/s").error == nil)
        #expect(await bridge.fetches.last?.include == [])

        let permitted = makeEngine(bridge, [.read, .history, .folders])
        #expect(try await read(permitted, MCPToolCatalog.listeningSummaryURI).error == nil)
        #expect(try await read(permitted, "primuse://folder/x::/a").error == nil)
        #expect(try await read(permitted, "primuse://song/s").error == nil)
        #expect(await bridge.fetches.last?.include == [.stats])
    }

    @Test("Lists leave out what is not allowed")
    func listsAreFiltered() async throws {
        let bridge = SecretBridge()
        let closed = makeEngine(bridge, [.read])
        #expect(try await !list(closed, "resources/list", "resources", field: "uri").contains(MCPToolCatalog.listeningSummaryURI))
        #expect(try await !list(closed, "resources/templates/list", "resourceTemplates", field: "uriTemplate").contains("primuse://folder/{id}"))
        #expect(try await !list(closed, "prompts/list", "prompts", field: "name").contains("listening_retrospective"))
        #expect(try await !list(closed, "tools/list", "tools", field: "name").contains("get_history"))

        let open = makeEngine(bridge, [.read, .history, .folders])
        #expect(try await list(open, "resources/list", "resources", field: "uri").contains(MCPToolCatalog.listeningSummaryURI))
        #expect(try await list(open, "resources/templates/list", "resourceTemplates", field: "uriTemplate").contains("primuse://folder/{id}"))
        #expect(try await list(open, "prompts/list", "prompts", field: "name").contains("listening_retrospective"))
    }

    @Test("Schemas only describe allowed options")
    func schemasAreFiltered() throws {
        func text(_ tiers: Set<MCPPermissionTier>) throws -> String {
            let tools = MCPToolCatalog.tools(allowedTiers: tiers).filter { $0.name == "search" || $0.name == "fetch" }
            return String(decoding: try JSONEncoder().encode(tools), as: UTF8.self)
        }
        let closed = try text([.read, .playback, .curate, .admin])
        for word in ["lyrics", "unplayed_only", "stats", "folder", "parent_path"] {
            #expect(!closed.contains(word), "'\(word)' is described without permission")
        }
        #expect(try text([.read, .lyrics]).contains("search_lyrics"))
        #expect(try !text([.read, .lyrics]).contains("unplayed_only"))
        #expect(try text([.read, .history]).contains("unplayed_only"))
        #expect(try text([.read, .folders]).contains("parent_path"))
    }

    @Test("Prompts ask only for what can be answered")
    func promptsAdapt() async throws {
        func text(_ name: String, _ tiers: Set<MCPPermissionTier>) throws -> String {
            try MCPToolCatalog.renderPrompt(name: name, arguments: ["mood": "calm"], allowedTiers: tiers)
                .messages.compactMap(\.content.text).joined()
        }
        let mood = try text("curate_mood_playlist", [.read])
        #expect(!mood.contains("get_history") && !mood.contains("search_lyrics") && !mood.contains("edit_playlist"))
        #expect(try text("curate_mood_playlist", [.read, .history, .lyrics, .curate]).contains("get_history"))
        #expect(try text("nightly_listening_brief", [.read]).contains("include=['similar']"))
        #expect(throws: MCPToolError.self) { _ = try text("listening_retrospective", [.read, .lyrics]) }

        let engine = makeEngine(SecretBridge(), [.read])
        let response = try #require(await engine.handle(MCPJSONRPCRequest(
            id: .int(1), method: "prompts/get", params: ["name": "listening_retrospective"]
        )))
        #expect(response.error?.data?["error_code"] == .string("PERMISSION_DENIED"))
    }

    // MARK: Revocation

    @Test("An answer is withheld when its permission is taken away while it is worked out")
    func revokedDuringCall() async throws {
        let bridge = SecretBridge()
        let engine = makeEngine(bridge, [.read, .history, .curate])
        await bridge.setDuringCall {
            await engine.updateConfiguration(MCPServerConfiguration(isEnabled: true, allowedTiers: [.read], authToken: "token"))
        }
        let result = try await call(engine, "get_history", ["view": "recent"])
        #expect(await bridge.calls == ["history"])
        #expect(result.structuredContent?["error_code"] == .string("PERMISSION_DENIED"))
        #expect(!String(describing: result).contains(SecretBridge.secret))
    }

    @Test("A search that could match paths is withheld when folders are revoked")
    func revokedAccessTheRequestDidNotName() async throws {
        let bridge = SecretBridge()
        let engine = makeEngine(bridge, [.read, .folders])
        await bridge.setDuringCall {
            await engine.updateConfiguration(MCPServerConfiguration(isEnabled: true, allowedTiers: [.read], authToken: "token"))
        }
        let result = try await call(engine, "search", ["kind": "song", "query": "moon"])
        #expect(result.isError == true)
        #expect(!String(describing: result).contains(SecretBridge.secret))

        let resource = makeEngine(bridge, [.read, .history])
        await bridge.setDuringCall {
            await resource.updateConfiguration(MCPServerConfiguration(isEnabled: true, allowedTiers: [.read], authToken: "token"))
        }
        #expect(try await read(resource, "primuse://song/s").error?.data?["error_code"] == .string("PERMISSION_DENIED"))
    }

    @Test("Turning the server off or replacing the token withholds running answers")
    func disabledOrRotatedDuringCall() async throws {
        for next in [
            MCPServerConfiguration(isEnabled: false, allowedTiers: [.read], authToken: "token"),
            MCPServerConfiguration(isEnabled: true, allowedTiers: [.read], authToken: "another"),
        ] {
            let bridge = SecretBridge()
            let engine = makeEngine(bridge, [.read])
            await bridge.setDuringCall { await engine.updateConfiguration(next) }
            let result = try await call(engine, "search", ["kind": "song"])
            #expect(result.isError == true)
            #expect(!String(describing: result).contains(SecretBridge.secret))
        }
        let bridge = SecretBridge()
        let off = makeEngine(bridge, [.read], isEnabled: false)
        #expect(try await call(off, "search", ["kind": "song"]).structuredContent?["error_code"] == .string("UNAVAILABLE"))
        #expect(try await read(off, "primuse://sources").error != nil)
        #expect(await bridge.calls.isEmpty)
    }

    @Test("A change that was under way is reported as possibly applied, and errors are withheld too")
    func revokedDuringMutation() async throws {
        let bridge = SecretBridge()
        let engine = makeEngine(bridge, [.read, .curate])
        await bridge.setDuringCall {
            await engine.updateConfiguration(MCPServerConfiguration(isEnabled: true, allowedTiers: [.read], authToken: "token"))
        }
        let result = try await call(engine, "edit_playlist", ["action": "create", "name": "x"])
        #expect(result.structuredContent?["message"]?.stringValue?.contains("may already have been applied") == true)
        #expect(!String(describing: result).contains(SecretBridge.secret))
    }

    @Test("A new grant never revives a previously revoked in-flight history request")
    func revokeAndGrantDuringCall() async throws {
        let bridge = SecretBridge()
        let engine = makeEngine(bridge, [.read, .history])
        await bridge.setDuringCall {
            await engine.updateConfiguration(MCPServerConfiguration(isEnabled: true, allowedTiers: [.read], authToken: "token"))
            await engine.updateConfiguration(MCPServerConfiguration(isEnabled: true, allowedTiers: [.read, .history], authToken: "token"))
        }
        let result = try await call(engine, "get_history", ["view": "recent"])
        #expect(result.structuredContent?["error_code"] == .string("PERMISSION_DENIED"))
        #expect(!String(describing: result).contains(SecretBridge.secret))
    }

    @Test("Changes that take nothing from the request leave its answer alone")
    func unrelatedChangeDuringCall() async throws {
        let bridge = SecretBridge()
        let engine = makeEngine(bridge, [.read, .admin])
        await bridge.setDuringCall {
            await engine.updateConfiguration(MCPServerConfiguration(isEnabled: true, allowedTiers: [.read, .lyrics], authToken: "token"))
        }
        #expect(try await call(engine, "search", ["kind": "song"]).isError == false)
    }

    @Test("A batch gives up earlier answers when a later request sees a permission revoked")
    func revokedDuringBatch() async throws {
        let bridge = SecretBridge()
        let engine = makeEngine(bridge, [.read, .history])
        await bridge.setDuringCall { [weak bridge] in
            guard await bridge?.calls.count == 2 else { return }
            await engine.updateConfiguration(MCPServerConfiguration(isEnabled: true, allowedTiers: [.read], authToken: "token"))
        }
        let requests = [
            MCPJSONRPCRequest(id: .int(1), method: "tools/call", params: ["name": "get_history", "arguments": ["view": "recent"]]),
            MCPJSONRPCRequest(id: .int(2), method: "tools/call", params: ["name": "get_status", "arguments": [:]]),
        ]
        let outcome = await engine.handleHTTPPost(
            body: try JSONEncoder().encode(requests), sessionID: nil, protocolVersionHeader: "2025-03-26"
        )
        let text = String(decoding: try #require(outcome.body), as: UTF8.self)
        #expect(await bridge.calls == ["history", "status"])
        #expect(!text.contains(SecretBridge.secret))
        #expect(text.contains("PERMISSION_DENIED"))
    }

    @Test("Narrowing is told apart from widening")
    func narrowing() {
        let base = MCPServerConfiguration(isEnabled: true, allowedTiers: [.read, .lyrics], authToken: "a")
        var next = base
        #expect(!base.isNarrowed(by: next))
        next.allowedTiers.insert(.history)
        #expect(!base.isNarrowed(by: next))
        next.allowedTiers.remove(.lyrics)
        #expect(base.isNarrowed(by: next))
        next = base
        next.isEnabled = false
        #expect(base.isNarrowed(by: next))
        next = base
        next.authToken = "b"
        #expect(base.isNarrowed(by: next))
    }
}
#endif
