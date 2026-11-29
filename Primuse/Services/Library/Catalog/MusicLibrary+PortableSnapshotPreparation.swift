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
}

#if DEBUG
enum PortableSnapshotPreparationTesting {
    /// 测试:每解出一页歌调一次(第几遍、到这一页为止解出的首数)。取消任务、量内存都在这里插。
    nonisolated(unsafe) static var pageDidDecode: (@Sendable (_ pass: Int, _ songsDecoded: Int) -> Void)?
}
#endif
