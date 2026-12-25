#if os(tvOS)
import Foundation
import Observation
import PrimuseKit

/// 电视端在曲库目录可读时异步取回并按目录修订号缓存的小答案(计数、源歌曲数、专辑曲目、喜欢的专辑/艺人等)。
/// 视图在 `body` 里同步读取:命中当前目录修订号直接返回,未命中时排一次后台查询并返回 nil,
/// 查询落地后只推进这一个答案自己的令牌(`token(for:)`)触发重绘:读了别的答案的页面不跟着重算。
@MainActor
@Observable
final class TVCatalogLookups {
    /// 有新的目录答案落地就加一(计数用;视图观察的是每个答案各自的令牌)。
    private(set) var revision: UInt64 = 0

    @ObservationIgnored private weak var library: MusicLibrary?
    @ObservationIgnored private var entries: [Key: Entry] = [:]
    @ObservationIgnored private var inFlight: [Key: Request] = [:]
    /// 这一版目录上查失败过的(不在每次重画时反复重查,目录一变再试)。
    @ObservationIgnored private var failed: [Key: Request] = [:]
    /// 专辑曲目只留最近用到的这么多张(专辑页、首页主视觉、卡片菜单)。
    @ObservationIgnored private var albumRecency: [String] = []
    /// 每个答案一个观察令牌:一个答案落地只重绘读了它的视图。
    @ObservationIgnored private var tokens: [Key: LookupToken] = [:]
    /// 上一版目录上的答案(只留喜欢的专辑、艺人这类整库答案):新一版的同一个请求还在路上时先显示它。
    @ObservationIgnored private var previous: [Key: Entry] = [:]
    /// 曲库里有没有有声内容、本机播客(顶栏「有声」页签、播客页):两项一起读、按修订记,见 `TVLibraryContentPresence`。
    @ObservationIgnored let contentPresence = TVLibraryContentPresence()

    init(library: MusicLibrary) {
        self.library = library
    }
}

extension TVCatalogLookups {
    enum Key: Hashable, Sendable {
        case presence
        case songCount(LibrarySongScope)
        case totalMusicDuration
        case songCountsBySource
        case albumSongIDs(String)
        case likedAlbums
        case likedArtists
        case likedAlbumArtists(hidesSingleOnly: Bool)
        case albumArtistCount(hidesSingleOnly: Bool)
        case musicVideoSongIDs
        case musicVideoCount
    }

    private struct Entry {
        let generation: UInt64
        /// 同一版目录里答案还取决于别的东西时的标签(喜欢的修订号);其余为 0。
        let tag: Int
        let value: any Sendable
    }

    /// 一个答案的观察令牌,只在它落地时变。
    @MainActor
    @Observable
    fileprivate final class LookupToken {
        var revision: UInt64 = 0
    }

    private struct Request: Equatable {
        let generation: UInt64
        let tag: Int
    }

    private static let albumSongIDsCapacity = 64

    /// 目录此刻可读。
    var isReadable: Bool {
        library?.catalogHost?.revisions.isReadable == true
    }

    // MARK: Lookups

    /// 可见音乐歌曲数、可见专辑数与可见艺人数(首页与资料库标题)。
    func presence() -> LibraryCatalogPresenceCounts? {
        value(.presence) { try await $0.presenceCounts() }
    }

    /// 一个范围的歌曲数(如可见的本机播客文件、有声内容)。
    func songCount(_ scope: LibrarySongScope) -> Int? {
        value(.songCount(scope)) { try await $0.songCount(scope) }
    }

    /// 可见音乐总时长(首页单曲主视觉)。
    func totalMusicDuration() -> TimeInterval? {
        value(.totalMusicDuration) { try await $0.totalDuration(.visibleMusic) }
    }

    /// 各源的歌曲数,含停用源(源页、孤儿源判定、日志)。
    func songCountsBySource() -> [String: Int]? {
        value(.songCountsBySource) { try await $0.songCountsBySource(.everything) }
    }

    /// 一张专辑的可见曲目 id,按碟号、曲号。空的专辑 id 走目录散曲查询。
    func albumSongIDs(_ albumID: String) -> [String]? {
        guard !albumID.isEmpty else { return nil }
        let ids: [String]? = value(.albumSongIDs(albumID)) { try await $0.albumSongIDs(albumID: albumID) }
        if ids != nil { touchAlbum(albumID) }
        return ids
    }

    /// 喜欢的专辑(最近喜欢的在前)。`favoritesRevision` 变了就重查。
    func likedAlbums(favoritesRevision: Int, likedOrder: @autoclosure () -> [String: Int]) -> [Album]? {
        let unknown = String(localized: "unknown_artist")
        return value(.likedAlbums, tag: favoritesRevision, makeFetch: {
            () -> @Sendable (LibraryCatalogReader) async throws -> [Album] in
            let order = likedOrder()
            return { reader in try await reader.likedAlbums(likedOrder: order, unknownArtistName: unknown) }
        })
    }

