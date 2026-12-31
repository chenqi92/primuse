import Foundation
import PrimuseKit

// MARK: - 整份文件在手时读标签

extension MetadataBackfillService {
    nonisolated static func loadCompleteFileMetadata(for song: Song, request: TagReadRequest) async throws -> MetadataService.SongMetadata {
        let startedAt = Date()
        let url = try await request.sourceManager.resolveFullDownloadSourceURL(for: song)
        // 只为读这一次标签整首下载的那份读完就删。留在连接器缓存里既不计入
        // 音频缓存上限也不参与淘汰, 批量重读一个缺封面的源能悄悄占掉几个 GB。
        defer { SourceManager.discardOneOffSourceDownload(url, sourceID: song.sourceID, downloadedSince: startedAt) }
        guard url.isFileURL else {
            throw SourceError.connectionFailed("Complete metadata read did not resolve a local file")
        }
        let fallbackTitle = MediaMetadataTextRepair.fileNameTitle(from: song.filePath)
        var metadata = await request.metadataService.loadMetadata(
            for: url, cacheKey: song.id, allowOnlineFetch: false, fallbackTitle: fallbackTitle,
            storesLyrics: Self.cachesEmbeddedLyrics(for: song)
        )
        let tagExtension = url.pathExtension.isEmpty ? song.fileFormat.rawValue : url.pathExtension
        if !song.isCueTrack, metadata.detectedFileSignature != .flac,
           let slices = await BoundedLocalTagSliceReader.readSlices(from: url, fileExtension: tagExtension) {
            applyExtendedTags(head: slices.head, tail: slices.tail, ext: tagExtension, to: &metadata)
        }
        await Self.storeEmbeddedFallbackLyrics(from: metadata, for: song)
        if song.fileFormat.requiresFFmpeg || metadata.duration <= 0,
           let info = try? await FFmpegAudioDecoder().fileInfo(for: url) {
            if metadata.duration <= 0 { metadata.duration = info.duration }
            if (metadata.sampleRate ?? 0) <= 0 { metadata.sampleRate = info.sampleRate.finiteInt() }
            if (metadata.bitRate ?? 0) <= 0 { metadata.bitRate = info.bitRate }
            if (metadata.bitDepth ?? 0) <= 0 { metadata.bitDepth = info.bitDepth }
            metadata.hasTechnicalProperties = metadata.hasTechnicalProperties
                || info.duration > 0 || info.sampleRate > 0 || (info.bitRate ?? 0) > 0 || (info.bitDepth ?? 0) > 0
        }
        metadata.hasCompleteFileAccess = true
        return metadata
    }

    nonisolated static func applyExtendedTags(head: Data, tail: Data?, ext: String, to metadata: inout MetadataService.SongMetadata) {
        guard let parsed = EmbeddedTagMetadataParser.parse(head: head, tail: tail, fileExtension: ext),
              parsed.comment != nil || parsed.mood != nil || parsed.language != nil
              || parsed.composer != nil || parsed.lyricist != nil || parsed.bpm != nil else { return }
        var content = metadata.contentMetadata ?? SongContentMetadata()
        content.comment = content.comment ?? parsed.comment
        content.mood = content.mood ?? parsed.mood
        content.language = content.language ?? parsed.language
        content.composer = content.composer ?? parsed.composer
        content.lyricist = content.lyricist ?? parsed.lyricist
        content.bpm = content.bpm ?? parsed.bpm
        metadata.contentMetadata = content
        metadata.hasEmbeddedDescriptiveMetadata = true
    }

    nonisolated static func metadataLooksMissing(_ m: MetadataService.SongMetadata) -> Bool {
        // Duration is the load-bearing field — without it the player
        // can't draw a progress bar and SFB streaming may decide the
        // song is shorter than it actually is. We treat duration alone
        // as the signal for "head fetch was insufficient, try tail".
        //
        // Why ignore artist/album: M4A/MP4/M4B commonly put `udta`
        // (artist/album tags) in the head but `moov` (which carries
        // duration via `mvhd`/`mdhd`) at the tail. The old rule only
        // fired tail-fetch when ALL of artist/album/duration were
        // missing — so these files passed with duration=0 and got
        // marked failed downstream. Failing on missing duration alone
        // costs one extra Range request for the small minority of
        // files that don't expose duration in head, and recovers the
        // common case where tail has it.
        !m.duration.isFinite || m.duration <= 0
    }
}
