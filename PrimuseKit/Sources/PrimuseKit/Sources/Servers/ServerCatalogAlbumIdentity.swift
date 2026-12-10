import Foundation

/// Synthetic `Album.id` encoding and track-to-album ID extraction for remote
/// server albums (OpenSubsonic / Navidrome, Emby, Jellyfin, Plex) opened from
/// Now Playing or server search when the full album is not stored locally.
public enum ServerCatalogAlbumIdentity {
    public static let prefix = "server-catalog-album:"

    private static let allowedTokenCharacters: CharacterSet = {
        var set = CharacterSet.urlPathAllowed
        set.remove(charactersIn: ":/?#[]@!$&'()*+,;=%")
        return set
    }()

    public static func albumID(sourceID: String, serverAlbumID: String) -> String {
        let encodedSource = sourceID.addingPercentEncoding(withAllowedCharacters: allowedTokenCharacters) ?? sourceID
        let encodedAlbum = serverAlbumID.addingPercentEncoding(withAllowedCharacters: allowedTokenCharacters) ?? serverAlbumID
        return "\(prefix)\(encodedSource):\(encodedAlbum)"
    }

    public static func isServerCatalogAlbum(_ albumID: String) -> Bool {
        parse(albumID) != nil
    }

    public static func parse(_ albumID: String) -> (sourceID: String, serverAlbumID: String)? {
        guard albumID.hasPrefix(prefix) else { return nil }
        let remainder = albumID.dropFirst(prefix.count)
        guard let separator = remainder.firstIndex(of: ":") else { return nil }
        let rawSource = String(remainder[..<separator])
        let rawAlbum = String(remainder[remainder.index(after: separator)...])
        guard let sourceID = rawSource.removingPercentEncoding,
              let serverAlbumID = rawAlbum.removingPercentEncoding,
              !sourceID.isEmpty,
              !serverAlbumID.isEmpty else {
            return nil
        }
        return (sourceID, serverAlbumID)
    }

    public static func supportsRemoteAlbumCompletion(_ type: MusicSourceType) -> Bool {
        switch type {
        case .subsonic, .navidrome, .airsonic, .gonic, .zspace,
             .emby, .jellyfin, .plex:
            return true
        default:
            return false
        }
    }

    public static func serverAlbumID(for song: Song) -> String? {
        if let explicit = song.serverCatalogAlbum?.id.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return explicit
        }
        guard let raw = song.albumID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              !isServerCatalogAlbum(raw),
              !raw.hasPrefix("apple-music-catalog-album:") else {
            return nil
        }
        return raw
    }
}
