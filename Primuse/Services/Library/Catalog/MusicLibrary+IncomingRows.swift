import Foundation
import PrimuseKit

// MARK: - 交来的歌在歌曲模型不在内存里时按 id 落地(S7a)

/// 扫描的一次提交、Apple Music 资料库的一次刷新、仅歌单歌曲的入库与放掉,在歌曲模型放掉之后(或者从没装过)不再排队、
/// 把模型装回来:要合并的那几行按 id 读出来,逐首过 `addSongs` 那一步(`mergeIncomingRow`),新行、改了的行、剪掉的行按 id
/// 交给 `persistSongChanges(withoutTheModel:)` —— 旧库、目录、搜索索引的增量与模型在内存里时 `addSongs` 落地的相同;墓碑、
/// 本机移除、歌单成员(剪掉的歌换到另一份,没有另一份的留置灰占位)、带走的标记、歌单与最近播放的清理、通知、替换令牌也相同。
/// 只有数组在才有的(数组本身、可见缓存、派生集合、可见行的路径补丁、字符串共用表)不做:下次装模型时从同一份旧库读出来,
/// 整库重新分组纠正的专辑 id 那时写回旧库(同 6b 删歌之后);目录自己按写入重新分组,这期间各页读到的跟着走。
///
/// 读法有两种:
/// - 只合并、不剪枝的一批(扫描的中间提交、续扫的种子、仅歌单歌曲入库、导入):在主线程上按 id 读这一批的行,与别的
///   按 id 写同一个读法(路上的改动先看待写登记,其余看目录),每一行都是那一刻曲库里的样子。
/// - 要剪枝的一批(Apple Music 整份刷新):剪枝是删除,事先在主线程外读好(`prepareIncomingSongsWithoutTheModel`):路上的写
///   都确认了,在目录的一个版本里读这一批的行、这个源的全部 id、要删的行,要删的歌被手动歌单引用时连同另一份的候选;落地时
///   (同一轮主线程里)曲库、目录的连续段与读的那一刻一点没变才用。别的调用方要剪枝时照旧排队等模型。
/// 读不出来、对不上就什么都不动,照旧排队 —— 「答不了」不当成「没有」,不拿残缺的 id 表剪枝,不盲加行。
/// 在 `Catalog/`:`MusicLibrary.swift` 用到它,tvOS 编译这个目录。
extension MusicLibrary {
    /// `addSongs` 一次调用的参数(原样)。排队时排的也是它,重放时原样交回 `addSongs`。
    struct IncomingSongBatch {
        // crash-pattern: allow library-array-property 调用方交来的那一批(一次扫描提交、一个源的一次刷新),落地完就丢
        let rows: [Song]
        let affectedSourceIDs: Set<String>?
        let notifyRemovals: Bool
        let pruneMissingSongs: Bool
        let authoritativeIncomingIDs: Set<String>?
        let mergeServerCatalogRows: Bool
        let indexMaintenance: LibraryMaintenanceDisposition
        let derivedFieldsArePrepared: Bool
        // crash-pattern: allow song-id-collection-property 单次入库批次离主线程探测存在的墓碑候选子集
        var precomputedDeviceLocalPresentSongIDs: Set<String>? = nil
        var precomputedTombstonesRevision: UInt64? = nil
    }

    func addSongs(_ batch: IncomingSongBatch) {
        addSongs(
            batch.rows, affectedSourceIDs: batch.affectedSourceIDs, notifyRemovals: batch.notifyRemovals,
            pruneMissingSongs: batch.pruneMissingSongs, authoritativeIncomingIDs: batch.authoritativeIncomingIDs,
            mergeServerCatalogRows: batch.mergeServerCatalogRows, indexMaintenance: batch.indexMaintenance,
            derivedFieldsArePrepared: batch.derivedFieldsArePrepared
        )
    }

    #if DEBUG
    /// 测试:主线程外的那一次读做完、回到主线程核对之前调一次(在读的途中落一笔写、开始一次装载)。
    static var incomingRowsReadDidFinishForTesting: (() async -> Void)?
    /// 测试:不靠模型落地不了时记下为什么(nil 时不记)。
    static var incomingRowsRefusalsForTesting: [String]?
    /// 测试:专辑归属的纠正算好了、还没写回去的那一刻。
    static var albumIDCorrectionsReadyForTesting: (() async -> Void)?
    /// 测试:按标题读一批时在读事务里调,给这批的标题和读出的行数(nil:超过上限,一行没读);抛错就当这一次读失败。
    static var albumTitleRowsReadForTesting: (@Sendable (Set<String>, Int?) throws -> Void)?
    #endif

    /// 交来的歌此刻能不能经曲库目录直接落地:小状态落得了盘、目录答得出、前面没有排着的突变(`smallStateWritesWithoutTheModel`)。
    var appliesIncomingSongsWithoutTheModel: Bool {
        smallStateWritesWithoutTheModel != nil
    }

    /// `addSongs` 入口:只合并或可同步剪枝的一批在这里按 id 当场落地,返回 true;此刻读不出行的返回 false,调用方排队等就绪。
    func applyingIncomingSongsWithoutTheModel(_ batch: IncomingSongBatch) -> Bool {
        guard appliesIncomingSongsWithoutTheModel,
              let lookup = smallStateWritesWithoutTheModel else { return false }
        let started = ContinuousClock.now
        var seen = Set<String>()
        let ids = batch.rows.map(\.id).filter { seen.insert($0).inserted }
        let admission = incomingAdmission(batch)
        let base: IncomingRowsBase
        do {
            if batch.pruneMissingSongs {
                guard hasAuthoritativeCatalog, let host = catalogHost else {
                    noteIncomingRowsRefusal("a pruning batch needs a preparation read off the main actor", batch)
                    return false
                }
                host.flushAuthoritativeWritesSync()
                guard host.pendingWrites.pendingCount == 0, host.pendingWrites.answersLikeMemory,
                      !host.mirror.readsAreFrozen, let catalog = host.mirror.caughtUpCatalog,
                      !catalog.isFrozenView else {
                    noteIncomingRowsRefusal("a pruning batch needs a settled catalog", batch)
                    return false
                }
                base = try IncomingRowsBase(
                    oneVersionOf: catalog, ids: ids, pruning: admission.sourceIDs,
                    keeping: admission.incomingIDs, members: manualPlaylistMemberIDs(),
                    removalLimit: .max, siblingLimit: .max
                )
            } else {
                base = try IncomingRowsBase(byID: ids, lookup: lookup)
            }
        } catch {
            noteCatalogByIDReadFailure(error)
            noteIncomingRowsRefusal("the catalog cannot answer by id", batch)
            return false
        }
        return applyIncomingRows(batch, admission: admission, base: base, started: started)
    }

    // MARK: Preparation for a batch that prunes

