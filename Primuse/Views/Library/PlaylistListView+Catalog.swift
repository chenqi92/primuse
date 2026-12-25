import Foundation
import Observation
import PrimuseKit

/// 歌单页(iPhone 资料库的「歌单」分区、Mac 的歌单总览)在歌曲模型不在内存里时要的那几样(6c 单元 4 U9b)。
/// 行上的曲数与第一首走资料库的按 id 读(`songSummary(forPlaylist:)`,目录上数,数过的记下),封面走
/// `PlaylistArtworkView`,这里只管还读整库数组、或在每次求值时逐首读目录的那几处。
@MainActor
enum PlaylistListCatalog {
    /// 「只看有离线可用曲目的歌单」要看的歌:普通歌单的成员、智能歌单命中的。
    /// 模型在内存里:照原来(成员按 id 从内存取)。放掉了(或这次启动没装):成员 id 是小状态,歌在主线程外
    /// 按段从曲库目录取可见的那些(每段至多物化上限),不再逐首在主线程上按 id 读。nil = 答不了。
    static func offlineProbeSongs(playlist: Playlist, library: MusicLibrary) async -> [Song]? {
        if library.catalogHost == nil, library.isReady {
            return library.songIDs(forPlaylist: playlist.id).compactMap { library.visibleSong(id: $0) }
        }
        return await catalogSongs(library.songIDs(forPlaylist: playlist.id), library: library)
    }

    static func offlineProbeSongs(smart: SmartPlaylist, library: MusicLibrary) async -> [Song]? {
        if library.catalogHost == nil, library.isReady {
            return await SmartPlaylistEngine.matchedSongsReportingFailure(smart, in: library, history: PlayHistoryStore.shared)
        }
        guard let ids = await matchedSongIDs(smart, library: library) else { return nil }
        return await catalogSongs(ids, library: library)
    }

    /// nil = 这张智能歌单此刻算不出来(曲库读不了),不是「没有匹配的歌」。
    static func matchedSongIDs(_ smart: SmartPlaylist, library: MusicLibrary) async -> [String]? {
        await SmartPlaylistEngine.matchedSongIDsReportingFailure(smart, in: library, history: PlayHistoryStore.shared)
    }

    /// 流式分批探测离线可播歌曲的默认批大小：命中首首可离线播放曲目立即短路返回，绝不累计整张歌单的 `[Song]`。
    static let offlineProbeBatchSize = 256

    /// 流式分批探测普通歌单是否包含至少一首离线可用曲目（目录读失败按「答不了 = 照常列出」返回 true）。
    static func hasOfflinePlayableSong(
        playlist: Playlist,
        library: MusicLibrary,
        sourceManager: SourceManager,
        localSourceIDs: Set<String>,
        batchSize: Int = offlineProbeBatchSize
    ) async -> Bool {
        await hasOfflinePlayableSong(
            songIDs: library.songIDs(forPlaylist: playlist.id),
            library: library,
            sourceManager: sourceManager,
            localSourceIDs: localSourceIDs,
            batchSize: batchSize
        )
    }

    /// 流式分批探测智能歌单是否包含至少一首离线可用曲目（目录读失败按「答不了 = 照常列出」返回 true）。
    static func hasOfflinePlayableSong(
        smart: SmartPlaylist,
        library: MusicLibrary,
        sourceManager: SourceManager,
        localSourceIDs: Set<String>,
        batchSize: Int = offlineProbeBatchSize
    ) async -> Bool {
        if library.catalogHost == nil, library.isReady {
            let songs = await SmartPlaylistEngine.matchedSongsReportingFailure(smart, in: library, history: PlayHistoryStore.shared)
            return await mayPlayOffline(songs, sourceManager: sourceManager, localSourceIDs: localSourceIDs)
        }
        guard let ids = await matchedSongIDs(smart, library: library) else { return true }
        return await hasOfflinePlayableSong(
            songIDs: ids,
            library: library,
            sourceManager: sourceManager,
            localSourceIDs: localSourceIDs,
            batchSize: batchSize
        )
    }

    /// 按小批（默认 256 首）从目录流式探测 `songIDs` 中是否存在离线可播曲目，首首命中即刻短路返回 `true`。
    static func hasOfflinePlayableSong(
        songIDs ids: [String],
        library: MusicLibrary,
        sourceManager: SourceManager,
        localSourceIDs: Set<String>,
        batchSize: Int = offlineProbeBatchSize
    ) async -> Bool {
        guard !ids.isEmpty else { return false }
        let strideSize = max(1, min(batchSize, LibraryScale.maxMaterializedRows))
        if library.catalogHost == nil, library.isReady {
            var start = 0
            while start < ids.count {
                guard !Task.isCancelled else { return false }
                let end = min(ids.count, start + strideSize)
                let batch = ids[start..<end].compactMap { library.visibleSong(id: $0) }
                if !batch.isEmpty,
                   await sourceManager.containsOfflinePlayableSong(in: batch, localSourceIDs: localSourceIDs) {
                    return true
                }
                start = end
            }
            return false
        }
        guard let reader = library.readableCatalogReader else { return true }
        var start = 0
        while start < ids.count {
            guard !Task.isCancelled else { return false }
            let end = min(ids.count, start + strideSize)
            let chunk = Array(ids[start..<end])
            let batch: [Song]
            do {
                batch = try await reader.read { catalog in
                    try catalog.songs(ids: chunk, scope: .visible)
                }
            } catch {
                plog("⚠️ Playlist offline filter batch from the catalog failed: \(error)")
                return true
            }
            if !batch.isEmpty,
               await sourceManager.containsOfflinePlayableSong(in: batch, localSourceIDs: localSourceIDs) {
                return true
            }
            start = end
        }
        return false
    }

