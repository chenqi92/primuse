import Foundation
import PrimuseKit

// MARK: - 分组输入变了的整行替换在歌曲模型不在内存里时按 id 落地(S7b)

/// 标签编辑、刮削写回、补读把标题 / 专辑 / 艺人 / 专辑艺人(以及推断要看的年份、碟号、曲号、服务器专辑)改掉的整行替换,
/// 在歌曲模型放掉之后(或者从没装过)不再排队、把模型装回来:新的专辑 / 艺人 id 按模型在内存里时同一个入口的算法算
/// (`replaceSong` / `replaceSongs` 按目录兄弟推断专辑艺人,`replaceSongsPreparedOffMain` 逐首口径),兄弟行从曲库目录
/// 读 —— 改动前后两个专辑标题的全部行(推断只在同一个去空白标题之内互相影响)、它们的源有没有目录权威;行按 id 交给
/// `persistSongChanges(withoutTheModel:)`,与模型在内存里时那一次写相同。随后模型在内存里时整库重新分组会把这几个
/// 标题里专辑 id 对不上的行纠正、写回旧库(`albumIDCorrections`);这里在同一份读里把同样的纠正算出来、紧接着写,
/// 旧库里的专辑 id 不用等下次装模型。改名(整张专辑 / 一位艺人全挪到一个新名字下,喜欢跟过去)、替换令牌、封面失效、
/// 歌单与最近播放的清理、待认领身份的重试、手改记录也照各自入口做。只有数组在才有的(数组本身、可见缓存、首选封面
/// 修订号、派生集合重建)不做:目录按写入自己重新分组。
///
/// 读法:主线程上一轮之内 —— 先取路上的写(待写登记)的一份,再在目录的一个版本里读;路上的行以登记里的为准。路上有
/// 新行、删掉的行或者换了文件的行落在要读的标题或源里(目录还不知道它的位置与目录),有改 id 在路上,读的行多过物化
/// 上限,目录此刻答不了 —— 都不动,照旧排队等模型:「答不了」不当「没有」,不拿残缺的兄弟行推断。
/// 在 `Catalog/`:`MusicLibrary.swift` 用到它,tvOS 编译这个目录。
extension MusicLibrary {
    /// 整行替换从哪个入口来。模型在内存里时三个入口做的事不一样(推断、改名、手改记录、清理、维护),不在时照着各自的做。
    enum RowReplacementEntry: Equatable {
        /// `replaceSong`(播放开始纠正时长、标签编辑、单曲刮削……):单首,立即维护。
        case single
        /// `replaceSongs`:一批,同步。
        case batch(LibraryMaintenanceDisposition)
        /// `replaceSongsPreparedOffMain`:补读的一批。模型在内存里时离主线程逐首口径(不按目录推断、不报改名、不记手改、
        /// 不清歌单)。
        case preparedOffMain(LibraryMaintenanceDisposition)

        var isBatch: Bool { self != .single }

        var isPreparedOffMain: Bool {
            if case .preparedOffMain = self { return true }
            return false
        }

        var maintenance: LibraryMaintenanceDisposition {
            switch self {
            case .single: return .immediate
            case .batch(let disposition), .preparedOffMain(let disposition): return disposition
            }
        }
    }

    #if DEBUG
    /// 测试:不靠模型落地不了时记下为什么(nil 时不记)。
    static var regroupedRowsRefusalsForTesting: [String]?
    #endif

    /// 推断用、而 `sharesGroupingInputs` 没比较的字段。只改了它们时存着的 id 照旧沿用,
    /// 可同标题兄弟行的专辑艺人推断可能跟着变(模型在内存里时随后的整库重新分组会纠正兄弟行),所以也走这条路。
    nonisolated static func changesInferenceInputs(_ previous: Song, _ updated: Song) -> Bool {
        previous.year != updated.year || previous.discNumber != updated.discNumber
            || previous.trackNumber != updated.trackNumber || previous.serverCatalogAlbum != updated.serverCatalogAlbum
            || previous.contentMetadata?.releaseType != updated.contentMetadata?.releaseType
    }

    /// 路上(还没被目录确认)的写多于这么多条时这条路不读:每一条都要在目录里核对位置,条数一多主线程上就是整批的按 id 读。
    /// 补读那一批先等目录跟上再来(`replacingSongsPreparedOffMainWithoutTheModel`),同步的入口照旧排队。
    static var regroupInFlightBound: Int {
        #if DEBUG
        if let bound = regroupInFlightBoundForTesting { return bound }
        #endif
        return 512
    }