    /// 要剪枝的一批事先在主线程外读好的那一份。落地前用 `applyPreparedIncomingSongs` 核对、落地。
    struct IncomingSongsPreparation {
        let batch: IncomingSongBatch
        let base: IncomingRowsBase
        /// 读的那一刻按准入算出的「留下的 id」与剪的源:落地时按那一刻再算一遍,要相同。
        let keptIDs: Set<String>
        let sourceIDs: Set<String>
        fileprivate let state: IncomingRowsState

        /// 读的那一刻要剪掉的行数(还没按本机移除表筛)。
        var removedRowCount: Int { base.removed.count }
    }

    /// 读的那一刻曲库的样子:路上的写(都确认了)、目录与它的连续段、墓碑、本机移除、歌单成员、名字规则、自动艺人图。
    fileprivate struct IncomingRowsState: Equatable {
        let pendingWrites: ObjectIdentifier
        let sequence: UInt64
        let catalog: ObjectIdentifier
        let spell: Int
        let exclusions: UInt64
        let tombstones: UInt64
        let membership: UInt64
        let artistNames: ArtistNameConfiguration
        let artwork: UInt64
    }

    /// 此刻的样子;不能不靠模型落地、路上还有没确认的写、目录不能这样答(冻着读者、不可读、落后)时 nil。连续段同搜索索引
    /// 从目录准备时那一个:镜像的冻结、不可读、对账、导入、分组重建、出错次数之和,读的途中发生过任何一样它就变。
    fileprivate func incomingRowsState() -> IncomingRowsState? {
        guard appliesIncomingSongsWithoutTheModel, let host = catalogHost else { return nil }
        let writes = host.pendingWrites
        let mirror = host.mirror
        guard writes.pendingCount == 0, writes.answersLikeMemory, !mirror.readsAreFrozen,
              let catalog = mirror.caughtUpCatalog, !catalog.isFrozenView else { return nil }
        let statistics = mirror.statistics
        return IncomingRowsState(
            pendingWrites: ObjectIdentifier(writes), sequence: writes.lastSequence, catalog: ObjectIdentifier(catalog),
            spell: statistics.frozenReads + statistics.unreadableSpells + statistics.resyncs + statistics.importRuns
                + statistics.regroupings + statistics.failures,
            exclusions: deviceLocalExclusionRevision, tombstones: deletedSongIdentitiesRevision,
            membership: playlistMembershipRevision, artistNames: artistNameConfiguration,
            artwork: automaticArtistArtworkCatalogRevision
        )
    }

    /// 一整源交来的歌(要剪掉这次没交来的)在主线程外读好落地要的那一份:先等路上的写都被目录确认(最多 2 秒,同 AM-a),
    /// 再在目录的一个版本里读这一批的行(带行号)、这几个源的全部 id、要删的行(库内顺序),要删的歌被手动歌单引用时连同
    /// 另一份的候选(标题粗筛,不在主线程上扫标题)。读完回到主线程核对:曲库、目录与连续段都没变才给;途中有别处的写
    /// 落下来就等它确认后从头再读,最多三次。
    ///
    /// nil:此刻不这样做(模型在内存里、小状态落不了盘、目录答不了、写等不到确认、要删的行多过 `removalLimit`、候选多过物化
    /// 上限、一直在变)—— 调用方照旧 `addSongs`(放掉时它排队等模型)。
    /// `authoritativeIncomingIDs`:同 `addSongs` 的那个参数(扫描收尾按这一轮遇到的歌剪枝,交来的行只是没提交过的改动);
    /// `removalLimit`:要删的行至多物化这么多(扫描收尾放宽,见 `MusicLibrary+ScanCommit`)。
    func prepareIncomingSongsWithoutTheModel(
        _ prepared: PreparedIncomingSongs,
        affectedSourceIDs: Set<String>,
        notifyRemovals: Bool,
        pruneMissingSongs: Bool,
        authoritativeIncomingIDs: Set<String>? = nil,
        mergeServerCatalogRows: Bool,
        indexMaintenance: LibraryMaintenanceDisposition,
        removalLimit: Int = LibraryScale.maxMaterializedRows
    ) async -> IncomingSongsPreparation? {
        guard hasAuthoritativeCatalog else { return nil }
        let started = ContinuousClock.now
        for attempt in 1...3 {
            // 派生字段按模型在内存里时的规则取:名字规则与自动艺人图没变就用后台算好的那份(核对的样子里带着这两样)。
            let derivationIsCurrent = !mergeServerCatalogRows
                && prepared.artistNameConfiguration == artistNameConfiguration
                && prepared.automaticArtworkCatalogRevision == automaticArtistArtworkCatalogRevision
            let batch = IncomingSongBatch(
                rows: derivationIsCurrent ? prepared.derived : prepared.original, affectedSourceIDs: affectedSourceIDs,
                notifyRemovals: notifyRemovals, pruneMissingSongs: pruneMissingSongs, authoritativeIncomingIDs: authoritativeIncomingIDs,
                mergeServerCatalogRows: mergeServerCatalogRows, indexMaintenance: indexMaintenance,
                derivedFieldsArePrepared: derivationIsCurrent,
                precomputedDeviceLocalPresentSongIDs: prepared.precomputedDeviceLocalPresentSongIDs,
                precomputedTombstonesRevision: prepared.precomputedTombstonesRevision
            )
            if let why = await unchangedIncomingCheckRefusalAfterSettling() {
                noteIncomingRowsRefusal("preparation: \(why)", batch)
                return nil
            }
            guard let lookup = smallStateWritesWithoutTheModel, let state = incomingRowsState() else {
                noteIncomingRowsRefusal("preparation: the catalog cannot answer now", batch)
                return nil
            }
            let admission = incomingAdmission(batch)
            var seen = Set<String>()
            let ids = batch.rows.map(\.id).filter { seen.insert($0).inserted }
            let kept = admission.incomingIDs
            let pruned = pruneMissingSongs ? admission.sourceIDs : []
            let members = manualPlaylistMemberIDs()
            let catalog = lookup.catalog
            let read = await Task.detached(priority: .utility) {
                try? IncomingRowsBase(
                    oneVersionOf: catalog, ids: ids, pruning: pruned, keeping: kept, members: members, removalLimit: removalLimit
                )
            }.value
            #if DEBUG
            if let pause = Self.incomingRowsReadDidFinishForTesting { await pause() }
            #endif
            guard let read else {
                noteIncomingRowsRefusal("preparation: the catalog read failed or more rows than the cap", batch)
                return nil
            }
            guard incomingRowsState() == state else {
                // 别处的写(补读、封面补丁、iCloud 的墓碑……)落在读的这一会儿:等它确认后从头再读。
                if attempt < 3 { continue }
                noteIncomingRowsRefusal("preparation: the library kept changing during the read (\(attempt) attempts)", batch)
                return nil
            }
            let elapsed = Int((ContinuousClock.now - started) / .milliseconds(1))
            plog("🧠 S7a: incoming rows prepared without the song model sources=\(affectedSourceIDs.count) "
                 + "songs=\(batch.rows.count) stored=\(read.stored.count) removed=\(read.removed.count) "
                 + "siblingCandidates=\(read.siblingCandidates?.count ?? 0) ms=\(elapsed)"
                 + (attempt > 1 ? " attempts=\(attempt)" : ""))
            return IncomingSongsPreparation(
                batch: batch, base: read, keptIDs: kept, sourceIDs: admission.sourceIDs, state: state
            )
        }
        return nil
    }