    /// 歌单算不算「有离线可用的歌」:答不了(nil)时照样列出来 —— 筛选不把「答不了」当成「没有」。
    static func mayPlayOffline(_ songs: [Song]?, sourceManager: SourceManager, localSourceIDs: Set<String>) async -> Bool {
        guard let songs else { return true }
        return await sourceManager.containsOfflinePlayableSong(in: songs, localSourceIDs: localSourceIDs)
    }

    /// 这些 id 里可见的歌,先后不变、不在的跳过(同按 id 逐首取可见的歌);严格受单次物化上限约束（不跨段无上限累计）。
    /// 读失败是 nil。
    private static func catalogSongs(_ ids: [String], library: MusicLibrary) async -> [Song]? {
        guard !ids.isEmpty else { return [] }
        guard let reader = library.readableCatalogReader else { return nil }
        let bounded = ids.count > LibraryScale.maxMaterializedRows
            ? Array(ids.prefix(LibraryScale.maxMaterializedRows))
            : ids
        do {
            return try await reader.read { catalog in
                try catalog.songs(ids: bounded, scope: .visible)
            }
        } catch {
            plog("⚠️ Playlist offline filter songs from the catalog failed: \(error)")
            return nil
        }
    }
}

/// 长按菜单里「分享到服务器」那一项的目标:要把整张歌单逐首核对(`ServerMediaShareTargetPolicy.makeTarget`)。
/// 菜单跟着每一行一起求值。模型在内存里时照原来当场建(歌单的歌有缓存);放掉了时整张歌单要从曲库目录读,
/// 不在每次求值时读:按歌单内容的版本(`playlistContentVersion`,同内存里那份缓存的键)在主线程上排一个任务建一次,
/// 建好之前这一项先不出现;内容变了先留着上一份,建好再换。
@MainActor
@Observable
final class PlaylistShareTargets {
    private var entries: [String: Entry] = [:]
    @ObservationIgnored private var building: [String: MusicLibrary.PlaylistContentVersion] = [:]

    init() {}
}

extension PlaylistShareTargets {
    struct Entry {
        let version: MusicLibrary.PlaylistContentVersion
        let target: ServerMediaShareTarget?
    }

    func target(for playlist: Playlist, library: MusicLibrary, sourcesStore: SourcesStore) -> ServerMediaShareTarget? {
        if library.catalogHost == nil, library.isReady { return Self.make(for: playlist, library: library, sourcesStore: sourcesStore) }
        let version = library.playlistContentVersion
        let entry = entries[playlist.id]
        if entry?.version != version, building[playlist.id] != version {
            if entry == nil,
               let firstSong = library.songSummary(forPlaylist: playlist.id).first,
               let source = sourcesStore.source(id: firstSong.sourceID),
               !ServerMediaShareTargetPolicy.supports(source.type) {
                return nil
            }
            building[playlist.id] = version
            let playlistID = playlist.id
            Task { [weak self, weak library, weak sourcesStore] in
                guard let self, let library, let sourcesStore else { return }
                guard await MainActor.run(body: { self.building[playlistID] == version }) else { return }
                let target = await Self.makeOffMainActor(for: playlist, library: library, sourcesStore: sourcesStore)
                await MainActor.run {
                    guard self.building[playlistID] == version else { return }
                    self.building[playlistID] = nil
                    self.entries[playlistID] = Entry(version: version, target: target)
                }
            }
        }
        return entry?.target
    }

    /// 在曲库目录读取队列与后台任务上构造歌单分享目标，避免在 `@MainActor` 同步读取整张歌单 SQLite 记录。
    static func makeOffMainActor(
        for playlist: Playlist,
        library: MusicLibrary,
        sourcesStore: SourcesStore
    ) async -> ServerMediaShareTarget? {
        guard let firstSong = library.songSummary(forPlaylist: playlist.id).first,
              let source = sourcesStore.source(id: firstSong.sourceID),
              ServerMediaShareTargetPolicy.supports(source.type) else { return nil }
        let rawIDs = library.songIDs(forPlaylist: playlist.id)
        guard !rawIDs.isEmpty else { return nil }
        let boundedIDs = rawIDs.count > LibraryScale.maxMaterializedRows
            ? Array(rawIDs.prefix(LibraryScale.maxMaterializedRows))
            : rawIDs
        let title = playlist.name
        if let reader = library.readableCatalogReader {
            return try? await reader.read { catalog in
                let songs = try catalog.songs(ids: boundedIDs, scope: .visible)
                return try ServerMediaShareTargetPolicy.makeTarget(
                    kind: .playlist,
                    title: title,
                    songs: songs,
                    source: source
                )
            }
        }
        guard library.isReady else { return nil }
        let songs = boundedIDs.compactMap { library.visibleSong(id: $0) }
        return await Task.detached(priority: .utility) {
            try? ServerMediaShareTargetPolicy.makeTarget(
                kind: .playlist,
                title: title,
                songs: songs,
                source: source
            )
        }.value
    }

    /// 长按菜单跟着每一行一起求值: 先只看第一首歌的源能不能这样分享, 能的才取出
    /// 整张歌单逐首核对。没有 Subsonic 一类源的歌单不再每行都拷一遍整张歌单。
    static func make(for playlist: Playlist, library: MusicLibrary, sourcesStore: SourcesStore) -> ServerMediaShareTarget? {
        guard let firstSong = library.songSummary(forPlaylist: playlist.id).first,
              let source = sourcesStore.source(id: firstSong.sourceID),
              ServerMediaShareTargetPolicy.supports(source.type) else { return nil }
        let songs = library.playlistSongs(playlist.id)
        return try? ServerMediaShareTargetPolicy.makeTarget(
            kind: .playlist,
            title: playlist.name,
            songs: songs,
            source: source
        )
    }
}
