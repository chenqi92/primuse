#if os(macOS)
import Foundation

/// Canonical registry of Primuse's MCP tools. Resources and prompts are in
/// `MCPToolCatalog+Resources.swift` and `MCPToolCatalog+Prompts.swift`.
///
/// Everything here is built for a set of permissions: an option the user has not allowed is left
/// out of the schema and the description, so a client is never told about data it cannot have.
/// Hiding an option is not what enforces it; `MCPServerEngine` checks every call.
///
/// Uses token-efficient standard MCP JSON Schema (only genuinely required fields in `required`,
/// single concrete JSON types, `additionalProperties: false`, full 4-way MCP tool annotations,
/// and `outputSchema` definitions that strictly match encoded `structuredContent` payloads).
public enum MCPToolCatalog {
    public enum ToolName: String, CaseIterable, Hashable, Sendable {
        case search = "search"
        case fetch = "fetch"
        case status = "get_status"
        case history = "get_history"
        case queue = "manage_queue"
        case playback = "control_playback"
        case playlist = "edit_playlist"
        case favorite = "set_favorite"
        case admin = "manage_app"

        public var requiredTier: MCPPermissionTier {
            switch self {
            case .search, .fetch, .status:
                return .read
            case .history:
                return .history
            case .queue, .playback:
                return .playback
            case .playlist, .favorite:
                return .curate
            case .admin:
                return .admin
            }
        }

        /// Whether a call can change anything in Primuse.
        public var mutates: Bool {
            switch self {
            case .search, .fetch, .status, .history: return false
            case .queue, .playback, .playlist, .favorite, .admin: return true
            }
        }
    }

    public static func tools(allowedTiers: Set<MCPPermissionTier>) -> [MCPToolDefinition] {
        ToolName.allCases.compactMap { name in
            guard name.requiredTier == .read || allowedTiers.contains(name.requiredTier) else { return nil }
            return definition(for: name, access: MCPAccessScope(allowedTiers: allowedTiers))
        }
    }

    /// The definition of one tool. `access` defaults to everything, which is the full schema.
    public static func definition(for name: ToolName, access: MCPAccessScope = .all) -> MCPToolDefinition {
        switch name {
        case .search: return searchTool(access)
        case .fetch: return fetchTool(access)
        case .status: return statusTool
        case .history: return historyTool
        case .queue: return queueTool(access)
        case .playback: return playbackTool
        case .playlist: return playlistTool
        case .favorite: return favoriteTool
        case .admin: return adminTool
        }
    }

    // MARK: - Schema Builders

    private static func objectSchema(
        properties: [String: MCPJSONValue],
        required: [String],
        description: String? = nil
    ) -> MCPJSONValue {
        var dict: [String: MCPJSONValue] = [
            "type": "object",
            "properties": .object(properties),
            "required": .array(required.map { .string($0) }),
            "additionalProperties": false,
        ]
        if let description { dict["description"] = .string(description) }
        return .object(dict)
    }

    private static func field(
        type: String,
        description: String,
        enumValues: [String]? = nil,
        items: MCPJSONValue? = nil
    ) -> MCPJSONValue {
        var dict: [String: MCPJSONValue] = [
            "type": .string(type),
            "description": .string(description),
        ]
        if let enumValues { dict["enum"] = .array(enumValues.map { .string($0) }) }
        if let items { dict["items"] = items }
        return .object(dict)
    }

    private static let itemOutputSchema: MCPJSONValue = objectSchema(
        properties: [
            "id": ["type": "string"],
            "uri": ["type": "string"],
            "kind": ["type": "string"],
            "title": ["type": "string"],
            "subtitle": ["type": "string"],
            "duration_seconds": ["type": "number"],
            "audio_badge": ["type": "string"],
            "extra": ["type": "object"],
        ],
        required: ["id", "uri", "kind", "title"]
    )

    // MARK: - Tool Definitions

    private static func entityKinds(_ access: MCPAccessScope) -> [String] {
        MCPEntityKind.allCases.filter { $0 != .folder || access.folders }.map(\.rawValue)
    }