    /// 紧接着落地(同一轮主线程里):读的那一刻之后曲库一点没变(路上没有新写、目录没换、墓碑、本机移除、歌单成员、名字规则、
    /// 自动艺人图都没变,模型还不在内存里)、按此刻的准入留下的 id 与剪的源也相同,就按读好的那一份落地,返回 true。
    /// false:什么都没动,调用方照旧 `addSongs`。
    func applyPreparedIncomingSongs(_ preparation: IncomingSongsPreparation) -> Bool {
        guard let now = incomingRowsState(), now == preparation.state else {
            noteIncomingRowsRefusal("the preparation no longer holds at commit", preparation.batch)
            return false
        }
        let admission = incomingAdmission(preparation.batch)
        guard admission.incomingIDs == preparation.keptIDs, admission.sourceIDs == preparation.sourceIDs else {
            noteIncomingRowsRefusal("the admission changed after the preparation", preparation.batch)
            return false
        }
        return applyIncomingRows(preparation.batch, admission: admission, base: preparation.base, started: .now)
    }

    /// 目录准备时取手动歌单的成员。提交前只取仍被引用的待移除 ID。
    func manualPlaylistMemberIDs(among candidates: Set<String>? = nil) -> Set<String> {
        var ids = Set<String>()
        for playlist in allPlaylists where !playlist.isDeleted && playlist.allowsManualSongMembership {
            guard let members = playlistSongIDs[playlist.id] else { continue }
            if let candidates {
                for id in members where candidates.contains(id) { ids.insert(id) }
            } else {
                ids.formUnion(members)
            }
        }
        return ids
    }

    // MARK: Collection-only songs released

    func releasingCollectionOnlySongsWithoutTheModel(_ released: Set<String>, retained: Set<String>, sourceID: String) -> Bool {
        guard appliesIncomingSongsWithoutTheModel,
              let lookup = smallStateWritesWithoutTheModel else { return false }
        // 只通知下面按 ID 放掉的行。发出整源扫描完成的通知会把仍在播放的未入库歌曲从队列中清掉。
        let kept = locallyRemovedSongIDs(forSourceID: sourceID)
        let batch = IncomingSongBatch(
            rows: [], affectedSourceIDs: [sourceID], notifyRemovals: true, pruneMissingSongs: false,
            authoritativeIncomingIDs: nil, mergeServerCatalogRows: false, indexMaintenance: .immediate,
            derivedFieldsArePrepared: false
        )
        guard deviceLocalExcludedSongsByID.values.allSatisfy({ $0.sourceID != sourceID || kept.contains($0.id) }) else {
            noteIncomingRowsRefusal("retained rows of the source outside the kept ids", batch)
            return false
        }
        let started = ContinuousClock.now
        let asked = released.sorted()
        var base: IncomingRowsBase
        do {
            base = try IncomingRowsBase(byID: asked, lookup: lookup)
        } catch {
            noteCatalogByIDReadFailure(error)
            noteIncomingRowsRefusal("the catalog cannot answer by id", batch)
            return false
        }
        let present = asked.compactMap { base.stored[$0].flatMap { admittedOutsideTheModel($0) } }
        // 只剪这个源的(同 `addSongs` 只剪受影响的源);库内顺序。
        base.removed = Self.inLibraryOrder(present.filter { $0.sourceID == sourceID }, rowids: base.rowids)
        base.stored = [:]
        let removals = incomingRemovals(base.removed)
        if let why = incomingRowsBlocker(base, removals: removals) {
            noteIncomingRowsRefusal(why, batch)
            return false
        }
        CollectionOnlySongStore.shared.replace(retained, forSourceID: sourceID)
        guard !present.isEmpty else { return true }
        commitIncomingRows(batch, admission: incomingAdmission(batch), base: base, started: started, removals: removals)
        plog("Server playlists source=\(LogRedactionPolicy.digest(sourceID)) stage=collection-only result=released released=\(present.count) retained=\(retained.count)")
        return true
    }

    // MARK: Admission

    /// `addSongs` 的准入那一遍,先算不改:剪枝要丢的本机保留行先在一份拷贝上去掉(`addSongs` 是先丢、后准入),再逐首判墓碑与
    /// 本机移除;墓碑挡下而能撤销的(本机文件此刻在、远端同一路径换了文件)、本机移除让路给替换文件的,记下来,落地时才改。
    struct IncomingAdmission {
        var blockedIDs: Set<String> = []
        var revokedKeys: Set<String> = []
        /// 有命中墓碑、可能撤销的行(`addSongs` 这时才调 `revokeDeletedSongIdentities`)。
        var hadTombstonedCandidates = false
        var replacedExclusions: [(scanned: Song, retained: Song?)] = []
        /// 剪枝时留下的 id 与剪的源;不剪枝时不填(同 `addSongs`)。
        var incomingIDs: Set<String> = []
        var sourceIDs: Set<String> = []
    }

