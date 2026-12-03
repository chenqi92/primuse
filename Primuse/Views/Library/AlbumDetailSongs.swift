import Foundation
import PrimuseKit
import SwiftUI

/// 专辑详情页这张专辑的歌:在主线程外从曲库目录读(`MusicLibrary.albumSongsOffTheMain`),目录变了(键变了)再读,
/// 重读期间留着上一份,不闪空;第一次读到之前页面显示「正在读取」。
///
/// 以前页面的歌是同步读的,一次重绘要读几十遍(计数、时长、分碟、各个按钮能不能点)。目录的读连接池只有两条,
/// 被整库计算占着时主线程排在后面等,80 万首的设备在曲库升级中等过了看门狗的时限,进专辑页就被杀(PM-D1J4W9)。
@MainActor
@Observable
final class AlbumDetailSongs {
    private(set) var albumID: String?
    private(set) var songs: [Song] = [] // crash-pattern: allow library-array-property bounded songs of the single displayed album
}

extension AlbumDetailSongs {
    struct Key: Equatable {
        let albumID: String
        let version: MusicLibrary.VisibleSongsVersion
        /// 曲库目录的修订号(歌、成员、整份):目录变了重读。没开目录时 nil。
        let catalog: [UInt64]?
    }

    /// 这一刻的键:在 body 里取,目录与可见歌曲的变化都会让页面重新取键。
    static func key(albumID: String, library: MusicLibrary) -> Key {
        let revisions = library.catalogHost?.revisions
        return Key(albumID: albumID, version: library.visibleSongsVersion,
                   catalog: revisions.map { [$0.songs, $0.membership, $0.everything] })
    }

    func isLoaded(_ albumID: String) -> Bool { self.albumID == albumID }

    /// 这张专辑读到的歌;别的专辑的那一份(页面换了专辑、新的还没读到)不给。
    func songs(forAlbum albumID: String) -> [Song] { isLoaded(albumID) ? songs : [] }

    func load(_ albumID: String, library: MusicLibrary) async {
        guard let loaded = await library.untilTheCatalogAnswers({ await library.albumSongsOffTheMain(albumID) }),
              !Task.isCancelled else { return }
        guard !isLoaded(albumID) || songs != loaded else { return }
        songs = loaded
        self.albumID = albumID
    }
}
