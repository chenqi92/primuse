import PrimuseKit

extension MediaServerSource.Kind {
    init?(sourceType: MusicSourceType) {
        switch sourceType {
        case .jellyfin:
            self = .jellyfin
        case .emby:
            self = .emby
        case .plex:
            self = .plex
        default:
            return nil
        }
    }
}
