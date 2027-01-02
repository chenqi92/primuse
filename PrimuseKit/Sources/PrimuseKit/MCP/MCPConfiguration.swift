#if os(macOS)
import Foundation
import Security

/// Permissions controlling which MCP tools and data are exposed.
///
/// Every case except `read` is independent and off until the user turns it on: none of them
/// implies another. `history`, `lyrics` and `folders` widen what the read tools may return;
/// `playback`, `curate` and `admin` unlock tools that change something.
public enum MCPPermissionTier: String, Codable, CaseIterable, Hashable, Sendable {
    case read
    /// Listening history, play counts, last-played dates, resume positions, and anything derived from them.
    case history
    /// Lyric text, and searching inside lyrics.
    case lyrics
    /// Folder names and file paths, browsing by folder, and matching a search against a path.
    case folders
    case playback
    case curate
    case admin

    public var isDefaultAllowed: Bool { self == .read }
}

/// The sensitive data one request may draw on, fixed when the request is accepted.
///
/// It travels with the request so the bridge never has to ask which permissions are on. The
/// default grants nothing: a request built without it is treated as having no sensitive access.
public struct MCPAccessScope: Codable, Equatable, Hashable, Sendable {
    public var history: Bool
    public var lyrics: Bool
    public var folders: Bool

    public static let none = MCPAccessScope()
    public static let all = MCPAccessScope(history: true, lyrics: true, folders: true)

    public init(history: Bool = false, lyrics: Bool = false, folders: Bool = false) {
        self.history = history
        self.lyrics = lyrics
        self.folders = folders
    }

    public init(allowedTiers: Set<MCPPermissionTier>) {
        self.init(
            history: allowedTiers.contains(.history),
            lyrics: allowedTiers.contains(.lyrics),
            folders: allowedTiers.contains(.folders)
        )
    }

    public var tiers: Set<MCPPermissionTier> {
        var granted = Set<MCPPermissionTier>()
        if history { granted.insert(.history) }
        if lyrics { granted.insert(.lyrics) }
        if folders { granted.insert(.folders) }
        return granted
    }

    /// Throws when `required` needs a sensitive permission this request was not given.
    public func authorize(_ required: Set<MCPPermissionTier>, subject: String) throws {
        let granted = tiers
        for tier in [MCPPermissionTier.history, .lyrics, .folders]
        where required.contains(tier) && !granted.contains(tier) {
            throw MCPToolError.permissionDenied(subject: subject, tier: tier)
        }
    }
}

/// Configuration for the local Streamable HTTP MCP server.
public struct MCPServerConfiguration: Codable, Equatable, Sendable {
    public static let defaultPort: UInt16 = 18460
    public static let minConfigurablePort: UInt16 = 1024
    public static let maxConfigurablePort: UInt16 = 65535
    public static let defaultEndpointPath = "/mcp"

    public var isEnabled: Bool
    public var port: UInt16
    public var allowedTiers: Set<MCPPermissionTier>
    public var authToken: String
    public var serverName: String
    public var serverVersion: String

    public init(
        isEnabled: Bool = false,
        port: UInt16 = defaultPort,
        allowedTiers: Set<MCPPermissionTier> = [.read],
        authToken: String = MCPServerConfiguration.generateToken(),
        serverName: String = "primuse",
        serverVersion: String = "1.0.0"
    ) {
        self.isEnabled = isEnabled
        self.port = port
        self.allowedTiers = allowedTiers.union([.read])
        self.authToken = authToken
        self.serverName = serverName
        self.serverVersion = serverVersion
    }

    public func allows(_ tier: MCPPermissionTier) -> Bool {
        tier == .read || allowedTiers.contains(tier)
    }

    public var accessScope: MCPAccessScope { MCPAccessScope(allowedTiers: allowedTiers) }

    /// Whether replacing this configuration with `next` takes something away from connected clients.
    public func isNarrowed(by next: MCPServerConfiguration) -> Bool {
        (isEnabled && !next.isEnabled)
            || authToken != next.authToken
            || !allowedTiers.isSubset(of: next.allowedTiers)
    }

    public static func sanitizedPort(_ raw: Int) -> UInt16 {
        let clamped = min(max(raw, Int(minConfigurablePort)), Int(maxConfigurablePort))
        return UInt16(clamped)
    }