    func incomingAdmission(_ batch: IncomingSongBatch) -> IncomingAdmission {
        var retained = deviceLocalExcludedSongsByID
        var exclusions = deviceLocalExcludedSongIdentities
        if batch.pruneMissingSongs, !retained.isEmpty {
            let discards = Self.retainedDiscardPredicate(batch, retained: retained)
            for song in retained.values where discards(song) {
                if let key = SongLocalRemovalPolicy.segmentExclusionKey(for: song) { exclusions.remove(key) }
                retained[song.id] = nil
            }
        }
        var admission = IncomingAdmission()
        admission.incomingIDs = batch.authoritativeIncomingIDs ?? []
        admission.sourceIDs = batch.affectedSourceIDs ?? []
        let tombstones = deletedSongIdentities
        let hasAdmissionFilters = LibrarySongAdmissionPolicy.hasAdmissionFilters(tombstones: tombstones, deviceExclusions: exclusions)
        var prefixes: [String: String] = [:]
        if hasAdmissionFilters {
            for sourceID in Set(batch.rows.map(\.sourceID)) { prefixes[sourceID] = sourceIdentityResolver?(sourceID) }
        }
        var tombstonedCandidates: [Song] = []
        var tombstoneKeyBySongID: [String: String] = [:]
        let canRevokeTombstones = offMainDeviceLocalFilePresenceProbe != nil
            || deviceLocalFilePresenceProbe != nil
            || !deletedSongIdentityDetails.isEmpty
        func keep(_ song: Song) {
            guard batch.pruneMissingSongs else { return }
            if batch.authoritativeIncomingIDs == nil { admission.incomingIDs.insert(song.id) }
            if batch.affectedSourceIDs == nil { admission.sourceIDs.insert(song.sourceID) }
        }
        for song in batch.rows {
            if hasAdmissionFilters {
                switch LibrarySongAdmissionPolicy.verdict(
                    for: song, prefix: prefixes[song.sourceID], tombstones: tombstones, deviceExclusions: exclusions
                ) {
                case .admitted:
                    break
                case .blockedByTombstone(let key):
                    admission.blockedIDs.insert(song.id)
                    if canRevokeTombstones, tombstoneKeyBySongID.updateValue(key, forKey: song.id) == nil {
                        tombstonedCandidates.append(song)
                    }
                    continue
                case .blockedByDeviceExclusion:
                    if deviceExclusionsYieldToReplacedFiles {
                        let retainedRow = Self.retainedRow(forExclusionOf: song, in: retained)
                        if LibrarySongAdmissionPolicy.replacedFileReleasesDeviceExclusion(retained: retainedRow, scanned: song) {
                            admission.replacedExclusions.append((song, retainedRow))
                            break
                        }
                    }
                    admission.blockedIDs.insert(song.id)
                    continue
                }
            }
            keep(song)
        }
        if !tombstonedCandidates.isEmpty {
            admission.hadTombstonedCandidates = true
            let presentSongIDs: Set<String>
            if let precomputed = batch.precomputedDeviceLocalPresentSongIDs,
               batch.precomputedTombstonesRevision == deletedSongIdentitiesRevision {
                presentSongIDs = precomputed
            } else {
                presentSongIDs = deviceLocalFilePresenceProbe?(tombstonedCandidates) ?? []
            }
            for song in tombstonedCandidates {
                guard let recordedKey = tombstoneKeyBySongID[song.id],
                      let key = LibrarySongAdmissionPolicy.revocableTombstoneKey(
                          for: .blockedByTombstone(key: recordedKey),
                          isDeviceLocalFilePresent: presentSongIDs.contains(song.id),
                          detail: deletedSongIdentityDetails[recordedKey],
                          scannedFileSize: song.fileSize,
                          scannedLastModified: song.lastModified,
                          scannedRevision: song.revision
                      ) else { continue }
                admission.revokedKeys.insert(key)
                admission.blockedIDs.remove(song.id)
                keep(song)
            }
        }
        return admission
    }

    /// `addSongs` 剪枝时丢掉的本机保留行:这几个源里、这次没交来的(CUE 分轨按规范化 id 认)。同一个判法既给落地之前的准入
    /// 演算,也交给 `discardRetainedSongs`。
    static func retainedDiscardPredicate(_ batch: IncomingSongBatch, retained: [String: Song]) -> (Song) -> Bool {
        let scannedSourceIDs = batch.affectedSourceIDs ?? Set(batch.rows.map(\.sourceID))
        let scannedIDs = batch.authoritativeIncomingIDs ?? Set(batch.rows.map(\.id))
        let needsCanonicalIDs = retained.values.contains {
            scannedSourceIDs.contains($0.sourceID) && !scannedIDs.contains($0.id) && SourceFileDeletionPolicy.isFileSegment($0)
        }
        let canonicalIDs = needsCanonicalIDs ? Set(scannedIDs.map(TVScanPipelinePolicy.canonicalSongID)) : []
        return { song in
            guard scannedSourceIDs.contains(song.sourceID), !scannedIDs.contains(song.id) else { return false }
            return !SourceFileDeletionPolicy.isFileSegment(song)
                || !canonicalIDs.contains(TVScanPipelinePolicy.canonicalSongID(song.id))
        }
    }

    /// 同 `retainedSongForExclusion(of:)`,在给的保留目录上找(准入演算用的是丢过剪枝那几行的拷贝)。
    private static func retainedRow(forExclusionOf song: Song, in retained: [String: Song]) -> Song? {
        if let row = retained[song.id], row.sourceID == song.sourceID, row.filePath == song.filePath { return row }
        let key = SongLocalRemovalPolicy.segmentExclusionKey(for: song) ?? song.filePath
        return retained.values.first {
            $0.sourceID == song.sourceID && (SongLocalRemovalPolicy.segmentExclusionKey(for: $0) ?? $0.filePath) == key
        }
    }

    // MARK: Apply

    typealias IncomingRemovals = (ids: Set<String>, referenced: [Song])

    /// 恢复软删除的歌单不一定会改成员 ID。按提交时的有效歌单核对，只给命中的行做替换和占位。
    private func incomingRemovals(_ removed: [Song]) -> IncomingRemovals {
        var ids = Set<String>()
        ids.reserveCapacity(removed.count)
        for song in removed { ids.insert(song.id) }
        guard !ids.isEmpty, !playlistSongIDs.isEmpty else { return (ids, []) }
        let referenced = manualPlaylistMemberIDs(among: ids)
        guard !referenced.isEmpty else { return (ids, []) }
        return (ids, referenced.count == removed.count ? removed : removed.filter { referenced.contains($0.id) })
    }

    /// 落地之前(还什么都没动)查一遍要用的都齐了没有:被手动歌单引用的要删的歌,另一份的候选要读过、覆盖它们的标题粗键。
    /// nil = 齐了;否则是为什么不能这样落地。
    func incomingRowsBlocker(_ base: IncomingRowsBase, removals: IncomingRemovals? = nil) -> String? {
        let referenced = (removals ?? incomingRemovals(base.removed)).referenced
        guard !referenced.isEmpty else { return nil }
        let keys = Set(referenced.map { Self.coarseTitleKey($0.title) }.filter { !$0.isEmpty })
        guard base.siblingCandidates != nil, keys.isSubset(of: base.siblingKeys) else {
            return "removed playlist members without sibling candidates (\(referenced.count))"
        }
        return nil
    }

    /// 合并的底与要删的行先按此刻(任何改动之前)的本机移除表筛,与模型里的 `songIndexByID`、`songs` 同一口径;要用的齐了才落地。
    private func applyIncomingRows(
        _ batch: IncomingSongBatch, admission: IncomingAdmission, base: IncomingRowsBase, started: ContinuousClock.Instant
    ) -> Bool {
        var admitted = base
        if !deviceLocalExcludedSongIdentities.isEmpty {
            admitted.stored = base.stored.compactMapValues { admittedOutsideTheModel($0) }
            admitted.removed = base.removed.filter { admittedOutsideTheModel($0) != nil }
        }
        let removals = incomingRemovals(admitted.removed)
        if let why = incomingRowsBlocker(admitted, removals: removals) {
            noteIncomingRowsRefusal(why, batch)
            return false
        }
        commitIncomingRows(batch, admission: admission, base: admitted, started: started, removals: removals)
        return true
    }