    #if DEBUG
    /// 测试:把上限调小,不用真攒几百条路上的写也走得到「先等目录跟上」与「照旧排队」两支。
    static var regroupInFlightBoundForTesting: Int?
    #endif

    /// `replaceSongsPreparedOffMain` 在模型不在内存里时:分组输入变了、而路上还有写时先等目录跟上(S7f:原来只在多过上限时等;
    /// 扫描的提交刚写下的新行还没进目录时,要读的标题、源的目录权威读不全,这一批只能排队等模型 —— 补读紧跟着扫描时常见)—— 五秒一段地等,
    /// 只要半分钟之内目录确认过一些(路上的条数在减少)就接着等,最多五分钟(目录一次跟写几百行、或者让路给整库的活时,
    /// 好几秒不确认是常事,规模探针量到过);补读是后台的活,等目录比把模型装回来便宜。等的
    /// 这会儿落下的封面 / 歌词 / MV 引用比调用方手里的新,叠回来(同模型在内存里时离主线程准备途中的做法),再按 id 落地;
    /// 落不了交给同步入口(它排队等模型)。
    func replacingSongsPreparedOffMainWithoutTheModel(
        _ incoming: [Song], maintenance: LibraryMaintenanceDisposition, lookup: LibraryCatalogSongLookup
    ) async {
        var songs = incoming
        if lookup.pendingWrites.pendingCount > 0,
           let before = try? lookup.songs(ids: songs.map(\.id)),
           zip(songs, before).contains(where: { song, stored in
               stored.map { !Self.sharesGroupingInputs($0, song) || Self.changesInferenceInputs($0, song) } ?? false
           }) {
            let writes = lookup.pendingWrites
            let deadline = ContinuousClock.now + .seconds(300)
            var inFlight = writes.pendingCount
            var lastProgress = ContinuousClock.now
            while inFlight > 0, ContinuousClock.now < deadline, rowWritesWithoutTheModel != nil {
                if await writes.waitUntilAcknowledged(through: writes.lastSequence, timeout: .seconds(5)) { break }
                let now = writes.pendingCount
                if now < inFlight {
                    inFlight = now
                    lastProgress = ContinuousClock.now
                } else if ContinuousClock.now - lastProgress >= .seconds(30) {
                    break
                }
            }
            if let now = rowWritesWithoutTheModel, let after = try? now.songs(ids: songs.map(\.id)) {
                songs = zip(songs, zip(before, after)).map { song, rows in
                    guard let original = rows.0, let current = rows.1 else { return song }
                    var rebased = song
                    if current.coverArtFileName != original.coverArtFileName { rebased.coverArtFileName = current.coverArtFileName }
                    if current.lyricsFileName != original.lyricsFileName { rebased.lyricsFileName = current.lyricsFileName }
                    if current.referencedMusicVideoPath != original.referencedMusicVideoPath { rebased.mvPath = current.referencedMusicVideoPath }
                    return rebased
                }
            }
        }
        if let lookup = rowWritesWithoutTheModel,
           replaceSongsWithoutTheModel(songs, choosingCover: nil, entry: .preparedOffMain(maintenance), lookup: lookup) { return }
        replaceSongs(songs, maintenance: maintenance)
    }

