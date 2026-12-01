#if os(tvOS)
import Foundation
import PrimuseKit

/// 流派墙要的全部内容:流派列表,和每个流派最多三首预览歌曲(与列表一起在同一个任务里取好)。
struct TVGenreShelf {
    let genres: [LibraryGenre]
    let previews: [String: [TVSong]]
}

/// 上一次取到的流派墙。资料库页每次换页都重建,流派页拿它先显示上一次的内容,新答案落地再换;
/// 读失败(目录暂时答不了)保持上一次,不当成「没有流派」。
@MainActor
final class TVGenreShelfCache {
    static let shared = TVGenreShelfCache()

    private(set) var last: TVGenreShelf?

    init(last: TVGenreShelf? = nil) { self.last = last }

    func contains(genreID: String) -> Bool {
        last?.genres.contains { $0.id == genreID } == true
    }

    /// 读流派、取预览歌曲。页面消失(任务取消)或读失败时 `last` 不动。
    /// 返回这次有没有读成:没读成(目录此刻答不了)由页面过一会儿再问,不能停在进度条上。
    @discardableResult
    func refresh(
        load: () async throws -> [LibraryGenre],
        preview: (String) -> TVSong?,
        logsFailure: Bool = true
    ) async -> Bool {
        #if DEBUG
        let startedAt = ProcessInfo.processInfo.systemUptime
        #endif
        let genres: [LibraryGenre]
        do {
            genres = try await load()
        } catch {
            if logsFailure { plog("TV genres load failed, keeping the last answer (\(error))") }
            return false
        }
        var previews: [String: [TVSong]] = [:]
        for (index, genre) in genres.enumerated() {
            if index % 40 == 39 {
                await Task.yield()
            }
            guard !Task.isCancelled else { return false }
            previews[genre.id] = genre.representativeSongIDs.prefix(3).compactMap(preview)
        }
        guard !Task.isCancelled else { return false }
        last = TVGenreShelf(genres: genres, previews: previews)
        #if DEBUG
        plog("TV tv.genres.load genres=\(genres.count) ms=\(Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000))")
        #endif
        return true
    }
}
#endif
