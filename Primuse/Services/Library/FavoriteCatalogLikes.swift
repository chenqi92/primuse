import Foundation
import Observation
import PrimuseKit

/// 收藏里的专辑与艺人,在歌曲模型不在内存里时从曲库目录对上喜欢的账本(S5e,6c 单元 4 U8b)。同内存里那两句:
/// - 专辑 = `likedAlbums(in: visibleAlbums)`:可见专辑按喜欢的键对上,按喜欢的先后(同一个先后保持专辑墙顺序);
/// - 艺人 = `likedArtists(in: favoriteArtistCandidates)`:全部艺人里对上的,再加只当过专辑艺人的(「群星」)——
///   按账本里记的名字算出艺人 id,问目录的专辑艺人(`visibleAlbumArtist(id:)`),不是可见曲目艺人、名字对得上
///   喜欢的键才算。
/// 结果与喜欢的条数同阶。读在主线程外;账本或目录变了时重读,读的时候照旧给上一份。
@MainActor
@Observable
final class FavoriteCatalogLikes {
    private(set) var answer: Answer?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var requestedKey: Key?
    @ObservationIgnored private var generation: UInt64 = 0

    init() {}
}

extension FavoriteCatalogLikes {
    struct Key: Equatable {
        let library: ObjectIdentifier
        let favoritesRevision: Int
        let disabledSources: Set<String>
        let albums: UInt64
        let artists: UInt64
        let everything: UInt64
    }

    struct Answer {
        let key: Key
        let albums: [Album]
        let artists: [Artist]
        /// 每读到一份新的加一(收藏顺序的缓存按它失效)。
        let generation: UInt64
    }
}

extension FavoriteCatalogLikes {
    /// 此刻该对上的那一份的键;曲库还不可用、目录读不了时 nil。
    static func key(library: MusicLibrary, favorites: LibraryFavoritesStore) -> Key? {
        guard library.isUsable, let revisions = library.catalogHost?.revisions,
              revisions.isReadable else { return nil }
        return Key(
            library: ObjectIdentifier(library), favoritesRevision: favorites.revision,
            disabledSources: library.disabledSourceIDs, albums: revisions.albums,
            artists: revisions.artists, everything: revisions.everything
        )
    }

    /// 最近读到的那一份(读它的视图在新的一份到了时重画);与此刻的账本、目录对不上时排期重读。
    /// 还一份都没读到、或此刻不该从目录答时 nil。
    func current(library: MusicLibrary, favorites: LibraryFavoritesStore) -> Answer? {
        guard let key = Self.key(library: library, favorites: favorites) else { return nil }
        let answer = self.answer
        if answer?.key != key, requestedKey != key { refresh(key, library: library, favorites: favorites) }
        // 另一个曲库对出来的不算。
        return answer?.key.library == key.library ? answer : nil
    }

    /// 与此刻的账本、目录对得上的那一份,没有就读到它为止(跟着喜欢挪收藏顺序时用:要的是包含刚收藏的那一份)。
    /// 目录答不了时 nil。
    func fresh(library: MusicLibrary, favorites: LibraryFavoritesStore) async -> Answer? {
        for _ in 0..<3 {
            guard let key = Self.key(library: library, favorites: favorites) else { return nil }
            if let answer, answer.key == key { return answer }
            if requestedKey != key { refresh(key, library: library, favorites: favorites) }
            await task?.value
            guard !Task.isCancelled, let current = Self.key(library: library, favorites: favorites) else { return nil }
            if let answer, answer.key == current { return answer }
            if current == key, task == nil { return nil }
        }
        return nil
    }

    /// 同一时刻只读一份:上一份还在读时只记下要的键,读完按那时最新的键再读,不另起一份排在后面。曲库一批批提交
    /// (大曲库扫描入库一两秒一批)时键每批都变,以前每批各起一份整表读,在连接池前排成一长串,把别处的读也压住。
    /// 切源或改收藏时丢掉在途的旧答案；扫描连续写入时仍可展示中间结果。
    private func refresh(_ key: Key, library: MusicLibrary, favorites: LibraryFavoritesStore) {
        requestedKey = key
        guard task == nil else { return }
        task = Task { [weak self] in
            var reading = key
            while true {
                let ledger = favorites.ledger
                #if DEBUG
                if let hook = Self.readWillStartForTesting { await hook() }
                #endif
                let read = await Self.read(library: library, ledger: ledger, unknown: String(localized: "unknown_artist"))
                guard let self else { return }
                guard self.requestedKey?.library == reading.library,
                      let current = Self.key(library: library, favorites: favorites) else {
                    self.requestedKey = nil
                    break
                }
                if reading.disabledSources != current.disabledSources || reading.favoritesRevision != current.favoritesRevision {
                    self.requestedKey = current
                } else if let read {
                    self.generation &+= 1
                    self.answer = Answer(key: reading, albums: read.albums, artists: read.artists, generation: self.generation)
                }
                guard let next = self.requestedKey, next != reading else {
                    if read == nil { self.requestedKey = nil }
                    break
                }
                reading = next
            }
            self?.task = nil
        }
    }

    #if DEBUG
    /// 测试用:每读一份之前调一次(可以在这里停住,让一份读一直「在读」)。
    static var readWillStartForTesting: (@MainActor () async -> Void)?
    #endif

    /// 同 `LibraryFavoritesStore.likedAlbums(in:)` 的先后:账本里生效的,最近喜欢的在前。
    static func likedOrder(_ favorites: LibraryFavoritesStore, _ kind: LibraryFavoriteKind) -> [String: Int] {
        Dictionary(
            favorites.ledger.active(kind).enumerated().map { ($0.element.id, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    private static func read(
        library: MusicLibrary, ledger: LibraryFavoriteLedger, unknown: String
    ) async -> (albums: [Album], artists: [Artist])? {
        guard let reader = library.readableCatalogReader else { return nil }
        do {
            return try await reader.read { catalog in
                let liked = ledger.active(.album)
                var albums: [Album] = []
                if !liked.isEmpty {
                    let keys = try catalog.favoriteAlbumKeys(liked, unknownArtistName: unknown).keys
                    let page = LibraryScale.maxMaterializedRows
                    for start in stride(from: 0, to: keys.count, by: page) {
                        let end = min(keys.count, start + page)
                        albums += try catalog.albums(keys: keys[start..<end], visibleCounts: true)
                    }
                }

                var artists: [Artist] = []
                for favorite in ledger.active(.artist) {
                    // 曲目艺人与纯专辑艺人共用规范化名字的 id，前者优先。
                    let key = ArtistIdentityPolicy.groupingKey(favorite.artistName)
                    let id = LibraryGroupingReference.hashID(key.isEmpty ? ArtistIdentityPolicy.groupingKey(unknown) : key)
                    let artist = try catalog.visibleArtist(id: id) ?? catalog.visibleAlbumArtist(id: id)
                    guard let artist, LibraryFavoriteKey.id(
                        kind: .artist, albumTitle: "", artistName: artist.name, unknownArtistName: unknown
                    ) == favorite.id else { continue }
                    artists.append(artist)
                }
                return (albums, artists)
            }
        } catch {
            plog("💗 favorites from the catalog failed: \(error)")
            return nil
        }
    }
}
