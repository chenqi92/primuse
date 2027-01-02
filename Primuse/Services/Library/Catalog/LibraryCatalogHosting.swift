import Foundation
import PrimuseKit

/// `MusicLibrary` 要不要带曲库目录。
enum LibraryCatalogMirroring: Sendable, Equatable {
    /// 默认带权威曲库目录(零启动延迟)。
    case automatic
    case enabled(startDelay: Duration)
    case disabled

    static let defaultStartDelay: Duration = .zero
}

/// 专辑页按发行类别筛(目录那一路):列表查询带上它,取完专辑浏览的键再与 `albumKeys(catalog:)` 求交。手动选的
/// 类别先对到专辑(`LibraryCatalogHost.releaseCategoryOverrides`)。发行类别还没算齐(`releaseCategoriesComplete`
/// 为 false)时不该走这一路;`albumKeys` 给 nil 时调用方照旧用内存模型。
struct LibraryReleaseCategoryFilter: Hashable, Sendable {
    let category: AlbumReleaseCategory
    let overrides: [String: Set<AlbumReleaseCategory>]

    func albumKeys(catalog: LibraryCatalog) throws -> Set<Int32>? {
        try catalog.albumKeys(inReleaseCategory: category, overrides: overrides)
    }
}

/// 艺术家页「不列只有单曲、EP 的人」(目录那一路):专辑艺人列表只留 id 在 `artistIDs(catalog:)` 里的。
/// nil:发行类别还没算齐,调用方照旧用内存模型。
struct LibraryFullReleaseArtistFilter: Hashable, Sendable {
    let overrides: [String: Set<AlbumReleaseCategory>]

    func artistIDs(catalog: LibraryCatalog) throws -> Set<String>? {
        try catalog.albumArtistIDsWithFullReleases(overrides: overrides)
    }
}

/// 目录的持有方(`MusicLibrary`):后台工作此刻能不能做、目录可读状态变了、首次升级迁移完成了。
@MainActor
protocol LibraryCatalogOwner: AnyObject {
    /// 整库的活(迁移、对账、整库重建)此刻能不能做。
    func catalogWorkAllowed() -> Bool
    /// 增量写入此刻要不要为用户的滑动让一让(只看滑动)。
    func catalogIncrementalApplyAllowed() -> Bool
    func catalogReadabilityDidChange(_ readable: Bool)
    func catalogUpgradeDidFinish(needsSonglessSnapshotRewrite: Bool)
}

extension LibraryCatalogOwner {
    func catalogUpgradeDidFinish(needsSonglessSnapshotRewrite: Bool) {}
}

/// 镜像在后台线程上经它问主线程。持有方释放后一律回答「不能做」。
@MainActor
final class LibraryCatalogOwnerLink {
    weak var owner: (any LibraryCatalogOwner)? {
        didSet {
            #if !os(tvOS)
            if let library = owner as? MusicLibrary {
                ShufflePlayCountStore.shared.observe(library: library)
            }
            #endif
        }
    }

    nonisolated init() {}

    func workAllowed() -> Bool {
        owner?.catalogWorkAllowed() ?? false
    }

    func incrementalApplyAllowed() -> Bool {
        owner?.catalogIncrementalApplyAllowed() ?? true
    }

    func readabilityDidChange(_ readable: Bool) {
        owner?.catalogReadabilityDidChange(readable)
        #if !os(tvOS)
        if readable, let library = owner as? MusicLibrary {
            ShufflePlayCountStore.shared.warmCatalogServerCountsIfNeeded(library)
        }
        #endif
    }

    func upgradeDidFinish(needsSonglessRewrite: Bool) {
        owner?.catalogUpgradeDidFinish(needsSonglessSnapshotRewrite: needsSonglessRewrite)
    }
}

#if !os(tvOS)
/// 跟随 `LibraryCatalogHost` 实例的有界首屏热驻留池:离开页面时停掉监听并把已物化分页修剪到首屏前几十项,
/// 再切回同一路由时第 0 帧直接复用现成行号与首屏项,既不常驻视图/封面纹理,也省掉重复查 SQLite。
@MainActor
final class LibraryCatalogWarmPool {
    static let maxSongSlots = 2
    static let maxBrowseSlots = 3
    static let songFirstPageLimit = 64
    static let browseFirstPageLimit = 48

    struct SongSlot {
        let key: SongListCatalogList.Key
        let model: LibraryListModel<LibrarySongListQuery>
        var summary: SongListCatalogList.Summary?
        let summaryBaseScope: LibrarySongScope?
        let summaryListScope: LibrarySongScope?
        var summaryToken: UInt64
    }

    private struct BrowseKey: Hashable {
        let queryType: ObjectIdentifier
        let key: AnyHashable
    }

    private struct BrowseSlot {
        let key: BrowseKey
        let model: AnyObject
        let park: @MainActor () -> Void
        let deactivate: @MainActor () -> Void
    }

    private var songSlots: [SongSlot] = []
    private var browseSlots: [BrowseSlot] = []

    func songSlot(for key: SongListCatalogList.Key) -> SongSlot? {
        guard let idx = songSlots.firstIndex(where: { $0.key == key }) else { return nil }
        let slot = songSlots.remove(at: idx)
        songSlots.append(slot)
        return slot
    }

    func storeSongSlot(_ slot: SongSlot) {
        if let idx = songSlots.firstIndex(where: { $0.key == slot.key }) {
            let previous = songSlots.remove(at: idx)
            if previous.model !== slot.model { previous.model.deactivate() }
        }
        songSlots.append(slot)
        while songSlots.count > Self.maxSongSlots {
            let evicted = songSlots.removeFirst()
            evicted.model.deactivate()
        }
    }

    func updateSongSummary(
        for key: SongListCatalogList.Key,
        summary: SongListCatalogList.Summary?,
        token: UInt64
    ) {
        guard let idx = songSlots.firstIndex(where: { $0.key == key }) else { return }
        songSlots[idx].summary = summary
        songSlots[idx].summaryToken = token
    }