    /// `replaceSongsWithoutTheModel` 遇到分组输入变了的行时交给它。返回 false:什么都没动(读不出、对不上),调用方照旧
    /// 排队等模型。先读、先算,能落地才把窗口内的资源补丁落地:补丁写了之后再退回排队,排的「相对存着的那一行改了哪些
    /// 字段」会带着调用方手里的旧引用,重放时把补丁盖回去。
    func replacingRegroupedSongsWithoutTheModel(
        _ incoming: [Song], choosingCover selectedCover: String?, entry: RowReplacementEntry, lookup: LibraryCatalogSongLookup
    ) -> Bool {
        let started = ContinuousClock.now
        let playlistCleanupWasVerified = playlistCleanupIsVerified
        var updatedSongs = incoming
        var prepared = preparingRegroupedReplacements(updatedSongs, selectedCover: selectedCover, entry: entry, lookup: lookup)
        guard prepared != nil else { return false }
        if !pendingAssetPatches.isEmpty {
            // 与两条老路同一个约定:窗口内的资源补丁先落地,再把补丁写过的字段叠回这一批整行;落地写了行,重读一遍。
            updatedSongs = flushPendingAssetReferencePatches(overlaying: incoming)
            guard rowWritesWithoutTheModel != nil else { return refuseRegroup("a patch queued for the model", updatedSongs) }
            prepared = preparingRegroupedReplacements(updatedSongs, selectedCover: selectedCover, entry: entry, lookup: lookup)
        }
        guard let ready = prepared else { return false }
        let (read, plan) = ready
        guard let lastApplied = plan.lastApplied else { return true }

        // 改名(喜欢跟着整张专辑 / 一位艺人挪到新名字下):模型在内存里时在发布之后、令牌之前报;逐首口径的那一批不报。
        if !entry.isPreparedOffMain, let handler = collectionRenameHandler, !plan.renamePairs.isEmpty {
            reportCollectionRenamesWithoutTheModel(plan.renamePairs, read: read, handler: handler)
        }
        lastReplacedSong = lastApplied
        lastReplacedSongIDs = plan.appliedIDs
        if plan.songListSnapshotChanged { songListSnapshotInvalidationRevision &+= 1 }
        songReplacementToken = UUID()
        if entry.isBatch {
            if !plan.artworkChanges.isEmpty { postArtworkInvalidations(ArtworkInvalidationNotice(plan.artworkChanges)) }
        } else if let change = plan.artworkChanges.first {
            postArtworkInvalidation(songID: change.songID, oldRef: change.oldRef, newRef: change.newRef)
        }
        invalidateSearchCaches()
        // 派生集合没有可重建的(目录按写入自己重新分组);Spotlight 的脏位照常(立即 / 合并到延后维护里)。
        if !deferredDerivedIndexMaintenancePending {
            requestLibraryIndexMaintenance(entry.maintenance, rebuildDerivedCollections: false)
        }
        persistSongChanges(upserts: plan.upserts, withoutTheModel: true)
        // 模型在内存里时随后的整库重新分组写回的纠正,这里紧接着写(同一份读算的)。
        if !plan.corrections.isEmpty { persistSongChanges(upserts: plan.corrections, withoutTheModel: true) }
        // id 一个没动:开头成立的歌单核对此刻仍成立。逐首口径的那一批在模型在内存里时也不清(什么都清不掉)。
        carryPlaylistCleanupVerification(playlistCleanupWasVerified)
        if !entry.isPreparedOffMain {
            cleanPlaylistEntries()
            cleanPlaybackHistoryEntries()
        }
        // 补上的标题 / 艺人可能让 iCloud 先到的待认领身份认得出来(目录候选先答,同 DL5)。
        schedulePendingIdentityFlush()
        if !entry.isPreparedOffMain, !plan.editTransitions.isEmpty {
            userMetadataEditHandler?(plan.editTransitions)
        }
        let elapsed = Int((ContinuousClock.now - started) / .milliseconds(1))
        plog("🧠 S7b: rows replaced without the song model songs=\(updatedSongs.count) applied=\(plan.appliedIDs.count) "
             + "regrouped=\(plan.regroupedCount) corrections=\(plan.corrections.count) scope=\(read.scope.count) ms=\(elapsed)")
        return true
    }

    private static var regroupForceBoundForTesting: Int? {
        #if DEBUG
        return regroupInFlightBoundForTesting
        #else
        return nil
        #endif
    }

    /// 读、算(还没写);答不了时记下为什么,nil。
    private func preparingRegroupedReplacements(
        _ songs: [Song], selectedCover: String?, entry: RowReplacementEntry, lookup: LibraryCatalogSongLookup
    ) -> (RegroupedRowsRead, RegroupedRowsPlan)? {
        let read: RegroupedRowsRead
        switch readRegroupScope(songs, wantsArtistCounts: !entry.isPreparedOffMain, lookup: lookup) {
        case .success(let value): read = value
        case .failure(let refusal):
            if hasAuthoritativeCatalog, Self.regroupForceBoundForTesting == nil,
               let host = catalogHost {
                host.flushAuthoritativeWritesSync()
                if let flushedLookup = host.songLookup(),
                   case .success(let retried) = readRegroupScope(
                       songs, wantsArtistCounts: !entry.isPreparedOffMain, lookup: flushedLookup, unlimitedScope: true
                   ) {
                    read = retried
                    break
                }
            }
            _ = refuseRegroup(refusal.reason, songs)
            return nil
        }
        switch planRegroupedReplacements(songs, selectedCover: selectedCover, entry: entry, read: read) {
        case .success(var plan):
            plan.corrections = albumIDCorrections(after: plan, read: read)
            return (read, plan)
        case .failure(let refusal):
            _ = refuseRegroup(refusal.reason, songs)
            return nil
        }
    }

    private func refuseRegroup(_ why: String, _ songs: [Song]) -> Bool {
        #if DEBUG
        Self.regroupedRowsRefusalsForTesting?.append(why)
        #endif
        plog("🧠 S7b: rows not replaced without the song model (\(why)) songs=\(songs.count)")
        return false
    }
}

