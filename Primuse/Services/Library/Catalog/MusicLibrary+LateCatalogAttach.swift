import Foundation
import PrimuseKit

// MARK: - 发布之后才变得可读的目录

extension MusicLibrary {
    /// 镜像宣布目录可读(转到主线程)时调用:没接上就补接,再把等着目录的艺人名设置、专辑艺人文件夹照最新的一份做掉。
    func catalogBecameReadable() {
        guard attachCatalogIfItBecameReadable() else { return }
        if let configuration = takePreparingArtistNameConfiguration() {
            updateArtistNameConfiguration(configuration)
        }
        if let folders = takePreparingAlbumArtistFolders() {
            updateAlbumArtistFolders(folders)
        }
    }

    /// 发布那一刻目录要是还读不了(上次的整库分组重建没做完,这次打开接着做),`startCatalogIfNeeded()` 接不上它,
    /// 之后也没有别处再接:整个会话里按行写目录的修改都落不进去,改艺人名设置、专辑艺人文件夹直接丢掉。
    /// 发布收尾和目录变得可读时各试一次,接上后按目录重读一次计数与分类。返回目录此刻是否接着、可读。
    @discardableResult
    func attachCatalogIfItBecameReadable() -> Bool {
        guard !isPreparing, hasAuthoritativeCatalog else { return false }
        defer { resumeDerivedRowRefresh() }
        guard !catalogAttached else { return true }
        startCatalogIfNeeded()
        guard catalogAttached else { return false }
        plog("📚 catalog attached after the library was published")
        catalogCollectionLookups = CatalogCollectionLookups()
        visibleSongCollectionRevision &+= 1
        visibleAlbumsRevision &+= 1
        catalogDidChangeWhileTheModelIsOut(backgroundOnly: true)
        refreshContentClassification()
        return true
    }

    func takePreparingArtistNameConfiguration() -> ArtistNameConfiguration? {
        defer { preparingArtistNameConfiguration = nil }
        return preparingArtistNameConfiguration
    }

    var albumArtistFolders: AlbumArtistFolderIndex { receivedAlbumArtistFolders ?? .empty }

    func takePreparingAlbumArtistFolders() -> AlbumArtistFolderIndex? {
        defer { preparingAlbumArtistFolders = nil }
        return preparingAlbumArtistFolders
    }
}

// MARK: - 规则变了,逐批改写行上的派生字段

/// 艺人名拆分规则或某个源的歌手图目录变了之后,哪些源里的歌还要照着改行(艺人 id、专辑 id、自动歌手图)。
/// 改完一个源去掉一个,存在曲库旁边:改到一半 App 被结束的,下次启动接着改。
struct DerivedRowRefresh: Codable, Equatable, Sendable {
    struct Mark: Codable, Equatable, Sendable {
        /// 连艺人 id、专辑 id 一起重算;false 只改自动歌手图。
        var recomputesIDs: Bool
        /// 改着的时候规则又变了,这个源要从头再来:拿开始时的数字来比。
        var revision: Int
    }

    /// 所有源都要改,还没来得及列出来。
    var everySource = false
    var sources: [String: Mark] = [:]
    /// 都改完之后再把分组换到新规则上。
    var regroups = false

    var isEmpty: Bool { !everySource && sources.isEmpty }

    mutating func mark(_ sourceID: String, recomputesIDs: Bool) {
        let previous = sources[sourceID]
        sources[sourceID] = Mark(
            recomputesIDs: recomputesIDs || previous?.recomputesIDs == true, revision: (previous?.revision ?? 0) + 1
        )
    }
}

private struct DerivedRowRules: Sendable {
    let names: ArtistNameConfiguration
    let artwork: [String: SourceArtistArtworkCatalog]
    let recomputesIDs: Bool

    /// 照规则算过之后与原来不同的那几行。
    func changes(in songs: [Song]) -> [Song] {
        let ids = MusicLibrary.DerivedIDMemo()
        var artworkMemo = MusicLibrary.AutomaticArtistArtworkMemo()
        return songs.compactMap { stored in
            var song = stored
            if recomputesIDs { MusicLibrary.fillDerivedIDs(&song, configuration: names, memo: ids) }
            MusicLibrary.applyAutomaticArtistArtwork(
                to: &song, catalogsBySource: artwork, artistNameConfiguration: names, memo: &artworkMemo
            )
            let isUnchanged = song.artistID == stored.artistID && song.albumID == stored.albumID
                && song.artistArtworkFileName == stored.artistArtworkFileName
            return isUnchanged ? nil : song
        }
    }
}

extension MusicLibrary {
    private var derivedRowRefreshURL: URL {
        snapshotURL.deletingLastPathComponent().appendingPathComponent("library-derived-rows-pending.json")
    }

    private(set) var pendingDerivedRowRefresh: DerivedRowRefresh {
        get {
            if let derivedRowRefresh { return derivedRowRefresh }
            let stored = (try? Data(contentsOf: derivedRowRefreshURL))
                .flatMap { try? JSONDecoder().decode(DerivedRowRefresh.self, from: $0) } ?? DerivedRowRefresh()
            derivedRowRefresh = stored
            return stored
        }
        set {
            derivedRowRefresh = newValue
            if newValue.isEmpty, !newValue.regroups {
                try? FileManager.default.removeItem(at: derivedRowRefreshURL)
            } else {
                try? JSONEncoder().encode(newValue).write(to: derivedRowRefreshURL, options: .atomic)
            }
        }
    }

