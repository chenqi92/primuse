import CryptoKit
import Foundation
import PrimuseKit

/// iCloud / Apple TV 传输随快照带的封面(有上限、按内容去重),拆成能一页一页喂的几步(DL4)。
///
/// 结果与 DL4 之前的 `collectPortableArtwork(songs:…)`(调试构建里留着 `collectPortableArtworkReference`)相同:
/// 1. `includeUploadedCovers`,然后对留下的每首歌按顺序 `includeSelectedCover`、`noteArtists`:用户上传的封面
///    (新的在前)与歌自己选的封面先占预算;
/// 2. 第一步全部做完之后,留下的歌再按同一顺序 `includeCachedCovers`:专辑封面、歌自己的封面(缓存的、内嵌的、旧引用);
/// 3. `includeArtistCovers`:艺人封面,按缓存文件名排序。
/// 每一步的判断、预算的扣法与以前逐行相同;以前整库的歌要先解码成一个数组,艺人要对整库调一次专辑与艺人分组,
/// 现在只留随艺人数增长的艺人表(`ArtistThumbnailAccumulator`)。查文件、转封面时产生的自动释放对象就地放掉:
/// 以前它们攒在协作线程上,整理返回之后才陆续释放。
final class PortableArtworkCollector {
    private let assetStore: MetadataAssetStore
    private let maximumRawBytes: Int
    private let maximumEncodedBytes: Int
    private var usedBytes = 0
    private var usedEncodedBytes = 0
    private var assets: [String: Data] = [:]
    private var cachedAssets: [String: Data] = [:]
    private var references: [String: String] = [:]
    // crash-pattern: allow song-id-collection-property 内嵌封面有内容哈希的歌才进这张表,它本身就是传输快照(上限 60 MiB)里的一个键
    private var coverContentSongIDs: [String: [String]] = [:]
    private var preparedContent: [String: String] = [:]
    private var attemptedContent = Set<String>()
    private var visitedFiles = PortableCoverFileNameSet()
    private var artworkBudgetExhausted = false
    /// 任一步因为封面或引用的预算上限跳过过至少一项(DL8:小状态变长变短几百字节时,只要没撞过预算墙且当前用量仍放得下,
    /// 之前每一页的收留结论就与按新预算重跑一模一样)。
    private var hitBudgetLimit = false
    private var artists: LibraryGroupingReference.ArtistThumbnailAccumulator
    /// DL7:true(DL4 的做法)时第二遍每首歌之间、转封面的等待里都看取消,取消就整遍作废。自动上传按检查点整理时
    /// 设成 false:由整理在页与页之间看,一页之内做完 —— 停在页中间存不下检查点(「试过」的封面会记下却没收进来,
    /// 接着做就与一口气做完的不一样了)。
    var stopsWhenCancelled = true

    init(assetStore: MetadataAssetStore, maximumRawBytes: Int, maximumEncodedBytes: Int) {
        self.assetStore = assetStore
        self.maximumRawBytes = maximumRawBytes
        self.maximumEncodedBytes = maximumEncodedBytes
        artists = .init(
            configuration: ArtistNameConfiguration.load(from: .standard),
            unknownArtist: String(localized: "unknown_artist")
        )
    }

    /// 艺人名字怎么拆、未知艺人叫什么(检查点要与接着做时的一样,不一样就从头整理)。
    var artistConfiguration: ArtistNameConfiguration { artists.configuration }
    var unknownArtistName: String { artists.unknownArtist }
    var currentUsedEncodedBytes: Int { usedEncodedBytes }
    var didHitBudgetLimit: Bool { hitBudgetLimit || artworkBudgetExhausted }

    /// 收到一半时的全部状态(DL7 的检查点;封面字节由检查点写进文件,读回来是映射的)。
    struct Checkpoint {
        var usedBytes: Int
        var usedEncodedBytes: Int
        var artworkBudgetExhausted: Bool
        var hitBudgetLimit: Bool
        var assets: [String: Data]
        var cachedAssets: [String: Data]
        var references: [String: String]
        // crash-pattern: allow song-id-collection-property 与收集器里的同一张表(传输快照里的一个键,上限 60 MiB),检查点原样存取
        var coverContentSongIDs: [String: [String]]
        var preparedContent: [String: String]
        var attemptedContent: Set<String>
        var visitedFiles: PortableCoverFileNameSet
        var artists: LibraryGroupingReference.ArtistThumbnailAccumulator.Checkpoint
    }

    var checkpoint: Checkpoint {
        Checkpoint(
            usedBytes: usedBytes, usedEncodedBytes: usedEncodedBytes, artworkBudgetExhausted: artworkBudgetExhausted,
            hitBudgetLimit: hitBudgetLimit || artworkBudgetExhausted,
            assets: assets, cachedAssets: cachedAssets, references: references, coverContentSongIDs: coverContentSongIDs,
            preparedContent: preparedContent, attemptedContent: attemptedContent, visitedFiles: visitedFiles,
            artists: artists.checkpoint
        )
    }