// MARK: - The read

extension MusicLibrary {
    struct RegroupRefusal: Error {
        let reason: String
    }

    /// 落地要读的那一份(路上的写已经叠上,本机移除的行已经筛掉):交来的 id 此刻的行、改动前后各个专辑标题的全部行
    /// (跨源,库内顺序)、这些行的源里有目录权威的、改名判断要的第一署名歌数。
    struct RegroupedRowsRead {
        var stored: [String: LibraryCatalogRegroupRow] = [:]
        var scope: [LibraryCatalogRegroupRow] = []
        var titles: Set<String> = []
        var authority: Set<String> = []
        var primaryArtistCounts: [String: Int] = [:]
        var directoryByID: [String: String?] = [:]
        var relocatedDirectories: [LibraryCatalogFileLocation: String?] = [:]

        func directory(for song: Song) -> String? {
            if let current = stored[song.id], current.song.sourceID == song.sourceID, current.song.filePath == song.filePath {
                return current.directory
            }
            let location = LibraryCatalogFileLocation(sourceID: song.sourceID, filePath: song.filePath)
            if let relocated = relocatedDirectories[location] { return relocated }
            return directoryByID[song.id] ?? nil
        }
    }

    /// 主线程上一轮之内读完:先取待写登记的一份(之后这一轮里不会再登记新写),再在目录的一个版本里读;登记里的行
    /// 盖过目录里的(登记里的就是最新的,目录可能已经写到也可能还没有)。
    private func readRegroupScope(
        _ updatedSongs: [Song], wantsArtistCounts: Bool, lookup: LibraryCatalogSongLookup, unlimitedScope: Bool = false
    ) -> Result<RegroupedRowsRead, RegroupRefusal> {
        guard let host = catalogHost, lookup.pendingWrites.answersLikeMemory, !host.mirror.readsAreFrozen,
              let catalog = host.mirror.caughtUpCatalog, !catalog.isFrozenView else {
            return .failure(RegroupRefusal(reason: "the catalog cannot answer a scope read now"))
        }
        let spellBefore = Self.regroupSpell(host.mirror.statistics)
        let overlay = lookup.pendingWrites.pendingLookups()
        guard !overlay.values.contains(where: { if case .renamed = $0 { return true } else { return false } }) else {
            return .failure(RegroupRefusal(reason: "an id rename in flight"))
        }
        guard overlay.count <= Self.regroupInFlightBound else {
            return .failure(RegroupRefusal(reason: "more writes in flight than \(Self.regroupInFlightBound) (\(overlay.count))"))
        }
        var seen = Set<String>()
        let batchIDs = updatedSongs.map(\.id).filter { seen.insert($0).inserted }
        let askedIDs = batchIDs + overlay.keys.filter { !seen.contains($0) }
        guard unlimitedScope || askedIDs.count <= LibraryScale.maxMaterializedRows else {
            return .failure(RegroupRefusal(reason: "more rows than the cap (\(askedIDs.count))"))
        }
        // 新标题按修过文字之后的也读上(`fillDerivedIDs` 先修文字再分组,行落在修过的标题里)。
        var newTitles = Set<String>()
        for song in updatedSongs {
            var repaired = song
            MediaMetadataTextRepair.repairFileBackedMetadata(in: &repaired)
            for title in [song.albumTitle, repaired.albumTitle] {
                if let title = LibraryGroupingReference.albumArtistInferenceTitle(title) { newTitles.insert(title) }
            }
        }
        let wantsArtistCounts = wantsArtistCounts && collectionRenameHandler != nil
        enum VersionOutcome {
            case ok(Version)
            case refused(String)
        }
        struct Version {
            var byID: [String: LibraryCatalogRegroupRow]
            var positions: [String: LibraryCatalogRegroupPosition]
            var titled: [LibraryCatalogRegroupRow]
            var titles: Set<String>
            var authority: Set<String>
            var counts: [String: Int]
            var relocatedDirectories: [LibraryCatalogFileLocation: String?]
        }
        let scopeCap = unlimitedScope ? Int.max : LibraryScale.maxMaterializedRows
        let outcome: VersionOutcome
        do {
            outcome = try catalog.readingOneVersion { read -> VersionOutcome in
                // 交来的行要整首(改之前的样子);路上的行只要位置(还在不在同一个源、同一个路径,行号与目录)。
                let nonOverlayIDs = batchIDs.filter { overlay[$0] == nil }
                var byID: [String: LibraryCatalogRegroupRow] = [:]
                var chunkStart = 0
                while chunkStart < nonOverlayIDs.count {
                    let end = min(nonOverlayIDs.count, chunkStart + LibraryScale.maxMaterializedRows)
                    let chunk = try read.regroupRows(ids: Array(nonOverlayIDs[chunkStart..<end]))
                    byID.merge(chunk) { first, _ in first }
                    chunkStart = end
                }
                let positions = try read.regroupPositions(ids: askedIDs)
                var currentByID: [String: Song] = [:]
                var titles = newTitles
                var oldArtistIDs = Set<String>()
                for id in batchIDs {
                    let current: Song?
                    switch overlay[id] {
                    case .present(let song): current = song
                    case .deleted: current = nil
                    default: current = byID[id]?.song
                    }
                    guard let current else { continue }
                    currentByID[id] = current
                    if let title = LibraryGroupingReference.albumArtistInferenceTitle(current.albumTitle) { titles.insert(title) }
                    if let artistID = current.artistID { oldArtistIDs.insert(artistID) }
                }
                var relocatedLocations = Set<LibraryCatalogFileLocation>()
                var finalMovesBySongID: [String: LibraryCatalogFileLocation] = [:]
                var relocatedSources = Set<String>()
                for song in updatedSongs {
                    guard let current = currentByID[song.id] else { continue }
                    guard current.sourceID == song.sourceID else {
                        return .refused("a replaced row changes its source")
                    }
                    if current.filePath != song.filePath {
                        let location = LibraryCatalogFileLocation(sourceID: song.sourceID, filePath: song.filePath)
                        relocatedLocations.insert(location)
                        finalMovesBySongID[song.id] = location
                        relocatedSources.insert(song.sourceID)
                    } else {
                        finalMovesBySongID.removeValue(forKey: song.id)
                    }
                }
                if !relocatedSources.isEmpty {
                    let inFlightTouchesRelocatedSource = overlay.contains { id, entry in
                        if let sourceID = positions[id]?.sourceID, relocatedSources.contains(sourceID) { return true }
                        if case .present(let song) = entry, relocatedSources.contains(song.sourceID) { return true }
                        return false
                    }
                    if inFlightTouchesRelocatedSource {
                        return .refused("writes in flight in a relocated source")
                    }
                }
                guard let titled = try read.regroupRows(albumTitles: titles, limit: scopeCap) else {
                    return .refused("more rows in the album titles than the cap")
                }
                var sources = Set(updatedSongs.map(\.sourceID))
                for row in titled { sources.insert(row.song.sourceID) }
                for case .present(let song) in overlay.values { sources.insert(song.sourceID) }
                let relocatedDirectories: [LibraryCatalogFileLocation: String?]
                let authority: Set<String>
                if relocatedLocations.isEmpty {
                    relocatedDirectories = [:]
                    authority = try read.directoryAuthoritativeSourceIDs(among: sources)
                } else {
                    (relocatedDirectories, authority) = try read.relocatedDirectoriesAndAuthority(
                        locations: relocatedLocations,
                        finalMovesBySongID: finalMovesBySongID,
                        amongSourceIDs: sources
                    )
                }
                return .ok(Version(
                    byID: byID, positions: positions, titled: titled, titles: titles,
                    authority: authority,
                    counts: wantsArtistCounts ? try read.primaryArtistSongCounts(artistIDs: oldArtistIDs) : [:],
                    relocatedDirectories: relocatedDirectories
                ))
            }.value
        } catch {
            noteCatalogByIDReadFailure(error)
            return .failure(RegroupRefusal(reason: "the catalog read failed"))
        }
        let version: Version
        switch outcome {
        case .ok(let value): version = value
        case .refused(let reason): return .failure(RegroupRefusal(reason: reason))
        }
        guard Self.regroupSpell(host.mirror.statistics) == spellBefore, host.mirror.caughtUpCatalog === catalog else {
            return .failure(RegroupRefusal(reason: "the catalog changed course during the read"))
        }
        return mergeRegroupRead(
            version.byID, positions: version.positions, titled: version.titled, titles: version.titles,
            authority: version.authority, counts: version.counts, relocatedDirectories: version.relocatedDirectories,
            overlay: overlay, batchIDs: batchIDs
        )
    }

