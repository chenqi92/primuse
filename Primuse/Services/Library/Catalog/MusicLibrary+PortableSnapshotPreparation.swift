import CryptoKit
import Foundation
import PrimuseKit

/// iCloud 整库上传、Apple TV 直传(iCloud、局域网)发出去之前的整理(DL4):一页一页地做,不再把整份快照解码成每一首歌。
///
/// 整理做的事与 DL4 之前相同(以前的写法留在调试构建里逐字节对照,`…Reference`):
/// - 歌:iCloud 去掉本机源(`MusicSourceCloudSyncPolicy`)和这台设备关了 iCloud 同步的源的歌;局域网不过滤。
/// - 小状态:iCloud 时歌单成员、最近播放只留留下来的歌(占位条目照留),自动艺人头像目录只留还有歌的源。
/// - 随附的:留下的歌对应的歌词文件名(iCloud 只传这些歌词;DL4 起只记歌词目录里有的)、留下的歌数、是否还有可同步的源。
/// - 封面:先收用户上传的与歌自己选的(按预算),再按歌的顺序收专辑封面、歌的封面,最后收艺人封面;按内容去重。
/// - 编码:带封面整份不超过 60 MiB;放不下先丢「封面内容表」,再丢封面(留内容表),最后两样都丢、不超过 64 MiB;
///   再放不下就不传。
///
/// 以前整份解码、在内存里改完再整份编码:10 万首时峰值 1.3–1.4 GB malloc,返回之后还有约 0.9 GB 过两秒才放掉。
/// 现在歌按页(1000 首)解出来:第一遍过滤、记下上面那些整库的结论(歌单与最近播放里引用到的歌哪些留下了、
/// 留下的源、歌词文件名、用户选的封面、艺人),把留下的歌一页页编码写进临时文件;第二遍按同样的顺序收专辑与
/// 歌的封面;最后把小状态编好接在前面(`songs` 是最后一个键),按同样的四级退路判大小。歌的字节只编一次,
/// 每一级退路只换前面的小状态。内存里只有一页歌、小状态、封面(按预算)与上面那几样整库结论。
/// 读不了、写不进、取消:整理失败(nil),不交出缺页的快照;临时文件在每条路上都删掉。
extension MusicLibrary {
    /// 整理的两个大小上限(DL4 之前写死在整理里)。测试用小上限走到每一级退路。
    struct PortableSnapshotSizeLimits: Sendable {
        /// 带封面(或带封面内容表)时整份的上限。
        var encodedBytes = 60 * 1024 * 1024
        /// 封面、封面内容表都丢掉之后的最后一试。
        var withoutArtworkBytes = 64 * 1024 * 1024

        static let standard = PortableSnapshotSizeLimits()
    }

    /// The local snapshot stays metadata-only. Transport copies include bounded,
    /// content-deduplicated covers so tvOS can display artwork without the sender's cache.
    nonisolated static func preparePortableSnapshotDataIncludingArtworkAssets(
        _ data: Data,
        cloudSources: [MusicSource]? = nil,
        excludedSourceIDs: Set<String> = [],
        assetStore: MetadataAssetStore = .shared,
        maximumArtworkBytes: Int = portableArtworkBudgetBytes
    ) async -> PortableSnapshotTransferData? {
        await preparePortableSnapshotPageByPage(
            data,
            cloudSources: cloudSources,
            excludedSourceIDs: excludedSourceIDs,
            assetStore: assetStore,
            maximumArtworkBytes: maximumArtworkBytes,
            limits: .standard
        )
    }

