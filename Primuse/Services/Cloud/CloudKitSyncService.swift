import CloudKit
import CryptoKit
import Foundation
import PrimuseKit
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

enum CloudSyncStatus: Equatable, Sendable {
    case disabled
    /// The running binary has no usable CloudKit entitlement (simulator,
    /// linker-signed preview, or ad-hoc QA build). This is a build capability,
    /// not an account or synchronization failure.
    case unavailableInBuild
    case idle
    case syncing
    case upToDate
    case error(String)
    case accountUnavailable(AccountUnavailableReason)
    case quotaExceeded
    case networkUnavailable
}

enum AccountUnavailableReason: Equatable, Sendable {
    case noAccount
    case restricted
    case temporarilyUnavailable
    case unknown

    var localizedKey: LocalizedStringKey {
        switch self {
        case .noAccount: return "status_no_icloud_account"
        case .restricted: return "status_icloud_restricted"
        case .temporarilyUnavailable: return "status_icloud_temporarily_unavailable"
        case .unknown: return "status_icloud_unknown"
        }
    }
}

private struct CloudSchemaNotDeployedSyncError: LocalizedError, Sendable {
    let gap: CloudSchemaDeploymentPolicy.Gap

    var errorDescription: String? {
        PMString("icloud_cloud_schema_missing", gap.name)
    }
}

#if DEBUG
/// 开发脚本的 iCloud 同步测试场景(`scripts/primuse-dev.sh sync-test`), 只在 Debug 构建生效。
/// 由环境变量 `PRIMUSE_SYNC_TEST_SCENARIO` 或启动参数 `-PrimuseSyncTestScenario` 指定;
/// 两种都读, 是因为 devicectl 会把 App 的 `-xxx` 启动参数当成自己的选项吞掉。
enum SyncTestScenario: String {
    /// 模拟带着旧同步进度升级上来、或从备份恢复的设备。
    case upgradeReset = "upgrade-reset"

    static let current: SyncTestScenario? = {
        let raw = ProcessInfo.processInfo.environment["PRIMUSE_SYNC_TEST_SCENARIO"]
            ?? UserDefaults.standard.string(forKey: "PrimuseSyncTestScenario")
        guard let raw, !raw.isEmpty else { return nil }
        guard let scenario = SyncTestScenario(rawValue: raw) else {
            plog("🧪 Unknown sync test scenario '\(raw)' ignored")
            return nil
        }
        plog("🧪 Sync test scenario requested: \(raw)")
        return scenario
    }()
}
#endif

/// Entity payloads flowing through CKSyncEngine. Each conforms to `Codable` so we can
/// stash them inside a single CKRecord blob field. This reduces schema churn, but each
/// record type and blob field still has to be deployed to CloudKit Production.
@MainActor
@Observable
final class CloudKitSyncService {

    // MARK: - Collaborators

    let library: MusicLibrary
    private let sourcesStore: SourcesStore
    private let radioStationsStore: RadioStationsStore
    private let scraperConfigStore: ScraperConfigStore
    private let scraperSettingsStore: ScraperSettingsStore
    private let libraryFavoritesStore: LibraryFavoritesStore
    private let lyricLineCommentsStore: LyricLineCommentStore
    private var pendingLyricCommentMerges: [String: LyricLineCommentSyncRecord] = [:]

    // MARK: - State

    private var container: CKContainer?
    private var database: CKDatabase?
    #if !os(tvOS)
    @ObservationIgnored private var motionCoverVideoTransfer: MotionCoverCloudVideoTransfer?
    #endif
    private(set) var engine: CKSyncEngine?
    /// Identifies the one start attempt that is allowed to cross the async
    /// account check. Main-actor isolation alone does not prevent reentrancy at
    /// that suspension point.
    private var startAttemptID: UUID?
    private let stateURL: URL
    private let systemFieldsURL: URL
    /// system fields 缓存的追加日志, 见 `KeyedDataJournal`。
    private let systemFieldsJournalURL: URL
    /// `recordName → encoded CKRecord system fields`。用于在重建 CKRecord
    /// 时复用 server changeTag,否则 saveRecord 每次都被 server 当成 insert,
    /// 触发 "record to insert already exists" (CKError.serverRecordChanged)
    /// 死循环。
    private var systemFieldsCache: [String: Data] = [:]
    private var systemFieldsCacheLoaded = false
    /// 缓存是整份字典一次编码写盘的。逐条记录都写一遍, 首次同步拉下 N 条记录
    /// 就要写 N 份越来越大的字典, 写入量随记录数平方增长 —— 新设备装好几分钟
    /// 就撞上系统的 1GB 写盘上限。所以改动只记账, 一批事件处理完再写一次。
    /// 一批也不再整份写: 几千条、近 10MB 的字典每批重写一遍, 平时听歌同步一两条
    /// 播放记录也是这个量。改动的键追加进日志, 日志长到底本的一半再整份合并。
    private var systemFieldsCacheNeedsPersist = false
    private var systemFieldsPendingUpserts: [String: Data] = [:]
    private var systemFieldsPendingRemovals: Set<String> = []
    /// 底本与日志在盘上的大概字节数, 决定什么时候整份合并。
    private var systemFieldsBaseBytes = 0
    private var systemFieldsJournalBytes = 0
    private var systemFieldsPersistTask: Task<Void, Never>?
    /// system fields 缓存与两份引擎游标的写盘队列。整份编码不在主线程上做 —— 全量重拉时
    /// 每批都要写一次几千条的缓存, 放在主线程上界面每批都卡一下; 串行队列保证游标
    /// 永远排在它之前那批 system fields 之后落盘。同步读、判断存在、删除这三份文件
    /// 之前都要经过它(`drain()` 或 `removeItem`), 免得被还在排队的旧写盖回来。
    private let stateWriter = OrderedFileWriter(label: "com.welape.yuanyin.cloudkit-state")
    /// 每次整份清空 system-fields 缓存都会 +1(退出登录/切换账号、云端 zone 被
    /// 删除后的重新播种)。缓存存的是「服务器已经接受的那份 etag」,清空之后
    /// 再被一台早已摘掉的 engine 用旧账号的 etag 填回去,下次登录就会拿别人的
    /// changeTag 去 save。
    private var systemFieldsCacheGeneration = 0
    /// 最近一次创建 engine 时的 `systemFieldsCacheGeneration`。两者相等说明
    /// 这台 engine 出生之后缓存没有被清过,它报回来的保存结果仍然可信。
    private var engineCacheGeneration = 0

    /// In-memory marker so callers know whether a remote update is currently being
    /// applied — local stores can bail out of their own `markChanged` loop.
    private(set) var isApplyingRemote = false

    /// Coalesces playback-history pushes to at most once per 5 minutes.
    private var pendingHistoryFlush: Task<Void, Never>?
    private var pendingListeningStatsFlush: Task<Void, Never>?
    /// Identifies the one armed flush that is allowed to cross the throttle
    /// sleep. `Task.sleep`'s cancellation error is swallowed by `try?`, so a
    /// task cancelled in `stop()` still resumes; without a token it would clear
    /// the handle a restarted service had just armed and push immediately.
    private var historyFlushToken: UUID?
    private var listeningStatsFlushToken: UUID?

    /// The debounced radio-station snapshot upload, owned so `stop()` can take
    /// it down and so an import burst collapses into a single write.
    private var pendingRadioSnapshotUpload: Task<Void, Never>?
    private var radioSnapshotToken: UUID?
    private var radioSnapshotFirstPendingAt: ContinuousClock.Instant?
    /// 上一次电台快照传成功的时刻，下一次至少隔 `RadioSnapshotUploadPolicy.minimumSpacing`。
    private var radioSnapshotLastUploadAt: ContinuousClock.Instant?
    /// 补传了待上传账本里的电台（见 `flushDeferredRadioStationChanges`），快照要等
    /// 下一次拉取成功、本机 radio-stations.json 已含拉到的记录之后再传。
    private var radioSnapshotAfterFetch = false
    /// 远端记录(拉到的改动、删除、保存冲突时并回来的服务器副本)已经并进资料库内存,
    /// 但整库快照还没落盘。只有这时批末才需要把已武装的整库写提前执行: 游标越过的
    /// 记录只活在内存里。本机自己推上去的保存回执不算 —— 以前每个回执都提前写一次
    /// 整库, 扫描收尾逐个落地几十个服务端歌单时, 一个歌单就是一份 30MB 的整库快照。
    @ObservationIgnored private var remoteLibraryMergeAwaitingDurableWrite = false
    private var statsPayloadCache: (revision: Int, payload: StatsPayload)?

    /// Set true once the consumer calls `start()`. While false we don't propagate
    /// local changes to CloudKit.
    private(set) var isStarted = false

    /// NotificationCenter observer tokens — held so we can detach in `stop()`.
    private var observerTokens: [NSObjectProtocol] = []

    /// User-facing sync state — bound to the Settings UI.
    private(set) var status: CloudSyncStatus = .disabled {
        didSet { Self.notifyOnErrorTransition(old: oldValue, new: status) }
    }
    private(set) var lastSyncedAt: Date?

    /// Listens for `CKAccountChanged` so we can flip into `.accountUnavailable`
    /// when the user signs out of iCloud while the app is running.
    private var accountChangeObserver: NSObjectProtocol?
    /// Set by record-level callbacks when a send pass contains a failure that
    /// the app neither resolved nor expects CKSyncEngine to retry automatically.
    private var unresolvedRecordSaveError: String?

    // MARK: - Init

    init(
        library: MusicLibrary,
        sourcesStore: SourcesStore,
        radioStationsStore: RadioStationsStore,
        scraperConfigStore: ScraperConfigStore = .shared,
        scraperSettingsStore: ScraperSettingsStore,
        libraryFavoritesStore: LibraryFavoritesStore = .shared,
        lyricLineCommentsStore: LyricLineCommentStore = .shared
    ) {
        self.library = library
        self.sourcesStore = sourcesStore
        self.radioStationsStore = radioStationsStore
        self.scraperConfigStore = scraperConfigStore
        self.scraperSettingsStore = scraperSettingsStore
        self.libraryFavoritesStore = libraryFavoritesStore
        self.lyricLineCommentsStore = lyricLineCommentsStore
        #if os(tvOS)
        let appSupport = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        #else
        let appSupport = FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory)
        #endif
        let directory = appSupport.appendingPathComponent("Primuse", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.stateURL = directory.appendingPathComponent("cloudkit-engine-state.bin")
        self.systemFieldsURL = directory.appendingPathComponent("cloudkit-system-fields.plist")
        self.systemFieldsJournalURL = directory.appendingPathComponent("cloudkit-system-fields.journal")
        if !CloudKitRuntime.canCreateContainer {
            self.status = .unavailableInBuild
        }
    }

    // MARK: - Family Sharing

    /// Participant 端的第二个 sync engine, 监听 .sharedCloudDatabase。
    /// owner 端不需要 (owner 写自己的 privateDB + family zone, 走 privateEngine)。
    private(set) var sharedEngine: CKSyncEngine?
    /// 这一次拼记录时有歌的身份答不出来(歌曲模型不在内存里、目录也答不了)。见 `buildRecordForSending`。
    @ObservationIgnored private var identityLookupWasUnanswered = false

    // The cross-device 3-tier resolver lives on `MusicLibrary` — it
    // owns the songs collection, can use `sourceIdentityResolver` to map
    // a song's mount UUID back to a stable cloud account, and persists
    // unresolved identities as pending so a later scan can fill them in.
}

extension CloudKitSyncService {
    nonisolated static let containerID = CloudKitRuntime.containerID
    nonisolated static let zoneID = CKRecordZone.ID(zoneName: "PrimuseSync")
    /// 自己设的视频动态封面的视频本体（#428）单独放在这个私有区里。同步引擎拉取时排除它
    /// （`nextFetchChangesOptions`），任何设备都不会经引擎下载视频；只有开着「iCloud 同步动态封面」
    /// 的设备按需单条去取、去传（`MotionCoverCloudVideoTransfer`）。区不属于 schema，不用部署。
    nonisolated static let motionCoverVideoZoneID = CKRecordZone.ID(zoneName: "PrimuseMotionCovers")

    /// 家庭共享 zone ── owner 在这里创建 CKShare, 邀请的 participant 通过
    /// 系统 sharing 接受后能看到这个 zone 里的 record。
    /// 哪些 record 类型进 family zone 由 `recordTypeIsShareable(_:)` 决定:
    /// - shared: Playlist / SmartPlaylist / MusicSource / CloudAccount (家庭共曲库)
    /// - private (留在 PrimuseSync): PlaybackHistory / ListeningStats / ScraperConfig (个人偏好)
    nonisolated static let familyZoneID = CKRecordZone.ID(zoneName: "PrimuseFamily")

    /// 共享 CKShare 的固定 recordName, 跟 family zone 1:1 绑定。
    nonisolated static let familyShareRecordName = "primuse.family.share"

    // Large song covers reuse Playlist's deployed asset field. A distinct ID
    // and no playlist name keep these records out of playlist decoding.
    nonisolated static let songCoverAssetPrefix = "__song_cover_asset__:"

    /// Singleton ID used for the playback-history record (one per user).
    static let playbackHistoryRecordName = "primuse.playbackHistory.singleton"
    /// Singleton ID used for full listening stats (one per user).
    static let listeningStatsRecordName = "primuse.listeningStats.singleton"
    private static let systemFieldsPersistDelay: Duration = .seconds(2)
    private static let historyThrottle: Duration = .seconds(300)

    /// Once-per-install flag: did we run `scheduleInitialUpload()` to seed
    /// CloudKit with everything that was already on disk before sync existed?
    /// CKSyncEngine's persisted state tracks per-record sync status after the
    /// first run, so re-uploading on every cold launch is wasteful.
    private static let initialUploadDoneKey = "primuse.cloudSync.initialUploadComplete"
    private static let sourceTypeFingerprintKey = "primuse.cloudSync.sourceTypeFingerprint"
    #if DEBUG
    /// 同一进程里 `start()` 可能被调多次(开关同步、换账号), 测试场景只模拟一次。
    private static var didApplySyncTestScenario = false
    #endif

    private static let seededRecordTypesKey = "primuse.cloudSync.seededRecordTypes"
    nonisolated static let recordTypesAddedAfterInitialUpload: Set<String> = [
        RecordType.libraryReview, RecordType.songTagEdit, RecordType.songTagEditCover,
    ]

    private static let deferredRecordChangesKey = "primuse.cloudSync.deferredRecordChanges"
    private static let deferredRecordChangesLimit = 20_000

    #if !os(tvOS)
    func songTagEditsChanged(ids: [String]) {
        guard CloudSyncChannel.isEnabled(.sources), !ids.isEmpty else { return }
        enqueueOrDefer(recordType: RecordType.songTagEdit, ids: ids.map(CloudRecordNameEncoding.recordName(for:)))
    }

    /// 封面图先于用到它的标签记录排队；没有歌再用的那张从云端删掉。
    func songTagEditCoversChanged(uploads: [String], deleted: [String]) {
        guard CloudSyncChannel.isEnabled(.sources) else { return }
        let assets = uploads.filter {
            guard LibraryArtworkContentIDPolicy.isValid($0) else { return false }
            let url = MetadataAssetStore.shared.customArtworkDirectoryURL.appendingPathComponent("\($0).jpg")
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            return size > LibraryArtworkContentIDPolicy.maximumSyncedArtworkBytes
        }
        let assetIDs = Set(assets)
        enqueueOrDefer(recordType: RecordType.songTagEditCover, ids: uploads.filter { !assetIDs.contains($0) })
        enqueueOrDefer(recordType: RecordType.playlist, ids: assets.map { Self.songCoverAssetPrefix + $0 })
        enqueueOrDefer(recordType: RecordType.songTagEditCover, ids: deleted, deleting: true)
        enqueueOrDefer(recordType: RecordType.playlist, ids: deleted.map { Self.songCoverAssetPrefix + $0 }, deleting: true)
    }

    private func enqueueAllSongTagEdits() {
        let store = SongTagEditStore.shared
        songTagEditCoversChanged(uploads: store.allPortableCoverIDs, deleted: [])
        songTagEditsChanged(ids: store.allSongIDs)
    }

    /// 用户在这台设备上改了视频动态封面。设置走同步引擎；视频本体交给 `motionCoverVideos`
    /// 单独上传，没有设置再用的视频从云端删掉。
    func motionCoversChanged(bindings: [String], uploads: [String], deletedVideos: [String]) {
        guard Self.isMotionCoverSyncEnabled else { return }
        let store = MotionCoverStore.shared
        let syncable = bindings.filter { id in
            store.owner(forBindingID: id).map { self.motionCoverOwnerIsSyncable($0) } ?? false
        }
        enqueueOrDefer(recordType: RecordType.playlist, ids: syncable)
        motionCoverVideos.videosChanged(uploads: uploads, deleted: deletedVideos)
    }

    /// 打开同步、首次上传时：本机所有设置（含墓碑）和云端还没有的视频。
    private func enqueueAllMotionCovers() {
        guard Self.isMotionCoverSyncEnabled else { return }
        let store = MotionCoverStore.shared
        let owners = store.syncOwners.filter { self.motionCoverOwnerIsSyncable($0) }
        plog("☁️ CloudKitSync: motion covers bindings=\(owners.count)")
        enqueueOrDefer(recordType: RecordType.playlist, ids: owners.map(MotionCoverCloudRecordID.binding(for:)))
        motionCoverVideos.schedulePass()
    }

    /// 设置页「iCloud 同步动态封面」开关变了。关掉不用做什么：之后排着的由 `isSyncableRecordID`
    /// 挡下，收到的记录不再应用，本机和云端已有的都保留。
    func motionCoverSyncSettingChanged(isOn: Bool) {
        plog("☁️ CloudKitSync: motion cover sync \(isOn ? "on" : "off")")
        guard isOn else {
            UserDefaults.standard.removeObject(forKey: Self.motionCoverCatchUpPendingKey)
            motionCoverVideos.cancel()
            return
        }
        // 引擎这会儿没在跑（总开关关着、刚启动）时先记着，起来以后补做。
        UserDefaults.standard.set(true, forKey: Self.motionCoverCatchUpPendingKey)
        Task { await catchUpMotionCovers() }
    }

    private static let motionCoverCatchUpPendingKey = "primuse.motionCover.iCloudCatchUpPending"

    /// 打开开关时没能补同步的，引擎起来后补一次。
    func resumePendingMotionCoverCatchUp() async {
        guard UserDefaults.standard.bool(forKey: Self.motionCoverCatchUpPendingKey) else { return }
        await catchUpMotionCovers()
    }

    /// 关着的时候别的设备传的设置被跳过、游标照样往前走了，所以和通道打开一样先丢掉游标
    /// 重拉一遍，再补传本机的。
    private func catchUpMotionCovers() async {
        guard isStarted, Self.isMotionCoverSyncEnabled else { return }
        UserDefaults.standard.removeObject(forKey: Self.motionCoverCatchUpPendingKey)
        await refetchEverythingBeforeCatchUp()
        guard isStarted else { return }
        enqueueAllMotionCovers()
        await syncNow()
    }
    #endif

    /// 身份信封内联进记录的上限。记录还带着 songIDs 数组和几个小字段, 留够余量。
    private nonisolated static let playlistEnvelopeInlineLimit = 700_000
    /// 超大歌单的信封附件字段。新字段: 发布前要把 Playlist 的 schema 部署到生产环境。
    nonisolated static let songIdentitiesAssetField = "songIdentitiesAsset"

    #if !os(tvOS)
    // MARK: - Motion cover mapping (#428)
    //
    // 借用 `Playlist` 记录（见 `MotionCoverCloudRecordID`），不需要部署新的记录类型或字段。

    /// 视频本体的上传、下载、删除（见 `MotionCoverCloudVideoTransfer`），用到时才建。
    var motionCoverVideos: MotionCoverCloudVideoTransfer {
        if let motionCoverVideoTransfer { return motionCoverVideoTransfer }
        let transfer = MotionCoverCloudVideoTransfer(
            database: { [weak self] in self?.isStarted == true ? self?.configuredDatabase() : nil },
            isSyncable: { [weak self] owner in self?.motionCoverOwnerIsSyncable(owner) ?? false }
        )
        motionCoverVideoTransfer = transfer
        return transfer
    }

    /// 专辑 id 由专辑名和专辑艺人算出，各台设备一致，都同步。歌曲和手改标签一样只同步跨设备
    /// 音乐源上的：本机文件夹这类源的歌曲 id 每台设备各自生成，传过去也对不上。
    private func motionCoverOwnerIsSyncable(_ owner: MotionCoverOwner) -> Bool {
        switch owner {
        case .album: return true
        case .song(let id): return songTagEditIsSyncable(songID: id)
        }
    }

    private func populateMotionCoverRecord(_ record: CKRecord, id: String) -> Bool {
        guard Self.isMotionCoverSyncEnabled else { return false }
        let store = MotionCoverStore.shared
        // 视频本体不经引擎上传（见 `MotionCoverCloudVideoTransfer`）。
        guard MotionCoverCloudRecordID.isBinding(id),
              let owner = store.owner(forBindingID: id),
              motionCoverOwnerIsSyncable(owner),
              let entry = store.syncEntry(for: owner),
              entry.isAcceptable,
              let data = try? JSONEncoder().encode(entry) else { return false }
        record[Self.songIdentitiesField] = data
        record[Self.songIdentitiesAssetField] = nil
        return true
    }

    /// 返回 true：本机这条比云端的新，要传回去。
    @discardableResult
    private func applyMotionCoverRecord(_ record: CKRecord, id: String) -> Bool {
        guard Self.isMotionCoverSyncEnabled else { return false }
        let store = MotionCoverStore.shared
        guard MotionCoverCloudRecordID.isBinding(id),
              let data = record[Self.songIdentitiesField] as? Data,
              data.count <= Self.motionCoverEntryByteLimit,
              let entry = try? JSONDecoder().decode(MotionCoverSyncEntry.self, from: data),
              MotionCoverCloudRecordID.entry(entry, matchesBinding: id),
              let owner = entry.owner,
              motionCoverOwnerIsSyncable(owner) else { return false }
        let result = store.applyRemoteSyncEntry(entry)
        // 别的设备设的视频本机还没有：去取（开关开着、网络允许时）。
        if case .applied = result { motionCoverVideos.schedulePass() }
        return result == .localNewer
    }

    private static let motionCoverEntryByteLimit = 64 * 1_024

    /// 拉到的动态封面记录。关着同步时也记下 changeTag：之后打开再传同一条才是更新，
    /// 不会撞「记录已存在」。
    private func applyFetchedMotionCoverRecord(_ record: CKRecord, id: String, syncEngine: CKSyncEngine) {
        storeSystemFields(record)
        guard Self.isMotionCoverSyncEnabled else { return }
        isApplyingRemote = true
        let localNewer = applyMotionCoverRecord(record, id: id)
        isApplyingRemote = false
        if localNewer {
            addCoalescedRecordZoneChanges([.saveRecord(record.recordID)], to: syncEngine)
        } else {
            dropPendingSaveIfServerMatches(record, syncEngine: syncEngine)
        }
    }

    /// 云端这条没了。返回 true：本机还有、要传回去。
    private func applyMotionCoverDeletion(id: String) -> Bool {
        guard Self.isMotionCoverSyncEnabled else { return false }
        let store = MotionCoverStore.shared
        // 视频本体不在引擎管的区里，不会经这里收到删除。
        guard MotionCoverCloudRecordID.isBinding(id) else { return false }
        // 设置记录平时只换成墓碑、不删；被删了（比如清空了 iCloud 里的 App 数据）而本机还有就传回去。
        guard let owner = store.owner(forBindingID: id) else { return false }
        return motionCoverOwnerIsSyncable(owner) && store.syncEntry(for: owner) != nil
    }

    private func resolveMotionCoverConflict(server: CKRecord, id: String, syncEngine: CKSyncEngine) {
        guard Self.isMotionCoverSyncEnabled else {
            syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(server.recordID)])
            return
        }
        guard MotionCoverCloudRecordID.isBinding(id) else {
            syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(server.recordID)])
            return
        }
        isApplyingRemote = true
        applyMotionCoverRecord(server, id: id)
        isApplyingRemote = false
        // 并进本机后本机这条就是两边里新的那份：和服务器相同就不传，否则带着新的 changeTag 重传。
        addCoalescedRecordZoneChanges([.saveRecord(server.recordID)], to: syncEngine)
        dropPendingSaveIfServerMatches(server, syncEngine: syncEngine)
    }

    /// 动态封面记录保存失败。冲突、云端已删、网络、iCloud 空间不足这些照通用流程处理；其余
    /// （生产环境缺字段、附件过大、附件文件没了等）只丢掉这一条：不把整个同步标成出错，
    /// 也不清「首次上传已完成」去触发整份重传。
    private func resolveFailedMotionCoverSave(
        recordID: CKRecord.ID,
        error: CKError,
        syncEngine: CKSyncEngine
    ) -> Bool {
        guard let meta = recordMetadata(for: recordID),
              meta.recordType == RecordType.playlist,
              MotionCoverCloudRecordID.isMotionCover(meta.localID) else { return false }
        if Self.schemaError(in: error) == nil {
            switch error.code {
            case .serverRecordChanged, .constraintViolation, .unknownItem, .zoneNotFound, .userDeletedZone,
                 .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited, .zoneBusy,
                 .quotaExceeded, .notAuthenticated:
                return false
            default:
                break
            }
        }
        syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(recordID)])
        plog(
            "☁️ CloudKitSync: dropped motion cover save \(meta.localID.prefix(40)) "
                + "code=\(error.code.rawValue): \(error.localizedDescription)"
        )
        return true
    }
    #endif

    // MARK: - Listening stats mapping

    /// CloudKit 单字段 ~1MB 上限, 留余量。听歌历史最多 5000 条, 原始 JSON 接近上限,
    /// gzip 后约 100-200KB —— 内联压缩既稳过限又向后兼容。
    /// 这个上限是编译期常量, 且压缩后的裁剪判定要在主 actor 之外做, 所以
    /// 显式声明为 nonisolated —— 值本身不可变, 不需要任何隔离。
    private nonisolated static let statsInlineLimit = 900_000

    /// 「清空听歌记录」的时刻, 随统计记录同步; 早于它的条目在合并时一律丢弃。
    /// 新字段: 发布前要把 ListeningStats 的 schema 部署到生产环境。
    private nonisolated static let listeningStatsClearedAtField = "clearedAt"

    // MARK: - Song identity / cross-device resolution

    nonisolated static let songIdentitiesField = "songIdentities"
}

extension CloudKitSyncService {
    /// 私有库引擎手动拉取时用的范围。自动拉取走 `nextFetchChangesOptions`，结果一样。
    nonisolated static var privateFetchChangesOptions: CKSyncEngine.FetchChangesOptions {
        CKSyncEngine.FetchChangesOptions(scope: excludingMotionCoverVideoZone(.all))
    }

    nonisolated static func excludingMotionCoverVideoZone(
        _ scope: CKSyncEngine.FetchChangesOptions.Scope
    ) -> CKSyncEngine.FetchChangesOptions.Scope {
        let zone = motionCoverVideoZoneID
        switch scope {
        case .all:
            return .allExcluding([zone])
        case .allExcluding(let zones):
            return .allExcluding(zones.contains(zone) ? zones : zones + [zone])
        case .zoneIDs(let zones):
            return .zoneIDs(zones.filter { $0 != zone })
        @unknown default:
            return scope
        }
    }

    enum RecordType {
        static let playlist = "Playlist"
        static let smartPlaylist = "SmartPlaylist"
        static let musicSource = "MusicSource"
        static let cloudAccount = "CloudAccount"
        static let radioStation = "RadioStation"
        static let playbackHistory = "PlaybackHistory"
        static let listeningStats = "ListeningStats"
        static let scraperConfig = "ScraperConfig"
        /// 专辑 / 艺人的喜欢，一条一条存（见 `LibraryFavorite`）。个人偏好，不进家庭共享。
        static let libraryFavorite = "LibraryFavorite"
        /// 评分与评论，一个对象（歌曲、专辑、歌单、流派）一条（见 `LibraryReview`）。个人偏好，不进家庭共享。
        static let libraryReview = "LibraryReview"
        /// 一首歌手改过的标签（见 `SongTagEdit`）。Apple TV 不收：它装手机的整库快照。
        static let songTagEdit = "SongTagEdit"
        /// 手改标签用到的封面图，按内容哈希一张一条，几首歌共用。
        static let songTagEditCover = "SongTagEditCover"
    }

    nonisolated static func songCoverAssetContentID(_ id: String) -> String? {
        guard id.hasPrefix(songCoverAssetPrefix) else { return nil }
        let contentID = String(id.dropFirst(songCoverAssetPrefix.count))
        return LibraryArtworkContentIDPolicy.isValid(contentID) ? contentID : nil
    }