    func peekBrowseModel<Query: LibraryListQuery, Key: Hashable>(for key: Key) -> LibraryListModel<Query>? {
        let composite = BrowseKey(queryType: ObjectIdentifier(Query.self), key: AnyHashable(key))
        return browseSlots.first(where: { $0.key == composite })?.model as? LibraryListModel<Query>
    }

    func browseModel<Query: LibraryListQuery, Key: Hashable>(for key: Key) -> LibraryListModel<Query>? {
        let composite = BrowseKey(queryType: ObjectIdentifier(Query.self), key: AnyHashable(key))
        guard let idx = browseSlots.firstIndex(where: { $0.key == composite }),
              let typed = browseSlots[idx].model as? LibraryListModel<Query> else { return nil }
        let slot = browseSlots.remove(at: idx)
        browseSlots.append(slot)
        return typed
    }

    func storeBrowseModel<Query: LibraryListQuery, Key: Hashable>(_ model: LibraryListModel<Query>, for key: Key) {
        let composite = BrowseKey(queryType: ObjectIdentifier(Query.self), key: AnyHashable(key))
        if let idx = browseSlots.firstIndex(where: { $0.key == composite }) {
            let previous = browseSlots.remove(at: idx)
            if previous.model !== model { previous.deactivate() }
        }
        browseSlots.append(BrowseSlot(
            key: composite,
            model: model,
            park: { [weak model] in model?.parkKeepingFirstPage(maxItems: Self.browseFirstPageLimit) },
            deactivate: { [weak model] in model?.deactivate() }
        ))
        while browseSlots.count > Self.maxBrowseSlots {
            let evicted = browseSlots.removeFirst()
            evicted.deactivate()
        }
    }

    func parkAll() {
        for slot in songSlots {
            slot.model.parkKeepingFirstPage(maxItems: Self.songFirstPageLimit)
        }
        for slot in browseSlots {
            slot.park()
        }
    }

    func clearAll() {
        for slot in songSlots { slot.model.deactivate() }
        songSlots.removeAll()
        for slot in browseSlots { slot.deactivate() }
        browseSlots.removeAll()
    }
}
#endif

/// 一个 `MusicLibrary` 的目录全套:后台镜像、读接口、可观察修订号、升级迁移状态。
@MainActor
final class LibraryCatalogHost {
    let directory: URL
    let mirror: LibraryCatalogMirror
    let reader: LibraryCatalogReader
    let revisions: LibraryCatalogRevisions
    let link: LibraryCatalogOwnerLink
    let migrationTracker: CatalogUpgradeMigrationTracker
    #if !os(tvOS)
    let warmPool = LibraryCatalogWarmPool()
    #endif
    /// 内存层刚发出、目录工作队列还没确认提交的改动(按 id 读目录时先看这里)。
    let pendingWrites: LibraryPendingSongWrites
    private let relay: LibraryCatalogEventRelay
    private var pendingBootstrapPlan: CatalogAuthoritativeBootstrapPlan?
    /// 目录可能缺歌的那一刻:从空重新开始(文件损坏或者不见了,当时小状态还在),或者升级迁移与旧库对不上、从兜底
    /// 文件导入;nil:不是,或者歌已经重新扫描补齐。
    /// 有值的这段时间里「目录里没有这首歌」不能证明歌不在了:歌单成员、最近播放不照它清。
    private(set) var rebuiltAfterCorruptionAt: Date?
    /// 此刻有几趟成批删除在跑（`MusicLibrary.beginBulkRemoval`）。
    var bulkRemovals = 0
    /// 曲库上次看到的「不放进资料库」标签的指纹(没有这种标签时空串);nil:还没看过(`refreshIfShownExclusionsChanged`)。
    var seenExclusions: String?
    #if DEBUG
    /// 测试、量时间:启动时按旧库的变更流水追的行数上限(0:一律整库对账,量没有流水时的开销)。
    static var journalCatchUpMaximumRowsForTesting: Int?
    /// 测试:逐批导入进度回调,返回 false 时模拟进程被杀中断迁移。
    static var importBatchHookForTesting: (@Sendable (LibraryCatalogImportProgress) -> Bool)?
    /// 测试:覆盖首次升级导入的批大小。
    static var importBatchSizeForTesting: Int?
    /// 测试:代替设备此刻热不热、是不是低电量(测试机自己可能就在省电)。
    static var deviceIsConstrainedForTesting: (@Sendable () -> Bool)?
    /// 测试:每次要把排着的写入落进目录之前调一次(在目录的工作队列上);不返回就是写得慢,抛错就是这一次没写成。
    static var authoritativeWriteHookForTesting: (@Sendable () throws -> Void)?
    #endif