    /// LAN pairing sends the library first and its covers afterwards in
    /// batches, so the covers are gathered on their own here with only a raw
    /// byte budget. Returns nil when the snapshot is unreadable or the task is
    /// cancelled.
    /// 与上传前的整理同样一页一页地收(DL4),不整份解码。
    nonisolated static func collectPortableArtwork(
        fromSnapshotData data: Data,
        assetStore: MetadataAssetStore = .shared,
        maximumRawBytes: Int = portableArtworkBudgetBytes,
        pageSize: Int = 1_000
    ) async -> PortableArtworkCollection? {
        let decoder = PortableSnapshotPreparationRun.decoder()
        guard let reader = try? TopLevelJSONArrayReader(data: data, key: "songs"),
              let head = try? decoder.decode(Snapshot.self, from: reader.objectWithEmptyArray()) else { return nil }
        let collector = PortableArtworkCollector(
            assetStore: assetStore, maximumRawBytes: maximumRawBytes, maximumEncodedBytes: Int.max / 4
        )
        collector.includeUploadedCovers(head.artworkOverrides)
        var pages = reader.pages(maximumCount: pageSize)
        firstPass: while true {
            guard !Task.isCancelled else { return nil }
            switch PortableSnapshotPreparationRun.nextSongPage(&pages, decoder: decoder, pass: 1) {
            case .unreadable: return nil
            case .end: break firstPass
            case .songs(let songs):
                for song in songs {
                    collector.includeSelectedCover(of: song)
                    collector.noteArtists(of: song)
                }
            }
        }
        guard await includeCachedCovers(reader: reader, pageSize: pageSize, decoder: decoder, collector: collector, keeps: nil),
              await collector.includeArtistCovers() else { return nil }
        return collector.collection
    }

    /// 上面那份整理的做法,两个上限与每页首数可以换(测试、规模夹具)。DL7 起做法在 `PortableSnapshotPreparationRun`
    /// (自动上传按检查点分几次做的也是这一份),这里不给盘上位置:与 DL4 完全相同。
    nonisolated static func preparePortableSnapshotPageByPage(
        _ data: Data,
        cloudSources: [MusicSource]?,
        excludedSourceIDs: Set<String>,
        assetStore: MetadataAssetStore,
        maximumArtworkBytes: Int,
        limits: PortableSnapshotSizeLimits,
        pageSize: Int = 1_000
    ) async -> PortableSnapshotTransferData? {
        guard !Task.isCancelled else { return nil }
        guard let run = PortableSnapshotPreparationRun(
            data: data, cloudSources: cloudSources, excludedSourceIDs: excludedSourceIDs, assetStore: assetStore,
            maximumArtworkBytes: maximumArtworkBytes, limits: limits, pageSize: pageSize, resumable: nil
        ) else { return nil }
        switch await run.run() {
        case .finished(let result): return result
        case .stopped: return nil
        }
    }

    /// 第二遍:按歌的顺序(`keeps` 为 nil 时不过滤)收专辑封面与歌的封面。false:读不了或取消了。
    private nonisolated static func includeCachedCovers(
        reader: TopLevelJSONArrayReader,
        pageSize: Int,
        decoder: JSONDecoder,
        collector: PortableArtworkCollector,
        keeps: ((Song) -> Bool)?
    ) async -> Bool {
        var pages = reader.pages(maximumCount: pageSize)
        while true {
            guard !Task.isCancelled else { return false }
            switch PortableSnapshotPreparationRun.nextSongPage(&pages, decoder: decoder, pass: 2) {
            case .unreadable: return false
            case .end: return true
            case .songs(let songs):
                for song in songs where keeps?(song) ?? true {
                    guard await collector.includeCachedCovers(of: song) else { return false }
                }
            }
        }
    }

    /// Installs transported covers. Returns how many custom and cached covers
    /// were written; the caller decides when to announce them.
    /// `eligibleNames` answers for the whole receiving library; LAN batches
    /// share one, and each batch asks it only about the names it carries.
    @discardableResult
    nonisolated static func restorePortableArtwork(
        customAssets: [String: Data],
        cachedAssets: [String: Data],
        references: [String: String],
        eligibleNames: PortableCoverEligibility,
        assetStore: MetadataAssetStore
    ) -> (custom: Int, cached: Int) {
        var custom = 0
        for (contentID, data) in customAssets {
            if assetStore.storeCustomArtworkSync(data, expectedContentID: contentID) != nil {
                custom += 1
            }
        }
        var cached = 0
        let admissions = portableCoverAdmissions(
            cachedAssets: cachedAssets, references: references, eligibleNames: eligibleNames
        )
        for (contentID, admission) in admissions {
            guard let data = cachedAssets[contentID] else { continue }
            var installed = false
            for reference in admission.chosen where linkStoredOriginal(of: reference, assetStore: assetStore) {
                installed = true
            }
            if assetStore.installPortableCachedArtwork(
                data, contentID: contentID, referenceFileNames: admission.names, chosenReferences: admission.chosen
            ) {
                installed = true
            }
            if installed { cached += 1 }
        }
        return (custom, cached)
    }