    /// 与 `addSongs` 同样的改动、同样的先后;不同在两处:没有数组可改(行按 id 交给旧库与目录),改动先交(`persistSongChanges`)
    /// 再清歌单与最近播放 —— 「在不在曲库里」这时按 id 问目录,先交了才认得出这一批的新行与剪掉的行(同 6b 删歌)。
    func commitIncomingRows(
        _ batch: IncomingSongBatch, admission: IncomingAdmission, base: IncomingRowsBase, started: ContinuousClock.Instant,
        removals: IncomingRemovals? = nil
    ) {
        let playlistCleanupWasVerified = playlistCleanupIsVerified
        if batch.pruneMissingSongs, !deviceLocalExcludedSongsByID.isEmpty {
            discardRetainedSongs(where: Self.retainedDiscardPredicate(batch, retained: deviceLocalExcludedSongsByID))
        }
        if admission.hadTombstonedCandidates { revokeDeletedSongIdentities(admission.revokedKeys) }
        if !admission.replacedExclusions.isEmpty { releaseDeviceLocalExclusions(admission.replacedExclusions) }

        let removed = base.removed
        let (removedIDs, referenced) = removals ?? incomingRemovals(removed)
        // 库里此刻的样子:读出来的行,随着这一批逐首落地跟着变(同一首交来两次时第二次对着第一次的结果)。
        var current = base.stored
        for id in removedIDs { current[id] = nil }
        var appendedOrder: [String] = []
        var appended = Set<String>()
        var changedOrder: [String] = []
        var changedIDs = Set<String>()
        var contentChanged: [Song] = []
        var previousLocationsByID: [String: Song] = [:]
        var replacementIDs: Set<String> = []
        var songListSnapshotChanged = false
        func recordPersistence(_ id: String) {
            guard !appended.contains(id), changedIDs.insert(id).inserted else { return }
            changedOrder.append(id)
        }
        let memo = DerivedIDMemo()
        for song in batch.rows where !admission.blockedIDs.contains(song.id) {
            let existing = current[song.id]
            let merge = mergeIncomingRow(
                song, existing: existing, mergeServerCatalogRows: batch.mergeServerCatalogRows,
                derivedFieldsArePrepared: batch.derivedFieldsArePrepared, memo: memo
            )
            if merge.serverReplacedArtwork || Self.serverWithdrewArtwork(from: existing, to: merge.row) {
                // 封面先查歌曲 id 的镜像再查引用,新引用落下之前先失效(同 `addSongs`)。
                MetadataAssetStore.shared.invalidateCoverCacheSync(forSongID: merge.row.id)
            }
            guard let existing else {
                current[merge.row.id] = merge.row
                if appended.insert(merge.row.id).inserted { appendedOrder.append(merge.row.id) }
                continue
            }
            if merge.movesFile { previousLocationsByID[merge.row.id] = existing }
            switch merge.change {
            case .appended:
                break
            case .contentChanged:
                current[merge.row.id] = merge.row
                contentChanged.append(merge.row)
                replacementIDs.insert(merge.row.id)
                if existing.sourceID != merge.row.sourceID || existing.isPlayable != merge.row.isPlayable {
                    songListSnapshotChanged = true
                }
                recordPersistence(merge.row.id)
                continue
            case .keptMetadata(let changed), .replaced(let changed):
                if changed {
                    current[merge.row.id] = merge.row
                    recordPersistence(merge.row.id)
                }
            }
            if merge.presentationChanged {
                replacementIDs.insert(merge.row.id)
                if existing.sourceID != merge.row.sourceID || existing.isPlayable != merge.row.isPlayable {
                    songListSnapshotChanged = true
                }
            }
        }

        // 按库里的先后交给旧库:改了的已有行按库内位置(目录行号;路上还没提交到目录的排在后面,按这一批里先见到的先后),
        // 新行按交来的先后接在最后 —— 同 `addSongs` 按数组下标排的那一份。
        let existingInLibraryOrder = changedOrder.enumerated().sorted { lhs, rhs in
            let left = base.rowids[lhs.element] ?? .max
            let right = base.rowids[rhs.element] ?? .max
            return left != right ? left < right : lhs.offset < rhs.offset
        }.map(\.element)
        let upserts = (existingInLibraryOrder + appendedOrder).compactMap { current[$0] }
        for removedSong in removed {
            noteDirtyAlbumInferenceTitle(removedSong.albumTitle)
        }
        // 新来的、归组依据或专辑 id 与库里那一行不同的,新旧两个标题都记脏:合并时专辑 id 按它自己重算了,它离开的那张也要重新归。
        for song in upserts where base.stored[song.id].map({ !Self.sharesGroupingInputs($0, song) || $0.albumID != song.albumID }) ?? true {
            for title in [base.stored[song.id]?.albumTitle, song.albumTitle] { noteDirtyAlbumInferenceTitle(title) }
        }
        persistSongChanges(upserts: upserts, deletingIDs: removedIDs, withoutTheModel: true, knownRemovedRows: removed)

        let replacements = referenced.isEmpty ? [:] : siblingReplacements(
            for: referenced, base: base, current: current, changed: changedIDs, appendedOrder: appendedOrder,
            removedIDs: removedIDs
        )
        reassignPlaylistMembers(ofRemoved: referenced, leavingPlaceholders: true, preparedReplacements: replacements)
        recordCarriedMarks(of: removed, origin: .removedSource)
        if removed.isEmpty {
            carryPlaylistCleanupVerification(playlistCleanupWasVerified)
        } else if playlistCleanupWasVerified {
            dropRemovedSongsFromPlaylistsAndHistory(removedIDs)
        }
        cleanPlaylistEntries()
        cleanPlaybackHistoryEntries()
        // 新来的歌可能认得出 iCloud 先到的歌单成员与播放记录(目录候选先答,答不了才占用,同 DL5)。
        schedulePendingIdentityFlush()
        invalidateSearchCaches()
        // 派生集合没有可重建的(目录按写入自己重新分组);Spotlight 的脏位照常(立即 / 合并到延后维护里)。分类输入里的仅歌单
        // 歌曲变了就交给目录(同装着时整库重建拿到的那一份)。
        if !deferredDerivedIndexMaintenancePending, !isRemovingInBulk {
            requestLibraryIndexMaintenance(batch.indexMaintenance, rebuildDerivedCollections: false)
        }
        reclassifyInTheCatalogWithoutTheModel()

        if !replacementIDs.isEmpty {
            lastReplacedSongIDs = replacementIDs
            lastReplacedSong = replacementIDs.count == 1 ? replacementIDs.first.flatMap { current[$0] } : nil
            if songListSnapshotChanged { songListSnapshotInvalidationRevision &+= 1 }
            songReplacementToken = UUID()
        }
        let locationTransitions = previousLocationsByID.values
            .sorted { $0.id < $1.id }
            .compactMap { previous -> (previous: Song, current: Song)? in
                guard let now = current[previous.id], now.filePath != previous.filePath else { return nil }
                return (previous, now)
            }
        if !locationTransitions.isEmpty {
            NotificationCenter.default.post(
                name: .primuseSongLocationChanged,
                object: nil,
                userInfo: [
                    "previousSongs": locationTransitions.map { $0.previous },
                    "songs": locationTransitions.map { $0.current },
                ]
            )
        }
        if !contentChanged.isEmpty {
            NotificationCenter.default.post(name: .primuseSongContentChanged, object: nil, userInfo: ["songs": contentChanged])
        }
        if batch.notifyRemovals && !removed.isEmpty {
            NotificationCenter.default.post(
                name: .primuseSongsRemoved,
                object: self,
                userInfo: ["songs": removed, "songIDs": removedIDs, "sourceIDs": Array(admission.sourceIDs)]
            )
        }
        if batch.notifyRemovals && batch.pruneMissingSongs && !admission.sourceIDs.isEmpty && !isRemovingInBulk {
            NotificationCenter.default.post(
                name: .primuseSourceCatalogPruned,
                object: self,
                userInfo: ["sourceIDs": admission.sourceIDs]
            )
        }
        let elapsed = Int((ContinuousClock.now - started) / .milliseconds(1))
        plog("🧠 S7a: incoming rows applied without the song model songs=\(batch.rows.count) new=\(appendedOrder.count) "
             + "changed=\(changedOrder.count) removed=\(removed.count) blocked=\(admission.blockedIDs.count) ms=\(elapsed)")
    }