    /// 某个源的歌手图目录换了。
    func refreshDerivedRows(of sourceID: String) {
        pendingDerivedRowRefresh.mark(sourceID, recomputesIDs: false)
        resumeDerivedRowRefresh()
    }

    /// 艺人名拆分规则变了。
    func refreshDerivedRows(everySource: Bool) {
        var pending = pendingDerivedRowRefresh
        pending.everySource = everySource
        pending.regroups = true
        pendingDerivedRowRefresh = pending
        resumeDerivedRowRefresh()
    }

    func resumeDerivedRowRefresh() {
        guard derivedRowRefreshTask == nil, !isPreparing, hasAuthoritativeCatalog,
              !pendingDerivedRowRefresh.isEmpty else { return }
        derivedRowRefreshTask = Task(priority: .utility) { await self.runDerivedRowRefresh() }
    }

    private func runDerivedRowRefresh() async {
        let job = HeavyJobLedger.begin("library.derivedRows")
        defer {
            HeavyJobLedger.end(job)
            derivedRowRefreshTask = nil
        }
        while let host = catalogHost {
            if pendingDerivedRowRefresh.everySource {
                let catalog = host.mirror.liveCatalog
                let counts = await Task.detached(priority: .utility) { try? catalog?.songCountsBySource(.everything) }.value
                guard let counts else { break }
                var pending = pendingDerivedRowRefresh
                pending.everySource = false
                for sourceID in counts.keys { pending.mark(sourceID, recomputesIDs: true) }
                pendingDerivedRowRefresh = pending
            }
            guard let (sourceID, mark) = pendingDerivedRowRefresh.sources.min(by: { $0.key < $1.key }),
                  await rewriteDerivedRows(in: sourceID, recomputesIDs: mark.recomputesIDs, host: host) else { break }
            // 改着的时候这个源又被标了一次(规则又变了):留着,从头再来。
            if pendingDerivedRowRefresh.sources[sourceID] == mark { pendingDerivedRowRefresh.sources[sourceID] = nil }
        }
        // 没改完(目录此刻不能写)的留着,目录再可读或下次启动时接着改;分组照旧先换上新规则。
        guard pendingDerivedRowRefresh.regroups else { return }
        pendingDerivedRowRefresh.regroups = false
        applyArtistNameRulesToTheGrouping()
    }

    /// 在主线程外找出这个源里要改的,每 500 首在主线程上按 id 重读此刻的行、改、交给目录,等写进去再走下一批:不把整个源攒在
    /// 内存里,也不拿早先读到的行盖掉这期间改过的标签。false:目录此刻读不了、不能写。
    private func rewriteDerivedRows(in sourceID: String, recomputesIDs: Bool, host: LibraryCatalogHost) async -> Bool {
        guard await host.waitUntilWritten(through: host.pendingWrites.lastSequence) else { return false }
        var next: Int64? = 0
        while let rowid = next {
            guard let catalog = host.mirror.liveCatalog, let lookup = smallStateWritesWithoutTheModel else { return false }
            let rules = derivedRowRules(sourceID, recomputesIDs: recomputesIDs)
            let page = await Task.detached(priority: .utility) { () -> (ids: [String], next: Int64?)? in
                guard let page = try? catalog.songBatch(inSource: sourceID, after: rowid, limit: 500) else { return nil }
                let ids = rules.changes(in: page.songs).map(\.id)
                // 主线程上按 id 重读时已经在行缓存里。
                if !ids.isEmpty { _ = try? lookup.songs(ids: ids) }
                return (ids, page.next)
            }.value
            guard let page else { return false }
            next = page.next
            await LibraryPasses.restInBackground()
            guard !page.ids.isEmpty else { continue }
            await waitForSourceRemoval()
            guard let lookup = smallStateWritesWithoutTheModel else { return false }
            let rows: [Song]
            do {
                rows = try lookup.songs(ids: page.ids).compactMap { recomputesIDs ? $0 : admittedOutsideTheModel($0) }
            } catch {
                noteCatalogByIDReadFailure(error)
                return false
            }
            let changed = derivedRowRules(sourceID, recomputesIDs: recomputesIDs).changes(in: rows)
            guard !changed.isEmpty else { continue }
            if recomputesIDs {
                persistSongChanges(upserts: changed, withoutTheModel: true)
            } else {
                commitAutomaticArtistArtworkChanges(changed)
            }
            guard await host.waitUntilWritten(through: host.pendingWrites.lastSequence) else { return false }
        }
        return true
    }

    private func derivedRowRules(_ sourceID: String, recomputesIDs: Bool) -> DerivedRowRules {
        DerivedRowRules(
            names: artistNameConfiguration,
            artwork: automaticArtistArtworkCatalogsBySource[sourceID].map { [sourceID: $0] } ?? [:],
            recomputesIDs: recomputesIDs
        )
    }
}