    /// Where one transported image goes: the receiving cache names, and the
    /// references that receiving songs display it under.
    private struct PortableCoverAdmission {
        var names: [String] = []
        var chosen = Set<String>()
    }

    /// Matches the payload to the receiving songs by content ID. An unchanged
    /// original proves its own reference, whose name is its hash. A converted
    /// copy has another hash, so the payload has to name the reference.
    ///
    /// The work follows the payload alone: each of its names is looked up once,
    /// whatever the size of the library, and a song's reference is looked up in
    /// the payload too, however many originals convert to the same image.
    private nonisolated static func portableCoverAdmissions(
        cachedAssets: [String: Data],
        references: [String: String],
        eligibleNames: PortableCoverEligibility
    ) -> [String: PortableCoverAdmission] {
        var admissions: [String: PortableCoverAdmission] = [:]
        var pending: [(name: String, contentID: String, reference: PortableCoverEligibility.Digest)] = []
        for (name, contentID) in references where cachedAssets[contentID] != nil {
            switch eligibleNames.answer(for: name) {
            case .refused:
                continue
            case .admitted:
                admissions[contentID, default: PortableCoverAdmission()].names.append(name)
            case .admittedWith(let reference):
                pending.append((name, contentID, reference))
            }
        }
        guard !pending.isEmpty else { return admissions }
        var offered: [PortableCoverEligibility.Digest: String] = [:]
        for (name, contentID) in references where cachedAssets[contentID] != nil {
            guard let origin = StoredArtworkOrigin.resolve(name), origin != .selected else { continue }
            offered[PortableCoverEligibility.Digest(of: name)] = name
        }
        for contentID in cachedAssets.keys {
            for origin in StoredArtworkOrigin.allCases where origin != .selected {
                let reference = origin.rawValue + "-" + contentID + ".jpg"
                offered[PortableCoverEligibility.Digest(of: reference)] = reference
            }
        }
        for cover in pending {
            guard let reference = offered[cover.reference],
                  references[reference] == cover.contentID || StoredArtworkOrigin.contentID(reference) == cover.contentID
            else { continue }
            admissions[cover.contentID, default: PortableCoverAdmission()].names.append(cover.name)
            admissions[cover.contentID, default: PortableCoverAdmission()].chosen.insert(reference)
        }
        return admissions
    }

    /// The original may already be here, read by another song or under another
    /// origin. It beats the transport copy.
    private nonisolated static func linkStoredOriginal(of reference: String, assetStore: MetadataAssetStore) -> Bool {
        guard !assetStore.hasReadableCoverFile(named: reference),
              let origin = StoredArtworkOrigin.resolve(reference),
              let originalID = StoredArtworkOrigin.contentID(reference) else { return false }
        return assetStore.linkCoverContentIfPresent(originalID, forSongID: "", origin: origin) != nil
    }
}