    private static func searchFilters(_ access: MCPAccessScope) -> MCPJSONValue {
        var properties: [String: MCPJSONValue] = [
            "source_id": field(type: "string", description: "Restrict to one source ID from get_status(sections=['sources'])."),
            "genre": field(type: "string", description: "Genre filter (case-insensitive substring or exact genre)."),
            "artist": field(type: "string", description: "Artist name filter."),
            "format": field(type: "string", description: "Audio format such as FLAC, ALAC, DSD, WAV, MP3, AAC, OPUS."),
            "min_sample_rate_hz": field(type: "integer", description: "Minimum sample rate in Hz, e.g. 88200 for Hi-Res."),
            "downloaded_only": field(type: "boolean", description: "Only locally available or cached audio."),
            "liked_only": field(type: "boolean", description: "Only favorited items."),
        ]
        if access.history {
            properties["unplayed_only"] = field(type: "boolean", description: "Only songs with zero recorded plays.")
        }
        if access.folders {
            properties["parent_path"] = field(type: "string", description: "Directory path when browsing kind='folder'.")
        }
        return objectSchema(
            properties: properties,
            required: [],
            description: "Optional structured filters; include only active filter keys."
        )
    }

    private static func searchDescription(_ access: MCPAccessScope) -> String {
        var covered = ["songs", "albums", "artists", "playlists"]
        if access.lyrics { covered.append("full-text/pinyin lyrics") }
        covered += ["audiobooks", "podcasts", "radio stations"]
        if access.folders { covered.append("folders") }
        let details = access.lyrics ? "full tracklists or lyrics" : "full tracklists"
        return "Search and filter the aggregated Primuse library (\(covered.joined(separator: ", "))). "
            + "Returns compact summaries with stable IDs and facet counts. Apple Music content and hidden playlists are never included. "
            + "Use fetch for \(details) of a specific item, and get_status for current playback."
    }

