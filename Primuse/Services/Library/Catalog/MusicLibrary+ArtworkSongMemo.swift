import Foundation
import PrimuseKit

/// 电视专辑、艺人卡片「借哪一首歌的封面」的答案缓存。
/// 卡片的 `body` 会把这个答案读很多遍(歌曲 id、封面引用、各种身份串、`.task(id:)`),每读一次就从目录取整张专辑
/// (或艺人名下全部歌曲)再比一遍;这里按「这个所有者 + 它自己的封面令牌」记住比出来的那一首,同一个令牌下只算一次。
/// 比较仍是 `MusicLibrary.scopedPreferredArtworkSong`,所以挑哪一首、先后规则(`artworkFallbackPrecedes`)都不变。
/// 失效只有两条:所有者自己的 `artworkLookupToken` 变了(同以前卡片重新求值的条件),或歌曲模型换代、换了曲库。
/// 有上限,满了整体放掉重来;只是缓存,不观察,观察由令牌的 `revision` 读取承担。
@MainActor
final class ArtworkSongResolutionMemo {
    static let shared = ArtworkSongResolutionMemo()
    static let capacity = 512

    private struct Entry {
        let revision: Int
        let song: Song?
    }

    private var generation: UInt64?
    private var libraryIdentity: ObjectIdentifier?
    private var entries: [MusicLibrary.ArtworkLookupKey: Entry] = [:]

    #if DEBUG
    /// 真正去目录取整张专辑(整个艺人)再比较的次数,给测试数「一张卡片求值一遍读了几次」。
    private(set) var resolutionCount = 0
    #endif

    init() {}

    enum Resolution: Sendable {
        case resolved(Song?)
        case unavailable
    }

    var entryCount: Int { entries.count }

    func cachedSong(
        for key: MusicLibrary.ArtworkLookupKey,
        revision: Int,
        library: MusicLibrary
    ) -> Song?? {
        guard generation == library.songMutationGenerationForMaintenance,
              libraryIdentity == ObjectIdentifier(library),
              let entry = entries[key],
              entry.revision == revision else { return nil }
        return .some(entry.song)
    }

    /// 区分「目录已回答名下没有歌」(.resolved(nil)) 与「目录此刻暂不可读 / 正在写入」(.unavailable)，避免将暂不可读误记为无封面。
    func songResolutionOffTheMain(
        for key: MusicLibrary.ArtworkLookupKey,
        library: MusicLibrary
    ) async -> Resolution {
        let revision = library.artworkLookupToken(for: key).revision
        if let cached = cachedSong(for: key, revision: revision, library: library) {
            return .resolved(cached)
        }
        guard let rows = await library.artworkOwnerSongs(key), !Task.isCancelled,
              library.artworkLookupToken(for: key).revision == revision else { return .unavailable }
        return .resolved(song(
            for: key,
            revision: revision,
            generation: library.songMutationGenerationForMaintenance,
            library: library
        ) {
            MusicLibrary.preferredArtworkSong(among: rows)
        })
    }

    func resolveWithRetries(
        for key: MusicLibrary.ArtworkLookupKey,
        revision: Int,
        library: MusicLibrary,
        backoffNanoseconds: [UInt64] = [120_000_000, 250_000_000, 450_000_000, 800_000_000, 1_200_000_000]
    ) async -> Resolution {
        for index in 0...backoffNanoseconds.count {
            guard !Task.isCancelled,
                  library.artworkLookupToken(for: key).revision == revision else { return .unavailable }
            let resolution = await songResolutionOffTheMain(for: key, library: library)
            if case .resolved = resolution { return resolution }
            guard index < backoffNanoseconds.count else { break }
            try? await Task.sleep(nanoseconds: backoffNanoseconds[index])
        }
        return .unavailable
    }

    /// 冷缓存也只在后台借歌。读完后再核对这张卡片的令牌，避免切源前的结果写回新一代缓存。
    func songOffTheMain(for key: MusicLibrary.ArtworkLookupKey, library: MusicLibrary) async -> Song? {
        switch await songResolutionOffTheMain(for: key, library: library) {
        case .resolved(let song): return song
        case .unavailable: return nil
        }
    }

    func song(
        for key: MusicLibrary.ArtworkLookupKey,
        revision: Int,
        generation current: UInt64,
        library: MusicLibrary,
        resolve: () -> Song?
    ) -> Song? {
        let identity = ObjectIdentifier(library)
        if generation != current || libraryIdentity != identity {
            generation = current
            libraryIdentity = identity
            entries.removeAll(keepingCapacity: true)
        }
        if let entry = entries[key], entry.revision == revision { return entry.song }
        #if DEBUG
        resolutionCount += 1
        #endif
        let song = resolve()
        if entries.count >= Self.capacity, entries[key] == nil { entries.removeAll(keepingCapacity: true) }
        entries[key] = Entry(revision: revision, song: song)
        return song
    }
}

extension MusicLibrary {
    /// 同 `scopedPreferredArtworkSong(forAlbumID:)`,同一个封面令牌下只取一次。
    func memoizedScopedPreferredArtworkSong(forAlbumID albumID: String) -> Song? {
        memoizedArtworkSong(for: .album(albumID)) { scopedPreferredArtworkSong(forAlbumID: albumID) }
    }

    /// 同 `scopedPreferredArtworkSong(forArtistID:)`,同一个封面令牌下只取一次。
    func memoizedScopedPreferredArtworkSong(forArtistID artistID: String) -> Song? {
        memoizedArtworkSong(for: .artist(artistID)) { scopedPreferredArtworkSong(forArtistID: artistID) }
    }

