#if os(iOS)
@preconcurrency import CarPlay
import Foundation
import Observation
import PrimuseKit

enum CarPlayNavigationStackPolicy {
    static let maximumDepth = 5

    enum Action: Equatable {
        case push
        case replaceTop
        case resetToRoot
    }

    static func action(currentDepth: Int) -> Action {
        if currentDepth > maximumDepth { return .resetToRoot }
        if currentDepth == maximumDepth { return .replaceTop }
        return .push
    }
}

enum CarPlayArtworkLoadPolicy {
    static let maximumEagerArtworkCount = 64

    static func shouldLoad(index: Int, budget: Int = maximumEagerArtworkCount) -> Bool {
        index >= 0 && index < max(0, budget)
    }
}

/// 车机上那几份按内容列的表 —— 专辑 A–Z、歌曲 A–Z、喜欢的专辑、环境音、有声书架与本机播客节目上的书、打开的文件夹
/// 这一层的歌、打开的歌单 —— 在歌曲模型不在内存里时从曲库目录取(C2;两份艺人列表见 `CarPlayArtistLists`,写法相同)。
///
/// 模型在内存里时照旧在内存里取,一字不差。不在时用与内存里同一组、同一先后的目录查询,在主线程外跑;每份列表记住最近
/// 一份答案(按目录与它的修订号认)。答不出(目录读不了、读失败)时给同一份列表的上一份,一份都没有时 nil:车机摆一行
/// 「正在准备」,不拿「答不出」当「没有」。答案到了、或答案依据的目录动了,`revision` 跟着变,车机的观察者据此重建;
/// 只在问过之后跟一次,车机不再问就不再跟。同一份列表同时只读一次:读的途中目录又动了,读完再按最新的读一次,
/// 扫描期间目录一秒动几回也不会排起一串整表查询。
@MainActor
@Observable
final class CarPlayCatalogLists {
    /// 车机据此重建列表。
    private(set) var revision = 0
    @ObservationIgnored private var answers: [CarPlayCatalogList: Answer] = [:]
    /// 正在读的那一份按什么读的、读完要不要按更新的再读一次。
    @ObservationIgnored private var running: [CarPlayCatalogList: Pending] = [:]
    /// 答案是哪个目录的:换了目录(换了曲库)先清掉旧的,不拿别的曲库的列表顶。
    @ObservationIgnored private weak var answeredHost: LibraryCatalogHost?
    /// 正在跟的是哪个目录(一次性的观察,报过信就清掉);换了目录要在新的上面再跟。
    @ObservationIgnored private weak var watchedHost: LibraryCatalogHost?
    @ObservationIgnored private var watchGeneration = 0
    /// 记着的文件夹层,最近打开的在后:只留最近几层,一层层点下去不会一直攒着。
    @ObservationIgnored private var folderLists: [CarPlayCatalogList] = []
    /// 记着的歌单,同上(一张至多 5,000 首)。
    @ObservationIgnored private var playlistLists: [CarPlayCatalogList] = []
    /// 车机断开、内存吃紧时放掉记着的答案(它们只是缓存,再问时重读)。
    @ObservationIgnored nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    init() {
        for name in [Notification.Name.primuseCarPlaySceneDidDisconnect, .primuseMemoryPressure] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.forgetAnswers() }
            })
        }
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }
}

/// 车机的哪一份列表。
enum CarPlayCatalogList: Hashable, Sendable {
    case albumsByTitle
    case songsByTitle
    case likedAlbums(favorites: ObjectIdentifier)
    case ambient(limit: Int)
    case spokenWordShelf(SpokenWordCollection)
    case folderSongs(LibraryFolderNodeID)
    case albumSongs(String)
    case artistSongs(String)
    case playlistSongs(String)
    case smartPlaylistSongs(String)
}

extension CarPlayCatalogLists {
    static let shared = CarPlayCatalogLists()

    /// 车机 A–Z 列表与「喜欢」列表的上限(同以前)。
    nonisolated static let limit = 500

    /// 记着的文件夹层至多几层。
    static let rememberedFolderLevels = 6
    /// 记着的歌单至多几张(打开着的那张的歌本来就挂在车机的行上,多记的才多占内存)。
    static let rememberedPlaylists = 2

    /// 放掉记着的答案;正在读的照旧读完、记下。
    func forgetAnswers() {
        answers = [:]
        folderLists = []
        playlistLists = []
    }