    /// 喜欢的艺人(全部艺人的可见列表里对得上的)。
    func likedArtists(favoritesRevision: Int, likedOrder: @autoclosure () -> [String: Int]) -> [Artist]? {
        let unknown = String(localized: "unknown_artist")
        return value(.likedArtists, tag: favoritesRevision, makeFetch: {
            () -> @Sendable (LibraryCatalogReader) async throws -> [Artist] in
            let order = likedOrder()
            return { reader in try await reader.likedArtists(likedOrder: order, unknownArtistName: unknown) }
        })
    }

    /// 喜欢的专辑艺人(完整分批扫描,不截断 5,000 行)。
    func likedAlbumArtists(
        hidesSingleOnly: Bool,
        tag: Int,
        likedOrder: @autoclosure () -> [String: Int],
        releaseChoices: @autoclosure () -> AlbumReleaseCategoryStore.Snapshot?
    ) -> [Artist]? {
        let unknown = String(localized: "unknown_artist")
        return value(.likedAlbumArtists(hidesSingleOnly: hidesSingleOnly), tag: tag, makeFetch: {
            () -> @Sendable (LibraryCatalogReader) async throws -> [Artist] in
            let order = likedOrder()
            let choices = hidesSingleOnly ? releaseChoices() : nil
            return { reader in
                try await reader.likedAlbumArtists(
                    likedOrder: order,
                    unknownArtistName: unknown,
                    hidesSingleOnly: hidesSingleOnly,
                    releaseChoices: choices
                )
            }
        })
    }

    /// 专辑艺人的可见总数(不截断 5,000 行)。
    func albumArtistCount(
        hidesSingleOnly: Bool,
        tag: Int,
        releaseChoices: @autoclosure () -> AlbumReleaseCategoryStore.Snapshot?
    ) -> Int? {
        value(.albumArtistCount(hidesSingleOnly: hidesSingleOnly), tag: tag, makeFetch: {
            () -> @Sendable (LibraryCatalogReader) async throws -> Int in
            let choices = hidesSingleOnly ? releaseChoices() : nil
            return { reader in
                try await reader.albumArtistCount(hidesSingleOnly: hidesSingleOnly, releaseChoices: choices)
            }
        })
    }

    /// 带 MV 的可见曲目 id(按添加时间降序,主线程外读取)。
    func musicVideoSongIDs(mvRevision: UInt64) -> [String]? {
        let tag = Int(truncatingIfNeeded: mvRevision)
        return value(.musicVideoSongIDs, tag: tag, makeFetch: {
            { reader in try await reader.musicVideoSongIDsByDateAdded() }
        })
    }

    /// 带 MV 的可见曲目数量(主线程外读取)。
    func musicVideoCount(mvRevision: UInt64) -> Int? {
        let tag = Int(truncatingIfNeeded: mvRevision)
        return value(.musicVideoCount, tag: tag, makeFetch: {
            { reader in try await reader.musicVideoSongCount() }
        })
    }

    /// 这个答案在新一版目录上的请求已经在路上时,上一版的答案(没有则 nil)。请求没排出去、失败过、
    /// 或目录不可读时给 nil,调用方照旧同步读 —— 「读不出来」不能当成「还在路上」。
    /// `tag`:同一版目录里答案还取决于别的东西时的标签(喜欢的修订号);上一版答案的标签对不上就不给。
    func answerWhileRefreshing<T: Sendable>(_ key: Key, tag: Int = 0) -> T? {
        guard let host = library?.catalogHost, host.revisions.isReadable,
              inFlight[key]?.generation == host.revisions.songs,
              let old = entries[key] ?? previous[key], old.tag == tag else { return nil }
        return old.value as? T
    }

    /// 这个答案在这一版目录上的请求正在读(还没落地)。读不了、失败过、没排过时是 false。
    func isReading(_ key: Key) -> Bool {
        guard let host = library?.catalogHost, host.revisions.isReadable else { return false }
        return inFlight[key]?.generation == host.revisions.songs
    }

    /// 手上最近的那一份答案:这一版的,或上一版目录上留着的;不看标签(喜欢的刚变、新的一份还在读时先给它)。
    func lastAnswer<T: Sendable>(_ key: Key) -> T? {
        (entries[key] ?? previous[key])?.value as? T
    }

    /// 退到后台、内存告警:放掉所有答案(下次读时重查)。
    func removeAll() {
        entries.removeAll()
        previous.removeAll()
        albumRecency.removeAll()
    }

    // MARK: Cache

    private func value<T: Sendable>(
        _ key: Key,
        fetch: @escaping @Sendable (LibraryCatalogReader) async throws -> T
    ) -> T? {
        value(key, tag: 0, makeFetch: { fetch })
    }

