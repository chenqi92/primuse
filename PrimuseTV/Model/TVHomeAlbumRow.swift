#if os(tvOS)
import Foundation
import Observation
import PrimuseKit

/// 首页一排专辑(「最近添加」或「为你推荐」),连同这些专辑卡片借封面的那首,在主线程外读。
///
/// 以前冷启动首页第一次画到这两排时都在主线程上同步读:「最近添加」把歌曲表整个扫一遍排先后(真机 Debug 版 2.4 万首
/// 约 0.4 s),「为你推荐」按标题读音给全部专辑排一次序(约 0.2 s),卡片再逐张从目录取整张专辑挑借封面的歌。现在照
/// `TVHomeLibrarySummary` 的样子:按目录修订(「最近添加」还有「显示外部专辑」)在主线程外读一次,body 只读答案;
/// 目录变了先给上一份,新的落地再换;同一时刻只有一份在读。第一份还没到时这一排没有专辑(两排都在首屏下面)。
/// 卡片借封面的那首在同一次读里一并读好,答案落地之前记进卡片读的备忘(`TVAlbumArtworkSongs.Seed`)。
@MainActor
@Observable
final class TVHomeAlbumRow {
    private(set) var answer: Answer?
    @ObservationIgnored let content: Content
    /// 此刻要不要外部专辑(「最近添加」那一排的设置):在读的那一轮读完时按它决定还要不要接着读。
    @ObservationIgnored private var includesExternal = false
    @ObservationIgnored private var requested: Token?
    /// 这一版目录上没读出来:不在每次重画时反复重读,目录一变再读。
    @ObservationIgnored private var failed: Token?

    init(_ content: Content) {
        self.content = content
    }
}

extension TVHomeAlbumRow {
    enum Content: Sendable {
        /// 「最近添加」:同 `MusicLibrary.recentlyAddedAlbums(limit:includingExternalSongs:)`,至多 12 张。
        case recentlyAdded
        /// 「为你推荐」:专辑墙顺序里的最后 6 张,同 `LibraryCatalogReader.lastAlbums(count:)`。
        case lastAlbums

        static let recentlyAddedLimit = 12
        static let lastAlbumCount = 6

        /// 同步那一路的同一套查询。
        nonisolated func albums(in catalog: LibraryCatalog, includingExternalSongs: Bool) throws -> [Album] {
            let keys: ArraySlice<Int32>
            switch self {
            case .recentlyAdded:
                keys = try catalog.recentlyAddedAlbumBrowseKeys(includingExternalSongs: includingExternalSongs).keys
                    .prefix(Self.recentlyAddedLimit)
            case .lastAlbums:
                keys = try catalog.albumKeys(visibleOnly: true).keys.suffix(Self.lastAlbumCount)
            }
            return try keys.isEmpty ? [] : catalog.albums(keys: keys, visibleCounts: true)
        }
    }

    struct Token: Equatable, Sendable {
        let host: ObjectIdentifier
        let songs: UInt64
        let includesExternal: Bool
    }

    struct Answer: Equatable, Sendable {
        let token: Token
        // crash-pattern: allow library-array-property 首页一排的专辑,至多 Content.recentlyAddedLimit(12)张
        let albums: [Album]
    }

    enum Lookup: Equatable {
        /// 这一版目录的答案,或新的一版还在读时的上一份。
        case answered(Answer)
        /// 第一份还在读。
        case pending
        /// 目录此刻读不了,或这一版没读出来、也没有上一份:这一排先不放专辑。
        case unavailable
    }