    /// 服务器撤掉了书的封面:行里的引用没了,按歌曲 id 存着的那张还在,而没有引用时各处显示的正是它,也要一起丢掉。
    /// 本机刮到、选过的封面记的是文件名,不算。
    nonisolated static func serverWithdrewArtwork(from existing: Song?, to landed: Song) -> Bool {
        guard landed.coverArtFileName == nil, let previous = existing?.coverArtFileName else { return false }
        return SourceArtworkPolicy.isOpaqueCoverReference(previous)
    }

    /// 被手动歌单引用的要删的歌 → 同一首歌的另一份(同 `siblingReplacements(for:)`)。候选是读好的那几行(目录里标题粗筛
    /// 对得上的,库内顺序)叠上这一批落地之后的样子:改了的行换成合并结果(标题变得对不上的去掉,变得对得上的按它的库内位置
    /// 补进来),新行按追加的先后排在最后;去掉要删的、本机移除的 —— 与拿落地之后的整库数组筛出的相同。看不看得见由匹配那一步筛。
    private func siblingReplacements(
        for referenced: [Song], base: IncomingRowsBase, current: [String: Song], changed: Set<String>,
        appendedOrder: [String], removedIDs: Set<String>
    ) -> [String: String] {
        let keys = Set(referenced.map { Self.coarseTitleKey($0.title) }.filter { !$0.isEmpty })
        guard !keys.isEmpty, let read = base.siblingCandidates else { return [:] }
        func eligible(_ song: Song) -> Bool {
            !removedIDs.contains(song.id)
                && keys.contains(Self.coarseTitleKey(song.title)) && admittedOutsideTheModel(song) != nil
        }
        var placed: [(rowid: Int32, song: Song)] = []
        var seen = Set<String>()
        for (rowid, song) in read {
            seen.insert(song.id)
            let now = changed.contains(song.id) ? (current[song.id] ?? song) : song
            if eligible(now) { placed.append((rowid, now)) }
        }
        for id in changed where !seen.contains(id) {
            guard let row = current[id], let rowid = base.rowids[id], eligible(row) else { continue }
            placed.append((rowid, row))
        }
        placed.sort { $0.rowid < $1.rowid }
        var candidates = placed.map(\.song)
        for id in appendedOrder {
            if let row = current[id], eligible(row) { candidates.append(row) }
        }
        return Self.siblingReplacements(for: referenced, among: candidates, visibility: songVisibility)
    }

    private static func inLibraryOrder(_ songs: [Song], rowids: [String: Int32]) -> [Song] {
        songs.enumerated().sorted { lhs, rhs in
            let left = rowids[lhs.element.id] ?? .max
            let right = rowids[rhs.element.id] ?? .max
            return left != right ? left < right : lhs.offset < rhs.offset
        }.map(\.element)
    }

    func noteIncomingRowsRefusal(_ why: String, _ batch: IncomingSongBatch) {
        #if DEBUG
        Self.incomingRowsRefusalsForTesting?.append(why)
        #endif
        plog("🧠 S7a: incoming rows not applied without the song model (\(why)) songs=\(batch.rows.count) "
             + "prune=\(batch.pruneMissingSongs)")
    }

    // MARK: - Fallback row replacements & collaborative albumID writeback

    func replaceSongsFallbackInCatalog(
        _ incoming: [Song],
        choosingCover selectedCover: String?,
        entry: RowReplacementEntry
    ) -> Bool {
        guard let host = catalogHost, hasAuthoritativeCatalog else { return false }
        host.flushAuthoritativeWritesSync()
        guard rowWritesWithoutTheModel != nil else { return false }
        let playlistCleanupWasVerified = playlistCleanupIsVerified
        let updatedSongs = flushPendingAssetReferencePatches(overlaying: incoming)
        guard let lookup = rowWritesWithoutTheModel,
              var current = rowsForWritingWithoutTheModel(updatedSongs.map(\.id), lookup: lookup) else { return false }
        let memo = DerivedIDMemo()
        var order: [String] = []
        var appliedIDs: Set<String> = []
        var lastApplied: Song?
        var artworkChanges: [(songID: String, oldRef: String?, newRef: String?)] = []
        var editTransitions: [(previous: Song, updated: Song)] = []
        var songListSnapshotChanged = false
        var sourceChanged = false
        for updated in updatedSongs {
            guard let previous = current[updated.id] else { continue }
            let oldCoverRef = previous.coverArtFileName
            var s = updated
            if let selectedCover { s.coverArtFileName = selectedCover }
            if Self.sharesGroupingInputs(previous, s) {
                s.albumID = previous.albumID
                s.artistID = previous.artistID
            } else {
                noteDirtyAlbumInferenceTitle(previous.albumTitle)
                Self.fillDerivedIDs(&s, configuration: artistNameConfiguration, memo: memo)
                noteDirtyAlbumInferenceTitle(s.albumTitle)
            }
            applyAutomaticArtistArtwork(to: &s)
            if previous.sourceID != s.sourceID {
                sourceChanged = true
                songListSnapshotChanged = true
            } else if previous.isPlayable != s.isPlayable {
                songListSnapshotChanged = true
            }
            if previous.userMetadataEditedAt != s.userMetadataEditedAt {
                editTransitions.append((previous, s))
            }
            if oldCoverRef != s.coverArtFileName {
                artworkChanges.append((s.id, oldCoverRef, s.coverArtFileName))
            }
            current[s.id] = s
            lastApplied = s
            if appliedIDs.insert(s.id).inserted { order.append(s.id) }
        }
        guard let lastApplied else { return true }
        lastReplacedSong = lastApplied
        lastReplacedSongIDs = appliedIDs
        if songListSnapshotChanged { songListSnapshotInvalidationRevision &+= 1 }
        songReplacementToken = UUID()
        if entry.isBatch {
            if !artworkChanges.isEmpty { postArtworkInvalidations(ArtworkInvalidationNotice(artworkChanges)) }
        } else if let change = artworkChanges.first {
            postArtworkInvalidation(songID: change.songID, oldRef: change.oldRef, newRef: change.newRef)
        }
        invalidateSearchCaches()
        if !deferredDerivedIndexMaintenancePending {
            requestLibraryIndexMaintenance(entry.maintenance, rebuildDerivedCollections: false)
        }
        persistSongChanges(upserts: order.compactMap { current[$0] }, withoutTheModel: true)
        carryPlaylistCleanupVerification(playlistCleanupWasVerified)
        if !entry.isPreparedOffMain {
            cleanPlaylistEntries()
            cleanPlaybackHistoryEntries()
        }
        schedulePendingIdentityFlush()
        if sourceChanged {
            host.flushAuthoritativeWritesSync()
            catalogCollectionLookups = CatalogCollectionLookups()
        }
        if !entry.isPreparedOffMain, !editTransitions.isEmpty {
            userMetadataEditHandler?(editTransitions)
        }
        return true
    }