    /// `makeFetch` 只在真要排查询时才调用(喜欢的先后要在主线程上从台账里算)。
    private func value<T: Sendable>(
        _ key: Key,
        tag: Int,
        makeFetch: () -> @Sendable (LibraryCatalogReader) async throws -> T
    ) -> T? {
        _ = token(for: key).revision
        guard let host = library?.catalogHost, host.revisions.isReadable else { return nil }
        let request = Request(generation: host.revisions.songs, tag: tag)
        if let entry = entries[key], entry.generation == request.generation, entry.tag == tag,
           let value = entry.value as? T {
            return value
        }
        guard inFlight[key] != request, failed[key] != request else { return nil }
        inFlight[key] = request
        let fetch = makeFetch()
        let reader = host.reader
        let revisions = host.revisions
        Task { [weak self] in
            let result: T?
            do {
                result = try await fetch(reader)
            } catch {
                plog("📚 TV catalog lookup \(key.logName) failed: \(error)")
                result = nil
            }
            guard let self else { return }
            guard self.inFlight[key] == request else { return }
            self.inFlight[key] = nil
            guard let result else {
                self.failed[key] = request
                self.tokens[key]?.revision &+= 1
                return
            }
            guard revisions.isReadable, revisions.songs == request.generation else { return }
            self.store(Entry(generation: request.generation, tag: tag, value: result), for: key)
        }
        return nil
    }

    private func store(_ entry: Entry, for key: Key) {
        for (oldKey, old) in entries where old.generation != entry.generation && oldKey.keepsPreviousAnswer {
            previous[oldKey] = old
        }
        entries = entries.filter { $0.value.generation == entry.generation }
        failed = failed.filter { $0.value.generation == entry.generation }
        entries[key] = entry
        if case .albumSongIDs(let albumID) = key { touchAlbum(albumID) }
        revision &+= 1
        // 只推进这个答案的令牌。别的答案若因目录换了一版而作废,读它们的视图本来就观察着 `revisions.songs`。
        tokens[key]?.revision &+= 1
    }

    private func token(for key: Key) -> LookupToken {
        if let token = tokens[key] { return token }
        let token = LookupToken()
        tokens[key] = token
        return token
    }

    private func touchAlbum(_ albumID: String) {
        if let index = albumRecency.lastIndex(of: albumID) {
            guard index != albumRecency.count - 1 else { return }
            albumRecency.remove(at: index)
        }
        albumRecency.append(albumID)
        while albumRecency.count > Self.albumSongIDsCapacity {
            let evicted = albumRecency.removeFirst()
            entries.removeValue(forKey: .albumSongIDs(evicted))
            tokens.removeValue(forKey: .albumSongIDs(evicted))
        }
    }
}

private extension TVCatalogLookups.Key {
    var keepsPreviousAnswer: Bool {
        switch self {
        case .likedAlbums, .likedArtists, .likedAlbumArtists, .albumArtistCount, .musicVideoSongIDs, .musicVideoCount:
            true
        default:
            false
        }
    }

    var logName: String {
        switch self {
        case .presence: "presence"
        case .songCount: "songCount"
        case .totalMusicDuration: "totalMusicDuration"
        case .songCountsBySource: "songCountsBySource"
        case .albumSongIDs: "albumSongIDs"
        case .likedAlbums: "likedAlbums"
        case .likedArtists: "likedArtists"
        case .likedAlbumArtists: "likedAlbumArtists"
        case .albumArtistCount: "albumArtistCount"
        case .musicVideoSongIDs: "musicVideoSongIDs"
        case .musicVideoCount: "musicVideoCount"
        }
    }
}

extension TVStore {
    /// 目录此刻可读时的异步读接口。
    var readableCatalogReader: LibraryCatalogReader? {
        guard let host = library.catalogHost, host.revisions.isReadable else { return nil }
        return host.reader
    }

    /// 曲库目录的同步读句柄(目录即权威歌曲真相时始终可用)。
    var caughtUpCatalog: LibraryCatalog? {
        library.catalogHost?.mirror.caughtUpCatalog ?? library.catalogHost?.mirror.readableCatalog
    }

    /// 曲库里这个源的第一首歌(库内顺序,含停用源)。测连接时拿它试解析一次。
    func firstLibrarySong(ofSourceID sourceID: String) async -> Song? {
        if let reader = readableCatalogReader {
            do {
                return try await reader.firstSong(sourceID: sourceID, visibility: .includingDisabledSources)
            } catch {
                plog("📚 TV catalog firstSong failed: \(error)")
            }
        }
        return library.catalogScopedSongs(.source(sourceID), limit: 1).first
    }