    /// 目录的那一个版本叠上待写登记。路上的行在目录里有同源同路径的那一行时用它的行号与目录;没有(新行)或换了文件,
    /// 而它落在要读的标题里或者它的源要判目录权威时,答不了。
    private func mergeRegroupRead(
        _ byID: [String: LibraryCatalogRegroupRow], positions: [String: LibraryCatalogRegroupPosition],
        titled: [LibraryCatalogRegroupRow], titles: Set<String>, authority: Set<String>, counts: [String: Int],
        relocatedDirectories: [LibraryCatalogFileLocation: String?],
        overlay: [String: LibrarySongOverlay.Lookup], batchIDs: [String]
    ) -> Result<RegroupedRowsRead, RegroupRefusal> {
        var read = RegroupedRowsRead()
        read.titles = titles
        read.authority = authority
        read.primaryArtistCounts = counts
        read.relocatedDirectories = relocatedDirectories
        func inTitles(_ song: Song) -> Bool {
            LibraryGroupingReference.albumArtistInferenceTitle(song.albumTitle).map(titles.contains) ?? false
        }
        func positioned(_ song: Song) -> LibraryCatalogRegroupRow? {
            guard let position = positions[song.id], position.sourceID == song.sourceID,
                  position.filePath == song.filePath else { return nil }
            return LibraryCatalogRegroupRow(rowid: position.rowid, song: song, directory: position.directory)
        }
        // 推断要用到目录权威的源:范围里的行、交来的行、路上加入范围的行。这些源里路上有新行、删掉的行、换了文件的行时,
        // 目录答的权威可能已经不是此刻的。目录里在要读的标题里的行,源都在其中(`titled`)。
        var involved = Set(titled.map(\.song.sourceID))
        for id in batchIDs { if let position = positions[id] { involved.insert(position.sourceID) } }
        for case .present(let song) in overlay.values where inTitles(song) && positioned(song) != nil { involved.insert(song.sourceID) }
        var scope = titled.filter { overlay[$0.song.id] == nil }
        for (id, entry) in overlay {
            switch entry {
            case .present(let song):
                if let row = positioned(song) {
                    if inTitles(song) { scope.append(row) }
                    for counted in counts.keys {
                        read.primaryArtistCounts[counted, default: 0] += (song.artistID == counted ? 1 : 0)
                            - (positions[id]?.artistID == counted ? 1 : 0)
                    }
                    continue
                }
                // 新行或换了文件的行:目录里还没有它此刻的位置与目录。
                let sources = [song.sourceID, positions[id]?.sourceID].compactMap { $0 }
                guard !inTitles(song), sources.allSatisfy({ !involved.contains($0) }) else {
                    return .failure(RegroupRefusal(reason: "a new or moved row in flight in the scope"))
                }
                for counted in counts.keys {
                    read.primaryArtistCounts[counted, default: 0] += (song.artistID == counted ? 1 : 0)
                        - (positions[id]?.artistID == counted ? 1 : 0)
                }
            case .deleted:
                guard let position = positions[id] else { continue }
                guard !involved.contains(position.sourceID) else {
                    return .failure(RegroupRefusal(reason: "a deleted row in flight in a source of the scope"))
                }
                for counted in counts.keys where position.artistID == counted { read.primaryArtistCounts[counted, default: 0] -= 1 }
            case .unknown, .renamed:
                continue
            }
        }
        // 本机移除的行模型里没有(`songs` 不含它们),推断与计数都不算。
        if !deviceLocalExcludedSongIdentities.isEmpty {
            scope = scope.filter { admittedOutsideTheModel($0.song) != nil }
        }
        read.scope = scope.sorted { $0.rowid < $1.rowid }
        for row in read.scope { read.directoryByID[row.song.id] = row.directory }
        for id in batchIDs {
            let current: LibraryCatalogRegroupRow?
            switch overlay[id] {
            case .present(let song): current = positioned(song)
            case .deleted: current = nil
            default: current = byID[id]
            }
            guard let current, admittedOutsideTheModel(current.song) != nil else { continue }
            read.stored[id] = current
            read.directoryByID[id] = current.directory
        }
        // 路上的行换了文件、目录里还是旧位置的:这一首此刻在哪个目录答不了。
        for id in batchIDs where read.stored[id] == nil {
            if case .present = overlay[id] { return .failure(RegroupRefusal(reason: "a replaced row in flight moved its file")) }
        }
        return .success(read)
    }