    /// 从检查点接着收:之后每一步的判断与扣预算都与一口气收下来的相同。
    convenience init(
        assetStore: MetadataAssetStore, maximumRawBytes: Int, maximumEncodedBytes: Int, restoring checkpoint: Checkpoint
    ) {
        self.init(assetStore: assetStore, maximumRawBytes: maximumRawBytes, maximumEncodedBytes: maximumEncodedBytes)
        usedBytes = checkpoint.usedBytes
        usedEncodedBytes = checkpoint.usedEncodedBytes
        artworkBudgetExhausted = checkpoint.artworkBudgetExhausted
        hitBudgetLimit = checkpoint.hitBudgetLimit || checkpoint.artworkBudgetExhausted
        assets = checkpoint.assets
        cachedAssets = checkpoint.cachedAssets
        references = checkpoint.references
        coverContentSongIDs = checkpoint.coverContentSongIDs
        preparedContent = checkpoint.preparedContent
        attemptedContent = checkpoint.attemptedContent
        visitedFiles = checkpoint.visitedFiles
        artists = .init(configuration: artists.configuration, unknownArtist: artists.unknownArtist, restoring: checkpoint.artists)
    }

    var collection: MusicLibrary.PortableArtworkCollection {
        MusicLibrary.PortableArtworkCollection(
            customAssets: assets,
            cachedAssets: cachedAssets,
            references: references,
            rawBytes: usedBytes,
            coverContentSongIDs: coverContentSongIDs
        )
    }

    /// 收下来的封面已经交给快照之后放掉四张表(字节数、预算标记留着):整理收尾之后不会再存检查点或再读它们。
    func releaseCollectedArtwork() {
        assets = [:]
        cachedAssets = [:]
        references = [:]
        coverContentSongIDs = [:]
    }

    /// 第 1 步,在所有歌之前:用户上传的封面,按更新时间从新到旧。
    func includeUploadedCovers(_ artworkOverrides: [LibraryArtworkOverride]?) {
        let uploaded = (artworkOverrides ?? [])
            .filter { $0.mode == .uploaded }
            .sorted { $0.updatedAt > $1.updatedAt }
        for contentID in uploaded.compactMap(\.uploadedContentID) {
            includeCustomCover(contentID)
        }
    }

    /// 第 1 步,留下的歌按顺序:歌自己选的封面。
    func includeSelectedCover(of song: Song) {
        guard let reference = song.coverArtFileName, StoredArtworkOrigin.resolve(reference) == .selected,
              let contentID = StoredArtworkOrigin.contentID(reference) else { return }
        includeCustomCover(contentID)
    }

    /// 第 1 步,留下的歌按顺序:登记它的艺人(第 3 步按艺人 id 与头像引用找艺人封面)。
    func noteArtists(of song: Song) {
        artists.include(song)
    }

    private func includeCustomCover(_ contentID: String) {
        guard assets[contentID] == nil,
              let artworkData = autoreleasepool(invoking: { assetStore.customArtworkData(contentID: contentID) }) else {
            return
        }
        guard usedBytes <= maximumRawBytes - artworkData.count else {
            hitBudgetLimit = true
            return
        }
        let encodedBytes = ((artworkData.count + 2) / 3) * 4 + contentID.utf8.count + 6
        guard encodedBytes <= maximumEncodedBytes - usedEncodedBytes else {
            hitBudgetLimit = true
            return
        }
        assets[contentID] = artworkData
        usedBytes += artworkData.count
        usedEncodedBytes += encodedBytes
    }