    /// 与这首在同一个音频文件上的歌(CUE 分轨的兄弟轨,含它自己),库内顺序。
    func songsSharingFile(with song: Song) async -> [Song] {
        if let reader = readableCatalogReader {
            do {
                return try await reader.songs(sourceID: song.sourceID, filePath: song.filePath)
            } catch {
                plog("📚 TV catalog CUE sibling lookup failed: \(error)")
            }
        }
        if let catalog = caughtUpCatalog,
           let siblings = (try? catalog.songs(sourceID: song.sourceID, filePaths: [song.filePath])) ?? nil {
            return siblings
        }
        return [song]
    }

    /// 环境音页的歌曲 id(可见、库内顺序)。
    func ambientSongIDs() async -> [String] {
        if let reader = readableCatalogReader {
            do {
                let rows = try await reader.rowList(kinds: [.ambient])
                if rows.count <= LibraryScale.maxMaterializedRows {
                    return try await reader.songs(rowids: Array(rows.rowids)).compactMap { $0?.id }
                }
            } catch {
                plog("📚 TV catalog ambient lookup failed: \(error)")
            }
        }
        return library.catalogAmbientSongs().map(\.id)
    }

    /// 某源里去掉扩展名的路径落在 `stems` 里的歌(直传来的歌词旁挂对应的歌),库内顺序。
    func songIDs(ofSourceID sourceID: String, whosePathStemIsIn stems: Set<String>) async -> [String] {
        guard !stems.isEmpty else { return [] }
        if let reader = readableCatalogReader {
            do {
                return try await reader.reduceSongIdentities(.source(sourceID), into: [String]()) { ids, song in
                    if stems.contains(URL(fileURLWithPath: song.filePath).deletingPathExtension().path) {
                        ids.append(song.id)
                    }
                    return true
                }
            } catch {
                plog("📚 TV catalog stem lookup failed: \(error)")
            }
        }
        guard let catalog = caughtUpCatalog else { return [] }
        var matched: [String] = []
        try? catalog.forEachSongIdentity(.source(sourceID)) { _, id, filePath in
            if stems.contains(URL(fileURLWithPath: filePath).deletingPathExtension().path) {
                matched.append(id)
            }
            return true
        }
        return matched
    }
}

// MARK: - Album, artist, and song walls on the catalog

/// 专辑墙、艺人墙的目录快照:排好的键与分段,条目按页从目录同步取(`TVCatalogRows`)。
struct TVCatalogWall<Source> {
    let catalogRevision: Int64
    let rows: TVCatalogRows<Source>
    let sections: [LibraryBrowseSection]
}

enum TVCatalogWalls {
    /// 目录排得出的专辑墙排法(含最近添加;只看喜欢走喜欢的专辑集合)。
    static func servesAlbums(_ order: LibraryAlbumBrowseOrder) -> Bool {
        order != .liked
    }

    static func albumRows(_ keys: ContiguousArray<Int32>, catalog: LibraryCatalog) -> TVCatalogRows<Album> {
        TVCatalogRows(
            keys: keys,
            fetch: { pageKeys in
                guard let albums = try? catalog.albums(keys: pageKeys, visibleCounts: true) else { return [] }
                if albums.count == pageKeys.count { return albums }
                return pageKeys.map { key in (try? catalog.albums(keys: [key], visibleCounts: true))?.first }
            },
            keyForID: { id in (try? catalog.albumKey(id: id)) ?? nil },
            placeholder: { key in Album(id: "tv-missing-album-\(key)", title: "") }
        )
    }

    static func artistRows(_ keys: ContiguousArray<Int32>, catalog: LibraryCatalog) -> TVCatalogRows<Artist> {
        TVCatalogRows(
            keys: keys,
            fetch: { pageKeys in
                guard let artists = try? catalog.artists(keys: pageKeys, visibleCounts: true) else { return [] }
                if artists.count == pageKeys.count { return artists }
                return pageKeys.map { key in (try? catalog.artists(keys: [key], visibleCounts: true))?.first }
            },
            keyForID: { id in (try? catalog.artistKey(id: id)) ?? nil },
            placeholder: { key in Artist(id: "tv-missing-artist-\(key)", name: "") }
        )
    }

    static func albumArtistRows(_ browse: LibraryAlbumArtistBrowse, catalog: LibraryCatalog) -> TVCatalogRows<Artist> {
        let albumOnlyIndexByID = Dictionary(
            browse.albumOnly.enumerated().map { ($0.element.id, Int32(-($0.offset + 1))) },
            uniquingKeysWith: { first, _ in first }
        )
        return TVCatalogRows(
            keys: browse.keys,
            fetch: { pageKeys in
                guard let byKey = try? catalog.albumArtists(keys: pageKeys, in: browse) else { return [] }
                return pageKeys.map { byKey[$0] }
            },
            keyForID: { id in
                if let negKey = albumOnlyIndexByID[id] { return negKey }
                return (try? catalog.artistKey(id: id)) ?? nil
            },
            placeholder: { key in Artist(id: "tv-missing-artist-\(key)", name: "") }
        )
    }

