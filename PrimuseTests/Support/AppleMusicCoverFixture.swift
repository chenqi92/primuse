import Foundation
import MusicKit
import PrimuseKit
@testable import Primuse

/// 一首 Apple Music 的歌，封面只能由 MusicKit 自己画、读不出像素。
/// 单独放一个文件：MusicKit 和 PrimuseKit 里都有 `Song`、`Artist`，一起导入就分不清了。
@MainActor
enum AppleMusicCoverFixture {
    /// `background` 是随封面给的背景色（RRGGBB）；不给就像资料库里的有些条目，一种颜色都没有。
    static func song(artist: String, background: String? = nil) throws -> PrimuseKit.Song {
        let id = "i.cover-" + UUID().uuidString
        let colors = background.map {
            #","bgColor":"\#($0)","textColor1":"ffffff","textColor2":"ffffff","textColor3":"ffffff","textColor4":"ffffff""#
        } ?? ""
        let json = """
        {"id":"\(id)","type":"library-songs","attributes":{
          "name":"Slow Ferry","artistName":"\(artist)","albumName":"Night Crossing","durationInMillis":180000,
          "artwork":{"width":1200,"height":1200,"url":"https://example.invalid/{w}x{h}bb.jpg"\(colors)},
          "playParams":{"id":"\(id)","kind":"song","isLibrary":true}
        }}
        """
        let item = try JSONDecoder().decode(MusicKit.Song.self, from: Data(json.utf8))
        guard let artwork = item.artwork, background == nil || artwork.backgroundColor != nil,
              let song = AppServices.shared.appleMusicLibrary.registerCatalogSongs([item]).first
        else { throw CocoaError(.coderValueNotFound) }
        return song
    }
}