/// Which cache names a receiving library installs transported covers under,
/// looked up by name. It is built in one pass over the library and only read
/// afterwards, so LAN batches share it without copying or going through it.
///
/// Each song has one entry of two 16-byte digests, with no text to keep alive.
struct PortableCoverEligibility: Equatable, Sendable, ExpressibleByArrayLiteral {
    /// The first 16 bytes of a SHA-256. A cache name spells them in hexadecimal
    /// (`MetadataAssetStore.expectedCoverFileName(for:)`).
    fileprivate struct Digest: Hashable, Sendable {
        let high: UInt64
        let low: UInt64

        init(of text: String) {
            let words = SHA256.hash(data: Data(text.utf8)).withUnsafeBytes { bytes in
                (bytes.loadUnaligned(fromByteOffset: 0, as: UInt64.self),
                 bytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
            }
            high = UInt64(bigEndian: words.0)
            low = UInt64(bigEndian: words.1)
        }

        init?(spelledBy hex: Substring) {
            guard hex.utf8.count == 32 else { return nil }
            var high: UInt64 = 0
            var low: UInt64 = 0
            for byte in hex.utf8 {
                let digit: UInt8
                switch byte {
                case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = byte - UInt8(ascii: "0")
                case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = byte - UInt8(ascii: "a") + 10
                default: return nil
                }
                high = high << 4 | low >> 60
                low = low << 4 | UInt64(digit)
            }
            self.high = high
            self.low = low
        }
    }

    fileprivate enum Answer {
        case refused
        case admitted
        /// Only together with this reference, for the same image.
        case admittedWith(Digest)
    }

    private enum Kind { case song, album, artist }

    /// Song cover → what the song displays: the cover itself, or on the TV the
    /// embedded, sidecar or scraped reference it displays instead.
    private var songs: [Digest: Digest] = [:]
    private var albums = Set<Digest>()
    private var artists = Set<Digest>()

    /// Reserving room for the songs avoids holding two tables while one grows.
    init(minimumSongCapacity: Int = 0) {
        songs.reserveCapacity(minimumSongCapacity)
    }

    init(arrayLiteral names: String...) {
        for name in names { admit(name: name) }
    }

    var count: Int { songs.count + albums.count + artists.count }

    /// The song's own cover and its album's. A later row of the same song wins.
    mutating func admitCovers(of song: Song) {
        let name = Digest(of: song.id)
        songs[name] = Self.chosenReference(of: song).map { Digest(of: $0) } ?? name
        if let albumID = song.albumID, !albumID.isEmpty {
            albums.insert(Digest(of: "album_\(albumID)"))
        }
    }

    mutating func admitCovers(of artist: Artist) {
        artists.insert(Digest(of: "artist_\(artist.id)"))
        if let reference = artist.thumbnailPath, !reference.isEmpty {
            artists.insert(Digest(of: "artist_\(artist.id)\u{1F}\(reference)"))
        }
    }

    /// A cache name that needs no chosen reference. Anything else is ignored.
    mutating func admit(name: String) {
        guard let (kind, digest) = Self.parse(name) else { return }
        switch kind {
        case .song: songs[digest] = digest
        case .album: albums.insert(digest)
        case .artist: artists.insert(digest)
        }
    }

    fileprivate func answer(for name: String) -> Answer {
        guard let (kind, digest) = Self.parse(name) else { return .refused }
        switch kind {
        case .song:
            guard let displayed = songs[digest] else { return .refused }
            return displayed == digest ? .admitted : .admittedWith(displayed)
        case .album: return albums.contains(digest) ? .admitted : .refused
        case .artist: return artists.contains(digest) ? .admitted : .refused
        }
    }

    /// Only the TV installs covers under embedded, sidecar and scraped
    /// references. Elsewhere a readable reference would stop the original being
    /// read again and leave the TV-sized transport image in its place.
    private static func chosenReference(of song: Song) -> String? {
        #if os(tvOS)
        guard let reference = song.coverArtFileName,
              let origin = StoredArtworkOrigin.resolve(reference), origin != .selected else { return nil }
        return reference
        #else
        return nil
        #endif
    }

    private static func parse(_ name: String) -> (Kind, Digest)? {
        guard name.hasSuffix(".jpg") else { return nil }
        let stem = name.dropLast(4)
        if stem.hasPrefix("album/") { return Digest(spelledBy: stem.dropFirst(6)).map { (.album, $0) } }
        if stem.hasPrefix("artist/") { return Digest(spelledBy: stem.dropFirst(7)).map { (.artist, $0) } }
        return Digest(spelledBy: stem).map { (.song, $0) }
    }
}

#if DEBUG
enum PortableSnapshotPreparationTesting {
    /// 测试:每解出一页歌调一次(第几遍、到这一页为止解出的首数)。取消任务、量内存都在这里插。
    nonisolated(unsafe) static var pageDidDecode: (@Sendable (_ pass: Int, _ songsDecoded: Int) -> Void)?
}
#endif