    enum Value: Sendable {
        case albums([Album])
        case songs([Song])
        case spokenWordShelf(CarPlaySpokenWordShelf)
    }

    struct Answer {
        let key: [UInt64]
        let value: Value
    }

    struct Pending {
        var key: [UInt64]
        var newer: (key: [UInt64], compute: @Sendable (LibraryCatalogReader) async throws -> Value)?
    }

    // MARK: Lists

    /// 专辑 A–Z:按标题(`localizedCaseInsensitiveCompare`)的前 500 张。nil:此刻答不出。
    func albumsByTitle(in library: MusicLibrary) -> [Album]? {
        albums(.albumsByTitle, in: library, revisions: { [$0.albums, $0.everything] }) { reader in
            .albums(try await reader.read { try $0.firstAlbumsByTitle(limit: Self.limit) })
        }
    }

    /// 歌曲 A–Z:可见音乐按标题的前 500 首。规则同 `albumsByTitle(in:)`。
    func songsByTitle(in library: MusicLibrary) -> [Song]? {
        songs(.songsByTitle, in: library, revisions: { [$0.songs, $0.membership, $0.everything] }) { reader in
            .songs(try await reader.read { try $0.firstSongsByTitle(limit: Self.limit) })
        }
    }

    /// 喜欢的专辑:最近喜欢的在前(同 `likedAlbums(in:)`)的前 500 张,用收藏页同一个目录查询
    /// (`likedAlbums(likedOrder:unknownArtistName:)`,同一个键、同一个先后)。
    func likedAlbums(in library: MusicLibrary, favorites: LibraryFavoritesStore = .shared) -> [Album]? {
        let order = FavoriteCatalogLikes.likedOrder(favorites, .album)
        let unknown = String(localized: "unknown_artist")
        let liked = UInt64(truncatingIfNeeded: favorites.revision)
        return albums(.likedAlbums(favorites: ObjectIdentifier(favorites)), in: library,
                      revisions: { [$0.albums, $0.everything, liked] }) { reader in
            .albums(Array(try await reader.likedAlbums(likedOrder: order, unknownArtistName: unknown).prefix(Self.limit)))
        }
    }

    /// 环境音:可见的环境音按库内顺序的前 `limit` 段。
    func ambient(limit: Int, in library: MusicLibrary) -> [Song]? {
        songs(.ambient(limit: limit), in: library, revisions: { [$0.songs, $0.membership, $0.everything] }) { reader in
            .songs(try await reader.read { catalog in
                try Self.firstSongs(LibrarySongScope(kinds: [.ambient]), limit: limit, in: catalog)
            })
        }
    }

    /// 有声书架(或本机播客)上的书,与手机书架同一份:目录里分好的书(`spokenWordShelf`),不读整类章节,
    /// 章节再多也不截断;每次问都按此刻存下的进度更新。章节在点书时按书 id 读。nil:此刻答不出。
    func spokenWordShelf(
        _ collection: SpokenWordCollection, in library: MusicLibrary, store: SpokenWordStore = .shared
    ) -> CarPlaySpokenWordShelf? {
        let list = CarPlayCatalogList.spokenWordShelf(collection)
        let kind = SpokenWordCatalogShelf.kind(collection)
        let progress = SpokenWordBookProgressIndex.storedProgress(positions: store.positions, finishedAt: store.finishedAt)
        let value = answer(list, in: library, revisions: { [$0.books, $0.songs, $0.membership, $0.everything] }) { reader in
            let result = try await reader.read { try $0.spokenWordShelf(kind: kind, progress: progress) }
            return .spokenWordShelf(CarPlaySpokenWordShelf(index: result.index, coverSongsByBookID: result.coverSongsByBookID))
        }
        guard case .spokenWordShelf(var shelf)? = value else { return nil }
        if shelf.index.update(progress) > 0, let current = answers[list] {
            answers[list] = Answer(key: current.key, value: .spokenWordShelf(shelf))
        }
        return shelf
    }

    /// 打开的文件夹这一层的歌(碟号、曲号、标题排好),只读紧凑列在主线程外排序并按车机上限有界物化。
    func folderSongs(_ nodeID: LibraryFolderNodeID, in library: MusicLibrary,
                     folders: CarPlayFolderLibrary = .shared) -> [Song]? {
        guard let index = folders.index else { return nil }
        let indexRevision = UInt64(truncatingIfNeeded: folders.revision)
        let limit = max(1, min(CPListTemplate.maximumItemCount, LibraryScale.maxMaterializedRows))
        return songs(.folderSongs(nodeID), in: library,
                     revisions: { [indexRevision, $0.songs, $0.membership, $0.everything] }) { reader in
            .songs(try await CarPlayFolderLibrary.catalogSongs(
                in: nodeID, scope: .direct, index: index, reader: reader, limit: limit
            ))
        }
    }