    init(
        directory: URL,
        startDelay: Duration,
        ownerReadyAtInit: Bool = true,
        log: @escaping @Sendable (String) -> Void
    ) {
        self.directory = directory
        // 诊断日志模式下记耗时长的目录语句;只对这之后准备的连接生效,所以放在打开目录之前。
        LibraryCatalogSlowStatementReporter.installIfDiagnosing()
        let link = LibraryCatalogOwnerLink()
        let revisions = LibraryCatalogRevisions()
        let rowCache = LibraryRowCache()
        let pendingWrites = LibraryPendingSongWrites()
        #if !os(tvOS)
        let warmPool = self.warmPool
        #endif
        let relay = LibraryCatalogEventRelay(rowCache: rowCache, revisions: revisions, pendingWrites: pendingWrites) { readable in
            #if !os(tvOS)
            if !readable { warmPool.clearAll() }
            #endif
            link.readabilityDidChange(readable)
        }
        if !ownerReadyAtInit {
            relay.holdChangesUntilOwnerIsReady()
        }
        var environment = LibraryCatalogMirrorEnvironment(
            catalogURL: directory.appendingPathComponent("library-catalog.sqlite"),
            storeURL: directory.appendingPathComponent("library-songs.sqlite")
        )
        environment.startDelay = startDelay
        environment.resumeDelay = min(startDelay, .seconds(1))
        environment.log = log
        environment.interactionGate = { await link.workAllowed() }
        environment.incrementalApplyGate = { await link.incrementalApplyAllowed() }
        AppBackgroundFlag.startObserving()
        environment.isAppInBackground = { AppBackgroundFlag.flag.isSet }
        environment.deviceIsConstrained = { LibraryCatalogMirror.currentDeviceIsConstrained() }
        #if DEBUG
        if let constrained = Self.deviceIsConstrainedForTesting { environment.deviceIsConstrained = constrained }
        if let rows = Self.journalCatchUpMaximumRowsForTesting { environment.journalCatchUpMaximumRows = rows }
        if let hook = Self.importBatchHookForTesting { environment.importBatchHook = hook }
        if let batchSize = Self.importBatchSizeForTesting { environment.importBatchSize = batchSize }
        environment.authoritativeWriteHook = Self.authoritativeWriteHookForTesting
        #endif
        let mirror = LibraryCatalogMirror(environment: environment, pendingWrites: pendingWrites) { relay.handle($0) }
        self.mirror = mirror
        self.reader = LibraryCatalogReader(catalog: { [weak mirror] in mirror?.readableCatalog }, rowCache: rowCache)
        self.revisions = revisions
        self.link = link
        self.pendingWrites = pendingWrites
        self.relay = relay

        let plan = CatalogAuthoritativeBootstrapPlan.openAndClassify(directory: directory, log: log)
        switch plan {
        case .authoritativeReady(let catalog, _), .needsCatchUpAndPromote(let catalog, _, _, _),
             .needsFullImport(let catalog, _, _, _):
            self.rebuiltAfterCorruptionAt = try? catalog.rebuiltAfterCorruptionAt()
        case .failed:
            break
        }
        switch plan {
        case .authoritativeReady(let catalog, let checkRetiredCleanup):
            if ownerReadyAtInit, link.owner != nil {
                mirror.primeInteractionFlags(
                    workAllowed: link.workAllowed(), applyAllowed: link.incrementalApplyAllowed()
                )
            }
            mirror.configureAuthoritativeReady(catalog: catalog, ownerReady: ownerReadyAtInit, pendingWrites: pendingWrites)
            if ownerReadyAtInit { revisions.setReadable(true) }
            self.migrationTracker = CatalogUpgradeMigrationTracker(initialState: .ready)
            if checkRetiredCleanup {
                let sessionID = CatalogUpgradeLaunchSession.currentID
                mirror.workQueue.async {
                    CatalogAuthoritativeBootstrapPlan.cleanupRetiredLegacyFilesIfNeeded(
                        directory: directory, catalog: catalog, sessionID: sessionID, log: log
                    )
                }
            }
        case .needsCatchUpAndPromote(let catalog, _, let imported, let total),
             .needsFullImport(let catalog, _, let imported, let total):
            mirror.prepareForUpgradeMigration(catalog: catalog, ownerReady: ownerReadyAtInit, pendingWrites: pendingWrites)
            self.migrationTracker = CatalogUpgradeMigrationTracker(
                initialState: .migrating(imported: imported, total: total, phase: .importingSongs)
            )
            self.pendingBootstrapPlan = plan
        case .failed(let message):
            mirror.poison()
            pendingWrites.suspend()
            self.migrationTracker = CatalogUpgradeMigrationTracker(initialState: .failed(message))
        }
    }

    var upgradeMigrationState: CatalogUpgradeMigrationState { migrationTracker.state }
    var isAuthoritativeReady: Bool { mirror.isAuthoritativeReady }
    var isUpgradeMigrating: Bool { migrationTracker.state.isMigrating }

    func beginUpgradeMigrationIfNeeded(
        inputs: LibraryCatalogMirrorInputs,
        excludingSong: (@Sendable (Song) -> Bool)?
    ) {
        guard let plan = pendingBootstrapPlan else { return }
        pendingBootstrapPlan = nil
        let tracker = migrationTracker
        let ownerLink = link
        // 初始化时读记号是在迁移之前:迁移做完时目录新记下的「可能缺歌」(与旧库对不上、从兜底文件导入)先记到这边,
        // 再告诉持有方,它随后那一遍歌单与最近播放的清理照它跳过。这里只记不清,清只走补齐那条路。
        let onCompleted: @MainActor @Sendable (Bool, Date?) -> Void = { [weak self] needsRewrite, mayBeMissingSongsSince in
            if let mayBeMissingSongsSince, let self, self.rebuiltAfterCorruptionAt == nil {
                self.rebuiltAfterCorruptionAt = mayBeMissingSongsSince
            }
            ownerLink.upgradeDidFinish(needsSonglessRewrite: needsRewrite)
        }
        switch plan {
        case .needsCatchUpAndPromote(let catalog, let legacy, _, _):
            mirror.startUpgradeMigration(
                catalog: catalog, legacy: legacy, isCatchUpOnly: true,
                initialInputs: inputs, excludingSong: excludingSong,
                pendingWrites: pendingWrites, tracker: tracker, onCompleted: onCompleted
            )
        case .needsFullImport(let catalog, let legacy, _, _):
            mirror.startUpgradeMigration(
                catalog: catalog, legacy: legacy, isCatchUpOnly: false,
                initialInputs: inputs, excludingSong: excludingSong,
                pendingWrites: pendingWrites, tracker: tracker, onCompleted: onCompleted
            )
        case .authoritativeReady, .failed:
            break
        }
    }

    func enqueueAuthoritativeApply(
        upserts: [Song],
        deletingIDs: Set<String> = [],
        renaming: [String: String] = [:],
        throughSequence: UInt64?
    ) {
        mirror.enqueueAuthoritativeApply(
            upserts: upserts, deletingIDs: deletingIDs, renaming: renaming,
            throughSequence: throughSequence, pendingWrites: pendingWrites
        )
    }