    /// 第 2 步,第 1 步做完之后留下的歌再按顺序走一遍。false:任务取消了。
    func includeCachedCovers(of song: Song) async -> Bool {
        // Iterate only retained songs: CloudKit excludes device-local media and
        // must also exclude the ordinary covers belonging solely to that media.
        if stopsWhenCancelled, withUnsafeCurrentTask(body: { $0?.isCancelled ?? false }) { return false }
        if let albumID = song.albumID, !albumID.isEmpty {
            let name = "album/" + assetStore.expectedCoverFileName(for: "album_\(albumID)")
            await includeCachedCover(named: name, as: name)
        }
        if let reference = song.coverArtFileName, StoredArtworkOrigin.resolve(reference) == .selected,
           let contentID = StoredArtworkOrigin.contentID(reference), assets[contentID] != nil {
            return true
        }
        let name = assetStore.expectedCoverFileName(for: song.id)
        let origin = StoredArtworkOrigin.resolve(song.coverArtFileName)
        if origin == .selected, let reference = song.coverArtFileName {
            await includeCachedCover(named: reference, as: name)
            return true
        }
        let mirrorIdentity = autoreleasepool(invoking: { assetStore.coverContentIdentifier(named: name) })
        if let identity = mirrorIdentity, identity.hasPrefix(MusicLibrary.coverContentIdentityPrefix) {
            let key = String(identity.dropFirst(MusicLibrary.coverContentIdentityPrefix.count))
            if PeerScanSeedPolicy.isContentKey(key) {
                coverContentSongIDs[key, default: []].append(song.id)
            }
        }
        // 内嵌、同名图、刮削来的封面:歌记着的是 `<来源>-<原图哈希>.jpg`,接收端只按这个名字显示,不看歌 id 那份镜像。
        // 镜像就是这张图时(名字里的哈希对得上)不用再读引用文件;对不上(镜像被别的写入换过)就改发歌选定的那一张。
        // 选定的那张读不到、或者指到的不是名字里那张原图时,镜像照旧只按自己的名字发,不冒充它。
        if origin != nil, let reference = song.coverArtFileName,
           let originalID = StoredArtworkOrigin.contentID(reference) {
            let chosenIdentity = MusicLibrary.coverContentIdentityPrefix + originalID
            let mirrorIsChosen = mirrorIdentity == chosenIdentity
            let storedIdentity = mirrorIsChosen
                ? mirrorIdentity
                : autoreleasepool(invoking: { assetStore.coverContentIdentifier(named: reference) })
            if storedIdentity == chosenIdentity {
                await includeCachedCover(named: mirrorIsChosen ? name : reference, as: name, identity: chosenIdentity)
                includeChosenReference(reference, originalID: originalID, sharing: name)
                return true
            }
        }
        if let mirrorIdentity {
            await includeCachedCover(named: name, as: name, identity: mirrorIdentity)
        } else if let legacy = song.coverArtFileName, assetStore.isLegacyLocalRef(legacy) {
            await includeCachedCover(named: legacy, as: name)
        }
        return true
    }

    /// 转过的封面哈希变了,接收端认不出它是哪张原图:歌选定的封面引用也指到镜像刚收下的那张传输图上。一张原图一条,
    /// 同专辑共用;只查内存里的引用表,不读文件。原样发出的图哈希就在引用的名字里,接收端自己对得上,不占这一条。
    /// 镜像没收下(预算、转不了)就没有这一条。
    private func includeChosenReference(_ reference: String, originalID: String, sharing mirrorName: String) {
        guard references[reference] == nil, let contentID = references[mirrorName], contentID != originalID else { return }
        let referenceBytes = reference.utf8.count + 64 + 6
        guard referenceBytes <= maximumEncodedBytes - usedEncodedBytes else {
            hitBudgetLimit = true
            return
        }
        references[reference] = contentID
        usedEncodedBytes += referenceBytes
    }

    /// 第 3 步:艺人封面,按缓存文件名排序。false:任务取消了。
    func includeArtistCovers() async -> Bool {
        for name in artistCacheNames().sorted() {
            guard !isStopped else { return false }
            await includeCachedCover(named: name, as: name)
        }
        return !isStopped
    }

    /// 取消算数(`stopsWhenCancelled`)且已经取消了。
    private var isStopped: Bool { stopsWhenCancelled && Task.isCancelled }

    /// 与 `MusicLibrary.portableArtistCacheNames(songs:assetStore:)` 同一套名字:艺人 id,有头像引用时再加 id + 引用。
    private func artistCacheNames() -> Set<String> {
        var names = Set<String>()
        for artist in artists.artists {
            var cacheIDs = [artist.id]
            if let reference = artist.thumbnailPath, !reference.isEmpty {
                cacheIDs.append(artist.id + "\u{1F}" + reference)
            }
            for id in cacheIDs {
                names.insert("artist/" + assetStore.expectedCoverFileName(for: "artist_\(id)"))
            }
        }
        return names
    }

