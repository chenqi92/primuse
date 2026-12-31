import Foundation

/// Only contributor entries may be skipped. A malformed credit must never drop a song from a catalog scan.
public struct OpenSubsonicSongCredits: Decodable, Sendable {
    public let composer: String?
    public let lyricist: String?

    private enum CodingKeys: String, CodingKey { case displayComposer, contributors }

    private struct Contributor: Decodable, Sendable {
        struct Artist: Decodable, Sendable { let name: String }
        let role: String
        let artist: Artist
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let display = try? container.decode(String.self, forKey: .displayComposer)
        let entries = try? container.decode(SubsonicLossyList<Contributor>.self, forKey: .contributors)
        func names(for role: String) -> String? {
            guard let entries else { return nil }
            let values = entries.values.compactMap { entry -> String? in
                guard entry.role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == role else { return nil }
                return entry.artist.name
            }
            return SongCreditsPolicy.joinedNames(values, separator: ", ")
        }
        composer = SongCreditsPolicy.clean(display) ?? names(for: "composer")
        lyricist = names(for: "lyricist")
    }
}