    func albumSongs(_ id: String, in library: MusicLibrary) -> [Song]? {
        let visible = UInt64(truncatingIfNeeded: library.visibleSongCollectionRevision)
        return songs(.albumSongs(id), in: library, revisions: { [$0.songs, $0.albums, $0.everything, visible] }) { _ in
            guard let rows = await library.albumSongsOffTheMain(id) else { throw LibraryCatalogReaderError.unavailable }
            return .songs(rows)
        }
    }

    func artistSongs(_ id: String, in library: MusicLibrary) -> [Song]? {
        let visible = UInt64(truncatingIfNeeded: library.visibleSongCollectionRevision)
        let credits = library.albumArtistCreditsRevision
        return songs(.artistSongs(id), in: library, revisions: { [$0.songs, $0.artists, $0.albums, $0.everything, visible, credits] }) { _ in
            guard let rows = await library.artistSongsOffTheMain(id) else { throw LibraryCatalogReaderError.unavailable }
            let nonMusic = await library.nonMusicSongIDs
            return .songs(rows.filter { !nonMusic.contains($0.id) }
                .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending })
        }
    }

    /// 一张歌单的歌,照手机歌单页上选的排序排(`MusicLibrary.playlistDisplayOrder`:「我喜欢」没选过时最近加的在前,
    /// 置顶的在最前),至多 5,000 首,行在主线程外读(`playlistSongsOffTheMain`)。成员、置顶、排序、可见范围变了就重读。
    func playlistSongs(_ playlistID: String, in library: MusicLibrary, defaults: UserDefaults = .standard) -> [Song]? {
        let order = library.playlistDisplayOrder(playlistID, defaults: defaults)
        var arrangement = Hasher()
        arrangement.combine(order)
        arrangement.combine(library.pinnedSongIDs(forPlaylist: playlistID))
        arrangement.combine(library.disabledPlaybackSourceIDs)
        if order.songSortOrder?.criterion == .playCount { arrangement.combine(PlayHistoryStore.shared.playCountsVersion) }
        let playlistKey = [library.playlistMembershipRevision, library.localPodcastContentRevision,
                           UInt64(truncatingIfNeeded: library.visibleSongCollectionRevision),
                           UInt64(truncatingIfNeeded: arrangement.finalize())]
        return songs(.playlistSongs(playlistID), in: library,
                     revisions: { [$0.songs, $0.membership, $0.everything] + playlistKey }) { _ in
            guard let songs = await library.playlistSongsOffTheMain(playlistID, order: order) else {
                throw LibraryCatalogReaderError.unavailable
            }
            return .songs(songs)
        }
    }

    /// 一张智能歌单命中的歌,照它自己的排序与条数上限(随机排序时每算一次洗一次牌),至多 5,000 首:命中的 id 在目录上
    /// 匹配(`SmartPlaylistEngine`,主线程外),歌按 id 只取前 5,000 首(`visibleSongsOffTheMain`)。规则、曲库、可见范围
    /// 变了重算;规则读歌单成员、评分、播放历史或相对日期的,那些变了也重算。
    func smartPlaylistSongs(
        _ smartID: String, in library: MusicLibrary, history: PlayHistoryStore = .shared
    ) -> [Song]? {
        let smart = library.smartPlaylists.first { $0.id == smartID }
        var inputs = Hasher()
        inputs.combine(smart)
        inputs.combine(library.disabledPlaybackSourceIDs)
        if smart?.readsPlaylistMembership == true { inputs.combine(library.playlistMembershipRevision) }
        if smart?.readsRatings == true { inputs.combine(library.libraryReviewRevision) }
        if smart?.readsPlayStatistics == true { inputs.combine(history.playCountsVersion) }
        if smart?.usesRelativeDates == true { inputs.combine(Int(Date().timeIntervalSince1970 / 60)) }
        let smartKey = [UInt64(truncatingIfNeeded: library.visibleSongCollectionRevision),
                        UInt64(truncatingIfNeeded: inputs.finalize())]
        return songs(.smartPlaylistSongs(smartID), in: library,
                     revisions: { [$0.songs, $0.membership, $0.everything] + smartKey }) { _ in
            guard let smart else { return .songs([]) }
            guard let ids = await SmartPlaylistEngine.matchedSongIDsReportingFailure(smart, in: library, history: history),
                  let songs = await library.visibleSongsOffTheMain(ids: ids) else {
                throw LibraryCatalogReaderError.unavailable
            }
            return .songs(songs)
        }
    }

    // MARK: Engine

    private func albums(
        _ list: CarPlayCatalogList, in library: MusicLibrary, revisions: (LibraryCatalogRevisions) -> [UInt64],
        compute: @escaping @Sendable (LibraryCatalogReader) async throws -> Value
    ) -> [Album]? {
        guard case .albums(let albums)? = answer(list, in: library, revisions: revisions, compute: compute) else { return nil }
        return albums
    }

    private func songs(
        _ list: CarPlayCatalogList, in library: MusicLibrary, revisions: (LibraryCatalogRevisions) -> [UInt64],
        compute: @escaping @Sendable (LibraryCatalogReader) async throws -> Value
    ) -> [Song]? {
        guard case .songs(let songs)? = answer(list, in: library, revisions: revisions, compute: compute) else { return nil }
        return songs
    }

    private func answer(
        _ list: CarPlayCatalogList, in library: MusicLibrary, revisions: (LibraryCatalogRevisions) -> [UInt64],
        compute: @escaping @Sendable (LibraryCatalogReader) async throws -> Value
    ) -> Value? {
        guard let host = library.catalogHost else { return nil }
        if answeredHost !== host {
            running = [:]
            answers = [:]
            answeredHost = host
        }
        watch(host, library: library)
        let previous = answers[list]
        // 目录此刻读得了才查:读不了时先给上一份(没有就是 nil),等 `watch` 报信再问。
        guard host.revisions.isReadable else { return previous?.value }
        let key = revisions(host.revisions)
        if previous?.key == key { return previous?.value }
        if var pending = running[list] {
            if pending.key != key {
                pending.newer = (key, compute)
                running[list] = pending
            }
        } else {
            start(list, key: key, compute: compute, host: host)
        }
        return previous?.value
    }

    private func start(
        _ list: CarPlayCatalogList, key: [UInt64], compute: @escaping @Sendable (LibraryCatalogReader) async throws -> Value,
        host: LibraryCatalogHost
    ) {
        running[list] = Pending(key: key)
        let reader = host.reader
        Task { [weak self, weak host] in
            let value: Value?
            do {
                value = try await compute(reader)
            } catch {
                plog("🚗 CarPlay \(list) catalog read failed (\(error)); keeping the last answer")
                value = nil
            }
            guard let self, let host, self.answeredHost === host, let pending = self.running[list] else { return }
            self.running[list] = nil
            // 答不出(读失败)不记、不报信:车机照旧摆上一份或「正在准备」,目录再动时重问。
            if let value {
                self.answers[list] = Answer(key: key, value: value)
                self.rememberRecent(list)
                self.revision &+= 1
            }
            if let newer = pending.newer { self.start(list, key: newer.key, compute: newer.compute, host: host) }
        }
    }

    /// 文件夹层与歌单只记最近打开的几份,更早的放掉。
    private func rememberRecent(_ list: CarPlayCatalogList) {
        switch list {
        case .folderSongs: folderLists = recent(folderLists, adding: list, keeping: Self.rememberedFolderLevels)
        case .playlistSongs, .smartPlaylistSongs, .albumSongs, .artistSongs:
            playlistLists = recent(playlistLists, adding: list, keeping: Self.rememberedPlaylists)
        default: break
        }
    }

    private func recent(_ lists: [CarPlayCatalogList], adding list: CarPlayCatalogList, keeping limit: Int) -> [CarPlayCatalogList] {
        var lists = lists.filter { $0 != list } + [list]
        while lists.count > limit { answers[lists.removeFirst()] = nil }
        return lists
    }

    /// 问过之后跟一次答案依据的东西:目录能不能读、几个修订号、喜欢的账本。变了就让车机重建(重建时再问,问的时候
    /// 再跟);模型已经装回来时不必。
    private func watch(_ host: LibraryCatalogHost, library: MusicLibrary) {
        guard watchedHost !== host else { return }
        watchedHost = host
        watchGeneration &+= 1
        let generation = watchGeneration
        withObservationTracking {
            _ = host.revisions.isReadable
            _ = host.revisions.songs
            _ = host.revisions.membership
            _ = host.revisions.albums
            _ = host.revisions.books
            _ = host.revisions.everything
            _ = LibraryFavoritesStore.shared.revision
        } onChange: { [weak self, weak library] in
            Task { @MainActor [weak self, weak library] in
                guard let self else { return }
                if self.watchGeneration == generation { self.watchedHost = nil }
                guard library != nil else { return }
                self.revision &+= 1
            }
        }
    }

    // MARK: Reads

    /// 模型在内存里时车机原来那条路:目录可读时直接在目录上取(一次有界的查询,结果与在内存数组上挑一样);
    /// 目录不能读或读失败返回 nil,调用方照旧在内存里的整库上挑。
    static func fromCatalog<T>(_ list: String, _ library: MusicLibrary, _ body: (LibraryCatalog) throws -> T) -> T? {
        guard let host = library.catalogHost, host.revisions.isReadable,
              let catalog = host.mirror.readableCatalog else { return nil }
        do {
            return try body(catalog)
        } catch {
            plog("🚗 CarPlay \(list) catalog read failed (\(error)); using the in-memory library")
            return nil
        }
    }

    /// 范围里按库内顺序的前 `limit` 首,读够就停。
    nonisolated static func firstSongs(_ scope: LibrarySongScope, limit: Int, in catalog: LibraryCatalog) throws -> [Song] {
        guard limit > 0 else { return [] }
        var songs: [Song] = []
        try catalog.forEachSong(scope) { _, song in
            songs.append(song)
            return songs.count < limit
        }
        return songs
    }
}

