#if os(tvOS)
import Foundation
import PrimuseKit

/// 电视上源里没读到歌词文件时用的内嵌歌词：先用富集时存下的副本；副本不在就当场读一次文件里的
/// 歌词标签，读到的存成副本。副本会缺：电视的歌词目录在 Caches，系统空间紧时会清；富集只读
/// 文件开头一段，标签声明在后面的歌词（文件尾 ID3、靠后的 FLAC 注释块等）读不到。
/// 什么时候读、「没有」记多久，和手机端 `EmbeddedLyricsProbe` 一样，见 `EmbeddedLyricsProbePolicy`。
///
/// 读取的量：电视本机收下的文件读本机标签；其余用 `FileMetadataReader.readLyricTags` 按段读标签区
/// （开头 256 KB，再按标签头声明的长度补读），不下载整首。
@MainActor
enum TVEmbeddedLyricsProbe {
    /// 同一首歌同时只读一次；只放此刻正在读的那几首，读完就移除，不随曲库变大。
    private static var readsInFlight: [String: Task<[LyricLine]?, Never>] = [:]

    static func fallback(for song: Song, store: TVStore) async -> [LyricLine]? {
        let assets = MetadataAssetStore.shared
        if let stored = await assets.embeddedFallbackLyrics(forSongID: song.id) { return stored }
        guard let source = store.sourcesStore.source(id: song.sourceID),
              EmbeddedLyricsProbePolicy.readsFile(for: song, sourceType: source.type),
              await !assets.hasUserClearedLyrics(forSongID: song.id),
              !Task.isCancelled else { return nil }
        if let running = readsInFlight[song.id] { return await running.value }
        let credential = TVCredentialStore.credential(for: source, bundle: store.credentialBundle)
        let task = Task { await read(song, source: source, credential: credential) }
        readsInFlight[song.id] = task
        let lines = await task.value
        readsInFlight[song.id] = nil
        return lines
    }

    private static func read(_ song: Song, source: MusicSource, credential: SourceCredential) async -> [LyricLine]? {
        let assets = MetadataAssetStore.shared
        let record = EmbeddedLyricsProbePolicy.recordURL(
            in: assets.lyricsDirectoryURL,
            cacheFileName: assets.expectedLyricsFileName(for: song.id)
        )
        let knownMiss = await Task.detached(priority: .utility) {
            EmbeddedLyricsProbePolicy.hasRecordedMiss(at: record, for: song)
        }.value
        guard !knownMiss else { return nil }
        let started = Date()
        let metadata: FileMetadataReader.Metadata
        do {
            metadata = try await readLyricTags(of: song, source: source, credential: credential)
        } catch {
            // 读不出来（断网、源离线）不算没有，下次放这首歌再读。
            plog("TVEmbeddedLyricsProbe: '\(song.title)' read failed: \(error.localizedDescription)")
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
            plog("TVEmbeddedLyricsProbe: '\(song.title)' none in file (\(elapsed)ms)")
            return nil
        }
        await assets.storeEmbeddedFallbackLyrics(lines, forSongID: song.id)
        if let alternatives = metadata.embeddedLyricsAlternatives {
            await assets.storeEmbeddedLyricsAlternatives(alternatives, forSongID: song.id)
        }
        // 存不下（解码坏了）或这一版被藏起来了：同样记下，不每次都读。
        let stored = await assets.embeddedFallbackLyrics(forSongID: song.id)
        await Task.detached(priority: .utility) {
            if stored == nil {
                EmbeddedLyricsProbePolicy.recordMiss(at: record, for: song)
            } else {
                EmbeddedLyricsProbePolicy.forgetMiss(at: record)
            }
        }.value
        plog("TVEmbeddedLyricsProbe: '\(song.title)' found \(lines.count) lines, usable=\(stored != nil) (\(elapsed)ms)")
        return stored
    }

    nonisolated private static func readLyricTags(
        of song: Song,
        source: MusicSource,
        credential: SourceCredential
    ) async throws -> FileMetadataReader.Metadata {
        let pool = TVMetadataReaderPool(source: source, credential: credential)
        do {
            let metadata: FileMetadataReader.Metadata
            if let url = await pool.localURL(path: song.filePath) {
                metadata = await FileMetadataReader.read(from: url)
            } else {
                let reader = try await pool.originalMediaReader(for: song)
                var size = song.fileSize
                if size <= 0 { size = try await reader.contentLength() }
                metadata = try await FileMetadataReader.readLyricTags(
                    fileSize: size,
                    fileExtension: song.fileFormat.rawValue,
                    head: nil,
                    fetch: { offset, length in try await reader.read(offset: offset, length: length) }
                )
            }
            await pool.closeAll()
            return metadata
        } catch {
            await pool.closeAll()
            throw error
        }
    }
}
#endif
