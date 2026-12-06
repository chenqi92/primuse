import Foundation

public struct TrackArtistCredit: Codable, Hashable, Sendable {
    public let name: String
    public let role: String
    /// An identifier in the owning song’s source catalog. File tags can supply a name and role alone.
    public let sourceArtistID: String?

    public init(name: String, role: String) {
        self.name = name
        self.role = role
        sourceArtistID = nil
    }

    public init?(sourceArtistID: String?, name: String?) {
        guard let id = sourceArtistID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty,
              let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        self.name = name
        role = "Artist"
        self.sourceArtistID = id
    }

    init?(tag: String, value: String) {
        let name: String
        let role: String
        switch tag {
        case "FEATURING":
            name = value
            role = "Featuring"
        case "PERSONNEL":
            guard let separator = value.range(of: " - ", options: .backwards) else { return nil }
            name = String(value[..<separator.lowerBound])
            role = String(value[separator.upperBound...])
        default: return nil
        }
        self.init(name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                  role: role.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !self.name.isEmpty, !self.role.isEmpty else { return nil }
    }

    public static let taggedFormats: Set<AudioFormat> = [
        .flac, .ogg, .opus, .speex, .mp3, .mp2, .m4a, .alac, .mp4, .ape, .wv, .mpc,
        .tta, .tak, .wma, .dsf, .dff, .wav, .aif, .aiff,
    ]

    public static func needsFileInspection(_ song: Song) -> Bool {
        song.contentMetadata?.artistCredits == nil && taggedFormats.contains(song.fileFormat)
            && !song.isCueTrack && !song.isStreamDescriptor && !song.isStandaloneMusicVideo
    }
}

public extension SongContentMetadata {
    /// Nil means a tag read has yet to establish who participated. An empty list records a completed read.
    var artistCredits: [TrackArtistCredit]? {
        get { auxiliaryTags?.artistCredits ?? (artistCreditsInspected ? [] : nil) }
        set {
            artistCreditsInspected = newValue != nil
            var tags = auxiliaryTags ?? SongAuxiliaryTags()
            tags.artistCredits = newValue?.isEmpty == false ? newValue : nil
            auxiliaryTags = tags
        }
    }

    /// Credits on a shared audio image describe the image. Each virtual track owns its own credits.
    static func mergingTrackMetadata(for song: Song, incoming: Self?, completedCreditRead: Bool = false) -> Self? {
        var result = merging(previous: song.contentMetadata, incoming: incoming)
        if song.isCueTrack {
            result?.artistCredits = song.contentMetadata?.artistCredits
        } else if let incomingCredits = incoming?.artistCredits,
                  let identities = song.contentMetadata?.artistCredits?.filter({ $0.sourceArtistID != nil }), !identities.isEmpty {
            result?.artistCredits = identities + incomingCredits.filter { !identities.contains($0) }
        } else if result?.artistCredits == nil, completedCreditRead, TrackArtistCredit.needsFileInspection(song) {
            var content = result ?? Self()
            content.artistCredits = []
            result = content
        }
        return result
    }
}