/// 车机书架上的书(带进度)与每本书画封面用的那首。
struct CarPlaySpokenWordShelf: Sendable {
    var index: SpokenWordBookProgressIndex
    // crash-pattern: allow library-array-property one cover song per book capped by LibraryScale.maxMaterializedRows
    let coverSongsByBookID: [String: Song]

    var books: [SpokenWordBook] { index.books }
}

struct CarPlayNowPlayingNavigationAvailability: Equatable, Sendable {
    let hasAlbum: Bool
    let hasArtist: Bool
    let hasLinkedArtists: Bool

    static let empty = Self(hasAlbum: false, hasArtist: false, hasLinkedArtists: false)
}

/// Resolves Now Playing album/artist navigation availability off the main actor
/// and caches by song + catalog revision so `currentNowPlayingSignature()` never
/// performs synchronous SQLite lookups on `@MainActor`.
@MainActor
final class CarPlayNowPlayingNavigationCache {
    struct Key: Equatable, Sendable {
        let songID: String
        let albumID: String?
        let artistID: String?
        let artistName: String?
        let albumsRevision: UInt64
        let artistsRevision: UInt64
        let everythingRevision: UInt64
        let songReplacementToken: UUID
        let disabledSources: Set<String>
    }

    private var cachedKey: Key?
    private var cachedValue: CarPlayNowPlayingNavigationAvailability = .empty
    private var inFlightKey: Key?
    private var resolveTask: Task<Void, Never>?

