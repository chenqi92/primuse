#if os(tvOS)
import Foundation
import Observation
import PrimuseKit

/// 首页「最近添加」那一排的专辑 id。
///
/// 排法要对 `song` 表做一次全表游标扫描(`recentlyAddedAlbumBrowseKeys`)。以前缓存一失效,首页的下一个 body
/// 就在主线程上同步扫。现在:本次运行里第一次(还没有任何答案)照旧同步读,之后目录变了先显示上一次的
/// 答案,新答案由首页的 `.task` 在主线程外读好、按目录修订令牌记下,再让首页重画。读失败保持上一次的答案。
@MainActor
@Observable
final class TVRecentlyAddedAlbums {
    /// 新答案落地加一(首页读它来重画)。
    private(set) var revision: UInt64 = 0
    @ObservationIgnored private var answer: Answer?

    init() {}
}

extension TVRecentlyAddedAlbums {
    static let shared = TVRecentlyAddedAlbums()

    struct Answer {
        let host: ObjectIdentifier
        let includesExternal: Bool
        let token: UInt64
        // crash-pattern: allow song-id-collection-property 最近添加的专辑 id,至多 `limit`(12)个
        let ids: [String]
    }

    /// 限数(与 `TVStore.recentlyAddedAlbums(includingExternalSongs:)` 同样的 12)。
    static let limit = 12

    /// 目录令牌:目录可读时用 `revisions.songs`(见 `TVCatalogBrowseListsKey`),否则 nil(只能同步读)。
    static func token(of library: MusicLibrary) -> UInt64? {
        guard let host = library.catalogHost, host.revisions.isReadable else { return nil }
        return host.revisions.songs
    }

    func ids(library: MusicLibrary, includingExternalSongs: Bool) -> [String] {
        _ = revision
        guard let host = library.catalogHost, let token = Self.token(of: library) else {
            return synchronousIDs(library, includingExternalSongs)
        }
        let hostID = ObjectIdentifier(host)
        if let answer, answer.host == hostID, answer.includesExternal == includingExternalSongs {
            return answer.ids
        }
        let ids = synchronousIDs(library, includingExternalSongs)
        answer = Answer(host: hostID, includesExternal: includingExternalSongs, token: token, ids: ids)
        return ids
    }

    private func synchronousIDs(_ library: MusicLibrary, _ includingExternalSongs: Bool) -> [String] {
        library.recentlyAddedAlbums(limit: Self.limit, includingExternalSongs: includingExternalSongs).map(\.id)
    }

    /// 答案对不上当前令牌时在主线程外重读(同 `MusicLibrary.recentlyAddedAlbums` 的两步)。被取消或读失败时不动。
    func refresh(library: MusicLibrary, includingExternalSongs: Bool) async {
        guard let host = library.catalogHost, let token = Self.token(of: library) else { return }
        let hostID = ObjectIdentifier(host)
        if let answer, answer.host == hostID, answer.includesExternal == includingExternalSongs, answer.token == token {
            return
        }
        #if DEBUG
        let startedAt = ProcessInfo.processInfo.systemUptime
        #endif
        let limit = Self.limit
        let ids: [String]
        do {
            ids = try await host.reader.read { catalog -> [String] in
                let browse = try catalog.recentlyAddedAlbumBrowseKeys(includingExternalSongs: includingExternalSongs)
                let capped = Array(browse.keys.prefix(limit))
                guard !capped.isEmpty else { return [] }
                return try catalog.albums(keys: capped, visibleCounts: true).compactMap { $0 }.map(\.id)
            }
        } catch {
            plog("TV recently added albums load failed, keeping the last answer (\(error))")
            return
        }
        guard !Task.isCancelled, Self.token(of: library) == token else { return }
        answer = Answer(host: hostID, includesExternal: includingExternalSongs, token: token, ids: ids)
        revision &+= 1
        #if DEBUG
        plog("TV tv.recentlyAdded.load albums=\(ids.count) ms=\(Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000))")
        #endif
    }
}

extension TVStore {
    /// 首页「最近添加」的专辑(同 `recentlyAddedAlbums(includingExternalSongs:)`,但换成上面的缓存)。
    func recentlyAddedAlbumsForHome(includingExternalSongs: Bool) -> [TVAlbum] {
        _ = libraryContentRevision
        _ = albumArtworkPaletteRevision
        let ids = TVRecentlyAddedAlbums.shared.ids(library: library, includingExternalSongs: includingExternalSongs)
        let mapper = albumMapper
        return ids.compactMap { library.visibleAlbum(id: $0).map(mapper.map) }
    }
}
#endif