    /// 每个音乐源都重新完整扫描过了:目录补齐,「目录里没有」重新算数。
    func finishRebuildAfterCorruption() {
        guard rebuiltAfterCorruptionAt != nil else { return }
        rebuiltAfterCorruptionAt = nil
        mirror.clearRebuiltAfterCorruptionMarker()
    }

    /// 目录从空重新开始之后,一个源完整扫描并提交了一遍。`requiredSourceIDs`:此刻要求补齐的源
    /// (扫描过、没删掉的,含停用的:停用源的歌也在目录里,歌单会引用到)。都补齐时记号自己去掉。
    func noteSourceRefilled(_ sourceID: String, requiredSourceIDs: Set<String>) {
        guard rebuiltAfterCorruptionAt != nil else { return }
        mirror.noteSourceRefilled(sourceID, required: requiredSourceIDs) { [weak self] in
            self?.rebuiltAfterCorruptionAt = nil
        }
    }

    func flushAuthoritativeWritesSync() {
        mirror.flushAuthoritativeWritesSync(pendingWrites: pendingWrites)
        relay.drain()
    }

    /// 主线程上同步要答案、又不值得等积压写完的调用方用(界面、智能歌单、Siri、合并 iCloud 歌单时认歌):至多等 `limit`。
    /// 刚改的几首几毫秒就写完,读到的与 `flushAuthoritativeWritesSync()` 之后一样;一轮扫描交来几万首时到点返回 false,
    /// 剩下的在后台接着写,写进去后目录修订号变了,读它的界面、还没认出的歌各自再来一次。
    @discardableResult
    func flushAuthoritativeWritesBriefly(limit: DispatchTimeInterval = .milliseconds(250)) -> Bool {
        let finished = mirror.flushAuthoritativeWrites(waitingAtMost: limit, pendingWrites: pendingWrites)
        relay.drain()
        return finished
    }

    func waitUntilAuthoritativeWritesCommitted(throughSequence: UInt64? = nil) async -> Bool {
        let ok = await mirror.waitUntilAuthoritativeWritesCommitted(throughSequence: throughSequence, pendingWrites: pendingWrites)
        relay.drain()
        return ok
    }

    /// 主线程上的 async 调用方读目录之前用,代替 `flushAuthoritativeWritesSync()`:等目录确认到此刻交来的最后一批
    /// 歌曲写入,不占着主线程。同步冲洗要在调用方线程上等工作队列把手头那批连同积压的写全做完,大曲库一轮扫描
    /// 交来几十万首新歌时要等几分钟,退到后台被系统结束时也结束不了(0x8BADF00D)。
    /// false:等到上限还有没写进目录的(此刻读到的缺最近交来的歌);目录不跟写(停下、出错)时没有要等的,给 true。
    func catchUpWithQueuedWrites() async -> Bool {
        if await waitUntilAuthoritativeWritesCommitted(throughSequence: pendingWrites.lastSequence) { return true }
        return pendingWrites.pendingCount == 0
    }

    /// 清封面、歌词缓存之前用:删歌这一刻,删掉的行和换上来的新行多半还排着队没写进目录;目录损坏后重建的,歌要等
    /// 重新扫描才补齐。这些时候(以及目录读不了时)给 nil,先不清:多留的缓存以后还能清,删错的要重新去取。
    func readerForCacheCleanup() async -> LibraryCatalogReader? {
        guard rebuiltAfterCorruptionAt == nil, await catchUpWithQueuedWrites(), revisions.isReadable else { return nil }
        return reader
    }

    /// 一批一批往目录交很多行的调用方,交下一批之前用:等目录写完第 `sequence` 批(含),不等之后别人交来的。
    /// 写入在让路、在退避重试、App 被挂起时都接着等;false:等不到了 —— 目录出错不再写、停下了,或者调用方取消了。
    /// 确认一到就返回;五秒只用来发现「停下了」与「取消了」,这两样没有人来叫醒。
    func waitUntilWritten(through sequence: UInt64) async -> Bool {
        while !Task.isCancelled {
            if await pendingWrites.waitUntilAcknowledged(through: sequence, timeout: .seconds(5)) { return true }
            guard !mirror.isStopped, pendingWrites.answersLikeMemory, pendingWrites.lastSequence >= sequence else { return false }
        }
        return false
    }

    func replaceAllAuthoritativeSongsSync(
        _ songs: [Song],
        snapshotImportID: String? = nil,
        writer: (@Sendable (LibraryCatalog, [Song], String?) throws -> Void)? = nil
    ) throws {
        try mirror.replaceAllAuthoritativeSongsSync(
            songs, snapshotImportID: snapshotImportID, pendingWrites: pendingWrites, writer: writer
        )
        relay.drain()
    }

    func replaceAllAuthoritativeSongsAndWait(
        _ songs: [Song],
        snapshotImportID: String? = nil,
        writer: (@Sendable (LibraryCatalog, [Song], String?) throws -> Void)? = nil
    ) async -> Bool {
        let tracksProgress = writer == nil && songs.count >= CatalogSnapshotReplaceState.progressThreshold
        let tracker = migrationTracker
        let finished = InteractionFlag()
        if tracksProgress {
            tracker.updateSnapshotReplace(.replacing(imported: 0, total: songs.count, phase: .importingSongs))
        }
        defer {
            if tracksProgress {
                finished.set(true)
                tracker.updateSnapshotReplace(.idle)
            }
        }
        var progressCallback: (@Sendable (Int, Int, CatalogUpgradeMigrationPhase) -> Void)?
        if tracksProgress {
            progressCallback = { (imported: Int, total: Int, phase: CatalogUpgradeMigrationPhase) -> Void in
                guard !finished.isSet else { return }
                _ = Task { @MainActor in
                    guard !finished.isSet else { return }
                    tracker.updateSnapshotReplace(.replacing(imported: imported, total: total, phase: phase))
                }
            }
        }
        let ok = await mirror.replaceAllAuthoritativeSongsAndWait(
            songs, snapshotImportID: snapshotImportID, pendingWrites: pendingWrites,
            writer: writer, onProgress: progressCallback
        )
        relay.drain()
        return ok
    }