    func key(for song: Song, in library: MusicLibrary) -> Key {
        let revisions = library.catalogHost?.revisions
        return Key(
            songID: song.id,
            albumID: song.albumID,
            artistID: song.artistID,
            artistName: song.artistName,
            albumsRevision: revisions?.albums ?? 0,
            artistsRevision: revisions?.artists ?? 0,
            everythingRevision: revisions?.everything ?? 0,
            songReplacementToken: library.songReplacementToken,
            disabledSources: library.disabledSourceIDs
        )
    }

    func availability(
        for song: Song?,
        in library: MusicLibrary,
        onResolved: @escaping @MainActor () -> Void
    ) -> CarPlayNowPlayingNavigationAvailability {
        guard let song else {
            cancel()
            cachedKey = nil
            cachedValue = .empty
            return .empty
        }
        let targetKey = key(for: song, in: library)
        if cachedKey == targetKey {
            return cachedValue
        }
        if inFlightKey != targetKey {
            resolveTask?.cancel()
            inFlightKey = targetKey
            let candidateNames = library.artistNames(for: song)
            let candidateIDs = Self.candidateArtistIDs(from: candidateNames)
            resolveTask = Task { @MainActor [weak self, weak library] in
                guard let self, let library else { return }
                let resolved = await Self.resolve(
                    song: song,
                    candidateNames: candidateNames,
                    candidateIDs: candidateIDs,
                    in: library
                )
                guard !Task.isCancelled, self.inFlightKey == targetKey else { return }
                self.inFlightKey = nil
                self.resolveTask = nil
                let changed = self.cachedKey != targetKey || self.cachedValue != resolved
                self.cachedKey = targetKey
                self.cachedValue = resolved
                if changed { onResolved() }
            }
        }
        return cachedKey?.songID == song.id ? cachedValue : .empty
    }

