import Foundation

/// 判「专辑艺术家定没定案」时一首歌用得到的几项。
protocol AlbumCreditTrack {
    var effectiveArtist: String? { get }
    var hasExplicitAlbumArtist: Bool { get }
    var year: Int? { get }
    var inferredDiscNumber: Int? { get }
    var trackNumber: Int? { get }
}

extension AlbumArtistInferencePolicy.Track: AlbumCreditTrack {}

extension AlbumArtistInferencePolicy {
    /// 等同一个专辑名的歌收齐时,每首只留判定用得到的这么一小份,收齐了也直接在它上面判,不还原成 `Track`。
    ///
    /// 曲库里同一张专辑的歌不一定挨着(服务器按歌名给出来的列表就是交错的),要等到很后面才收齐,手上可能同时有几十万首;
    /// 一个专辑名(「未知专辑」)也可能装着几十万首。一首完整的 `Track` 近一 KB,在这里是四十字节加一个 id。
    struct HeldTracks {
        struct Entry {
            let id: String
            fileprivate let artist: Int32
            fileprivate let year, discNumber, trackNumber: Int32
            fileprivate let hasExplicitAlbumArtist: Bool
        }

        struct View: AlbumCreditTrack {
            let effectiveArtist: String?
            let hasExplicitAlbumArtist: Bool
            let year, inferredDiscNumber, trackNumber: Int?
        }

        private var numbers: [String: Int32] = [:]
        private(set) var artists: [String] = []

        /// `Int32.min` 表示没有这一项。
        private static func packed(_ value: Int?) -> Int32 { value.map { max(Int32(clamping: $0), .min + 1) } ?? .min }
        private static func unpacked(_ value: Int32) -> Int? { value == .min ? nil : Int(value) }

        mutating func pack(_ track: Track) -> Entry {
            var artist: Int32 = -1
            if let name = track.effectiveArtist {
                artist = numbers[name] ?? Int32(artists.count)
                if Int(artist) == artists.count {
                    numbers[name] = artist
                    artists.append(name)
                }
            }
            return Entry(
                id: track.id, artist: artist, year: Self.packed(track.year),
                discNumber: Self.packed(track.inferredDiscNumber), trackNumber: Self.packed(track.trackNumber),
                hasExplicitAlbumArtist: track.hasExplicitAlbumArtist
            )
        }

        func view(_ entry: Entry) -> View {
            View(
                effectiveArtist: entry.artist < 0 ? nil : artists[Int(entry.artist)],
                hasExplicitAlbumArtist: entry.hasExplicitAlbumArtist, year: Self.unpacked(entry.year),
                inferredDiscNumber: Self.unpacked(entry.discNumber), trackNumber: Self.unpacked(entry.trackNumber)
            )
        }

        func isUnconfirmed(_ entries: [Entry], keys: inout GroupingKeys) -> Bool {
            AlbumArtistInferencePolicy.isUnconfirmed(entries.lazy.map { view($0) }, keys: &keys)
        }
    }
}