    func removeSongsInSources(_ sourceIDs: Set<String>, referencingIDs: Set<String>) async throws -> LibraryCatalogSourceRemovalResult {
        let result = try await mirror.removeSongsInSources(sourceIDs, referencingIDs: referencingIDs, pendingWrites: pendingWrites)
        relay.drain()
        return result
    }

    /// 专辑的发行类别能从目录答:目录可读、发行类别已经算齐(从 v3 升上来、后台还没补完时为 false,这时专辑页的
    /// 发行类别筛选、艺术家页「不列只有单曲、EP 的人」照旧用内存模型)。在视图里读会跟着它变:镜像的记号不可观察,
    /// 补算到齐时镜像发一次 `.invalidatedAll`,`revisions.everything` 跟着变;打开后头一次查明本来就齐,只有
    /// `revisions.releaseCategories` 变。
    var releaseCategoriesComplete: Bool {
        _ = (revisions.everything, revisions.releaseCategories)
        return mirror.releaseCategoriesComplete && revisions.isReadable
    }

    /// 用户手动选的发行类别,对到专辑:按专辑记的直接用,按歌记的按歌此刻所在的专辑(只看启用的源里的歌,从目录
    /// 查),同一张专辑以最新的那次为准 —— 与内存里 `MusicLibrary.resolvedReleaseOverrides` 同一个规则
    /// (`AlbumReleaseCategoryStore.Snapshot.resolved`)。nil:目录此刻读不了。
    nonisolated static func releaseCategoryOverrides(
        _ snapshot: AlbumReleaseCategoryStore.Snapshot, catalog: LibraryCatalog
    ) -> [String: Set<AlbumReleaseCategory>]? {
        guard !snapshot.isEmpty else { return [:] }
        guard let albumIDs = try? catalog.visibleAlbumIDs(forSongIDs: snapshot.songIDs) else { return nil }
        return snapshot.resolved(albumIDForSong: { albumIDs[$0] })
    }

    /// 能按 id 从目录读出与内存模型此刻相同的歌时给出读法:目录已经跟上旧库、在跟写、没有等着跟上的整份替换。
    ///
    /// 不变量在这里把关:答案只从 `mirror.caughtUpCatalog` 出 —— 目录落后旧库(刚打开还没按流水追上、
    /// 正在整库对账或导入)时它是 nil,这里就是 nil,调用方照内存模型没装好的答法,不会读到旧值。
    /// 持有方发布之前(`readableCatalog` 还不给列表读者)也能有:目录提前启动、追上了就行。
    func songLookup() -> LibraryCatalogSongLookup? {
        guard pendingWrites.answersLikeMemory, let catalog = mirror.caughtUpCatalog else { return nil }
        return LibraryCatalogSongLookup(catalog: catalog, pendingWrites: pendingWrites, rowCache: reader.rowCache)
    }

    /// 持有方已发布正式输入。
    func ownerBecameReady() {
        relay.ownerBecameReady()
        mirror.primeInteractionFlags(
            workAllowed: link.workAllowed(), applyAllowed: link.incrementalApplyAllowed()
        )
        mirror.ownerBecameReady()
        if mirror.isAuthoritativeReady {
            revisions.setReadable(true)
            // 曲库能用了:磁盘整理(日志、搜索索引、遗留临时文件)排在一分钟之后,不挡启动。
            LibraryDiskReclaim.catalogDidAttach()
        }
    }

    /// 一个绑在这个目录上的歌曲列表模型。
    func songList(
        _ content: LibrarySongListQuery.Content,
        find: LibraryFindPolicy.Query? = nil,
        sourceRanking: LibrarySongSourceRanking = .name
    ) -> LibraryListModel<LibrarySongListQuery> {
        LibraryListModel(
            query: LibrarySongListQuery(content, find: find, sourceRanking: sourceRanking),
            reader: reader,
            revisions: revisions
        )
    }

    func albumList(visibleOnly: Bool = true) -> LibraryListModel<LibraryAlbumListQuery> {
        LibraryListModel(query: LibraryAlbumListQuery(visibleOnly: visibleOnly), reader: reader, revisions: revisions)
    }

    func artistList(visibleOnly: Bool = true) -> LibraryListModel<LibraryArtistListQuery> {
        LibraryListModel(query: LibraryArtistListQuery(visibleOnly: visibleOnly), reader: reader, revisions: revisions)
    }
}

/// 按 id 读目录(还在路上的改动先看待写登记,再看行缓存,最后才查目录),与内存模型 `storedSong(id:)` 的答案
/// 相同(含停用源)。可以带到主线程外用;途中目录不能再这样答时抛 `unavailable`,调用方改读内存模型。
struct LibraryCatalogSongLookup: Sendable {
    let catalog: LibraryCatalog
    let pendingWrites: LibraryPendingSongWrites
    /// 目录这一边读过的行:与列表页共用的那份有界缓存,目录每次提交后按行号失效。
    let rowCache: LibraryRowCache

    func song(id: String) throws -> Song? {
        guard pendingWrites.answersLikeMemory else { throw LibraryCatalogReaderError.unavailable }
        return try pendingWrites.resolve(id) { try rowCache.song(id: $0, in: catalog) }
    }

    /// 按 id 取一批,与输入一一对应(没有的位置为 nil)。目录那一边一次查回来,不是一首一查。
    /// 结果的大小由调用方给的 id 决定(一张歌单的全部成员);这里分批读,每批不超过物化上限。
    func songs(ids: [String]) throws -> [Song?] {
        guard pendingWrites.answersLikeMemory else { throw LibraryCatalogReaderError.unavailable }
        // 由改名而来的 id 要连旧 id 那一行一起查,一批按一半算。
        let batchSize = LibraryScale.maxMaterializedRows / 2
        guard ids.count > batchSize else { return try resolve(ids) }
        var result: [Song?] = []
        result.reserveCapacity(ids.count)
        var start = 0
        while start < ids.count {
            let end = min(ids.count, start + batchSize)
            result.append(contentsOf: try resolve(Array(ids[start..<end])))
            start = end
        }
        return result
    }