    static func songRows(_ rowids: ContiguousArray<Int32>, catalog: LibraryCatalog) -> TVCatalogRows<Song> {
        TVCatalogRows(
            keys: rowids,
            fetch: { pageKeys in
                guard let songs = try? catalog.songs(rowids: pageKeys) else { return [] }
                if songs.count == pageKeys.count { return songs }
                return pageKeys.map { key in (try? catalog.songs(rowids: [key]))?.first }
            },
            keyForID: { id in (try? catalog.songRowid(id: id)) ?? nil },
            placeholder: { key in
                Song(id: "tv-missing-song-\(key)", title: "", fileFormat: .mp3, filePath: "", sourceID: "")
            }
        )
    }
}

// MARK: - Songs page on the catalog

/// 「歌曲」页的条目(歌曲 id)。目录按标题读音排好(`songRowList(order: .title)`),
/// 常驻的只有行号(4 字节一首),id 按页从目录取。
struct TVSongIDList: RandomAccessCollection {
    let source: [String]
    let catalog: TVCatalogRows<String>?

    init(source: [String]) {
        self.source = source
        catalog = nil
    }

    init(catalog: TVCatalogRows<String>) {
        source = []
        self.catalog = catalog
    }

    var startIndex: Int { 0 }
    var endIndex: Int { catalog?.count ?? source.count }
    subscript(position: Int) -> String { catalog?.element(at: position) ?? source[position] }

    func index(ofID id: String?, near hint: Int?) -> Int? {
        guard let id else { return nil }
        if let hint, indices.contains(hint), self[hint] == id { return hint }
        if let catalog { return catalog.index(ofID: id) }
        return source.firstIndex(of: id)
    }
}

struct TVSongBrowseLayout {
    let items: TVSongIDList
    let sections: [LibraryBrowseSection]
}

struct TVCatalogSongPage {
    let catalogRevision: Int64
    let rowids: ContiguousArray<Int32>
    let rows: TVCatalogRows<String>
    let sections: [LibraryBrowseSection]
}

extension TVCatalogWalls {
    static func songIDRows(_ rowids: ContiguousArray<Int32>, catalog: LibraryCatalog) -> TVCatalogRows<String> {
        TVCatalogRows(
            keys: rowids,
            fetch: { pageKeys in (try? catalog.songIDs(atRowids: pageKeys)) ?? [] },
            keyForID: { id in (try? catalog.songRowid(id: id)) ?? nil },
            placeholder: { key in "tv-missing-song-\(key)" }
        )
    }

    static func songSections(_ entries: [SongListSectionIndexEntry], count: Int) -> [LibraryBrowseSection] {
        let starts = entries.filter(\.isAvailable).sorted { $0.rowOffset < $1.rowOffset }
        return starts.indices.compactMap { index in
            let start = starts[index].rowOffset
            let end = index + 1 < starts.count ? starts[index + 1].rowOffset : count
            guard start < end else { return nil }
            return LibraryBrowseSection(bucket: starts[index].label, range: start..<end)
        }
    }
}

@MainActor
private enum TVShuffleSessionFeedbackRegistry {
    private struct WeakStore {
        weak var value: TVStore?
    }

    private struct Entry {
        let store: WeakStore
        var feedback: SmartShuffleSessionFeedback
        var arrangementTask: Task<Void, Never>?
        var shownUpNextEndIndex: Int
    }

    private static var entries: [ObjectIdentifier: Entry] = [:]

    private static func currentEntry(for store: TVStore) -> Entry? {
        pruneReleased()
        guard let entry = entries[ObjectIdentifier(store)], entry.store.value === store else { return nil }
        return entry
    }

    private static func storeEntry(_ entry: Entry, for store: TVStore) {
        let id = ObjectIdentifier(store)
        if entries[id] == nil, entries.count >= 4, let evicted = entries.keys.first {
            entries[evicted]?.arrangementTask?.cancel()
            entries.removeValue(forKey: evicted)
        }
        entries[id] = entry
    }

    static func feedback(for store: TVStore) -> SmartShuffleSessionFeedback {
        currentEntry(for: store)?.feedback ?? .empty
    }

    static func reset(for store: TVStore) {
        pruneReleased()
        let id = ObjectIdentifier(store)
        entries[id]?.arrangementTask?.cancel()
        entries.removeValue(forKey: id)
    }

    static func noteShownUpNextEnd(_ endIndex: Int, for store: TVStore) {
        var entry = currentEntry(for: store) ?? Entry(
            store: WeakStore(value: store),
            feedback: .empty,
            arrangementTask: nil,
            shownUpNextEndIndex: 0
        )
        if endIndex > entry.shownUpNextEndIndex {
            entry.shownUpNextEndIndex = endIndex
            storeEntry(entry, for: store)
        }
    }

