#if os(tvOS)
import Foundation
import PrimuseKit

/// `albums` / `songs` / `artists` 的整库列表缓存按什么记「这是哪一版目录」。
///
/// 以前每次读都 `catalog.currentRevision()`:主线程占一条读连接(只有两条,后台的整库查询也用)。
/// 目录可读且是权威来源时,每次提交都会经事件中继推进 `revisions.songs`(`apply` 无条件加一),
/// 内存里的令牌就够了;其余情形(持有方未就绪时变更事件被压住、非权威镜像)保持原来的读法。
enum TVCatalogBrowseListsKey {
    /// 令牌键取负数(`-2` 往下),与数据库修订号(≥ 0,读失败记 `-1`)不会相等:两种读法之间切换必然重建。
    static func key(
        usesToken: Bool, songsToken: UInt64, databaseRevision: () -> Int64?
    ) -> Int64 {
        guard usesToken else { return databaseRevision() ?? -1 }
        return -2 - Int64(truncatingIfNeeded: songsToken & 0x3FFF_FFFF_FFFF_FFFF)
    }
}

#if DEBUG
/// 排查换页卡顿用的计数(只在调试构建):`tv.browseLists.currentRevisionReads` / `tv.browseLists.rebuilds`。
@MainActor
enum TVBrowseListsCounters {
    private(set) static var currentRevisionReads = 0
    private(set) static var rebuilds = 0

    static func noteRevisionRead() { currentRevisionReads += 1 }

    static func noteRebuild() {
        rebuilds += 1
        plog("TV tv.browseLists.rebuilds=\(rebuilds) tv.browseLists.currentRevisionReads=\(currentRevisionReads)")
    }
}
#endif

extension TVStore {
    /// 此刻整库列表缓存该认的版本。令牌路径要求目录可读且已是权威来源(`isAuthoritativeReady`)。
    func catalogBrowseListsRevision(for catalog: LibraryCatalog) -> Int64 {
        let host = library.catalogHost
        let usesToken = host.map { $0.revisions.isReadable && $0.isAuthoritativeReady } ?? false
        return TVCatalogBrowseListsKey.key(
            usesToken: usesToken,
            songsToken: host?.revisions.songs ?? 0,
            databaseRevision: {
                #if DEBUG
                TVBrowseListsCounters.noteRevisionRead()
                #endif
                return try? catalog.currentRevision()
            }
        )
    }

    func ensureCatalogBrowseLists(for catalog: LibraryCatalog) -> Int64 {
        let rev = catalogBrowseListsRevision(for: catalog)
        if catalogBrowseListsCache?.catalogID != ObjectIdentifier(catalog)
            || catalogBrowseListsCache?.revision != rev {
            #if DEBUG
            TVBrowseListsCounters.noteRebuild()
            #endif
            catalogBrowseListsCache = (ObjectIdentifier(catalog), rev, nil, nil, nil)
        }
        return rev
    }
}

extension TVStore {
    /// 设置页的资料库规模(歌曲、专辑、艺术家)。目录可读时用计数(`presence` 异步缓存,未命中回退计数查询),
    /// 不再为了 `.count` 读整库的键表;目录不可读时保持原来的列表长度。
    var libraryCounts: (songs: Int, albums: Int, artists: Int) {
        guard caughtUpCatalog != nil else { return (songs.count, albums.count, artists.count) }
        return (musicSongCount, visibleAlbumCount, visibleArtistCount)
    }

    var libraryStatText: String {
        guard hasRealLibrary else { return PMString("ext.tv.settings.notSynced") }
        let counts = libraryCounts
        return PMString("ext.tv.settings.libraryStat", TVFmt.count(counts.songs), counts.albums, counts.artists)
    }
}

@MainActor
enum TVArtworkMissMemo {
    private static let capacity = 512
    private static var expiryByTaskIdentity: [String: TimeInterval] = [:]

    static func remainingTTL(for taskIdentity: String) -> TimeInterval? {
        guard let expiry = expiryByTaskIdentity[taskIdentity] else { return nil }
        let remaining = expiry - ProcessInfo.processInfo.systemUptime
        if remaining > 0 { return remaining }
        expiryByTaskIdentity.removeValue(forKey: taskIdentity)
        return nil
    }

    static func recordMiss(for taskIdentity: String, ttl: TimeInterval) {
        guard ttl > 0 else { return }
        if expiryByTaskIdentity.count >= capacity {
            let now = ProcessInfo.processInfo.systemUptime
            expiryByTaskIdentity = expiryByTaskIdentity.filter { $0.value > now }
            if expiryByTaskIdentity.count >= capacity { expiryByTaskIdentity.removeAll(keepingCapacity: true) }
        }
        expiryByTaskIdentity[taskIdentity] = ProcessInfo.processInfo.systemUptime + ttl
    }

    static func invalidateAll() { expiryByTaskIdentity.removeAll() }
}

enum TVTabFocusSelectionPolicy {
    static let highlightDuration: TimeInterval = 0.18

    static func contentDestination(focused: TVRoot.Tab, active: TVRoot.Tab) -> TVRoot.Tab {
        focused == .nowPlaying ? active : focused
    }

    static func settledSelection(_ selection: TVRoot.Tab?) async -> TVRoot.Tab? {
        guard let selection else { return nil }
        do { try await Task.sleep(for: .milliseconds(220)) } catch { return nil }
        return Task.isCancelled ? nil : selection
    }

    static func selection(
        focused: TVRoot.Tab?, active: TVRoot.Tab, allowsFocusDrivenSelection: Bool
    ) -> TVRoot.Tab? {
        guard allowsFocusDrivenSelection, let focused, focused != active, focused != .nowPlaying else { return nil }
        return focused
    }

    static func restoredFocusAfterSuppression(
        active: TVRoot.Tab, focused: TVTabBarFocusTarget?,
        suppressedActive: TVRoot.Tab?, suppressedFocused: TVTabBarFocusTarget?
    ) -> TVTabBarFocusTarget? {
        guard let focused else { return nil }
        if let suppressedActive, suppressedActive != active { return .tab(active) }
        if focused == .settings || focused != suppressedFocused { return nil }
        return focused == .tab(active) ? nil : .tab(active)
    }
}

enum TVTabBarFocusTarget: Hashable {
    case tab(TVRoot.Tab)
    case settings

    var tab: TVRoot.Tab? {
        switch self {
        case let .tab(tab): return tab
        case .settings: return nil
        }
    }
}

enum TVTabBarEntryFocusPolicy {
    static func correctedTarget(
        previous: TVTabBarFocusTarget?, focused: TVTabBarFocusTarget?, active: TVRoot.Tab
    ) -> TVTabBarFocusTarget? {
        guard previous == nil, let focused, focused != .tab(active) else { return nil }
        return .tab(active)
    }
}
#endif