    func noteDirtyAlbumInferenceTitle(_ rawTitle: String?) {
        guard let title = LibraryGroupingReference.albumArtistInferenceTitle(rawTitle) else { return }
        dirtyAlbumInferenceTitles.insert(title)
    }

    /// 到点自己跑的那个任务也走这里,下面取消的就是它自己,所以活放在另一个任务里做,不然领走标题就停了。前一趟领走的
    /// 标题还没写完时接在它后面:返回时那些也写回去了。目录此刻读不了的留着脏,下一次维护再来。
    func reconcileDirtyAlbumIDsInCatalog() async {
        albumIDReconcileTask?.cancel()
        albumIDReconcileTask = nil
        let previous = albumIDReconcilePass
        let pass = Task {
            await previous?.value
            await self.reconcileTakenAlbumTitles()
        }
        albumIDReconcilePass = pass
        await pass.value
    }

    private func reconcileTakenAlbumTitles() async {
        guard !dirtyAlbumInferenceTitles.isEmpty, let host = catalogHost, hasAuthoritativeCatalog else { return }
        _ = await host.waitUntilAuthoritativeWritesCommitted()
        guard let catalog = host.mirror.caughtUpCatalog, host.pendingWrites.pendingCount == 0 else { return }
        let titles = Array(dirtyAlbumInferenceTitles).sorted()
        dirtyAlbumInferenceTitles.removeAll(keepingCapacity: false)
        let config = artistNameConfiguration
        let unknown = String(localized: "unknown_artist")
        let titleChunkSize = 64
        #if DEBUG
        let didRead = Self.albumTitleRowsReadForTesting
        #endif
        // 还没读的几批,从末尾取。一批要么读成,要么留着脏等下一次维护,要么拆小放回来:这一趟里不重试,一定走得完。
        var batches = stride(from: 0, to: titles.count, by: titleChunkSize).reversed()
            .map { titles[$0..<min(titles.count, $0 + titleChunkSize)] }
        var anyCorrected = false
        while let batch = batches.popLast() {
            let chunk = Set(batch)
            let read: ([LibraryCatalogRegroupRow], Set<String>)?
            do {
                read = try await host.reader.read { _ in
                    try catalog.readingOneVersion { version -> ([LibraryCatalogRegroupRow], Set<String>)? in
                        let rows = try version.regroupRows(albumTitles: chunk, limit: LibraryScale.maxMaterializedRows)
                        #if DEBUG
                        try didRead?(chunk, rows?.count)
                        #endif
                        guard let rows else { return nil }
                        return (rows, try version.directoryAuthoritativeSourceIDs(among: Set(rows.map(\.song.sourceID))))
                    }.value
                }
            } catch {
                // 后面的几批照读:有一批一直读不出来时,不能让排在它后面的永远轮不到。
                noteCatalogByIDReadFailure(error)
                dirtyAlbumInferenceTitles.formUnion(chunk)
                continue
            }
            guard let (rows, authority) = read else {
                // 行数超过物化上限,一行没读:归组只看同一个标题,按整个标题对半拆;单独一个就超的留着脏,下次维护再数。
                if batch.count > 1 {
                    batches += [batch.dropFirst(batch.count / 2), batch.prefix(batch.count / 2)]
                } else {
                    dirtyAlbumInferenceTitles.formUnion(chunk)
                    plog("📚 album ids not checked: one title has more rows than the cap")
                }
                continue
            }
            let admitted = deviceLocalExcludedSongIdentities.isEmpty
                ? rows : rows.filter { admittedOutsideTheModel($0.song) != nil }
            guard !admitted.isEmpty else { continue }
            let corrections = await Task.detached(priority: .utility) { () -> [Song] in
                let expected = LibraryGroupingReference.expectedAlbumIDs(
                    songs: admitted.map(\.song),
                    tracks: admitted.map { AlbumArtistInferencePolicy.Track(song: $0.song, directory: $0.directory) },
                    directoryAuthoritativeSourceIDs: authority,
                    configuration: config,
                    unknownArtist: unknown
                )
                var updates: [Song] = []
                for (row, albumID) in zip(admitted, expected) {
                    guard let albumID, row.song.albumID != albumID else { continue }
                    var corrected = row.song
                    corrected.albumID = albumID
                    updates.append(corrected)
                }
                return updates
            }.value
            guard !corrections.isEmpty else { continue }
            #if DEBUG
            if let pause = Self.albumIDCorrectionsReadyForTesting { await pause() }
            #endif
            guard let current = albumIDCorrectionsOnCurrentRows(corrections, host: host) else {
                dirtyAlbumInferenceTitles.formUnion(chunk)
                continue
            }
            guard !current.isEmpty else { continue }
            anyCorrected = true
            persistSongChanges(upserts: current, withoutTheModel: true)
        }
        if anyCorrected {
            _ = await host.waitUntilAuthoritativeWritesCommitted()
            catalogCollectionLookups = CatalogCollectionLookups()
        }
    }