    /// 是否家庭共享, 启用后 shareable record 写到 family zone, 否则继续走老的
    /// PrimuseSync zone (向后兼容现有用户)。用 UserDefaults 持久化 (CloudKit 自己
    /// 那 share 状态由 server 维护, 本地只缓存开关)。
    @MainActor
    static var familySharingEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "primuse.familySharing.enabled") }
        set { UserDefaults.standard.set(newValue, forKey: "primuse.familySharing.enabled") }
    }

    /// 哪些 record 类型属于"家庭共享内容"。匹配的 record 启用 family sharing
    /// 后写入 familyZoneID, 否则一律 PrimuseSync。
    nonisolated static func recordTypeIsShareable(_ recordType: String) -> Bool {
        switch recordType {
        case RecordType.playlist, RecordType.smartPlaylist,
             RecordType.musicSource, RecordType.cloudAccount, RecordType.radioStation:
            return true
        default:
            return false   // history / stats / scraperConfig 属于个人偏好不共享
        }
    }

    /// 当前应该用哪个 zone 写指定 recordType + id。三层决定:
    /// - 未启用 family sharing → 一律 PrimuseSync
    /// - 启用 + 非共享类型 (history / stats / scraperConfig) → PrimuseSync
    /// - 启用 + 共享类型 + 例外 record id → PrimuseSync
    ///   (「我喜欢」每人独立, 不进家庭共享; 升级前已在 PrimuseSync 的 record
    ///   也继续在那里, 不强制迁)
    /// - 启用 + 共享类型 + 普通 id → familyZoneID
    @MainActor
    static func zoneFor(recordType: String, id: String) -> CKRecordZone.ID {
        guard Self.familySharingEnabled, recordTypeIsShareable(recordType) else {
            return Self.zoneID
        }
        // Playlist 类型按 id 例外: 「我喜欢」及它的封面规则、「不喜欢」「随机时连播」这些记录每人独立。
        if recordType == RecordType.playlist {
            if songCoverAssetContentID(id) != nil { return Self.zoneID }
            // 自己设的视频动态封面是个人内容，不进家庭共享。
            if MotionCoverCloudRecordID.isMotionCover(id) { return Self.zoneID }
            if id == MusicLibrary.likedSongsPlaylistID || MusicLibrary.recordPlaylistIDs.contains(id) {
                return Self.zoneID
            }
            if let owner = LibraryArtworkOwner.fromCloudRecordID(id),
               owner.kind == .playlist,
               owner.id == MusicLibrary.likedSongsPlaylistID {
                return Self.zoneID
            }
        }
        // participant 写到所有者的共享 zone; 所有者写自己的 PrimuseFamily。
        return participantSharedZoneID ?? Self.familyZoneID
    }

    /// Listening-stats payload precomputed by the throttled flush, keyed by the
    /// store revision it was built from. A miss simply encodes synchronously.
    private struct StatsPayload: Sendable {
        let payload: Data
        let entryCount: Int
    }
    var isAvailableInCurrentBuild: Bool { CloudKitRuntime.canCreateContainer }
    private var didCompleteInitialUpload: Bool {
        get { UserDefaults.standard.bool(forKey: Self.initialUploadDoneKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.initialUploadDoneKey) }
    }

    // MARK: - Lifecycle

    /// Bring the sync engine online. Reads previous engine state from disk if present,
    /// then does an initial fetch + sends any locally pending changes.
    func start() async {
        guard engine == nil, startAttemptID == nil else { return }
        guard CloudKitRuntime.canCreateContainer else {
            status = .unavailableInBuild
            return
        }
        preparePersistedStateForSupportedSourceTypes()
        guard let database = configuredDatabase() else { return }
        let attemptID = UUID()
        startAttemptID = attemptID
        defer {
            if startAttemptID == attemptID {
                startAttemptID = nil
            }
        }

        // Verify the user has an iCloud account before standing up the engine —
        // CKSyncEngine will fail every operation with `.notAuthenticated`
        // otherwise, and the UI is much friendlier when we surface that up front.
        let accountAvailable = await checkAccountAndUpdateStatus()
        guard accountAvailable, startAttemptID == attemptID, engine == nil else { return }
        await logAccountFingerprint()
        guard startAttemptID == attemptID, engine == nil else { return }

        var configuration = CKSyncEngine.Configuration(
            database: database,
            stateSerialization: loadStateSerialization(),
            delegate: self
        )
        configuration.automaticallySync = true

        let engine = CKSyncEngine(configuration)
        self.engine = engine
        self.engineCacheGeneration = systemFieldsCacheGeneration
        self.isStarted = true
        self.status = .syncing

        // Make sure the zone exists by enqueueing a save (the engine de-dupes).
        engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
        // Family zone 只有在启用家庭共享时才需要; 没启用时建出来也没坏处
        // (空 zone), 但为了少跑一次 server roundtrip, 仅 enable 时主动 add。
        if Self.familySharingEnabled {
            engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.familyZoneID))])
        }

        attachLocalChangeObservers()
        attachAccountChangeObserver()
        // 设置类键在总开关关着的时候只在本机记账; 引擎起来这一刻补齐两边。
        CloudKVSSync.shared.catchUp()

        migratePendingSourceDeletesToTombstoneSaves(in: engine)
        retryRememberedFailedSaves(in: engine)
        // Deletion evidence must be re-seeded on every start, independently of
        // the once-per-install initial-upload flag. A delete can be created
        // while sync or the sources channel is disabled.
        // 只补传服务器还没确认过的那一次删除: 已确认的也每次重传, 任何一台设备
        // 启动一次, 其它设备就得把全部墓碑(实测 40 条)再收一遍。
        sourcesChanged(ids: unacknowledgedSourceDeletionIDs())
        // 同步没在跑时本机改过的电台同理：每次 start 都补，与只做一次的首次上传无关。
        // 仍是先拉后推，拉到的远端改动按修改时间与补传的记录比较。
        flushDeferredRadioStationChanges()
        enqueueLyricLineComments(pendingOnly: true)
        seedRecordTypesAddedAfterInitialUpload()
        flushDeferredRecordChanges()

        // Push existing local state once after install so the engine has a
        // baseline. After that CKSyncEngine's persisted state tracks per-record
        // sync status — re-uploading on every cold launch just burns quota.
        if !didCompleteInitialUpload {
            scheduleInitialUpload()
        }

        do {
            plog("CloudKitSync: starting fetchChanges()")
            try await engine.fetchChanges(Self.privateFetchChangesOptions)
            plog("CloudKitSync: fetchChanges OK, starting sendChanges()")
            // 用户可能刚好在 fetch 期间关掉同步 / 切换账号。此时这条 pass 必须
            // 停在这里,不能再把本地数据推上去。
            guard self.engine === engine, startAttemptID == attemptID else { return }
            uploadDeferredRadioSnapshotIfNeeded()
            #if !os(tvOS)
            motionCoverVideos.schedulePass()
            #endif
            let drained = try await sendChangesResolvingRecoverableFailures(using: engine)
            plog("CloudKitSync: sendChanges OK")
            guard self.engine === engine, startAttemptID == attemptID else { return }
            // 只允许从未完成升为完成：已经做过的首次上传，不因这一轮补传的积压没传完
            // 就被改回未完成，下次启动再整份重传一遍。
            if drained { self.didCompleteInitialUpload = true }
            self.status = drained ? .upToDate : .syncing
            if drained { self.lastSyncedAt = Date() }
        } catch {
            guard self.engine === engine, startAttemptID == attemptID else { return }
            if let ck = error as? CKError {
                plog("CloudKitSync: initial sync error \(Self.compactDescription(for: ck))")
            } else {
                plog("CloudKitSync: initial sync error: \(error.localizedDescription)")
            }
            self.status = mapToSyncStatus(error)
        }

        // 如果之前是 participant (接受过别人家庭包), 启动 shared DB engine
        // 拉 owner 那侧 family zone 的最新 record。
        if Self.familySharingEnabled, isParticipantOfShare {
            guard self.engine === engine, startAttemptID == attemptID else { return }
            await startSharedDatabaseEngine()
        }
    }

    /// 标记是不是 participant (接受过别人的 share)。owner 自己也算开了 family,
    /// 但 owner 不需要 sharedEngine, 走 privateEngine 就行。
    /// 用 UserDefaults 持久 ── CKContainer 没暴露简便的 "我接受过哪些 share"。
    @MainActor
    private var isParticipantOfShare: Bool {
        get { UserDefaults.standard.bool(forKey: "primuse.familySharing.isParticipant") }
        set { UserDefaults.standard.set(newValue, forKey: "primuse.familySharing.isParticipant") }
    }

    /// participant 接受的那个 zone: zone 名是所有者的 PrimuseFamily, ownerName 是所有者
    /// 的 CloudKit 用户记录名。participant 的共享写入必须落到这个 zone(经
    /// sharedCloudDatabase), 而不是自己私有库里同名的 zone —— 以前就是写错了地方,
    /// 所有者永远看不到参与者的改动。
    @MainActor
    private static var participantSharedZoneID: CKRecordZone.ID? {
        get {
            guard let name = UserDefaults.standard.string(forKey: "primuse.familySharing.sharedZoneName"),
                  let owner = UserDefaults.standard.string(forKey: "primuse.familySharing.sharedZoneOwner") else {
                return nil
            }
            return CKRecordZone.ID(zoneName: name, ownerName: owner)
        }
        set {
            UserDefaults.standard.set(newValue?.zoneName, forKey: "primuse.familySharing.sharedZoneName")
            UserDefaults.standard.set(newValue?.ownerName, forKey: "primuse.familySharing.sharedZoneOwner")
        }
    }

    /// 某个 zone 的记录该由哪个引擎上传: participant 的共享 zone 走 sharedEngine, 其余走私有引擎。
    private func engine(for zoneID: CKRecordZone.ID) -> CKSyncEngine? {
        if let shared = Self.participantSharedZoneID, zoneID == shared { return sharedEngine }
        return engine
    }

    /// Owner 启用家庭共享 ── 在 family zone 建一个 holder record + CKShare,
    /// 返回 CKShare 让 UI 用 UICloudSharingController 弹邀请发到 iMessage / 邮件。
    /// 之后 shareable record (playlist / source / cloud account 等) 会自动走
    /// family zone, participant 接受后能看到。
    /// 「我喜欢」playlist 例外仍在 PrimuseSync (zoneFor 已经处理), 不会被 share。
    ///
    /// 幂等 ── 用户重复点 "创建家庭包" / 重装 app 后再点, 都能正确返回当前
    /// CKShare 而不是抛 "record already exists":
    /// 1. holder 已在 server (上次创建成功) → fetch + 复用
    /// 2. holder 有但 share 被删了 (用户曾解散) → 在现有 holder 上重建 share
    /// 3. 都没有 → fresh insert
    @MainActor
    func enableFamilySharing() async throws -> CKShare {
        guard let db = configuredDatabase() else {
            throw NSError(domain: "Primuse.Cloud", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "cloudkit_unavailable")])
        }

        // 1. ensure family zone on server (save zone 幂等, 已存在不报错)
        let zone = CKRecordZone(zoneID: Self.familyZoneID)
        do {
            _ = try await db.save(zone)
        } catch let err as CKError where err.code == .serverRecordChanged {
            // 已存在, ignore
        } catch {
            plog("⚠️ ensure family zone failed: \(error.localizedDescription)")
        }

        // 2. 已有 zone 级 share 就复用(用户重复点、重装后再点都走这里)。
        let zoneShareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: Self.familyZoneID)
        if let existing = try? await db.record(for: zoneShareID) as? CKShare {
            Self.familySharingEnabled = true
            isParticipantOfShare = false
            plog("☁️ Family sharing reuse existing zone share")
            return existing
        }

        // 3. 旧版本按根记录建的 share 只共享 holder 那一条: zone 里的歌单、源、电台
        //    都没有 parent 引用, 参与者什么都收不到。一个 zone 不能同时有记录级
        //    share 和 zone 级 share, 先把旧的拆掉(参与者要重新接受一次邀请)。
        let holderID = CKRecord.ID(recordName: "primuse.family.holder", zoneID: Self.familyZoneID)
        if (try? await db.record(for: holderID)) != nil {
            _ = try? await db.deleteRecord(withID: holderID)
            plog("☁️ Family sharing removed the legacy root-record share")
        }

        // 4. 整个 zone 共享: zone 里现在和将来的每条记录参与者都能读写。
        let share = CKShare(recordZoneID: Self.familyZoneID)
        share[CKShare.SystemFieldKey.title] = "Primuse Family" as CKRecordValue
        share.publicPermission = .none
        try await saveFamilyRecords([share], in: db)

        Self.familySharingEnabled = true
        isParticipantOfShare = false

        // migration: shareable record 重新 push, recordID 算到 family zone
        scheduleInitialUpload()
        plog("☁️ Family sharing enabled, zone share created")
        return share
    }

    private func saveFamilyRecords(_ records: [CKRecord], in database: CKDatabase) async throws {
        do {
            let (results, _) = try await database.modifyRecords(
                saving: records,
                deleting: []
            )
            for (_, result) in results {
                if case .failure(let error) = result { throw error }
            }
        } catch {
            throw Self.userFacingCloudError(error)
        }
    }

    /// Owner 解散家庭包 / participant 退出。
    /// owner: 删 CKShare record, family zone 里的数据保留 (server-side; 用户
    /// 关掉 sharing 不应该丢数据, 后续重新启用能直接恢复)。后续 shareable
    /// record 写回 PrimuseSync zone。
    /// participant: 仅清本地状态; CloudKit 不暴露 "退出 share" 简便 API, 等
    /// owner 主动移除或解散。
    @MainActor
    func disableFamilySharing() async {
        if let db = configuredDatabase() {
            // zone 级 share 删掉即停止共享; 旧版本的 holder(连同它的 share)一并清。
            let zoneShareID = CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: Self.familyZoneID)
            _ = try? await db.deleteRecord(withID: zoneShareID)
            let holderID = CKRecord.ID(recordName: "primuse.family.holder",
                                        zoneID: Self.familyZoneID)
            _ = try? await db.deleteRecord(withID: holderID)
        }
        Self.familySharingEnabled = false
        isParticipantOfShare = false
        Self.participantSharedZoneID = nil
        sharedEngine = nil
        plog("☁️ Family sharing disabled")
    }

    /// Participant 接受 share ── 系统 SceneDelegate 收到 .ck 链接转过来, 我们
    /// 用 CKAcceptSharesOperation 完成接受, 然后启动 sharedEngine 拉 owner 那
    /// 边的 family zone 数据进本地 library。
    @MainActor
    func acceptShare(metadata: CKShare.Metadata) async {
        guard metadata.containerIdentifier == Self.containerID else {
            plog("⚠️ acceptShare: unexpected CloudKit container")
            return
        }
        guard let container = configuredContainer() else { return }
        let op = CKAcceptSharesOperation(shareMetadatas: [metadata])
        op.qualityOfService = .userInitiated
        let ok = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            op.acceptSharesResultBlock = { result in
                switch result {
                case .success:
                    cont.resume(returning: true)
                case .failure(let err):
                    plog("⚠️ acceptShare failed: \(err.localizedDescription)")
                    cont.resume(returning: false)
                }
            }
            container.add(op)
        }
        guard ok else { return }
        Self.familySharingEnabled = true
        isParticipantOfShare = true
        // 之后本机的共享类型记录都写到所有者的这个 zone。
        Self.participantSharedZoneID = metadata.share.recordID.zoneID
        // 冷启动接受邀请时，云端记录不能抢在磁盘资料库发布之前落地。
        await library.whenReady()
        await startSharedDatabaseEngine()
        plog("☁️ Family share accepted, participant engine started")
    }

    /// Participant 端 sharedEngine 启动 ── 跟 privateEngine 并行, 监听
    /// .sharedCloudDatabase 的 family zone 变化。delegate (CKSyncEngineDelegate)
    /// 共用 self, handleEvent 内部按 syncEngine 区分。
    @MainActor
    private func startSharedDatabaseEngine() async {
        guard sharedEngine == nil, let container else { return }
        let sharedDB = container.sharedCloudDatabase
        var config = CKSyncEngine.Configuration(
            database: sharedDB,
            stateSerialization: loadSharedStateSerialization(),
            delegate: self
        )
        config.automaticallySync = true
        let eng = CKSyncEngine(config)
        sharedEngine = eng
        engineCacheGeneration = systemFieldsCacheGeneration
        do {
            try await eng.fetchChanges()
            plog("☁️ Shared engine initial fetchChanges OK")
        } catch {
            plog("⚠️ Shared engine fetchChanges failed: \(error.localizedDescription)")
        }
    }

    /// Query CloudKit account status and translate it into `self.status`. Returns
    /// `true` only if the account is available for sync.
    @discardableResult
    private func checkAccountAndUpdateStatus() async -> Bool {
        guard let container = configuredContainer() else { return false }

        do {
            let accountStatus = try await container.accountStatus()
            switch accountStatus {
            case .available:
                return true
            case .noAccount:
                self.status = .accountUnavailable(.noAccount)
            case .restricted:
                self.status = .accountUnavailable(.restricted)
            case .temporarilyUnavailable:
                self.status = .accountUnavailable(.temporarilyUnavailable)
            case .couldNotDetermine:
                self.status = .accountUnavailable(.unknown)
            @unknown default:
                self.status = .accountUnavailable(.unknown)
            }
        } catch {
            self.status = .error(error.localizedDescription)
        }
        return false
    }

    private func configuredDatabase() -> CKDatabase? {
        if let database { return database }
        guard let container = configuredContainer() else { return nil }
        let database = container.privateCloudDatabase
        self.database = database
        return database
    }

    private func configuredContainer() -> CKContainer? {
        if let container { return container }
        guard let container = CloudKitRuntime.makeContainer() else {
            status = .unavailableInBuild
            return nil
        }
        self.container = container
        return container
    }

    func containerForSharingController() -> CKContainer? {
        configuredContainer()
    }

    private func attachAccountChangeObserver() {
        guard accountChangeObserver == nil else { return }
        accountChangeObserver = NotificationCenter.default.addObserver(
            forName: .CKAccountChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let available = await self.checkAccountAndUpdateStatus()
                if !available {
                    self.stop(updateStatus: false)
                } else if !self.isStarted, self.startAttemptID == nil,
                          CloudSyncChannel.isMasterEnabled() {
                    // 账号短暂不可用时 stop() 过一次; 恢复了就自己起来, 以前要等
                    // 用户重开开关或重启 app, 期间推送来了也只是空转。
                    await self.start()
                }
            }
        }
    }

    /// Tear down the engine. Local data is left intact.
    func stop(updateStatus: Bool = true) {
        startAttemptID = nil
        pendingHistoryFlush?.cancel()
        pendingHistoryFlush = nil
        historyFlushToken = nil
        pendingListeningStatsFlush?.cancel()
        pendingListeningStatsFlush = nil
        listeningStatsFlushToken = nil
        pendingRadioSnapshotUpload?.cancel()
        pendingRadioSnapshotUpload = nil
        radioSnapshotToken = nil
        radioSnapshotFirstPendingAt = nil
        for token in observerTokens {
            NotificationCenter.default.removeObserver(token)
        }
        observerTokens.removeAll()
        // 账号观察者留着: 它是账号恢复可用时把引擎重新拉起来的唯一入口, 拆了
        // 就只能等用户重开开关。总开关关着时它什么都不做。
        // 引擎摘掉之后不会再有批末落盘, 攒着的现在写掉。
        flushCoalescedRemoteWrites(forceLibrarySnapshot: true)
        engine = nil
        sharedEngine = nil
        isStarted = false
        if updateStatus {
            status = CloudKitRuntime.canCreateContainer ? .disabled : .unavailableInBuild
        }
    }

    /// Re-enqueue every local entity belonging to a channel. Use this when a
    /// channel is toggled from off → on so edits made while it was off get
    /// caught up. Cheap because CKSyncEngine de-dupes against server change tags.
    ///
    /// 通道关着的时候, 拉到的记录被原样跳过、游标却照样往前走了。所以先丢掉游标
    /// 全量重拉一遍, 让别的设备在这期间的改动先落地; 再把本机实体补推时, 和服务器
    /// 相同的会被撤掉, 更旧的已经被拉回来的版本盖掉 —— 以前是直接整份推, 本机的
    /// 旧副本带着最新的 changeTag 无冲突地盖掉服务器上更新的记录。
    func catchUp(channel: CloudSyncChannel) async {
        guard isStarted else { return }
        await refetchEverythingBeforeCatchUp()
        guard isStarted else { return }
        enqueueLocalEntities(for: channel)
        await syncNow()
    }

    /// 总开关从关到开: 引擎停着的时候观察者也被拆了, 这期间的本机改动没人记。
    /// 起来之后把每个开着的通道的本机实体都补推一遍; 游标没动过, 不必重拉。
    func startAfterUserEnabledSync() async {
        await start()
        guard isStarted else { return }
        for channel in CloudSyncChannel.allCases where CloudSyncChannel.isEnabled(channel) {
            enqueueLocalEntities(for: channel)
        }
        #if !os(tvOS)
        enqueueAllMotionCovers()
        #endif
        await syncNow()
        #if !os(tvOS)
        await resumePendingMotionCoverCatchUp()
        #endif
    }

    private func refetchEverythingBeforeCatchUp() async {
        guard let engine else { return }
        // 先把在途的待传送完: 状态文件里还有别的通道的待传, 直接删会把它们一起丢掉。
        let drained = (try? await sendChangesResolvingRecoverableFailures(using: engine)) ?? false
        guard self.engine === engine else { return }
        guard drained, engine.state.pendingRecordZoneChanges.isEmpty else {
            plog("CloudKitSync: catch-up keeps the cursor — pending changes could not be drained first")
            return
        }
        stop(updateStatus: false)
        for url in [stateURL, sharedStateURL] {
            stateWriter.removeItem(at: url)
        }
        plog("CloudKitSync: catch-up dropped the fetch cursor, refetching everything")
        await start()
    }

    private func enqueueLocalEntities(for channel: CloudSyncChannel) {
        switch channel {
        case .playlists:
            playlistsChanged(ids: library.allPlaylists.map(\.id))
            artworkOverridesChanged(ids: library.allArtworkOverrides.map(\.cloudRecordID))
            smartPlaylistsChanged(ids: library.allSmartPlaylists.map(\.id))
            libraryFavoritesChanged(ids: libraryFavoritesStore.allEntriesIncludingDeleted.map(\.id))
            libraryReviewsChanged(keys: library.libraryReviewStorageKeysForSync)
            enqueueLyricLineComments(pendingOnly: false)
        case .sources:
            sourcesChanged(ids: sourceIDsForCatchUp())
            // 电台逐条同步，不全量重传；只补通道关着时本机改过的那些。
            flushDeferredRadioStationChanges()
            #if !os(tvOS)
            enqueueAllSongTagEdits()
            #endif
        case .playbackHistory:
            enqueueSaves(recordType: RecordType.playbackHistory, ids: [Self.playbackHistoryRecordName])
        case .listeningStats:
            enqueueSaves(recordType: RecordType.listeningStats, ids: [Self.listeningStatsRecordName])
        case .settings:
            scraperConfigsChanged(ids: scraperConfigStore.allConfigsIncludingDeleted.map(\.id))
            // KVS 镜像的键逐个按修订号比对: 云端新的拉下来, 本机在关着时改过的
            // 推上去。以前是不看云端就整份推, 一台没改过设置的设备打开开关就把
            // 别的设备的设置全盖掉, 本机没值的键还会推成删除。
            CloudKVSSync.shared.catchUp()
        case .credentials:
            // Past Keychain entries are governed by the system iCloud Keychain
            // toggle — nothing for us to push from here.
            break
        }
    }

    /// Force a fetch + send pass (used by the "Sync now" action).
    func syncNow() async {
        guard let engine else {
            plog("☁️ syncNow skipped: engine not running")
            return
        }
        status = .syncing
        do {
            try await engine.fetchChanges(Self.privateFetchChangesOptions)
            // 同上:stop() 之后这条 pass 既不能继续上传,也不能把 `.disabled`
            // 状态改回来。
            guard self.engine === engine else { return }
            uploadDeferredRadioSnapshotIfNeeded()
            #if !os(tvOS)
            motionCoverVideos.schedulePass()
            #endif
            let drained = try await sendChangesResolvingRecoverableFailures(using: engine)
            guard self.engine === engine else { return }
            status = drained ? .upToDate : .syncing
            if drained { lastSyncedAt = Date() }
            // 拉到的记录另有「fetched N」一行;这一行只证明这次确实拉过、推过。
            plog("☁️ syncNow done drained=\(drained)")
        } catch {
            guard self.engine === engine else { return }
            status = mapToSyncStatus(error)
            plog("☁️ syncNow failed: \(error.localizedDescription)")
        }
    }

    /// 记下当前 iCloud 账户的短指纹(不落原始 ID)。两台设备「一边传了、另一边收不到」时,
    /// 先比这一行:指纹不同就是登录的不是同一个 Apple 账户,不必再查同步代码。
    private func logAccountFingerprint() async {
        guard let container = configuredContainer(),
              let recordName = try? await container.userRecordID().recordName else {
            plog("☁️ account fingerprint unavailable")
            return
        }
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in recordName.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        plog("☁️ account fingerprint=\(String(hash, radix: 16).prefix(8)) container=\(Self.containerID)")
    }

    /// `sendChanges()` may throw a top-level partial failure even when every
    /// per-record error is recoverable. Repair those entries immediately, then
    /// give the engine one clean retry so startup doesn't leave sync looking
    /// failed after a harmless "record already exists" conflict.
    private func sendChangesResolvingRecoverableFailures(using engine: CKSyncEngine) async throws -> Bool {
        unresolvedRecordSaveError = nil
        do {
            try await engine.sendChanges()
        } catch {
            guard resolveRecoverablePartialFailure(error, syncEngine: engine) else {
                throw error
            }
            plog("CloudKitSync: resolved recoverable send conflicts, retrying sendChanges()")
            unresolvedRecordSaveError = nil
            try await engine.sendChanges()
        }
        if let unresolvedRecordSaveError {
            throw CloudSyncSendError.unresolvedRecordFailure(unresolvedRecordSaveError)
        }
        return engine.state.pendingRecordZoneChanges.isEmpty
    }

    private enum CloudSyncSendError: LocalizedError {
        case unresolvedRecordFailure(String)

        var errorDescription: String? {
            switch self {
            case .unresolvedRecordFailure(let detail):
                return String(
                    format: String(localized: "error_cloudkit_record_upload %@"),
                    detail
                )
            }
        }
    }

    private static func schemaError(
        in error: any Error
    ) -> CloudSchemaNotDeployedSyncError? {
        guard let gap = CloudSchemaDeploymentPolicy.gap(in: error) else { return nil }
        return CloudSchemaNotDeployedSyncError(gap: gap)
    }

    private static func userFacingCloudError(_ error: any Error) -> any Error {
        schemaError(in: error) ?? error
    }

    @discardableResult
    private func resolveRecoverablePartialFailure(_ error: any Error, syncEngine: CKSyncEngine) -> Bool {
        guard let ckError = error as? CKError,
              ckError.code == .partialFailure,
              let partialErrors = ckError.partialErrorsByItemID else {
            return false
        }

        var handledAny = false
        var hasUnhandled = false

        for (itemID, itemError) in partialErrors {
            guard let recordID = itemID as? CKRecord.ID,
                  let itemCKError = itemError as? CKError else {
                hasUnhandled = true
                continue
            }

            if resolveRecoverableRecordSaveFailure(
                recordID: recordID,
                error: itemCKError,
                syncEngine: syncEngine
            ) {
                handledAny = true
            } else {
                hasUnhandled = true
            }
        }

        return handledAny && !hasUnhandled
    }

    private func resolveRecoverableRecordSaveFailure(
        recordID: CKRecord.ID,
        error: CKError,
        syncEngine: CKSyncEngine
    ) -> Bool {
        guard isSyncableRecordID(recordID) else {
            dropPendingRecordZoneChanges(for: recordID, syncEngine: syncEngine)
            return true
        }
        #if !os(tvOS)
        if resolveFailedMotionCoverSave(recordID: recordID, error: error, syncEngine: syncEngine) { return true }
        #endif

        if error.code == .constraintViolation,
           let local = makeRecord(for: recordID),
           Self.existingRecordConflict(error, local: local) != nil {
            resolveServerRecordChanged(local: local, error: error, syncEngine: syncEngine)
            return true
        }

        switch error.code {
        case .serverRecordChanged:
            guard let local = makeRecord(for: recordID) else {
                dropPendingRecordZoneChanges(for: recordID, syncEngine: syncEngine)
                return true
            }
            resolveServerRecordChanged(local: local, error: error, syncEngine: syncEngine)
            return true
        case .invalidArguments:
            // A missing Production schema is also CKError 12, but unlike a
            // duplicate save it must stay pending so it can succeed after the
            // server schema is deployed.
            if Self.schemaError(in: error) != nil {
                // 后来加的记录类型例外:只是这几类先不传、下次启动整批再试,不拖住别的记录。
                guard let recordType = recordMetadata(for: recordID)?.recordType,
                      Self.recordTypesAddedAfterInitialUpload.contains(recordType) else { return false }
                syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(recordID)])
                forgetSeededRecordType(recordType)
                return true
            }
            dropPendingRecordZoneChanges(for: recordID, syncEngine: syncEngine)
            return true
        case .unknownItem:
            if let recordType = recordMetadata(for: recordID)?.recordType {
                resolveUnknownItem(recordID: recordID, recordType: recordType, syncEngine: syncEngine)
            } else {
                dropPendingRecordZoneChanges(for: recordID, syncEngine: syncEngine)
            }
            return true
        default:
            return false
        }
    }

    /// Notifies only when sync is stuck on something the listener has to fix
    /// (iCloud storage full). Every other failure — partial uploads, network
    /// drops, server hiccups — is retried by the engine on its own and shown
    /// in settings; a banner carrying a raw CloudKit error there reads as
    /// noise. Repeats are held to once a day by `UserNotificationPolicy`.
    private static func notifyOnErrorTransition(old: CloudSyncStatus, new: CloudSyncStatus) {
        guard old != new, new == .quotaExceeded else { return }
        let title = String(localized: "notify_cloud_sync_failed_title")
        let message = String(localized: "icloud_quota_exceeded")
        #if os(tvOS)
        plog("TV cloud synchronization failed: \(message)")
        #else
        Task { @MainActor in
            await UserNotificationService.shared.postActionRequired(
                category: .cloudSyncFailed,
                title: title,
                body: message
            )
        }
        #endif
    }

    private func mapToSyncStatus(_ error: any Error) -> CloudSyncStatus {
        if let schemaError = Self.schemaError(in: error) {
            didCompleteInitialUpload = false
            return .error(schemaError.localizedDescription)
        }
        guard let ckError = error as? CKError else {
            return .error(error.localizedDescription)
        }
        plog("CloudKitSync: CKError \(Self.compactDescription(for: ckError))")
        if ckError.code == .partialFailure,
           let perItem = ckError.partialErrorsByItemID {
            for (key, err) in perItem {
                if let ck = err as? CKError {
                    plog("CloudKitSync: partial failure on \(key) → \(Self.compactDescription(for: ck))")
                } else {
                    plog("CloudKitSync: partial failure on \(key) → \(err)")
                }
            }
        }
        switch ckError.code {
        case .quotaExceeded:
            return .quotaExceeded
        case .networkUnavailable, .networkFailure:
            return .networkUnavailable
        case .notAuthenticated:
            return .accountUnavailable(.noAccount)
        case .accountTemporarilyUnavailable:
            return .accountUnavailable(.temporarilyUnavailable)
        case .partialFailure:
            // 逐条失败已经在 `handleFailedSave` 里各自记下重试, 不再整库重传。
            return .error("CloudKit partial upload failure: \(ckError.localizedDescription)")
        case .serverRejectedRequest, .badContainer, .missingEntitlement, .permissionFailure:
            // Container / entitlement misconfigured server-side. Surface a specific
            // hint so the user knows it isn't a transient runtime issue.
            return .error("CloudKit \(ckError.code.rawValue): \(ckError.localizedDescription) — \(String(localized: "icloud_container_setup_hint"))")
        default:
            return .error("CloudKit \(ckError.code.rawValue): \(ckError.localizedDescription)")
        }
    }

    private nonisolated static func compactDescription(for error: CKError) -> String {
        var parts = [
            "code=\(error.code.rawValue) (\(error.code))",
            "desc=\(error.localizedDescription)"
        ]
        if let retry = error.retryAfterSeconds {
            parts.append(String(format: "retryAfter=%.1fs", retry))
        }
        if let serverRecord = error.serverRecord {
            parts.append("serverRecord=\(serverRecord.recordID.recordName)")
            parts.append("serverZone=\(serverRecord.recordID.zoneID.zoneName)")
        }
        if let partials = error.partialErrorsByItemID {
            parts.append("partialFailures=\(partials.count)")
        }
        for key in ["ServerErrorDescription", "ClientEtag", "ServerEtag", "OperationID", "RequestUUID"] {
            if let value = error.userInfo[key] {
                parts.append("\(key)=\(value)")
            }
        }
        return parts.joined(separator: " ")
    }

    /// True when the posting store was applying a record fetched from CloudKit
    /// rather than a user edit. Read synchronously inside the observer block —
    /// it must not depend on when the follow-up main-actor task runs.
    nonisolated private static func notificationCameFromRemote(_ note: Notification) -> Bool {
        (note.userInfo?["origin"] as? String) == "remote"
    }

    private func attachLocalChangeObservers() {
        let nc = NotificationCenter.default
        observerTokens.append(nc.addObserver(forName: .primusePlaylistsDidChange, object: nil, queue: .main) { [weak self] note in
            let ids = (note.userInfo?["ids"] as? [String]) ?? []
            Task { @MainActor in self?.playlistsChanged(ids: ids) }
        })
        observerTokens.append(nc.addObserver(forName: .primusePlaylistDidDelete, object: nil, queue: .main) { [weak self] note in
            guard let id = note.userInfo?["id"] as? String else { return }
            Task { @MainActor in self?.playlistDeleted(id: id) }
        })
        observerTokens.append(nc.addObserver(forName: .primuseArtworkOverridesDidChange, object: nil, queue: .main) { [weak self] note in
            // 与 `.primuseSourcesDidChange` 同理: 刚落地的远端封面覆盖不能再
            // 入队保存, 否则两台设备会围着同一条记录来回推送。
            guard !Self.notificationCameFromRemote(note) else { return }
            let ids = (note.userInfo?["ids"] as? [String]) ?? []
            Task { @MainActor in self?.artworkOverridesChanged(ids: ids) }
        })
        observerTokens.append(nc.addObserver(forName: .primuseSmartPlaylistsDidChange, object: nil, queue: .main) { [weak self] note in
            let ids = (note.userInfo?["ids"] as? [String]) ?? []
            Task { @MainActor in self?.smartPlaylistsChanged(ids: ids) }
        })
        observerTokens.append(nc.addObserver(forName: .primuseSmartPlaylistDidDelete, object: nil, queue: .main) { [weak self] note in
            guard let id = note.userInfo?["id"] as? String else { return }
            Task { @MainActor in self?.smartPlaylistDeleted(id: id) }
        })
        observerTokens.append(nc.addObserver(forName: .primuseSourcesDidChange, object: nil, queue: .main) { [weak self] note in
            // `isApplyingRemote` only covers direct calls: the observer's
            // `Task { @MainActor }` runs after the current main-actor job, i.e.
            // after the flag was reset, so a record we just fetched would be
            // enqueued again as a save and ping-pong between devices forever.
            // The origin the store carries survives that hop.
            guard !Self.notificationCameFromRemote(note) else { return }
            // 只在这台设备上启用 / 停用:启用状态不出设备,没有要传的修改。
            guard (note.userInfo?["origin"] as? String) != SourcesStore.deviceOnlyChangeOrigin else { return }
            let ids = (note.userInfo?["ids"] as? [String]) ?? []
            Task { @MainActor in self?.sourcesChanged(ids: ids) }
        })
        observerTokens.append(nc.addObserver(forName: .primuseSourceCloudSyncPreferenceDidChange, object: nil, queue: .main) { [weak self] note in
            guard let id = note.userInfo?["id"] as? String else { return }
            let syncs = (note.userInfo?["syncsViaICloud"] as? Bool) ?? true
            let uploadsLocal = (note.userInfo?["uploadsLocal"] as? Bool) ?? false
            Task { @MainActor in
                self?.sourceCloudSyncPreferenceChanged(id: id, syncsViaICloud: syncs, uploadsLocal: uploadsLocal)
            }
        })
        observerTokens.append(nc.addObserver(forName: .primuseSourceDidDelete, object: nil, queue: .main) { [weak self] note in
            guard let id = note.userInfo?["id"] as? String else { return }
            Task { @MainActor in self?.sourceDeleted(id: id) }
        })
        // Soft and permanent delete both publish the same durable tombstone
        // payload. The independent deletion ledger keeps it available even
        // after the user-facing row is pruned.
        observerTokens.append(nc.addObserver(forName: .primuseSourceDidSoftDelete, object: nil, queue: .main) { [weak self] note in
            // A tombstone that arrived from CloudKit must not be re-saved; the
            // durable cleanup journal in AppServices still observes this signal
            // and keeps its own catch-up behaviour.
            guard !Self.notificationCameFromRemote(note) else { return }
            guard let id = note.userInfo?["id"] as? String else { return }
            Task { @MainActor in self?.sourceDeleted(id: id) }
        })
        observerTokens.append(nc.addObserver(forName: .primuseCloudAccountsDidChange, object: nil, queue: .main) { [weak self] note in
            let ids = (note.userInfo?["ids"] as? [String]) ?? []
            Task { @MainActor in self?.cloudAccountsChanged(ids: ids) }
        })
        observerTokens.append(nc.addObserver(forName: .primuseCloudAccountDidSoftDelete, object: nil, queue: .main) { [weak self] note in
            guard let id = note.userInfo?["id"] as? String else { return }
            Task { @MainActor in self?.cloudAccountDeleted(id: id) }
        })
        observerTokens.append(nc.addObserver(forName: .primuseCloudAccountDidDelete, object: nil, queue: .main) { [weak self] note in
            guard let id = note.userInfo?["id"] as? String else { return }
            Task { @MainActor in self?.cloudAccountDeleted(id: id) }
        })
        observerTokens.append(nc.addObserver(forName: .primuseRadioStationsDidChange, object: nil, queue: .main) { [weak self] note in
            let ids = (note.userInfo?["ids"] as? [String]) ?? []
            Task { @MainActor in self?.radioStationsChanged(ids: ids) }
        })
        observerTokens.append(nc.addObserver(forName: .primuseRadioStationDidDelete, object: nil, queue: .main) { [weak self] note in
            guard let id = note.userInfo?["id"] as? String else { return }
            Task { @MainActor in self?.radioStationDeleted(id: id) }
        })
        observerTokens.append(nc.addObserver(forName: .primuseRadioStationDidPurge, object: nil, queue: .main) { [weak self] note in
            let ids = (note.userInfo?["ids"] as? [String]) ?? []
            Task { @MainActor in self?.radioStationsPurged(ids: ids) }
        })
        observerTokens.append(nc.addObserver(forName: .primuseLibraryFavoritesDidChange, object: nil, queue: .main) { [weak self] note in
            guard !Self.notificationCameFromRemote(note) else { return }
            let ids = (note.userInfo?["ids"] as? [String]) ?? []
            Task { @MainActor in self?.libraryFavoritesChanged(ids: ids) }
        })
        observerTokens.append(nc.addObserver(forName: .primuseLibraryFavoritesDidPurge, object: nil, queue: .main) { [weak self] note in
            let ids = (note.userInfo?["ids"] as? [String]) ?? []
            Task { @MainActor in self?.libraryFavoritesPurged(ids: ids) }
        })
        observerTokens.append(nc.addObserver(forName: .primuseLibraryReviewsDidChange, object: nil, queue: .main) { [weak self] note in
            let keys = (note.userInfo?["keys"] as? [String]) ?? []
            Task { @MainActor in self?.libraryReviewsChanged(keys: keys) }
        })
        observerTokens.append(nc.addObserver(forName: .primuseLyricLineCommentsDidChange, object: lyricLineCommentsStore, queue: .main) { [weak self] note in
            let keys = (note.userInfo?["keys"] as? [String]) ?? []
            Task { @MainActor in self?.lyricLineCommentsChanged(keys: keys) }
        })
        #if !os(tvOS)
        observerTokens.append(nc.addObserver(forName: .primuseSongTagEditsDidChange, object: nil, queue: .main) { [weak self] note in
            let ids = (note.userInfo?["ids"] as? [String]) ?? []
            Task { @MainActor in self?.songTagEditsChanged(ids: ids) }
        })
        observerTokens.append(nc.addObserver(forName: .primuseSongTagEditCoversDidChange, object: nil, queue: .main) { [weak self] note in
            let uploads = (note.userInfo?["ids"] as? [String]) ?? []
            let deleted = (note.userInfo?["deleted"] as? [String]) ?? []
            Task { @MainActor in self?.songTagEditCoversChanged(uploads: uploads, deleted: deleted) }
        })
        observerTokens.append(nc.addObserver(forName: .primuseMotionCoverSyncChanges, object: nil, queue: .main) { [weak self] note in
            let bindings = (note.userInfo?["bindings"] as? [String]) ?? []
            let uploads = (note.userInfo?["uploads"] as? [String]) ?? []
            let deletedVideos = (note.userInfo?["deletedVideos"] as? [String]) ?? []
            Task { @MainActor in
                self?.motionCoversChanged(bindings: bindings, uploads: uploads, deletedVideos: deletedVideos)
            }
        })
        #endif
        observerTokens.append(nc.addObserver(forName: .primuseScraperConfigDidChange, object: nil, queue: .main) { [weak self] note in
            let ids = (note.userInfo?["ids"] as? [String]) ?? []
            Task { @MainActor in self?.scraperConfigsChanged(ids: ids) }
        })
        observerTokens.append(nc.addObserver(forName: .primuseScraperConfigDidDelete, object: nil, queue: .main) { [weak self] note in
            guard let id = note.userInfo?["id"] as? String else { return }
            Task { @MainActor in self?.scraperConfigDeleted(id: id) }
        })
        observerTokens.append(nc.addObserver(forName: .primusePlaybackHistoryDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.playbackHistoryChanged() }
        })
        observerTokens.append(nc.addObserver(forName: .primuseListeningStatsDidChange, object: nil, queue: .main) { [weak self] note in
            // 远端并进来的那批同样广播这条通知; `isApplyingRemote` 在这个 Task 跑到
            // 时早已复位, 只能靠 origin 挡住, 否则每台设备都把整份统计再传一遍。
            guard !Self.notificationCameFromRemote(note) else { return }
            Task { @MainActor in self?.listeningStatsChanged() }
        })
    }

    // MARK: - Local-change hooks (called by stores after they persist locally)

    func playlistsChanged(ids: [String]) {
        guard CloudSyncChannel.isEnabled(.playlists) else { return }
        // Mirror playlists (Apple Music, server libraries) are regenerated
        // locally from each device's own copy of the external library. Keeping
        // them in Primuse CloudKit creates stale, empty, or duplicate playlists
        // on devices that cannot resolve that library — and worse, such a device
        // would push the emptied playlist back. Existing mirrors are deleted
        // from CloudKit to clean up older builds that used to sync them.
        let syncable = ids.filter { !MirrorPlaylistIdentity.isMirrorPlaylist($0) }
        let mirrorIDs = ids.filter { MirrorPlaylistIdentity.isMirrorPlaylist($0) }
        enqueueSaves(recordType: RecordType.playlist, ids: syncable)
        enqueueDeletes(recordType: RecordType.playlist, ids: mirrorIDs)
    }

    func playlistDeleted(id: String) {
        guard CloudSyncChannel.isEnabled(.playlists) else { return }
        guard !MirrorPlaylistIdentity.isMirrorPlaylist(id) else { return }
        enqueueDeletes(recordType: RecordType.playlist, ids: [id])
    }

    func artworkOverridesChanged(ids: [String]) {
        guard CloudSyncChannel.isEnabled(.playlists) else { return }
        let validIDs = ids.filter { LibraryArtworkOwner.fromCloudRecordID($0) != nil }
        enqueueSaves(recordType: RecordType.playlist, ids: validIDs)
    }

    func smartPlaylistsChanged(ids: [String]) {
        guard CloudSyncChannel.isEnabled(.playlists) else { return }
        enqueueSaves(recordType: RecordType.smartPlaylist, ids: ids)
    }

    func smartPlaylistDeleted(id: String) {
        guard CloudSyncChannel.isEnabled(.playlists) else { return }
        enqueueDeletes(recordType: RecordType.smartPlaylist, ids: [id])
    }

    func sourcesChanged(ids: [String]) {
        guard CloudSyncChannel.isEnabled(.sources) else { return }
        let resolved = resolveSourceIDsForSync(ids)
        enqueueSaves(recordType: RecordType.musicSource, ids: resolved.active)
        // A source deletion is a durable tombstone payload, not a record
        // removal. Keeping that payload on the server lets a reset cursor or a
        // newly installed device distinguish deletion from local absence.
        enqueueSaves(recordType: RecordType.musicSource, ids: resolved.deleted)
    }

    func sourceDeleted(id: String) {
        guard CloudSyncChannel.isEnabled(.sources) else { return }
        let resolved = resolveSourceIDsForSync([id])
        enqueueSaves(recordType: RecordType.musicSource, ids: resolved.deleted)
    }

    /// 一个源在这台设备上关掉 / 重新打开了 iCloud 同步。关掉时撤下还没发出去的修改
    /// (发送前也会再挡一次),云端那条记录不动;重新打开时本机这份更新就传上去,
    /// 远端更新的那份已由 SourcesStore 按原有规则并进来。
    func sourceCloudSyncPreferenceChanged(id: String, syncsViaICloud: Bool, uploadsLocal: Bool) {
        guard syncsViaICloud else {
            let sourceRecordID = recordID(recordType: RecordType.musicSource, id: id)
            engine(for: sourceRecordID.zoneID)?.state.remove(pendingRecordZoneChanges: [
                .saveRecord(sourceRecordID),
                .deleteRecord(sourceRecordID),
            ])
            return
        }
        guard uploadsLocal else { return }
        sourcesChanged(ids: [id])
    }

    @discardableResult
    func enqueueSourceTombstoneForCleanup(id: String) -> Bool {
        guard isStarted,
              CloudSyncChannel.isEnabled(.sources),
              let tombstone = sourcesStore.sourceDeletionRecord(id: id)?.tombstone,
              sourcesStore.isCloudSyncEligible(tombstone) else { return false }
        enqueueSaves(recordType: RecordType.musicSource, ids: [id])
        return true
    }

    func cloudAccountsChanged(ids: [String]) {
        // Cloud accounts piggy-back on the `.sources` sync channel —
        // they're the same lifecycle (user-managed cloud entities) and
        // don't deserve a separate user-facing toggle.
        guard CloudSyncChannel.isEnabled(.sources) else { return }
        let resolved = resolveCloudAccountIDsForSync(ids)
        enqueueSaves(recordType: RecordType.cloudAccount, ids: resolved.active)
        enqueueDeletes(recordType: RecordType.cloudAccount, ids: resolved.deleted)
    }

    func cloudAccountDeleted(id: String) {
        guard CloudSyncChannel.isEnabled(.sources) else { return }
        enqueueDeletes(recordType: RecordType.cloudAccount, ids: [id])
    }

    func radioStationsChanged(ids: [String]) {
        guard CloudSyncChannel.isEnabled(.sources) else { return }
        enqueueRadioStationRecords(ids: ids)
        scheduleRadioSnapshotUpload()
        // 真交给了正在运行的引擎才销账。引擎没起来、或者这是 stop() 之后才跑到的
        // 观察者任务，id 留在账本里，等下一次 start / catchUp 补传。
        if canEnqueueRecordChanges { radioStationsStore.clearCloudPending(ids) }
    }

    /// 补传同步没在跑时（总开关或「音乐源」通道关着、Apple TV 引擎还没起来、引导早退）
    /// 本机改过的电台。只把记录交给引擎；快照要等这一轮拉取成功之后再传
    /// （`uploadDeferredRadioSnapshotIfNeeded`）—— 此刻本机文件还没追上远端，
    /// 现在传会把旧行写进 Apple TV 每次启动都要装的共享快照。
    private func flushDeferredRadioStationChanges() {
        let ids = radioStationsStore.cloudPendingStationIDs
        guard !ids.isEmpty, CloudSyncChannel.isEnabled(.sources) else { return }
        let sortedIDs = ids.sorted()
        plog("☁️ CloudKitSync: re-enqueueing \(sortedIDs.count) radio station change(s) made while sync was not running")
        enqueueRadioStationRecords(ids: sortedIDs)
        guard canEnqueueRecordChanges else { return }
        radioStationsStore.clearCloudPending(sortedIDs)
        radioSnapshotAfterFetch = true
    }

    /// 拉取成功之后补传一次电台快照。先把拉到、还攒在内存里的远端记录写进
    /// radio-stations.json，快照读的是这个文件。拉取失败不走到这里，留给下一次。
    private func uploadDeferredRadioSnapshotIfNeeded() {
        guard radioSnapshotAfterFetch else { return }
        radioSnapshotAfterFetch = false
        flushCoalescedRemoteWrites()
        scheduleRadioSnapshotUpload()
    }

    /// 通道关着时拉到的电台变更照样被消费了：etag 已存、游标已越过，重新打开后不会再送来。
    /// 账本里同一台的本机改动如果不比远端新，就不能再补传 —— 否则会盖掉较新的远端版本，
    /// 或者把别处删掉的台当成新台插回去。只清账本，不改本地数据。
    /// `serverUpdatedAt == nil` 表示远端删除，删除优先。
    private func supersedeDeferredRadioChange(recordID: CKRecord.ID, serverUpdatedAt: Date?) {
        guard let id = parseLocalID(from: recordID, recordType: RecordType.radioStation),
              radioStationsStore.cloudPendingStationIDs.contains(id) else { return }
        if let serverUpdatedAt,
           let local = radioStationsStore.allStations.first(where: { $0.id == id }),
           serverUpdatedAt < local.modifiedAt {
            return
        }
        radioStationsStore.clearCloudPending([id])
    }

    /// Per-station record sync on its own. This is the channel that carries an
    /// edit to other devices; the snapshot copy is a bootstrap convenience.
    private func enqueueRadioStationRecords(ids: [String]) {
        var active: [String] = []
        var deleted: [String] = []
        // 服务端目录一次对账就能改动几千个台,逐个 id 线性查找是平方级的。
        let stationsByID = Dictionary(
            radioStationsStore.allStations.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for id in Set(ids) {
            guard stationsByID[id] != nil else { continue }
            // 墓碑也作为一条普通记录保存出去(以前普通删除走 CloudKit 删除): 记录
            // 带着删除时刻, 别的设备上一次更早的保存到了也盖不掉它, 删掉的台不会
            // 再复活。订阅的排除标记本来就是这么传的; 过了保留期的墓碑由清理流程
            // 真正删除记录。
            active.append(id)
        }
        enqueueSaves(recordType: RecordType.radioStation, ids: active)
        enqueueDeletes(recordType: RecordType.radioStation, ids: deleted)
    }

    /// Collapse a burst of station edits into one snapshot write. Re-arming
    /// cancels the previous task, so the last change is always the one that
    /// uploads, and the task stays owned so `stop()` can take it down.
    /// 离上一次上传不满 `RadioSnapshotUploadPolicy.minimumSpacing` 时等到满为止。
    private func scheduleRadioSnapshotUpload() {
        guard RadioSnapshotUploadPolicy.shouldSchedule(
            isStarted: isStarted,
            isChannelEnabled: CloudSyncChannel.isEnabled(.sources)
        ) else { return }
        let token = UUID()
        let now = ContinuousClock.now
        // 第一次改动的时刻要留住: 用户连续编辑时每次都重新计时的话, 快照
        // 会被无限推后, 所以超过上限就不再等下一次改动了。
        let firstPending = radioSnapshotFirstPendingAt ?? now
        radioSnapshotFirstPendingAt = firstPending
        let delay = RadioSnapshotUploadPolicy.delay(
            sinceFirstPendingChange: firstPending.duration(to: now),
            sinceLastUpload: radioSnapshotLastUploadAt.map { $0.duration(to: now) }
        )
        radioSnapshotToken = token
        pendingRadioSnapshotUpload?.cancel()
        pendingRadioSnapshotUpload = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self else { return }
            guard RadioSnapshotUploadPolicy.shouldUpload(
                isStarted: self.isStarted,
                isCancelled: Task.isCancelled,
                currentToken: self.radioSnapshotToken,
                taskToken: token
            ) else { return }
            self.radioSnapshotFirstPendingAt = nil
            if await LibrarySnapshotSync.shared.uploadRadioStationsOnly() {
                self.radioSnapshotLastUploadAt = ContinuousClock.now
            }
            guard self.radioSnapshotToken == token else { return }
            self.radioSnapshotToken = nil
            self.pendingRadioSnapshotUpload = nil
        }
    }

    func radioStationDeleted(id: String) {
        guard CloudSyncChannel.isEnabled(.sources) else { return }
        // 删除是一次带时间的保存(墓碑), 见 `enqueueRadioStationRecords`; 只有过了
        // 保留期的清理才真正删记录。
        enqueueRadioStationRecords(ids: [id])
    }

    /// 本机把过期墓碑清掉了: 现在才把记录从 CloudKit 删掉, 别的设备收到删除后
    /// 也把自己那条墓碑行清掉。
    func radioStationsPurged(ids: [String]) {
        guard CloudSyncChannel.isEnabled(.sources) else { return }
        enqueueDeletes(recordType: RecordType.radioStation, ids: ids)
    }

    func libraryFavoritesChanged(ids: [String]) {
        guard CloudSyncChannel.isEnabled(.playlists), !ids.isEmpty else { return }
        enqueueSaves(recordType: RecordType.libraryFavorite, ids: ids)
    }

    /// 清掉的取消记录（墓碑到期）在云端那条也删掉。
    func libraryFavoritesPurged(ids: [String]) {
        guard CloudSyncChannel.isEnabled(.playlists), !ids.isEmpty else { return }
        enqueueDeletes(recordType: RecordType.libraryFavorite, ids: ids)
    }

    /// 生产环境还没有这类记录:下次启动整批补传(封面图跟着手改标签一起补)。
    private func forgetSeededRecordType(_ recordType: String) {
        let seededType = recordType == RecordType.songTagEditCover ? RecordType.songTagEdit : recordType
        var seeded = Set(UserDefaults.standard.stringArray(forKey: Self.seededRecordTypesKey) ?? [])
        guard seeded.remove(seededType) != nil else { return }
        UserDefaults.standard.set(Array(seeded).sorted(), forKey: Self.seededRecordTypesKey)
    }

    /// 后来才加的记录类型（评分评论、手改标签）：已经做过首次上传的设备不会再整份重传，
    /// 升级前就有的那些要在这里补传一次。首次上传本身会带上它们，那种情况只记账。
    private func seedRecordTypesAddedAfterInitialUpload() {
        guard canEnqueueRecordChanges else { return }
        var seeded = Set(UserDefaults.standard.stringArray(forKey: Self.seededRecordTypesKey) ?? [])
        var types = [RecordType.libraryReview]
        #if !os(tvOS)
        types.append(RecordType.songTagEdit)
        #endif
        let missing = types.filter { !seeded.contains($0) }
        guard !missing.isEmpty else { return }
        if didCompleteInitialUpload {
            if missing.contains(RecordType.libraryReview) {
                libraryReviewsChanged(keys: library.libraryReviewStorageKeysForSync)
            }
            #if !os(tvOS)
            if missing.contains(RecordType.songTagEdit) { enqueueAllSongTagEdits() }
            #endif
            plog("☁️ CloudKitSync: seeded record types added after the initial upload: \(missing.joined(separator: ","))")
        }
        // 通道关着时这里排不进去；之后打开通道会走整批补传（`catchUp`），不必再记着。
        seeded.formUnion(missing)
        UserDefaults.standard.set(Array(seeded).sorted(), forKey: Self.seededRecordTypesKey)
    }

    /// 评分评论、手改标签逐条随改随传，没有整份重传兜底：引擎还没起来（启动早期、账号短暂
    /// 不可用）时的改动先记在本机，下次 `start()` 补传。通道或总开关关着时不记 —— 打开时会整批补传。
    private func enqueueOrDefer(recordType: String, ids: [String], deleting: Bool = false) {
        guard !ids.isEmpty else { return }
        if canEnqueueRecordChanges {
            if deleting {
                enqueueDeletes(recordType: recordType, ids: ids)
            } else {
                enqueueSaves(recordType: recordType, ids: ids)
            }
            return
        }
        let defaults = UserDefaults.standard
        var changes = defaults.stringArray(forKey: Self.deferredRecordChangesKey) ?? []
        changes.append(contentsOf: ids.map { "\(deleting ? "-" : "+")\(recordType)/\($0)" })
        if changes.count > Self.deferredRecordChangesLimit {
            changes.removeFirst(changes.count - Self.deferredRecordChangesLimit)
        }
        defaults.set(changes, forKey: Self.deferredRecordChangesKey)
    }

    /// 同一条记录先存后删（或反过来）只按最后一次排。
    private func flushDeferredRecordChanges() {
        guard canEnqueueRecordChanges else { return }
        let defaults = UserDefaults.standard
        let changes = defaults.stringArray(forKey: Self.deferredRecordChangesKey) ?? []
        guard !changes.isEmpty else { return }
        defaults.removeObject(forKey: Self.deferredRecordChangesKey)
        var lastOperation: [String: Bool] = [:]
        for change in changes {
            guard let operation = change.first, operation == "+" || operation == "-" else { continue }
            lastOperation[String(change.dropFirst())] = operation == "-"
        }
        var saves: [String: [String]] = [:]
        var deletes: [String: [String]] = [:]
        for (name, deleting) in lastOperation {
            guard let meta = recordMetadata(for: CKRecord.ID(recordName: name)) else { continue }
            if meta.recordType == RecordType.playlist, MotionCoverCloudRecordID.isMotionCover(meta.localID) {
                guard Self.isMotionCoverSyncEnabled else { continue }
            } else {
                guard let channel = Self.channel(for: meta.recordType, id: meta.localID),
                      CloudSyncChannel.isEnabled(channel) else { continue }
            }
            if deleting {
                deletes[meta.recordType, default: []].append(meta.localID)
            } else {
                saves[meta.recordType, default: []].append(meta.localID)
            }
        }
        for (type, ids) in saves { enqueueSaves(recordType: type, ids: ids) }
        for (type, ids) in deletes { enqueueDeletes(recordType: type, ids: ids) }
        plog("☁️ CloudKitSync: queued \(lastOperation.count) change(s) made while sync was not running")
    }

    func libraryReviewsChanged(keys: [String]) {
        guard CloudSyncChannel.isEnabled(.playlists), !keys.isEmpty else { return }
        enqueueOrDefer(recordType: RecordType.libraryReview, ids: keys.map(CloudRecordNameEncoding.recordName(for:)))
    }

    private func lyricLineCommentsChanged(keys: [String]) {
        guard CloudSyncChannel.isEnabled(.playlists), !keys.isEmpty else { return }
        enqueueOrDefer(recordType: RecordType.libraryReview, ids: keys)
    }

    private func enqueueLyricLineComments(pendingOnly: Bool) {
        guard CloudSyncChannel.isEnabled(.playlists) else { return }
        do { lyricLineCommentsChanged(keys: try lyricLineCommentsStore.syncRecords(pendingOnly: pendingOnly).map(\.id)) }
        catch { plog("CloudKitSync: read lyric comments failed: \(error.localizedDescription)") }
    }

    /// 总开关和「iCloud 同步动态封面」都开着。Apple TV 不收不传。
    nonisolated static var isMotionCoverSyncEnabled: Bool {
        #if os(tvOS)
        return false
        #else
        return MotionCoverStore.isCloudSyncEnabled
        #endif
    }

    func scraperConfigsChanged(ids: [String]) {
        guard CloudSyncChannel.isEnabled(.settings) else { return }
        enqueueSaves(recordType: RecordType.scraperConfig, ids: ids)
    }

    func scraperConfigDeleted(id: String) {
        guard CloudSyncChannel.isEnabled(.settings) else { return }
        enqueueDeletes(recordType: RecordType.scraperConfig, ids: [id])
    }

    /// Coalesce playback-history pushes — at most once per 5 minutes.
    func playbackHistoryChanged() {
        guard isStarted, !isApplyingRemote else { return }
        guard CloudSyncChannel.isEnabled(.playbackHistory) else { return }
        guard pendingHistoryFlush == nil else { return }

        let token = UUID()
        historyFlushToken = token
        pendingHistoryFlush = Task { [weak self] in
            try? await Task.sleep(for: Self.historyThrottle)
            guard let self,
                  CloudFlushGate.shouldFlush(
                      isCancelled: Task.isCancelled,
                      currentToken: self.historyFlushToken,
                      taskToken: token
                  ) else { return }
            self.historyFlushToken = nil
            self.pendingHistoryFlush = nil
            self.enqueueSaves(
                recordType: RecordType.playbackHistory,
                ids: [Self.playbackHistoryRecordName]
            )
        }
    }

    func listeningStatsChanged() {
        guard isStarted, !isApplyingRemote else { return }
        guard CloudSyncChannel.isEnabled(.listeningStats) else { return }
        guard pendingListeningStatsFlush == nil else { return }

        let token = UUID()
        listeningStatsFlushToken = token
        pendingListeningStatsFlush = Task { [weak self] in
            try? await Task.sleep(for: Self.historyThrottle)
            guard let self,
                  CloudFlushGate.shouldFlush(
                      isCancelled: Task.isCancelled,
                      currentToken: self.listeningStatsFlushToken,
                      taskToken: token
                  ) else { return }
            // The whole history is encoded and compressed for the record. This
            // task owns a 5-minute budget, so do it here instead of leaving it
            // to the synchronous record build the sync engine asks for.
            //
            // 令牌要等这一段挂起结束之后再消费: 压缩期间如果同步被关掉再打开,
            // 这条已经退休的任务既不能把新任务的句柄清掉, 也不能往新引擎投递。
            await self.precomputeListeningStatsPayload()
            guard CloudFlushGate.shouldFlush(
                isCancelled: Task.isCancelled,
                currentToken: self.listeningStatsFlushToken,
                taskToken: token
            ) else { return }
            self.listeningStatsFlushToken = nil
            self.pendingListeningStatsFlush = nil
            self.enqueueSaves(
                recordType: RecordType.listeningStats,
                ids: [Self.listeningStatsRecordName]
            )
        }
    }

    /// Encode the listening-stats payload off the main actor and keep it keyed
    /// by the store revision it was built from. Anything that mutates the store
    /// afterwards makes the entry unusable, and `populateListeningStatsRecord`
    /// then falls back to encoding from live state.
    private func precomputeListeningStatsPayload() async {
        let store = PlayHistoryStore.shared
        let revision = store.revision
        let entries = store.entriesForSync
        let encoded = await Task.detached(priority: .utility) {
            Self.encodeTrimmedStatsPayload(entries)
        }.value
        guard let encoded, store.revision == revision else { return }
        statsPayloadCache = (revision: revision, payload: encoded)
    }

    private typealias SyncIDResolution = (active: [String], deleted: [String])

    private func resolveSourceIDsForSync(_ ids: [String]) -> SyncIDResolution {
        var seen = Set<String>()
        var active: [String] = []
        var deleted: [String] = []
        for id in ids where seen.insert(id).inserted {
            if let source = sourcesStore.allSources.first(where: { $0.id == id }) {
                guard sourcesStore.isCloudSyncEligible(source) else { continue }
                if source.isDeleted {
                    deleted.append(id)
                } else {
                    active.append(id)
                }
            } else if let tombstone = sourcesStore.sourceDeletionRecord(id: id)?.tombstone,
                      sourcesStore.isCloudSyncEligible(tombstone) {
                deleted.append(id)
            }
        }
        return (active, deleted)
    }

    private func sourceIDsForCatchUp() -> [String] {
        let storedIDs = sourcesStore.allSources
            .filter { sourcesStore.isCloudSyncEligible($0) }
            .map(\.id)
        let tombstoneIDs: [String] = sourcesStore.sourceDeletionRecords.compactMap { record -> String? in
            guard let tombstone = record.tombstone,
                  sourcesStore.isCloudSyncEligible(tombstone) else { return nil }
            return record.id
        }
        return Array(Set(storedIDs + tombstoneIDs))
    }

    private func resolveCloudAccountIDsForSync(_ ids: [String]) -> SyncIDResolution {
        var seen = Set<String>()
        var active: [String] = []
        var deleted: [String] = []
        for id in ids where seen.insert(id).inserted {
            guard let account = sourcesStore.allAccounts.first(where: { $0.id == id }) else { continue }
            if account.isDeleted {
                deleted.append(id)
            } else {
                active.append(id)
            }
        }
        return (active, deleted)
    }

    /// Maps a CloudKit record type to the channel that controls it. Used to
    /// gate inbound (apply-remote) processing.
    static func channel(for recordType: String, id: String? = nil) -> CloudSyncChannel? {
        if recordType == RecordType.playlist, let id, songCoverAssetContentID(id) != nil { return .sources }
        // 视频动态封面不归哪个通道管，由自己的开关决定（`isMotionCoverSyncEnabled`）。
        if recordType == RecordType.playlist, let id, MotionCoverCloudRecordID.isMotionCover(id) { return nil }
        switch recordType {
        case RecordType.playlist: return .playlists
        case RecordType.smartPlaylist: return .playlists
        case RecordType.musicSource: return .sources
        case RecordType.cloudAccount: return .sources
        case RecordType.radioStation: return .sources
        case RecordType.playbackHistory: return .playbackHistory
        case RecordType.listeningStats: return .listeningStats
        case RecordType.scraperConfig: return .settings
        case RecordType.libraryFavorite: return .playlists
        case RecordType.libraryReview: return .playlists
        case RecordType.songTagEdit: return .sources
        case RecordType.songTagEditCover: return .sources
        default: return nil
        }
    }

    // MARK: - Internal helpers

    /// 现在入队的记录能不能真的交给引擎。入队和电台账本的销账用同一个判定，
    /// 不会出现没入队却销了账的情况。
    private var canEnqueueRecordChanges: Bool {
        engine != nil && isStarted && !isApplyingRemote
    }

    private func enqueueSaves(recordType: String, ids: [String]) {
        guard canEnqueueRecordChanges else { return }
        enqueue(ids.map { recordID(recordType: recordType, id: $0) }, deleting: false)
    }

    private func enqueueDeletes(recordType: String, ids: [String]) {
        guard canEnqueueRecordChanges else { return }
        enqueue(ids.map { recordID(recordType: recordType, id: $0) }, deleting: true)
    }

    /// 按记录所在的 zone 分给各自的引擎: participant 的共享记录进 sharedEngine。
    private func enqueue(_ recordIDs: [CKRecord.ID], deleting: Bool) {
        var byEngine: [ObjectIdentifier: (engine: CKSyncEngine, changes: [CKSyncEngine.PendingRecordZoneChange])] = [:]
        for recordID in recordIDs {
            guard let target = engine(for: recordID.zoneID) else { continue }
            let change: CKSyncEngine.PendingRecordZoneChange = deleting
                ? .deleteRecord(recordID)
                : .saveRecord(recordID)
            byEngine[ObjectIdentifier(target), default: (target, [])].changes.append(change)
        }
        for entry in byEngine.values {
            addCoalescedRecordZoneChanges(entry.changes, to: entry.engine)
        }
    }

    private func addCoalescedRecordZoneChanges(
        _ changes: [CKSyncEngine.PendingRecordZoneChange],
        to syncEngine: CKSyncEngine
    ) {
        Self.replacePendingRecordZoneChanges(
            with: changes,
            in: syncEngine,
            scopeFilter: nil
        )
    }

    nonisolated private static func replacePendingRecordZoneChanges(
        with changes: [CKSyncEngine.PendingRecordZoneChange],
        in syncEngine: CKSyncEngine,
        scopeFilter: ((CKSyncEngine.PendingRecordZoneChange) -> Bool)?
    ) {
        let coalescedChanges = coalescedRecordZoneChanges(changes)
        guard !coalescedChanges.isEmpty else { return }

        let changedRecordIDs = Set(coalescedChanges.compactMap(recordID(for:)))
        guard !changedRecordIDs.isEmpty else {
            syncEngine.state.add(pendingRecordZoneChanges: coalescedChanges)
            return
        }

        let existingChanges = syncEngine.state.pendingRecordZoneChanges.filter { change in
            if let scopeFilter, !scopeFilter(change) { return false }
            guard let recordID = recordID(for: change) else { return false }
            return changedRecordIDs.contains(recordID)
        }

        if !existingChanges.isEmpty {
            syncEngine.state.remove(pendingRecordZoneChanges: existingChanges)
        }
        syncEngine.state.add(pendingRecordZoneChanges: coalescedChanges)
    }

    nonisolated private static func coalescedRecordZoneChanges(
        _ changes: [CKSyncEngine.PendingRecordZoneChange]
    ) -> [CKSyncEngine.PendingRecordZoneChange] {
        var coalesced: [CKSyncEngine.PendingRecordZoneChange] = []
        var indexByRecordID: [CKRecord.ID: Int] = [:]

        for change in changes {
            guard let recordID = recordID(for: change) else {
                coalesced.append(change)
                continue
            }

            if let index = indexByRecordID[recordID] {
                coalesced[index] = change
            } else {
                indexByRecordID[recordID] = coalesced.count
                coalesced.append(change)
            }
        }

        return coalesced
    }

    nonisolated private static func recordID(
        for change: CKSyncEngine.PendingRecordZoneChange
    ) -> CKRecord.ID? {
        switch change {
        case .saveRecord(let recordID), .deleteRecord(let recordID):
            return recordID
        @unknown default:
            return nil
        }
    }

    private func recordID(recordType: String, id: String) -> CKRecord.ID {
        // 共享 record 进 family zone (启用家庭共享时), 个人 record 始终 PrimuseSync。
        // 「我喜欢」playlist 按 id 例外仍走 PrimuseSync。
        CKRecord.ID(recordName: "\(recordType)/\(id)",
                    zoneID: Self.zoneFor(recordType: recordType, id: id))
    }

    private func recordMetadata(for recordID: CKRecord.ID) -> (recordType: String, localID: String)? {
        let parts = recordID.recordName.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        return (parts[0], parts[1])
    }

    private func isSyncableRecordID(_ recordID: CKRecord.ID) -> Bool {
        guard let metadata = recordMetadata(for: recordID) else { return true }
        if metadata.recordType == RecordType.playlist,
           MirrorPlaylistIdentity.isMirrorPlaylist(metadata.localID) {
            return false
        }
        // 关掉「iCloud 同步动态封面」后，之前排着的上传、删除都不再发。
        if metadata.recordType == RecordType.playlist,
           MotionCoverCloudRecordID.isMotionCover(metadata.localID) {
            return Self.isMotionCoverSyncEnabled
        }
        if metadata.recordType == RecordType.musicSource {
            let stored = sourcesStore.source(id: metadata.localID)
            let tombstone = sourcesStore.sourceDeletionRecord(id: metadata.localID)?.tombstone
            guard let source = stored ?? tombstone else { return false }
            // 这台设备单独关了同步的源也不发:关之前排进去的修改在这里挡下。
            return sourcesStore.isCloudSyncEligible(source)
        }
        return true
    }

    private func pendingRecordID(from change: CKSyncEngine.PendingRecordZoneChange) -> CKRecord.ID? {
        switch change {
        case .saveRecord(let recordID), .deleteRecord(let recordID):
            return recordID
        @unknown default:
            return nil
        }
    }

    private func migratePendingSourceDeletesToTombstoneSaves(in syncEngine: CKSyncEngine) {
        let legacyDeletes = syncEngine.state.pendingRecordZoneChanges.filter { change in
            guard case .deleteRecord(let recordID) = change,
                  let metadata = recordMetadata(for: recordID),
                  metadata.recordType == RecordType.musicSource else { return false }
            return sourcesStore.sourceDeletionRecord(id: metadata.localID)?.tombstone != nil
        }
        guard !legacyDeletes.isEmpty else { return }
        syncEngine.state.remove(pendingRecordZoneChanges: legacyDeletes)
        let saves = legacyDeletes.compactMap { change -> CKSyncEngine.PendingRecordZoneChange? in
            guard case .deleteRecord(let recordID) = change else { return nil }
            return .saveRecord(recordID)
        }
        syncEngine.state.add(pendingRecordZoneChanges: saves)
        plog("CloudKitSync: migrated \(saves.count) pending source delete(s) to durable tombstone saves")
    }

    private func dropPendingRecordZoneChanges(for recordID: CKRecord.ID, syncEngine: CKSyncEngine) {
        syncEngine.state.remove(pendingRecordZoneChanges: [
            .saveRecord(recordID),
            .deleteRecord(recordID)
        ])
        removeSystemFields(for: recordID)
    }

    private func filteredPendingRecordZoneChanges(
        _ changes: [CKSyncEngine.PendingRecordZoneChange],
        syncEngine: CKSyncEngine
    ) -> [CKSyncEngine.PendingRecordZoneChange] {
        var kept: [CKSyncEngine.PendingRecordZoneChange] = []
        var dropped: [CKSyncEngine.PendingRecordZoneChange] = []

        for change in changes {
            guard let recordID = pendingRecordID(from: change) else {
                kept.append(change)
                continue
            }
            if isSyncableRecordID(recordID) {
                kept.append(change)
            } else {
                dropped.append(change)
            }
        }

        if !dropped.isEmpty {
            syncEngine.state.remove(pendingRecordZoneChanges: dropped)
            for change in dropped {
                if let recordID = pendingRecordID(from: change) {
                    removeSystemFields(for: recordID)
                }
            }
            plog("CloudKitSync: dropped \(dropped.count) device-local/stale pending change(s)")
        }

        return kept
    }

    /// On first start, push everything we have locally. Source tombstones are
    /// saved as durable payloads; CloudAccount keeps its legacy deleteRecord
    /// behavior because account IDs are deterministic and not user-facing.
    private func scheduleInitialUpload() {
        // 整份重传会让其它设备把这些记录再逐条收一遍, 记下规模供写盘量诊断。
        plog(
            "☁️ CloudKitSync: initial upload re-seeding playlists=\(library.allPlaylists.count) "
                + "artworkOverrides=\(library.allArtworkOverrides.count) "
                + "smartPlaylists=\(library.allSmartPlaylists.count) "
                + "radioStations=\(radioStationsStore.allStations.count) "
                + "scraperConfigs=\(scraperConfigStore.allConfigsIncludingDeleted.count) "
                + "libraryFavorites=\(libraryFavoritesStore.allEntriesIncludingDeleted.count) "
                + "libraryReviews=\(library.libraryReviewStorageKeysForSync.count)"
        )
        playlistsChanged(ids: library.allPlaylists.map(\.id))
        artworkOverridesChanged(ids: library.allArtworkOverrides.map(\.cloudRecordID))
        smartPlaylistsChanged(ids: library.allSmartPlaylists.map(\.id))
        sourcesChanged(ids: sourceIDsForCatchUp())
        cloudAccountsChanged(ids: sourcesStore.allAccounts.map(\.id))
        // Records only: the lifecycle full upload already carries
        // radio-stations.json, so a first start needs no snapshot rewrite.
        if CloudSyncChannel.isEnabled(.sources) {
            enqueueRadioStationRecords(ids: radioStationsStore.allStations.map(\.id))
        }
        scraperConfigsChanged(ids: scraperConfigStore.allConfigsIncludingDeleted.map(\.id))
        libraryFavoritesChanged(ids: libraryFavoritesStore.allEntriesIncludingDeleted.map(\.id))
        libraryReviewsChanged(keys: library.libraryReviewStorageKeysForSync)
        enqueueLyricLineComments(pendingOnly: false)
        #if !os(tvOS)
        enqueueAllSongTagEdits()
        // 整份重传时云端可能是空的（区被删、换了账号）：「云端已有哪些视频」的记账不可信，
        // 全部重传；云端其实还在的，保存时撞冲突就撤掉。
        MotionCoverStore.shared.forgetCloudVideos()
        enqueueAllMotionCovers()
        #endif
        // Push history at startup too (bypass the 5-min throttle, but still
        // honour the channel toggle).
        if CloudSyncChannel.isEnabled(.playbackHistory) {
            enqueueSaves(recordType: RecordType.playbackHistory, ids: [Self.playbackHistoryRecordName])
        }
        if CloudSyncChannel.isEnabled(.listeningStats) {
            enqueueSaves(recordType: RecordType.listeningStats, ids: [Self.listeningStatsRecordName])
        }
    }

    // MARK: - State persistence

    /// A previous app version may have advanced its CloudKit cursor past a
    /// `MusicSource` record whose type it could not decode. When the supported
    /// source-type set changes, discard that cursor once so CKSyncEngine
    /// replays the zone and the upgraded build can recover skipped sources.
    /// Re-seeding local entities preserves any pending offline edits lost with
    /// the old engine state; fetch-before-send still applies normal LWW rules.
    private func preparePersistedStateForSupportedSourceTypes() {
        // 下面要判断游标文件在不在、再同步删掉, 先等排队的写落完。
        stateWriter.drain()
        let defaults = UserDefaults.standard
        let currentFingerprint = CloudSourceTypeCompatibilityPolicy.currentFingerprint
        var storedFingerprint = defaults.string(forKey: Self.sourceTypeFingerprintKey)
        #if DEBUG
        if !Self.didApplySyncTestScenario, SyncTestScenario.current == .upgradeReset {
            Self.didApplySyncTestScenario = true
            // 当成从不认识现有源类型的旧版本升级上来: 走真实的重置 → 全量重拉 → 首次上传。
            storedFingerprint = "legacy"
            plog("🧪 Sync test scenario upgrade-reset: treating stored source-type fingerprint as legacy")
        }
        #endif
        let action = CloudSourceTypeCompatibilityPolicy.action(
            storedFingerprint: storedFingerprint,
            currentFingerprint: currentFingerprint
        )
        guard action == .resetAndRefetch else {
            // 只少了类型时游标照旧可用, 但要记下现在的集合: 以后把少掉的类型加回来,
            // 这台设备在这期间确实可能跳过过它们, 那时仍要重拉。
            if storedFingerprint != currentFingerprint {
                defaults.set(currentFingerprint, forKey: Self.sourceTypeFingerprintKey)
            }
            return
        }

        // 全新安装没有旧游标可丢, 本来就会从头拉取并做首次上传, 只记下指纹。
        // 真正要重置的是带着旧游标升级上来的设备(包括从备份恢复的)。
        let existingStateURLs = [stateURL, sharedStateURL].filter {
            FileManager.default.fileExists(atPath: $0.path)
        }
        guard !existingStateURLs.isEmpty else {
            defaults.set(currentFingerprint, forKey: Self.sourceTypeFingerprintKey)
            return
        }

        do {
            for url in existingStateURLs {
                try FileManager.default.removeItem(at: url)
            }
        } catch {
            plog("CloudKitSync: source compatibility reset failed: \(error.localizedDescription)")
            return
        }

        didCompleteInitialUpload = false
        defaults.set(currentFingerprint, forKey: Self.sourceTypeFingerprintKey)
        plog("CloudKitSync: supported source types changed; scheduling full refetch")
    }

    private func loadStateSerialization() -> CKSyncEngine.State.Serialization? {
        stateWriter.drain()
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: data)
    }

    /// 游标很小, 在这里编码; 写盘排进 `stateWriter`, 落在同一批 system fields 之后。
    fileprivate func saveStateSerialization(_ state: CKSyncEngine.State.Serialization) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        stateWriter.write(to: stateURL) { data }
    }

    /// Shared engine 的 state 文件单独存, 跟 private engine 的 fetch cursor 不冲突。
    private var sharedStateURL: URL {
        stateURL.deletingLastPathComponent().appendingPathComponent("cloudkit-shared-engine-state.bin")
    }

    private func loadSharedStateSerialization() -> CKSyncEngine.State.Serialization? {
        stateWriter.drain()
        guard let data = try? Data(contentsOf: sharedStateURL) else { return nil }
        return try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: data)
    }

    fileprivate func saveSharedStateSerialization(_ state: CKSyncEngine.State.Serialization) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        stateWriter.write(to: sharedStateURL) { data }
    }

    // MARK: - Record system fields cache
    //
    // Without this, every save call to CloudKit went up as a fresh insert,
    // colliding with the existing server record and triggering a
    // serverRecordChanged → re-queue → re-collide loop. Caching the encoded
    // system fields (which include the per-record changeTag) lets `makeRecord`
    // hand the engine an existing-record handle so the save is recognised as
    // an update.

    private func loadSystemFieldsCacheIfNeeded() {
        guard !systemFieldsCacheLoaded else { return }
        systemFieldsCacheLoaded = true
        stateWriter.drain()
        var table: [String: Data] = [:]
        autoreleasepool {
            if let data = try? Data(contentsOf: systemFieldsURL, options: .mappedIfSafe),
               let dict = try? PropertyListDecoder().decode([String: Data].self, from: data) {
                table = dict.mapValues { Data($0) }
                systemFieldsBaseBytes = data.count
            }
            if let journal = try? Data(contentsOf: systemFieldsJournalURL, options: .mappedIfSafe) {
                let applied = KeyedDataJournal.replay(journal, onto: &table)
                systemFieldsJournalBytes = journal.count
                plog("CloudKitSync: system fields journal replayed records=\(applied) bytes=\(journal.count)")
            }
        }
        systemFieldsCache = table
    }

    /// 这批改动追加进日志; 日志长过底本一半时再把此刻的整份字典(值类型快照)写成新
    /// 底本, 写成功才删日志, 写失败时旧底本加日志仍是完整的。编码和写盘都在
    /// `stateWriter` 的队列上, 排在随后的引擎游标之前。
    private func persistSystemFieldsCache() {
        let entry = KeyedDataJournal.Entry(
            upserts: systemFieldsPendingUpserts,
            removals: Array(systemFieldsPendingRemovals)
        )
        systemFieldsPendingUpserts = [:]
        systemFieldsPendingRemovals = []
        if !entry.isEmpty {
            systemFieldsJournalBytes += entry.upserts.reduce(0) { $0 + $1.key.utf8.count + $1.value.count }
                + entry.removals.reduce(0) { $0 + $1.utf8.count }
            stateWriter.append(to: systemFieldsJournalURL, encode: {
                try KeyedDataJournal.encodeRecord(entry)
            })
        }
        guard KeyedDataJournal.shouldCompact(
            journalBytes: systemFieldsJournalBytes,
            baseBytes: systemFieldsBaseBytes
        ) else { return }
        let snapshot = systemFieldsCache
        let entries = snapshot.count
        let journalURL = systemFieldsJournalURL
        systemFieldsBaseBytes = snapshot.reduce(0) { $0 + $1.key.utf8.count + $1.value.count }
        systemFieldsJournalBytes = 0
        stateWriter.write(to: systemFieldsURL, encode: {
            try PropertyListEncoder().encode(snapshot)
        }, written: { bytes in
            try? FileManager.default.removeItem(at: journalURL)
            plog("💾 CloudKit system fields cache written entries=\(entries) bytes=\(bytes)")
        })
    }

    private func recordSystemFieldsUpsert(_ data: Data, forKey key: String) {
        systemFieldsPendingUpserts[key] = data
        systemFieldsPendingRemovals.remove(key)
    }

    private func recordSystemFieldsRemoval(forKey key: String) {
        systemFieldsPendingUpserts.removeValue(forKey: key)
        systemFieldsPendingRemovals.insert(key)
    }

    /// 记下缓存有改动, 并安排一次合并写。CKSyncEngine 送来的整批记录由
    /// `handleEvent` 在批末显式 `flushSystemFieldsCache()`; 冲突处理这类零散
    /// 调用靠这里的短延迟合并。
    private func scheduleSystemFieldsCachePersist() {
        systemFieldsCacheNeedsPersist = true
        guard systemFieldsPersistTask == nil else { return }
        systemFieldsPersistTask = Task { [weak self] in
            try? await Task.sleep(for: Self.systemFieldsPersistDelay)
            guard !Task.isCancelled else { return }
            self?.flushSystemFieldsCache()
        }
    }

    /// 有未写盘的改动就立刻写。保存引擎游标之前必须先调它: 游标一旦越过某条
    /// 记录就不会再拉它, 那条记录的 changeTag 只能靠这份缓存留住。
    fileprivate func flushSystemFieldsCache() {
        systemFieldsPersistTask?.cancel()
        systemFieldsPersistTask = nil
        guard systemFieldsCacheNeedsPersist else { return }
        systemFieldsCacheNeedsPersist = false
        persistSystemFieldsCache()
    }

    /// 「总数 (类型=条数 …)」的紧凑摘要, 条数多的在前; 按批记日志, 不按记录。
    nonisolated static func recordTypeSummary(_ recordTypes: [String]) -> String {
        guard !recordTypes.isEmpty else { return "0" }
        let counts = Dictionary(recordTypes.map { ($0, 1) }, uniquingKeysWith: +)
        let parts = counts
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
        return "\(recordTypes.count) (\(parts.joined(separator: " ")))"
    }

    /// 一批远端事件处理完、或者引擎游标落盘之前, 把攒着的整份写一次:
    /// system fields 缓存、逐条并进来的电台清单和歌单耐久账本。
    func flushCoalescedRemoteWrites(forceLibrarySnapshot: Bool = false) {
        flushSystemFieldsCache()
        radioStationsStore.flushRemotePersist()
        library.flushRemotePlaylistDurabilityLedger()
        // 歌单曲目、智能歌单和听歌统计只在整库快照 / 统计文件里, 它们的防抖写
        // 还没到点就存游标, 进程这时被杀, 越过游标的那批记录就再也拉不回来。
        // 没有远端记录并进来时, 已武装的写照常按防抖到点再写。
        if forceLibrarySnapshot || remoteLibraryMergeAwaitingDurableWrite {
            remoteLibraryMergeAwaitingDurableWrite = false
            library.flushArmedSnapshotWriteNow()
        }
        PlayHistoryStore.shared.flushPendingSave()
        #if !os(tvOS)
        SongTagEditStore.shared.flushPendingWrite()
        #endif
    }

    /// 一个引擎事件落进本机(P3 步骤 6 CK-a)。
    ///
    /// - 曲库第一次发布之前先等它,同原来(装模型的启动等到装好,不装模型的启动等到小状态发布):收到的改动不抢在
    ///   磁盘资料库发布之前落地。
    /// - `needsSongModel` 为真(这一批此刻要整库数组才做得了,见 `receiveNeedsSongModel`;或者曲库排着
    ///   要模型的突变)时占用歌曲模型(`.cloudKitReceive`)再做,做完放手;模型放掉了就装回来,只装这一次。
    /// - 否则直接做,不占用:存游标、记 system fields、确认上传、只动小状态的记录都用不到整库数组。做的过程中曲库要是
    ///   排了要模型的突变(目录此刻答不了时会这样),返回之前占用一次等它们在装回来时做完:游标要在它们落盘之后才走。
    ///
    /// 放掉歌曲模型(和它引起的写)不会产生要占用的事件:能占用的只有带着要整库数组的记录的那几批,它们只从远端来。
    func applyingEngineEvent(needsSongModel: @MainActor () -> Bool, _ apply: @MainActor () -> Void) async {
        if !library.isUsable { await library.whenUsable() }
        guard !needsSongModel() else {
            let hold = await library.holdSongModel(.cloudKitReceive)
            defer { hold.end() }
            apply()
            return
        }
        apply()
        if library.hasQueuedMutations {
            let hold = await library.holdSongModel(.cloudKitReceive)
            hold.end()
        }
    }

    /// `.stateUpdate`:游标落盘前先把已拉到的记录落盘(游标一旦越过就不会再拉),再由 `saveCursor` 存游标。
    /// 不要整库数组;只有曲库排着要模型的突变时先占用,等它们做完再存(游标不越过没落盘的改动)。
    func receiveStateUpdate(isCurrent: @MainActor () -> Bool, saveCursor: @MainActor () -> Void) async {
        await applyingEngineEvent(needsSongModel: { self.library.hasQueuedMutations }) {
            guard isCurrent() else { return }
            guard self.retryPendingLyricCommentMerges() else { return }
            self.flushCoalescedRemoteWrites()
            saveCursor()
        }
    }

    /// 一批收到的记录落地要什么(P3 步骤 6 CK-b)。落地之前由 `receiveNeedsSongModel` 判占不占用模型。
    @MainActor
    struct ReceivePlan {
        /// 有只能拿整库数组做的记录:音乐源(停用集合、整源的歌、扫描)、(S7c 之前还有:有待传、要合并本机那份的歌单与播放记录)、
        /// 不认识的类型。
        var needsSongModel = false
        /// 有落进曲库小状态的记录(智能歌单、评分评论、歌单与它的成员、封面覆盖、播放记录):模型不在内存里时
        /// 小状态要当场落得了盘(排了队的落地拿不到「本机胜出、要传回去」的答案)。
        var writesSmallState = false
        /// 有要按 id 读歌的记录(手改标签、它的封面、动态封面认歌在不在跨设备的源上):模型不在内存里时目录要答得了。
        var readsSongsByID = false
        /// 别的设备的歌单成员、播放记录带来的身份。
        var identities: [SongIdentity] = []
        /// 音乐源的记录与远端删掉的源:套进来会改源表(停用集合、整源的歌、扫描跟着动)时才要模型,落地之前
        /// 当场判(`musicSourceRecordChangesSources`)。本机推上去又拉回来的同一份不改。
        var sourceRecords: [CKRecord] = []
        var removedSourceIDs: [String] = []
        /// 模型不在内存里时事先从曲库目录读好的身份候选。
        var resolution: MusicLibrary.CatalogIdentityResolution?

        /// 一条拉到的记录(`pendingSave`:本机这条还有待传,要与本机那份合并)。
        mutating func add(fetched record: CKRecord, pendingSave: Bool, payload: () -> [SongIdentity]?) {
            switch record.recordType {
            case RecordType.smartPlaylist, RecordType.libraryReview:
                writesSmallState = true
            case RecordType.cloudAccount, RecordType.libraryFavorite, RecordType.radioStation,
                 RecordType.scraperConfig, RecordType.listeningStats:
                break
            case RecordType.songTagEdit, RecordType.songTagEditCover:
                readsSongsByID = true
            case RecordType.playlist:
                let id = record.recordID.recordName.hasPrefix(RecordType.playlist + "/")
                    ? String(record.recordID.recordName.dropFirst(RecordType.playlist.count + 1)) : ""
                if MotionCoverCloudRecordID.isMotionCover(id) || CloudKitSyncService.songCoverAssetContentID(id) != nil {
                    readsSongsByID = true
                } else if LibraryArtworkOwner.fromCloudRecordID(id) != nil {
                    writesSmallState = true
                } else {
                    // S7c: 有待传的(与本机那份合并,`mergeRemotePlaylist`)也只动小状态,合并要的身份由 `payload` 一并给出。
                    writesSmallState = true
                    identities += payload() ?? []
                }
            case RecordType.playbackHistory:
                // S7c: 同上(`mergeRemotePlaybackHistory`)。
                writesSmallState = true
                identities += payload() ?? []
            case RecordType.musicSource:
                sourceRecords.append(record)
            default:
                needsSongModel = true
            }
        }

        /// 一条远端删掉的记录。
        mutating func add(deletionOf recordType: String, id: String?) {
            switch recordType {
            case RecordType.playlist:
                let id = id ?? ""
                if MotionCoverCloudRecordID.isMotionCover(id) {
                    readsSongsByID = true
                } else if CloudKitSyncService.songCoverAssetContentID(id) == nil {
                    writesSmallState = true
                }
            case RecordType.smartPlaylist, RecordType.playbackHistory:
                writesSmallState = true
            case RecordType.musicSource:
                if let id { removedSourceIDs.append(id) }
            case RecordType.libraryReview, RecordType.cloudAccount, RecordType.libraryFavorite, RecordType.radioStation,
                 RecordType.scraperConfig, RecordType.listeningStats, RecordType.songTagEdit, RecordType.songTagEditCover:
                break
            default:
                needsSongModel = true
            }
        }

        /// 一条保存失败的记录(冲突时拿服务器那份合并)。
        mutating func add(failedSaveOf recordType: String) {
            switch recordType {
            case RecordType.smartPlaylist, RecordType.libraryReview:
                writesSmallState = true
            case RecordType.cloudAccount, RecordType.libraryFavorite, RecordType.radioStation,
                 RecordType.scraperConfig, RecordType.listeningStats:
                break
            case RecordType.songTagEdit, RecordType.songTagEditCover:
                readsSongsByID = true
            default:
                needsSongModel = true
            }
        }
    }

    /// `.fetchedRecordZoneChanges`:排好计划,在一轮主线程里落地整批(占不占用模型见 `receiveNeedsSongModel`)。
    func receiveFetchedChanges(
        _ prepared: [(CKRecord, [PlayHistoryStore.Entry]?)],
        deletions: [(recordType: String, recordID: CKRecord.ID)],
        syncEngine: CKSyncEngine
    ) async {
        func pendingSaveKeys() -> Set<String> {
            Set(syncEngine.state.pendingRecordZoneChanges.compactMap { change -> String? in
                guard case .saveRecord(let recordID) = change else { return nil }
                return Self.systemFieldsKey(for: recordID)
            })
        }
        let pendingSaves = pendingSaveKeys()
        let plan = await receivePlan(fetched: prepared.map(\.0), deletions: deletions, pendingSaveKeys: pendingSaves)
        // 计划是按那一刻的待传排的:等候选的那会儿本机又有记录排进待传(要合并本机那份),就占用模型走原来那条路。
        func pendingSavesChanged() -> Bool {
            let now = pendingSaveKeys()
            return prepared.contains { record, _ in
                let key = Self.systemFieldsKey(for: record.recordID)
                return now.contains(key) != pendingSaves.contains(key)
            }
        }
        // Apply the batch in one actor turn. Yielding once per record let
        // observers rebuild the entire TV catalogue between every row.
        await applyingEngineEvent(needsSongModel: {
            self.receiveNeedsSongModel(plan) || self.library.hasQueuedMutations || pendingSavesChanged()
        }) {
            guard self.engineIsCurrent(syncEngine) else { return }
            self.library.resolvingRemoteIdentities(plan.resolution) {
                for (record, entries) in prepared {
                    self.applyFetchedRecord(record, decodedListeningStats: entries, syncEngine: syncEngine)
                }
                for deletion in deletions {
                    self.applyRemoteDeletion(
                        recordID: deletion.recordID,
                        recordType: deletion.recordType,
                        allowLocalRestore: false
                    )
                }
            }
            self.flushCoalescedRemoteWrites()
        }
    }

    /// 一批拉到的记录的落地计划:分好类,有别的设备的身份要认、模型又不在内存里时,先在主线程外从曲库目录读好候选。
    /// `pendingSaveKeys`:本机还有待传的记录(`systemFieldsKey`),拉到的那份要与本机合并。
    func receivePlan(
        fetched records: [CKRecord], deletions: [(recordType: String, recordID: CKRecord.ID)],
        pendingSaveKeys: Set<String>
    ) async -> ReceivePlan {
        var plan = ReceivePlan()
        for record in records {
            let pendingSave = pendingSaveKeys.contains(Self.systemFieldsKey(for: record.recordID))
            plan.add(fetched: record, pendingSave: pendingSave) {
                pendingSave ? conflictMergeIdentities(record) : record.recordType == RecordType.playbackHistory
                    ? decodeIdentities(record[Self.songIdentitiesField] as? Data)
                    : decodePlaylistPayload(record).flatMap {
                        MirrorPlaylistIdentity.isMirrorPlaylist($0.playlist.id) ? nil : $0.identities
                    }
            }
        }
        for deletion in deletions {
            plan.add(deletionOf: deletion.recordType, id: parseLocalID(from: deletion.recordID, recordType: deletion.recordType))
        }
        guard !plan.needsSongModel, !plan.identities.isEmpty else { return plan }
        if !library.isUsable { await library.whenUsable() }
        if !library.isReady {
            plan.resolution = await library.prepareCatalogIdentityResolution(for: plan.identities)
        }
        return plan
    }

    /// 紧接着落地之前(同一轮主线程里):这一批要不要占用模型。模型在内存里时只有只能拿整库数组做的那几类要;
    /// 不在时,小状态、按 id 读、身份候选三样里这一批用到的都要此刻答得了 —— 答得了时落地的与模型在内存里时相同。
    func receiveNeedsSongModel(_ plan: ReceivePlan) -> Bool {
        if plan.needsSongModel { return true }
        if library.isReady { return false }
        if plan.sourceRecords.contains(where: musicSourceRecordChangesSources)
            || plan.removedSourceIDs.contains(where: musicSourceRemovalChangesSources) { return true }
        if plan.readsSongsByID, !library.canAnswerSongLookups { return true }
        if plan.writesSmallState, !library.appliesSmallStateWithoutTheModel { return true }
        if !plan.identities.isEmpty {
            guard let resolution = plan.resolution, library.readyToResolveRemoteIdentities(resolution) else { return true }
        }
        return false
    }

    /// 这条拉到的音乐源记录落地会不会改源表(于是动到曲库):与落地那条路同样的几道关 —— 解不出、类型不能同步
    /// (撤掉待传)、本机的删除墓碑要盖回去(重传墓碑)、源通道关着 —— 都不改;过了这几道,由
    /// `SourcesStore.remoteUpsertWouldChangeSources` 照 `upsertFromRemote` 逐支判。有待传时远端那份未必胜出,
    /// 按胜出算(多占用一次,不会少)。
    func musicSourceRecordChangesSources(_ record: CKRecord) -> Bool {
        guard var source = decodedSource(from: record), MusicSourceCloudSyncPolicy.isEligible(source) else { return false }
        if CloudSyncChannel.isEnabled(.sources), shouldReassertSourceTombstone(for: record) { return false }
        guard CloudSyncChannel.isEnabled(.sources) else { return false }
        source.deviceId = nil
        return sourcesStore.remoteUpsertWouldChangeSources(source)
    }

    /// 远端删掉的这个源在本机落地会不会改源表:与 `applyRemoteDeletion` 同样的几道关,过了才看本机有没有这一行。
    func musicSourceRemovalChangesSources(_ id: String) -> Bool {
        guard CloudSyncChannel.isEnabled(.sources) else { return false }
        if let source = sourcesStore.source(id: id) ?? sourcesStore.sourceDeletionRecord(id: id)?.tombstone,
           !MusicSourceCloudSyncPolicy.isEligible(source) {
            return false
        }
        guard sourcesStore.syncsViaICloud(id) else { return false }
        return sourcesStore.remoteRemovalWouldChangeSources(id: id)
    }

    private func engineIsCurrent(_ syncEngine: CKSyncEngine) -> Bool {
        syncEngine === engine || syncEngine === sharedEngine
    }

    /// systemFieldsCache 的 key。必须带上 ownerName + zoneName: 同一条 record 在
    /// 启用/关闭家庭共享时会在 PrimuseSync ↔ PrimuseFamily 之间迁移, 只用
    /// recordName 做 key 会让两个 zone 的同 id 记录共用一个 etag 槽。
    private nonisolated static func systemFieldsKey(for recordID: CKRecord.ID) -> String {
        "\(recordID.zoneID.ownerName)|\(recordID.zoneID.zoneName)|\(recordID.recordName)"
    }

    private nonisolated static func legacySystemFieldsKeys(for recordID: CKRecord.ID) -> [String] {
        [
            "\(recordID.zoneID.zoneName)/\(recordID.recordName)",
            recordID.recordName
        ]
    }

    /// 把 `record` 的 system fields(含 changeTag/etag)序列化下来,以便下次
    /// 重建 CKRecord 时复用。CKSyncEngine 必须看到带 changeTag 的 record 才会
    /// 把 saveRecord 翻译成 update,否则 server 直接拒。
    fileprivate func storeSystemFields(_ record: CKRecord) {
        loadSystemFieldsCacheIfNeeded()
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        let data = coder.encodedData
        let key = Self.systemFieldsKey(for: record.recordID)
        var removedLegacy = false
        for legacyKey in Self.legacySystemFieldsKeys(for: record.recordID) {
            guard systemFieldsCache.removeValue(forKey: legacyKey) != nil else { continue }
            recordSystemFieldsRemoval(forKey: legacyKey)
            removedLegacy = true
        }
        if systemFieldsCache[key] != data || removedLegacy {
            systemFieldsCache[key] = data
            recordSystemFieldsUpsert(data, forKey: key)
            scheduleSystemFieldsCachePersist()
        }
    }

    fileprivate func removeSystemFields(for recordID: CKRecord.ID) {
        loadSystemFieldsCacheIfNeeded()
        var removed = false
        for key in [Self.systemFieldsKey(for: recordID)] + Self.legacySystemFieldsKeys(for: recordID) {
            guard systemFieldsCache.removeValue(forKey: key) != nil else { continue }
            recordSystemFieldsRemoval(forKey: key)
            removed = true
        }
        if removed {
            scheduleSystemFieldsCachePersist()
        }
    }

    private func clearSystemFieldsCache() {
        pendingLyricCommentMerges.removeAll()
        // 服务器那边的状态不再可信(退出登录/换账号/zone 被删), 墓碑确认记录一并作废,
        // 下次启动全部补传。
        acknowledgedSourceTombstones = [:]
        // 待写的旧内容作废: 清空的语义是文件也一起消失, 不能被延迟写回来。
        systemFieldsPersistTask?.cancel()
        systemFieldsPersistTask = nil
        systemFieldsCacheNeedsPersist = false
        systemFieldsPendingUpserts = [:]
        systemFieldsPendingRemovals = []
        systemFieldsBaseBytes = 0
        systemFieldsJournalBytes = 0
        systemFieldsCache.removeAll()
        systemFieldsCacheLoaded = true
        systemFieldsCacheGeneration &+= 1
        stateWriter.removeItem(at: systemFieldsURL)
        stateWriter.removeItem(at: systemFieldsJournalURL)
    }

    private func cachedRecord(for recordID: CKRecord.ID) -> CKRecord? {
        loadSystemFieldsCacheIfNeeded()
        let keys = [Self.systemFieldsKey(for: recordID)] + Self.legacySystemFieldsKeys(for: recordID)
        for key in keys {
            guard let data = systemFieldsCache[key],
                  let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: data) else {
                continue
            }
            // A corrupted/stale CloudKit system-fields archive must be a cache
            // miss, not an uncaught Objective-C exception. The default policy
            // is `.raiseException`, which bypasses Swift's `try?`/`do-catch`.
            unarchiver.decodingFailurePolicy = .setErrorAndReturn
            unarchiver.requiresSecureCoding = true
            let record = CKRecord(coder: unarchiver)
            unarchiver.finishDecoding()
            guard unarchiver.error == nil,
                  let record,
                  Self.sameRecordID(record.recordID, recordID) else {
                continue
            }
            return record
        }
        return nil
    }

    private nonisolated static func sameRecordID(_ lhs: CKRecord.ID, _ rhs: CKRecord.ID) -> Bool {
        lhs.recordName == rhs.recordName
            && lhs.zoneID.zoneName == rhs.zoneID.zoneName
            && lhs.zoneID.ownerName == rhs.zoneID.ownerName
    }

    // MARK: - Record (de)serialization

    fileprivate func populateRecord(_ record: CKRecord, recordType: String, id: String) -> Bool {
        switch recordType {
        case RecordType.playlist:
            return populatePlaylistRecord(record, playlistID: id)
        case RecordType.smartPlaylist:
            return populateSmartPlaylistRecord(record, smartPlaylistID: id)
        case RecordType.musicSource:
            return populateSourceRecord(record, sourceID: id)
        case RecordType.cloudAccount:
            return populateCloudAccountRecord(record, accountID: id)
        case RecordType.radioStation:
            return populateRadioStationRecord(record, stationID: id)
        case RecordType.scraperConfig:
            return populateScraperConfigRecord(record, configID: id)
        case RecordType.libraryFavorite:
            return populateLibraryFavoriteRecord(record, favoriteID: id)
        case RecordType.libraryReview:
            return populateLibraryReviewRecord(record, cloudKey: id)
        #if !os(tvOS)
        case RecordType.songTagEdit:
            return populateSongTagEditRecord(record, cloudKey: id)
        case RecordType.songTagEditCover:
            return populateSongTagEditCoverRecord(record, contentID: id)
        #endif
        case RecordType.playbackHistory:
            return populatePlaybackHistoryRecord(record)
        case RecordType.listeningStats:
            return populateListeningStatsRecord(record)
        default:
            return false
        }
    }

    fileprivate func applyRemoteRecord(_ record: CKRecord, decodedListeningStats: [PlayHistoryStore.Entry]? = nil) {
        #if os(tvOS)
        // 手改标签由手机的整库快照带到电视上,这两类记录电视不收,也不必记它们的 changeTag。
        if record.recordType == RecordType.songTagEdit || record.recordType == RecordType.songTagEditCover {
            return
        }
        #endif
        if record.recordType == RecordType.musicSource,
           let source = decodedSource(from: record),
           !MusicSourceCloudSyncPolicy.isEligible(source) {
            removeSystemFields(for: record.recordID)
            return
        }
        // 不论本 channel 是否启用,都先保留 system fields——禁用期间也可能后续
        // 又开启,届时如果没有 changeTag 还是会撞 "record to insert already exists"。
        storeSystemFields(record)
        if record.recordType == RecordType.radioStation {
            supersedeDeferredRadioChange(
                recordID: record.recordID,
                serverUpdatedAt: (record["updatedAt"] as? Date) ?? .distantPast
            )
        }

        if let channel = Self.channel(for: record.recordType, id: recordMetadata(for: record.recordID)?.localID),
           !CloudSyncChannel.isEnabled(channel) {
            return
        }

        isApplyingRemote = true
        defer { isApplyingRemote = false }

        switch record.recordType {
        case RecordType.playlist:
            applyPlaylistRecord(record)
        case RecordType.smartPlaylist:
            applySmartPlaylistRecord(record)
        case RecordType.musicSource:
            applySourceRecord(record)
        case RecordType.cloudAccount:
            applyCloudAccountRecord(record)
        case RecordType.radioStation:
            applyRadioStationRecord(record)
        case RecordType.scraperConfig:
            applyScraperConfigRecord(record)
        case RecordType.libraryFavorite:
            applyLibraryFavoriteRecord(record)
        case RecordType.libraryReview:
            applyLibraryReviewRecord(record)
        #if !os(tvOS)
        case RecordType.songTagEdit:
            applySongTagEditRecord(record)
        case RecordType.songTagEditCover:
            applySongTagEditCoverRecord(record)
        #endif
        case RecordType.playbackHistory:
            applyPlaybackHistoryRecord(record)
        case RecordType.listeningStats:
            applyListeningStatsRecord(record, decodedEntries: decodedListeningStats)
        default:
            break
        }
    }

    /// Apply a record delivered by a fetch without discarding an unsent local
    /// mutation for the same record. `syncNow()` intentionally fetches before
    /// sending; a plain remote apply here used to replace the local playlist,
    /// so the subsequent save contained only the remote side of a concurrent
    /// edit. Merge the set-like record types while their save is pending.
    @MainActor
    fileprivate func applyFetchedRecord(
        _ record: CKRecord,
        decodedListeningStats: [PlayHistoryStore.Entry]? = nil,
        syncEngine: CKSyncEngine
    ) {
        remoteLibraryMergeAwaitingDurableWrite = true
        if record.recordType == RecordType.playlist,
           let id = parseLocalID(from: record.recordID, recordType: RecordType.playlist),
           MotionCoverCloudRecordID.isMotionCover(id) {
            // 不走歌单那条（受歌单通道管、会当成歌单解）；Apple TV 不收，和手改标签一样连 changeTag 也不记。
            #if !os(tvOS)
            applyFetchedMotionCoverRecord(record, id: id, syncEngine: syncEngine)
            #endif
            return
        }
        if record.recordType == RecordType.musicSource,
           let source = decodedSource(from: record),
           !MusicSourceCloudSyncPolicy.isEligible(source) {
            dropPendingRecordZoneChanges(for: record.recordID, syncEngine: syncEngine)
            return
        }
        if CloudSyncChannel.isEnabled(.sources), shouldReassertSourceTombstone(for: record) {
            // Preserve the fetched change tag, then overwrite this stale active
            // payload with the durable local tombstone in the same sync cycle.
            storeSystemFields(record)
            addCoalescedRecordZoneChanges([.saveRecord(record.recordID)], to: syncEngine)
            return
        }

        let hasPendingSave = syncEngine.state.pendingRecordZoneChanges.contains { change in
            guard case .saveRecord(let recordID) = change else { return false }
            return Self.sameRecordID(recordID, record.recordID)
        }
        if hasPendingSave, record.recordType == RecordType.listeningStats {
            mergeFetchedListeningStats(record, decodedEntries: decodedListeningStats, syncEngine: syncEngine)
            return
        }
        guard hasPendingSave,
              let local = makeRecord(for: record.recordID) else {
            if record.recordType == RecordType.playlist {
                storeSystemFields(record)
                if CloudSyncChannel.isEnabled(.playlists) {
                    isApplyingRemote = true
                    let localWon = applyPlaylistRecord(record)
                    isApplyingRemote = false
                    if localWon {
                        addCoalescedRecordZoneChanges([.saveRecord(record.recordID)], to: syncEngine)
                    }
                }
                return
            }
            applyRemoteRecord(record, decodedListeningStats: decodedListeningStats)
            return
        }

        // Preserve the server change tag before the already-pending send asks
        // makeRecord(for:) to rebuild the merged payload.
        storeSystemFields(record)
        if record.recordType == RecordType.radioStation {
            supersedeDeferredRadioChange(
                recordID: record.recordID,
                serverUpdatedAt: (record["updatedAt"] as? Date) ?? .distantPast
            )
        }

        if let channel = Self.channel(for: record.recordType, id: recordMetadata(for: record.recordID)?.localID),
           !CloudSyncChannel.isEnabled(channel) {
            return
        }

        switch record.recordType {
        case RecordType.playlist:
            mergePlaylistRecord(local: local, server: record)
        case RecordType.playbackHistory:
            mergePlaybackHistoryRecord(local: local, server: record)
        case RecordType.listeningStats:
            mergeListeningStatsRecord(local: local, server: record)
        case RecordType.musicSource:
            if sourceWinner(local: local, remote: record) == .remote {
                applyRemoteRecord(record)
                syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(record.recordID)])
            }
        case RecordType.libraryReview, RecordType.songTagEdit, RecordType.songTagEditCover:
            // 逐项合并的记录：并进本机之后，待传的那份重建出来就是合并结果，照常发；
            // 与服务器上的相同时由下面撤掉。
            applyRemoteRecord(record)
        default:
            // Atomic records keep their existing last-writer-wins behavior.
            let localUpdated = (local["updatedAt"] as? Date) ?? .distantPast
            let serverUpdated = (record["updatedAt"] as? Date) ?? .distantPast
            if serverUpdated.timeIntervalSinceReferenceDate >= localUpdated.timeIntervalSinceReferenceDate {
                applyRemoteRecord(record)
                syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(record.recordID)])
            }
        }

        // 合并之后本地要推的内容若已与服务器相同(典型是源类型指纹重置后整份重排的
        // 那些), 推上去只会让其它设备把它再逐条收一遍, 撤掉。
        dropPendingSaveIfServerMatches(record, syncEngine: syncEngine)
    }

    /// 听歌统计有待传时的合并。本机那份就是 PlayHistoryStore 里的条目，不必先把整份历史编码压缩成记录
    /// 再解回来；服务端那份在跳回主线程之前已经解好。合并后与服务端逐条相同才撤掉待传，也不再为了比较
    /// 重编一遍。原来这几步（编码、两次解码、再编码）都在主线程，电视上一批就是两百多毫秒。
    private func mergeFetchedListeningStats(
        _ record: CKRecord,
        decodedEntries: [PlayHistoryStore.Entry]?,
        syncEngine: CKSyncEngine
    ) {
        storeSystemFields(record)
        guard CloudSyncChannel.isEnabled(.listeningStats) else { return }
        let serverEntries = decodedEntries ?? Self.decodeListeningStatsEntries(record) ?? []
        let serverClearedAt = Self.decodeListeningStatsClearedAt(record)
        let store = PlayHistoryStore.shared
        applyRemoteEnvelope {
            store.mergeRemoteEntries(serverEntries, remoteClearedAt: serverClearedAt)
        }
        if record["payload"] == nil,
           record["payloadGz"] != nil,
           store.clearedAt == serverClearedAt,
           store.entriesForSync == serverEntries {
            syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(record.recordID)])
            return
        }
        // 待传的那份照常发；先在后台把载荷编好，引擎来要这一批时不必在主线程现编。
        Task { [weak self] in await self?.precomputeListeningStatsPayload() }
    }

    /// 本地这条待传记录与服务器上的已逐字段相同就撤掉待传。
    private func dropPendingSaveIfServerMatches(_ server: CKRecord, syncEngine: CKSyncEngine) {
        let stillPending = syncEngine.state.pendingRecordZoneChanges.contains { change in
            guard case .saveRecord(let recordID) = change else { return false }
            return Self.sameRecordID(recordID, server.recordID)
        }
        guard stillPending, let rebuilt = makeRecord(for: server.recordID) else { return }
        let differing = Self.differingRecordKeys(rebuilt, server)
        guard differing.isEmpty else {
            // 只记字段名不记值: 下次抓日志就能看出是哪一类字段让重传撤不掉。
            plog(
                "☁️ CloudKitSync: kept pending \(server.recordType) save, "
                    + "differing keys=\(differing.sorted().joined(separator: ","))"
            )
            return
        }
        syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(server.recordID)])
    }

    /// 本地记录与服务器上的有哪些字段不同; 空数组就是相同。
    /// 只比本地会写入或清空的字段, 忽略每次构造都会刷新的 `updatedAt`;
    /// 带附件算不同(保留待传, 行为与原来一致)。JSON 数据按内容比, 不看键的顺序 ——
    /// 编码器不保证两次输出的键序一致, 逐字节比会把内容相同的记录判成不同。
    nonisolated static func differingRecordKeys(_ local: CKRecord, _ server: CKRecord) -> [String] {
        let prefix = RecordType.playlist + "/"
        if local.recordType == RecordType.playlist, local.recordID == server.recordID,
           local.recordID.recordName.hasPrefix(prefix),
           let contentID = songCoverAssetContentID(String(local.recordID.recordName.dropFirst(prefix.count))) {
            return readSongCoverAsset(local, contentID: contentID) != nil
                && readSongCoverAsset(server, contentID: contentID) != nil ? [] : [songIdentitiesAssetField]
        }
        let keys = Set(local.allKeys())
            .union(local.changedKeys())
            .subtracting(["updatedAt"])
        guard !keys.isEmpty else { return ["<no fields>"] }
        return keys.filter { key in
            !recordValuesMatch(local[key], server[key])
        }
    }

    private nonisolated static func recordValuesMatch(
        _ localValue: (any CKRecordValue)?,
        _ serverValue: (any CKRecordValue)?
    ) -> Bool {
        if localValue is CKAsset || serverValue is CKAsset { return false }
        switch (localValue, serverValue) {
        case (nil, nil):
            return true
        case let (lhs?, rhs?):
            if let lhsData = lhs as? Data, let rhsData = rhs as? Data {
                return jsonDataMatch(lhsData, rhsData)
            }
            guard let lhsObject = lhs as? NSObject, let rhsObject = rhs as? NSObject else {
                return false
            }
            return lhsObject.isEqual(rhsObject)
        default:
            return false
        }
    }

    private nonisolated static func jsonDataMatch(_ lhs: Data, _ rhs: Data) -> Bool {
        if lhs == rhs { return true }
        guard let lhsObject = try? JSONSerialization.jsonObject(with: lhs, options: [.fragmentsAllowed]) as? NSObject,
              let rhsObject = try? JSONSerialization.jsonObject(with: rhs, options: [.fragmentsAllowed]) as? NSObject else {
            return false
        }
        return lhsObject.isEqual(rhsObject)
    }

    fileprivate func applyRemoteDeletion(
        recordID: CKRecord.ID,
        recordType: String,
        allowLocalRestore: Bool = false
    ) {
        remoteLibraryMergeAwaitingDurableWrite = true
        // record 已经从 server 移除,缓存里的 changeTag 也没用了。
        removeSystemFields(for: recordID)
        if recordType == RecordType.radioStation {
            supersedeDeferredRadioChange(recordID: recordID, serverUpdatedAt: nil)
        }

        if let channel = Self.channel(for: recordType, id: parseLocalID(from: recordID, recordType: recordType)),
           !CloudSyncChannel.isEnabled(channel) {
            return
        }

        guard let id = parseLocalID(from: recordID, recordType: recordType) else { return }
        if recordType == RecordType.musicSource,
           let source = sourcesStore.source(id: id)
                ?? sourcesStore.sourceDeletionRecord(id: id)?.tombstone,
           !MusicSourceCloudSyncPolicy.isEligible(source) {
            return
        }
        // 这台设备单独关了同步的源:云端删掉记录也不动本机这行。
        if recordType == RecordType.musicSource, !sourcesStore.syncsViaICloud(id) {
            return
        }
        if recordType == RecordType.playlist, MotionCoverCloudRecordID.isMotionCover(id) {
            #if !os(tvOS)
            if applyMotionCoverDeletion(id: id), let target = engine(for: recordID.zoneID) {
                addCoalescedRecordZoneChanges([.saveRecord(recordID)], to: target)
            }
            #endif
            return
        }
        if recordType == RecordType.playlist, let contentID = Self.songCoverAssetContentID(id) {
            #if !os(tvOS)
            if SongTagEditStore.shared.remotePortableCoverDeleted(contentID: contentID),
               let target = engine(for: recordID.zoneID) {
                addCoalescedRecordZoneChanges([.saveRecord(recordID)], to: target)
            }
            #endif
            return
        }
        if recordType == RecordType.playlist,
           let owner = LibraryArtworkOwner.fromCloudRecordID(id) {
            if allowLocalRestore, library.artworkOverride(for: owner) != nil {
                if let target = engine(for: recordID.zoneID) {
                    addCoalescedRecordZoneChanges([.saveRecord(recordID)], to: target)
                }
                return
            }
            isApplyingRemote = true
            library.deleteArtworkOverrideFromRemote(owner: owner)
            isApplyingRemote = false
            return
        }
        if recordType == RecordType.playlist,
           MirrorPlaylistIdentity.isMirrorPlaylist(id) {
            return
        }

        // Only protect a local restore while resolving a save failure. A
        // fetched CloudKit deletion is authoritative remote state; treating
        // every active local row as "restored" re-pushes stale sources and
        // makes deletions appear to come back.
        if allowLocalRestore, isLocallyRestored(recordType: recordType, id: id) {
            if let target = engine(for: recordID.zoneID) {
                addCoalescedRecordZoneChanges([.saveRecord(recordID)], to: target)
            }
            return
        }

        isApplyingRemote = true
        defer { isApplyingRemote = false }

        switch recordType {
        case RecordType.playlist:
            if library.deletePlaylistFromRemote(id: id), let target = engine(for: recordID.zoneID) {
                addCoalescedRecordZoneChanges([.saveRecord(recordID)], to: target)
            }
        case RecordType.smartPlaylist:
            library.deleteSmartPlaylistFromRemote(id: id)
        case RecordType.musicSource:
            sourcesStore.removeFromRemote(id: id)
        case RecordType.cloudAccount:
            sourcesStore.removeAccountFromRemote(id: id)
        case RecordType.radioStation:
            radioStationsStore.removeFromRemote(id: id)
        case RecordType.scraperConfig:
            scraperConfigStore.deleteFromRemote(id: id)
        case RecordType.libraryFavorite:
            libraryFavoritesStore.removeRemote(id: id)
        case RecordType.libraryReview:
            // 评分清掉也是存一条墓碑，正常不会删记录；云端那条没了而本机还有，就传回去。
            if (library.libraryReviewStorageKey(forCloudRecordKey: id) != nil
                || (try? lyricLineCommentsStore.syncRecord(for: id)) != nil),
               let target = engine(for: recordID.zoneID) {
                addCoalescedRecordZoneChanges([.saveRecord(recordID)], to: target)
            }
        #if !os(tvOS)
        case RecordType.songTagEdit:
            if SongTagEditStore.shared.remoteEntryDeleted(cloudRecordKey: id),
               let target = engine(for: recordID.zoneID) {
                addCoalescedRecordZoneChanges([.saveRecord(recordID)], to: target)
            }
        case RecordType.songTagEditCover:
            // 别的设备以为没人用了删掉的,本机还有歌在用就传回去。
            if SongTagEditStore.shared.remotePortableCoverDeleted(contentID: id),
               let target = engine(for: recordID.zoneID) {
                addCoalescedRecordZoneChanges([.saveRecord(recordID)], to: target)
            }
        #endif
        case RecordType.playbackHistory:
            library.clearPlaybackHistory()
        case RecordType.listeningStats:
            PlayHistoryStore.shared.clearFromRemote()
        default:
            break
        }
    }

    /// True if the local store still holds an active (non-soft-deleted) entry
    /// for `id`. Used to ignore stale remote prunes that would otherwise wipe
    /// a recently-restored item.
    private func isLocallyRestored(recordType: String, id: String) -> Bool {
        switch recordType {
        case RecordType.playlist:
            if let owner = LibraryArtworkOwner.fromCloudRecordID(id) {
                return library.artworkOverride(for: owner) != nil
            }
            if MirrorPlaylistIdentity.isMirrorPlaylist(id) { return false }
            return library.allPlaylists.first(where: { $0.id == id }).map { !$0.isDeleted } ?? false
        case RecordType.smartPlaylist:
            return library.allSmartPlaylists.first(where: { $0.id == id }).map { !$0.isDeleted } ?? false
        case RecordType.musicSource:
            return sourcesStore.allSources.first(where: { $0.id == id }).map { !$0.isDeleted } ?? false
        case RecordType.cloudAccount:
            return sourcesStore.allAccounts.first(where: { $0.id == id }).map { !$0.isDeleted } ?? false
        case RecordType.radioStation:
            return radioStationsStore.allStations.first(where: { $0.id == id }).map { !$0.isDeleted } ?? false
        case RecordType.scraperConfig:
            return scraperConfigStore.allConfigsIncludingDeleted
                .first(where: { $0.id == id })
                .map { $0.isDeleted != true } ?? false
        case RecordType.libraryFavorite:
            return libraryFavoritesStore.entry(id: id)?.isActive ?? false
        default:
            return false
        }
    }

    private func parseLocalID(from recordID: CKRecord.ID, recordType: String) -> String? {
        let prefix = "\(recordType)/"
        guard recordID.recordName.hasPrefix(prefix) else { return nil }
        return String(recordID.recordName.dropFirst(prefix.count))
    }

    // MARK: - Playlist mapping

    private func populatePlaylistRecord(_ record: CKRecord, playlistID: String) -> Bool {
        if MotionCoverCloudRecordID.isMotionCover(playlistID) {
            #if os(tvOS)
            return false
            #else
            return populateMotionCoverRecord(record, id: playlistID)
            #endif
        }
        if let contentID = Self.songCoverAssetContentID(playlistID) {
            #if !os(tvOS)
            let store = SongTagEditStore.shared
            guard store.songIDs(usingPortableCover: contentID).contains(where: { songTagEditIsSyncable(songID: $0) }),
                  let data = store.portableCoverData(contentID: contentID) else { return false }
            return Self.writeSongCoverAsset(data, contentID: contentID, to: record,
                assetDirectory: MetadataAssetStore.shared.customArtworkDirectoryURL)
            #else
            return false
            #endif
        }
        if let owner = LibraryArtworkOwner.fromCloudRecordID(playlistID) {
            return populateArtworkOverrideRecord(record, owner: owner)
        }
        guard !MirrorPlaylistIdentity.isMirrorPlaylist(playlistID) else { return false }
        guard let playlist = library.playlist(id: playlistID) else { return false }
        record["name"] = playlist.name
        record["createdAt"] = playlist.createdAt
        record["updatedAt"] = playlist.updatedAt
        if let cover = playlist.coverArtPath { record["coverArtPath"] = cover }
        let songIDs = library.rawSongIDs(forPlaylist: playlistID)
        record["songIDs"] = songIDs
        // Stable cross-device identities — receivers fall back through
        // (cloudAccountID, filePath) and fuzzy match when the originating
        // Song.id doesn't line up with the local mount's hash.
        let identities = PlaylistMemberOrderPolicy.syncIdentities(
            makeIdentities(forSongIDs: songIDs),
            pending: library.pendingSongIdentities(forPlaylist: playlistID)
        )
        if let data = try? JSONEncoder().encode(
            PlaylistCloudSyncEnvelope(playlist: playlist, songIdentities: identities)
        ) {
            if data.count > Self.playlistEnvelopeInlineLimit {
                // 两千首以上的歌单, 身份信封本身就超过一条记录 1MB 的字段上限,
                // 以前这条记录永远保存不了。超额的信封改走附件; 旧版本读不到
                // 附件时仍有 songIDs 可用。
                guard let assetURL = stagePlaylistEnvelopeAsset(data, playlistID: playlistID) else {
                    return false
                }
                record[Self.songIdentitiesField] = nil
                record[Self.songIdentitiesAssetField] = CKAsset(fileURL: assetURL)
            } else {
                record[Self.songIdentitiesField] = data
                record[Self.songIdentitiesAssetField] = nil
            }
        }
        return true
    }

    /// 附件文件要活到引擎真正上传完为止, 所以按歌单 id 放在固定路径、每次构建
    /// 记录时整份覆盖, 不用临时目录。
    private func stagePlaylistEnvelopeAsset(_ data: Data, playlistID: String) -> URL? {
        let directory = stateURL.deletingLastPathComponent()
            .appendingPathComponent("cloudkit-playlist-envelopes", isDirectory: true)
        let fileName = playlistID.replacingOccurrences(of: "/", with: "_") + ".json"
        let url = directory.appendingPathComponent(fileName, isDirectory: false)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            plog("CloudKitSync: staging playlist envelope asset failed id=\(playlistID.prefix(8))…: \(error.localizedDescription)")
            return nil
        }
    }

    @discardableResult
    private func applyPlaylistRecord(_ record: CKRecord) -> Bool {
        if let id = parseLocalID(from: record.recordID, recordType: RecordType.playlist),
           MotionCoverCloudRecordID.isMotionCover(id) {
            #if os(tvOS)
            return false
            #else
            return applyMotionCoverRecord(record, id: id)
            #endif
        }
        if let id = parseLocalID(from: record.recordID, recordType: RecordType.playlist),
           let contentID = Self.songCoverAssetContentID(id) {
            #if !os(tvOS)
            if let data = Self.readSongCoverAsset(record, contentID: contentID) {
                SongTagEditStore.shared.applyRemotePortableCover(contentID: contentID, data: data)
            }
            #endif
            return false
        }
        if let id = parseLocalID(from: record.recordID, recordType: RecordType.playlist),
           let owner = LibraryArtworkOwner.fromCloudRecordID(id) {
            return applyArtworkOverrideRecord(record, owner: owner)
        }
        guard let payload = decodePlaylistPayload(record) else { return false }
        let id = payload.playlist.id
        guard !MirrorPlaylistIdentity.isMirrorPlaylist(id) else { return false }
        let songIDs = (record["songIDs"] as? [String]) ?? []
        // Hand the raw payload to the library; it owns the 3-tier resolver
        // and stashes anything that doesn't match yet as pending so a later
        // scan can fill it in.
        return library.applyRemotePlaylist(
            payload.playlist,
            songIDs: songIDs,
            identities: payload.identities
        )
    }

    nonisolated static func writeSongCoverAsset(
        _ data: Data, contentID: String, to record: CKRecord, assetDirectory: URL
    ) -> Bool {
        guard LibraryArtworkContentIDPolicy.isValid(contentID),
              LibraryArtworkImageProcessor.isValidStoredArtwork(data),
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == contentID else { return false }
        let url = assetDirectory.appendingPathComponent("\(contentID).jpg")
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        record[songIdentitiesAssetField] = CKAsset(fileURL: url)
        return true
    }

    nonisolated static func readSongCoverAsset(_ record: CKRecord, contentID: String) -> Data? {
        guard LibraryArtworkContentIDPolicy.isValid(contentID),
              let url = (record[songIdentitiesAssetField] as? CKAsset)?.fileURL,
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= LibraryArtworkContentIDPolicy.maximumAnimatedArtworkBytes,
              let data = try? Data(contentsOf: url),
              LibraryArtworkImageProcessor.isValidStoredArtwork(data),
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == contentID else { return nil }
        return data
    }

    private func populateArtworkOverrideRecord(
        _ record: CKRecord,
        owner: LibraryArtworkOwner
    ) -> Bool {
        guard let value = library.artworkOverride(for: owner),
              value.cloudRecordID == owner.cloudRecordID else { return false }

        let uploadedData: Data?
        if value.mode == .uploaded {
            guard let contentID = value.uploadedContentID,
                  LibraryArtworkContentIDPolicy.isValid(contentID),
                  let data = MetadataAssetStore.shared.customArtworkData(contentID: contentID) else {
                // Never replace a valid remote upload with a metadata-only
                // value after local storage loss.
                return false
            }
            uploadedData = data
        } else {
            uploadedData = nil
        }

        let envelope = LibraryArtworkCloudEnvelope(
            override: value,
            uploadedArtworkData: uploadedData
        )
        guard Self.writeArtworkOverrideEnvelope(envelope, to: record, assetURL: {
            _ in
            guard let contentID = value.uploadedContentID else { return nil }
            // Content-addressed files are immutable while CloudKit uploads them.
            return MetadataAssetStore.shared.customArtworkDirectoryURL.appendingPathComponent("\(contentID).jpg")
        }) else { return false }
        record["name"] = owner.id
        record["createdAt"] = value.updatedAt
        record["updatedAt"] = value.updatedAt
        record["songIDs"] = [] as [String]
        if let contentID = value.uploadedContentID {
            record["coverArtPath"] = contentID
        } else {
            record["coverArtPath"] = nil
        }
        return true
    }

    nonisolated static func writeArtworkOverrideEnvelope(
        _ envelope: LibraryArtworkCloudEnvelope,
        to record: CKRecord,
        assetURL: (Data) -> URL?
    ) -> Bool {
        var inlineEnvelope = envelope
        if let artwork = envelope.uploadedArtworkData,
           artwork.count > LibraryArtworkContentIDPolicy.maximumSyncedArtworkBytes {
            guard artwork.count <= LibraryArtworkContentIDPolicy.maximumAnimatedArtworkBytes,
                  let url = assetURL(artwork) else { return false }
            inlineEnvelope.uploadedArtworkData = nil
            guard let data = try? JSONEncoder().encode(inlineEnvelope) else { return false }
            record[songIdentitiesField] = data
            record[songIdentitiesAssetField] = CKAsset(fileURL: url)
        } else {
            guard let data = try? JSONEncoder().encode(inlineEnvelope) else { return false }
            record[songIdentitiesField] = data
            record[songIdentitiesAssetField] = nil
        }
        return true
    }

    nonisolated static func readArtworkOverrideEnvelope(_ record: CKRecord) -> LibraryArtworkCloudEnvelope? {
        let data: Data?
        if let inline = record[songIdentitiesField] as? Data {
            guard inline.count <= LibraryArtworkContentIDPolicy.maximumArtworkEnvelopeBytes,
                  var envelope = try? JSONDecoder().decode(LibraryArtworkCloudEnvelope.self, from: inline) else { return nil }
            if envelope.override.mode == .uploaded, envelope.uploadedArtworkData == nil,
               let asset = record[songIdentitiesAssetField] as? CKAsset {
                guard let url = asset.fileURL,
                      let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                      size <= LibraryArtworkContentIDPolicy.maximumAnimatedArtworkBytes,
                      let artwork = try? Data(contentsOf: url) else { return nil }
                envelope.uploadedArtworkData = artwork
            }
            return envelope
        } else if let url = (record[songIdentitiesAssetField] as? CKAsset)?.fileURL,
                  let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size <= LibraryArtworkContentIDPolicy.maximumArtworkEnvelopeBytes {
            data = try? Data(contentsOf: url)
        } else {
            return nil
        }
        guard let data, data.count <= LibraryArtworkContentIDPolicy.maximumArtworkEnvelopeBytes else { return nil }
        return try? JSONDecoder().decode(LibraryArtworkCloudEnvelope.self, from: data)
    }

    private func decodeArtworkOverrideEnvelope(
        _ record: CKRecord,
        owner: LibraryArtworkOwner
    ) -> LibraryArtworkCloudEnvelope? {
        guard let envelope = Self.readArtworkOverrideEnvelope(record),
              envelope.schemaVersion == LibraryArtworkCloudEnvelope.currentSchemaVersion,
              envelope.override.owner == owner,
              envelope.override.cloudRecordID == owner.cloudRecordID else {
            return nil
        }
        switch envelope.override.mode {
        case .automatic:
            return envelope
        case .selectedSong:
            return envelope.override.selectedSongIdentity == nil ? nil : envelope
        case .uploaded:
            guard let contentID = envelope.override.uploadedContentID,
                  LibraryArtworkContentIDPolicy.isValid(contentID) else { return nil }
            if let uploadedData = envelope.uploadedArtworkData,
               !LibraryArtworkImageProcessor.isValidStoredArtwork(uploadedData) {
                return nil
            }
            return envelope
        }
    }

    private func installArtworkAssetIfNeeded(
        from envelope: LibraryArtworkCloudEnvelope
    ) -> Bool {
        guard envelope.override.mode == .uploaded else { return true }
        guard let contentID = envelope.override.uploadedContentID else { return false }
        if MetadataAssetStore.shared.hasCustomArtwork(contentID: contentID) {
            return true
        }
        guard let data = envelope.uploadedArtworkData else { return false }
        return MetadataAssetStore.shared.storeCustomArtworkSync(
            data,
            expectedContentID: contentID
        ) != nil
    }

    @discardableResult
    private func applyArtworkOverrideRecord(
        _ record: CKRecord,
        owner: LibraryArtworkOwner
    ) -> Bool {
        guard let envelope = decodeArtworkOverrideEnvelope(record, owner: owner) else {
            return library.artworkOverride(for: owner) != nil
        }
        if let local = library.artworkOverride(for: owner) {
            let outcome = LibraryArtworkOverrideReconciliationPolicy.outcome(
                local: local,
                remote: envelope.override
            )
            if outcome != .remoteWins {
                // A metadata snapshot can arrive before CloudKit's image bytes.
                // Equal uploaded values still get a chance to repair the missing
                // local asset even though the local logical value wins the tie.
                if local.mode == .uploaded,
                   local.uploadedContentID == envelope.override.uploadedContentID {
                    _ = installArtworkAssetIfNeeded(from: envelope)
                }
                // 完全相等时不能请求回推: 两台设备都会这么判, 于是同一条记录
                // 被无休止地互相保存。只有本地确实更新才让冲突路径重申它。
                return outcome == .localWins
            }
        }
        guard installArtworkAssetIfNeeded(from: envelope) else {
            return library.artworkOverride(for: owner) != nil
        }
        return library.applyRemoteArtworkOverride(envelope.override)
    }

    func decodePlaylistPayload(
        _ record: CKRecord
    ) -> (playlist: Playlist, identities: [SongIdentity]?)? {
        guard let id = parseLocalID(from: record.recordID, recordType: RecordType.playlist),
              Self.songCoverAssetContentID(id) == nil,
              !MotionCoverCloudRecordID.isMotionCover(id) else {
            return nil
        }
        // 超大歌单的信封在附件里; 引擎在回调前已把附件下载到本地临时文件。
        let envelopeData = (record[Self.songIdentitiesField] as? Data)
            ?? (record[Self.songIdentitiesAssetField] as? CKAsset)?.fileURL.flatMap { try? Data(contentsOf: $0) }
        if let data = envelopeData,
           let envelope = try? JSONDecoder().decode(PlaylistCloudSyncEnvelope.self, from: data),
           envelope.playlist.id == id {
            return (envelope.playlist, envelope.songIdentities)
        }
        guard let name = record["name"] as? String,
              let createdAt = record["createdAt"] as? Date,
              let updatedAt = record["updatedAt"] as? Date else { return nil }
        return (
            Playlist(
                id: id,
                name: name,
                createdAt: createdAt,
                updatedAt: record.modificationDate ?? updatedAt,
                coverArtPath: record["coverArtPath"] as? String
            ),
            decodeIdentities(record[Self.songIdentitiesField] as? Data)
        )
    }

    // MARK: - Smart playlist mapping
    //
    // 整份 SmartPlaylist 编码成 JSON 塞进单个 `payload` 字段。规则型只存定义；
    // AI 型还会保存可跨设备解析的 SongIdentity，由 MusicLibrary 在展示时解析。
    // 不同设备的 PlayHistoryStore 不同步，同一份规则可能得到不同结果，这是设计选择。

    private func populateSmartPlaylistRecord(_ record: CKRecord, smartPlaylistID id: String) -> Bool {
        guard let smart = library.allSmartPlaylists.first(where: { $0.id == id }) else { return false }
        do {
            let data = try JSONEncoder().encode(smart)
            record["payload"] = data
            record["updatedAt"] = smart.updatedAt
            return true
        } catch {
            plog("CloudKitSync: encode smartPlaylist failed: \(error.localizedDescription)")
            return false
        }
    }

    private func applySmartPlaylistRecord(_ record: CKRecord) {
        guard let data = record["payload"] as? Data,
              let smart = try? JSONDecoder().decode(SmartPlaylist.self, from: data) else { return }
        // 本机那份更新时不让远端旧副本盖掉, 并把本机这份再推一次(与歌单一致)。
        if library.applyRemoteSmartPlaylist(smart), let target = engine(for: record.recordID.zoneID) {
            addCoalescedRecordZoneChanges([.saveRecord(record.recordID)], to: target)
        }
    }

    // MARK: - Music source mapping

    private func populateSourceRecord(_ record: CKRecord, sourceID: String) -> Bool {
        let storedSource = sourcesStore.allSources.first(where: { $0.id == sourceID })
        let ledgerTombstone = sourcesStore.sourceDeletionRecord(id: sourceID)?.tombstone
        let source = if storedSource?.isDeleted != false, let ledgerTombstone {
            ledgerTombstone
        } else {
            storedSource
        }
        guard let source,
              sourcesStore.isCloudSyncEligible(source) else { return false }
        do {
            // 启用状态写同步配置里的那份:这台设备的启用选择不出设备,还认这个字段的
            // 旧版本也就不会被它带着改。
            let data = try JSONEncoder().encode(SyncableSource(source: sourcesStore.cloudPayload(for: source)))
            record["payload"] = data
            record["updatedAt"] = source.modifiedAt
            return true
        } catch {
            plog("CloudKitSync: encode source failed: \(error.localizedDescription)")
            return false
        }
    }

    private func applySourceRecord(_ record: CKRecord) {
        guard var source = decodedSource(from: record),
              MusicSourceCloudSyncPolicy.isEligible(source) else { return }
        // Older records may still contain a Synology trusted-device token.
        // Never import it onto a different physical device.
        source.deviceId = nil
        sourcesStore.upsertFromRemote(source)
    }

    private func decodedSource(from record: CKRecord) -> MusicSource? {
        guard let data = record["payload"] as? Data,
              let syncable = try? JSONDecoder().decode(SyncableSource.self, from: data) else {
            return nil
        }
        return syncable.source
    }

    private func shouldReassertSourceTombstone(for record: CKRecord) -> Bool {
        guard record.recordType == RecordType.musicSource,
              let source = decodedSource(from: record),
              sourcesStore.isCloudSyncEligible(source),
              !source.isDeleted,
              let deletion = sourcesStore.sourceDeletionRecord(id: source.id),
              deletion.tombstone != nil else { return false }
        return MusicSourceLifecyclePolicy.shouldSuppress(active: source, with: deletion)
    }

    // MARK: - Cloud account mapping

    private func populateCloudAccountRecord(_ record: CKRecord, accountID: String) -> Bool {
        guard let account = sourcesStore.allAccounts.first(where: { $0.id == accountID }),
              !account.isDeleted else { return false }
        do {
            let data = try JSONEncoder().encode(account)
            record["payload"] = data
            record["updatedAt"] = account.modifiedAt
            return true
        } catch {
            plog("CloudKitSync: encode cloudAccount failed: \(error.localizedDescription)")
            return false
        }
    }

    private func applyCloudAccountRecord(_ record: CKRecord) {
        guard let data = record["payload"] as? Data,
              let account = try? JSONDecoder().decode(CloudAccount.self, from: data) else { return }
        sourcesStore.upsertAccountFromRemote(account)
    }

    // MARK: - Internet radio mapping

    private func populateRadioStationRecord(_ record: CKRecord, stationID: String) -> Bool {
        // 墓碑(普通删除和订阅的排除标记)都以 `isDeleted = true` 的完整记录保存:
        // 带修改时间的墓碑才挡得住别的设备更早的一次保存把它复活。
        //
        // 兼容旧版本：旧版本认识 `isDeleted`。它收到墓碑时，`upsertFromRemote`
        // 对本地已有的那条会变成墓碑(隐藏)，对本地没有的直接忽略 —— 正好都是
        // 想要的结果，所以这条记录可以放心地发给所有版本。
        guard var station = radioStationsStore.allStations.first(where: { $0.id == stationID }) else {
            return false
        }
        // 最近收听时间只用于当前设备排序，不参与跨设备合并。
        station.lastPlayedAt = nil
        let logoData = station.logoData
        station.logoData = nil
        guard let data = try? JSONEncoder().encode(station) else { return false }
        record["payload"] = data
        record["logoData"] = logoData
        record["updatedAt"] = station.modifiedAt
        return true
    }

    private func applyRadioStationRecord(_ record: CKRecord) {
        guard let data = record["payload"] as? Data,
              var station = try? JSONDecoder().decode(RadioStation.self, from: data) else {
            return
        }
        if let logoData = record["logoData"] as? Data,
           logoData.count <= RadioStationValidation.maximumLogoBytes {
            station.logoData = logoData
        }
        radioStationsStore.upsertFromRemote(station)
    }

    // MARK: - Scraper config mapping

    private func populateScraperConfigRecord(_ record: CKRecord, configID: String) -> Bool {
        guard let config = scraperConfigStore.config(for: configID) else { return false }
        do {
            let data = try JSONEncoder().encode(config)
            record["payload"] = data
            record["updatedAt"] = config.modifiedAt ?? .distantPast
            return true
        } catch {
            plog("CloudKitSync: encode scraper config failed: \(error.localizedDescription)")
            return false
        }
    }

    private func applyScraperConfigRecord(_ record: CKRecord) {
        guard let data = record["payload"] as? Data,
              let config = try? JSONDecoder().decode(ScraperConfig.self, from: data) else { return }
        scraperConfigStore.applyRemoteConfig(config)
        // 已删除的配置不再往刮削来源列表里补一行: 那会把别的设备刚删掉的来源
        // 又加回来, 再经 KVS 传一圈。
        guard config.isDeleted != true else { return }
        scraperSettingsStore.ensureCustomSourcePresent(for: config)
    }

    // MARK: - Library favorite mapping

    private func populateLibraryFavoriteRecord(_ record: CKRecord, favoriteID: String) -> Bool {
        guard let entry = libraryFavoritesStore.entry(id: favoriteID) else { return false }
        do {
            record["payload"] = try JSONEncoder().encode(entry)
            record["updatedAt"] = entry.modifiedAt
            return true
        } catch {
            plog("CloudKitSync: encode library favorite failed: \(error.localizedDescription)")
            return false
        }
    }

    private func applyLibraryFavoriteRecord(_ record: CKRecord) {
        guard let data = record["payload"] as? Data,
              let entry = try? JSONDecoder().decode(LibraryFavorite.self, from: data),
              parseLocalID(from: record.recordID, recordType: RecordType.libraryFavorite) == entry.id else { return }
        libraryFavoritesStore.applyRemote(entry)
    }

    // MARK: - Library review mapping

    private func populateLibraryReviewRecord(_ record: CKRecord, cloudKey: String) -> Bool {
        if cloudKey.hasPrefix(LyricLineCommentSyncRecord.prefix) {
            // 云端版本尚未落盘时，不能用本地旧副本覆盖它。
            guard pendingLyricCommentMerges[cloudKey] == nil else { return false }
            return Self.populateLyricLineCommentRecord(record, cloudKey: cloudKey, store: lyricLineCommentsStore)
        }
        guard let storageKey = library.libraryReviewStorageKey(forCloudRecordKey: cloudKey),
              let review = library.libraryReviewForSync(storageKey: storageKey) else { return false }
        do {
            record["payload"] = try JSONEncoder().encode(review)
            record["updatedAt"] = Date(timeIntervalSince1970: max(review.ratingVersion, review.commentVersion))
            return true
        } catch {
            plog("CloudKitSync: encode library review failed: \(error.localizedDescription)")
            return false
        }
    }

    private func applyLibraryReviewRecord(_ record: CKRecord) {
        if let remote = Self.decodedLyricLineComment(record) {
            mergeLyricLineComment(remote)
            return
        }
        guard let data = record["payload"] as? Data,
              let review = try? JSONDecoder().decode(LibraryReview.self, from: data),
              let cloudKey = parseLocalID(from: record.recordID, recordType: RecordType.libraryReview),
              CloudRecordNameEncoding.recordName(for: review.subject.storageKey) == cloudKey else { return }
        // 本机那条有更新的评分或评论：合并结果传回去。
        if library.applyRemoteLibraryReview(review), let target = engine(for: record.recordID.zoneID) {
            addCoalescedRecordZoneChanges([.saveRecord(record.recordID)], to: target)
        }
    }

    // 复用已部署的个人评论 payload/updatedAt 字段；旧版本会忽略无法解码的新载荷。
    // 逐句独立记录，避免两台设备分别修改不同句子时整首互相覆盖。
    static func populateLyricLineCommentRecord(_ record: CKRecord, cloudKey: String, store: LyricLineCommentStore) -> Bool {
        guard record.recordType == RecordType.libraryReview,
              record.recordID.zoneID == Self.zoneID,
              record.recordID.recordName == "\(RecordType.libraryReview)/\(cloudKey)" else { return false }
        do {
            guard let entry = try store.syncRecord(for: cloudKey) else { return false }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            record["payload"] = try encoder.encode(entry)
            record["updatedAt"] = entry.comment.updatedAt
            return true
        } catch {
            plog("CloudKitSync: encode lyric comment failed: \(error.localizedDescription)")
            return false
        }
    }

    static func decodedLyricLineComment(_ record: CKRecord) -> LyricLineCommentSyncRecord? {
        guard record.recordType == RecordType.libraryReview, record.recordID.zoneID == Self.zoneID,
              let data = record["payload"] as? Data,
              let entry = try? JSONDecoder().decode(LyricLineCommentSyncRecord.self, from: data),
              record.recordID.recordName == "\(RecordType.libraryReview)/\(entry.id)" else { return nil }
        return entry
    }

    private func mergeLyricLineComment(_ remote: LyricLineCommentSyncRecord) {
        let candidate = pendingLyricCommentMerges[remote.id].map { previous in
            LyricLineComment.winner(previous.comment, remote.comment) == previous.comment ? previous : remote
        } ?? remote
        do {
            let needsUpload = try lyricLineCommentsStore.applyRemote(candidate)
            pendingLyricCommentMerges.removeValue(forKey: remote.id)
            if needsUpload, let target = engine(for: Self.zoneID) {
                let id = CKRecord.ID(recordName: "\(RecordType.libraryReview)/\(remote.id)", zoneID: Self.zoneID)
                addCoalescedRecordZoneChanges([.saveRecord(id)], to: target)
            }
        } catch {
            pendingLyricCommentMerges[remote.id] = candidate
            plog("CloudKitSync: persist lyric comment failed: \(error.localizedDescription)")
        }
    }

    private func retryPendingLyricCommentMerges() -> Bool {
        for record in Array(pendingLyricCommentMerges.values) { mergeLyricLineComment(record) }
        return pendingLyricCommentMerges.isEmpty
    }

    #if !os(tvOS)
    // MARK: - Song tag edit mapping

    /// 只传跨设备的音乐源上的歌:本机文件夹这类只在这台设备上的源,别的设备没有这首歌。
    /// 库里没有这首歌时照传(别的设备送来、本机还没扫到的那些要能传回去)。
    private func songTagEditIsSyncable(songID: String) -> Bool {
        guard let song = library.storedSong(id: songID) else { return true }
        guard let source = sourcesStore.source(id: song.sourceID) else { return false }
        return MusicSourceCloudSyncPolicy.isEligible(source)
    }

    private func populateSongTagEditRecord(_ record: CKRecord, cloudKey: String) -> Bool {
        guard let entry = SongTagEditStore.shared.entry(forCloudRecordKey: cloudKey),
              songTagEditIsSyncable(songID: entry.songID) else { return false }
        do {
            record["payload"] = try JSONEncoder().encode(entry)
            record["updatedAt"] = Date(
                timeIntervalSince1970: max(entry.latestModification ?? 0, entry.restoredAt ?? 0)
            )
            return true
        } catch {
            plog("CloudKitSync: encode song tag edit failed: \(error.localizedDescription)")
            return false
        }
    }

    private func applySongTagEditRecord(_ record: CKRecord) {
        guard let data = record["payload"] as? Data,
              let entry = try? JSONDecoder().decode(SongTagEdit.self, from: data),
              let cloudKey = parseLocalID(from: record.recordID, recordType: RecordType.songTagEdit),
              CloudRecordNameEncoding.recordName(for: entry.songID) == cloudKey else { return }
        if SongTagEditStore.shared.applyRemote(entry), let target = engine(for: record.recordID.zoneID) {
            addCoalescedRecordZoneChanges([.saveRecord(record.recordID)], to: target)
        }
    }

    private func populateSongTagEditCoverRecord(_ record: CKRecord, contentID: String) -> Bool {
        let store = SongTagEditStore.shared
        guard LibraryArtworkContentIDPolicy.isValid(contentID),
              store.songIDs(usingPortableCover: contentID).contains(where: { songTagEditIsSyncable(songID: $0) }),
              let data = store.portableCoverData(contentID: contentID),
              data.count <= LibraryArtworkContentIDPolicy.maximumSyncedArtworkBytes else { return false }
        record["image"] = data
        return true
    }

    private func applySongTagEditCoverRecord(_ record: CKRecord) {
        guard let contentID = parseLocalID(from: record.recordID, recordType: RecordType.songTagEditCover),
              LibraryArtworkContentIDPolicy.isValid(contentID),
              let data = record["image"] as? Data,
              data.count <= LibraryArtworkContentIDPolicy.maximumSyncedArtworkBytes else { return }
        SongTagEditStore.shared.applyRemotePortableCover(contentID: contentID, data: data)
    }
    #endif

    // MARK: - Playback history mapping

    private func populatePlaybackHistoryRecord(_ record: CKRecord) -> Bool {
        let songIDs = library.recentPlaybackSongIDsForSync
        record["songIDs"] = songIDs
        record["updatedAt"] = Date()
        if let data = encodeIdentities(makeIdentities(forSongIDs: songIDs)) {
            record[Self.songIdentitiesField] = data
        }
        return true
    }

    private func applyPlaybackHistoryRecord(_ record: CKRecord) {
        guard let songIDs = record["songIDs"] as? [String] else { return }
        let identities = decodeIdentities(record[Self.songIdentitiesField] as? Data)
        library.applyRemotePlaybackHistory(songIDs: songIDs, identities: identities)
    }

    private func populateListeningStatsRecord(_ record: CKRecord) -> Bool {
        // 最多 5000 条历史的 JSON 编码 + zlib 压缩。节流刷新会提前把这份 payload
        // 算好, 这里只在缓存跟当前 revision 对不上时才现编。名字对 Instruments
        // 稳定不要改。
        let signpost = PrimuseSignposts.hitch.beginInterval("sync.statsEncode")
        defer { PrimuseSignposts.hitch.endInterval("sync.statsEncode", signpost) }
        let revision = PlayHistoryStore.shared.revision
        let encoded: StatsPayload
        if let cache = statsPayloadCache,
           ListeningStatsPayloadCache.isUsable(cachedRevision: cache.revision, currentRevision: revision) {
            encoded = cache.payload
        } else {
            guard let fresh = Self.encodeTrimmedStatsPayload(PlayHistoryStore.shared.entriesForSync) else { return false }
            encoded = fresh
            statsPayloadCache = (revision: revision, payload: fresh)
        }
        record["payloadGz"] = encoded.payload as CKRecordValue
        // 清掉旧的未压缩字段, 避免更新既有记录时残留的超大 payload 把记录顶过 1MB。
        record["payload"] = nil
        record["entryCount"] = encoded.entryCount
        record["updatedAt"] = Date()
        // 只在真的清空过时才写这个字段: 生产环境的 schema 还没有它之前, 没清空过
        // 的用户照常同步。
        if let clearedAt = PlayHistoryStore.shared.clearedAt {
            record[Self.listeningStatsClearedAtField] = clearedAt
        }
        return true
    }

    private nonisolated static func decodeListeningStatsClearedAt(_ record: CKRecord) -> Date? {
        record[listeningStatsClearedAtField] as? Date
    }

    /// Pure: entries in, compressed payload out. Safe to run off the main actor,
    /// which is what the throttled flush does before the record is ever built.
    private nonisolated static func encodeTrimmedStatsPayload(_ entries: [PlayHistoryStore.Entry]) -> StatsPayload? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        var entries = entries
        guard var payload = encodeStatsPayload(entries, encoder: encoder) else { return nil }
        if payload.count > statsInlineLimit {
            // 几乎不可能(gzip 后远小于上限), 但仍兜底: 只保留最近条目再压。
            // entries 为最新在前, prefix 即保留最近的。
            entries = Array(entries.prefix(2000))
            guard let trimmed = encodeStatsPayload(entries, encoder: encoder),
                  trimmed.count <= statsInlineLimit else {
                plog("⚠️ Listening stats payload still over limit after trim — skipping sync")
                return nil
            }
            payload = trimmed
        }
        return StatsPayload(payload: payload, entryCount: entries.count)
    }

    private nonisolated static func encodeStatsPayload(_ entries: [PlayHistoryStore.Entry], encoder: JSONEncoder) -> Data? {
        guard let data = try? encoder.encode(entries) else { return nil }
        return try? (data as NSData).compressed(using: .zlib) as Data
    }

    private func applyListeningStatsRecord(_ record: CKRecord, decodedEntries: [PlayHistoryStore.Entry]? = nil) {
        guard let entries = decodedEntries ?? Self.decodeListeningStatsEntries(record) else { return }
        PlayHistoryStore.shared.mergeRemoteEntries(
            entries,
            remoteClearedAt: Self.decodeListeningStatsClearedAt(record)
        )
    }

    /// Pure: record in, entries out. The fetch handler runs it before it hops to
    /// the main actor; the conflict merge still calls it inline.
    private nonisolated static func decodeListeningStatsEntries(_ record: CKRecord) -> [PlayHistoryStore.Entry]? {
        // 解压 + 整表解码;冲突合并一次会调用两遍(本地 + 服务端)。
        let signpost = PrimuseSignposts.hitch.beginInterval("sync.statsDecode")
        defer { PrimuseSignposts.hitch.endInterval("sync.statsDecode", signpost) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        if let gzField = record["payloadGz"] as? Data {
            // CloudKit 返回的 Data 可能是非连续 backing, 先强制连续拷贝再解压。
            let gz = Data(gzField)
            guard let raw = try? (gz as NSData).decompressed(using: .zlib) as Data else { return nil }
            return try? decoder.decode([PlayHistoryStore.Entry].self, from: raw)
        }
        // 向后兼容旧记录的未压缩 payload。
        guard let data = record["payload"] as? Data else { return nil }
        return try? decoder.decode([PlayHistoryStore.Entry].self, from: data)
    }

    /// Build cross-device identities for a batch of locally-stored song
    /// IDs. Songs that have already been deleted locally still get a stub
    /// identity so the receiving device can attempt a fuzzy match — at
    /// worst it's dropped, which matches the receiver's reality anyway.
    private func makeIdentities(forSongIDs songIDs: [String]) -> [SongIdentity] {
        // 一批一起取(歌曲模型不在内存里时目录那一边一次查回来,不是一首一查)。调用方已经在同一轮里确认
        // 曲库装好了;万一此刻答不了,逐首问的答案与以前相同。
        // 6c: 歌曲模型不在内存里、目录也答不了时,这批身份此刻说不出来:记下来,这条记录这一轮不发
        // (留在待发里,见 `buildRecordForSending`),不发一条只带空身份的记录。
        guard let songs = library.songsForSynchronization(ids: songIDs)
                ?? (library.isReady ? songIDs.map { library.songForSynchronization(id: $0) } : nil) else {
            identityLookupWasUnanswered = true
            return []
        }
        return zip(songIDs, songs).map { id, song in
            if let song {
                return SongIdentity(
                    songID: song.id,
                    title: song.title,
                    artistName: song.artistName,
                    duration: song.duration,
                    cloudAccountID: sourcesStore.source(id: song.sourceID)?.cloudAccountID,
                    filePath: song.filePath
                )
            }
            // 置灰的占位条目带着自己的元数据走, 接收方原位保留、用自己的曲库点亮。
            if let pending = library.pendingEntry(id: id) {
                return pending.syncIdentity
            }
            return SongIdentity(
                songID: id, title: "", artistName: nil,
                duration: 0, cloudAccountID: nil, filePath: ""
            )
        }
    }

    private func encodeIdentities(_ identities: [SongIdentity]) -> Data? {
        try? JSONEncoder().encode(identities)
    }

    func decodeIdentities(_ data: Data?) -> [SongIdentity]? {
        guard let data else { return nil }
        return try? JSONDecoder().decode([SongIdentity].self, from: data)
    }
}