    static func clearShownUpNext(for store: TVStore) {
        guard var entry = currentEntry(for: store) else { return }
        entry.shownUpNextEndIndex = 0
        storeEntry(entry, for: store)
    }

    static func protectedUpcomingPrefixEnd(after queueIndex: Int, for store: TVStore) -> Int {
        let base = queueIndex + 1
        guard let entry = currentEntry(for: store) else { return base }
        return max(base, entry.shownUpNextEndIndex)
    }

    static func setArrangementTask(_ task: Task<Void, Never>?, for store: TVStore) {
        var entry = currentEntry(for: store) ?? Entry(
            store: WeakStore(value: store),
            feedback: .empty,
            arrangementTask: nil,
            shownUpNextEndIndex: 0
        )
        entry.arrangementTask?.cancel()
        entry.arrangementTask = task
        storeEntry(entry, for: store)
    }

    static func recordEarlySkip(
        _ descriptor: SmartShuffleTrackDescriptor,
        for store: TVStore
    ) -> SmartShuffleSessionFeedback {
        var entry = currentEntry(for: store) ?? Entry(
            store: WeakStore(value: store),
            feedback: .empty,
            arrangementTask: nil,
            shownUpNextEndIndex: 0
        )
        entry.feedback.recordEarlySkip(descriptor)
        storeEntry(entry, for: store)
        return entry.feedback
    }

    private static func pruneReleased() {
        for (id, entry) in entries where entry.store.value == nil {
            entry.arrangementTask?.cancel()
            entries.removeValue(forKey: id)
        }
    }
}

extension TVStore {
    func resetTVShuffleSessionFeedback() {
        TVShuffleSessionFeedbackRegistry.reset(for: self)
    }

    func noteTVUpNextPositionShown(_ upNextOffset: Int) {
        guard upNextOffset >= 0 else { return }
        TVShuffleSessionFeedbackRegistry.noteShownUpNextEnd(queueIndex + 1 + upNextOffset + 1, for: self)
    }

    func clearTVShownUpNextPositions() {
        TVShuffleSessionFeedbackRegistry.clearShownUpNext(for: self)
    }