    func cancel() {
        resolveTask?.cancel()
        resolveTask = nil
        inFlightKey = nil
    }

    static func resolve(
        song: Song,
        candidateNames: [String]? = nil,
        candidateIDs: [String]? = nil,
        in library: MusicLibrary
    ) async -> CarPlayNowPlayingNavigationAvailability {
        let names = candidateNames ?? library.artistNames(for: song)
        let ids = candidateIDs ?? Self.candidateArtistIDs(from: names)
        if let host = library.catalogHost, host.revisions.isReadable {
            let albumID = song.albumID
            let artistID = song.artistID
            if let resolved = try? await host.reader.read({ catalog -> CarPlayNowPlayingNavigationAvailability in
                let hasAlbum = albumID.flatMap { try? catalog.visibleAlbum(id: $0) } != nil
                let hasArtist = artistID.flatMap { try? catalog.visibleArtist(id: $0) } != nil
                var hasLinked = hasArtist
                if !hasLinked {
                    for id in ids {
                        if (try? catalog.visibleArtist(id: id)) != nil {
                            hasLinked = true
                            break
                        }
                    }
                }
                if !hasLinked {
                    for name in names {
                        if let matches = try? catalog.visibleArtistCandidates(named: name), !matches.isEmpty {
                            hasLinked = true
                            break
                        }
                    }
                }
                return CarPlayNowPlayingNavigationAvailability(
                    hasAlbum: hasAlbum,
                    hasArtist: hasArtist,
                    hasLinkedArtists: hasLinked
                )
            }) {
                return resolved
            }
        }
        let hasAlbum = song.albumID.flatMap { library.visibleAlbum(id: $0) } != nil
        let hasArtist = song.artistID.flatMap { library.visibleArtist(id: $0) } != nil
        let hasLinked = hasArtist || !library.linkedArtists(for: song).isEmpty
        return CarPlayNowPlayingNavigationAvailability(
            hasAlbum: hasAlbum,
            hasArtist: hasArtist,
            hasLinkedArtists: hasLinked
        )
    }

    /// 点「前往专辑 / 艺人」时要推的页。按钮亮不亮是 `resolve` 在后台读目录定的，点下去也走同一条路：
    /// 内存那条（`visibleAlbum(id:)`、`linkedArtists(for:)`）在目录暂停应答、整份替换时只答 nil，按钮亮着点了没反应。
    struct Targets: Sendable {
        let album: Album?
        let artists: [Artist]
    }

    static func targets(for song: Song, in library: MusicLibrary) async -> Targets {
        let names = library.artistNames(for: song)
        // 每个署名：整名的 id、拆开的各段 id（同 `linkedArtists(for:)`）。
        let lookups = names.map { name in
            (name: name,
             id: MusicLibrary.hashID(ArtistIdentityPolicy.groupingKey(name)),
             pieceIDs: ArtistLinkResolutionPolicy.fallbackPieces(of: name)
                .map { MusicLibrary.hashID(ArtistIdentityPolicy.groupingKey($0)) })
        }
        if let host = library.catalogHost, host.revisions.isReadable {
            let albumID = song.albumID
            let artistID = song.artistID
            let read = try? await host.reader.read { catalog -> Targets in
                var artists: [Artist] = []
                for lookup in lookups {
                    // 同 `resolve`：有候选就算有（写法一致的优先）。
                    let candidates = (try? catalog.visibleArtistCandidates(named: lookup.name)) ?? []
                    let named = candidates.first { $0.name.localizedCaseInsensitiveCompare(lookup.name) == .orderedSame }
                        ?? candidates.first
                    if let artist = (try? catalog.visibleArtist(id: lookup.id)) ?? named {
                        artists.append(artist)
                    } else {
                        artists += lookup.pieceIDs.compactMap { try? catalog.visibleArtist(id: $0) }
                    }
                }
                if artists.isEmpty, let artistID, let artist = try? catalog.visibleArtist(id: artistID) {
                    artists = [artist]
                }
                var seen = Set<String>()
                return Targets(album: albumID.flatMap { try? catalog.visibleAlbum(id: $0) },
                               artists: artists.filter { seen.insert($0.id).inserted })
            }
            if let read, read.album != nil || !read.artists.isEmpty { return read }
        }
        let artists = library.linkedArtists(for: song)
        let byID = artists.isEmpty ? song.artistID.flatMap { library.visibleArtist(id: $0) } : nil
        return Targets(album: library.linkedAlbum(for: song), artists: byID.map { [$0] } ?? artists)
    }

