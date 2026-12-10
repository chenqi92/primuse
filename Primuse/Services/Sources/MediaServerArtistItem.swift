import Foundation
import PrimuseKit

/// Jellyfin serializes AlbumArtists as NameGuidPair objects, not strings.
/// Decoding it as `[String]` caused the entire paged Items response to fail as
/// soon as a track contained normal album-artist metadata.
struct MediaServerArtistItem: Decodable {
    let name: String
    let id: String?

    enum CodingKeys: String, CodingKey {
        case name = "Name"
        case id = "Id"
    }

    init(from decoder: Decoder) throws {
        if let value = try? decoder.singleValueContainer().decode(String.self) {
            name = value
            id = nil
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = (try? container.decodeIfPresent(String.self, forKey: .name)) ?? ""
        id = MediaServerFlexibleJSON.stringID(container, forKey: .id)
    }

    var recordingCredit: TrackArtistCredit? {
        TrackArtistCredit(sourceArtistID: id, name: MediaMetadataTextRepair.repaired(name))
    }

    static func names(_ linked: [Self]?, taggedNames: [String] = []) -> [String] {
        let linkedNames = linked?.compactMap { MediaMetadataTextRepair.repaired($0.name) } ?? []
        let individualTags = linkedNames.isEmpty || taggedNames.count > 1 ? taggedNames : []
        var names: [String] = []
        for name in linkedNames + individualTags.compactMap(MediaMetadataTextRepair.repaired) {
            if !names.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { names.append(name) }
        }
        return names
    }
}
