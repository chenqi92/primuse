import Foundation
import PrimuseKit
import SwiftUI

/// 本地搜索的兜底:持久索引不可用,或歌词索引还没建完时,要逐首看歌。
///
/// 目录路径下内存里没有整份歌曲,以前这里拿到的是一份永远为空的快照,兜底就成了「没有匹配」。
/// 现在给了 `reader` 就流式走目录:每批至多 `LibraryScale.maxMaterializedRows` 首,逐批交给
/// `LibrarySearchWorker.compute`,只留名次靠前的 `songLimit` 条,内存里不会有整库。
/// 读目录失败返回 nil(「没能搜」),调用方不能当成「没有匹配」。
enum LibrarySearchCatalogFallback {
    static func compute(
        query: String,
        songs: [Song],
        reader: LibraryCatalogReader?,
        scope: LibrarySongScope = .visibleMusic,
        albums: [Album],
        cache: LibrarySearchCache,
        sourceTypes: [String: MusicSourceType] = [:],
        includeMetadata: Bool = true,
        includeLyrics: Bool = true,
        matchKinds: Set<LibrarySearchMatchKind> = LibrarySearchMatchKind.all,
        songLimit: Int = 120,
        albumLimit: Int = 10,
        batchSize: Int = LibraryScale.maxMaterializedRows,
        emptyMeansUnreadable: Bool = false
    ) async -> LibrarySearchOutput? {
        guard let reader else {
            // 没有目录读接口、手里也没有歌:快照只会按 id 回查(搜索索引用),逐首兜底拿不到歌,是「没能搜」。
            if emptyMeansUnreadable, songs.isEmpty { return nil }
            return LibrarySearchWorker.compute(
                query: query, songs: songs, albums: albums, cache: cache, sourceTypes: sourceTypes,
                includeMetadata: includeMetadata, includeLyrics: includeLyrics, matchKinds: matchKinds,
                songLimit: songLimit, albumLimit: albumLimit
            )
        }
        let size = max(1, min(batchSize, LibraryScale.maxMaterializedRows))
        do {
            return try await reader.readCancellable { catalog, cancellation in
                var merged: [LibrarySearchResult] = []
                var albumResults: [Album] = []
                var runningCache = cache
                var batch: [Song] = []
                batch.reserveCapacity(size)
                var isFirst = true

                func flush() {
                    guard !batch.isEmpty || isFirst else { return }
                    let output = LibrarySearchWorker.compute(
                        query: query, songs: batch, albums: isFirst ? albums : [], cache: runningCache,
                        sourceTypes: sourceTypes, includeMetadata: includeMetadata, includeLyrics: includeLyrics,
                        matchKinds: matchKinds, songLimit: songLimit, albumLimit: isFirst ? albumLimit : 0
                    )
                    runningCache = output.cache
                    if isFirst { albumResults = output.albumResults }
                    isFirst = false
                    merged = rankedTop(merged + output.songResults, limit: songLimit)
                    batch.removeAll(keepingCapacity: true)
                }

                try catalog.forEachSong(scope) { _, song in
                    batch.append(song)
                    if batch.count >= size {
                        flush()
                        if cancellation.isCancelled { return false }
                    }
                    return true
                }
                try cancellation.check()
                flush()
                return LibrarySearchOutput(songResults: merged, albumResults: albumResults, cache: runningCache)
            }
        } catch {
            if !(error is CancellationError) { plog("🔎 Catalog fallback search failed: \(error.localizedDescription)") }
            return nil
        }
    }

    /// 与 `LibrarySearchWorker.compute` 同一个名次:分高在前,同分按标题;再同按到达的先后。
    static func rankedTop(_ results: [LibrarySearchResult], limit: Int) -> [LibrarySearchResult] {
        let ordered = results.enumerated().sorted { lhs, rhs in
            if lhs.element.score != rhs.element.score { return lhs.element.score > rhs.element.score }
            let titles = lhs.element.song.title.localizedCaseInsensitiveCompare(rhs.element.song.title)
            return titles == .orderedSame ? lhs.offset < rhs.offset : titles == .orderedAscending
        }
        return ordered.prefix(max(0, limit)).map(\.element)
    }

    /// 本地搜索没能读曲库:记一行日志,返回要标成「没能搜」的那个词;被取消的搜索不算失败(nil)。
    static func failed(_ query: String, _ what: String, _ error: Error?) -> String? {
        guard !Task.isCancelled else { return nil }
        plog("🔎 Catalog \(what) failed: \(error?.localizedDescription ?? "no result")")
        return query
    }
}

/// 搜索没有结果时的页面:读曲库失败说「没能搜」并给重试,不说「没有匹配」。
struct SearchNoMatchesView: View {
    let text: String
    let failed: Bool
    var canEnableServerSearch = false
    var enableServerSearch: (() -> Void)? = nil
    let retry: () -> Void

    var body: some View {
        if failed {
            LibraryReadFailedView(retry: retry)
        } else if canEnableServerSearch, let enableServerSearch {
            VStack(spacing: 8) {
                ContentUnavailableView.search(text: text)
                    .frame(maxHeight: 220)
                Button(action: enableServerSearch) {
                    Label("search_enable_server_search", systemImage: "server.rack")
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView.search(text: text)
        }
    }
}