    /// 一次批量通过目录 reader(或在无 reader 时主线程外批量目录查询)把有界随机窗口里的 id 转成 `Song`,
    /// 绝不在主线程同步读 SQLite 或逐条按 id 查库。
    private func batchSongsForTVShuffle(_ ids: [String]) async -> [String: Song] {
        let maxWindow = min(SmartShufflePolicy.defaultMaxArrangedCount + 64, LibraryScale.maxMaterializedRows)
        let unique = Array(Set(ids).prefix(maxWindow))
        guard !unique.isEmpty else { return [:] }
        if let reader = readableCatalogReader {
            if let fetched = try? await reader.songs(ids: unique, visibility: .visible) {
                return Dictionary(fetched.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            }
        }
        if let catalog = caughtUpCatalog {
            let fetched = await Task.detached(priority: .userInitiated) {
                (try? catalog.readingOneVersion { try $0.queueWindowSongs(ids: unique) }.value) ?? [:]
            }.value
            if !fetched.isEmpty { return fetched }
        }
        return [:]
    }

    /// 主线程即时打乱(纯内存无 I/O); 非「完全随机」档位的加权与防扎堆随后由 `scheduleTVSmartShuffleArrangement`
    /// 在主线程外对有界窗口异步计算并应用。
    func smartShuffledPositions(
        _ positions: [Int],
        songIDs: [String],
        leading lead: Int? = nil
    ) -> [Int] {
        let links = library.shuffleLinkGraph
        if links.isEmpty {
            var order = positions.shuffled()
            if let lead, let position = order.firstIndex(of: lead) {
                order.remove(at: position)
                order.insert(lead, at: 0)
            }
            return order
        }
        return ShuffleLinkPolicy.shuffled(
            positions,
            graph: links,
            id: { songIDs.indices.contains($0) ? songIDs[$0] : nil },
            leading: lead,
            shuffle: { $0.shuffled() }
        )
    }

    /// 非「完全随机」档位下, 在主线程外通过 reader 一次批量读取有界窗口歌曲, 计算抽歌权重(可选)并做防扎堆与过渡重排。
    func scheduleTVSmartShuffleArrangement(
        preservingLeadingCount: Int,
        previousSongID: String? = nil,
        applyWeighting: Bool = true
    ) {
        let preference = Self.shufflePreference
        guard shuffleEnabled, preference != .uniform else { return }
        let canonicalSnapshot = canonicalQueue
        let indicesSnapshot = queueCanonicalIndices
        let queueIndexSnapshot = queueIndex
        let playingSongSnapshot = queue.indices.contains(queueIndexSnapshot) ? queue[queueIndexSnapshot] : nil
        let clampedFrozen = max(queueIndexSnapshot + 1, min(preservingLeadingCount, indicesSnapshot.count))
        guard indicesSnapshot.count - clampedFrozen > 1 else { return }

        let linkGraph = library.shuffleLinkGraph
        let feedback = TVShuffleSessionFeedbackRegistry.feedback(for: self)
        let neededIDs = Self.windowSongIDs(
            positions: indicesSnapshot,
            songIDs: canonicalSnapshot,
            preservingLeadingCount: clampedFrozen,
            extraID: previousSongID
        )
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let songsByID = await self.batchSongsForTVShuffle(neededIDs)
            guard !Task.isCancelled, !songsByID.isEmpty else { return }
            let weighting: ShuffleWeighting?
            if applyWeighting {
                let catalog = self.caughtUpCatalog
                    ?? self.library.authoritativeCatalogLookup?.catalog
                    ?? self.library.lookupOutsideTheModel?.catalog
                if let catalog {
                    weighting = await ShufflePlayCountStore.shared.weightingOutsideTheModel(
                        for: preference, library: self.library, catalog: catalog
                    )
                } else {
                    weighting = nil
                }
            } else {
                weighting = nil
            }
            guard !Task.isCancelled else { return }
            let arranged = await Task.detached(priority: .userInitiated) {
                Self.arrangeTVPositionsOffMain(
                    indicesSnapshot,
                    songIDs: canonicalSnapshot,
                    songsByID: songsByID,
                    preservingLeadingCount: clampedFrozen,
                    linkGraph: linkGraph,
                    weighting: weighting,
                    previousSongID: previousSongID,
                    feedback: feedback
                )
            }.value
            guard !Task.isCancelled,
                  self.shuffleEnabled,
                  Self.shufflePreference == preference,
                  self.canonicalQueue == canonicalSnapshot,
                  self.queueCanonicalIndices == indicesSnapshot,
                  self.queueIndex == queueIndexSnapshot,
                  (playingSongSnapshot == nil || (self.queue.indices.contains(self.queueIndex) && self.queue[self.queueIndex] == playingSongSnapshot)),
                  arranged != indicesSnapshot else { return }
            self.queueCanonicalIndices = arranged
            self.queue = arranged.map { canonicalSnapshot[$0] }
            self.refreshUpNext()
        }
        TVShuffleSessionFeedbackRegistry.setArrangementTask(task, for: self)
    }