    /// 这些 id 各在哪个音乐源里,与输入一一对应;不在曲库里的是 nil。只读源那一列,不取出行;
    /// 还在路上的改动照待写登记算(路上写过的用路上那一版的源,路上删掉的算不在)。
    func sourceIDs(ids: [String]) throws -> [String?] {
        guard pendingWrites.answersLikeMemory else { throw LibraryCatalogReaderError.unavailable }
        guard !ids.isEmpty else { return [] }
        let pending = pendingWrites.lookups(ids)
        // 由改名而来、目录还没改名的那几首按旧 id 查。
        var asked = ids
        if let pending {
            for case .renamed(let oldID) in pending { asked.append(oldID) }
        }
        var stored: [String: String] = [:]
        var start = 0
        while start < asked.count {
            let end = min(asked.count, start + LibraryScale.maxMaterializedRows)
            // 主线程上也会调:走按 id 读专用的连接,不排在连接池里被整表读占着的两条读连接后面。
            stored.merge(try catalog.sourceIDsAtPoint(forIDs: Array(asked[start..<end]))) { first, _ in first }
            start = end
        }
        return ids.enumerated().map { offset, id in
            switch pending?[offset] ?? .unknown {
            case .unknown: return stored[id]
            case .present(let song): return song.sourceID
            case .deleted: return nil
            case .renamed(let oldID): return stored[oldID] ?? stored[id]
            }
        }
    }

    /// 按音乐源数存着的歌(含停用源),还在路上的改动算在内;`removedIDs` 里的当作已经删掉。
    /// 先取覆盖层快照,再在同一个读版本里读计数与这些 id 所在的源:后台镜像刚落盘并清掉覆盖层时,不会一边读到旧计数一边看到空覆盖层。
    func songCountsBySource(treatingAsRemoved removedIDs: Set<String> = []) throws -> [String: Int] {
        let (pending, ids) = try pendingOverlayIDs(treatingAsRemoved: removedIDs)
        guard !ids.isEmpty else { return try catalog.songCountsBySource(.everything) }
        let (rawCounts, catalogSource) = try catalog.readingOneVersion { version in
            try version.songCountsAndSources(.everything, forIDs: ids)
        }.value
        return Self.counts(rawCounts, applying: pending, treatingAsRemoved: removedIDs, ids: ids, catalogSource: catalogSource)
    }

    /// 覆盖层快照(读两次门:读之前与之后覆盖层都得答得像内存)与要核对的 id(路上改过的、改名前的旧 id、当作已删的)。
    func pendingOverlayIDs(
        treatingAsRemoved removedIDs: Set<String>
    ) throws -> (pending: [String: LibrarySongOverlay.Lookup], ids: Set<String>) {
        guard pendingWrites.answersLikeMemory else { throw LibraryCatalogReaderError.unavailable }
        let pending = pendingWrites.pendingLookups()
        guard pendingWrites.answersLikeMemory else { throw LibraryCatalogReaderError.unavailable }
        var ids = Set(pending.keys).union(removedIDs)
        for case .renamed(let oldID) in pending.values { ids.insert(oldID) }
        return (pending, ids)
    }

    /// 把路上的改动按「改前在哪个源、改后在哪个源」摊到目录里读出的计数上。
    static func counts(
        _ rawCounts: [String: Int], applying pending: [String: LibrarySongOverlay.Lookup],
        treatingAsRemoved removedIDs: Set<String>, ids: Set<String>, catalogSource: [String: String]
    ) -> [String: Int] {
        var counts = rawCounts
        for id in ids {
            let before = catalogSource[id]
            let after: String?
            if removedIDs.contains(id) {
                after = nil
            } else {
                switch pending[id] {
                case .present(let song)?: after = song.sourceID
                case .deleted?: after = nil
                // 目录还没改名时这一行还在旧 id 上;已经改了就在新 id 上。
                case .renamed(let oldID)?: after = catalogSource[oldID] ?? before
                case .unknown?, nil: after = before
                }
            }
            guard before != after else { continue }
            if let before { counts[before, default: 0] -= 1 }
            if let after { counts[after, default: 0] += 1 }
        }
        return counts
    }

    /// 标题满足 `matches` 的歌(含停用源),库内顺序;路上改过的换成路上的那一版,路上删掉的不给,
    /// 路上新写入而目录还没有的补在后面。只读标题一列来筛,命中的才物化。
    /// 命中超过 `limit` 时为 nil:候选不全,不能拿来做匹配。
    func songs(
        titleMatching matches: (String) -> Bool, limit: Int = LibraryScale.maxMaterializedRows
    ) throws -> [Song]? {
        guard pendingWrites.answersLikeMemory else { throw LibraryCatalogReaderError.unavailable }
        // 先取覆盖层快照再扫目录:扫描途中落盘并清掉的新写入不会两头都看不到(删歌时找同曲副本接替歌单成员靠它)。
        let pending = pendingWrites.pendingLookups()
        var rowids: [Int32] = []
        var overflowed = false
        try catalog.forEachSongTitle(.everything) { rowid, title in
            guard matches(title) else { return true }
            guard rowids.count < limit else {
                overflowed = true
                return false
            }
            rowids.append(rowid)
            return true
        }
        guard !overflowed else { return nil }
        let committed = try catalog.songs(rowids: rowids)
        guard !pending.isEmpty else { return committed }
        var result: [Song] = []
        var included = Set<String>()
        for song in committed {
            switch pending[song.id] {
            case .present(let current)?:
                included.insert(song.id)
                if matches(current.title) { result.append(current) }
            case .deleted?:
                continue
            case .renamed?, .unknown?, nil:
                included.insert(song.id)
                result.append(song)
            }
        }
        let late = pending.values.compactMap { state -> Song? in
            guard case .present(let song) = state, !included.contains(song.id), matches(song.title) else { return nil }
            return song
        }.sorted { $0.id < $1.id }
        return result + late
    }