    private static func candidateArtistIDs(from names: [String]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for name in names {
            let primary = MusicLibrary.hashID(ArtistIdentityPolicy.groupingKey(name))
            if seen.insert(primary).inserted { result.append(primary) }
            for piece in ArtistLinkResolutionPolicy.fallbackPieces(of: name) {
                let id = MusicLibrary.hashID(ArtistIdentityPolicy.groupingKey(piece))
                if seen.insert(id).inserted { result.append(id) }
            }
        }
        return result
    }
}

/// Caches the first N visible member song IDs per playlist and resolves the
/// first N visible songs off `@MainActor` so CarPlay automatic playlist covers
/// and artwork subscriptions skip disabled-source members without synchronous
/// SQLite queries on the main actor.
@MainActor
enum CarPlayPlaylistArtworkMemberCache {
    private struct Key: Equatable {
        let libraryID: ObjectIdentifier
        let playlistID: String
        let playlistRevision: UInt64
        let localPodcastRevision: UInt64
        let pinnedOrderSignature: String
        let songRevision: Int
        let catalogSongsRevision: UInt64
        let disabledSources: Set<String>
    }

    private static var entries: [String: (key: Key, songIDs: Set<String>)] = [:]
    private static let nonPodcastKinds = LibraryCatalogContentKind.libraryKinds.subtracting([.podcast])

    private static func makeKey(playlistID: String, in library: MusicLibrary) -> Key {
        Key(
            libraryID: ObjectIdentifier(library),
            playlistID: playlistID,
            playlistRevision: library.playlistMembershipRevision,
            localPodcastRevision: library.localPodcastContentRevision,
            pinnedOrderSignature: library.pinnedSongIDs(forPlaylist: playlistID).joined(separator: ","),
            songRevision: library.visibleSongCollectionRevision,
            catalogSongsRevision: library.catalogHost?.revisions.songs ?? 0,
            disabledSources: library.disabledSourceIDs
        )
    }

    private static func orderedMemberIDs(forPlaylistID playlistID: String, in library: MusicLibrary) -> [String] {
        if playlistID != MusicLibrary.likedSongsPlaylistID {
            return library.playlistMemberIDs(playlistID)
        }
        let raw = library.rawSongIDs(forPlaylist: playlistID)
        let pinned = library.pinnedSongIDs(forPlaylist: playlistID)
        return pinned.isEmpty ? raw : PlaylistPinnedSongsPolicy.pinnedFirst(raw, pinned: pinned) { $0 }
    }

    static func cachedVisibleSongIDs(forPlaylistID playlistID: String, in library: MusicLibrary) -> Set<String>? {
        let key = makeKey(playlistID: playlistID, in: library)
        guard let entry = entries[playlistID], entry.key == key else { return nil }
        return entry.songIDs
    }

    static func store(_ songIDs: Set<String>, forPlaylistID playlistID: String, in library: MusicLibrary) {
        if entries.count >= 256 { entries.removeAll(keepingCapacity: true) }
        entries[playlistID] = (makeKey(playlistID: playlistID, in: library), songIDs)
    }

    static func removeAll() {
        entries.removeAll(keepingCapacity: false)
    }