    /// `identity`:调用方刚读过 `sourceName` 的文件头时带进来,不再读第二次。
    private func includeCachedCover(named sourceName: String, as destinationName: String, identity: String? = nil) async {
        guard references[destinationName] == nil,
              visitedFiles.insert(destinationName),
              let cacheIdentity = identity
                ?? autoreleasepool(invoking: { assetStore.coverContentIdentifier(named: sourceName) })
        else { return }
        let sourceID = cacheIdentity.hasPrefix("sha256:") ? cacheIdentity : sourceName + ":" + cacheIdentity
        let referenceBytes = destinationName.utf8.count + 64 + 6
        guard referenceBytes <= maximumEncodedBytes - usedEncodedBytes else {
            hitBudgetLimit = true
            return
        }
        if let contentID = preparedContent[sourceID] {
            references[destinationName] = contentID
            usedEncodedBytes += referenceBytes
            return
        }
        // A cover that cannot fit the remaining budget must not be
        // decoded again for every track on the same album.
        guard !artworkBudgetExhausted else { return }
        guard usedBytes < maximumRawBytes else {
            hitBudgetLimit = true
            return
        }
        guard attemptedContent.insert(sourceID).inserted else { return }
        let startedAt = ContinuousClock.now
        guard let cover = autoreleasepool(invoking: {
            assetStore.preparePortableCover(named: sourceName, contentIdentifier: sourceID)
        }) else { return }
        if cover.requiredProcessing {
            // Cold exports can encounter thousands of distinct covers.
            // Yield between conversions and leave CPU time for playback.
            do {
                try await Task.sleep(for: max(.milliseconds(20), startedAt.duration(to: .now)))
            } catch {
                // 一页之内不停(见 `stopsWhenCancelled`):取消之后不再让出,这一张照样收下。
                if stopsWhenCancelled { return }
            }
        }
        guard !isStopped else { return }
        let image = cover.data
        let contentID = autoreleasepool {
            SHA256.hash(data: image).map { String(format: "%02x", $0) }.joined()
        }
        if cachedAssets[contentID] == nil {
            let encodedBytes = ((image.count + 2) / 3) * 4 + contentID.utf8.count + 6
            guard image.count <= maximumRawBytes - usedBytes,
                  encodedBytes + referenceBytes <= maximumEncodedBytes - usedEncodedBytes else {
                artworkBudgetExhausted = true
                hitBudgetLimit = true
                return
            }
            cachedAssets[contentID] = image
            usedBytes += image.count
            usedEncodedBytes += encodedBytes
        }
        preparedContent[sourceID] = contentID
        references[destinationName] = contentID
        usedEncodedBytes += referenceBytes
    }
}

/// 收封面时走过的缓存文件名(专辑、歌、艺人各一个),一首歌一个,以前存成字符串。这些名字都是
/// `[album/|artist/]<32 位小写十六进制>.jpg`:存成 16 字节加一个前缀标记,与字符串一一对应,
/// 占的内存约为字符串的四分之一;别的写法照旧存字符串。
struct PortableCoverFileNameSet {
    private struct Key: Hashable {
        let kind: UInt8
        let high: UInt64
        let low: UInt64
    }

    private var keys = Set<Key>()
    private var others = Set<String>()

    /// 新名字为 true(与 `Set.insert(_:).inserted` 相同)。
    mutating func insert(_ name: String) -> Bool {
        guard let key = Self.key(name) else { return others.insert(name).inserted }
        return keys.insert(key).inserted
    }

    var count: Int { keys.count + others.count }

    init() {}

    /// 检查点(DL7):16 字节的名字一条 17 字节(前缀标记 + 两段 8 字节,小端)拼在一起;别的写法照旧是字符串。
    var encodedKeys: Data {
        var data = Data(capacity: keys.count * 17)
        for key in keys {
            data.append(key.kind)
            withUnsafeBytes(of: key.high.littleEndian) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: key.low.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    var otherNames: [String] { Array(others) }

    /// 从检查点读回;长度不是 17 的整数倍(不是这里写的)时为 nil。
    init?(encodedKeys data: Data, otherNames: [String]) {
        guard data.count.isMultiple(of: 17) else { return nil }
        keys.reserveCapacity(data.count / 17)
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let high = raw.loadUnaligned(fromByteOffset: offset + 1, as: UInt64.self)
                let low = raw.loadUnaligned(fromByteOffset: offset + 9, as: UInt64.self)
                keys.insert(Key(kind: raw[offset], high: UInt64(littleEndian: high), low: UInt64(littleEndian: low)))
                offset += 17
            }
        }
        others = Set(otherNames)
    }

    private static func key(_ name: String) -> Key? {
        var utf8 = Substring(name).utf8
        let kind: UInt8
        if utf8.starts(with: "album/".utf8) {
            kind = 1
            utf8 = utf8.dropFirst(6)
        } else if utf8.starts(with: "artist/".utf8) {
            kind = 2
            utf8 = utf8.dropFirst(7)
        } else {
            kind = 0
        }
        guard utf8.count == 36, utf8.suffix(4).elementsEqual(".jpg".utf8) else { return nil }
        var high: UInt64 = 0
        var low: UInt64 = 0
        for (offset, byte) in utf8.prefix(32).enumerated() {
            let digit: UInt64
            switch byte {
            case 48...57: digit = UInt64(byte - 48)
            case 97...102: digit = UInt64(byte - 87)
            default: return nil
            }
            if offset < 16 {
                high = high << 4 | digit
            } else {
                low = low << 4 | digit
            }
        }
        return Key(kind: kind, high: high, low: low)
    }
}
