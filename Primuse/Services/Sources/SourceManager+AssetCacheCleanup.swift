import Foundation
import PrimuseKit

extension SourceManager {
    /// 歌删掉以后清它们的封面、歌词缓存,留下的歌还在用的不动。
    func enqueueAssetCleanup(
        ofRemovedSongs songs: [Song],
        songIDs: Set<String>,
        removedAt: Date,
        assetStore: MetadataAssetStore = .shared
    ) {
        SourceCacheReclamationQueue.enqueue { [catalogReaderForCacheCleanup, songs, songIDs] in
            guard let reader = await catalogReaderForCacheCleanup(), !Task.isCancelled else { return }
            await assetStore.invalidateRemovedSongCaches(
                songs: songs, songIDs: songIDs, reader: reader, lastWrittenBefore: removedAt
            )
        }
    }

    /// 源删掉以后清它的封面:从服务器取来的按记录清,从文件里读出来的看还有没有歌在用。
    func enqueueArtworkCleanup(
        ofRemovedSources sourceIDs: Set<String>,
        removedAt: Date,
        assetStore: MetadataAssetStore = .shared
    ) {
        SourceCacheReclamationQueue.enqueue { [catalogReaderForCacheCleanup, sourceIDs] in
            guard let reader = await catalogReaderForCacheCleanup(), !Task.isCancelled else { return }
            await assetStore.invalidateSourceArtworkCaches(
                forSourceIDs: sourceIDs, reader: reader, lastWrittenBefore: removedAt
            )
        }
    }
}
