import Foundation

extension LibraryCatalog {
    /// 几张专辑各自可播放的音乐（可见曲库里的音乐），按碟号、曲号排好的歌曲 id：首页推荐的专辑点开就放的顺序。
    ///
    /// 一张「专辑」的歌超过物化上限时不在这里排，结果里没有它：大量没写专辑名的歌会归到同一张，
    /// 整张一次取出来既占内存，调试版还会在上限检查处断言。调用方要放的时候再按自己的办法查。
    public func playableAlbumTrackOrder(albumIDs: Set<String>) throws -> [String: [String]] {
        var order: [String: [String]] = [:]
        for albumID in albumIDs {
            let rows = try albumSongRowList(albumID: albumID)
            guard rows.count <= LibraryScale.maxMaterializedRows else { continue }
            let ids = try songs(rowids: rows.rowids).map(\.id)
            let music = try songs(ids: ids, scope: .visibleMusic).filter { $0.isPlayable && $0.albumID == albumID }
            if !music.isEmpty { order[albumID] = AlbumTrackOrder.sorted(music).map(\.id) }
        }
        return order
    }
}