    /// 别的设备的歌单成员、播放记录认本机的歌要的候选(CK-b):标题在 `titles` 里或路径在 `paths` 里的歌(含停用源),
    /// 库内顺序,按原文比(与拿整库数组一遍筛的相同)。候选行由目录找(`LibraryCatalog.identityCandidateRowids`:键可信时走
    /// 标题主体键与路径哈希的索引,否则整库读标题、路径两列),命中的才物化;列里 NUL 换成了 U+FFFD,带 U+FFFD 的行物化出
    /// 原文后再比。还在路上的改动算在内(调用方在主线程上,不等积压写完):改过的换成路上那一版,删掉的不给,新来的补在后面。
    /// 命中超过 `limit` 时为 nil:候选不全,不能拿来认。
    func identityCandidates(
        titles: Set<String>, paths: Set<String>, limit: Int = LibraryScale.maxMaterializedRows
    ) throws -> (songs: [Song], usedIndexes: Bool)? {
        guard pendingWrites.answersLikeMemory else { throw LibraryCatalogReaderError.unavailable }
        guard !titles.isEmpty || !paths.isEmpty else { return ([], true) }
        func matches(_ song: Song) -> Bool { titles.contains(song.title) || paths.contains(song.filePath) }
        // 先取快照再读目录,理由同 `songs(titleMatching:)`。
        let pending = pendingWrites.pendingLookups()
        guard let found = try catalog.identityCandidateRowids(titles: titles, paths: paths, limit: limit) else { return nil }
        let committed = try catalog.songs(rowids: found.rowids).filter(matches)
        guard !pending.isEmpty else { return (committed, found.usedIndexes) }
        var renamedTo: [String: String] = [:]
        for (newID, state) in pending { if case .renamed(let oldID) = state { renamedTo[oldID] = newID } }
        var songs: [Song] = [], included = Set<String>()
        for var song in committed {
            if case .deleted? = pending[song.id], let newID = renamedTo[song.id] { song.id = newID }
            switch pending[song.id] {
            case .present(let current)?:
                if matches(current), included.insert(current.id).inserted { songs.append(current) }
            case .deleted?:
                continue
            case .renamed?, .unknown?, nil:
                if included.insert(song.id).inserted { songs.append(song) }
            }
        }
        let late = pending.values.compactMap { state -> Song? in
            guard case .present(let song) = state, !included.contains(song.id), matches(song) else { return nil }
            return song
        }
        guard songs.count + late.count <= limit else { return nil }
        return (songs + late.sorted { $0.id < $1.id }, found.usedIndexes)
    }

    /// 流式遍历单个音乐源的歌曲(含停用源与在途写入覆盖层),不在内存保留整源数组。
    func forEachSong(inSourceID sourceID: String, _ body: (Song) -> Void) throws {
        guard pendingWrites.answersLikeMemory else { throw LibraryCatalogReaderError.unavailable }
        let pending = pendingWrites.pendingLookups()
        var renamedTargets: [String: String] = [:]
        for (newID, state) in pending {
            if case .renamed(let oldID) = state { renamedTargets[oldID] = newID }
        }
        var seen = Set<String>()
        try catalog.forEachSong(.source(sourceID, includesDisabled: true)) { _, song in
            switch pending[song.id] {
            case .deleted?:
                seen.insert(song.id)
                if let newID = renamedTargets[song.id] {
                    seen.insert(newID)
                    var moved = song
                    moved.id = newID
                    body(moved)
                }
            case .present(let updated)?:
                seen.insert(song.id)
                if updated.sourceID == sourceID { body(updated) }
            case .renamed?:
                seen.insert(song.id)
                body(song)
            case .unknown?, nil:
                body(song)
            }
            return true
        }
        for id in pending.keys.sorted() where !seen.contains(id) {
            if case .present(let added)? = pending[id], added.sourceID == sourceID {
                body(added)
            }
        }
    }

    /// 同 `LibraryPendingSongWrites.resolve`,一批一起做。
    private func resolve(_ ids: [String]) throws -> [Song?] {
        guard let pending = pendingWrites.lookups(ids) else { return try rowCache.songs(ids: ids, in: catalog) }
        var catalogIDs: [String] = []
        for (offset, state) in pending.enumerated() {
            switch state {
            case .unknown:
                catalogIDs.append(ids[offset])
            case .renamed(let oldID):
                catalogIDs.append(oldID)
                catalogIDs.append(ids[offset])
            case .present, .deleted:
                break
            }
        }
        let fetched = try rowCache.songs(ids: catalogIDs, in: catalog)
        var catalogSongs: [String: Song] = [:]
        for (id, song) in zip(catalogIDs, fetched) {
            if let song { catalogSongs[id] = song }
        }
        return pending.enumerated().map { offset, state in
            switch state {
            case .unknown:
                return catalogSongs[ids[offset]]
            case .present(let song):
                return song
            case .deleted:
                return nil
            case .renamed(let oldID):
                // 目录还没改名时读旧 id 那一行换上新 id,已经改了就读新 id。
                guard var moved = catalogSongs[oldID] else { return catalogSongs[ids[offset]] }
                moved.id = ids[offset]
                return moved
            }
        }
    }
}

extension LibraryCatalogMirror {
    /// 同 `flushAuthoritativeWritesSync`,但调用方至多等 `limit`;没等完的那一遍照样在工作队列上写完。返回 false:还没写完。
    /// 上一次没等到的那一遍还在写时马上返回:积压期间界面重画多少次也只等一次。
    func flushAuthoritativeWrites(waitingAtMost limit: DispatchTimeInterval, pendingWrites: LibraryPendingSongWrites) -> Bool {
        guard hasPendingSyncWork(pendingWrites: pendingWrites), DispatchQueue.getSpecific(key: Self.workQueueKey) != true else {
            flushAuthoritativeWritesSync(pendingWrites: pendingWrites)
            return true
        }
        guard briefFlushIsRunning.claim() else { return false }
        let wasFlushing = isFlushingSync.isSet
        // 用 `DispatchWorkItem.wait` 而不是信号量:等的人(主线程)会把这一遍的优先级带上来。
        let work = DispatchWorkItem { [self] in
            drainAuthoritativeWorkOnWorkQueue(
                pendingWrites: pendingWrites, skipIdleMaintenance: true,
                isSyncFlush: true, fromScheduledAsyncDrain: false
            )
            briefFlushIsRunning.set(false)
        }
        isFlushingSync.set(true)
        workQueue.async(execute: work)
        let finished = LibraryPasses.whileWaitedOn { work.wait(timeout: .now() + limit) == .success }
        isFlushingSync.set(wasFlushing)
        if !wasFlushing { scheduleAuthoritativeDrain(pendingWrites: pendingWrites) }
        return finished
    }