    /// 非「完全随机」档位下, 手动早跳后立即记下跳过反馈(避免连续早跳取消上一个任务导致反馈丢失),
    /// 再于后台对未展示给用户的后续有界窗口重排, 应用前核对当前播放位置不变。
    func scheduleTVManualSkipSteering(
        skippedSongID: String,
        listenedSeconds: Double,
        duration: Double
    ) {
        let preference = Self.shufflePreference
        guard shuffleEnabled,
              preference != .uniform,
              SmartShuffleSessionFeedback.isEarlySkip(listenedSeconds: listenedSeconds, duration: duration),
              queueCanonicalIndices.indices.contains(queueIndex) else { return }

        var synchronousFeedback: SmartShuffleSessionFeedback?
        if let skippedSong = library.unobservedVisibleSong(id: skippedSongID) {
            var resolver = ShuffleArtistKeyResolver()
            let descriptor = SmartShuffleTrackDescriptor.make(from: skippedSong, resolver: &resolver)
            synchronousFeedback = TVShuffleSessionFeedbackRegistry.recordEarlySkip(descriptor, for: self)
        }

        let canonicalSnapshot = canonicalQueue
        let indicesSnapshot = queueCanonicalIndices
        let queueIndexSnapshot = queueIndex
        let playingSongSnapshot = queue.indices.contains(queueIndexSnapshot) ? queue[queueIndexSnapshot] : nil
        let frozen = min(
            indicesSnapshot.count,
            TVShuffleSessionFeedbackRegistry.protectedUpcomingPrefixEnd(after: queueIndexSnapshot, for: self)
        )
        guard indicesSnapshot.count - frozen > 1 else { return }

        let linkGraph = library.shuffleLinkGraph
        let neededIDs = Self.windowSongIDs(
            positions: indicesSnapshot,
            songIDs: canonicalSnapshot,
            preservingLeadingCount: frozen,
            extraID: synchronousFeedback == nil ? skippedSongID : nil
        )
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let songsByID = await self.batchSongsForTVShuffle(neededIDs)
            let feedback: SmartShuffleSessionFeedback
            if let synchronousFeedback {
                feedback = synchronousFeedback
            } else if let skippedSong = songsByID[skippedSongID] {
                var resolver = ShuffleArtistKeyResolver()
                let skippedDescriptor = SmartShuffleTrackDescriptor.make(from: skippedSong, resolver: &resolver)
                feedback = TVShuffleSessionFeedbackRegistry.recordEarlySkip(skippedDescriptor, for: self)
            } else {
                return
            }
            guard !Task.isCancelled, !songsByID.isEmpty else { return }
            let arranged = await Task.detached(priority: .userInitiated) {
                Self.arrangeTVPositionsOffMain(
                    indicesSnapshot,
                    songIDs: canonicalSnapshot,
                    songsByID: songsByID,
                    preservingLeadingCount: frozen,
                    linkGraph: linkGraph,
                    weighting: nil,
                    previousSongID: nil,
                    feedback: feedback
                )
            }.value
            guard !Task.isCancelled,
                  self.shuffleEnabled,
                  Self.shufflePreference == preference,
                  self.canonicalQueue == canonicalSnapshot,
                  self.queueCanonicalIndices == indicesSnapshot,
                  self.queueIndex == queueIndexSnapshot,
                  (playingSongSnapshot == nil || (self.queue.indices.contains(self.queueIndex) && self.queue[self.queueIndex] == playingSongSnapshot)),
                  arranged != indicesSnapshot else { return }
            self.queueCanonicalIndices = arranged
            self.queue = arranged.map { canonicalSnapshot[$0] }
            self.refreshUpNext()
        }
        TVShuffleSessionFeedbackRegistry.setArrangementTask(task, for: self)
    }

    private static func windowSongIDs(
        positions: [Int],
        songIDs: [String],
        preservingLeadingCount: Int,
        extraID: String?
    ) -> [String] {
        let start = max(0, preservingLeadingCount - SmartShufflePolicy.historySeedWindow)
        let end = min(positions.count, preservingLeadingCount + SmartShufflePolicy.defaultMaxArrangedCount + 64)
        var ids: [String] = []
        ids.reserveCapacity((end - start) + (extraID == nil ? 0 : 1))
        if let extraID { ids.append(extraID) }
        for idx in start..<end {
            let pos = positions[idx]
            if songIDs.indices.contains(pos) { ids.append(songIDs[pos]) }
        }
        return ids
    }

    private nonisolated static func arrangeTVPositionsOffMain(
        _ positions: [Int],
        songIDs: [String],
        songsByID: [String: Song],
        preservingLeadingCount: Int,
        linkGraph: ShuffleLinkGraph,
        weighting: ShuffleWeighting?,
        previousSongID: String?,
        feedback: SmartShuffleSessionFeedback
    ) -> [Int] {
        var working = positions
        let clampedFrozen = max(0, min(preservingLeadingCount, working.count))
        if let weighting, working.count - clampedFrozen > 1 {
            let windowEnd = min(working.count, clampedFrozen + SmartShufflePolicy.defaultMaxArrangedCount)
            let window = Array(working[clampedFrozen..<windowEnd])
            var weightResolver = ShuffleArtistKeyResolver()
            let shuffleWeighted: ([Int]) -> [Int] = { heads in
                guard heads.count > 1 else { return heads }
                let headWeights = heads.map { pos -> Double in
                    guard songIDs.indices.contains(pos) else { return weighting.defaultWeight }
                    return weighting.weight(of: songsByID[songIDs[pos]], resolver: &weightResolver)
                }
                var rng = SystemRandomNumberGenerator()
                return WeightedShufflePolicy.shuffled(
                    Array(heads.indices),
                    weight: { headWeights[$0] },
                    using: &rng
                ).map { heads[$0] }
            }
            let reweighted: [Int]
            if linkGraph.isEmpty {
                reweighted = shuffleWeighted(window)
            } else {
                reweighted = ShuffleLinkPolicy.shuffled(
                    window,
                    graph: linkGraph,
                    id: { songIDs.indices.contains($0) ? songIDs[$0] : nil },
                    shuffle: shuffleWeighted
                )
            }
            working.replaceSubrange(clampedFrozen..<windowEnd, with: reweighted)
        }
        var resolver = ShuffleArtistKeyResolver()
        let context = previousSongID
            .flatMap { songsByID[$0] }
            .map { SmartShuffleTrackDescriptor.make(from: $0, resolver: &resolver) }
        return SmartShufflePolicy.arrange(
            working,
            preservingLeadingCount: clampedFrozen,
            linkGraph: linkGraph,
            previousContext: context,
            feedback: feedback,
            maxArrangedCount: SmartShufflePolicy.defaultMaxArrangedCount,
            descriptor: { pos in
                guard songIDs.indices.contains(pos),
                      let song = songsByID[songIDs[pos]] else { return nil }
                return SmartShuffleTrackDescriptor.make(from: song, resolver: &resolver)
            }
        )
    }
}
#endif