    private nonisolated static func regroupSpell(_ statistics: LibraryCatalogMirrorStatistics) -> Int {
        statistics.frozenReads + statistics.unreadableSpells + statistics.resyncs + statistics.importRuns
            + statistics.groupingRebuilds + statistics.failures
    }
}

// MARK: - The plan

extension MusicLibrary {
    /// 这一批算出来的改动,还没写。
    struct RegroupedRowsPlan {
        // crash-pattern: allow library-array-property 一次替换交来的那几行(不超过物化上限),落地完就丢
        var current: [String: Song] = [:]
        // crash-pattern: allow library-array-property 同上,交给旧库的那一次
        var upserts: [Song] = []
        // crash-pattern: allow library-array-property 读到的几个专辑标题范围里要纠正的行(范围不超过物化上限)
        var corrections: [Song] = []
        var appliedIDs: Set<String> = []
        var lastApplied: Song?
        var regroupedCount = 0
        var renamePairs: [(previous: Song, updated: Song)] = []
        var editTransitions: [(previous: Song, updated: Song)] = []
        var artworkChanges: [(songID: String, oldRef: String?, newRef: String?)] = []
        var songListSnapshotChanged = false
    }

    /// 与模型在内存里时同一个入口逐首相同的算法:分组输入没变的沿用存着的 id;变了的,`replaceSong` / `replaceSongs`
    /// 按目录兄弟推断专辑艺人(兄弟行从读好的那几个标题里来,目录权威用目录答的那一份),补读那一批逐首口径。
    private func planRegroupedReplacements(
        _ updatedSongs: [Song], selectedCover: String?, entry: RowReplacementEntry, read: RegroupedRowsRead
    ) -> Result<RegroupedRowsPlan, RegroupRefusal> {
        var plan = RegroupedRowsPlan()
        plan.current = read.stored.mapValues(\.song)
        let configuration = artistNameConfiguration
        let neighbours = read.scope.map(\.song)
        func track(_ song: Song) -> AlbumArtistInferencePolicy.Track {
            AlbumArtistInferencePolicy.Track(song: song, directory: read.directory(for: song))
        }
        var candidates = updatedSongs
        if let selectedCover { candidates = candidates.map { var song = $0; song.coverArtFileName = selectedCover; return song } }
        // 换源(云盘账号迁移)仍占模型;同一个源内搬文件的新目录已在上面的同一版本里算好(S7g)。
        for song in candidates {
            if let previous = plan.current[song.id], previous.sourceID != song.sourceID {
                return .failure(RegroupRefusal(reason: "a replaced row changes its source"))
            }
        }
        var inferred: [String: String] = [:]
        if !entry.isPreparedOffMain {
            let regrouped = candidates.filter { song in
                guard let original = plan.current[song.id] else { return true }
                return !Self.sharesGroupingInputs(original, song)
            }
            // 模型在内存里时一批里不在库里的行也当候选(`replaceSongs` 把「没找到」算作要判),它的目录这里答不了;
            // 单首的那一首不在库里时模型在内存里也什么都不做(下面跳过)。
            if entry.isBatch, regrouped.contains(where: { plan.current[$0.id] == nil }) {
                return .failure(RegroupRefusal(reason: "a regrouped row is not in the library"))
            }
            let present = regrouped.filter { plan.current[$0.id] != nil }
            inferred = present.isEmpty ? [:] : LibraryGroupingReference.inferredAlbumArtists(
                for: present, among: neighbours, configuration: configuration, knownAuthority: read.authority, track: track
            )
        }
        let memo = DerivedIDMemo()
        var order: [String] = []
        for updated in candidates {
            guard let previous = plan.current[updated.id] else { continue }
            var song = updated
            if Self.sharesGroupingInputs(previous, song) {
                song.albumID = previous.albumID
                song.artistID = previous.artistID
            } else {
                plan.regroupedCount += 1
                if entry.isPreparedOffMain {
                    Self.fillDerivedIDs(&song, configuration: configuration, memo: memo)
                } else {
                    Self.fillDerivedIDs(&song, configuration: configuration, inferredAlbumArtist: inferred[song.id], memo: memo)
                }
            }
            applyAutomaticArtistArtwork(to: &song)
            if previous.sourceID != song.sourceID || previous.isPlayable != song.isPlayable { plan.songListSnapshotChanged = true }
            if previous.albumID != song.albumID || previous.artistID != song.artistID { plan.renamePairs.append((previous, song)) }
            if previous.userMetadataEditedAt != song.userMetadataEditedAt { plan.editTransitions.append((previous, song)) }
            if previous.coverArtFileName != song.coverArtFileName {
                plan.artworkChanges.append((song.id, previous.coverArtFileName, song.coverArtFileName))
            }
            plan.current[song.id] = song
            plan.lastApplied = song
            if plan.appliedIDs.insert(song.id).inserted { order.append(song.id) }
        }
        // 单首替换的那一首自己就是被改的那一行(模型在内存里时 `lastReplacedSong = s`)。
        plan.upserts = order.compactMap { plan.current[$0] }
        for song in plan.upserts {
            guard let title = LibraryGroupingReference.albumArtistInferenceTitle(song.albumTitle) else { continue }
            guard read.titles.contains(title) else {
                return .failure(RegroupRefusal(reason: "a replaced row landed in an album title that was not read"))
            }
        }
        return .success(plan)
    }