    static func resolveVisibleSongs(
        forPlaylistID playlistID: String,
        limit: Int = 12,
        in library: MusicLibrary
    ) async -> [Song] {
        guard limit > 0 else { return [] }
        let key = makeKey(playlistID: playlistID, in: library)
        let orderedIDs = orderedMemberIDs(forPlaylistID: playlistID, in: library)
        guard !orderedIDs.isEmpty else {
            store([], forPlaylistID: playlistID, in: library)
            return []
        }

        let isLikedSongs = playlistID == MusicLibrary.likedSongsPlaylistID
        let scope = isLikedSongs
            ? LibrarySongScope(kinds: nonPodcastKinds, includesDisabledSources: false)
            : LibrarySongScope(includesDisabledSources: false)
        let lookup = library.authoritativeCatalogLookup ?? library.lookupOutsideTheModel
        let visibility = library.songVisibility
        let read: [Song]?
        if let host = library.catalogHost, host.revisions.isReadable {
            read = try? await host.reader.read { catalog -> [Song] in
                try Self.collectVisibleSongs(
                    orderedIDs: orderedIDs,
                    limit: limit,
                    scope: scope,
                    isLikedSongs: isLikedSongs,
                    lookup: lookup,
                    visibility: visibility,
                    catalog: catalog
                )
            }
        } else if let lookup {
            read = try? await Task.detached(priority: .userInitiated) {
                try Self.collectVisibleSongs(
                    orderedIDs: orderedIDs,
                    limit: limit,
                    scope: scope,
                    isLikedSongs: isLikedSongs,
                    lookup: lookup,
                    visibility: visibility,
                    catalog: lookup.catalog
                )
            }.value
        } else {
            read = library.playlistSongs(playlistID, limit: limit)
        }
        // 没读成不是没有歌:空的一份不记,下次还问。
        guard let songs = read else { return [] }

        if makeKey(playlistID: playlistID, in: library) == key {
            store(Set(songs.map(\.id)), forPlaylistID: playlistID, in: library)
        }
        return songs
    }

    static func resolveVisibleSongIDs(
        forPlaylistID playlistID: String,
        limit: Int = 12,
        in library: MusicLibrary
    ) async -> Set<String> {
        guard limit > 0 else { return [] }
        let key = makeKey(playlistID: playlistID, in: library)
        if let entry = entries[playlistID], entry.key == key {
            return entry.songIDs
        }
        let orderedIDs = orderedMemberIDs(forPlaylistID: playlistID, in: library)
        guard !orderedIDs.isEmpty else {
            store([], forPlaylistID: playlistID, in: library)
            return []
        }

        let scope = playlistID == MusicLibrary.likedSongsPlaylistID
            ? LibrarySongScope(kinds: nonPodcastKinds, includesDisabledSources: false)
            : LibrarySongScope(includesDisabledSources: false)
        let resolved: Set<String>
        if let host = library.catalogHost, host.revisions.isReadable {
            guard let picked = try? await host.reader.read({ catalog -> [String] in
                var visibleOrdered: [String] = []
                visibleOrdered.reserveCapacity(limit)
                var start = 0
                let batchSize = 128
                while start < orderedIDs.count, visibleOrdered.count < limit {
                    let end = min(orderedIDs.count, start + batchSize)
                    let slice = orderedIDs[start..<end]
                    let visibleSet = try catalog.songIDs(slice, inScope: scope)
                    for id in slice where visibleSet.contains(id) {
                        visibleOrdered.append(id)
                        if visibleOrdered.count >= limit { break }
                    }
                    start = end
                }
                return visibleOrdered
            }) else { return [] }
            resolved = Set(picked)
        } else {
            // 那边读成了自己会记。
            return Set((await resolveVisibleSongs(forPlaylistID: playlistID, limit: limit, in: library)).map(\.id))
        }

        if makeKey(playlistID: playlistID, in: library) == key {
            store(resolved, forPlaylistID: playlistID, in: library)
        }
        return resolved
    }

    nonisolated private static func collectVisibleSongs(
        orderedIDs: [String],
        limit: Int,
        scope: LibrarySongScope,
        isLikedSongs: Bool,
        lookup: LibraryCatalogSongLookup?,
        visibility: LibrarySongVisibility,
        catalog: LibraryCatalog
    ) throws -> [Song] {
        var picked: [Song] = []
        picked.reserveCapacity(limit)
        var start = 0
        let batchSize = 128
        while start < orderedIDs.count, picked.count < limit {
            let end = min(orderedIDs.count, start + batchSize)
            let slice = Array(orderedIDs[start..<end])
            let batch: [Song]
            if !isLikedSongs, let lookup, let resolved = try? lookup.songs(ids: slice) {
                batch = resolved.compactMap { song in
                    guard let song, visibility.shows(song) else { return nil }
                    return song
                }
            } else {
                batch = try catalog.songs(ids: slice, scope: scope)
            }
            for song in batch {
                picked.append(song)
                if picked.count >= limit { break }
            }
            start = end
        }
        return picked
    }
}
#endif
