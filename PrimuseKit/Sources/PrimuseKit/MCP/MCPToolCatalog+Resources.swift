#if os(macOS)
import Foundation

// MARK: - Resources

extension MCPToolCatalog {
    public static let listeningSummaryURI = "primuse://listening/summary/recent"

    /// The sensitive permissions reading a fixed resource needs.
    public static func requiredTiers(forResource uri: String) -> Set<MCPPermissionTier> {
        uri == listeningSummaryURI ? [.history] : []
    }

    /// Every fixed resource, whatever the permissions. Clients get `resources(allowedTiers:)`.
    public static let resources: [MCPResourceDefinition] = [
        MCPResourceDefinition(
            uri: "primuse://playback/now-playing",
            name: "now_playing",
            title: "Now Playing",
            description: "Current playback state, active track/episode/station, progress, modes, and output device."
        ),
        MCPResourceDefinition(
            uri: "primuse://playback/queue",
            name: "playback_queue",
            title: "Playback Queue",
            description: "Bounded snapshot of the current and upcoming playback queue."
        ),
        MCPResourceDefinition(
            uri: "primuse://library/overview",
            name: "library_overview",
            title: "Library Overview",
            description: "Catalog readiness and counts across music, spoken word, podcasts, albums, artists, playlists, and radio."
        ),
        MCPResourceDefinition(
            uri: "primuse://sources",
            name: "music_sources",
            title: "Music Sources",
            description: "Configured local, NAS, cloud, and media server sources with credentials redacted."
        ),
        MCPResourceDefinition(
            uri: "primuse://playlists",
            name: "playlists",
            title: "Playlists",
            description: "Summary list of local, smart, and mirrored playlists."
        ),
        MCPResourceDefinition(
            uri: listeningSummaryURI,
            name: "recent_listening_summary",
            title: "Recent Listening Summary",
            description: "Recent week listening totals and top tracks."
        ),
    ]

    public static func resources(allowedTiers: Set<MCPPermissionTier>) -> [MCPResourceDefinition] {
        resources.filter { requiredTiers(forResource: $0.uri).isSubset(of: allowedTiers) }
    }

    /// Every template, whatever the permissions. Clients get `resourceTemplates(allowedTiers:)`.
    public static var resourceTemplates: [MCPResourceTemplate] {
        resourceTemplates(allowedTiers: Set(MCPPermissionTier.allCases))
    }

    public static func resourceTemplates(allowedTiers: Set<MCPPermissionTier>) -> [MCPResourceTemplate] {
        let access = MCPAccessScope(allowedTiers: allowedTiers)
        var templates = [
            MCPResourceTemplate(
                uriTemplate: "primuse://song/{id}",
                name: "song_detail",
                title: "Song Detail",
                description: access.history
                    ? "Read metadata and playback statistics for a song ID or 'current'."
                    : "Read metadata for a song ID or 'current'."
            ),
            MCPResourceTemplate(
                uriTemplate: "primuse://album/{id}",
                name: "album_detail",
                title: "Album Detail",
                description: "Read metadata for an album by stable album ID."
            ),
            MCPResourceTemplate(
                uriTemplate: "primuse://artist/{id}",
                name: "artist_detail",
                title: "Artist Detail",
                description: "Read metadata and counts for an artist by stable artist ID."
            ),
            MCPResourceTemplate(
                uriTemplate: "primuse://playlist/{id}",
                name: "playlist_detail",
                title: "Playlist Detail",
                description: "Read metadata for a local, smart, or server-mirrored playlist."
            ),
            MCPResourceTemplate(
                uriTemplate: "primuse://book/{id}",
                name: "book_detail",
                title: "Audiobook Detail",
                description: "Read metadata for a spoken-word audiobook."
            ),
            MCPResourceTemplate(
                uriTemplate: "primuse://podcast/{id}",
                name: "podcast_detail",
                title: "Podcast Detail",
                description: "Read metadata for a podcast show or episode."
            ),
            MCPResourceTemplate(
                uriTemplate: "primuse://radio/{id}",
                name: "radio_detail",
                title: "Radio Station Detail",
                description: "Read metadata for a configured radio station."
            ),
        ]
        if access.folders {
            templates.append(MCPResourceTemplate(
                uriTemplate: "primuse://folder/{id}",
                name: "folder_detail",
                title: "Folder Detail",
                description: "Read tracks in a source folder using '<source_id>::<path>'."
            ))
        }
        return templates
    }
}
#endif