    func replaceAllAuthoritativeSongsSync(
        _ songs: [Song],
        snapshotImportID: String? = nil,
        pendingWrites: LibraryPendingSongWrites,
        writer: (@Sendable (LibraryCatalog, [Song], String?) throws -> Void)? = nil
    ) throws {
        let replacedThrough = pendingWrites.lastSequence
        let allowed = lock.withLock { () -> Bool in
            guard !state.stopped, !state.poisoned else { return false }
            state.directOperations.removeAll()
            return true
        }
        guard allowed else { return }
        let wasFlushing = isFlushingSync.isSet
        do {
            isFlushingSync.set(true)
            defer { isFlushingSync.set(wasFlushing) }
            if DispatchQueue.getSpecific(key: Self.workQueueKey) == true {
                try performReplaceAllAuthoritativeSongsOnWorkQueue(
                    songs, snapshotImportID: snapshotImportID, pendingWrites: pendingWrites,
                    replacedThrough: replacedThrough, writer: writer
                )
            } else {
                try LibraryPasses.whileWaitedOn {
                    try workQueue.sync {
                        try self.performReplaceAllAuthoritativeSongsOnWorkQueue(
                            songs, snapshotImportID: snapshotImportID, pendingWrites: pendingWrites,
                            replacedThrough: replacedThrough, writer: writer
                        )
                    }
                }
            }
        }
        if !wasFlushing {
            scheduleAuthoritativeDrain(pendingWrites: pendingWrites)
        }
    }

    func replaceAllAuthoritativeSongsAndWait(
        _ songs: [Song],
        snapshotImportID: String? = nil,
        pendingWrites: LibraryPendingSongWrites,
        writer: (@Sendable (LibraryCatalog, [Song], String?) throws -> Void)? = nil,
        onProgress: (@Sendable (Int, Int, CatalogUpgradeMigrationPhase) -> Void)? = nil
    ) async -> Bool {
        let replacedThrough = pendingWrites.lastSequence
        let (canSchedule, ownsDrainToken) = lock.withLock { () -> (Bool, Bool) in
            guard !state.stopped, !state.poisoned else { return (false, false) }
            state.idle = false
            let owns = !state.directDrainScheduled
            if owns { state.directDrainScheduled = true }
            return (true, owns)
        }
        guard canSchedule else { return false }
        return await withCheckedContinuation { continuation in
            workQueue.async { [self] in
                let succeeded: Bool
                do {
                    try performReplaceAllAuthoritativeSongsOnWorkQueue(
                        songs, snapshotImportID: snapshotImportID, pendingWrites: pendingWrites,
                        replacedThrough: replacedThrough, writer: writer, onProgress: onProgress
                    )
                    succeeded = true
                } catch {
                    environment.log("⚠️ catalog authoritative replaceAll failed: \(error.localizedDescription)")
                    succeeded = false
                }
                continuation.resume(returning: succeeded)
                drainAuthoritativeWorkOnWorkQueue(
                    pendingWrites: pendingWrites, skipIdleMaintenance: false, fromScheduledAsyncDrain: ownsDrainToken
                )
            }
        }
    }
}

extension LibraryCatalogMirror {
    /// 整库的活在两批之间调用(工作队列上,没有开着的写事务)。App 在后台时歇到这一段摊薄到上限以下:iOS 在一分钟里
    /// 用满 48 秒处理器时间就结束 App,放着的歌一起停。前台不歇。
    ///
    /// 有线程停着等目录(`LibraryPasses.whileWaitedOn`),或者 `isWaitedOn` 说有人在等(停下、排着写入)时马上返回,
    /// 没歇够的不重新起算,下一次补上。
    /// 起算时刻过了两分钟的不算数:那是上一趟活留下的,中间用掉的(前台翻页、放歌)与这趟无关,系统也只看一分钟。
    func restWhileInBackground(wakingWhen isWaitedOn: () -> Bool) {
        let isInBackground = environment.isAppInBackground()
        if !isInBackground || backgroundPacer.age() > 120 { backgroundPacer.restart() }
        guard isInBackground else { return }
        let rest = environment.backgroundRest(backgroundPacer)
        if rest > 0 {
            let count = lock.withLock { () -> Int in
                state.statistics.backgroundRests += 1
                return state.statistics.backgroundRests
            }
            if count % 100 == 1 {
                environment.log(String(format: "📚 catalog work rests in the background count=%d seconds=%.1f", count, rest))
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(rest))
            while ContinuousClock.now < deadline, environment.isAppInBackground() {
                if LibraryPasses.isWaitedOn || isWaitedOn() { return }
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        backgroundPacer.restart()
    }

    /// 空闲整理的两步之间:先歇够,再答要不要让路。
    func restThenCheckYield() -> Bool {
        restWhileInBackground(wakingWhen: bulkWorkShouldYield)
        return bulkWorkShouldYield()
    }

    /// 有人在等这次整库重新分组:停下、同步冲洗(调用方可能是主线程)、排着写入,或者分组输入又换了。
    func groupingRebuildIsWaitedOn(target: LibraryGroupingConfiguration) -> Bool {
        if isStopped || isFlushingSync.isSet { return true }
        return lock.withLock { state.inputs != nil && state.inputs?.grouping != target } || queuedWritesInterruptGroupingRebuild()
    }
}