    /// body 里调用:有答案给答案;对不上当前这一版目录(或换了「显示外部专辑」)时在主线程外读,读完 `answer` 一变,
    /// 读了它的视图重画。同一时刻只有一份在读:读完时目录又变了,等它停一下接着读最新的一版,不叠着读。
    func lookup(library: MusicLibrary, includingExternalSongs: Bool = false) -> Lookup {
        let wantsExternal = content == .recentlyAdded && includingExternalSongs
        includesExternal = wantsExternal
        let last = answer
        guard let host = library.catalogHost, host.revisions.isReadable else {
            return last.map(Lookup.answered) ?? .unavailable
        }
        let token = Token(host: ObjectIdentifier(host), songs: host.revisions.songs, includesExternal: wantsExternal)
        // 换了一个曲库(不会发生在同一个 `TVStore` 上)时不拿别的曲库的专辑。
        let usable = last?.token.host == token.host ? last : nil
        if let usable, usable.token == token { return .answered(usable) }
        if failed != token, requested == nil {
            requested = token
            Task { [weak self] in await self?.read(library: library, host: host, startingAt: token) }
        }
        if let usable { return .answered(usable) }
        return failed == token ? .unavailable : .pending
    }

    /// 这一排此刻的专辑:答案(或上一份)里的;第一份还没到、目录读不了时是空的。
    func albums(library: MusicLibrary, includingExternalSongs: Bool = false) -> [Album] {
        guard case .answered(let answer) = lookup(library: library, includingExternalSongs: includingExternalSongs) else {
            return []
        }
        return answer.albums
    }

    private func read(library: MusicLibrary, host: LibraryCatalogHost, startingAt first: Token) async {
        var token = first
        defer { requested = nil }
        while true {
            let asked = token
            let content = self.content
            let rowCache = host.reader.rowCache
            // 卡片借封面:读之前记下待写登记与曲库此刻的代(见 `TVAlbumArtworkSongs.Seed`);目录这条路答不了时不读行。
            let seed = TVAlbumArtworkSongs.Seed(library: library)
            let readsRows = seed != nil
            #if DEBUG
            let startedAt = ProcessInfo.processInfo.systemUptime
            #endif
            let read: (albums: [Album], rows: [String: [Song]])?
            do {
                read = try await host.reader.read { catalog in
                    let albums = try content.albums(in: catalog, includingExternalSongs: asked.includesExternal)
                    // 卡片借封面的行只是顺带读的:读不出来不连累这一排,卡片照旧自己借。
                    let rows = readsRows
                        ? (try? TVAlbumArtworkSongs.rows(albumIDs: albums.map(\.id), in: catalog, rowCache: rowCache)) ?? [:]
                        : [:]
                    return (albums: albums, rows: rows)
                }
            } catch {
                plog("TV home \(content) albums read failed, keeping the last answer (\(error))")
                read = nil
            }
            guard let read else {
                failed = token
                return
            }
            // 手上的是同一种、目录更新的那一份时不往回换。
            let newer = answer.map {
                $0.token.host == asked.host && $0.token.includesExternal == asked.includesExternal && $0.token.songs > asked.songs
            } ?? false
            if !newer {
                // 先把卡片借封面的那首记进备忘,再换答案:这一排的卡片第一次画出来就命中。
                seed?.plant(read.rows, library: library)
                answer = Answer(token: asked, albums: read.albums)
            }
            #if DEBUG
            plog("TV tv.homeRow.load row=\(content) albums=\(read.albums.count) seeded=\(read.rows.count) ms=\(Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000))")
            #endif
            guard host.revisions.isReadable, currentToken(host: host, from: token) != token else { return }
            await Self.settle(host)
            token = currentToken(host: host, from: token)
            requested = token
        }
    }

    private func currentToken(host: LibraryCatalogHost, from token: Token) -> Token {
        Token(host: token.host, songs: host.revisions.songs, includesExternal: includesExternal)
    }

    /// 目录又变了:等它停下 300 毫秒再读(扫描入库时一批一变,不让一批一次的整表读叠在一起占住读连接),
    /// 一直在变时至多等 3 秒。
    private static func settle(_ host: LibraryCatalogHost) async {
        for _ in 0..<10 {
            let seen = host.revisions.songs
            try? await Task.sleep(for: .milliseconds(300))
            if host.revisions.songs == seen { return }
        }
    }
}
#endif
