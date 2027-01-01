import Foundation

/// Outcome of routing an HTTP MCP payload through `MCPServerEngine`.
public struct MCPHTTPDispatchResult: Sendable {
    public let statusCode: Int
    public let body: Data?
    public let sessionID: String?
    public let negotiatedProtocolVersion: String?

    public init(
        statusCode: Int,
        body: Data? = nil,
        sessionID: String? = nil,
        negotiatedProtocolVersion: String? = nil
    ) {
        self.statusCode = statusCode
        self.body = body
        self.sessionID = sessionID
        self.negotiatedProtocolVersion = negotiatedProtocolVersion
    }
}

/// Pure protocol router for Primuse's MCP Server.
/// Testable directly without sockets, UI, or AppServices.
public actor MCPServerEngine {
    private static let maxSessions = 64
    private static let maxInvocations = 25
    private static let sessionTTL: TimeInterval = 24 * 60 * 60

    private struct SessionState {
        var lastSeen: Date
        var protocolVersion: String
    }

    private let bridge: any MCPBridge
    private let onActivity: (@Sendable (MCPInvocationRecord?, Int) -> Void)?
    private var configuration: MCPServerConfiguration
    private var sessions: [String: SessionState] = [:]
    private var invocations: [MCPInvocationRecord] = []

    public init(
        bridge: any MCPBridge,
        configuration: MCPServerConfiguration,
        onActivity: (@Sendable (MCPInvocationRecord?, Int) -> Void)? = nil
    ) {
        self.bridge = bridge
        self.configuration = configuration
        self.onActivity = onActivity
    }

    public func updateConfiguration(_ configuration: MCPServerConfiguration) {
        self.configuration = configuration
    }

    public func currentConfiguration() -> MCPServerConfiguration {
        configuration
    }

    public func closeSession(_ sessionID: String) -> Bool {
        let removed = sessions.removeValue(forKey: sessionID) != nil
        if removed {
            onActivity?(nil, sessions.count)
        }
        return removed
    }

    public func clearAllSessions() {
        guard !sessions.isEmpty else { return }
        sessions.removeAll()
        onActivity?(nil, 0)
    }

    public func activeSessionCount() -> Int {
        pruneExpiredSessions(now: Date())
        return sessions.count
    }

    public func recentInvocations() -> [MCPInvocationRecord] {
        invocations
    }

    public func clearInvocations() {
        invocations.removeAll()
    }

    // MARK: - HTTP Streamable Entry

    public func handleHTTPPost(
        body: Data,
        sessionID: String?,
        protocolVersionHeader: String?
    ) async -> MCPHTTPDispatchResult {
        let now = Date()
        pruneExpiredSessions(now: now)

        if let protocolVersionHeader, !protocolVersionHeader.isEmpty,
           !MCPProtocolVersion.supported.contains(protocolVersionHeader) {
            let err = MCPJSONRPCResponse(
                id: nil,
                error: MCPJSONRPCError(
                    code: MCPJSONRPCError.invalidRequest,
                    message: "Unsupported MCP-Protocol-Version '\(protocolVersionHeader)'. Supported: \(MCPProtocolVersion.supported.joined(separator: ", "))."
                )
            )
            return MCPHTTPDispatchResult(statusCode: 400, body: encodeJSON(err))
        }

        var effectiveVersion = protocolVersionHeader ?? MCPProtocolVersion.latest
        if let sessionID {
            guard var state = sessions[sessionID] else {
                let err = MCPJSONRPCResponse(
                    id: nil,
                    error: MCPJSONRPCError(
                        code: MCPJSONRPCError.invalidRequest,
                        message: "Unknown or expired MCP session. Re-run initialize to start a new session."
                    )
                )
                return MCPHTTPDispatchResult(statusCode: 404, body: encodeJSON(err))
            }
            state.lastSeen = now
            sessions[sessionID] = state
            if protocolVersionHeader == nil {
                effectiveVersion = state.protocolVersion
            }
        }

        let decoder = JSONDecoder()
        if let single = try? decoder.decode(MCPJSONRPCRequest.self, from: body) {
            return await handleSingleOverHTTP(single, sessionID: sessionID, now: now)
        }
        if let batch = try? decoder.decode([MCPJSONRPCRequest].self, from: body), !batch.isEmpty {
            if effectiveVersion == MCPProtocolVersion.latest {
                let err = MCPJSONRPCResponse(
                    id: nil,
                    error: MCPJSONRPCError(
                        code: MCPJSONRPCError.invalidRequest,
                        message: "JSON-RPC batching was removed in MCP \(MCPProtocolVersion.latest). Send individual JSON-RPC requests."
                    )
                )
                return MCPHTTPDispatchResult(statusCode: 400, body: encodeJSON(err))
            }
            var responses: [MCPJSONRPCResponse] = []
            var createdSessionID: String?
            var negotiatedVersion: String?
            for req in batch {
                let outcome = await dispatchRequest(req, now: now)
                if let newSession = outcome.createdSessionID { createdSessionID = newSession }
                if let version = outcome.negotiatedVersion { negotiatedVersion = version }
                if let response = outcome.response { responses.append(response) }
            }
            if responses.isEmpty {
                return MCPHTTPDispatchResult(
                    statusCode: 202,
                    body: nil,
                    sessionID: createdSessionID ?? sessionID,
                    negotiatedProtocolVersion: negotiatedVersion ?? protocolVersionHeader
                )
            }
            return MCPHTTPDispatchResult(
                statusCode: 200,
                body: encodeJSON(responses),
                sessionID: createdSessionID ?? sessionID,
                negotiatedProtocolVersion: negotiatedVersion ?? protocolVersionHeader
            )
        }

        let parseError = MCPJSONRPCResponse(
            id: nil,
            error: MCPJSONRPCError(code: MCPJSONRPCError.parseError, message: "Invalid JSON-RPC 2.0 request payload.")
        )
        return MCPHTTPDispatchResult(statusCode: 400, body: encodeJSON(parseError))
    }

    /// Direct JSON-RPC entry point for unit testing and in-process callers.
    public func handle(_ request: MCPJSONRPCRequest) async -> MCPJSONRPCResponse? {
        await dispatchRequest(request, now: Date()).response
    }

    // MARK: - Dispatch

    private func handleSingleOverHTTP(
        _ request: MCPJSONRPCRequest,
        sessionID: String?,
        now: Date
    ) async -> MCPHTTPDispatchResult {
        let outcome = await dispatchRequest(request, now: now)
        guard let response = outcome.response else {
            return MCPHTTPDispatchResult(
                statusCode: 202,
                body: nil,
                sessionID: outcome.createdSessionID ?? sessionID,
                negotiatedProtocolVersion: outcome.negotiatedVersion
            )
        }
        return MCPHTTPDispatchResult(
            statusCode: 200,
            body: encodeJSON(response),
            sessionID: outcome.createdSessionID ?? sessionID,
            negotiatedProtocolVersion: outcome.negotiatedVersion
        )
    }

    private struct DispatchOutcome {
        let response: MCPJSONRPCResponse?
        let createdSessionID: String?
        let negotiatedVersion: String?
    }

    private func dispatchRequest(_ request: MCPJSONRPCRequest, now: Date) async -> DispatchOutcome {
        guard request.jsonrpc == "2.0" else {
            return DispatchOutcome(
                response: request.isNotification ? nil : MCPJSONRPCResponse(
                    id: request.id,
                    error: MCPJSONRPCError(code: MCPJSONRPCError.invalidRequest, message: "jsonrpc must be '2.0'.")
                ),
                createdSessionID: nil,
                negotiatedVersion: nil
            )
        }

        switch request.method {
        case "initialize":
            let requestedVersion = request.params?["protocolVersion"]?.stringValue
            let version = MCPProtocolVersion.negotiate(requested: requestedVersion)
            let sessionID = createSession(now: now, protocolVersion: version)
            let result: MCPJSONValue = [
                "protocolVersion": .string(version),
                "capabilities": [
                    "tools": ["listChanged": false],
                    "resources": ["subscribe": false, "listChanged": false],
                    "prompts": ["listChanged": false],
                ],
                "serverInfo": [
                    "name": .string(configuration.serverName),
                    "version": .string(configuration.serverVersion),
                ],
                "instructions": .string(
                    "Primuse local music library and player MCP server. Start with search to find stable IDs, fetch for details/lyrics, and get_status for current playback."
                ),
            ]
            return DispatchOutcome(
                response: request.isNotification ? nil : MCPJSONRPCResponse(id: request.id, result: result),
                createdSessionID: sessionID,
                negotiatedVersion: version
            )

        case "notifications/initialized", "notifications/cancelled":
            return DispatchOutcome(response: nil, createdSessionID: nil, negotiatedVersion: nil)

        case "ping":
            return DispatchOutcome(
                response: request.isNotification ? nil : MCPJSONRPCResponse(id: request.id, result: [:]),
                createdSessionID: nil,
                negotiatedVersion: nil
            )

        case "tools/list":
            let defs = MCPToolCatalog.tools(allowedTiers: configuration.allowedTiers)
            let encoded = (try? MCPJSONValue.fromEncodable(defs)) ?? .array([])
            return DispatchOutcome(
                response: request.isNotification ? nil : MCPJSONRPCResponse(id: request.id, result: ["tools": encoded]),
                createdSessionID: nil,
                negotiatedVersion: nil
            )

        case "tools/call":
            let response = await handleToolCall(request)
            return DispatchOutcome(
                response: request.isNotification ? nil : response,
                createdSessionID: nil,
                negotiatedVersion: nil
            )

        case "resources/list":
            let encoded = (try? MCPJSONValue.fromEncodable(MCPToolCatalog.resources)) ?? .array([])
            return DispatchOutcome(
                response: request.isNotification ? nil : MCPJSONRPCResponse(id: request.id, result: ["resources": encoded]),
                createdSessionID: nil,
                negotiatedVersion: nil
            )

        case "resources/templates/list":
            let encoded = (try? MCPJSONValue.fromEncodable(MCPToolCatalog.resourceTemplates)) ?? .array([])
            return DispatchOutcome(
                response: request.isNotification ? nil : MCPJSONRPCResponse(id: request.id, result: ["resourceTemplates": encoded]),
                createdSessionID: nil,
                negotiatedVersion: nil
            )

        case "resources/read":
            let response = await handleResourceRead(request)
            return DispatchOutcome(
                response: request.isNotification ? nil : response,
                createdSessionID: nil,
                negotiatedVersion: nil
            )

        case "prompts/list":
            let encoded = (try? MCPJSONValue.fromEncodable(MCPToolCatalog.prompts)) ?? .array([])
            return DispatchOutcome(
                response: request.isNotification ? nil : MCPJSONRPCResponse(id: request.id, result: ["prompts": encoded]),
                createdSessionID: nil,
                negotiatedVersion: nil
            )

        case "prompts/get":
            let response = handlePromptGet(request)
            return DispatchOutcome(
                response: request.isNotification ? nil : response,
                createdSessionID: nil,
                negotiatedVersion: nil
            )

        default:
            return DispatchOutcome(
                response: request.isNotification ? nil : MCPJSONRPCResponse(
                    id: request.id,
                    error: MCPJSONRPCError(
                        code: MCPJSONRPCError.methodNotFound,
                        message: "Method '\(request.method)' is not supported."
                    )
                ),
                createdSessionID: nil,
                negotiatedVersion: nil
            )
        }
    }

    // MARK: - Tool Calls

    private func handleToolCall(_ request: MCPJSONRPCRequest) async -> MCPJSONRPCResponse {
        guard let params = request.params?.objectValue,
              let rawName = params["name"]?.stringValue else {
            return MCPJSONRPCResponse(
                id: request.id,
                error: MCPJSONRPCError(code: MCPJSONRPCError.invalidParams, message: "tools/call requires 'name'.")
            )
        }
        guard let toolName = MCPToolCatalog.ToolName(rawValue: rawName) else {
            return MCPJSONRPCResponse(
                id: request.id,
                error: MCPJSONRPCError(code: MCPJSONRPCError.invalidParams, message: "Unknown tool '\(rawName)'.")
            )
        }
        let arguments = params["arguments"]?.objectValue ?? [:]
        let startInstant = ContinuousClock.now

        guard configuration.allows(toolName.requiredTier) else {
            let error = MCPToolError.permissionDenied(tool: rawName, tier: toolName.requiredTier)
            recordInvocation(toolName: rawName, start: startInstant, result: errorResult(error))
            return wrapToolResult(request.id, errorResult(error))
        }

        do {
            let result = try await executeTool(toolName, arguments: arguments)
            recordInvocation(toolName: rawName, start: startInstant, result: result)
            return wrapToolResult(request.id, result)
        } catch let error as MCPToolError {
            let wrapped = errorResult(error)
            recordInvocation(toolName: rawName, start: startInstant, result: wrapped)
            return wrapToolResult(request.id, wrapped)
        } catch is CancellationError {
            let cancelled = MCPToolError(code: .unavailable, message: "Request was cancelled.")
            let wrapped = errorResult(cancelled)
            recordInvocation(toolName: rawName, start: startInstant, result: wrapped)
            return wrapToolResult(request.id, wrapped)
        } catch {
            let wrappedError = MCPToolError(
                code: .unavailable,
                message: error.localizedDescription,
                hint: "Check get_status(sections=['library', 'playback']) and retry."
            )
            let wrapped = errorResult(wrappedError)
            recordInvocation(toolName: rawName, start: startInstant, result: wrapped)
            return wrapToolResult(request.id, wrapped)
        }
    }

    private func executeTool(
        _ tool: MCPToolCatalog.ToolName,
        arguments: [String: MCPJSONValue]
    ) async throws -> MCPCallToolResult {
        switch tool {
        case .search:
            let request = try parseSearchRequest(arguments)
            let response = try await bridge.search(request)
            let structured = try MCPJSONValue.fromEncodable(response)
            var note = "Matched \(response.totalMatched) \(request.kind.rawValue)(s), returned \(response.returned)."
            if response.hasMore {
                note += " More results exist; narrow filters (genre/artist/format/source_id) or pass next_cursor."
            }
            var content: [MCPContentBlock] = [.text(formatCompactJSON(structured, prefix: note))]
            for item in response.items.prefix(5) {
                content.append(.resourceLink(uri: item.uri, name: item.title, description: item.subtitle))
            }
            return MCPCallToolResult(content: content, structuredContent: structured, isError: false)

        case .fetch:
            let request = try parseFetchRequest(arguments)
            let response = try await bridge.fetch(request)
            let structured = try MCPJSONValue.fromEncodable(response)
            return MCPCallToolResult(
                content: [
                    .text(formatCompactJSON(structured)),
                    .resourceLink(uri: response.uri, name: response.title, description: response.subtitle),
                ],
                structuredContent: structured,
                isError: false
            )

        case .status:
            let sections = try parseStatusSections(arguments)
            let response = try await bridge.status(sections: sections)
            let structured = try MCPJSONValue.fromEncodable(response)
            return MCPCallToolResult(
                content: [.text(formatCompactJSON(structured))],
                structuredContent: structured,
                isError: false
            )

        case .history:
            let request = try parseHistoryRequest(arguments)
            let response = try await bridge.history(request)
            let structured = try MCPJSONValue.fromEncodable(response)
            return MCPCallToolResult(
                content: [.text(formatCompactJSON(structured))],
                structuredContent: structured,
                isError: false
            )

        case .queue:
            let request = try parseQueueRequest(arguments)
            let response = try await bridge.modifyQueue(request)
            let structured = try MCPJSONValue.fromEncodable(response)
            return MCPCallToolResult(
                content: [.text(formatCompactJSON(structured, prefix: response.summary))],
                structuredContent: structured,
                isError: false
            )

        case .playback:
            let request = try parsePlaybackRequest(arguments)
            let response = try await bridge.controlPlayback(request)
            let structured = try MCPJSONValue.fromEncodable(response)
            return MCPCallToolResult(
                content: [.text(formatCompactJSON(structured))],
                structuredContent: structured,
                isError: false
            )

        case .playlist:
            let request = try parsePlaylistRequest(arguments)
            let response = try await bridge.editPlaylist(request)
            let structured = try MCPJSONValue.fromEncodable(response)
            return MCPCallToolResult(
                content: [.text(formatCompactJSON(structured))],
                structuredContent: structured,
                isError: false
            )

        case .favorite:
            let request = try parseFavoriteRequest(arguments)
            let response = try await bridge.setFavorite(request)
            let structured = try MCPJSONValue.fromEncodable(response)
            return MCPCallToolResult(
                content: [.text(formatCompactJSON(structured))],
                structuredContent: structured,
                isError: false
            )

        case .admin:
            let request = try parseAdminRequest(arguments)
            let response = try await bridge.performAdmin(request)
            let structured = try MCPJSONValue.fromEncodable(response)
            return MCPCallToolResult(
                content: [.text(formatCompactJSON(structured))],
                structuredContent: structured,
                isError: false
            )
        }
    }

    // MARK: - Resources & Prompts

    private func handleResourceRead(_ request: MCPJSONRPCRequest) async -> MCPJSONRPCResponse {
        guard let uri = request.params?["uri"]?.stringValue, !uri.isEmpty else {
            return MCPJSONRPCResponse(
                id: request.id,
                error: MCPJSONRPCError(code: MCPJSONRPCError.invalidParams, message: "resources/read requires 'uri'.")
            )
        }
        do {
            let payload: MCPJSONValue
            switch uri {
            case "primuse://playback/now-playing":
                let status = try await bridge.status(sections: [.playback])
                payload = try MCPJSONValue.fromEncodable(status.playback ?? MCPPlaybackStateSnapshot())
            case "primuse://playback/queue":
                let status = try await bridge.status(sections: [.queue])
                payload = try MCPJSONValue.fromEncodable(status.queue ?? MCPQueueSnapshot())
            case "primuse://library/overview":
                let status = try await bridge.status(sections: [.library])
                payload = try MCPJSONValue.fromEncodable(status.library ?? MCPLibraryOverview())
            case "primuse://sources":
                let status = try await bridge.status(sections: [.sources])
                payload = try MCPJSONValue.fromEncodable(status.sources ?? [])
            case "primuse://playlists":
                let list = try await bridge.search(MCPSearchRequest(kind: .playlist, limit: MCPBounds.maxPageLimit))
                payload = try MCPJSONValue.fromEncodable(list)
            case "primuse://listening/summary/recent":
                let history = try await bridge.history(MCPHistoryRequest(view: .summary, range: .week, space: .all, limit: 10))
                payload = try MCPJSONValue.fromEncodable(history)
            default:
                if let parsed = parseEntityURI(uri) {
                    let fetched = try await bridge.fetch(MCPFetchRequest(kind: parsed.kind, id: parsed.id, include: [.stats]))
                    payload = try MCPJSONValue.fromEncodable(fetched)
                } else {
                    return MCPJSONRPCResponse(
                        id: request.id,
                        error: MCPJSONRPCError(code: MCPJSONRPCError.invalidParams, message: "Unknown resource URI '\(uri)'.")
                    )
                }
            }
            let content = MCPResourceContent(uri: uri, text: formatCompactJSON(payload))
            let encoded = try MCPJSONValue.fromEncodable([content])
            return MCPJSONRPCResponse(id: request.id, result: ["contents": encoded])
        } catch let error as MCPToolError {
            return MCPJSONRPCResponse(
                id: request.id,
                error: MCPJSONRPCError(code: MCPJSONRPCError.internalError, message: error.message)
            )
        } catch {
            return MCPJSONRPCResponse(
                id: request.id,
                error: MCPJSONRPCError(code: MCPJSONRPCError.internalError, message: error.localizedDescription)
            )
        }
    }

    private func handlePromptGet(_ request: MCPJSONRPCRequest) -> MCPJSONRPCResponse {
        guard let name = request.params?["name"]?.stringValue else {
            return MCPJSONRPCResponse(
                id: request.id,
                error: MCPJSONRPCError(code: MCPJSONRPCError.invalidParams, message: "prompts/get requires 'name'.")
            )
        }
        var args: [String: String] = [:]
        if let rawArgs = request.params?["arguments"]?.objectValue {
            for (k, v) in rawArgs {
                if let str = v.stringValue { args[k] = str }
            }
        }
        do {
            let rendered = try MCPToolCatalog.renderPrompt(name: name, arguments: args)
            let messagesValue = try MCPJSONValue.fromEncodable(rendered.messages)
            return MCPJSONRPCResponse(
                id: request.id,
                result: [
                    "description": .string(rendered.description),
                    "messages": messagesValue,
                ]
            )
        } catch let error as MCPToolError {
            return MCPJSONRPCResponse(
                id: request.id,
                error: MCPJSONRPCError(code: MCPJSONRPCError.invalidParams, message: error.message)
            )
        } catch {
            return MCPJSONRPCResponse(
                id: request.id,
                error: MCPJSONRPCError(code: MCPJSONRPCError.internalError, message: error.localizedDescription)
            )
        }
    }

    // MARK: - Argument Parsers

    private func parseSearchRequest(_ args: [String: MCPJSONValue]) throws -> MCPSearchRequest {
        guard let rawKind = args["kind"]?.stringValue, let kind = MCPEntityKind(rawValue: rawKind) else {
            throw MCPToolError.invalidArgument(
                "Invalid or missing 'kind'.",
                hint: "Use one of: \(MCPEntityKind.allCases.map(\.rawValue).joined(separator: ", "))."
            )
        }
        let filters: MCPSearchFilters?
        if let rawFilters = args["filters"], !rawFilters.isNull {
            filters = try rawFilters.decode(MCPSearchFilters.self)
        } else {
            filters = nil
        }
        let sort: MCPSearchSort?
        if let rawSort = args["sort"]?.stringValue {
            guard let parsed = MCPSearchSort(rawValue: rawSort) else {
                throw MCPToolError.invalidArgument("Unsupported sort '\(rawSort)'.")
            }
            sort = parsed
        } else {
            sort = nil
        }
        let format: MCPResponseFormat
        if let rawFormat = args["response_format"]?.stringValue {
            guard let parsed = MCPResponseFormat(rawValue: rawFormat) else {
                throw MCPToolError.invalidArgument("Unsupported response_format '\(rawFormat)'. Use 'concise' or 'detailed'.")
            }
            format = parsed
        } else {
            format = .concise
        }
        let offset = try MCPCursorCodec.decode(args["cursor"]?.stringValue)
        let query = args["query"]?.stringValue
        let searchLyrics = args["search_lyrics"]?.boolValue ?? false
        if searchLyrics, (query?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
            throw MCPToolError.invalidArgument(
                "search_lyrics=true requires a non-empty 'query'.",
                hint: "Provide a lyric phrase in 'query', or omit search_lyrics to browse by filters."
            )
        }
        return MCPSearchRequest(
            kind: kind,
            query: query,
            searchLyrics: searchLyrics,
            filters: filters,
            sort: sort,
            responseFormat: format,
            limit: MCPBounds.clampedLimit(args["limit"]?.intValue),
            offset: offset
        )
    }

    private func parseFetchRequest(_ args: [String: MCPJSONValue]) throws -> MCPFetchRequest {
        guard let rawKind = args["kind"]?.stringValue, let kind = MCPEntityKind(rawValue: rawKind) else {
            throw MCPToolError.invalidArgument("Invalid or missing 'kind'.")
        }
        guard let id = args["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
            throw MCPToolError.invalidArgument("Missing 'id'. Pass a stable ID or 'current'.")
        }
        var includes = Set<MCPFetchInclude>()
        if let rawArray = args["include"]?.arrayValue {
            for entry in rawArray {
                guard let raw = entry.stringValue, let parsed = MCPFetchInclude(rawValue: raw) else {
                    throw MCPToolError.invalidArgument("Unsupported include value. Use: tracks, lyrics, stats, similar.")
                }
                includes.insert(parsed)
            }
        }
        let offset = try MCPCursorCodec.decode(args["cursor"]?.stringValue)
        return MCPFetchRequest(
            kind: kind,
            id: id,
            include: includes,
            limit: MCPBounds.clampedLimit(args["limit"]?.intValue),
            offset: offset
        )
    }

    private func parseStatusSections(_ args: [String: MCPJSONValue]) throws -> Set<MCPStatusSection> {
        guard let rawArray = args["sections"]?.arrayValue, !rawArray.isEmpty else {
            return [.playback]
        }
        var sections = Set<MCPStatusSection>()
        for entry in rawArray {
            guard let raw = entry.stringValue, let parsed = MCPStatusSection(rawValue: raw) else {
                throw MCPToolError.invalidArgument("Unsupported status section. Use: playback, queue, outputs, library, sources, settings.")
            }
            sections.insert(parsed)
        }
        return sections
    }

    private func parseHistoryRequest(_ args: [String: MCPJSONValue]) throws -> MCPHistoryRequest {
        guard let rawView = args["view"]?.stringValue, let view = MCPHistoryView(rawValue: rawView) else {
            throw MCPToolError.invalidArgument("Missing or invalid 'view'. Use: recent, summary, top_songs, top_artists, top_albums.")
        }
        let range = args["range"]?.stringValue.flatMap(MCPHistoryRange.init(rawValue:)) ?? .week
        let space = args["space"]?.stringValue.flatMap(MCPHistorySpace.init(rawValue:)) ?? .all
        return MCPHistoryRequest(
            view: view,
            range: range,
            space: space,
            limit: MCPBounds.clampedLimit(args["limit"]?.intValue)
        )
    }

    private func parseQueueRequest(_ args: [String: MCPJSONValue]) throws -> MCPQueueRequest {
        guard let rawAction = args["action"]?.stringValue, let action = MCPQueueAction(rawValue: rawAction) else {
            throw MCPToolError.invalidArgument("Missing or invalid 'action'. Use: play_now, play_next, append, remove, clear_upcoming.")
        }
        let targetType: MCPQueueTargetType?
        if let rawTarget = args["target_type"]?.stringValue {
            guard let parsed = MCPQueueTargetType(rawValue: rawTarget) else {
                throw MCPToolError.invalidArgument("Unsupported target_type '\(rawTarget)'.")
            }
            targetType = parsed
        } else {
            targetType = nil
        }
        let ids = args["ids"]?.arrayValue?.compactMap(\.stringValue) ?? []
        if action != .clearUpcoming, targetType == nil {
            throw MCPToolError.invalidArgument("Action '\(action.rawValue)' requires 'target_type'.")
        }
        return MCPQueueRequest(
            action: action,
            targetType: targetType,
            ids: ids,
            shuffled: args["shuffled"]?.boolValue,
            startIndex: args["start_index"]?.intValue,
            outputUDN: args["output_udn"]?.stringValue
        )
    }

    private func parsePlaybackRequest(_ args: [String: MCPJSONValue]) throws -> MCPPlaybackRequest {
        let action: MCPPlaybackAction?
        if let rawAction = args["action"]?.stringValue {
            guard let parsed = MCPPlaybackAction(rawValue: rawAction) else {
                throw MCPToolError.invalidArgument("Unsupported playback action '\(rawAction)'.")
            }
            action = parsed
        } else {
            action = nil
        }
        if let repeatMode = args["repeat_mode"]?.stringValue, !["off", "all", "one"].contains(repeatMode) {
            throw MCPToolError.invalidArgument("Invalid repeat_mode '\(repeatMode)'. Use: off, all, one.")
        }
        let volume = args["volume_percent"]?.intValue
        if let volume, !(0...100).contains(volume) {
            throw MCPToolError.invalidArgument("volume_percent must be between 0 and 100.")
        }
        return MCPPlaybackRequest(
            action: action,
            seekSeconds: args["seek_seconds"]?.doubleValue,
            seekDeltaSeconds: args["seek_delta_seconds"]?.doubleValue,
            shuffle: args["shuffle"]?.boolValue,
            repeatMode: args["repeat_mode"]?.stringValue,
            speed: args["speed"]?.doubleValue,
            volumePercent: volume,
            sleepTimerMinutes: args["sleep_timer_minutes"]?.intValue,
            outputUDN: args["output_udn"]?.stringValue
        )
    }

    private func parsePlaylistRequest(_ args: [String: MCPJSONValue]) throws -> MCPPlaylistEditRequest {
        guard let rawAction = args["action"]?.stringValue, let action = MCPPlaylistAction(rawValue: rawAction) else {
            throw MCPToolError.invalidArgument("Missing or invalid playlist 'action'.")
        }
        let playlistID = args["playlist_id"]?.stringValue
        if action != .create, (playlistID?.isEmpty ?? true) {
            throw MCPToolError.invalidArgument("Action '\(action.rawValue)' requires 'playlist_id'.")
        }
        let name = args["name"]?.stringValue
        if action == .create, (name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
            throw MCPToolError.invalidArgument("Creating a playlist requires a non-empty 'name'.")
        }
        let songIDs = args["song_ids"]?.arrayValue?.compactMap(\.stringValue) ?? []
        return MCPPlaylistEditRequest(
            action: action,
            playlistID: playlistID,
            name: name,
            description: args["description"]?.stringValue,
            songIDs: songIDs
        )
    }

    private func parseFavoriteRequest(_ args: [String: MCPJSONValue]) throws -> MCPFavoriteRequest {
        guard let rawType = args["target_type"]?.stringValue, let targetType = MCPFavoriteTargetType(rawValue: rawType) else {
            throw MCPToolError.invalidArgument("Missing or invalid 'target_type'. Use: song, album, artist.")
        }
        guard let id = args["id"]?.stringValue, !id.isEmpty else {
            throw MCPToolError.invalidArgument("Missing 'id'. Pass a stable ID or 'current'.")
        }
        guard let liked = args["liked"]?.boolValue else {
            throw MCPToolError.invalidArgument("Missing boolean 'liked'.")
        }
        return MCPFavoriteRequest(targetType: targetType, id: id, liked: liked)
    }

    private func parseAdminRequest(_ args: [String: MCPJSONValue]) throws -> MCPAdminRequest {
        guard let rawAction = args["action"]?.stringValue, let action = MCPAdminAction(rawValue: rawAction) else {
            throw MCPToolError.invalidArgument("Missing or invalid 'action'. Use: set_setting, trigger_scan.")
        }
        return MCPAdminRequest(
            action: action,
            settingID: args["setting_id"]?.stringValue,
            boolValue: args["bool_value"]?.boolValue,
            sourceID: args["source_id"]?.stringValue
        )
    }

    // MARK: - Helpers

    private func parseEntityURI(_ uri: String) -> (kind: MCPEntityKind, id: String)? {
        guard uri.hasPrefix("primuse://") else { return nil }
        let remainder = String(uri.dropFirst("primuse://".count))
        let parts = remainder.split(separator: "/", maxSplits: 1)
        guard parts.count == 2,
              let kind = MCPEntityKind(rawValue: String(parts[0])),
              !parts[1].isEmpty else { return nil }
        return (kind, String(parts[1]))
    }

    private func createSession(now: Date, protocolVersion: String) -> String {
        pruneExpiredSessions(now: now)
        if sessions.count >= Self.maxSessions,
           let oldest = sessions.min(by: { $0.value.lastSeen < $1.value.lastSeen })?.key {
            sessions.removeValue(forKey: oldest)
        }
        let id = UUID().uuidString.lowercased()
        sessions[id] = SessionState(lastSeen: now, protocolVersion: protocolVersion)
        onActivity?(nil, sessions.count)
        return id
    }

    private func pruneExpiredSessions(now: Date) {
        let cutoff = now.timeIntervalSinceReferenceDate - Self.sessionTTL
        let before = sessions.count
        sessions = sessions.filter { $0.value.lastSeen.timeIntervalSinceReferenceDate >= cutoff }
        if sessions.count != before {
            onActivity?(nil, sessions.count)
        }
    }

    private func recordInvocation(toolName: String, start: ContinuousClock.Instant, result: MCPCallToolResult) {
        let elapsed = start.duration(to: .now)
        let ms = max(0, Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000))
        let errorCode = result.isError ? result.structuredContent?["error_code"]?.stringValue : nil
        let firstLine = result.content.first?.text?.split(separator: "\n", maxSplits: 1).first.map(String.init)
        let summary = firstLine.map { MCPBounds.truncateText($0, maxCharacters: 120).text }
        let record = MCPInvocationRecord(
            toolName: toolName,
            durationMilliseconds: ms,
            succeeded: !result.isError,
            errorCode: errorCode,
            summary: summary
        )
        invocations.insert(record, at: 0)
        if invocations.count > Self.maxInvocations {
            invocations.removeSubrange(Self.maxInvocations..<invocations.count)
        }
        onActivity?(record, sessions.count)
    }

    private func wrapToolResult(_ id: MCPJSONRPCID?, _ result: MCPCallToolResult) -> MCPJSONRPCResponse {
        let value = (try? MCPJSONValue.fromEncodable(result)) ?? [:]
        return MCPJSONRPCResponse(id: id, result: value)
    }

    private func errorResult(_ error: MCPToolError) -> MCPCallToolResult {
        var payload: [String: MCPJSONValue] = [
            "error_code": .string(error.code.rawValue),
            "message": .string(error.message),
        ]
        var text = "[\(error.code.rawValue)] \(error.message)"
        if let hint = error.hint, !hint.isEmpty {
            payload["hint"] = .string(hint)
            text += " Next step: \(hint)"
        }
        return MCPCallToolResult(
            content: [.text(text)],
            structuredContent: .object(payload),
            isError: true
        )
    }

    private func formatCompactJSON(_ value: MCPJSONValue, prefix: String? = nil) -> String {
        let json: String
        if let data = try? JSONEncoder.mcpEncoder.encode(value),
           let text = String(data: data, encoding: .utf8) {
            json = text
        } else {
            json = "{}"
        }
        if let prefix, !prefix.isEmpty {
            return "\(prefix)\n\(json)"
        }
        return json
    }

    private func encodeJSON<T: Encodable>(_ value: T) -> Data {
        (try? JSONEncoder.mcpEncoder.encode(value)) ?? Data("{}".utf8)
    }
}