    private static func searchTool(_ access: MCPAccessScope) -> MCPToolDefinition {
        var properties: [String: MCPJSONValue] = [
            "kind": field(type: "string", description: "Entity type to search.", enumValues: entityKinds(access)),
            "query": field(
                type: "string",
                description: "Optional free-text search term. Omit when browsing purely by filters."
            ),
            "filters": searchFilters(access),
            "sort": field(
                type: "string",
                description: "Result sort order. Default 'relevance' with query, 'title' otherwise.",
                enumValues: ["relevance", "title", "date_added_desc", "year_desc", "duration_desc"]
            ),
            "response_format": field(
                type: "string",
                description: "Default 'concise' (~40 tokens/item). Pass 'detailed' only when full audio specs or source metadata are needed for every row.",
                enumValues: ["concise", "detailed"]
            ),
            "limit": field(
                type: "integer",
                description: "Page size (default 20, hard max 100)."
            ),
            "cursor": field(
                type: "string",
                description: "Opaque pagination cursor from next_cursor. Prefer tightening filters over paging many times."
            ),
        ]
        if access.lyrics {
            properties["search_lyrics"] = field(
                type: "boolean",
                description: "When kind='song', also search full-text and pinyin lyrics index. Default false."
            )
        }
        return MCPToolDefinition(
            name: ToolName.search.rawValue,
            title: "Search Primuse Library",
            description: searchDescription(access),
            inputSchema: objectSchema(properties: properties, required: ["kind"]),
            outputSchema: objectSchema(
                properties: [
                    "total_matched": ["type": "integer"],
                    "returned": ["type": "integer"],
                    "has_more": ["type": "boolean"],
                    "next_cursor": ["type": "string"],
                    "facet_summary": ["type": "object"],
                    "items": ["type": "array", "items": itemOutputSchema],
                ],
                required: ["total_matched", "returned", "has_more", "items"]
            ),
            annotations: MCPToolAnnotations(
                title: "Search Primuse Library",
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        )
    }

    private static func fetchIncludes(_ access: MCPAccessScope) -> [MCPFetchInclude] {
        MCPFetchInclude.allCases.filter { include in
            switch include {
            case .lyrics: return access.lyrics
            case .stats: return access.history
            case .tracks, .similar: return true
            }
        }
    }

    private static func fetchTool(_ access: MCPAccessScope) -> MCPToolDefinition {
        let includes = fetchIncludes(access).map(\.rawValue)
        var details = ["detailed metadata", "tracklists"]
        if access.lyrics { details.append("lyrics") }
        if access.history { details.append("playback stats") }
        details.append("similar items")
        var outputs: [String: MCPJSONValue] = [
            "id": ["type": "string"],
            "uri": ["type": "string"],
            "kind": ["type": "string"],
            "title": ["type": "string"],
            "subtitle": ["type": "string"],
            "metadata": ["type": "object"],
            "tracks": ["type": "array", "items": itemOutputSchema],
            "tracks_total": ["type": "integer"],
            "tracks_next_cursor": ["type": "string"],
            "similar": ["type": "array", "items": itemOutputSchema],
        ]
        if access.lyrics {
            outputs["lyrics"] = ["type": "string"]
            outputs["lyrics_truncated"] = ["type": "boolean"]
        }
        return MCPToolDefinition(
            name: ToolName.fetch.rawValue,
            title: "Fetch Primuse Item Details",
            description: "Fetch \(details.joined(separator: ", ")) for a single entity by ID. Pass id='current' with kind='song' to inspect the currently playing item.",
            inputSchema: objectSchema(
                properties: [
                    "kind": field(type: "string", description: "Entity kind to inspect.", enumValues: entityKinds(access)),
                    "id": field(
                        type: "string",
                        description: "Stable ID from search/get_status, or 'current' for the active track."
                    ),
                    "include": field(
                        type: "array",
                        description: "Optional extra sections to expand on demand: \(includes.joined(separator: ", ")).",
                        items: .object(["type": "string", "enum": .array(includes.map { .string($0) })])
                    ),
                    "limit": field(
                        type: "integer",
                        description: "Max nested tracks/similar items to return (default 20, max 100)."
                    ),
                    "cursor": field(
                        type: "string",
                        description: "Opaque pagination cursor for nested track lists."
                    ),
                ],
                required: ["kind", "id"]
            ),
            outputSchema: objectSchema(properties: outputs, required: ["id", "uri", "kind", "title", "metadata"]),
            annotations: MCPToolAnnotations(
                title: "Fetch Primuse Item Details",
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        )
    }

    private static let statusTool = MCPToolDefinition(
        name: ToolName.status.rawValue,
        title: "Get Primuse Status",
        description: "Read current playback state, bounded upcoming queue window, discovered DLNA output renderers, library readiness/counts, configured music sources (credentials redacted), or readable app settings in one call.",
        inputSchema: objectSchema(
            properties: [
                "sections": field(
                    type: "array",
                    description: "Sections to include: playback, queue, outputs, library, sources, settings. Defaults to ['playback'].",
                    items: .object(["type": "string", "enum": ["playback", "queue", "outputs", "library", "sources", "settings"]])
                ),
            ],
            required: []
        ),
        outputSchema: objectSchema(
            properties: [
                "playback": ["type": "object"],
                "queue": ["type": "object"],
                "outputs": ["type": "array", "items": ["type": "object"]],
                "library": ["type": "object"],
                "sources": ["type": "array", "items": ["type": "object"]],
                "settings": ["type": "array", "items": ["type": "object"]],
            ],
            required: []
        ),
        annotations: MCPToolAnnotations(
            title: "Get Primuse Status",
            readOnlyHint: true,
            destructiveHint: false,
            idempotentHint: true,
            openWorldHint: false
        )
    )

    private static let historyTool = MCPToolDefinition(
        name: ToolName.history.rawValue,
        title: "Get Listening History and Rankings",
        description: "Inspect recent listening logs, listening time summaries, and top songs, artists, or albums over a chosen time range and content space.",
        inputSchema: objectSchema(
            properties: [
                "view": field(
                    type: "string",
                    description: "Report shape to return.",
                    enumValues: ["recent", "summary", "top_songs", "top_artists", "top_albums"]
                ),
                "range": field(
                    type: "string",
                    description: "Time window (default 'week').",
                    enumValues: ["today", "week", "month", "year", "all"]
                ),
                "space": field(
                    type: "string",
                    description: "Content space filter (default 'all').",
                    enumValues: ["all", "music", "spoken_word", "podcast"]
                ),
                "limit": field(
                    type: "integer",
                    description: "Max ranked or recent items (default 20, max 100)."
                ),
            ],
            required: ["view"]
        ),
        outputSchema: objectSchema(
            properties: [
                "view": ["type": "string"],
                "range": ["type": "string"],
                "total_play_count": ["type": "integer"],
                "total_listening_seconds": ["type": "number"],
                "items": ["type": "array", "items": ["type": "object"]],
            ],
            required: ["view", "range", "total_play_count", "total_listening_seconds", "items"]
        ),
        annotations: MCPToolAnnotations(
            title: "Get Listening History and Rankings",
            readOnlyHint: true,
            destructiveHint: false,
            idempotentHint: true,
            openWorldHint: false
        )
    )

    private static func queueTool(_ access: MCPAccessScope) -> MCPToolDefinition {
        let targets = MCPQueueTargetType.allCases.filter { $0 != .songRadio || access.history }
        return MCPToolDefinition(
            name: ToolName.queue.rawValue,
            title: "Play Media or Modify Queue",
            description: "Start playback of specific songs, albums, artists, playlists, audiobooks, podcasts, radio stations, genres, or shuffled library, or modify the upcoming queue (play_next, append, remove, clear_upcoming). Never deletes media files. Use control_playback for transport controls like pause, seek, volume, or shuffle.",
            inputSchema: objectSchema(
                properties: [
                    "action": field(
                        type: "string",
                        description: "Queue mutation to perform.",
                        enumValues: ["play_now", "play_next", "append", "remove", "clear_upcoming"]
                    ),
                    "target_type": field(
                        type: "string",
                        description: "Media target type for play_now/play_next/append/remove. Omit for clear_upcoming.",
                        enumValues: targets.map(\.rawValue)
                    ),
                    "ids": field(
                        type: "array",
                        description: "Stable IDs (or genre/artist name for genre/artist targets) obtained from search.",
                        items: .object(["type": "string"])
                    ),
                    "shuffled": field(
                        type: "boolean",
                        description: "Whether to shuffle when starting play_now."
                    ),
                    "start_index": field(
                        type: "integer",
                        description: "Optional 0-based start track index inside the target queue."
                    ),
                    "output_udn": field(
                        type: "string",
                        description: "Optional DLNA renderer UDN from get_status(sections=['outputs']), or 'local' for this device."
                    ),
                ],
                required: ["action"]
            ),
            outputSchema: objectSchema(
                properties: [
                    "action": ["type": "string"],
                    "affected_count": ["type": "integer"],
                    "summary": ["type": "string"],
                    "playback": ["type": "object"],
                    "warnings": ["type": "array", "items": ["type": "string"]],
                ],
                required: ["action", "affected_count", "summary", "playback", "warnings"]
            ),
            annotations: MCPToolAnnotations(
                title: "Play Media or Modify Queue",
                readOnlyHint: false,
                // play_now replaces the queue; remove and clear_upcoming drop entries.
                destructiveHint: true,
                idempotentHint: false,
                // Plays network radio, podcasts and server streams, and can send audio to a DLNA device.
                openWorldHint: true
            )
        )
    }

    private static let playbackTool = MCPToolDefinition(
        name: ToolName.playback.rawValue,
        title: "Control Playback State",
        description: "Control transport and player knobs in one atomic call: play/pause/stop/next/previous/skip, seek, shuffle, repeat, speed, volume, sleep timer, and DLNA output target. Restores the retained playback session automatically on cold start. To choose what media to play or edit the queue, use manage_queue.",
        inputSchema: objectSchema(
            properties: [
                "action": field(
                    type: "string",
                    description: "Optional transport command. Omit when only adjusting knobs such as volume or shuffle.",
                    enumValues: ["play", "pause", "stop", "next", "previous", "skip_forward", "skip_backward"]
                ),
                "seek_seconds": field(
                    type: "number",
                    description: "Seek to absolute position in seconds."
                ),
                "seek_delta_seconds": field(
                    type: "number",
                    description: "Relative seek offset in seconds (negative = rewind). Ignored when seek_seconds is set."
                ),
                "shuffle": field(
                    type: "boolean",
                    description: "Target shuffle mode."
                ),
                "repeat_mode": field(
                    type: "string",
                    description: "Target repeat mode.",
                    enumValues: ["off", "all", "one"]
                ),
                "speed": field(
                    type: "number",
                    description: "Target playback rate (e.g. 1.0, 1.25). Ignored with a warning in Direct Passthrough mode."
                ),
                "volume_percent": field(
                    type: "integer",
                    description: "0-100 app or renderer volume. Ignored with a warning in Direct Passthrough mode."
                ),
                "sleep_timer_minutes": field(
                    type: "integer",
                    description: "Minutes until playback stops; pass 0 to cancel sleep timer."
                ),
                "output_udn": field(
                    type: "string",
                    description: "DLNA renderer UDN from get_status(sections=['outputs']), or 'local' to switch back to this device."
                ),
            ],
            required: []
        ),
        outputSchema: objectSchema(
            properties: [
                "playback": ["type": "object"],
                "warnings": ["type": "array", "items": ["type": "string"]],
            ],
            required: ["playback", "warnings"]
        ),
        annotations: MCPToolAnnotations(
            title: "Control Playback State",
            readOnlyHint: false,
            // Transport and volume changes lose nothing the user made.
            destructiveHint: false,
            idempotentHint: false,
            // Can start a network stream or send audio to a DLNA device.
            openWorldHint: true
        )
    )

    private static let playlistTool = MCPToolDefinition(
        name: ToolName.playlist.rawValue,
        title: "Create or Edit User Playlist",
        description: "Create a local playlist or edit an editable user playlist (append, remove, reorder, pin, unpin, update_meta). Server-mirrored playlists, playlists linked to a server, and built-in lists such as Liked Songs are read-only and rejected cleanly. Nothing is ever written to a server. Never deletes audio files or entire playlists; removed items are returned in removed_song_ids for recovery.",
        inputSchema: objectSchema(
            properties: [
                "action": field(
                    type: "string",
                    description: "Playlist mutation to apply.",
                    enumValues: ["create", "append", "remove", "reorder", "pin", "unpin", "update_meta"]
                ),
                "playlist_id": field(
                    type: "string",
                    description: "Existing playlist ID. Required for every action except 'create'."
                ),
                "name": field(
                    type: "string",
                    description: "Playlist title for 'create' or 'update_meta'."
                ),
                "description": field(
                    type: "string",
                    description: "Optional playlist description for 'create' or 'update_meta'."
                ),
                "song_ids": field(
                    type: "array",
                    description: "Ordered song IDs from search (max 500 per call).",
                    items: .object(["type": "string"])
                ),
            ],
            required: ["action"]
        ),
        outputSchema: objectSchema(
            properties: [
                "playlist_id": ["type": "string"],
                "name": ["type": "string"],
                "song_count": ["type": "integer"],
                "applied_count": ["type": "integer"],
                "skipped_count": ["type": "integer"],
                "invalid_ids": ["type": "array", "items": ["type": "string"]],
                "removed_song_ids": ["type": "array", "items": ["type": "string"]],
            ],
            required: ["playlist_id", "name", "song_count", "applied_count", "skipped_count", "invalid_ids", "removed_song_ids"]
        ),
        annotations: MCPToolAnnotations(
            title: "Create or Edit User Playlist",
            readOnlyHint: false,
            // Removes songs, and overwrites order, name and description.
            destructiveHint: true,
            idempotentHint: false,
            openWorldHint: false
        )
    )

    private static let favoriteTool = MCPToolDefinition(
        name: ToolName.favorite.rawValue,
        title: "Set Favorite State",
        description: "Idempotently set the liked/favorite state of a song, album, or artist. Pass target_type='song' and id='current' to like or unlike the currently playing track. Rejected when Primuse would pass the favorite on to a connected server.",
        inputSchema: objectSchema(
            properties: [
                "target_type": field(
                    type: "string",
                    description: "Entity kind to favorite.",
                    enumValues: ["song", "album", "artist"]
                ),
                "id": field(
                    type: "string",
                    description: "Song ID (or 'current'), album ID, or artist ID or exact name."
                ),
                "liked": field(
                    type: "boolean",
                    description: "Target favorite state (true = liked, false = unliked)."
                ),
            ],
            required: ["target_type", "id", "liked"]
        ),
        outputSchema: objectSchema(
            properties: [
                "target_type": ["type": "string"],
                "id": ["type": "string"],
                "title": ["type": "string"],
                "liked": ["type": "boolean"],
            ],
            required: ["target_type", "id", "title", "liked"]
        ),
        annotations: MCPToolAnnotations(
            title: "Set Favorite State",
            readOnlyHint: false,
            // liked=false removes a favorite the user made.
            destructiveHint: true,
            idempotentHint: true,
            openWorldHint: false
        )
    )

    private static let adminTool = MCPToolDefinition(
        name: ToolName.admin.rawValue,
        title: "Manage Primuse Settings or Scan",
        description: "Change a whitelisted boolean playback/lyrics/interface setting or trigger an incremental scan for a single enabled music source.",
        inputSchema: objectSchema(
            properties: [
                "action": field(
                    type: "string",
                    description: "Administrative action to run.",
                    enumValues: ["set_setting", "trigger_scan"]
                ),
                "setting_id": field(
                    type: "string",
                    description: "Writable setting ID for set_setting.",
                    enumValues: MCPAdminRequest.writableSettingIDs.sorted()
                ),
                "bool_value": field(
                    type: "boolean",
                    description: "Target boolean value when action='set_setting'."
                ),
                "source_id": field(
                    type: "string",
                    description: "Source ID from get_status(sections=['sources']) when action='trigger_scan'."
                ),
            ],
            required: ["action"]
        ),
        outputSchema: objectSchema(
            properties: [
                "action": ["type": "string"],
                "applied": ["type": "boolean"],
                "detail": ["type": "string"],
            ],
            required: ["action", "applied", "detail"]
        ),
        annotations: MCPToolAnnotations(
            title: "Manage Primuse Settings or Scan",
            readOnlyHint: false,
            // Overwrites the user's setting.
            destructiveHint: true,
            idempotentHint: true,
            openWorldHint: true
        )
    )
}
#endif