// MARK: - CKSyncEngineDelegate

extension CloudKitSyncService: CKSyncEngineDelegate {
    nonisolated func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        // `stop()` (sync toggled off, sign-out)只是把 engine 摘掉,CKSyncEngine
        // 内部已经在路上的回调不会跟着消失。用 engine 身份而不是取消状态来做栅栏:
        // 一个已经被摘掉的 engine 不允许再落地远端记录、也不允许改写 state 游标
        // (`handleAccountChange` 刚删掉的那份)。`.accountChange` 例外——拆除流程
        // 本身要靠它。
        let (isCurrentEngine, acceptsSystemFieldUpdates) = await MainActor.run {
            () -> (Bool, Bool) in
            let current = syncEngine === self.engine || syncEngine === self.sharedEngine
            // system fields 只是「服务器已接受的 etag」缓存,不是本地数据改写:
            // 一台被摘掉的 engine 报回来的保存结果照样要记下来,否则下次 start()
            // 第一笔 save 就撞 serverRecordChanged,走合并把用户删掉的歌单曲目
            // 从服务器副本并回来。唯一不能记的是这台 engine 退役之后缓存又被
            // 整份清空的情况(退出登录/切账号),那时旧账号的 etag 必须留在过去。
            let accepts = current
                || self.systemFieldsCacheGeneration == self.engineCacheGeneration
            return (current, accepts)
        }
        switch event {
        case .stateUpdate(let event):
            guard isCurrentEngine else { return }
            // 进入 handleEvent 时判过一次, 但跳回主 actor 之前引擎可能已被摘掉。
            await self.receiveStateUpdate(isCurrent: { self.engineIsCurrent(syncEngine) }) {
                // private engine 跟 sharedEngine state 分开存, 否则下次启动
                // 一个 engine 用错 state cursor 会重 fetch 全量。
                if syncEngine === self.sharedEngine {
                    self.saveSharedStateSerialization(event.stateSerialization)
                } else {
                    self.saveStateSerialization(event.stateSerialization)
                }
            }
        case .fetchedRecordZoneChanges(let event):
            guard isCurrentEngine else { return }
            let prepared = event.modifications.map { modification in
                let record = modification.record
                return (record, record.recordType == RecordType.listeningStats
                    ? Self.decodeListeningStatsEntries(record) : nil)
            }
            // 空的一批不占用;有记录时只在只能拿整库数组做的那几类、或者模型不在内存里而这一批此刻答不了
            // (小状态落不了盘、目录答不了、身份候选读不好)时占用(CK-b,`receiveNeedsSongModel`)。
            await self.receiveFetchedChanges(
                prepared, deletions: event.deletions.map { ($0.recordType, $0.recordID) }, syncEngine: syncEngine
            )
            if !event.modifications.isEmpty || !event.deletions.isEmpty {
                plog(
                    "☁️ CloudKitSync: fetched \(Self.recordTypeSummary(event.modifications.map(\.record.recordType))) "
                        + "deletions=\(event.deletions.count)"
                )
            }
        case .fetchedDatabaseChanges(let event):
            // Zone-level changes from another device. Most often: zone deletion
            // (user wiped CloudKit data on another device, or container reset).
            // We re-create our zone if it's gone and force a re-seed on next
            // start so the local data ends up back in CloudKit.
            guard isCurrentEngine else { return }
            // 所有者停止共享(或撤掉本机的参与资格): 共享 zone 从共享库里消失。本机
            // 退回只同步自己的私有库, 免得共享类型的记录继续往一个不存在的 zone 排队。
            await MainActor.run {
                guard let shared = Self.participantSharedZoneID,
                      event.deletions.contains(where: { $0.zoneID == shared }) else { return }
                plog("CloudKitSync: shared family zone was removed by its owner — leaving the share")
                self.isParticipantOfShare = false
                Self.participantSharedZoneID = nil
                Self.familySharingEnabled = false
                self.sharedEngine = nil
                self.stateWriter.removeItem(at: self.sharedStateURL)
            }
            for deletion in event.deletions where deletion.zoneID == Self.zoneID {
                plog("CloudKitSync: PrimuseSync zone was deleted remotely — recreating + re-seeding")
                await MainActor.run {
                    syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
                    self.clearSystemFieldsCache()
                    self.didCompleteInitialUpload = false
                }
            }
        case .sentRecordZoneChanges(let event):
            // 记 system fields、确认上传不要整库数组;只有保存失败要拿服务器副本合并、而那一类此刻答不了时才占用(S7c:歌单与播放记录的冲突合并先从目录读好身份候选)。
            let plan = await self.failedSavePlan(event.failedRecordSaves.map { (record: $0.record, error: $0.error) })
            await self.applyingEngineEvent(needsSongModel: {
                self.receiveNeedsSongModel(plan) || self.library.hasQueuedMutations
            }) {
                let current = self.engineIsCurrent(syncEngine)
                let accepts = current || self.systemFieldsCacheGeneration == self.engineCacheGeneration
                if acceptsSystemFieldUpdates, accepts {
                    for saved in event.savedRecords { self.storeSystemFields(saved) }
                    for deletedID in event.deletedRecordIDs { self.removeSystemFields(for: deletedID) }
                    self.flushSystemFieldsCache()
                }
                guard current else { return }
                for saved in event.savedRecords {
                    if let comment = Self.decodedLyricLineComment(saved) {
                        do { try self.lyricLineCommentsStore.acknowledgeUpload(comment) }
                        catch { plog("CloudKitSync: acknowledge lyric comment failed: \(error.localizedDescription)") }
                    }
                    self.acknowledgeSavedSourceTombstone(saved)
                    self.acknowledgeSavedPlaylist(saved)
                }
                for failed in event.failedRecordSaves {
                    self.library.resolvingRemoteIdentities(plan.resolution) { self.handleFailedSave(failed, syncEngine: syncEngine) }
                }
                self.flushCoalescedRemoteWrites()
            }
            if !event.savedRecords.isEmpty || !event.failedRecordSaves.isEmpty || !event.deletedRecordIDs.isEmpty {
                plog(
                    "☁️ CloudKitSync: sent saved=\(Self.recordTypeSummary(event.savedRecords.map(\.recordType))) "
                        + "deleted=\(event.deletedRecordIDs.count) failed=\(event.failedRecordSaves.count)"
                )
            }
        case .sentDatabaseChanges(let event):
            for failed in event.failedZoneSaves {
                plog("CloudKitSync: failed to save zone \(failed.zone.zoneID): \(failed.error.localizedDescription)")
            }
        case .accountChange(let change):
            await self.handleAccountChange(change)
        case .willFetchChanges, .willFetchRecordZoneChanges,
             .willSendChanges, .didFetchRecordZoneChanges,
             .didFetchChanges, .didSendChanges:
            // Lifecycle markers — useful for debugging but no action needed.
            break
        @unknown default:
            let description = String(describing: event)
            if description.contains("WillFetchRecordZoneChanges")
                || description.contains("DidFetchRecordZoneChanges") {
                break
            }
            plog("CloudKitSync: unhandled engine event \(description)")
        }
    }

    /// 服务器已确认保存过的音乐源墓碑: 源 id → 那一次删除的 deletedAt。
    private static let acknowledgedSourceTombstonesKey = "primuse.cloudSync.acknowledgedSourceTombstones"

    private var acknowledgedSourceTombstones: [String: Double] {
        get {
            (UserDefaults.standard.dictionary(forKey: Self.acknowledgedSourceTombstonesKey) as? [String: Double]) ?? [:]
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.acknowledgedSourceTombstonesKey) }
    }

    /// 本机的删除记录里, 哪些还没被服务器确认过「这一次」删除。重新删除(先恢复再删)
    /// 会换一个 deletedAt, 所以同一个 id 的新删除仍会补传。
    private func unacknowledgedSourceDeletionIDs() -> [String] {
        let acknowledged = acknowledgedSourceTombstones
        return sourcesStore.sourceDeletionRecords.compactMap { record in
            guard let confirmed = acknowledged[record.id],
                  abs(confirmed - record.deletedAt.timeIntervalSinceReferenceDate) < 1 else {
                return record.id
            }
            return nil
        }
    }

    /// 歌单记录保存成功: 服务器上的曲目表就是刚推上去的这份, 交给资料库记成
    /// 三方合并的基线。
    private func acknowledgeSavedPlaylist(_ record: CKRecord) {
        guard record.recordType == RecordType.playlist,
              let id = parseLocalID(from: record.recordID, recordType: RecordType.playlist) else { return }
        library.markPlaylistSynced(id: id, songIDs: (record["songIDs"] as? [String]) ?? [])
    }

    private func acknowledgeSavedSourceTombstone(_ record: CKRecord) {
        guard record.recordType == RecordType.musicSource,
              let source = decodedSource(from: record),
              MusicSourceCloudSyncPolicy.isEligible(source),
              source.isDeleted else { return }
        acknowledgedSourceTombstones[source.id] =
            (source.deletedAt ?? source.modifiedAt).timeIntervalSinceReferenceDate
        NotificationCenter.default.post(
            name: .primuseSourceTombstoneDidSync,
            object: nil,
            userInfo: ["id": source.id]
        )
    }

    /// 每次拉取都把视频动态封面的视频区排除在外（见 `motionCoverVideoZoneID`）。
    nonisolated func nextFetchChangesOptions(
        _ context: CKSyncEngine.FetchChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.FetchChangesOptions {
        var options = context.options
        options.scope = Self.excludingMotionCoverVideoZone(options.scope)
        return options
    }

    nonisolated func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        // 同一个身份栅栏:被摘掉的 engine 不允许再往上传任何本地记录。
        // 判定先落到局部量再 guard: `MainActor.run` 的闭包是带标签的 `body:`,
        // 只有尾随闭包写法能省掉标签, 而 guard 条件里不能直接跟尾随闭包。
        let syncEngineIsCurrent = await MainActor.run {
            syncEngine === self.engine || syncEngine === self.sharedEngine
        }
        guard syncEngineIsCurrent else { return nil }
        // 要发的记录是对着曲库拼的(歌单成员、播放历史里每首歌的身份):曲库没装好就等它装好再拼,
        // 与收的那一边(`withReadyLibrary`)一样。不等的话歌单查不到、成员都成了空身份。
        let library = await MainActor.run { self.library }
        // 6c: 只等「可用」:拼记录读的是小状态和按 id 的歌(歌曲模型不在内存里时由目录答),不为发送装模型。
        // 哪一条此刻拼不出来由下面逐条判断,留在待发里。
        await library.whenUsable()
        let scope = context.options.scope
        let scopedPending = syncEngine.state.pendingRecordZoneChanges.filter { scope.contains($0) }
        let filtered = await MainActor.run {
            self.filteredPendingRecordZoneChanges(scopedPending, syncEngine: syncEngine)
        }
        let pending = Self.coalescedRecordZoneChanges(filtered)
        if pending.count != filtered.count {
            Self.replacePendingRecordZoneChanges(
                with: pending,
                in: syncEngine,
                scopeFilter: { scope.contains($0) }
            )
        }

        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pending) { recordID in
            // 每条记录拼之前在同一轮主线程里再问一次(上一条拼完之后又等过):曲库这一刻不在内存里的话,
            // 「拼不出来」不等于「本机已经没有这个东西」—— 这条不发、也不从待发里拿掉,留给下一次。
            let outcome = await MainActor.run { self.buildRecordForSending(recordID) }
            switch outcome {
            case .built(let record):
                return record
            case .cannotAnswerNow:
                return nil
            case .gone:
                // Local entity is gone — drop the pending change so the engine
                // doesn't retry forever. (Default behavior is to leave it queued.)
                syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(recordID)])
                return nil
            }
        }
    }

    @MainActor
    fileprivate func handleFailedSave(
        _ failed: CKSyncEngine.Event.SentRecordZoneChanges.FailedRecordSave,
        syncEngine: CKSyncEngine
    ) {
        // 冲突合并会把服务器副本并进资料库, 和拉到的记录一样要赶在游标之前落盘。
        remoteLibraryMergeAwaitingDurableWrite = true
        let recordID = failed.record.recordID
        let ckError = failed.error

        #if !os(tvOS)
        if resolveFailedMotionCoverSave(recordID: recordID, error: ckError, syncEngine: syncEngine) { return }
        #endif

        if let schemaError = Self.schemaError(in: ckError) {
            // 后来加的记录类型(评分评论、手改标签)生产环境还没部署时,只是这几类不同步、下次启动
            // 再试,别的照常 —— 不把整个同步打成出错、也不因此每次启动整份重传。
            if Self.recordTypesAddedAfterInitialUpload.contains(failed.record.recordType) {
                syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(recordID)])
                forgetSeededRecordType(failed.record.recordType)
                plog(
                    "CloudKitSync: Production schema missing for "
                        + "\(failed.record.recordType), will retry next start: \(schemaError.localizedDescription)"
                )
                return
            }
            let message = schemaError.localizedDescription
            didCompleteInitialUpload = false
            unresolvedRecordSaveError = message
            status = .error(message)
            plog(
                "CloudKitSync: Production schema missing for "
                    + "\(failed.record.recordType): \(message)"
            )
            return
        }

        if ckError.code == .constraintViolation {
            let current = makeRecord(for: recordID) ?? failed.record
            if Self.existingRecordConflict(ckError, local: current) != nil {
                resolveServerRecordChanged(local: current, error: ckError, syncEngine: syncEngine)
                return
            }
        }

        switch ckError.code {
        case .serverRecordChanged:
            // `failed.record` is the snapshot `makeRecord` built when the batch
            // was assembled. Edits made while the save was in flight are not in
            // it, and the merge below writes its membership back, so merging the
            // batch-time record would revert them. Rebuild from live state and
            // only fall back when the entity is gone — this mirrors
            // `applyFetchedRecord`, which already rebuilds fresh.
            let current = makeRecord(for: recordID) ?? failed.record
            resolveServerRecordChanged(local: current, error: ckError, syncEngine: syncEngine)
        case .zoneNotFound, .userDeletedZone:
            // Re-create the zone and try again.
            syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: recordID.zoneID))])
            addCoalescedRecordZoneChanges([.saveRecord(recordID)], to: syncEngine)
        case .unknownItem:
            // Server-side record went away (deleted on another device). Mirror
            // that locally so the two sides line up.
            resolveUnknownItem(recordID: recordID, recordType: failed.record.recordType, syncEngine: syncEngine)
        case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited, .zoneBusy:
            // Engine retries automatically; honor any explicit retry-after.
            if let retry = ckError.retryAfterSeconds {
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(retry))
                    self.addCoalescedRecordZoneChanges([.saveRecord(recordID)], to: syncEngine)
                }
            }
        case .quotaExceeded:
            rememberFailedSave(recordID)
            unresolvedRecordSaveError = ckError.localizedDescription
            status = .quotaExceeded
        case .notAuthenticated:
            rememberFailedSave(recordID)
            unresolvedRecordSaveError = ckError.localizedDescription
            status = .accountUnavailable(.noAccount)
        case .invalidArguments:
            // CKError 12, 常见信息 "You can't save the same record twice" — 同一
            // 条 record 在一次 send 周期里被重复保存(引擎自动重试 + 冲突处理手动
            // 重排叠加)。把这条多余的 pending 丢掉打断死循环, 并清掉可能已失真的
            // system fields; 下次本地真有改动时会带新的 changeTag 干净地重传。
            // 不在此处立即重排, 否则可能与引擎自身重试再次撞车形成新循环。
            syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(recordID)])
            removeSystemFields(for: recordID)
        default:
            // 以前这里把「首次上传已完成」清掉, 让下次启动整库重传一遍 —— 一条
            // 永远保存不了的记录(比如超过 1MB 的歌单)就让每次启动都重传全部、
            // 每台设备都重收全部。改成只记住这一条, 下次启动单独重试它。
            rememberFailedSave(recordID)
            unresolvedRecordSaveError = "\(ckError.code.rawValue): \(ckError.localizedDescription)"
            plog("CloudKitSync: unhandled save error code \(ckError.code.rawValue) for \(recordID.recordName): \(ckError.localizedDescription)")
        }
    }

    /// 服务器说这条记录不存在, 而本机缓存着它的 changeTag。单例记录(播放历史、
    /// 听歌统计)只有本机这一份是事实: 丢掉旧 etag 当新记录重传, 不能把本机历史
    /// 清空。其它类型仍按「别的设备删了」处理, 本机还活着的行会重新保存。
    private func resolveUnknownItem(recordID: CKRecord.ID, recordType: String, syncEngine: CKSyncEngine) {
        if recordType == RecordType.playbackHistory || recordType == RecordType.listeningStats {
            removeSystemFields(for: recordID)
            addCoalescedRecordZoneChanges([.saveRecord(recordID)], to: syncEngine)
        } else {
            applyRemoteDeletion(recordID: recordID, recordType: recordType, allowLocalRestore: true)
        }
    }

    private static let rememberedFailedSavesKey = "primuse.cloudSync.rememberedFailedSaves"
    private static let rememberedFailedSavesLimit = 500

    /// 引擎对不可重试的失败会把那条待传丢掉。记下 record 名, 下次 start() 单独
    /// 重排它, 而不是靠整库重传碰运气。
    private func rememberFailedSave(_ recordID: CKRecord.ID) {
        var names = UserDefaults.standard.stringArray(forKey: Self.rememberedFailedSavesKey) ?? []
        guard !names.contains(recordID.recordName) else { return }
        names.append(recordID.recordName)
        if names.count > Self.rememberedFailedSavesLimit {
            names.removeFirst(names.count - Self.rememberedFailedSavesLimit)
        }
        UserDefaults.standard.set(names, forKey: Self.rememberedFailedSavesKey)
    }

    private func retryRememberedFailedSaves(in engine: CKSyncEngine) {
        let names = UserDefaults.standard.stringArray(forKey: Self.rememberedFailedSavesKey) ?? []
        guard !names.isEmpty else { return }
        UserDefaults.standard.removeObject(forKey: Self.rememberedFailedSavesKey)
        let changes: [CKSyncEngine.PendingRecordZoneChange] = names.compactMap { name in
            guard let meta = recordMetadata(for: CKRecord.ID(recordName: name)) else { return nil }
            return .saveRecord(recordID(recordType: meta.recordType, id: meta.localID))
        }
        guard !changes.isEmpty else { return }
        addCoalescedRecordZoneChanges(changes, to: engine)
        plog("☁️ CloudKitSync: retrying \(changes.count) save(s) that failed permanently last time")
    }

    nonisolated static func existingRecordConflict(_ error: CKError, local: CKRecord) -> CKRecord? {
        guard error.code == .serverRecordChanged || error.code == .constraintViolation,
              let server = error.serverRecord
                ?? error.userInfo[CKRecordChangedErrorServerRecordKey] as? CKRecord,
              server.recordID == local.recordID,
              server.recordType == local.recordType,
              server.recordChangeTag != nil else { return nil }
        return server
    }

    /// Resolve a `serverRecordChanged` conflict with type-aware merging.
    ///
    /// - **Playlists**: union both sides' `songIDs` so neither device's recent
    ///   add is lost; pick name/coverArt from the larger `updatedAt`.
    /// - **PlaybackHistory**: union+dedup, capped at 100, local entries first.
    /// - **MusicSource**: durable deletion wins unless the active payload carries
    ///   a later explicit restore marker.
    /// - **ScraperConfig**: straight last-writer-wins on `updatedAt`.
    ///
    /// Always applies the merged record locally, then re-enqueues a save —
    /// CKSyncEngine carries the server's new changeTag forward so the next
    /// save isn't rejected.
    @MainActor
    private func resolveServerRecordChanged(
        local: CKRecord,
        error: CKError,
        syncEngine: CKSyncEngine
    ) {
        guard let server = Self.existingRecordConflict(error, local: local) else {
            // No server record provided — naive re-queue.
            addCoalescedRecordZoneChanges([.saveRecord(local.recordID)], to: syncEngine)
            return
        }

        // 不论分支走哪条,都先把 server 的 changeTag 存起来——下一轮 makeRecord
        // 重建时才能复用,save 才会被识别成 update。
        storeSystemFields(server)

        #if !os(tvOS)
        if server.recordType == RecordType.playlist,
           let id = parseLocalID(from: server.recordID, recordType: RecordType.playlist),
           MotionCoverCloudRecordID.isMotionCover(id) {
            resolveMotionCoverConflict(server: server, id: id, syncEngine: syncEngine)
            return
        }
        #endif

        switch server.recordType {
        case RecordType.playlist:
            mergePlaylistRecord(local: local, server: server)
        case RecordType.playbackHistory:
            mergePlaybackHistoryRecord(local: local, server: server)
        case RecordType.listeningStats:
            mergeListeningStatsRecord(local: local, server: server)
        case RecordType.musicSource:
            if sourceWinner(local: local, remote: server) == .remote {
                applyRemoteRecord(server)
                syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(local.recordID)])
                return
            }
        case RecordType.libraryReview, RecordType.songTagEdit, RecordType.songTagEditCover:
            // 并进本机后重传合并结果；与服务器上的已经相同就不传。
            applyRemoteRecord(server)
            addCoalescedRecordZoneChanges([.saveRecord(local.recordID)], to: syncEngine)
            dropPendingSaveIfServerMatches(server, syncEngine: syncEngine)
            return
        default:
            // Remaining payload-based atomic types use LWW on updatedAt.
            let localUpdated = (local["updatedAt"] as? Date) ?? .distantPast
            let serverUpdated = (server["updatedAt"] as? Date) ?? .distantPast
            if serverUpdated.timeIntervalSinceReferenceDate >= localUpdated.timeIntervalSinceReferenceDate {
                applyRemoteRecord(server)
                syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(local.recordID)])
                return  // local save dropped
            }
            // Local wins: keep our store as-is and re-push.
        }

        // Re-enqueue so engine picks up the merged local state with server's
        // changeTag.
        addCoalescedRecordZoneChanges([.saveRecord(local.recordID)], to: syncEngine)
    }

    private func sourceWinner(
        local: CKRecord,
        remote: CKRecord
    ) -> MusicSourceLifecyclePolicy.Winner? {
        guard let localSource = decodedSource(from: local),
              let remoteSource = decodedSource(from: remote) else { return nil }
        return MusicSourceLifecyclePolicy.winner(local: localSource, remote: remoteSource)
    }

    @MainActor
    func mergePlaylistRecord(local: CKRecord, server: CKRecord) {
        guard let id = parseLocalID(from: server.recordID, recordType: RecordType.playlist) else { return }
        if let owner = LibraryArtworkOwner.fromCloudRecordID(id) {
            mergeArtworkOverrideRecord(local: local, server: server, owner: owner)
            return
        }
        if let contentID = Self.songCoverAssetContentID(id) {
            if Self.readSongCoverAsset(server, contentID: contentID) != nil {
                _ = applyPlaylistRecord(server)
                local[Self.songIdentitiesAssetField] = server[Self.songIdentitiesAssetField]
            }
            return
        }
        guard !MirrorPlaylistIdentity.isMirrorPlaylist(id) else {
            enqueueDeletes(recordType: RecordType.playlist, ids: [id])
            return
        }

        let localIDs = (local["songIDs"] as? [String]) ?? []
        let serverIDs = (server["songIDs"] as? [String]) ?? []
        guard let localPayload = decodePlaylistPayload(local),
              let serverPayload = decodePlaylistPayload(server) else { return }
        let localWins = PlaylistReconciliationPolicy.winner(
            local: localPayload.playlist,
            remote: serverPayload.playlist
        ) == .local
        let mergedPlaylist = localWins ? localPayload.playlist : serverPayload.playlist
        let serverIdentities = serverPayload.identities ?? serverIDs.map {
            SongIdentity(
                songID: $0,
                title: "",
                artistName: nil,
                duration: 0,
                cloudAccountID: nil,
                filePath: ""
            )
        }

        applyRemoteEnvelope {
            // Membership remains a set-like merge only while the winning
            // state retains it. Metadata/deletion state follows the logical
            // operation policy above, independent of device clocks.
            library.mergeRemotePlaylist(
                mergedPlaylist,
                baseSongIDs: localIDs,
                additionalIdentities: serverIdentities
            )
        }
    }

    @MainActor
    private func mergeArtworkOverrideRecord(
        local: CKRecord,
        server: CKRecord,
        owner: LibraryArtworkOwner
    ) {
        guard let localEnvelope = decodeArtworkOverrideEnvelope(local, owner: owner),
              let serverEnvelope = decodeArtworkOverrideEnvelope(server, owner: owner) else {
            return
        }
        let winner = LibraryArtworkOverrideReconciliationPolicy.winner(
            local: localEnvelope.override,
            remote: serverEnvelope.override
        )
        if winner == .local,
           localEnvelope.override.mode == .uploaded,
           localEnvelope.override.uploadedContentID == serverEnvelope.override.uploadedContentID {
            _ = installArtworkAssetIfNeeded(from: serverEnvelope)
        }
        guard winner == .remote,
              installArtworkAssetIfNeeded(from: serverEnvelope) else { return }
        applyRemoteEnvelope {
            _ = library.applyRemoteArtworkOverride(serverEnvelope.override)
        }
    }

    @MainActor
    func mergePlaybackHistoryRecord(local: CKRecord, server: CKRecord) {
        let localIDs = (local["songIDs"] as? [String]) ?? []
        let serverIdentities = decodeIdentities(server[Self.songIdentitiesField] as? Data)
        let serverIDs = (server["songIDs"] as? [String]) ?? []

        applyRemoteEnvelope {
            if let serverIdentities {
                library.mergeRemotePlaybackHistory(
                    baseSongIDs: localIDs,
                    additionalIdentities: serverIdentities
                )
            } else {
                var seen = Set<String>()
                let merged = (localIDs + serverIDs).filter { seen.insert($0).inserted }
                let capped = Array(merged.prefix(100))
                library.applyRemotePlaybackHistory(songIDs: capped)
            }
        }
    }

    @MainActor
    private func mergeListeningStatsRecord(local: CKRecord, server: CKRecord) {
        let localEntries = Self.decodeListeningStatsEntries(local) ?? []
        let serverEntries = Self.decodeListeningStatsEntries(server) ?? []
        let clearedAt = [Self.decodeListeningStatsClearedAt(local), Self.decodeListeningStatsClearedAt(server)]
            .compactMap { $0 }
            .max()

        applyRemoteEnvelope {
            PlayHistoryStore.shared.mergeRemoteEntries(
                localEntries + serverEntries,
                remoteClearedAt: clearedAt
            )
        }
    }

    @MainActor
    private func applyRemoteEnvelope(_ work: () -> Void) {
        isApplyingRemote = true
        defer { isApplyingRemote = false }
        work()
    }

    @MainActor
    enum RecordBuildOutcome {
        case built(CKRecord)
        /// 曲库此刻答不了(不在内存里、目录也答不了):留在待发里,下一次再拼。
        case cannotAnswerNow
        /// 本机已经没有这个东西了。
        case gone
    }

    /// 发送前拼一条记录。拼的时候有歌的身份答不出来就是「此刻答不了」,不发一条带空身份的记录。
    func buildRecordForSending(_ recordID: CKRecord.ID) -> RecordBuildOutcome {
        guard library.isUsable else { return .cannotAnswerNow }
        identityLookupWasUnanswered = false
        let record = makeRecord(for: recordID)
        if identityLookupWasUnanswered {
            identityLookupWasUnanswered = false
            return .cannotAnswerNow
        }
        return record.map(RecordBuildOutcome.built) ?? .gone
    }

    #if DEBUG
    /// 测试:收到一批记录,同 `.fetchedRecordZoneChanges` 里没有待传的那一支(每条经 `applyRemoteRecord` 落地),
    /// 占不占用按同一份计划(`receivePlan` / `receiveNeedsSongModel`)。返回那份计划。
    @discardableResult
    func receiveFetchedRecordsForTesting(_ records: [CKRecord]) async -> ReceivePlan {
        let plan = await receivePlan(fetched: records, deletions: [], pendingSaveKeys: [])
        await applyingEngineEvent(needsSongModel: { self.receiveNeedsSongModel(plan) || self.library.hasQueuedMutations }) {
            self.library.resolvingRemoteIdentities(plan.resolution) {
                for record in records { self.applyRemoteRecord(record) }
            }
            self.flushCoalescedRemoteWrites()
        }
        return plan
    }

    /// 测试:这一类、这个本机 id 的记录此刻拼不拼得出来。
    func recordBuildOutcomeForTesting(recordType: String, localID: String) -> RecordBuildOutcome {
        buildRecordForSending(recordID(recordType: recordType, id: localID))
    }
    #endif

    private func makeRecord(for recordID: CKRecord.ID) -> CKRecord? {
        guard isSyncableRecordID(recordID),
              let metadata = recordMetadata(for: recordID) else {
            return nil
        }
        let recordType = metadata.recordType
        let localID = metadata.localID
        // 优先从缓存还原带 changeTag 的 record;否则只能新建 (server 会当成 insert)
        let record = cachedRecord(for: recordID)
            ?? CKRecord(recordType: recordType, recordID: recordID)
        guard populateRecord(record, recordType: recordType, id: localID) else {
            return nil
        }
        return record
    }

    @MainActor
    private func handleAccountChange(_ change: CKSyncEngine.Event.AccountChange) async {
        switch change.changeType {
        case .signOut, .switchAccounts:
            // 换账号一定关总开关;「退出登录」要复查一次账号状态,确认真的没账号了才关。
            // 引擎偶尔报出一闪而过的 signOut(电视上长扫描/被回收前后见过开关无故被关),
            // 那时账号其实还在:只拆引擎和游标,总开关留着,由账号观察者或下次启动再拉起来
            // (这里不当场重启,免得引擎反复报假 signOut 时拆了又起、起了又拆)。
            var disarmsMasterSwitch = true
            var confirmedStatus = "n/a"
            var kind = "switchAccounts"
            if case .signOut = change.changeType {
                kind = "signOut"
                let accountStatus = try? await configuredContainer()?.accountStatus()
                confirmedStatus = accountStatus.map { String(describing: $0.rawValue) } ?? "error"
                disarmsMasterSwitch = accountStatus == .noAccount
            }
            plog("☁️ accountChange \(kind) status=\(confirmedStatus) disarm=\(disarmsMasterSwitch)")
            // Drop the engine state and disarm sync. We deliberately do NOT
            // wipe the local stores (playlists, sources, scraper configs) —
            // that would be data loss the user didn't ask for. We also force
            // the master toggle off so we don't auto-push the previous user's
            // data into the new account on next launch. The user can re-enable
            // sync from Settings when they're ready, and the next start() will
            // re-seed CloudKit because we've cleared `didCompleteInitialUpload`.
            stateWriter.removeItem(at: stateURL)
            stateWriter.removeItem(at: sharedStateURL)
            clearSystemFieldsCache()
            didCompleteInitialUpload = false
            isParticipantOfShare = false
            Self.familySharingEnabled = false
            Self.participantSharedZoneID = nil
            if disarmsMasterSwitch {
                UserDefaults.standard.set(false, forKey: CloudSyncChannel.masterDefaultsKey)
            }
            stop(updateStatus: true)
            status = .accountUnavailable(.unknown)
        case .signIn:
            // Don't auto-start — let the user re-toggle iCloud sync explicitly
            // so they understand the data direction.
            break
        @unknown default:
            break
        }
    }
}