    /// 算纠正的这会儿歌可能又被改过、删掉:只把专辑 id 补到此刻的行上,不拿读的那一刻的整行盖回去。归组的依据也变了的
    /// 不补,改它的那次写自己会归组。nil:此刻读不出来。
    private func albumIDCorrectionsOnCurrentRows(_ corrections: [Song], host: LibraryCatalogHost) -> [Song]? {
        guard let rows = try? host.songLookup()?.songs(ids: corrections.map(\.id)) else { return nil }
        return zip(corrections, rows).compactMap { corrected, row in
            guard var song = row, song.filePath == corrected.filePath, song.albumVersion == corrected.albumVersion,
                  AlbumArtistInferencePolicy.Track(song: song, directory: nil)
                    == AlbumArtistInferencePolicy.Track(song: corrected, directory: nil) else { return nil }
            song.albumID = corrected.albumID
            return song
        }
    }

    func catalogCollectionAlbumRevision(_ host: LibraryCatalogHost) -> UInt64 {
        var hasher = Hasher()
        hasher.combine(host.revisions.albums)
        hasher.combine(host.mirror.mirroredStoreRevision)
        let stats = host.mirror.statistics
        hasher.combine(stats.appliedOperations)
        hasher.combine(stats.regroupings)
        hasher.combine(stats.importRuns)
        hasher.combine(visibleAlbumsRevision)
        hasher.combine(songMutationGeneration)
        hasher.combine(disabledSourceIDs)
        return UInt64(bitPattern: Int64(hasher.finalize()))
    }

    func catalogCollectionArtistRevision(_ host: LibraryCatalogHost) -> UInt64 {
        var hasher = Hasher()
        hasher.combine(host.revisions.artists)
        hasher.combine(host.mirror.mirroredStoreRevision)
        let stats = host.mirror.statistics
        hasher.combine(stats.appliedOperations)
        hasher.combine(stats.regroupings)
        hasher.combine(stats.importRuns)
        hasher.combine(albumArtistCreditsRevision)
        hasher.combine(songMutationGeneration)
        hasher.combine(disabledSourceIDs)
        hasher.combine(artistNameConfiguration)
        return UInt64(bitPattern: Int64(hasher.finalize()))
    }
}

/// 落地要读的那一份:交来的 id 在曲库里存着的行(带目录行号)、要剪掉的行(库内顺序)、要换到另一份的歌单成员的候选。
extension MusicLibrary {
    struct IncomingRowsBase: Sendable {
        /// 交来的 id 在曲库里存着的行(还没按本机移除表筛)。
        // crash-pattern: allow library-array-property 一次交来的那么多行(一次扫描提交、一个源的一次刷新),落地完就丢
        var stored: [String: Song] = [:]
        /// 这些行在目录里的行号(库内位置);路上还没提交到目录的新行没有。
        var rowids: [String: Int32] = [:]
        /// 剪掉的行,库内顺序。
        // crash-pattern: allow library-array-property 不超过物化上限(`LibraryScale.maxMaterializedRows`),落地完就丢
        var removed: [Song] = []
        /// 剪掉的歌被手动歌单引用时,另一份的候选(目录里标题粗筛对得上的行,带行号,库内顺序)与读它们用的粗键。nil:没读。
        var siblingCandidates: [(rowid: Int32, song: Song)]?
        var siblingKeys: Set<String> = []
    }
}

extension MusicLibrary.IncomingRowsBase {
    /// 只合并的一批:按 id 读(路上的改动先看待写登记,其余看目录),与别的按 id 写同一个读法;行号另查目录(一条语句)。
    init(byID ids: [String], lookup: LibraryCatalogSongLookup) throws {
        for (id, row) in zip(ids, try lookup.songs(ids: ids)) {
            if let row { stored[id] = row }
        }
        let present = Array(stored.keys)
        let batchSize = LibraryScale.maxMaterializedRows / 2
        var start = 0
        while start < present.count {
            let chunk = Array(present[start..<min(present.count, start + batchSize)])
            // 按 id 的连接:这一步在主线程上,不占连接池的读连接。
            for (id, rowid) in zip(chunk, try lookup.catalog.rowidsAtPoint(forIDs: chunk)) {
                if let rowid { rowids[id] = rowid }
            }
            start += chunk.count
        }
    }

    /// 要剪枝的一批:路上的写都确认之后,在目录的一个版本里读 —— 交来的 id 存着的行(带行号)、`pruning` 这几个源里不在
    /// `kept` 中的就是要删的(按 id 一列流式算,只留要删的;读出行按物化上限分块,库内顺序),要删的歌在 `members`(手动歌单
    /// 成员)里时,按它们标题的粗键读另一份的候选。要删的多过 `removalLimit`、候选多过物化上限时抛 `unavailable`
    /// (答不全就不剪)。在主线程外调。
    init(oneVersionOf catalog: LibraryCatalog, ids: [String], pruning sourceIDs: Set<String>, keeping kept: Set<String>,
         members: Set<String>, removalLimit: Int = LibraryScale.maxMaterializedRows,
         siblingLimit: Int = LibraryScale.maxMaterializedRows) throws {
        let read = try catalog.readingOneVersion { version -> MusicLibrary.IncomingRowsBase in
            var base = MusicLibrary.IncomingRowsBase()
            let batchSize = LibraryScale.maxMaterializedRows / 2
            var start = 0
            while start < ids.count {
                let chunk = Array(ids[start..<min(ids.count, start + batchSize)])
                for (rowid, song) in try version.songsInLibraryOrder(ids: chunk) {
                    base.stored[song.id] = song
                    base.rowids[song.id] = rowid
                }
                start += chunk.count
            }
            guard !sourceIDs.isEmpty else { return base }
            var removedIDs: [String] = []
            for sourceID in sourceIDs.sorted() {
                guard let ids = try version.songIDs(.source(sourceID), notIn: kept, limit: removalLimit - removedIDs.count) else {
                    throw LibraryCatalogReaderError.unavailable
                }
                removedIDs += ids
            }
            var removed: [(rowid: Int32, song: Song)] = []
            removed.reserveCapacity(removedIDs.count)
            var chunkStart = 0
            while chunkStart < removedIDs.count {
                let end = min(removedIDs.count, chunkStart + LibraryScale.maxMaterializedRows)
                removed += try version.songsInLibraryOrder(ids: Array(removedIDs[chunkStart..<end]))
                chunkStart = end
            }
            base.removed = removed.sorted { $0.rowid < $1.rowid }.map(\.song)
            let referenced = base.removed.filter { members.contains($0.id) }
            guard !referenced.isEmpty else { return base }
            let keys = Set(referenced.map { MusicLibrary.coarseTitleKey($0.title) }.filter { !$0.isEmpty })
            base.siblingKeys = keys
            guard !keys.isEmpty else {
                base.siblingCandidates = []
                return base
            }
            let subjects = referenced.map { PlaylistEntryMatcher.subject(of: $0) }
            guard let candidates = try version.siblingCandidates(
                for: subjects, coarseTitleKey: MusicLibrary.coarseTitleKey, excludingIDs: Set(removedIDs), limit: siblingLimit
            ) else {
                throw LibraryCatalogReaderError.unavailable
            }
            base.siblingCandidates = candidates
            return base
        }
        self = read.value
    }
}
