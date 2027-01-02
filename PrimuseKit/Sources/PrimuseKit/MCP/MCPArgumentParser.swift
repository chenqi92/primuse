#if os(macOS)
import Foundation

/// Turns the JSON arguments of a tool call into typed bridge requests.
///
/// `access` is what the user allows at that moment. A search or fetch that asks for something
/// outside it is refused here, before the bridge is involved.
enum MCPArgumentParser {
    static func searchRequest(_ args: [String: MCPJSONValue], access: MCPAccessScope) throws -> MCPSearchRequest {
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
        let request = MCPSearchRequest(
            kind: kind,
            query: query,
            searchLyrics: searchLyrics,
            filters: filters,
            sort: sort,
            responseFormat: format,
            limit: MCPBounds.clampedLimit(args["limit"]?.intValue),
            offset: offset,
            access: access
        )
        try request.authorizeOptions()
        if searchLyrics, (query?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
            throw MCPToolError.invalidArgument(
                "search_lyrics=true requires a non-empty 'query'.",
                hint: "Provide a lyric phrase in 'query', or omit search_lyrics to browse by filters."
            )
        }
        return request
    }

    static func fetchRequest(_ args: [String: MCPJSONValue], access: MCPAccessScope) throws -> MCPFetchRequest {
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
        let request = MCPFetchRequest(
            kind: kind,
            id: id,
            include: includes,
            limit: MCPBounds.clampedLimit(args["limit"]?.intValue),
            offset: offset,
            access: access
        )
        try request.authorizeOptions()
        return request
    }

    static func statusSections(_ args: [String: MCPJSONValue]) throws -> Set<MCPStatusSection> {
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

    static func historyRequest(_ args: [String: MCPJSONValue]) throws -> MCPHistoryRequest {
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

    static func queueRequest(_ args: [String: MCPJSONValue], access: MCPAccessScope) throws -> MCPQueueRequest {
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
        if targetType == .songRadio {
            try access.authorize([.history], subject: "Song radio based on recent plays")
        }
        guard ids.count <= MCPBounds.maxMutationBatchSize else {
            throw MCPToolError.invalidArgument("Too many queue items. Send up to \(MCPBounds.maxMutationBatchSize) at once.")
        }
        return MCPQueueRequest(
            action: action,
            targetType: targetType,
            ids: ids,
            shuffled: args["shuffled"]?.boolValue,
            startIndex: args["start_index"]?.intValue,
            outputUDN: args["output_udn"]?.stringValue,
            access: access
        )
    }

    static func playbackRequest(_ args: [String: MCPJSONValue]) throws -> MCPPlaybackRequest {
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

    static func playlistRequest(_ args: [String: MCPJSONValue]) throws -> MCPPlaylistEditRequest {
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

    static func favoriteRequest(_ args: [String: MCPJSONValue]) throws -> MCPFavoriteRequest {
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

    static func adminRequest(_ args: [String: MCPJSONValue]) throws -> MCPAdminRequest {
        guard let rawAction = args["action"]?.stringValue, let action = MCPAdminAction(rawValue: rawAction) else {
            throw MCPToolError.invalidArgument("Missing or invalid 'action'. Use: set_setting, trigger_scan.")
        }
        if action == .setSetting {
            guard let id = args["setting_id"]?.stringValue, MCPAdminRequest.writableSettingIDs.contains(id),
                  args["bool_value"]?.boolValue != nil else {
                throw MCPToolError.invalidArgument("Choose a writable setting from the tool schema and supply a boolean.")
            }
        }
        return MCPAdminRequest(
            action: action,
            settingID: args["setting_id"]?.stringValue,
            boolValue: args["bool_value"]?.boolValue,
            sourceID: args["source_id"]?.stringValue
        )
    }
}
#endif
