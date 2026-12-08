import Foundation
import PrimuseKit

/// 有声书的简介，点书封时现场找（`SpokenWordBookIntroSheet`）：
/// 1. 书所在的本机文件夹里的简介文件（`SpokenWordBookIntroText.sidecarFileNames`）；只看本机文件夹，网盘和服务器不去列目录。
/// 2. m4b / m4a 文件里的 `ldes` / `desc`：本机文件、已缓存的直接读，其余只按段读标签区，不下载整本。
/// 3. 扫描时存下的各章注释（`SpokenWordBookIntroText.fromChapterComments`）。
/// 找到的（包括没找到）按书记在内存里，这次运行里再点同一本不再读文件；只记最近几本。
@MainActor
enum SpokenWordBookIntroLoader {
    private struct Remembered {
        let bookID: String
        let intro: String?
    }

    private static var recent: [Remembered] = []
    private static let recentLimit = 16
    private static let isoFormats: Set<AudioFormat> = [.m4a, .mp4, .alac, .m4v, .mov]

    /// 这次运行里找过的结果；没找过返回 nil，找过但没有简介返回 `.some(nil)`。
    static func remembered(bookID: String) -> String?? {
        recent.first { $0.bookID == bookID }.map(\.intro)
    }

    /// `songs` 是这本书的章节，按书里的先后；简介文件和内嵌简介只看第一章。
    static func load(bookID: String, songs: [Song]) async -> String? {
        if let known = remembered(bookID: bookID) { return known }
        let intro = await find(songs: songs)
        guard !Task.isCancelled else { return intro }
        recent.removeAll { $0.bookID == bookID }
        recent.append(Remembered(bookID: bookID, intro: intro))
        if recent.count > recentLimit { recent.removeFirst(recent.count - recentLimit) }
        return intro
    }

    private static func find(songs: [Song]) async -> String? {
        let fromComments = SpokenWordBookIntroText.fromChapterComments(
            songs.prefix(SpokenWordBookIntroText.maximumChapterComments).map(\.comment)
        )
        guard let first = songs.first else { return fromComments }
        let sourceManager = AppServices.shared.sourceManager
        let localURL = await sourceManager.directLocalFileURL(for: first)
        if let localURL, let text = await detached({ sidecarIntro(nextTo: localURL) }) { return text }
        guard isoFormats.contains(first.fileFormat), !first.isStreamDescriptor, !Task.isCancelled else { return fromComments }
        do {
            if let embedded = try await embeddedDescription(of: first, localURL: localURL, sourceManager: sourceManager) {
                return embedded
            }
        } catch {
            // 读不出来（断网、源离线）不算没有简介：用注释顶上，下次打开再读。
            plog("SpokenWordBookIntroLoader: embedded description read failed: \(error.localizedDescription)")
        }
        return fromComments
    }

    /// 书所在文件夹里的简介文件；在 CD1、Disc 2 这类分碟文件夹里时也看上一层。
    private nonisolated static func sidecarIntro(nextTo audioURL: URL) -> String? {
        let folder = audioURL.deletingLastPathComponent()
        var folders = [folder]
        if DiscFolderPolicy.isDiscFolderName(folder.lastPathComponent) { folders.append(folder.deletingLastPathComponent()) }
        for directory in folders {
            for name in SpokenWordBookIntroText.sidecarFileNames {
                let url = directory.appendingPathComponent(name)
                guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
                      size <= SpokenWordBookIntroText.maximumSidecarBytes,
                      let data = try? Data(contentsOf: url),
                      let text = SpokenWordBookIntroText.sidecarText(data, fileName: name) else { continue }
                return text
            }
        }
        return nil
    }

    private static func embeddedDescription(
        of song: Song, localURL: URL?, sourceManager: SourceManager
    ) async throws -> String? {
        var fileURL = localURL
        if fileURL == nil { fileURL = await sourceManager.cachedURLForBackgroundRead(for: song) }
        if let fileURL {
            return await detached {
                guard let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe) else { return nil }
                return EmbeddedTagMetadataParser.isoBookDescription(head: data).flatMap(SpokenWordBookIntroText.cleaned)
            }
        }
        guard song.fileSize > 0 else { return nil }
        let reader = try await sourceManager.metadataRangeReader(for: song)
        let fetch: @Sendable (Int64, Int64) async throws -> Data = { offset, length in
            try await SpeculativeRangeRead.withBoundedResponses(requestedLength: length) {
                try await reader.fetch(offset: offset, length: length, intent: .bulkBounded)
            }
        }
        let head = try await fetch(0, min(Int64(RemoteMetadataReadPolicy.initialHeadByteCount), song.fileSize))
        guard let tags = try await ISOBaseMediaRangeReader.read(head: head, fileSize: song.fileSize, fetch: fetch) else {
            return nil
        }
        return await detached {
            EmbeddedTagMetadataParser.isoBookDescription(head: tags).flatMap(SpokenWordBookIntroText.cleaned)
        }
    }

    private static func detached(_ work: @escaping @Sendable () -> String?) async -> String? {
        await Task.detached(priority: .userInitiated, operation: work).value
    }
}
