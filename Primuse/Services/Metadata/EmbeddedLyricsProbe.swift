import Foundation
import PrimuseKit

/// 源里没读到歌词文件时用的内嵌歌词：先用读标签时存下的副本；副本不在，就按歌词来源页
/// 那条路当场读一次音频文件里的歌词标签（`LyricsDocumentCatalog.embeddedMetadata`），
/// 读到的存成副本，以后直接用。为什么要读、什么时候不读，见 `EmbeddedLyricsProbePolicy`。
///
/// 读取的量：本地源与已缓存的整首读本机文件的标签；其余只按段读标签区（开头 256 KB，
/// 再按标签头声明的长度补读，FLAC 只读 STREAMINFO 和注释块、跳过图片块），不下载整首。
/// 每首歌、每个文件版本最多读一次：没有就记下，文件不变、读取器不升级就不再读。
@MainActor
enum EmbeddedLyricsProbe {
    /// 同一首歌同时只读一次。只放此刻正在读的那几首（播放页、桌面歌词同时要同一首时会撞上），
    /// 读完就移除，不随曲库变大。
    private static var readsInFlight: [String: Task<[LyricLine]?, Never>] = [:]
    /// 播放开始时已经在读这首歌的标签，就等它读完再看存下了什么，不另读一遍文件。
    private static let tagReadWait: Duration = .seconds(20)

    static func fallback(for song: Song) async -> [LyricLine]? {
        let services = AppServices.shared
        return await fallback(
            for: song,
            sourceManager: services.sourceManager,
            sourceType: services.sourcesStore.source(id: song.sourceID)?.type,
            backfill: services.metadataBackfill
        )
    }

    static func fallback(
        for song: Song,
        sourceManager: SourceManager,
        sourceType: MusicSourceType?,
        backfill: MetadataBackfillService?
    ) async -> [LyricLine]? {
        let store = MetadataAssetStore.shared
        if let stored = await store.embeddedFallbackLyrics(forSongID: song.id) { return stored }
        guard EmbeddedLyricsProbePolicy.readsFile(for: song, sourceType: sourceType),
              await !store.hasUserClearedLyrics(forSongID: song.id),
              !Task.isCancelled else { return nil }
        // 歌词来源页列过一次，只记下了文件里的几份原文：按偏好挑一份，不必再读文件。
        if let alternatives = await store.embeddedLyricsAlternatives(forSongID: song.id),
           let preferred = await store.preferredVariant(in: alternatives) {
            return preferred
        }
        if let backfill, backfill.isRereadingTags(songID: song.id) {
            let deadline = ContinuousClock.now + tagReadWait
            while backfill.isRereadingTags(songID: song.id), ContinuousClock.now < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard !Task.isCancelled else { return nil }
            if let cached = await store.cachedLyrics(forSongID: song.id) { return cached }
            return await store.embeddedFallbackLyrics(forSongID: song.id)
        }
        if let running = readsInFlight[song.id] { return await running.value }
        let task = Task { await read(song, sourceManager: sourceManager) }
        readsInFlight[song.id] = task
        let lines = await task.value
        readsInFlight[song.id] = nil
        return lines
    }

    private static func read(_ song: Song, sourceManager: SourceManager) async -> [LyricLine]? {
        let store = MetadataAssetStore.shared
        let record = EmbeddedLyricsProbePolicy.recordURL(
            in: store.lyricsDirectoryURL,
            cacheFileName: store.expectedLyricsFileName(for: song.id)
        )
        let knownMiss = await Task.detached(priority: .utility) {
            EmbeddedLyricsProbePolicy.hasRecordedMiss(at: record, for: song)
        }.value
        guard !knownMiss else { return nil }
        let started = Date()
        let metadata: FileMetadataReader.Metadata
        do {
            metadata = try await LyricsDocumentCatalog.embeddedMetadata(
                for: song, archiveBytes: nil, sourceManager: sourceManager
            )
        } catch {
            // 读不出来（断网、源离线）不算没有，下次放这首歌再读。
            plog("EmbeddedLyricsProbe: '\(song.title)' read failed: \(error.localizedDescription)")
            return nil
        }
        let lines = await Task.detached(priority: .userInitiated) {
            FileMetadataReader.parsedEmbeddedLyrics(from: metadata)
        }.value
        let elapsed = Int(Date().timeIntervalSince(started) * 1000)
        guard let lines, !lines.isEmpty else {
            await Task.detached(priority: .utility) {
                EmbeddedLyricsProbePolicy.recordMiss(at: record, for: song)
            }.value
            plog("EmbeddedLyricsProbe: '\(song.title)' none in file (\(elapsed)ms)")
            return nil
        }
        await store.storeEmbeddedFallbackLyrics(lines, forSongID: song.id)
        if let alternatives = metadata.embeddedLyricsAlternatives {
            await store.storeEmbeddedLyricsAlternatives(alternatives, forSongID: song.id)
        }
        // 存不下（解码坏了）或这一版被听的人藏起来了：同样记下，不每次都读。
        let stored = await store.embeddedFallbackLyrics(forSongID: song.id)
        await Task.detached(priority: .utility) {
            if stored == nil {
                EmbeddedLyricsProbePolicy.recordMiss(at: record, for: song)
            } else {
                EmbeddedLyricsProbePolicy.forgetMiss(at: record)
            }
        }.value
        plog("EmbeddedLyricsProbe: '\(song.title)' found \(lines.count) lines, usable=\(stored != nil) (\(elapsed)ms)")
        return stored
    }
}
