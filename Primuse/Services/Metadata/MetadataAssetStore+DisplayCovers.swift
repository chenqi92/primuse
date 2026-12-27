import Foundation
import PrimuseKit

/// 界面、小组件和锁屏显示一首歌的封面时,本机已经有的是哪一份(只读磁盘,不去音乐源取)。
///
/// 引用是本机文件名的直接读那个文件。引用是服务器或网盘上的封面时,先找这首歌自己的镜像(它记着从哪一份来的),
/// 没有再找按「音乐源 + 引用」存的那一份:同一张专辑的歌指着同一个封面,下一次就够了。
extension MetadataAssetStore {
    /// 引用是本机文件名,不是服务器或网盘上的封面。
    private nonisolated static func isLocalFileName(_ reference: String) -> Bool {
        !reference.contains("/") && !SourceArtworkPolicy.isOpaqueCoverReference(reference)
    }

    /// 这首歌的镜像,而且正是从 `reference` 来的(换过封面的不算)。
    private nonisolated func matchedMirror(songID: String?, reference: String) -> ArtworkMirror? {
        guard let songID,
              let data = try? Data(contentsOf: mirrorURL(songID)),
              let mirror = try? JSONDecoder().decode(ArtworkMirror.self, from: data),
              mirror.reference == Self.sha256Hex(Data(reference.utf8)) else { return nil }
        return mirror
    }

    /// 显示的是哪一份内容。内容变了才变,小组件和锁屏拿它判断要不要重画。
    nonisolated func displayCoverIdentity(songID: String?, reference: String?, sourceID: String? = nil) -> String? {
        guard let reference, !reference.isEmpty else {
            return songID.flatMap { coverContentIdentifier(named: expectedCoverFileName(for: $0)) }
        }
        if Self.isLocalFileName(reference) { return coverContentIdentifier(named: reference) }
        if let mirror = matchedMirror(songID: songID, reference: reference) {
            return coverContentIdentifier(named: expectedCoverFileName(for: mirror.cacheID))
        }
        guard let sourceID else { return nil }
        for pixels in [1536, 480] {
            guard let key = SourceArtworkPolicy.cacheID(sourceID: sourceID, reference: reference, maximumPixels: pixels)
            else { return nil }
            if let identity = coverContentIdentifier(named: expectedCoverFileName(for: key)) { return identity }
        }
        return nil
    }

    /// Derived thumbnails must also notice content eviction: redirects retain
    /// their hash after the backing image is removed and when it is restored.
    nonisolated func readableDisplayCoverIdentity(songID: String?, reference: String?, sourceID: String? = nil) -> String? {
        guard let identity = displayCoverIdentity(songID: songID, reference: reference, sourceID: sourceID) else { return nil }
        guard identity.hasPrefix("sha256:"),
              StoredArtworkOrigin.resolve(reference) != .selected else { return identity }
        let hash = String(identity.dropFirst("sha256:".count))
        let content = artworkContentDirectoryURL.appendingPathComponent("\(hash).jpg")
        return FileManager.default.fileExists(atPath: content.path) ? identity : nil
    }

    /// Read-only consumers use the chosen reference, not whichever writer most
    /// recently populated the historical song mirror.
    nonisolated func displayCoverData(
        songID: String?, reference: String?, sourceID: String? = nil, allowsStale: Bool = true
    ) -> Data? {
        guard let reference, !reference.isEmpty else {
            return songID.flatMap { readCoverData(named: expectedCoverFileName(for: $0)) }
        }
        if Self.isLocalFileName(reference) { return readCoverData(named: reference) }
        if let mirror = matchedMirror(songID: songID, reference: reference) {
            return allowsStale ? readCoverData(named: expectedCoverFileName(for: mirror.cacheID))
                : freshSourceData(cacheID: mirror.cacheID, sourceID: mirror.sourceID)
        }
        guard let sourceID else { return nil }
        return cachedSourceCover(
            sourceID: sourceID, reference: reference, maximumPixels: 480, allowsStale: allowsStale, checksAge: !allowsStale
        )
    }
}
