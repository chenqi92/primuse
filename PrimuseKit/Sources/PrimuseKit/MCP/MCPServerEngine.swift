#if os(macOS)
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
    /// Goes up whenever an update takes a permission away, turns the server off or replaces the token.
    private var revocationCount = 0
    // A revoke followed by a re-grant must still invalidate the original request.
    private var lastRevoked: [MCPPermissionTier: Int] = [:]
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
        if self.configuration.isNarrowed(by: configuration) {
            revocationCount += 1
            let invalidateAll = !configuration.isEnabled || self.configuration.authToken != configuration.authToken
            for tier in MCPPermissionTier.allCases where invalidateAll || !configuration.allows(tier) {
                lastRevoked[tier] = revocationCount
            }
            clearAllSessions()
        }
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
            let revocationsAtStart = revocationCount
            var responses: [MCPJSONRPCResponse] = []
            var createdSessionID: String?
            var negotiatedVersion: String?
            for req in batch {
                guard !Task.isCancelled, revocationCount == revocationsAtStart else { break }
                let outcome = await dispatchRequest(req, now: now)
                if let newSession = outcome.createdSessionID { createdSessionID = newSession }
                if let version = outcome.negotiatedVersion { negotiatedVersion = version }
                if let response = outcome.response { responses.append(response) }
            }
            // An early answer may hold data the user stopped sharing while a later request ran.
            if revocationCount != revocationsAtStart {
                responses = responses.map { response in
                    MCPJSONRPCResponse(id: response.id, error: Self.rpcError(.permissionsChanged(mayHaveApplied: true)))
                }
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
                    "Primuse local music library and player MCP server. Start with search to find stable IDs, fetch for \(configuration.allows(.lyrics) ? "details/lyrics" : "details"), and get_status for current playback. Apple Music content and hidden playlists are never shared."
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
            let encoded = (try? MCPJSONValue.fromEncodable(MCPToolCatalog.resources(allowedTiers: configuration.allowedTiers))) ?? .array([])
            return DispatchOutcome(
                response: request.isNotification ? nil : MCPJSONRPCResponse(id: request.id, result: ["resources": encoded]),
                createdSessionID: nil,
                negotiatedVersion: nil
            )

        case "resources/templates/list":
            let encoded = (try? MCPJSONValue.fromEncodable(MCPToolCatalog.resourceTemplates(allowedTiers: configuration.allowedTiers))) ?? .array([])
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
            let encoded = (try? MCPJSONValue.fromEncodable(MCPToolCatalog.prompts(allowedTiers: configuration.allowedTiers))) ?? .array([])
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
                message: "Primuse could not process this request.",
                hint: "Check get_status(sections=['library', 'playback']) and retry."
            )
            let wrapped = errorResult(wrappedError)
            recordInvocation(toolName: rawName, start: startInstant, result: wrapped)
            return wrapToolResult(request.id, wrapped)
        }
    }

    /// What a request was allowed when it was accepted.
    private struct Grant {
        let tiers: Set<MCPPermissionTier>
        let generation: Int
    }

    private func authorize(_ tiers: Set<MCPPermissionTier>, subject: String) throws {
        guard configuration.isEnabled else { throw MCPToolError.serverDisabled() }
        for tier in MCPPermissionTier.allCases where tiers.contains(tier) && !configuration.allows(tier) {
            throw MCPToolError.permissionDenied(subject: subject, tier: tier)
        }
    }

    private func stillHolds(_ grant: Grant) -> Bool {
        configuration.isEnabled
            && grant.tiers.allSatisfy { tier in
                configuration.allows(tier) && lastRevoked[tier, default: 0] <= grant.generation
            }
    }

    /// Runs one bridge call under the permissions it needs, and withholds the answer when the user
    /// took any of them away while it was running. The actor is free to take a new configuration
    /// during the call, so checking only beforehand would let a revoked client keep its last answer.
    ///
    /// - Parameter drawsOn: Every sensitive permission the call may use, needed or not. A search
    ///   matches file paths when folders are allowed, so its answer depends on that permission even
    ///   though the request never asked for it.
    private func guarded<Response: Sendable>(
        _ tiers: Set<MCPPermissionTier>,
        subject: String,
        drawsOn: MCPAccessScope = .none,
        mutates: Bool = false,
        _ call: () async throws -> Response
    ) async throws -> Response {
        try Task.checkCancellation()
        try authorize(tiers, subject: subject)
        let grant = Grant(tiers: tiers.union(drawsOn.tiers), generation: revocationCount)
        let outcome: Result<Response, any Error>
        do {
            outcome = .success(try await call())
        } catch {
            outcome = .failure(error)
        }
        guard stillHolds(grant) else {
            throw MCPToolError.permissionsChanged(mayHaveApplied: mutates)
        }
        return try outcome.get()
    }

    private func executeTool(
        _ tool: MCPToolCatalog.ToolName,
        arguments: [String: MCPJSONValue]
    ) async throws -> MCPCallToolResult {
        let subject = "Tool '\(tool.rawValue)'"
        let access = configuration.accessScope
        let tier = tool.requiredTier
        // Before parsing, so a client without the permission learns nothing from argument errors.
        try authorize([tier], subject: subject)
        switch tool {
        case .search:
            let request = try MCPArgumentParser.searchRequest(arguments, access: access)
            let response = try await guarded([tier], subject: subject, drawsOn: access) {
                try await bridge.search(request)
            }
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
            let request = try MCPArgumentParser.fetchRequest(arguments, access: access)
            let response = try await guarded([tier], subject: subject, drawsOn: access) {
                try await bridge.fetch(request)
            }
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
            let sections = try MCPArgumentParser.statusSections(arguments)
            let response = try await guarded([tier], subject: subject) {
                try await bridge.status(sections: sections)
            }
            let structured = try MCPJSONValue.fromEncodable(response)
            return MCPCallToolResult(
                content: [.text(formatCompactJSON(structured))],
                structuredContent: structured,
                isError: false
            )

        case .history:
            let request = try MCPArgumentParser.historyRequest(arguments)
            let response = try await guarded([tier], subject: subject) {
                try await bridge.history(request)
            }
            let structured = try MCPJSONValue.fromEncodable(response)
            return MCPCallToolResult(
                content: [.text(formatCompactJSON(structured))],
                structuredContent: structured,
                isError: false
            )

        case .queue:
            let request = try MCPArgumentParser.queueRequest(arguments, access: access)
            let response = try await guarded([tier], subject: subject, drawsOn: access, mutates: true) {
                try await bridge.modifyQueue(request)
            }
            let structured = try MCPJSONValue.fromEncodable(response)
            return MCPCallToolResult(
                content: [.text(formatCompactJSON(structured, prefix: response.summary))],
                structuredContent: structured,
                isError: false
            )

        case .playback:
            let request = try MCPArgumentParser.playbackRequest(arguments)
            let response = try await guarded([tier], subject: subject, mutates: true) {
                try await bridge.controlPlayback(request)
            }
            let structured = try MCPJSONValue.fromEncodable(response)
            return MCPCallToolResult(
                content: [.text(formatCompactJSON(structured))],
                structuredContent: structured,
                isError: false
            )

        case .playlist:
            let request = try MCPArgumentParser.playlistRequest(arguments)
            let response = try await guarded([tier], subject: subject, mutates: true) {
                try await bridge.editPlaylist(request)
            }
            let structured = try MCPJSONValue.fromEncodable(response)
            return MCPCallToolResult(
                content: [.text(formatCompactJSON(structured))],
                structuredContent: structured,
                isError: false
            )

        case .favorite:
            let request = try MCPArgumentParser.favoriteRequest(arguments)
            let response = try await guarded([tier], subject: subject, mutates: true) {
                try await bridge.setFavorite(request)
            }
            let structured = try MCPJSONValue.fromEncodable(response)
            return MCPCallToolResult(
                content: [.text(formatCompactJSON(structured))],
                structuredContent: structured,
                isError: false
            )

        case .admin:
            let request = try MCPArgumentParser.adminRequest(arguments)
            let response = try await guarded([tier], subject: subject, mutates: true) {
                try await bridge.performAdmin(request)
            }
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
            guard let payload = try await readResource(uri) else {
                return MCPJSONRPCResponse(
                    id: request.id,
                    error: MCPJSONRPCError(code: MCPJSONRPCError.invalidParams, message: "Unknown resource URI '\(uri)'.")
                )
            }
            let content = MCPResourceContent(uri: uri, text: formatCompactJSON(payload))
            let encoded = try MCPJSONValue.fromEncodable([content])
            return MCPJSONRPCResponse(id: request.id, result: ["contents": encoded])
        } catch let error as MCPToolError {
            return MCPJSONRPCResponse(id: request.id, error: Self.rpcError(error))
        } catch {
            return MCPJSONRPCResponse(
                id: request.id,
                error: MCPJSONRPCError(code: MCPJSONRPCError.internalError, message: "Primuse could not process this request.")
            )
        }
    }

    /// Reads a fixed resource or one entity, or nil for a URI that is neither. The same permission
    /// checks as the tools apply: a resource is another way to ask for the same data.
    private func readResource(_ uri: String) async throws -> MCPJSONValue? {
        let subject = "Resource '\(uri)'"
        let access = configuration.accessScope

        func status(_ section: MCPStatusSection) async throws -> MCPStatusResponse {
            try await guarded([.read], subject: subject) { try await bridge.status(sections: [section]) }
        }

        switch uri {
        case "primuse://playback/now-playing":
            return try MCPJSONValue.fromEncodable(try await status(.playback).playback ?? MCPPlaybackStateSnapshot())
        case "primuse://playback/queue":
            return try MCPJSONValue.fromEncodable(try await status(.queue).queue ?? MCPQueueSnapshot())
        case "primuse://library/overview":
            return try MCPJSONValue.fromEncodable(try await status(.library).library ?? MCPLibraryOverview())
        case "primuse://sources":
            return try MCPJSONValue.fromEncodable(try await status(.sources).sources ?? [])
        case "primuse://playlists":
            let request = MCPSearchRequest(kind: .playlist, limit: MCPBounds.maxPageLimit, access: access)
            return try MCPJSONValue.fromEncodable(try await guarded([.read], subject: subject, drawsOn: access) {
                try await bridge.search(request)
            })
        case MCPToolCatalog.listeningSummaryURI:
            let tiers = MCPToolCatalog.requiredTiers(forResource: uri)
            return try MCPJSONValue.fromEncodable(try await guarded(tiers, subject: subject) {
                try await bridge.history(MCPHistoryRequest(view: .summary, range: .week, space: .all, limit: 10))
            })
        default:
            guard let entity = parseEntityURI(uri) else { return nil }
            let request = MCPFetchRequest(
                kind: entity.kind,
                id: entity.id,
                include: access.history ? [.stats] : [],
                access: access
            )
            try authorize([.read], subject: subject)
            try request.authorizeOptions()
            return try MCPJSONValue.fromEncodable(try await guarded([.read], subject: subject, drawsOn: access) {
                try await bridge.fetch(request)
            })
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
            let rendered = try MCPToolCatalog.renderPrompt(
                name: name,
                arguments: args,
                allowedTiers: configuration.allowedTiers
            )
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
                error: Self.rpcError(error, code: MCPJSONRPCError.invalidParams)
            )
        } catch {
            return MCPJSONRPCResponse(
                id: request.id,
                error: MCPJSONRPCError(code: MCPJSONRPCError.internalError, message: "Primuse could not process this request.")
            )
        }
    }

    // MARK: - Helpers

    private static func rpcError(
        _ error: MCPToolError,
        code: Int = MCPJSONRPCError.internalError
    ) -> MCPJSONRPCError {
        MCPJSONRPCError(
            code: code,
            message: error.message,
            data: ["error_code": .string(error.code.rawValue)]
        )
    }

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
        let record = MCPInvocationRecord(
            toolName: toolName,
            durationMilliseconds: ms,
            succeeded: !result.isError,
            errorCode: errorCode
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
#endif