    /// 模型在内存里时随后整库重新分组纠正的专辑 id(`computeAlbumsAndArtists` 的 `albumIDCorrections`),只在读好的那几个
    /// 标题里算 —— 一行的推断只与同标题的行有关,这几个标题之外的行这一批动不到。返回要写回的行(专辑 id 换成应有的),
    /// 库内顺序。
    private func albumIDCorrections(after plan: RegroupedRowsPlan, read: RegroupedRowsRead) -> [Song] {
        var rows = read.scope.filter { !plan.appliedIDs.contains($0.song.id) }
        for id in plan.appliedIDs {
            guard let song = plan.current[id], let stored = read.stored[id] else { continue }
            rows.append(LibraryCatalogRegroupRow(rowid: stored.rowid, song: song, directory: read.directory(for: song)))
        }
        rows = rows.filter { LibraryGroupingReference.albumArtistInferenceTitle($0.song.albumTitle).map(read.titles.contains) ?? false }
        rows.sort { $0.rowid < $1.rowid }
        let expected = LibraryGroupingReference.expectedAlbumIDs(
            songs: rows.map(\.song),
            tracks: rows.map { AlbumArtistInferencePolicy.Track(song: $0.song, directory: $0.directory) },
            directoryAuthoritativeSourceIDs: read.authority,
            configuration: artistNameConfiguration,
            unknownArtist: String(localized: "unknown_artist")
        )
        var corrections: [Song] = []
        for (row, albumID) in zip(rows, expected) {
            guard let albumID, row.song.albumID != albumID else { continue }
            var corrected = row.song
            corrected.albumID = albumID
            corrections.append(corrected)
        }
        return corrections
    }

