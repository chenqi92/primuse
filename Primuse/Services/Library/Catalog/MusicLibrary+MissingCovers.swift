import Foundation
import PrimuseKit

/// 封面文件不在本机了的歌(见 `MissingLocalCoverPolicy`),找回来一张、或者确认文件里没有之后,曲库这一行怎么办。
/// iPhone、iPad、Mac 与 Apple TV 共用。
extension MusicLibrary {
    enum MissingCoverRestoration: Sendable {
        /// 就是丢的那一张:文件补上了,这一行没动,用同一张图的别的歌也跟着有了。
        case restored
        /// 换成了另一张(文件里现在的,或者用户挑的那张缩小过的一份):只有这一首指到了新的。
        case replaced
        /// 没存:存不下,或者这首歌在读的时候换过文件、换过封面,或者封面是用户自己挑的而这张不是它。
        case notStored
    }

    /// - Parameter origin: 这张图是从哪儿读来的。就是丢的那一张时照原来记的。
    func restoreMissingCover(
        _ cover: EmbeddedCoverImage,
        from origin: StoredArtworkOrigin = .embedded,
        named reference: String,
        for song: Song,
        accepting replacement: MissingLocalCoverPolicy.Replacement,
        store: MetadataAssetStore = .shared
    ) async -> MissingCoverRestoration {
        guard replacement.accepts(cover), songStillMissing(reference, like: song) != nil else { return .notStored }
        let isSameImage = cover.contentID == StoredArtworkOrigin.contentID(reference)
        let origin = isSameImage ? (StoredArtworkOrigin.resolve(reference) ?? origin) : origin
        guard let stored = await store.storeAttributedCover(cover.data, songID: nil, origin: origin) else { return .notStored }
        var isRestored = stored == reference
        // 更早的文件名里没有内容哈希。指着这张图的小文件还在时,图补上它就又读得到了。
        if !isRestored { isRestored = await store.storedCover(named: reference) != nil }
        if isRestored {
            // 已经显示着图的地方会忽略这条;同一张图在别的歌上还空着的,认引用。
            NotificationCenter.default.post(
                name: .primuseArtworkDidCache, object: song.id, userInfo: ["tokens": [reference]]
            )
            return .restored
        }
        guard replacement == .anyCover, var live = songStillMissing(reference, like: song) else { return .notStored }
        live.coverArtFileName = stored
        replaceSong(live)
        return .replaced
    }

    /// 一首歌记着的、已经确认找不回来的封面。
    struct UnrecoverableCover: Sendable {
        let reference: String
        let file: MissingCoverFile
    }

    /// 文件里没有封面:这些引用再也读不出东西,从各自的歌上摘掉(键是歌曲 id)。摘掉之后刮削和播放时自动补图才会管它们。
    /// 返回摘掉了的歌。
    @discardableResult
    func dropCovers(_ covers: [String: UnrecoverableCover]) -> [Song] {
        let rows = covers.compactMap { songID, cover -> Song? in
            guard var live = storedSong(id: songID), live.coverArtFileName == cover.reference,
                  MissingCoverFile(live) == cover.file else { return nil }
            live.coverArtFileName = nil
            return live
        }
        replaceSongs(rows)
        return rows
    }

    /// 这首歌此刻还是那份文件、还记着那张封面。
    private func songStillMissing(_ reference: String, like song: Song) -> Song? {
        guard !Task.isCancelled, let live = storedSong(id: song.id), live.coverArtFileName == reference,
              MissingCoverFile(live) == MissingCoverFile(song) else { return nil }
        return live
    }
}

/// 都要查文件,`async` 的几个不占调用方的线程。
extension MetadataAssetStore {
    struct MissingCoverCopy: Sendable {
        let data: Data
        /// 就是丢的那一张;不是的话是缩小过的替身。
        let isOriginal: Bool
    }

    nonisolated func storedCover(named reference: String) async -> Data? {
        readCoverData(named: reference)
    }

    /// 攒着要摘掉的这一会儿里,有的图可能已经由别的歌补上了:只留还读不到的。
    nonisolated func stillUnreadable(
        _ covers: [String: MusicLibrary.UnrecoverableCover]
    ) async -> [String: MusicLibrary.UnrecoverableCover] {
        covers.filter { !hasReadableCoverFile(named: $0.value.reference) }
    }

    /// 本机还有没有能用的:图其实还在(别的来源存过同一张)就补上指着它的小文件;iCloud 送来、按歌另存的那一份可以先顶着。
    nonisolated func localCopy(ofMissingCover reference: String, songID: String?) -> MissingCoverCopy? {
        if let origin = StoredArtworkOrigin.resolve(reference), let contentID = StoredArtworkOrigin.contentID(reference),
           linkCoverContentIfPresent(contentID, forSongID: "", origin: origin) != nil,
           let data = readCoverData(named: reference) {
            return MissingCoverCopy(data: data, isOriginal: true)
        }
        guard MissingLocalCoverPolicy.acceptsSongCopy(for: reference), let songID,
              let data = displayCoverData(songID: songID, reference: nil) else { return nil }
        return MissingCoverCopy(data: data, isOriginal: false)
    }

    /// 丢了的一张封面怎么找。
    struct MissingCoverPlan: Sendable {
        /// 从音频文件里读回来的图,哪一张能顶上。
        let replacement: MissingLocalCoverPolicy.Replacement
        /// 用户挑的那张另有一份缩小过的时,它的内容哈希。
        let portableID: String?
        /// 刮来的、只存进了这台设备:音乐源和文件里都没有这一张。
        let livesOnlyInApp: Bool
    }

    /// - Parameter chosen: 用户给这首歌换过封面时记下的那一张。
    nonisolated func planForMissingCover(
        _ reference: String, of song: Song, chosen: SongTagEditCover?
    ) async -> MissingCoverPlan {
        MissingCoverPlan(
            replacement: MissingLocalCoverPolicy.replacement(
                for: reference, chosen: chosen, lostContentID: lostContentID(of: reference),
                userEdited: song.userMetadataEditedAt != nil
            ),
            portableID: MissingLocalCoverPolicy.portableCopy(
                of: reference, chosen: chosen, lostContentID: lostContentID(of: reference)
            ),
            livesOnlyInApp: StoredArtworkOrigin.resolve(reference) == .scraped && coverLivesOnlyInApp(song)
        )
    }

    /// 用户挑的封面缩小过的那一份,在本机的话。
    nonisolated func portableCover(contentID: String) async -> EmbeddedCoverImage? {
        EmbeddedCoverImage(customArtworkData(contentID: contentID))
    }

    /// 图没了、指着它的小文件还在时,小文件里写着丢的是哪一张。
    private nonisolated func lostContentID(of reference: String) -> String? {
        guard let identifier = coverContentIdentifier(named: reference), identifier.hasPrefix("sha256:") else { return nil }
        return String(identifier.dropFirst("sha256:".count))
    }
}
