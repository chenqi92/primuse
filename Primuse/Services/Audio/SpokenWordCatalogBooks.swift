import Foundation
import PrimuseKit

/// 歌曲模型不在内存里时,播放器从曲库目录按 id 问来的归书。只记问过的条目(正在放的、队列里的),条数有上限。
///
/// 每条记着问的时候那一首所在源的令牌(`LibraryCatalogRevisions.token(forSourceID:)`):那个源动过、或者有不知道源的
/// 变化、整库失效时作废。别的源扫描入库、一两秒提交一批时不作废,迷你条和播放页不必每批都在主线程上重问。
struct SpokenWordCatalogBooks {
    struct Placement: Equatable, Sendable {
        let bookID: String
        let kind: LibraryCatalogContentKind
    }

    static let placementLimit = 2_000

    /// 值里的 `placement` 为 nil:目录里没有这一首的归书(不是有声内容,或不在可见曲库里)。
    private(set) var placements: [String: (placement: Placement?, sourceToken: UInt64)] = [:]

    /// 问过、而且那一首所在的源从那以后没动过时的答案;没问过或已作废时 nil。
    func placement(forSongID songID: String, sourceToken: UInt64) -> Placement?? {
        guard let entry = placements[songID], entry.sourceToken == sourceToken else { return nil }
        return .some(entry.placement)
    }

    mutating func remember(_ placement: Placement?, forSongID songID: String, sourceToken: UInt64) {
        if placements[songID] == nil, placements.count >= Self.placementLimit {
            placements.removeAll(keepingCapacity: true)
        }
        placements[songID] = (placement, sourceToken)
    }
}

extension AudioPlayerService {
    /// 队列里的有声条目还没问过(或已作废)的归书一次问完:按 id 读的连接上一批一句,不在逐首比对队列时一首一句。
    func prefetchCatalogBookPlacements(of songs: some Sequence<Song>) {
        guard let library, let host = library.catalogHost,
              let catalog = host.mirror.readableCatalog ?? host.mirror.caughtUpCatalog else { return }
        let disabled = library.disabledPlaybackSourceIDs
        var tokens: [String: UInt64] = [:]
        var wanted: [(id: String, token: UInt64)] = []
        var seen = Set<String>()
        for song in songs {
            if wanted.count >= SpokenWordCatalogBooks.placementLimit { break }
            guard SpokenWordStore.shared.isSpokenWord(song), !disabled.contains(song.sourceID),
                  library.shelfBookIDInMemory(forSongID: song.id) == nil,
                  seen.insert(song.id).inserted else { continue }
            let token: UInt64
            if let known = tokens[song.sourceID] {
                token = known
            } else {
                token = host.revisions.token(forSourceID: song.sourceID)
                tokens[song.sourceID] = token
            }
            guard spokenWordCatalogBooks.placement(forSongID: song.id, sourceToken: token) == nil else { continue }
            wanted.append((song.id, token))
        }
        guard wanted.count > 1 else { return }
        do {
            let found = try catalog.bookPlacementsAtPoint(songIDs: wanted.map(\.id))
            for (id, token) in wanted {
                let placement = found[id].map { SpokenWordCatalogBooks.Placement(bookID: $0.bookID, kind: $0.kind) }
                spokenWordCatalogBooks.remember(placement, forSongID: id, sourceToken: token)
            }
        } catch {
            plog("📖 Book placements catalog read failed (\(error))")
        }
    }
}
