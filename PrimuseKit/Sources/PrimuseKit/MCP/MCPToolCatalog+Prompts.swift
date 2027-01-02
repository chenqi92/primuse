#if os(macOS)
import Foundation

// MARK: - Prompts

extension MCPToolCatalog {
    private static let retrospectivePrompt = "listening_retrospective"

    /// Permissions a prompt cannot work without. The others adapt their text to what is allowed.
    public static func requiredTiers(forPrompt name: String) -> Set<MCPPermissionTier> {
        name == retrospectivePrompt ? [.history] : []
    }

    /// Every prompt, whatever the permissions. Clients get `prompts(allowedTiers:)`.
    public static var prompts: [MCPPromptDefinition] {
        prompts(allowedTiers: Set(MCPPermissionTier.allCases))
    }

    public static func prompts(allowedTiers: Set<MCPPermissionTier>) -> [MCPPromptDefinition] {
        let access = MCPAccessScope(allowedTiers: allowedTiers)
        return [
            MCPPromptDefinition(
                name: "curate_mood_playlist",
                title: "Curate Mood Playlist",
                description: "Build a cohesive playlist from the user's own Primuse library for a requested mood or scenario, proposing candidates before creating the playlist.",
                arguments: [
                    MCPPromptArgument(name: "mood", description: "Target mood, activity, or theme (e.g. 'late-night acoustic focus').", required: true),
                    MCPPromptArgument(name: "track_count", description: "Approximate number of songs to select (default 20).", required: false),
                ]
            ),
            MCPPromptDefinition(
                name: "audiophile_audit",
                title: "Audiophile Library Audit",
                description: access.history
                    ? "Inspect the library read-only to highlight Hi-Res highlights, lossy albums, and unplayed tracks."
                    : "Inspect the library read-only to highlight Hi-Res highlights and lossy albums.",
                arguments: [
                    MCPPromptArgument(name: "genre", description: "Optional genre to focus the audit on.", required: false),
                ]
            ),
            MCPPromptDefinition(
                name: "nightly_listening_brief",
                title: "Now Playing Liner Notes",
                description: access.lyrics
                    ? "Explain the background, recording context, and lyrical themes of the currently playing song or album."
                    : "Explain the background and recording context of the currently playing song or album.",
                arguments: []
            ),
            MCPPromptDefinition(
                name: retrospectivePrompt,
                title: "Listening Retrospective",
                description: "Summarize recent listening patterns and suggest neglected albums from the library that match the user's taste.",
                arguments: [
                    MCPPromptArgument(name: "range", description: "Time window: today, week, month, or year (default 'month').", required: false),
                ]
            ),
        ].filter { requiredTiers(forPrompt: $0.name).isSubset(of: allowedTiers) }
    }

    /// Renders a prompt that only asks for what `allowedTiers` can answer.
    public static func renderPrompt(
        name: String,
        arguments: [String: String],
        allowedTiers: Set<MCPPermissionTier> = Set(MCPPermissionTier.allCases)
    ) throws -> (description: String, messages: [MCPPromptMessage]) {
        let access = MCPAccessScope(allowedTiers: allowedTiers)
        try access.authorize(requiredTiers(forPrompt: name), subject: "Prompt '\(name)'")
        switch name {
        case "curate_mood_playlist":
            let mood = arguments["mood"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let mood, !mood.isEmpty else {
                throw MCPToolError.invalidArgument("Missing required prompt argument 'mood'.")
            }
            let count = arguments["track_count"] ?? "20"
            return (
                "Curate a mood playlist from the Primuse library",
                [MCPPromptMessage(text: """
                    Curate a \(count)-track playlist from my Primuse library matching the mood/scenario: "\(mood)".
                    1. \(moodSearchStep(access))
                    2. Present the proposed track order with brief reasons first.
                    3. \(moodSaveStep(allowedTiers))
                    """)]
            )
        case "audiophile_audit":
            let genreClause = arguments["genre"].flatMap { $0.isEmpty ? nil : " focusing on genre '\($0)'" } ?? ""
            let filters = access.history ? "format/sample-rate/unplayed filters" : "format/sample-rate filters"
            let findings = access.history
                ? "Hi-Res coverage, lossy tracks worth upgrading, and unplayed albums"
                : "Hi-Res coverage and lossy tracks worth upgrading"
            return (
                "Read-only audiophile library audit",
                [MCPPromptMessage(text: """
                    Run a read-only audit of my Primuse library\(genreClause).
                    Use get_status(sections=['library', 'sources']) and search(kind='song', ...) with \(filters) to summarize \(findings). Do not make any mutations.
                    """)]
            )
        case "nightly_listening_brief":
            var includes: [String] = []
            if access.lyrics { includes.append("'lyrics'") }
            if access.history { includes.append("'stats'") }
            includes.append("'similar'")
            let topics = access.lyrics
                ? "the track, album, artist context, audio format, and lyrical themes"
                : "the track, album, artist context, and audio format"
            return (
                "Background brief for the currently playing track",
                [MCPPromptMessage(text: """
                    Inspect what is currently playing in Primuse using get_status(sections=['playback']) and fetch(kind='song', id='current', include=[\(includes.joined(separator: ", "))]).
                    Give concise liner notes covering \(topics).
                    """)]
            )
        case retrospectivePrompt:
            let range = arguments["range"] ?? "month"
            return (
                "Listening retrospective",
                [MCPPromptMessage(text: """
                    Review my Primuse listening habits for range='\(range)' using get_history (summary, top_artists, top_albums, top_songs).
                    Summarize notable shifts and recommend 3-5 unplayed or neglected albums from my own library via search.
                    """)]
            )
        default:
            throw MCPToolError.notFound("Unknown prompt '\(name)'.")
        }
    }

    private static func moodSearchStep(_ access: MCPAccessScope) -> String {
        let lyrics = access.lyrics ? " and optional search_lyrics=true" : ""
        guard access.history else {
            return "Call search(kind='song', ...) with targeted filters\(lyrics) to gather candidates."
        }
        return "Call get_history(view='top_artists', range='month') and search(kind='song', ...) with targeted filters\(lyrics) to gather candidates (including unplayed gems)."
    }

    private static func moodSaveStep(_ allowedTiers: Set<MCPPermissionTier>) -> String {
        allowedTiers.contains(.curate)
            ? "Only call edit_playlist(action='create', ...) after I confirm, or if I already asked you to save it immediately."
            : "Do not try to save it; I will add the songs myself."
    }
}
#endif