    /// 同 `reportCollectionRenames`:改名判断要的「旧专辑 / 旧艺人名下原来一共几首」不扫整库 —— 旧专辑的歌都在它的标题
    /// 范围里(读过,跨源),旧艺人的歌数由目录按第一署名数(叠上路上的写)。交给同一个 `collectionRenames` 的只是这几行
    /// 计数用的样子:专辑那几行去掉艺人 id,艺人那几行只带艺人 id(只要知道够不够这一批挪走的数,多一首就够)。
    private func reportCollectionRenamesWithoutTheModel(
        _ pairs: [(previous: Song, updated: Song)], read: RegroupedRowsRead, handler: ([CollectionRename]) -> Void
    ) {
        var census: [Song] = []
        let movedAlbums = Set(pairs.compactMap { pair in pair.previous.albumID != pair.updated.albumID ? pair.previous.albumID : nil })
        for row in read.scope {
            guard let albumID = row.song.albumID, movedAlbums.contains(albumID) else { continue }
            var counted = row.song
            counted.artistID = nil
            census.append(counted)
        }
        var movedFromArtist: [String: Int] = [:]
        for pair in pairs {
            if let old = pair.previous.artistID, let new = pair.updated.artistID, old != new { movedFromArtist[old, default: 0] += 1 }
        }
        for (artistID, moved) in movedFromArtist.sorted(by: { $0.key < $1.key }) {
            // 本机移除过歌时目录里的计数可能带着本机移除的行:答不了「是不是全挪走了」,宁可不报(喜欢不跟过去)。
            guard deviceLocalExcludedSongIdentities.isEmpty || (read.primaryArtistCounts[artistID] ?? 0) <= moved else { continue }
            let total = max(0, read.primaryArtistCounts[artistID] ?? 0)
            for index in 0..<min(total, moved + 1) {
                var counted = Song(id: "\u{0}census-\(artistID)-\(index)", title: "", duration: 0, fileFormat: .flac, filePath: "",
                                   sourceID: "")
                counted.artistID = artistID
                counted.albumID = nil
                census.append(counted)
            }
        }
        var oldAlbums: [String: Album] = [:]
        var oldArtistNames: [String: String] = [:]
        for (previous, _) in pairs {
            if let albumID = previous.albumID, oldAlbums[albumID] == nil { oldAlbums[albumID] = visibleAlbum(id: albumID) }
            if let artistID = previous.artistID, oldArtistNames[artistID] == nil {
                oldArtistNames[artistID] = visibleArtist(id: artistID)?.name
            }
        }
        let renames = Self.collectionRenames(
            pairs: pairs, originalSongs: census, oldAlbums: oldAlbums, oldArtistNames: oldArtistNames,
            configuration: artistNameConfiguration
        )
        if !renames.isEmpty { handler(renames) }
    }
}