// MARK: - Sync payloads

/// Sources are written to CloudKit minus their device-local fields
/// (`lastScannedAt`, `songCount`, `deviceId`) so a freshly-synced device
/// doesn't inherit stale scan state or another device's NAS trust token.
private struct SyncableSource: Codable {
    var source: MusicSource

    init(source: MusicSource) {
        var copy = source
        copy.lastScannedAt = nil
        copy.songCount = 0
        copy.deviceId = nil
        self.source = copy
    }
}

private extension CKError {
    var retryAfterSeconds: Double? {
        userInfo[CKErrorRetryAfterKey] as? Double
    }
}

private extension Error {
    var retryAfterSeconds: Double? {
        (self as? CKError)?.retryAfterSeconds
    }
}

#if !os(tvOS)
/// 自己设的视频动态封面，视频本体在 iCloud 里的上传、下载和删除（#428）。
///
/// 视频不走 CKSyncEngine：引擎拉取时连附件一起下载，没法按设备不收，同一账号下没开同步的设备、
/// Apple TV 也会被迫下载每一段视频，整区重拉时还要再下一遍。所以视频单独放在
/// `CloudKitSyncService.motionCoverVideoZoneID` 区里（引擎拉取时排除），这里只在开着
/// 「iCloud 同步动态封面」时按需单条去传、去取。「谁用哪段视频」的设置记录照旧走引擎。
///
/// 记录借用已部署的 `Playlist` 类型和它的两个字段（不用部署 schema）：说明放 `songIdentities`，
/// 视频放 `songIdentitiesAsset`；记录名和以前一样带 `Playlist/` 前缀，旧版本万一拉到也解不出歌单、会跳过。
/// 视频网络开销大，跟「仅通过 Wi-Fi 下载原始封面」走：开着时只在不计流量的网络上传和下载。
@MainActor
final class MotionCoverCloudVideoTransfer {
    private let database: () -> CKDatabase?
    private let isSyncable: (MotionCoverOwner) -> Bool
    private var passTask: Task<Void, Never>?
    /// 认领 `passTask` 的令牌：关掉同步后旧的一趟还在收尾时，不能把新起的那趟的句柄清掉。
    private var passToken: UInt64 = 0
    private var rerunRequested = false
    private var zoneReady = false
    private var isWaitingForNetwork = false
    private var retryTask: Task<Void, Never>?
    /// 这次运行里云端还没有（别的设备还没传上来）的视频：隔一阵再试，次数有限，下次启动重新算。
    private var missingAttempts: [String: Int] = [:]
    /// 刚取到、还在后台校验安装的视频，别在这期间重复下载。
    private var recentDownloads: [String: Date] = [:]
    private var activationObserver: NSObjectProtocol?

