import Foundation
import PrimuseKit

/// 同一个源上、只带 id 的一批歌(搜索到的文件夹、歌单页里挑的歌),不先把整首歌取成数组。
struct ServerPlaylistAppendBatch: Identifiable {
    let id = UUID()
    let sourceID: String
    let ids: [String]

    /// 本地歌单只用 ID。确认写入服务器后才分批核对来源、转换路径,仍一次提交并按原顺序追加。
    nonisolated func serverItems(
        type: MusicSourceType, restored: Set<String>, read: ([String]) throws -> [Song?]
    ) throws -> (items: [String], skipped: Int) {
        var items: [String] = []
        var firstPath: String?
        var skipped = 0
        for start in stride(from: 0, to: ids.count, by: 256) {
            try Task.checkCancellation()
            let page = ids[start..<min(start + 256, ids.count)].filter { !restored.contains($0) }
            if page.isEmpty { continue }
            let songs = try read(page)
            guard songs.count == page.count else { throw LibraryCatalogReaderError.unavailable }
            for song in songs {
                guard let song, song.sourceID == sourceID else { throw LibraryCatalogReaderError.unavailable }
                if firstPath == nil { firstPath = song.filePath }
                if let item = ServerPlaylistWritebackPolicy.songID(fromConnectorPath: song.filePath, sourceType: type) {
                    items.append(item)
                } else {
                    skipped += 1
                }
            }
        }
        if items.isEmpty, let firstPath { throw SourceError.fileNotFound(firstPath) }
        return (items, skipped)
    }
}

/// 加歌时服务器那边写不了,又不是网络或权限的错。
enum ServerPlaylistTargetError: LocalizedError, Equatable {
    /// 音乐源停用、删除、换了账户或地址,或者此刻拿不到连接器。
    case sourceUnavailable

    var errorDescription: String? {
        switch self {
        case .sourceUnavailable: String(localized: "playlist_server_link_source_unavailable")
        }
    }
}

extension ServerPlaylistAppendService {
    /// 把只带 id 的一批歌加进它们所在服务器的歌单。返回对不上服务端曲目、没加进去的首数。
    static func append(
        ids: [String],
        toMirrorPlaylist playlistID: String,
        source: MusicSource,
        library: MusicLibrary,
        sourceManager: SourceManager
    ) async throws -> Int {
        guard source.isEnabled, !source.isDeleted, ServerPlaylistWritebackPolicy.supports(source.type) else {
            throw ServerPlaylistTargetError.sourceUnavailable
        }
        guard let lookup = library.lookupOutsideTheModel else { throw LibraryCatalogReaderError.unavailable }
        let batch = ServerPlaylistAppendBatch(sourceID: source.id, ids: ids)
        var isSending = false
        do {
            return try await append(ids: ids, to: playlistID, source: source, library: library) { restored, serverID in
                let prepared = try await Task.detached(priority: .userInitiated) { [type = source.type] in
                    try batch.serverItems(type: type, restored: restored) { try lookup.songs(ids: $0) }
                }.value
                try Task.checkCancellation()
                isSending = true
                let playlist = try await sourceManager.appendPlaylistItems(prepared.items, to: serverID, source: source)
                return (playlist, prepared.skipped)
            }
        } catch {
            if isSending, (error as? ServerPlaylistAppendError) != .readOnly {
                rereadAfterInterruption(playlistID, source: source, library: library, sourceManager: sourceManager)
            }
            // 源途中停用、换了账户时那边也抛「取消」。调用方没有取消过,照原样抛出去界面会当成用户自己停的,什么都不说。
            if error is CancellationError, !Task.isCancelled { throw ServerPlaylistTargetError.sourceUnavailable }
            throw error
        }
    }

    /// 加完之后把服务器回读的那一份换到歌单页上。平时一眨眼就好,稍等一下:转圈收起时勾已经打上,不会当成没加上再点一次
    /// (那一下就成了移出)。目录正忙着写扫描结果时到点就走:服务器那边已经加上了,歌单随后自己换上。
    static func showAppended(_ refreshed: ServerPlaylist, source: MusicSource, library: MusicLibrary) async {
        let refresh = ServerPlaylistMirror.applyAppendedOffMain(refreshed, source: source, library: library)
        _ = try? await SourceManager.withTimeout(seconds: 1) { await refresh.value }
    }

    /// 一次请求只带一百首,取消或断开时前面几段可能已经写进服务器。加零首就是只读一次明细(各连接器都先读明细,
    /// 没有缺的歌就原样返回),读到就换上,不必等下一轮同步。这期间又加过歌的以那一次为准。
    private static func rereadAfterInterruption(
        _ playlistID: String, source: MusicSource, library: MusicLibrary, sourceManager: SourceManager
    ) {
        guard let serverID = ServerPlaylistWritebackPolicy.serverPlaylistID(
            fromMirrorPlaylistID: playlistID, sourceID: source.id
        ) else { return }
        let applier = ServerPlaylistMirror.ProgressiveApplier(source: source, library: library)
        Task {
            guard let current = try? await sourceManager.appendPlaylistItems([], to: serverID, source: source) else { return }
            applier.applyOffMain(current)
        }
    }
}