    public static func generateToken(byteCount: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: max(16, byteCount))
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status == errSecSuccess {
            return Data(bytes).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        return UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    public func endpointURL(actualPort: UInt16? = nil) -> String {
        let resolvedPort = actualPort ?? port
        return "http://127.0.0.1:\(resolvedPort)\(Self.defaultEndpointPath)"
    }

    /// Standard Streamable HTTP MCP client JSON snippet for copy-paste setup.
    public func clientConfigJSON(actualPort: UInt16? = nil) -> String {
        let url = endpointURL(actualPort: actualPort)
        let payload: MCPJSONValue = [
            "mcpServers": [
                "primuse": [
                    "url": .string(url),
                    "headers": [
                        "Authorization": .string("Bearer \(authToken)"),
                    ],
                ],
            ],
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(payload),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    /// Prompt in the terminal so the copied command and shell history contain no credential.
    public func curlTestCommand(actualPort: UInt16? = nil) -> String {
        let url = endpointURL(actualPort: actualPort)
        return """
        (printf 'Primuse MCP token: ' >&2 && IFS= read -rs token && printf '\\n' >&2 && \\
          printf 'Authorization: Bearer %s\\n' "$token" | \\
          curl -q -sS --noproxy '*' -X POST '\(url)' -H @- \\
            -H 'Content-Type: application/json' \\
            -H 'Accept: application/json, text/event-stream' \\
            -H 'MCP-Protocol-Version: \(MCPProtocolVersion.latest)' \\
            -d '{"jsonrpc":"2.0","id":1,"method":"ping"}')
        """
    }
}

/// Machine-readable domain error codes paired with self-healing guidance for agents.
public enum MCPToolErrorCode: String, Codable, Hashable, Sendable {
    case libraryNotReady = "LIBRARY_NOT_READY"
    case libraryEmpty = "LIBRARY_EMPTY"
    case notFound = "NOT_FOUND"
    case invalidArgument = "INVALID_ARGUMENT"
    case permissionDenied = "PERMISSION_DENIED"
    case readOnlyMirrorPlaylist = "READ_ONLY_MIRROR_PLAYLIST"
    case serverWriteBlocked = "SERVER_WRITE_BLOCKED"
    case contentNotShared = "CONTENT_NOT_SHARED"
    case passthroughUnsupported = "PASSTHROUGH_UNSUPPORTED"
    case outputUnavailable = "OUTPUT_UNAVAILABLE"
    case sourceUnavailable = "SOURCE_UNAVAILABLE"
    case unavailable = "UNAVAILABLE"
}

public struct MCPToolError: Error, Equatable, Sendable {
    public let code: MCPToolErrorCode
    public let message: String
    public let hint: String?

    public init(code: MCPToolErrorCode, message: String, hint: String? = nil) {
        self.code = code
        self.message = message
        self.hint = hint
    }

    public static func libraryNotReady() -> MCPToolError {
        MCPToolError(
            code: .libraryNotReady,
            message: "Library catalog is still initializing.",
            hint: "Do not assume the library is empty. Check get_status(sections=['library']) and retry once ready."
        )
    }

    public static func permissionDenied(tool: String, tier: MCPPermissionTier) -> MCPToolError {
        permissionDenied(subject: "Tool '\(tool)'", tier: tier)
    }

    public static func permissionDenied(subject: String, tier: MCPPermissionTier) -> MCPToolError {
        MCPToolError(
            code: .permissionDenied,
            message: "\(subject) requires the '\(tier.rawValue)' permission, which is currently turned off.",
            hint: "Ask the user to enable the '\(tier.rawValue)' permission in Primuse Settings > MCP."
        )
    }

    /// The user turned something off while the request was running, so its result is withheld.
    public static func permissionsChanged(mayHaveApplied: Bool) -> MCPToolError {
        MCPToolError(
            code: .permissionDenied,
            message: mayHaveApplied
                ? "Permissions changed while this request was running. The change may already have been applied, but its result is withheld."
                : "Permissions changed while this request was running, so its result is withheld.",
            hint: "List the available tools again before retrying."
        )
    }

    public static func serverDisabled() -> MCPToolError {
        MCPToolError(
            code: .unavailable,
            message: "The Primuse MCP server is turned off.",
            hint: "Ask the user to turn it on in Primuse Settings > MCP."
        )
    }

    /// An edit that Primuse would pass on to a connected server or write next to files on one.
    public static func serverWriteBlocked(_ message: String) -> MCPToolError {
        MCPToolError(
            code: .serverWriteBlocked,
            message: message,
            hint: "MCP only changes data kept in Primuse. Ask the user to make this change in the app."
        )
    }

    /// Something is loaded in the player that Primuse does not share with MCP clients.
    public static func contentNotShared(_ message: String) -> MCPToolError {
        MCPToolError(
            code: .contentNotShared,
            message: message,
            hint: "Pausing and stopping still work. Start something else with manage_queue(action='play_now'), or ask the user to continue in the app."
        )
    }

    public static func invalidArgument(_ message: String, hint: String? = nil) -> MCPToolError {
        MCPToolError(code: .invalidArgument, message: message, hint: hint)
    }

    public static func notFound(_ message: String, hint: String? = nil) -> MCPToolError {
        MCPToolError(code: .notFound, message: message, hint: hint)
    }

    public static func readOnlyMirrorPlaylist(_ playlistID: String) -> MCPToolError {
        MCPToolError(
            code: .readOnlyMirrorPlaylist,
            message: "Playlist '\(playlistID)' is a server-mirrored playlist and cannot be edited directly.",
            hint: "Create a local playlist copy with edit_playlist(action='create', ...) instead."
        )
    }
}

/// Shared bounds enforced at the protocol layer so large libraries and external tags never blow up context windows.
public enum MCPBounds {
    public static let defaultPageLimit = 20
    public static let maxPageLimit = 100
    public static let maxQueueWindow = 100
    public static let maxMutationBatchSize = 500
    public static let maxLyricsCharacters = 12_000
    public static let maxDescriptionCharacters = 2_000

    public static func clampedLimit(_ requested: Int?, default defaultLimit: Int = defaultPageLimit) -> Int {
        min(max(requested ?? defaultLimit, 1), maxPageLimit)
    }

    public static func truncateText(_ text: String, maxCharacters: Int) -> (text: String, truncated: Bool) {
        guard text.count > maxCharacters else { return (text, false) }
        let prefix = String(text.prefix(maxCharacters))
        return (prefix, true)
    }
}

/// Opaque cursor codec for offset-based pagination (`next_cursor`).
public enum MCPCursorCodec {
    private struct Payload: Codable {
        let o: Int
    }

    public static func encode(offset: Int) -> String {
        guard let data = try? JSONEncoder().encode(Payload(o: max(0, offset))) else { return "" }
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decode(_ cursor: String?) throws -> Int {
        guard let cursor, !cursor.isEmpty else { return 0 }
        var base64 = cursor
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: base64),
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.o >= 0, payload.o <= Int(Int32.max) else {
            throw MCPToolError.invalidArgument(
                "Invalid pagination cursor.",
                hint: "Omit cursor to start from the first page or reuse the exact next_cursor from the previous response."
            )
        }
        return payload.o
    }
}
#endif
