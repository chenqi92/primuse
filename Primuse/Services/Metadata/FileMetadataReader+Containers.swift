import Foundation
import PrimuseKit

extension FileMetadataReader {
    /// Containers whose tags only FFmpeg's demuxer reads here: TagLib in this
    /// SFB build has no Matroska, RealMedia, Wave64 or RF64 support. MPEG
    /// Layer I/II is included for its technical properties.
    private static let ffmpegContainerTagExtensions: Set<String> = [
        "av3a", "mka", "webm", "weba", "ra", "w64", "rf64", "bw64", "mp2", "mpa", "mp1", "m2a",
    ]

    static func applyFFmpegContainerFallback(
        to metadata: inout Metadata,
        url: URL,
        fileExtension: String
    ) async {
        // The Apple TV target shares this reader but not the bounded FFmpeg
        // worker, so there these containers keep file-name titles. The genre
        // of a music video still comes out of the Matroska tags directly.
        #if os(tvOS)
        guard metadata.genre == nil, let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), (try? handle.seek(toOffset: 0)) != nil,
              let head = try? handle.read(upToCount: 64 * 1024) else { return }
        metadata.genre = await matroskaGenre(
            fileExtension: fileExtension, head: head, fileSize: Int64(clamping: size)
        ) { offset, length in
            try handle.seek(toOffset: UInt64(offset))
            return try handle.read(upToCount: Int(length)) ?? Data()
        }
        #else
        guard ffmpegContainerTagExtensions.contains(fileExtension)
                || ffmpegContainerTagExtensions.contains(url.pathExtension.lowercased()),
              let container = try? await FFmpegAudioDecoder().containerMetadata(for: url)
        else { return }
        if let parsed = EmbeddedTagMetadataParser.parseContainerTags(
            container.tags,
            coverArtData: container.coverArtData
        ) {
            apply(parsed, to: &metadata, preferringIncomingLyricOrder: false)
        }
        var technical = Metadata()
        if container.info.duration.isFinite, container.info.duration > 0 {
            technical.duration = container.info.duration
        }
        technical.bitDepth = container.info.bitDepth
        technical.applyAudioProperties(
            sampleRate: container.info.sampleRate,
            bitRateKbps: container.info.bitRate.map(Double.init)
        )
        metadata.fillMissing(from: technical)
        #endif
    }

    /// 有界读取里 MKV、WebM 的流派:首段认不出它的标签(标签常在画面之后),按偏移只取那一小段,不整个下载。
    /// 读不到(没写、服务器不认 Range)时为 nil。
    static func matroskaGenre(
        fileExtension: String, head: Data, fileSize: Int64, fetch: @escaping (Int64, Int64) async throws -> Data
    ) async -> String? {
        guard ["mka", "mkv", "webm", "weba"].contains(fileExtension), fileSize > 0,
              let genre = try? await EmbeddedTagMetadataParser.matroskaGenre(head: head, fileSize: fileSize, fetch: fetch) else { return nil }
        return MediaMetadataTextRepair.repaired(genre)
    }

    /// 首段装不下的标签(大封面、填充块挡在歌词前面的 MP3、FLAC):只把带标签的那几块取回来。
    static func tagsBeyondHead(
        fileExtension: String, head: Data, fileSize: Int64, fetch: @escaping (Int64, Int64) async throws -> Data
    ) async -> Data? {
        switch fileExtension {
        case "mp3", "mp2", "mp1": try? await id3LyricsBeyondHead(head, fileSize: fileSize, fetch: fetch)
        case "flac": try? await flacTagsBeyondHead(head, fileSize: fileSize, fetch: fetch)
        default: nil
        }
    }
}