    private func memoizedArtworkSong(for key: ArtworkLookupKey, resolve: () -> Song?) -> Song? {
        // 读令牌的 revision 既是失效依据,也是这次求值对「这张卡片的封面歌」的观察。
        let revision = artworkLookupToken(for: key).revision
        return ArtworkSongResolutionMemo.shared.song(
            for: key,
            revision: revision,
            generation: songMutationGenerationForMaintenance,
            library: self,
            resolve: resolve
        )
    }
}

// MARK: - 卡片借歌:主线程外读行、主线程上套当前状态

extension MusicLibrary {
    /// 目录此刻对列表读者可读(异步问法能问的前提)。读它会登记观察:变成可读时卡片重新问一遍。
    var artworkCatalogIsReadable: Bool { catalogHost?.revisions.isReadable == true }

    /// `currentSongs(atRowids:)` 的后半:目录给的行逐行换成此刻的样子(待写登记里有更新的就用那一份),
    /// 去掉已经删掉的、改动后不再属于这一组的、停用源里的与本机移除的,再叠上排队的字段改动。
    /// 行已经读好,这里不碰目录,所以异步读行的调用方回到主线程后也能套同一套规则。
    func currentSongs(
        fromRows rows: [Song],
        pending: [String: LibrarySongOverlay.Lookup],
        stillBelongs: (Song) -> Bool
    ) -> (songs: [Song], replacedAny: Bool) {
        var songs: [Song] = []
        songs.reserveCapacity(rows.count)
        var replacedAny = false
        let visibility = songVisibility
        for row in rows {
            var song = row
            if let entry = pending[row.id] {
                switch entry {
                case .unknown, .renamed:
                    break
                case .deleted:
                    continue
                case .present(let newer):
                    guard stillBelongs(newer) else { continue }
                    song = newer
                    replacedAny = true
                }
            }
            guard visibility.shows(song), admittedOutsideTheModel(song) != nil else { continue }
            // 等模型的整行替换已经排了字段改动的行:叠上,与按 id 读到的同一行一致。它还算不算这一组照目录
            // 提交的那一份(排队的替换要等模型才重新分组);内容变了,调用方按同一规则再排一次。
            if queuedSongFieldEdits[song.id] != nil, let edited = withQueuedFieldEdits(song) {
                song = edited
                replacedAny = true
            }
            songs.append(song)
        }
        return (songs, replacedAny)
    }

    /// 这张专辑(这位艺人)名下卡片借封面时要比的那一组歌,与 `scopedPreferredArtworkSong` 比的是同一组
    /// (`songsOutsideTheModel(forAlbum:/forArtist:)`):行在主线程外从目录读,待写登记、停用源、本机移除与
    /// 排队的字段改动回到主线程上套。待写登记的快照在读行之前取(同同步那条路)。
    /// nil:目录此刻答不了或读失败 —— 不是「名下没有歌」,调用方不能记住它。
    func artworkOwnerSongs(_ key: ArtworkLookupKey) async -> [Song]? {
        let limit = LibraryScale.maxMaterializedRows
        guard let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel,
              let reader = readableCatalogReader else {
            guard catalogHost == nil, !isPreparing else { return nil }
            switch key {
            case .album(let albumID): return Array(albumSongs(albumID).prefix(limit))
            case .artist(let artistID): return Array(artistSongs(artistID).prefix(limit))
            }
        }
        do {
            switch key {
            case .album(let albumID):
                return try await artworkAlbumSongs(albumID, lookup: lookup, reader: reader)
            case .artist(let artistID):
                let pending = lookup.pendingWrites.pendingLookups()
                let direct: [Song] = try await reader.read { catalog in
                    let rowids = try catalog.artistSongRowList(artistID: artistID).rowids
                    return try catalog.songs(rowids: rowids.prefix(limit))
                }
                if !direct.isEmpty {
                    return currentSongs(fromRows: direct, pending: pending) { self.song($0, includesArtistID: artistID) }.songs
                }
                // 只当过专辑艺人的人(「群星」)取名下各张专辑的歌,同 `songsOutsideTheModel(forArtist:)`。
                let albumIDs: [String] = try await reader.read { try $0.albumOnlyArtistAlbumIDs(id: artistID) }
                var songs: [Song] = []
                for albumID in albumIDs where songs.count < limit {
                    songs.append(contentsOf: try await artworkAlbumSongs(albumID, lookup: lookup, reader: reader))
                }
                return Array(songs.prefix(limit))
            }
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    private func artworkAlbumSongs(
        _ albumID: String, lookup: LibraryCatalogSongLookup, reader: LibraryCatalogReader
    ) async throws -> [Song] {
        let limit = LibraryScale.maxMaterializedRows
        let pending = lookup.pendingWrites.pendingLookups()
        let rows: [Song] = try await reader.read { catalog in
            try catalog.songs(rowids: catalog.albumSongRowList(albumID: albumID).rowids.prefix(limit))
        }
        return currentSongs(fromRows: rows, pending: pending) { $0.albumID == albumID }.songs
    }

    /// 卡片借的那首:名下有封面的优先,再按碟号、曲号、id(`artworkFallbackPrecedes`)。
    static func preferredArtworkSong(among songs: [Song]) -> Song? {
        songs.min(by: artworkFallbackPrecedes)
    }

    /// 借的那首读不出封面时换的那首:名下有封面引用、没试过的,按同一个先后(`isAlternateArtworkCandidate`)。
    static func alternateArtworkSong(
        among songs: [Song], excludingSongIDs: Set<String>, excludingReferences: Set<String>
    ) -> Song? {
        songs.filter {
            isAlternateArtworkCandidate($0, excludingSongIDs: excludingSongIDs, excludingReferences: excludingReferences)
        }.min(by: artworkFallbackPrecedes)
    }
}
