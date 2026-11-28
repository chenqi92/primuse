import Foundation
import PrimuseKit

/// 音乐源各页在歌曲模型不在内存里时从曲库目录答的那几样(U10)。模型在内存里时照旧读数组,一行不改;
/// 目录答不了时返回 nil:调用方不量、不数,留着上一份(或「—」),不拿空数组量出 0。
@MainActor
enum SourcePageCatalog {
    /// 这个源在本机占了多少(详情页头上的大小、「本机占用」一段、iPhone 来源页卡片上的大小)。
    /// `sourceStorageUsage(sourceID:songs:)` 只拿歌去对离线下载(下载了几首、多大),所以模型不在内存里时
    /// 交给它的是这个源里下载过的那几首(`offlineSongs`),对出来的首数与字节数和交整源的歌相同。
    static func storageUsage(
        sourceID: String, library: MusicLibrary, sourceManager: SourceManager
    ) async -> SourceManager.SourceStorageUsage? {
        guard let songs = await storageSongs(sourceID: sourceID, library: library, sourceManager: sourceManager) else {
            return nil
        }
        return await sourceManager.sourceStorageUsage(sourceID: sourceID, songs: songs)
    }

    /// 交给 `sourceStorageUsage(sourceID:songs:)` 的歌:模型在内存里是这个源的可见歌曲(同以前);不在内存里是
    /// 目录里这个源下载过的那几首(`catalogOfflineDownloadItems`,与离线下载页同一条路),停用的源一首不算
    /// (可见歌曲本来就是空的)。
    static func storageSongs(sourceID: String, library: MusicLibrary, sourceManager: SourceManager) async -> [Song]? {
        // crash-pattern: allow legacy-library-api 模型在内存里时照旧(从 SourceStorageSection、SourcesView 搬过来),不在内存里时不读
        if library.isReady { return library.visibleSongs(forSourceID: sourceID) }
        guard library.isUsable, library.readableCatalogReader != nil else { return nil }
        guard !library.disabledSourceIDs.contains(sourceID) else { return [] }
        return await sourceManager.catalogOfflineDownloadItems(sourceID: sourceID)?.map(\.song)
    }

    /// 概览页的专辑数、艺人数(`LibraryCatalog.sourceAlbumAndArtistCounts`,同内存里按可见歌曲数的口径)。
    static func albumAndArtistCounts(sourceID: String, library: MusicLibrary) async -> (albums: Int, artists: Int)? {
        guard let reader = library.readableCatalogReader else { return nil }
        do {
            return try await reader.read { try $0.sourceAlbumAndArtistCounts(sourceID: sourceID) }
        } catch {
            plog("📚 source album/artist counts from the catalog failed: \(error)")
            return nil
        }
    }
}