    private static let pendingDeletesKey = "primuse.motionCover.pendingCloudVideoDeletes"
    private static let missingRetryDelays: [Duration] = [.seconds(60), .seconds(300), .seconds(1_800)]
    private static let recentDownloadWindow: TimeInterval = 10 * 60

    init(database: @escaping () -> CKDatabase?, isSyncable: @escaping (MotionCoverOwner) -> Bool) {
        self.database = database
        self.isSyncable = isSyncable
        #if os(iOS)
        let activation = UIApplication.didBecomeActiveNotification
        #else
        let activation = NSApplication.didBecomeActiveNotification
        #endif
        activationObserver = NotificationCenter.default.addObserver(
            forName: activation, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.schedulePass() }
        }
    }

    /// 本机设了、换了、移除了：`uploads` 是现在用到的视频，`deleted` 是没有设置再用、要从云端删的。
    func videosChanged(uploads: [String], deleted: [String]) {
        var pending = Self.pendingDeletes
        pending.formUnion(deleted)
        pending.subtract(uploads)
        Self.pendingDeletes = pending
        schedulePass()
    }

    /// 把要传的、要删的、本机缺的都过一遍。同一时间只跑一趟，跑着时又来的请求合并成跑完再来一趟。
    func schedulePass() {
        guard CloudKitSyncService.isMotionCoverSyncEnabled else { return }
        if passTask != nil {
            rerunRequested = true
            return
        }
        passToken &+= 1
        let token = passToken
        passTask = Task { [weak self] in
            await self?.runPasses(token: token)
        }
    }

    /// 关掉同步：停下正在传的，排着的删除留着，下次打开再做。
    func cancel() {
        passToken &+= 1
        passTask?.cancel()
        passTask = nil
        retryTask?.cancel()
        retryTask = nil
        rerunRequested = false
        missingAttempts = [:]
    }

    private func runPasses(token: UInt64) async {
        repeat {
            rerunRequested = false
            await runPass()
        } while rerunRequested && !Task.isCancelled && passToken == token
        if passToken == token { passTask = nil }
    }

    private func runPass() async {
        guard CloudKitSyncService.isMotionCoverSyncEnabled, let database = database() else { return }
        guard Self.networkAllowsTransfer else {
            waitForNetwork()
            return
        }
        do {
            try await ensureZone(in: database)
        } catch {
            plog("☁️ MotionCover video: zone not ready: \(error.localizedDescription)")
            return
        }
        guard await deletePending(in: database) else { return }
        guard await uploadPending(in: database) else { return }
        await downloadMissing(from: database)
    }

    // MARK: - Steps

    private func ensureZone(in database: CKDatabase) async throws {
        guard !zoneReady else { return }
        let zoneID = CloudKitSyncService.motionCoverVideoZoneID
        let results = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: zoneID)], deleting: [])
        if case .failure(let error) = results.saveResults[zoneID] { throw error }
        zoneReady = true
    }

    /// 返回 false：网络、账号这类整趟都做不下去的错误，这趟停下。
    private func deletePending(in database: CKDatabase) async -> Bool {
        let store = MotionCoverStore.shared
        // 删之前本机又用上了的，不删。
        let ids = Self.pendingDeletes.filter { store.uploadableVideoURL(contentID: $0) == nil }
        guard !ids.isEmpty else {
            Self.pendingDeletes = []
            return true
        }
        do {
            let results = try await database.modifyRecords(
                saving: [],
                deleting: ids.map(Self.recordID(contentID:)),
                savePolicy: .ifServerRecordUnchanged,
                atomically: false
            )
            var remaining = Set(ids)
            for (recordID, result) in results.deleteResults {
                guard let contentID = Self.contentID(of: recordID) else { continue }
                switch result {
                case .success:
                    remaining.remove(contentID)
                case .failure(let error):
                    if Self.meansAbsent(error) {
                        remaining.remove(contentID)
                    } else {
                        plog("☁️ MotionCover video: delete \(contentID.prefix(8)) failed: \(error.localizedDescription)")
                    }
                }
            }
            for contentID in Set(ids).subtracting(remaining) { store.markVideoInCloud(contentID, false) }
            Self.pendingDeletes = remaining
            return true
        } catch {
            return handleBatchError(error, step: "delete")
        }
    }

    /// 本机设置在用、云端还没有的视频，一段一段传。
    private func uploadPending(in database: CKDatabase) async -> Bool {
        let store = MotionCoverStore.shared
        let owners = store.syncOwners.filter(isSyncable)
        for contentID in store.videosNeedingUpload(usedBy: owners) {
            guard !Task.isCancelled, CloudKitSyncService.isMotionCoverSyncEnabled else { return false }
            guard Self.networkAllowsTransfer else {
                waitForNetwork()
                return false
            }
            guard let url = store.uploadableVideoURL(contentID: contentID),
                  let asset = store.asset(forContentID: contentID),
                  let summary = try? JSONEncoder().encode(asset) else { continue }
            // 先问一下云端有没有（不取附件）：内容哈希相同就是同一段，别的设备传过、或者记账被清掉
            // （整份重传）时，不必把整段视频再传一遍才被「记录已存在」拒掉。
            switch await existsInCloud(contentID: contentID, in: database) {
            case .some(true):
                store.markVideoInCloud(contentID, true)
                continue
            case .some(false):
                break
            case nil:
                return false
            }
            let record = CKRecord(
                recordType: CloudKitSyncService.RecordType.playlist,
                recordID: Self.recordID(contentID: contentID)
            )
            // 小段说明放在旧版本解歌单时先读的字段里：旧版本解不出、又没有歌单名，就跳过这条，
            // 不会去把附件整段读进内存。按内容哈希命名的文件上传期间不会被改写。
            record[CloudKitSyncService.songIdentitiesField] = summary
            record[CloudKitSyncService.songIdentitiesAssetField] = CKAsset(fileURL: url)
            do {
                let results = try await database.modifyRecords(
                    saving: [record],
                    deleting: [],
                    savePolicy: .ifServerRecordUnchanged,
                    atomically: true
                )
                switch results.saveResults[record.recordID] {
                case .success:
                    store.markVideoInCloud(contentID, true)
                    plog("☁️ MotionCover video: uploaded \(contentID.prefix(8))")
                case .failure(let error):
                    let code = (error as? CKError)?.code
                    if code == .serverRecordChanged {
                        // 同一段视频（内容哈希相同）别的设备已经传过了。
                        store.markVideoInCloud(contentID, true)
                    } else if code == .zoneNotFound || code == .userDeletedZone {
                        zoneReady = false
                        rerunRequested = true
                        return false
                    } else if !handleBatchError(error, step: "upload") {
                        return false
                    }
                case nil:
                    break
                }
            } catch {
                guard handleBatchError(error, step: "upload") else { return false }
            }
        }
        return true
    }

    /// 云端有没有这段视频。nil：网络、账号这类问题，这趟先停。
    private func existsInCloud(contentID: String, in database: CKDatabase) async -> Bool? {
        let recordID = Self.recordID(contentID: contentID)
        do {
            let results = try await database.records(for: [recordID], desiredKeys: [])
            switch results[recordID] {
            case .success:
                return true
            case .failure(let error):
                if Self.meansAbsent(error) { return false }
                return handleBatchError(error, step: "lookup") ? false : nil
            case nil:
                return false
            }
        } catch {
            return handleBatchError(error, step: "lookup") ? false : nil
        }
    }

    /// 别的设备设的、本机还没有文件的视频，一段一段取。
    private func downloadMissing(from database: CKDatabase) async {
        let store = MotionCoverStore.shared
        let now = Date()
        recentDownloads = recentDownloads.filter { now.timeIntervalSince($0.value) < Self.recentDownloadWindow }
        var stillMissing = false
        for contentID in store.videosMissingLocally() {
            guard !Task.isCancelled, CloudKitSyncService.isMotionCoverSyncEnabled else { return }
            guard recentDownloads[contentID] == nil,
                  (missingAttempts[contentID] ?? 0) <= Self.missingRetryDelays.count else { continue }
            guard Self.networkAllowsTransfer else {
                waitForNetwork()
                return
            }
            let recordID = Self.recordID(contentID: contentID)
            do {
                let results = try await database.records(
                    for: [recordID],
                    desiredKeys: [CloudKitSyncService.songIdentitiesAssetField]
                )
                switch results[recordID] {
                case .success(let record):
                    guard let url = (record[CloudKitSyncService.songIdentitiesAssetField] as? CKAsset)?.fileURL else {
                        continue
                    }
                    recentDownloads[contentID] = Date()
                    missingAttempts[contentID] = nil
                    // 取到的文件只保证这一刻在，安装时先在这里硬链接进暂存目录。
                    store.installRemoteVideo(contentID: contentID, from: url)
                    plog("☁️ MotionCover video: downloaded \(contentID.prefix(8))")
                case .failure(let error):
                    if Self.meansAbsent(error) {
                        // 设置先到了，视频那台设备还没传上来（或在等 Wi-Fi）。
                        missingAttempts[contentID, default: 0] += 1
                        stillMissing = true
                    } else if !handleBatchError(error, step: "download") {
                        return
                    }
                case nil:
                    break
                }
            } catch {
                guard handleBatchError(error, step: "download") else { return }
            }
        }
        if stillMissing { scheduleMissingRetry() }
    }

    // MARK: - Retry

    private func scheduleMissingRetry() {
        guard retryTask == nil else { return }
        let attempt = max(1, missingAttempts.values.min() ?? 1)
        let delay = Self.missingRetryDelays[min(attempt, Self.missingRetryDelays.count) - 1]
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.retryTask = nil
            self?.schedulePass()
        }
    }

    /// 只用 Wi-Fi 时在蜂窝网络下：网络一变再试。
    private func waitForNetwork() {
        guard !isWaitingForNetwork else { return }
        isWaitingForNetwork = true
        withObservationTracking {
            _ = NetworkMonitor.shared.pathGeneration
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isWaitingForNetwork = false
                self.schedulePass()
            }
        }
    }

    /// 返回 true：只是这一条的问题，接着做下一条；false：整趟停下，等下一次触发。
    private func handleBatchError(_ error: Error, step: String) -> Bool {
        let ckError = error as? CKError
        switch ckError?.code {
        case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited,
             .zoneBusy, .notAuthenticated, .quotaExceeded, .accountTemporarilyUnavailable:
            plog("☁️ MotionCover video: \(step) paused: \(error.localizedDescription)")
            if let seconds = ckError?.retryAfterSeconds, seconds > 0, seconds < 3_600 {
                retryTask?.cancel()
                retryTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(seconds))
                    guard !Task.isCancelled else { return }
                    self?.retryTask = nil
                    self?.schedulePass()
                }
            }
            return false
        case .zoneNotFound, .userDeletedZone:
            zoneReady = false
            return false
        default:
            plog("☁️ MotionCover video: \(step) failed: \(error.localizedDescription)")
            return true
        }
    }

    // MARK: - Helpers

    private static var networkAllowsTransfer: Bool {
        let network = NetworkMonitor.shared
        guard network.isReachable else { return false }
        return !AnimatedArtworkPreferences.shared.animatedArtworkUnmeteredOnly || network.isOnUnmeteredNetwork
    }

    private static func meansAbsent(_ error: Error) -> Bool {
        switch (error as? CKError)?.code {
        case .unknownItem, .zoneNotFound, .userDeletedZone: return true
        default: return false
        }
    }

    static func recordID(contentID: String) -> CKRecord.ID {
        CKRecord.ID(
            recordName: "\(CloudKitSyncService.RecordType.playlist)/\(MotionCoverCloudRecordID.video(contentID: contentID))",
            zoneID: CloudKitSyncService.motionCoverVideoZoneID
        )
    }

    static func contentID(of recordID: CKRecord.ID) -> String? {
        let prefix = "\(CloudKitSyncService.RecordType.playlist)/"
        guard recordID.recordName.hasPrefix(prefix) else { return nil }
        return MotionCoverCloudRecordID.videoContentID(String(recordID.recordName.dropFirst(prefix.count)))
    }

    private static var pendingDeletes: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: pendingDeletesKey) ?? []) }
        set {
            if newValue.isEmpty {
                UserDefaults.standard.removeObject(forKey: pendingDeletesKey)
            } else {
                UserDefaults.standard.set(newValue.sorted(), forKey: pendingDeletesKey)
            }
        }
    }
}
#endif
