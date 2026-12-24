import AppIntents
import CoreSpotlight
import CryptoKit
import Darwin
import Foundation
import ImageIO
import PrimuseKit
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

private nonisolated func spotlightContentVersionKey() -> CSCustomAttributeKey {
    CSCustomAttributeKey(keyName: "com_primuse_content_version", searchable: false,
                         searchableByDefault: false, unique: false, multiValued: false)!
}

nonisolated func spotlightDiagnostic(_ message: String) {
    plog("[SpotlightIndex] " + message)
}

nonisolated func spotlightError(_ operation: String, _ error: any Error) {
    let error = error as NSError
    spotlightDiagnostic("\(operation) failed domain=\(error.domain) code=\(error.code)")
}

final class SpotlightRecoveryDelegate: NSObject, CSSearchableIndexDelegate, @unchecked Sendable {
    private let journal: SpotlightIndexRecoveryJournal
    private let onRequest: @Sendable () -> Void

    nonisolated init(journal: SpotlightIndexRecoveryJournal, onRequest: @escaping @Sendable () -> Void) {
        self.journal = journal
        self.onRequest = onRequest
    }

    nonisolated func searchableIndex(_ searchableIndex: CSSearchableIndex,
        reindexAllSearchableItemsWithAcknowledgementHandler acknowledgementHandler: @escaping () -> Void) {
        receive(identifiers: nil, acknowledgementHandler: acknowledgementHandler)
    }

    nonisolated func searchableIndex(_ searchableIndex: CSSearchableIndex,
        reindexSearchableItemsWithIdentifiers identifiers: [String],
        acknowledgementHandler: @escaping () -> Void) {
        receive(identifiers: Set(identifiers), acknowledgementHandler: acknowledgementHandler)
    }

    private nonisolated func receive(identifiers: Set<String>?, acknowledgementHandler: () -> Void) {
        do {
            let request = try journal.record(identifiers: identifiers)
            spotlightDiagnostic("system reindex persisted all=\(request.allItems) ids=\(request.identifiers.count)")
            onRequest()
            acknowledgementHandler()
        } catch {
            spotlightError("persist system reindex", error)
        }
    }
}

// Core Spotlight retains its delegate weakly. Keep both alive between runs.
final class SpotlightIndexConnection: @unchecked Sendable {
    let index: CSSearchableIndex
    let delegate: SpotlightRecoveryDelegate

    nonisolated init(journal: SpotlightIndexRecoveryJournal, onRequest: @escaping @Sendable () -> Void) {
        index = CSSearchableIndex(name: kSpotlightIndexName)
        delegate = SpotlightRecoveryDelegate(journal: journal, onRequest: onRequest)
        index.indexDelegate = delegate
    }
}

private let kSpotlightIndexName = "com.welape.yuanyin.library.v1"
private let kSongDomain = "com.welape.yuanyin.spotlight.song"
private let kAlbumDomain = "com.welape.yuanyin.spotlight.album"
private let kArtistDomain = "com.welape.yuanyin.spotlight.artist"
private let kPlaylistDomain = "com.welape.yuanyin.spotlight.playlist"
private let kSpotlightDomains = [kSongDomain, kAlbumDomain, kArtistDomain, kPlaylistDomain]

/// Keeps the on-device Spotlight index converged with the visible music
/// library. Ordinary library changes are upserted/deleted incrementally; a
/// comparison with the system index is reserved for the first build, schema changes, missing/mismatched
/// client state, manual builds and system requests (`SpotlightIndexService+Changes.swift` does the rest).
@MainActor
final class SpotlightIndexService {
    private enum WorkPhase {
        case idle
        case debouncing
        case running
    }

    struct PlaylistSummary: Sendable {
        let id: String
        let name: String
        let songCount: Int
    }

    struct LibrarySnapshot: Sendable {
        // crash-pattern: allow library-array-property Spotlight song selection capped at maxIndexedSongs (20,000)
        let songs: [Song]
        /// Recently played and liked songs: indexed first, and the ones a capped index keeps.
        // crash-pattern: allow song-id-collection-property recently played (<= 100) plus liked song IDs prioritized for Spotlight
        var prioritySongIDs: [String] = []
        let albums: [Album]
        let artists: [Artist]
        let playlists: [PlaylistSummary]
        let artistNameConfiguration: ArtistNameConfiguration
        var showsArtwork = true
        /// 曲库目录路径:`songs` 已经是选好的那批(先最近放过和喜欢的,再最新加入的),
        /// 前 `catalogPriorityCount` 首是优先的;`catalogVisibleSongCount` 是可见歌曲总数。
        var catalogPriorityCount: Int?
        var catalogVisibleSongCount: Int?

        var visibleSongCount: Int { catalogVisibleSongCount ?? songs.count }
    }

    /// A cover in the artwork store that a search result can show.
    struct CoverSource: Sendable {
        let fileName: String
        let contentIdentifier: String
    }

    enum IndexPayload: Sendable {
        case song(Song, artistDisplayName: String?, cover: CoverSource?)
        case album(Album, cover: CoverSource?)
        case artist(Artist)
        case playlist(PlaylistSummary)
    }

    /// The first pass attaches only thumbnails already on disk, so every item
    /// becomes searchable at the text-only rate; covers that still have to be
    /// decoded follow in a second pass under the per-batch decode budget.
    private enum ThumbnailPass {
        case cachedOnly
        case generating
    }

    private enum ThumbnailOutcome {
        case none
        case attached
        /// A cover exists but has no thumbnail yet; indexed text-only for now.
        case deferred
        /// Attached after decoding the cover (counts against the budget).
        case generated
    }

    struct PreparedSnapshot: Sendable {
        let records: [SpotlightIndexRecord]
        let payloadsByIdentifier: [String: IndexPayload]
        let exceedsSongLimit: Bool
        let showsArtwork: Bool
    }

    struct ClientStateResult {
        let data: Data?
        let error: (any Error)?
    }

    /// 3: thumbnails travel as data (Spotlight cannot read a file in the app
    /// container), items are written in priority order with checkpoints.
    nonisolated static let schemaVersion = 3
    // Selection changes need one reconciliation, without rewriting unchanged items.
    nonisolated static let selectionVersion = 1
    private nonisolated static let debounceDuration: Duration = .seconds(3)
    private nonisolated static let followUpDebounceDuration: Duration = .seconds(1)
    private nonisolated static let interBatchDelay: Duration = .milliseconds(180)
    private nonisolated static let maxItemsPerBatch = 100
    /// A very large library is not indexed song by song. Hundreds of thousands
    /// of items keep the system's indexing daemon busy for hours and the phone
    /// warm, for search hits nobody scrolls to; past this many songs the index
    /// holds the recently played and liked ones and then the newest additions.
    /// Nonredundant albums, artists and playlists are indexed without this cap.
    nonisolated static let maxIndexedSongs = 20_000
    private nonisolated static let maxDeletesPerBatch = 250
    private nonisolated static let maxThumbnailCacheMissesPerBatch = 8
    /// How often a long synchronization saves its progress. Each save rewrites
    /// the whole manifest, so not after every batch; an interruption also
    /// saves before stopping.
    private nonisolated static let checkpointInterval: Duration = .seconds(8)
    /// Manifest signature of an item indexed without the thumbnail it should
    /// have: it differs from the real one, so the next run adds the cover.
    private nonisolated static let textOnlySignatureSuffix = SpotlightIndexCheckpoint.textOnlySignatureSuffix
    /// 「Spotlight 搜索结果显示封面」。用户在设置里翻的开关, 只在翻动时写。
    nonisolated static let showsArtworkKey = "primuse.spotlight.showsArtwork"
    private nonisolated static let synchronizationPendingKey =
        "primuse.spotlightIndex.synchronizationPending.v2"
    private nonisolated static let synchronizationGenerationKey =
        "primuse.spotlightIndex.synchronizationGeneration.v2"
    private nonisolated static let completedSynchronizationGenerationKey =
        "primuse.spotlightIndex.completedSynchronizationGeneration.v2"
    private nonisolated static let completedSchemaVersionKey =
        "primuse.spotlightIndex.completedSchemaVersion"
    private nonisolated static let completedSelectionVersionKey =
        "primuse.spotlightIndex.completedSelectionVersion"
    /// 本机的封面换过几回（曲库里看不出来），变了就把收录的歌整批重读一遍。
    private nonisolated static let artworkRevisionKey = "primuse.spotlightIndex.artworkRevision"
    /// 到这一刻就算曲库没变也再过一遍(封面、专辑分组有曲库里看不出来的变化)。
    private nonisolated static let reviewDueKey = "primuse.spotlightIndex.reviewDue"
    /// 每次资料库变动都要写代次, 不能写进 standard, 见 `LibraryMaintenanceDefaults`。
    nonisolated(unsafe) private static let defaults = LibraryMaintenanceDefaults.migrating([
        synchronizationPendingKey,
        synchronizationGenerationKey,
        completedSynchronizationGenerationKey,
        completedSchemaVersionKey,
        completedSelectionVersionKey,
    ])

    private let manifestURL: URL
    private let thumbnailDirectoryURL: URL
    private let recoveryJournal: SpotlightIndexRecoveryJournal
    private var indexConnection: SpotlightIndexConnection!
    weak var library: MusicLibrary?
    private var workPhase: WorkPhase = .idle
    /// 设置页上看的收录进度与状态。
    let status = SpotlightIndexStatus()
    /// 设置页里点了「现在建立」:离开那一页时把前台建的这一轮交回后台。
    private var isForegroundSynchronizationRequested = false
    /// 点了「现在建立」:与系统索引整份核对一次,做完为止。
    private var owesWholeComparison = false
    private(set) var isStatusVisible = false
    private var pendingTask: Task<Void, Never>?
    private var diagnosticExportTask: Task<Void, Never>?
    private var pendingGeneration: UUID?
    private var hasQueuedSynchronization = false
    private var needsSynchronization = true
    #if os(iOS)
    /// Keep opportunistic full-library indexing out of the interactive
    /// foreground. The scene lifecycle resumes it in the background.
    private var isSynchronizationSuspended = true
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var backgroundAssertionGeneration: UUID?
    #else
    private var isSynchronizationSuspended = false
    #endif

    init(fileManager: FileManager = .default, directory: URL? = nil) { // directory:测试放自己的一份,不碰宿主的
        #if os(tvOS)
        let base = fileManager.primuseDirectoryURL(for: .cachesDirectory)
        #else
        let base = fileManager.primuseDirectoryURL(for: .applicationSupportDirectory)
        #endif
        let directory = directory ?? base.appendingPathComponent("Primuse/Spotlight", isDirectory: true)
        manifestURL = directory.appendingPathComponent("index-manifest-v1.json")
        thumbnailDirectoryURL = directory.appendingPathComponent("thumbnails-v1", isDirectory: true)
        recoveryJournal = SpotlightIndexRecoveryJournal(url: directory.appendingPathComponent("reindex-requests-v1.json"))
        needsSynchronization = Self.isSynchronizationPending || recoveryJournal.request != nil
        indexConnection = SpotlightIndexConnection(journal: recoveryJournal) { [weak self] in
            Task { @MainActor [weak self] in self?.systemReindexRequested() }
        }
        if recoveryJournal.recoveredUnreadableState {
            spotlightDiagnostic("unreadable recovery journal; all items scheduled for repair")
        }
    }

    private func systemReindexRequested() {
        persistSynchronizationPending()
        if let library { synchronizeIfNeeded(library: library) }
    }

    /// Persist before hopping back to the main actor so a process termination
    /// between a library mutation and Observation delivery cannot leave a
    /// stale Spotlight manifest marked clean.
    nonisolated static func persistLibraryChangePending() {
        let generation = defaults.integer(forKey: synchronizationGenerationKey)
        defaults.set(
            generation == .max ? 1 : generation + 1,
            forKey: synchronizationGenerationKey
        )
        // 已经记着待同步就不再写一遍, 理由同 `LibrarySearchIndex.persistLibraryChangePending`。
        if defaults.object(forKey: synchronizationPendingKey) as? Bool != true {
            defaults.set(true, forKey: synchronizationPendingKey)
        }
    }

    nonisolated static var showsArtwork: Bool {
        UserDefaults.standard.object(forKey: showsArtworkKey) as? Bool ?? true
    }

    /// The cover switch changes signatures for items with cached artwork, so
    /// the next synchronization adds or removes their thumbnails.
    func artworkPreferenceChanged(library: MusicLibrary) {
        artworkChanged(library: library, trigger: "preference")
    }

    private func artworkChanged(library: MusicLibrary, trigger: String) {
        spotlightDiagnostic("artwork changed trigger=\(trigger) enabled=\(Self.showsArtwork)")
        Self.defaults.set(Self.artworkRevision &+ 1, forKey: Self.artworkRevisionKey)
        Self.persistLibraryChangePending()
        needsSynchronization = true
        scheduleSynchronization(library: library)
        if isStatusVisible { refreshStatus(library: library) }
    }

    /// 本机新存下了一批封面(存储管理里「下载全部封面和歌词」)。带封面的条目签名变了,
    /// 下一轮同步只重写这些条目。
    func artworkAvailabilityChanged(library: MusicLibrary) {
        artworkChanged(library: library, trigger: "local covers")
    }

    nonisolated static var artworkRevision: Int { defaults.integer(forKey: artworkRevisionKey) }

    private nonisolated static var synchronizationGeneration: Int {
        defaults.integer(forKey: synchronizationGenerationKey)
    }

    private nonisolated static var isSynchronizationPending: Bool {
        (defaults.object(forKey: synchronizationPendingKey) as? Bool ?? true)
            || defaults.integer(forKey: completedSynchronizationGenerationKey)
                != defaults.integer(forKey: synchronizationGenerationKey)
            // Older releases could commit a manifest after deleting its items.
            // A clean dirty bit must not suppress the recovery schema rebuild.
            || defaults.integer(forKey: completedSchemaVersionKey) != schemaVersion
            || defaults.integer(forKey: completedSelectionVersionKey) != selectionVersion
            || SpotlightIndexLedger.isPast(
                defaults.double(forKey: reviewDueKey) - SpotlightIndexLedger.reviewInterval,
                by: SpotlightIndexLedger.reviewInterval, now: Date().timeIntervalSinceReferenceDate)
    }

    /// Coalesces mutations: the pass starts once nothing changed for `settle`. If a Core Spotlight batch is already
    /// running, queue a fresh read instead of retaining another full song array.
    func scheduleSynchronization(library: MusicLibrary, settle: Duration = .seconds(3)) {
        guard !isSynchronizationSuspended else { return }
        enqueueSynchronization(library: library, delay: settle)
    }

    /// Reconcile an interrupted/first-run index without turning every process
    /// launch into a new dirty event. On iOS this remains deferred until the
    /// scene enters a non-playing background window.
    func synchronizeIfNeeded(library: MusicLibrary) {
        synchronizeIfNeeded(library: library, delay: Self.debounceDuration)
    }

    private func synchronizeIfNeeded(library: MusicLibrary, delay: Duration) {
        self.library = library
        // Stage 2b: 准备中的库快照是空的。空快照与上一份 manifest 一比, 所有
        // 已索引的条目都会落进 `identifiersToDelete`, 整份 Spotlight 索引被
        // 提交删除, 发布之后再花几分钟重建。守卫放在这里, 启动定时器、后台
        // settle 与非 iOS 的 `.active` 三个入口(含 `resumePendingSynchronization`)
        // 一起覆盖。
        // 6c: 等的是「可用」(目录答得出就不要歌曲模型在内存里),不为 Spotlight 装模型。
        guard library.isUsable else {
            library.onUsable { [weak self] in
                self?.synchronizeIfNeeded(library: library, delay: delay)
            }
            return
        }
        needsSynchronization = needsSynchronization || Self.isSynchronizationPending
        guard needsSynchronization, !isSynchronizationSuspended else { return }
        enqueueSynchronization(library: library, delay: delay)
    }

    private func enqueueSynchronization(library: MusicLibrary, delay: Duration) {
        self.library = library
        beginBackgroundTaskIfNeeded()

        switch workPhase {
        case .idle:
            beginDebouncedSynchronization(delay: delay)
        case .debouncing:
            pendingTask?.cancel()
            beginDebouncedSynchronization(delay: delay)
        case .running:
            hasQueuedSynchronization = true
        }
    }

    /// Restarts work canceled for an iOS scene transition without performing a
    /// redundant full-library comparison after every foreground activation.
    func resumePendingSynchronization(library: MusicLibrary) {
        // 解除挂起是纯标志位, 立刻生效; 真正的快照由 `synchronizeIfNeeded`
        // 的就绪守卫推迟到发布之后。
        isSynchronizationSuspended = false
        synchronizeIfNeeded(library: library, delay: .zero)
    }

    /// Keep the process alive across the scene-settle delay. Without this
    /// assertion, iOS can suspend the app before the delayed indexing starts.
    func prepareForBackgroundSynchronization() {
        guard needsSynchronization || Self.isSynchronizationPending else { return }
        beginBackgroundTaskIfNeeded()
    }

    /// Retain only the dirty bit while the user is interacting. The next
    /// background resume snapshots the latest library instead of retaining a
    /// large stale copy from an earlier publication.
    func suspendSynchronization() {
        isSynchronizationSuspended = true
        cancelPendingSynchronization()
    }

    /// Stops opportunistic CPU/file work while the app is resigning active.
    /// A running Core Spotlight commit is allowed to finish its current batch;
    /// cancellation is observed before any subsequent batch or manifest save.
    func cancelPendingSynchronization() {
        defer { endBackgroundTaskIfHeld() }
        guard workPhase != .idle else { return }
        persistSynchronizationPending()
        hasQueuedSynchronization = false
        pendingTask?.cancel()

        if workPhase == .debouncing {
            pendingTask = nil
            pendingGeneration = nil
            workPhase = .idle
        }
    }

    private func beginBackgroundTaskIfNeeded() {
        #if os(iOS)
        guard UIApplication.shared.applicationState == .background,
              backgroundTaskID == .invalid else { return }
        let generation = UUID()
        backgroundAssertionGeneration = generation
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "primuse.spotlight") { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.backgroundAssertionGeneration == generation else { return }
                self.suspendSynchronization()
            }
        }
        #endif
    }

    private func endBackgroundTaskIfHeld() {
        #if os(iOS)
        guard backgroundTaskID != .invalid else { return }
        let identifier = backgroundTaskID
        backgroundTaskID = .invalid
        backgroundAssertionGeneration = nil
        UIApplication.shared.endBackgroundTask(identifier)
        #endif
    }

    /// 打开设置页时量一次收录进度:没在建时拿本机记下的清单比对这份曲库,再到系统索引里查一遍
    /// App 自己的条目 —— 清单说写进去了、索引里却没有的,按没收录算,交给下一轮重写(#346)。
    func refreshStatus(library: MusicLibrary) {
        isStatusVisible = true
        guard library.isReady || library.isUsable, workPhase != .running, status.beginMeasuring() else { return }
        let manifestURL = self.manifestURL
        let revision = Self.synchronizationGeneration
        Task.detached(priority: .utility) { [weak self] in
            guard let request = await self?.changeRequest(library: library),
                  let prepared = try? await Self.readChanges(request, contents: [:], since: nil).prepared else {
                await self?.measureAgainLater()
                return
            }
            let state = await self?.recordedClientState()
            let stored = Self.loadManifest(from: manifestURL).map { Self.withLaterWrites($0, manifestURL: manifestURL, clientState: state) }
            let found = await Self.indexedSignatures()
            let wanted = SpotlightIndexPlanner.makePlan(currentRecords: prepared.records, previousManifest: nil,
                                                         schemaVersion: Self.schemaVersion).nextManifest
            let verification = SpotlightIndexVerification.compare(manifest: wanted, found: found)
            let missing = verification.identifiersToRewrite
            if let found { Self.recordLosses(record: stored, found: found, stale: missing, besides: manifestURL) }
            Self.logVerification("status artwork=\(prepared.showsArtwork)", wanted: wanted, found: found, outcome: verification)
            let measured = found.map { SpotlightIndexManifest(schemaVersion: Self.schemaVersion, signaturesByIdentifier: $0) } ?? stored
            let coverage = SpotlightIndexCoverage.measure(wanted: wanted, stored: measured,
                textOnlySuffix: Self.textOnlySignatureSuffix,
                foundIdentifiers: found.map { Set($0.keys) }, isVerified: found != nil)
            await self?.finishStatusMeasurement(
                coverage, needsWriting: !missing.isEmpty, revision: revision, library: library,
                exceedsSongLimit: prepared.exceedsSongLimit
            )
            guard FileLogger.isDiagnosticModeActive, let snapshot = await self?.librarySnapshotPreferringCatalog(library: library) else { return }
            await Self.logSearchDiagnostics(snapshot: snapshot, prepared: prepared, found: found)
        }
    }

    func prepareDiagnosticsForExport(library: MusicLibrary) async {
        guard FileLogger.isDiagnosticModeActive else { return }
        if let diagnosticExportTask {
            await diagnosticExportTask.value
            return
        }
        guard library.isReady || library.isUsable else {
            spotlightDiagnostic("search export skipped reason=library-not-ready")
            return
        }
        guard let snapshot = await librarySnapshotPreferringCatalog(library: library) else {
            spotlightDiagnostic("search export skipped reason=library-not-ready")
            return
        }
        spotlightDiagnostic("search export state songs=\(snapshot.visibleSongCount) limit=\(Self.maxIndexedSongs) phase=\(workPhase) pending=\(Self.isSynchronizationPending)")
        let task = Task.detached(priority: .utility) {
            guard let prepared = Self.prepareSnapshot(snapshot) else { return }
            await Self.logSearchDiagnostics(snapshot: snapshot, prepared: prepared, found: nil, forExport: true)
        }
        diagnosticExportTask = task
        await task.value
        diagnosticExportTask = nil
    }

    private func finishStatusMeasurement(
        _ coverage: SpotlightIndexCoverage?, needsWriting: Bool, revision: Int,
        library: MusicLibrary, exceedsSongLimit: Bool
    ) {
        guard workPhase != .running, status.activity == .measuring else { return status.fillIn(coverage, exceedsSongLimit: exceedsSongLimit) }
        guard revision == Self.synchronizationGeneration else {
            status.finishMeasuring(nil, exceedsSongLimit: exceedsSongLimit)
            if isStatusVisible { refreshStatus(library: library) }
            return
        }
        if needsWriting { persistSynchronizationPending() }
        status.finishMeasuring(coverage, exceedsSongLimit: exceedsSongLimit)
    }

    private func recordedClientState() async -> Data? { await Self.fetchClientState(from: indexConnection.index).data }

    /// 设置页里的「现在建立」。iOS 平时只在退到后台、没在播放时建;点了就在这一页前台接着建,
    /// 离开这一页(`endForegroundSynchronization`)再交回后台。
    func synchronizeNow(library: MusicLibrary) {
        spotlightDiagnostic("sync requested trigger=manual artwork=\(Self.showsArtwork)")
        isForegroundSynchronizationRequested = true
        owesWholeComparison = true
        needsSynchronization = true
        isSynchronizationSuspended = false
        synchronizeIfNeeded(library: library, delay: .zero)
    }

    func endForegroundSynchronization() {
        isStatusVisible = false
        guard isForegroundSynchronizationRequested else { return }
        isForegroundSynchronizationRequested = false
        owesWholeComparison = false
        #if os(iOS)
        // 已经退到后台的那一次交给场景切换照常处理。
        guard UIApplication.shared.applicationState != .background else { return }
        suspendSynchronization()
        #endif
    }

    private nonisolated static func logVerification(_ phase: String, wanted: SpotlightIndexManifest,
        found: [String: String]?, outcome: SpotlightIndexVerification.Outcome) {
        let missing: Int
        let outdated: Int
        if case let .needsRewrite(absent, stale) = outcome { missing = absent.count; outdated = stale.count }
        else { missing = 0; outdated = 0 }
        spotlightDiagnostic("\(phase) desired=\(wanted.signaturesByIdentifier.count) found=\(found?.count ?? -1) missing=\(missing) outdated=\(outdated) legacy=\(found?.values.filter(\.isEmpty).count ?? 0) queryOK=\(found != nil)")
    }

    private nonisolated static let searchDiagnosticGate = SpotlightSearchDiagnosticGate()

    struct SearchDiagnosticSample: Sendable {
        let group: String
        let identifier: String
        let title: String
    }

    struct SearchDiagnosticReport: Sendable {
        let sample: SearchDiagnosticSample
        let stored: SpotlightSearchQueryResult
        let title: SpotlightSearchQueryResult
        let user: SpotlightSearchQueryResult
        let ranked: SpotlightSearchQueryResult
    }

    private nonisolated static func hasVisibleTitleContent(_ value: String) -> Bool {
        value.contains { !$0.isWhitespace && !$0.isNewline }
    }

    nonisolated static func searchDiagnosticSamples(
        songs: [Song], prioritySongIDs: [String]
    ) -> [SearchDiagnosticSample] {
        let byID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var selected: [SearchDiagnosticSample] = []
        var seen: Set<String> = []
        func append(_ song: Song, group: String) {
            guard hasVisibleTitleContent(song.title),
                  seen.insert(song.id).inserted else { return }
            selected.append(SearchDiagnosticSample(group: group, identifier: "song:" + song.id, title: song.title))
        }
        // Replaying a failing song must make it into the next diagnostic export.
        for id in prioritySongIDs {
            if let song = byID[id] { append(song, group: "priority\(selected.count + 1)") }
            if selected.count == 6 { break }
        }
        var groups: [String: Song] = [:]
        for song in songs where hasVisibleTitleContent(song.title) {
            let hasHan = song.title.unicodeScalars.contains { (0x3400...0x9FFF).contains($0.value) }
            let group = hasHan ? "han\(min(4, song.title.count))" : "other"
            if groups[group] == nil || song.id < groups[group]!.id { groups[group] = song }
        }
        for group in groups.keys.sorted() {
            if let song = groups[group] { append(song, group: group) }
        }
        return selected
    }

    nonisolated static func searchDiagnostics(
        for samples: [SearchDiagnosticSample],
        shouldContinue: @Sendable () -> Bool = { !Task.isCancelled }
    ) async -> [SearchDiagnosticReport] {
        guard !samples.isEmpty, shouldContinue() else { return [] }
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        let fields = ["title", "displayName", "keywords", spotlightContentVersionKey().keyName]
        let context = CSSearchQueryContext()
        context.fetchAttributes = fields
        let stored = await diagnosticQuery(
            CSSearchQuery(queryString: "contentType == \"public.audio\"", queryContext: context),
            identifiers: Set(samples.map(\.identifier))
        )
        var reports: [SearchDiagnosticReport] = []
        for sample in samples {
            guard shouldContinue(), ProcessInfo.processInfo.systemUptime < deadline else { break }
            let escaped = sample.title.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let exactContext = CSSearchQueryContext()
            exactContext.fetchAttributes = fields
            let title = await diagnosticQuery(
                CSSearchQuery(queryString: "title == \"\(escaped)\"cd", queryContext: exactContext),
                identifiers: [sample.identifier]
            )
            guard shouldContinue(), ProcessInfo.processInfo.systemUptime < deadline else { break }
            let userContext = CSUserQueryContext()
            userContext.enableRankedResults = false
            userContext.disableSemanticSearch = true
            userContext.maxResultCount = 0
            userContext.fetchAttributes = fields
            let user = await diagnosticQuery(
                CSUserQuery(userQueryString: sample.title, userQueryContext: userContext),
                identifiers: [sample.identifier]
            )
            guard shouldContinue(), ProcessInfo.processInfo.systemUptime < deadline else { break }
            let rankedContext = CSUserQueryContext()
            rankedContext.enableRankedResults = true
            rankedContext.disableSemanticSearch = true
            rankedContext.maxRankedResultCount = 100
            rankedContext.fetchAttributes = fields
            let ranked = await diagnosticQuery(
                CSUserQuery(userQueryString: sample.title, userQueryContext: rankedContext),
                identifiers: [sample.identifier]
            )
            reports.append(SearchDiagnosticReport(sample: sample, stored: stored, title: title, user: user, ranked: ranked))
        }
        return reports
    }

    private nonisolated static func logSearchDiagnostics(
        snapshot: LibrarySnapshot, prepared: PreparedSnapshot, found: [String: String]?, forExport: Bool = false
    ) async {
        guard FileLogger.isDiagnosticModeActive else { return }
        // An explicit export must include fresh results even after a recent status check.
        guard forExport || searchDiagnosticGate.begin() else { return }
        defer { if !forExport { searchDiagnosticGate.end() } }
        let run = String(UUID().uuidString.prefix(8))
        let signatures = Dictionary(prepared.records.map { ($0.identifier, $0.signature) },
                                    uniquingKeysWith: { _, latest in latest })
        let samples = searchDiagnosticSamples(songs: snapshot.songs, prioritySongIDs: snapshot.prioritySongIDs)
        spotlightDiagnostic("search diagnostics begin run=\(run) trigger=\(forExport ? "export" : "status") artwork=\(snapshot.showsArtwork) available=\(CSSearchableIndex.isIndexingAvailable()) samples=\(samples.count) locale=\(Locale.current.identifier) languages=\(Locale.preferredLanguages.joined(separator: ",")) os=\(ProcessInfo.processInfo.operatingSystemVersionString)")
        let reports = await searchDiagnostics(for: samples) { !Task.isCancelled && FileLogger.isDiagnosticModeActive }
        for report in reports {
            let sample = report.sample
            let id = sample.identifier
            let fields = report.stored.items[id]
            let actualTitle = fields?.title
            let actualVersion = fields?.contentVersion
            spotlightDiagnostic("search sample run=\(run) group=\(sample.group) item=\(contentSignature([id]).prefix(12)) titleHash=\(contentSignature([sample.title]).prefix(12)) titleLength=\(sample.title.count) planned=\(signatures[id] != nil) stored=\(fields != nil) versionMatches=\(actualVersion != nil && actualVersion == signatures[id]) readback=\(report.stored.summary(for: id)) titleMatches=\(actualTitle == sample.title) titleBytesMatch=\(actualTitle.map { Array($0.utf8) == Array(sample.title.utf8) } ?? false) actualTitleHash=\(contentSignature([actualTitle]).prefix(12)) actualTitleLength=\(actualTitle?.count ?? -1) displayMatches=\(fields?.displayName == sample.title) keywordMatches=\(fields?.keywords?.contains(sample.title) ?? false) titleQuery=\(report.title.summary(for: id)) userQuery=\(report.user.summary(for: id)) rankedQuery=\(report.ranked.summary(for: id))")
        }
        // Component hashes help distinguish cover changes from text/configuration
        // changes across reports without exporting titles or source identifiers.
        for record in prepared.records.filter({ found?[$0.identifier] != $0.signature }).prefix(forExport ? 0 : 5) {
            guard case let .song(song, artist, cover) = prepared.payloadsByIdentifier[record.identifier] else { continue }
            spotlightDiagnostic("version sample run=\(run) item=\(contentSignature([record.identifier]).prefix(12)) expected=\(record.signature.prefix(12)) actual=\(found?[record.identifier]?.prefix(12) ?? "absent") title=\(contentSignature([song.title]).prefix(12)) artist=\(contentSignature([artist]).prefix(12)) album=\(contentSignature([song.albumTitle]).prefix(12)) config=\(contentSignature([snapshot.artistNameConfiguration.cacheSignature]).prefix(12)) cover=\(contentSignature([cover?.contentIdentifier]).prefix(12)) artwork=\(snapshot.showsArtwork)")
        }
        spotlightDiagnostic("search diagnostics finished run=\(run) trigger=\(forExport ? "export" : "status") completed=\(reports.count) requested=\(samples.count)")
    }

    private nonisolated static func diagnosticMatch(_ query: CSSearchQuery, identifier: String) async -> String {
        await diagnosticQuery(query, identifiers: [identifier]).summary(for: identifier)
    }

    private nonisolated static func diagnosticQuery(
        _ query: CSSearchQuery, identifiers: Set<String>
    ) async -> SpotlightSearchQueryResult {
        await withCheckedContinuation { continuation in
            SpotlightDiagnosticQuery().start(query, identifiers: identifiers, continuation: continuation)
        }
    }

    /// 所有条目统一使用 audio 类型；title 通配符会漏掉没有可分词标题的条目。
    private nonisolated static func indexedSignatures() async -> [String: String]? {
        #if os(tvOS)
        return nil
        #else
        return await withCheckedContinuation { continuation in
            let context = CSSearchQueryContext()
            context.fetchAttributes = [spotlightContentVersionKey().keyName]
            let query = CSSearchQuery(queryString: "contentType == \"public.audio\"", queryContext: context)
            let collector = IndexedSignatureCollector()
            query.foundItemsHandler = { collector.append($0) }
            query.completionHandler = { error in
                _ = query
                if let error {
                    spotlightError("query", error)
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(returning: collector.signatures())
                }
            }
            query.start()
        }
        #endif
    }

    nonisolated static func parse(uniqueIdentifier: String) -> SpotlightItem? {
        let parts = uniqueIdentifier.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        switch String(parts[0]) {
        case "song": return .song(id: String(parts[1]))
        case "album": return .album(id: String(parts[1]))
        case "artist": return .artist(id: String(parts[1]))
        case "playlist": return .playlist(id: String(parts[1]))
        default: return nil
        }
    }

    /// 曲库目录可读时收录的歌从目录选(`selectingCatalogSongs`);专辑、艺人在歌曲模型在内存里时用它的整库数组
    /// (与曲库共用存储,不另拷一份),不在时才从目录按键分页取(`selectingCatalogGroups`,P3 步骤 6c);歌单照旧读
    /// 小状态。目录不可读或读失败时就是 `makeLibrarySnapshot`(只在歌曲模型在内存里时)。
    ///
    /// nil:此刻答不了。调用方是隔了一次任务切换才走到这里的,进来时可用不等于现在还可用;
    /// 答不了时专辑、艺人、歌单都是空的,拿去同步就是把它们从 Spotlight 里全删掉。
    private func librarySnapshotPreferringCatalog(library: MusicLibrary) async -> LibrarySnapshot? {
        self.library = library
        return await Self.librarySnapshotPreferringCatalog(of: library)
    }

    private static func librarySnapshotPreferringCatalog(of library: MusicLibrary) async -> LibrarySnapshot? {
        guard library.isUsable else { return nil }
        let reader: LibraryCatalogReader?
        if let active = LibraryCatalogAccess.reader(for: library) {
            reader = active
        } else {
            reader = await library.catalogReaderCaughtUp()
        }
        guard let reader, let base = await librarySnapshot(of: library) else { return nil }
        do {
            let withSongs = try await selectingCatalogSongs(base, reader: reader)
            return try await selectingCatalogGroups(withSongs, reader: reader)
        } catch {
            if !(error is CancellationError) { spotlightError("catalog selection", error) }
            return nil
        }
    }

    /// 选歌规则见 `LibraryCatalogReader.spotlightSongSelection`。
    /// 选歌放在 `LibraryCatalogReader+SongLookup.swift`,这个文件只碰这一个入口(Spotlight 冒烟测试单独编译本文件)。
    private nonisolated static func selectingCatalogSongs(
        _ base: LibrarySnapshot,
        reader: LibraryCatalogReader
    ) async throws -> LibrarySnapshot {
        let selection = try await reader.spotlightSongSelection(
            prioritySongIDs: base.prioritySongIDs, limit: maxIndexedSongs
        )
        return LibrarySnapshot(
            songs: selection.songs,
            prioritySongIDs: base.prioritySongIDs,
            albums: base.albums,
            artists: base.artists,
            playlists: base.playlists,
            artistNameConfiguration: base.artistNameConfiguration,
            showsArtwork: base.showsArtwork,
            catalogPriorityCount: selection.priorityCount,
            catalogVisibleSongCount: selection.visibleCount
        )
    }

    /// 一页取多少个专辑 / 艺人。
    nonisolated static let catalogGroupPageSize = 2_000

    /// 可见的专辑与艺人从目录按键分页取(与内存里的 `visibleAlbums` / `visibleArtists` 同一份),在读者池上读,
    /// 不在主线程上、也不经整库数组。只在歌曲模型不在内存里时走;取来的值只在这一轮同步期间拿着,同步完就放掉
    /// (连同 `prepareSnapshot` 里引用它们的待写条目)。
    private nonisolated static func selectingCatalogGroups(
        _ base: LibrarySnapshot,
        reader: LibraryCatalogReader
    ) async throws -> LibrarySnapshot {
        let albumKeys = try await reader.albumKeyList(visibleOnly: true).keys
        var albums: [Album] = []
        albums.reserveCapacity(albumKeys.count)
        for start in stride(from: 0, to: albumKeys.count, by: catalogGroupPageSize) {
            try Task.checkCancellation()
            let page = Array(albumKeys[start..<min(albumKeys.count, start + catalogGroupPageSize)])
            albums += try await reader.albums(keys: page)
            await LibraryPasses.restInBackground()
        }
        let artistKeys = try await reader.artistKeyList(visibleOnly: true).keys
        var artists: [Artist] = []
        artists.reserveCapacity(artistKeys.count)
        for start in stride(from: 0, to: artistKeys.count, by: catalogGroupPageSize) {
            try Task.checkCancellation()
            let page = Array(artistKeys[start..<min(artistKeys.count, start + catalogGroupPageSize)])
            artists += try await reader.artists(keys: page)
            await LibraryPasses.restInBackground()
        }
        return LibrarySnapshot(
            songs: base.songs,
            prioritySongIDs: base.prioritySongIDs,
            albums: albums,
            artists: artists,
            playlists: base.playlists,
            artistNameConfiguration: base.artistNameConfiguration,
            showsArtwork: base.showsArtwork,
            catalogPriorityCount: base.catalogPriorityCount,
            catalogVisibleSongCount: base.catalogVisibleSongCount
        )
    }

    /// 歌单名单与可见歌数要按 id 读目录,在主线程外读(DL9:以前在主线程上逐张数,37 万首的真机上退到后台时主线程被卡
    /// 5.7 秒、随后进程被结束)。nil:被取消。
    static func librarySnapshot(of library: MusicLibrary) async -> LibrarySnapshot? {
        guard let playlists = await library.spotlightPlaylistsOffTheMain(),
              let counts = await library.songCountsOffTheMain(forPlaylists: playlists.map(\.id)) else { return nil }
        let playlistSummaries = playlists.map { PlaylistSummary(id: $0.id, name: $0.name, songCount: counts[$0.id] ?? 0) }
        let prioritySongIDs = library.recentPlaybackSongIDsForSync
            + library.songIDs(forPlaylist: MusicLibrary.likedSongsPlaylistID)
        return LibrarySnapshot(
            songs: [],
            prioritySongIDs: prioritySongIDs,
            albums: [],
            artists: [],
            playlists: playlistSummaries,
            artistNameConfiguration: library.artistNameConfiguration,
            showsArtwork: Self.showsArtwork
        )
    }

    #if DEBUG
    static func preparedRecordsForTesting(library: MusicLibrary, catalogGroups: Bool) async -> [String: String]? {
        _ = catalogGroups
        guard let reader = LibraryCatalogAccess.reader(for: library) else { return nil }
        do {
            guard let base = await librarySnapshot(of: library) else { return nil }
            let withSongs = try await selectingCatalogSongs(base, reader: reader)
            let snapshot = try await selectingCatalogGroups(withSongs, reader: reader)
            return preparedRecordSignatures(snapshot)
        } catch {
            return nil
        }
    }

    /// 测试:生产路径(`librarySnapshotPreferringCatalog(of:)`)这一轮要发布的条目。
    static func productionRecordsForTesting(library: MusicLibrary) async -> [String: String]? {
        guard let snapshot = await librarySnapshotPreferringCatalog(of: library) else { return nil }
        return preparedRecordSignatures(snapshot)
    }

    private static func preparedRecordSignatures(_ snapshot: LibrarySnapshot) -> [String: String]? {
        guard let prepared = prepareSnapshot(snapshot) else { return nil }
        return Dictionary(
            prepared.records.map { ($0.identifier, $0.signature) },
            uniquingKeysWith: { first, _ in first }
        )
    }
    #endif

    private func beginDebouncedSynchronization(delay: Duration) {
        let generation = UUID()
        let synchronizationRevision = Self.synchronizationGeneration
        let manifestURL = self.manifestURL
        let thumbnailDirectoryURL = self.thumbnailDirectoryURL
        let status = self.status
        let connection = self.indexConnection!
        let journal = self.recoveryJournal
        pendingGeneration = generation
        workPhase = .debouncing

        pendingTask = Task.detached(priority: .background) { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled, await self?.transitionToRunning(generation: generation) == true else { return }

            let recovery = journal.request
            let losses = SpotlightIndexLosses.load(from: Self.lossesURL(besides: manifestURL))
            var succeeded = false
            var answered = false
            let request = await self?.changeRequest()
            if let request {
                let answer = request.isManual ? nil : await Self.synchronizeChanges(
                    request, losses: losses, recovery: recovery, journal: journal, manifestURL: manifestURL,
                    thumbnailDirectoryURL: thumbnailDirectoryURL, status: status, connection: connection
                )
                if let answer {
                    succeeded = answer
                    answered = answer
                } else if !Task.isCancelled, let everything = await Self.readEverything(request) {
                    spotlightDiagnostic("sync compares everything manual=\(request.isManual) system=\(recovery != nil)")
                    succeeded = await Self.performSynchronization(
                        prepared: everything.prepared,
                        manifestURL: manifestURL,
                        thumbnailDirectoryURL: thumbnailDirectoryURL,
                        status: status,
                        missingFromIndex: losses,
                        recovery: recovery,
                        connection: connection,
                        ledger: everything.ledger
                    )
                    if succeeded { Self.settle(losses: losses, recovery: nil, journal: journal, besides: manifestURL) }
                }
            }
            if succeeded, !answered, let recovery {
                do { succeeded = try journal.complete(revision: recovery.revision) }
                catch { spotlightError("complete system reindex", error); succeeded = false }
            }
            await self?.finishSynchronization(
                generation: generation,
                synchronizationRevision: synchronizationRevision,
                succeeded: succeeded, waitsForLibrary: succeeded ? false : await self?.isLibrarySettling() ?? false
            )
            await self?.measureIfBlank()
        }
    }

    private func changeRequest() async -> ChangeRequest? {
        guard !isSynchronizationSuspended, let library else { return nil }
        return await changeRequest(library: library, isManual: owesWholeComparison)
    }

    private func transitionToRunning(generation: UUID) -> Bool {
        guard pendingGeneration == generation, workPhase == .debouncing else { return false }
        workPhase = .running
        status.beginIndexing()
        return true
    }

    private func finishSynchronization(
        generation: UUID,
        synchronizationRevision completedRevision: Int,
        succeeded: Bool, waitsForLibrary: Bool
    ) {
        guard pendingGeneration == generation else { return }
        pendingTask = nil
        pendingGeneration = nil
        workPhase = .idle
        status.finishIndexing()
        if succeeded { owesWholeComparison = false }

        if isSynchronizationSuspended {
            hasQueuedSynchronization = false
            persistSynchronizationPending()
            endBackgroundTaskIfHeld()
            return
        }

        if hasQueuedSynchronization {
            hasQueuedSynchronization = false
            needsSynchronization = true
            beginDebouncedSynchronization(
                delay: Self.followUpDebounceDuration
            )
        } else {
            if succeeded, completedRevision == Self.synchronizationGeneration {
                Self.defaults.set(
                    completedRevision,
                    forKey: Self.completedSynchronizationGenerationKey
                )
                Self.defaults.set(Self.schemaVersion, forKey: Self.completedSchemaVersionKey)
                Self.defaults.set(Self.selectionVersion, forKey: Self.completedSelectionVersionKey)
                Self.defaults.set(Date().timeIntervalSinceReferenceDate + SpotlightIndexLedger.reviewInterval, forKey: Self.reviewDueKey)
                needsSynchronization = false
                Self.defaults.set(false, forKey: Self.synchronizationPendingKey)
            } else {
                persistSynchronizationPending()
                // 曲库正在整理专辑与艺人,此刻的不全:过一会儿再来。
                if waitsForLibrary {
                    beginDebouncedSynchronization(delay: isForegroundSynchronizationRequested ? .seconds(3) : .seconds(60))
                }
            }
            endBackgroundTaskIfHeld()
        }
    }

    private func persistSynchronizationPending() {
        needsSynchronization = true
        Self.persistLibraryChangePending()
    }

    private nonisolated static func performSynchronization(
        prepared: PreparedSnapshot,
        manifestURL: URL,
        thumbnailDirectoryURL: URL,
        status: SpotlightIndexStatus,
        missingFromIndex: Set<String> = [],
        recovery: SpotlightIndexRecoveryRequest? = nil,
        connection: SpotlightIndexConnection? = nil,
        ledger: SpotlightIndexLedger? = nil,
        querySignatures: @Sendable () async -> [String: String]? = { await indexedSignatures() }
    ) async -> Bool {
        guard canPerformIndexing, !Task.isCancelled else {
            spotlightDiagnostic("sync deferred cancelled=\(Task.isCancelled) deviceAllows=\(canPerformIndexing)")
            if !Task.isCancelled { await status.holdByDevice() }
            return false
        }

        do {
            try FileManager.default.createDirectory(
                at: manifestURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.createDirectory(
                at: thumbnailDirectoryURL,
                withIntermediateDirectories: true
            )
        } catch {
            spotlightError("cache setup", error)
            return false
        }

        guard !Task.isCancelled else { return false }
        let savedManifest = loadManifest(from: manifestURL)
        let index = connection?.index ?? CSSearchableIndex(name: kSpotlightIndexName)
        let clientStateResult = await fetchClientState(from: index)
        if let error = clientStateResult.error {
            // A transiently unavailable index is not evidence that its contents
            // are stale. Defer instead of turning a read failure into a rebuild.
            spotlightError("client-state fetch", error)
            return false
        }
        // The ledger may vouch for a manifest saved just before its client state could be committed.
        let clientStateMatches = currentLedger(besides: manifestURL, clientState: clientStateResult.data) != nil
            || clientStateResult.data == savedManifest.map(clientState(for:))
        let storedManifest = savedManifest.map { withLaterWrites($0, manifestURL: manifestURL, clientState: clientStateResult.data) }
        let forceFullRebuild = storedManifest != nil && !clientStateMatches
        // Nothing stored survives a rebuild, so there is nothing to ask the system for.
        let initiallyFound = storedManifest == nil || forceFullRebuild ? nil : await querySignatures()
        await LibraryPasses.restInBackground()
        guard !Task.isCancelled else { return false }
        let (previousManifest, plan) = SpotlightIndexPlanner.synchronizationPlan(
            currentRecords: prepared.records, storedManifest: storedManifest,
            schemaVersion: schemaVersion, forceFullRebuild: forceFullRebuild, found: initiallyFound,
            rewriteHints: missingFromIndex, recovery: recovery,
            isManagedIdentifier: { parse(uniqueIdentifier: $0) != nil }
        )
        let wanted = plan.nextManifest
        let verification = SpotlightIndexVerification.compare(manifest: wanted, found: initiallyFound)
        logVerification("before sync artwork=\(prepared.showsArtwork)", wanted: wanted, found: initiallyFound, outcome: verification)
        spotlightDiagnostic("plan desired=\(prepared.records.count) upsert=\(plan.identifiersToUpsert.count) delete=\(plan.identifiersToDelete.count) full=\(plan.requiresFullRebuild) artwork=\(prepared.showsArtwork) clientStateMatches=\(clientStateMatches)")

        if plan.isEmpty, !plan.requiresFullRebuild {
            spotlightDiagnostic("no writes needed queryOK=\(initiallyFound != nil)")
            let verified = initiallyFound.map {
                SpotlightIndexVerification.compare(manifest: plan.nextManifest, found: $0) == .consistent
            } ?? false
            var settledState = clientStateResult.data
            if verified, savedManifest?.signaturesByIdentifier != plan.nextManifest.signaturesByIdentifier {
                do {
                    try saveManifest(plan.nextManifest, to: manifestURL)
                    settledState = clientState(for: plan.nextManifest)
                    try await applyBatch(to: index, deletingIdentifiers: [], searchableItems: [],
                                         clientState: clientState(for: plan.nextManifest))
                } catch {
                    spotlightError("save query-confirmed checkpoint", error)
                    return false
                }
            }
            if verified, let settledState { save(ledger?.restarted(clientState: settledState), besides: manifestURL) }
            let shown = coverage(of: plan, stored: previousManifest, alreadyFound: initiallyFound, found: initiallyFound)
            await status.report(shown, isIndexing: false, exceedsSongLimit: prepared.exceedsSongLimit)
            return verified
        }
        return await write(
            plan, payloads: prepared.payloadsByIdentifier, over: previousManifest, alreadyFound: initiallyFound,
            resumesRecovery: recovery != nil, exceedsSongLimit: prepared.exceedsSongLimit,
            bookkeeping: ledger.map { Bookkeeping(finished: $0) }, to: index, manifestURL: manifestURL,
            thumbnailDirectoryURL: thumbnailDirectoryURL, status: status, querySignatures: querySignatures
        )
    }

    /// What the settings page shows while and after a plan is written.
    private nonisolated static func coverage(
        of plan: SpotlightIndexPlan, stored: SpotlightIndexManifest?, alreadyFound: [String: String]?, found: [String: String]?
    ) -> SpotlightIndexCoverage {
        var available = found.map { Set($0.keys) }
        if available == nil {
            available = Set((stored?.signaturesByIdentifier ?? [:]).compactMap { $0.value.isEmpty ? nil : $0.key })
            if !plan.requiresFullRebuild { available?.formUnion((alreadyFound ?? [:]).keys) }
        }
        return SpotlightIndexCoverage.measure(
            wanted: plan.nextManifest,
            stored: found.map { SpotlightIndexManifest(schemaVersion: schemaVersion, signaturesByIdentifier: $0) } ?? stored,
            textOnlySuffix: textOnlySignatureSuffix,
            foundIdentifiers: available,
            isVerified: found.map { Set(plan.identifiersToDelete).isDisjoint(with: $0.keys) } ?? false
        )
    }

    /// Writes a plan batch by batch, saving progress as it goes. Whole plans keep it in the manifest and are
    /// confirmed by a query; a few changes to a large index keep it in the ledger and leave both alone.
    nonisolated static func write(
        _ plan: SpotlightIndexPlan,
        payloads: [String: IndexPayload],
        over previousManifest: SpotlightIndexManifest?,
        alreadyFound initiallyFound: [String: String]? = nil,
        resumesRecovery: Bool = false,
        exceedsSongLimit: Bool,
        bookkeeping: Bookkeeping?,
        to index: CSSearchableIndex,
        manifestURL: URL,
        thumbnailDirectoryURL: URL,
        status: SpotlightIndexStatus,
        whenRecorded: () -> Void = {},
        querySignatures: @Sendable () async -> [String: String]? = { await indexedSignatures() }
    ) async -> Bool {
        var ledger = bookkeeping?.underway
        var lastReport = ContinuousClock.now
        /// 设置页上的进度:每写完一批报一次,最多半秒一次。只写几条时总数没变,不报。
        func report(
            _ stored: SpotlightIndexManifest?,
            indexing: Bool,
            force: Bool = false,
            found: [String: String]? = nil
        ) async {
            guard bookkeeping?.underway == nil, force || ContinuousClock.now - lastReport >= .milliseconds(500) else { return }
            lastReport = .now
            let shown = coverage(of: plan, stored: stored, alreadyFound: initiallyFound, found: found)
            await status.report(shown, isIndexing: indexing, exceedsSongLimit: exceedsSongLimit)
        }
        await report(plan.requiresFullRebuild ? nil : previousManifest, indexing: true, force: true)

        guard canPerformIndexing, !Task.isCancelled else { return false }
        let pendingState = Data("v\(schemaVersion):pending".utf8)
        let signatures = plan.nextManifest.signaturesByIdentifier

        // Progress survives an interruption: the manifest on disk and the
        // index's client state always describe the same checkpoint, so the
        // next run plans from it instead of wiping the index and starting
        // over (which, in 30-second background windows, never got past the
        // first few hundred items).
        var progress = SpotlightIndexCheckpoint(plan: plan, previousManifest: previousManifest)
        var checkpointState = ledger?.clientState ?? pendingState
        var hasUnsavedProgress = false
        var lastCheckpoint = ContinuousClock.now

        func saveCheckpoint() async throws {
            if ledger != nil {
                ledger?.note(plan.identifiersToUpsert + plan.identifiersToDelete, contents: progress.signaturesByIdentifier)
                try ledger?.save(to: ledgerURL(besides: manifestURL))
                hasUnsavedProgress = false
                lastCheckpoint = .now
                return
            }
            let manifest = progress.manifest
            try saveManifest(manifest, to: manifestURL)
            let state = clientState(for: manifest)
            try await applyBatch(
                to: index,
                deletingIdentifiers: [],
                searchableItems: [],
                clientState: state
            )
            // 清单里已经有后来写的那些了。
            if checkpointState == pendingState { save(nil, besides: manifestURL) }
            checkpointState = state
            hasUnsavedProgress = false
            lastCheckpoint = .now
        }

        func saveCheckpointIfDue() async throws {
            guard hasUnsavedProgress,
                  ContinuousClock.now - lastCheckpoint >= checkpointInterval else { return }
            try await saveCheckpoint()
        }

        /// Stops at a batch boundary, keeping what has been committed so far.
        func stop() async -> Bool {
            if hasUnsavedProgress {
                do {
                    try await saveCheckpoint()
                } catch {
                    spotlightError("checkpoint", error)
                }
            }
            spotlightDiagnostic("sync paused; checkpoint retained")
            await report(progress.manifest, indexing: false, force: true)
            if !canPerformIndexing { await status.holdByDevice() }
            return false
        }

        defer {
            if !plan.identifiersToUpsert.isEmpty || !plan.identifiersToDelete.isEmpty {
                malloc_zone_pressure_relief(nil, 0)
            }
        }
        do {
            if plan.requiresFullRebuild {
                // Mark the named index dirty before clearing it. If the app is
                // suspended after deletion but before the first checkpoint,
                // the next launch will detect the mismatch and recover again.
                try await applyBatch(
                    to: index,
                    deletingIdentifiers: [],
                    searchableItems: [],
                    clientState: pendingState
                )
                guard canPerformIndexing, !Task.isCancelled else { return false }
                // Index names partition client state, not domain deletions.
                // This also removes legacy items; never repeat it after upserts.
                try await deleteDomains(kSpotlightDomains, from: index)
            }
            // Everything this run is about to touch is recorded as unconfirmed
            // before the first change reaches the index.
            try await saveCheckpoint()
            whenRecorded()

            var deleteCursor = 0
            while deleteCursor < plan.identifiersToDelete.count {
                guard canPerformIndexing, !Task.isCancelled else { return await stop() }
                let end = min(
                    deleteCursor + maxDeletesPerBatch,
                    plan.identifiersToDelete.count
                )
                let identifiers = Array(plan.identifiersToDelete[deleteCursor..<end])
                try await applyBatch(
                    to: index,
                    deletingIdentifiers: identifiers,
                    searchableItems: [],
                    clientState: checkpointState
                )
                progress.confirmDeleted(identifiers)
                hasUnsavedProgress = true
                deleteCursor = end
                await report(progress.manifest, indexing: true)
                try await saveCheckpointIfDue()
                guard await pauseBetweenBatches() else { return await stop() }
            }

            var deferredThumbnails: [String] = []
            for pass in [ThumbnailPass.cachedOnly, .generating] {
                let identifiers = pass == .cachedOnly ? plan.identifiersToUpsert : deferredThumbnails
                var upsertCursor = 0
                while upsertCursor < identifiers.count {
                    guard canPerformIndexing, !Task.isCancelled else { return await stop() }
                    var searchableItems: [CSSearchableItem] = []
                    searchableItems.reserveCapacity(maxItemsPerBatch)
                    var confirmed: [String: String] = [:]
                    var thumbnailCacheMissCount = 0

                    var missingPayload = false
                    autoreleasepool {
                        while upsertCursor < identifiers.count,
                              searchableItems.count < maxItemsPerBatch,
                              thumbnailCacheMissCount < maxThumbnailCacheMissesPerBatch {
                            let identifier = identifiers[upsertCursor]
                            if resumesRecovery, pass == .cachedOnly, progress.needsOnlyThumbnail(for: identifier) {
                                deferredThumbnails.append(identifier)
                                upsertCursor += 1
                                continue
                            }
                            guard let payload = payloads[identifier],
                                  let signature = signatures[identifier] else {
                                spotlightDiagnostic("payload missing; sync remains pending")
                                missingPayload = true
                                break
                            }
                            let item = makeSearchableItem(
                                payload: payload,
                                thumbnailPass: pass,
                                thumbnailDirectoryURL: thumbnailDirectoryURL
                            )
                            // The library's explicit deletion plan owns their lifetime.
                            item.searchableItem.expirationDate = .distantFuture
                            searchableItems.append(item.searchableItem)
                            switch item.thumbnail {
                            case .deferred:
                                deferredThumbnails.append(identifier)
                                confirmed[identifier] = signature + textOnlySignatureSuffix
                            case .generated:
                                thumbnailCacheMissCount += 1
                                confirmed[identifier] = signature
                            case .none, .attached:
                                confirmed[identifier] = signature
                            }
                            item.searchableItem.attributeSet.setValue(confirmed[identifier]! as NSString, forCustomKey: spotlightContentVersionKey())
                            upsertCursor += 1
                        }
                    }
                    if missingPayload {
                        return false
                    }
                    if searchableItems.isEmpty { continue }

                    try await applyBatch(
                        to: index,
                        deletingIdentifiers: [],
                        searchableItems: searchableItems,
                        clientState: checkpointState
                    )
                    progress.confirmIndexed(confirmed)
                    hasUnsavedProgress = true
                    await report(progress.manifest, indexing: true)
                    try await saveCheckpointIfDue()
                    guard await pauseBetweenBatches() else { return await stop() }
                }
            }

            guard canPerformIndexing, !Task.isCancelled else { return await stop() }
            try await saveCheckpoint()
            guard progress.manifest == plan.nextManifest else {
                // Still a truthful checkpoint: the next run plans the rest.
                spotlightDiagnostic("checkpoint differs from plan; sync remains pending")
                return false
            }
            if var ledger, let bookkeeping {
                ledger.finish(as: bookkeeping.finished)
                try ledger.save(to: ledgerURL(besides: manifestURL))
                spotlightDiagnostic("changes written upsert=\(plan.identifiersToUpsert.count) delete=\(plan.identifiersToDelete.count)")
                return true
            }
            // 批次提交并不代表查询已可见。只等待查询收敛，不在等待期间重复写入。
            let deletedIdentifiers = Set(plan.identifiersToDelete)
            func isVerified(_ found: [String: String]) -> Bool {
                SpotlightIndexVerification.compare(manifest: plan.nextManifest, found: found) == .consistent
                    && deletedIdentifiers.isDisjoint(with: found.keys)
            }
            var found: [String: String]?
            for attempt in 0..<3 {
                guard !Task.isCancelled else { return await stop() }
                found = await querySignatures()
                logVerification("after write attempt=\(attempt + 1)", wanted: plan.nextManifest, found: found,
                                outcome: SpotlightIndexVerification.compare(manifest: plan.nextManifest, found: found))
                if let found,
                   isVerified(found) {
                    await report(progress.manifest, indexing: false, force: true, found: found)
                    spotlightDiagnostic("write verified items=\(found.count)")
                    break
                }
                if attempt < 2 { try await Task.sleep(for: .milliseconds(400 * (attempt + 1))) }
            }
            guard !Task.isCancelled else { return await stop() }
            if let found {
                let rewrite = SpotlightIndexVerification.compare(manifest: plan.nextManifest, found: found).identifiersToRewrite
                let undeleted = deletedIdentifiers.intersection(found.keys)
                let retry = rewrite.union(undeleted)
                if !retry.isEmpty {
                    progress.confirmIndexed(Dictionary(uniqueKeysWithValues: retry.map { ($0, SpotlightIndexCheckpoint.unconfirmedSignature) }))
                    try await saveCheckpoint()
                    await report(progress.manifest, indexing: false, force: true, found: found)
                    spotlightDiagnostic("verification pending rewrite=\(rewrite.count) undeleted=\(undeleted.count); checkpoint retained")
                    return false
                }
            }
            guard let found,
                  isVerified(found) else {
                // A failed query cannot confirm that acknowledged deletions took effect.
                if !deletedIdentifiers.isEmpty {
                    progress.confirmIndexed(Dictionary(uniqueKeysWithValues: deletedIdentifiers.map {
                        ($0, SpotlightIndexCheckpoint.unconfirmedSignature)
                    }))
                    try await saveCheckpoint()
                }
                await report(progress.manifest, indexing: false, force: true)
                spotlightDiagnostic("write awaits system verification")
                return false
            }
            spotlightDiagnostic(
                "synchronized: upsert=\(plan.identifiersToUpsert.count) delete=\(plan.identifiersToDelete.count) thumbnails=\(deferredThumbnails.count) full=\(plan.requiresFullRebuild)"
            )
            if let bookkeeping { save(bookkeeping.finished.restarted(clientState: checkpointState), besides: manifestURL) }
            return true
        } catch {
            spotlightError("synchronization", error)
            return false
        }
    }

    /// Resolves a cover the artwork store already holds; nothing is fetched.
    /// Source-relative and remote references fall back to the song's own
    /// mirror, which the app writes once it has shown that cover.
    nonisolated static func coverSource(
        reference: String?,
        songID: String?,
        availableFileNames: Set<String>?,
        identities: inout [String: String?]
    ) -> CoverSource? {
        var candidates: [String] = []
        if let reference, !reference.isEmpty { candidates.append(reference) }
        if let songID {
            candidates.append(MetadataAssetStore.shared.expectedCoverFileName(for: songID))
        }
        for fileName in candidates {
            // A cover the user picked lives outside that directory.
            if let availableFileNames, !availableFileNames.contains(fileName), StoredArtworkOrigin.resolve(fileName) != .selected { continue }
            let identity: String?
            if let cached = identities[fileName] {
                identity = cached
            } else {
                identity = MetadataAssetStore.shared.coverContentIdentifier(named: fileName)
                identities.updateValue(identity, forKey: fileName)
            }
            if let identity {
                return CoverSource(fileName: fileName, contentIdentifier: identity)
            }
        }
        return nil
    }

    /// Most server songs have no local cover. One directory walk avoids
    /// opening a missing file for every song in each short background window.
    nonisolated static func availableCoverFileNames() -> Set<String>? {
        guard let files = FileManager.default.enumerator(
            atPath: MetadataAssetStore.shared.artworkDirectoryURL.path
        ) else { return nil }
        return Set(files.compactMap { $0 as? String })
    }

    private nonisolated static func prepareSnapshot(
        _ snapshot: LibrarySnapshot
    ) -> PreparedSnapshot? {
        // Already chosen, priority songs first (`LibraryCatalogReader.spotlightSongSelection`).
        let songs = snapshot.songs, priorityCount = snapshot.catalogPriorityCount ?? 0
        let songsByAlbum = Dictionary(grouping: songs, by: \.albumID)
        let albums = snapshot.albums.filter { album in
            guard album.songCount == 1,
                  let members = songsByAlbum[album.id], members.count == 1,
                  let song = members.first, song.isPlayable else { return true }
            return !repeatsOnlySong(albumTitle: album.title, songTitle: song.title)
        }
        let totalCount = songs.count
            + albums.count
            + snapshot.artists.count
            + snapshot.playlists.count
        var records: [SpotlightIndexRecord] = []
        records.reserveCapacity(totalCount)
        var payloads: [String: IndexPayload] = [:]
        payloads.reserveCapacity(totalCount)
        var coverIdentities: [String: String?] = [:]
        let showsArtwork = snapshot.showsArtwork
        let availableFileNames = showsArtwork ? availableCoverFileNames() : nil

        func append(_ entry: IndexEntry) {
            records.append(entry.record)
            payloads[entry.record.identifier] = entry.payload
        }

        func appendSong(_ song: Song) {
            append(songEntry(song, content: snapshot, availableFileNames: availableFileNames, identities: &coverIdentities))
        }

        // Write order: the songs people search first, then the few albums,
        // artists and playlists, then the rest of the songs.
        for (offset, song) in songs[..<priorityCount].enumerated() {
            if offset.isMultiple(of: 256), Task.isCancelled { return nil }
            appendSong(song)
        }

        for album in albums {
            let identifier = "album:\(album.id)"
            let cover = showsArtwork
                ? coverSource(
                    reference: album.coverArtPath,
                    songID: nil,
                    availableFileNames: availableFileNames,
                    identities: &coverIdentities
                )
                : nil
            records.append(SpotlightIndexRecord(
                identifier: identifier,
                signature: contentSignature([album.title, album.artistName, cover?.contentIdentifier])
            ))
            payloads[identifier] = .album(album, cover: cover)
        }

        let artistSubtitle = String(localized: "spotlight_artist_subtitle")
        for artist in snapshot.artists { append(artistEntry(artist, subtitle: artistSubtitle)) }
        for playlist in snapshot.playlists { append(playlistEntry(playlist)) }

        for (offset, song) in songs[priorityCount...].enumerated() {
            if offset.isMultiple(of: 256), Task.isCancelled { return nil }
            appendSong(song)
        }

        return PreparedSnapshot(
            records: records, payloadsByIdentifier: payloads,
            exceedsSongLimit: snapshot.visibleSongCount > maxIndexedSongs,
            showsArtwork: snapshot.showsArtwork
        )
    }

    private nonisolated static func makeSearchableItem(
        payload: IndexPayload,
        thumbnailPass: ThumbnailPass,
        thumbnailDirectoryURL: URL
    ) -> (searchableItem: CSSearchableItem, thumbnail: ThumbnailOutcome) {
        switch payload {
        case let .song(song, artistDisplayName, cover):
            let attrs = searchableSongAttributes(song, artistDisplayName: artistDisplayName)
            let thumbnail = attachThumbnail(
                cover,
                to: attrs,
                pass: thumbnailPass,
                directoryURL: thumbnailDirectoryURL
            )
            return (
                CSSearchableItem(
                    uniqueIdentifier: "song:\(song.id)",
                    domainIdentifier: kSongDomain,
                    attributeSet: attrs
                ),
                thumbnail
            )

        case let .album(album, cover):
            let attrs = CSSearchableItemAttributeSet(contentType: .audio)
            attrs.title = album.title
            attrs.displayName = album.title
            attrs.album = album.title
            attrs.artist = album.artistName
            attrs.contentDescription = album.artistName ?? ""
            attrs.keywords = [album.title, album.artistName].compactMap { $0 }
            let thumbnail = attachThumbnail(
                cover,
                to: attrs,
                pass: thumbnailPass,
                directoryURL: thumbnailDirectoryURL
            )
            return (
                CSSearchableItem(
                    uniqueIdentifier: "album:\(album.id)",
                    domainIdentifier: kAlbumDomain,
                    attributeSet: attrs
                ),
                thumbnail
            )

        case let .artist(artist):
            let attrs = CSSearchableItemAttributeSet(contentType: .audio)
            attrs.title = artist.name
            attrs.displayName = artist.name
            attrs.artist = artist.name
            attrs.contentDescription = String(localized: "spotlight_artist_subtitle")
            attrs.keywords = [artist.name]
            return (
                CSSearchableItem(
                    uniqueIdentifier: "artist:\(artist.id)",
                    domainIdentifier: kArtistDomain,
                    attributeSet: attrs
                ),
                .none
            )

        case let .playlist(playlist):
            let attrs = CSSearchableItemAttributeSet(contentType: .audio)
            attrs.title = playlist.name
            attrs.displayName = playlist.name
            attrs.contentDescription = String(
                format: String(localized: "spotlight_playlist_subtitle_format"),
                playlist.songCount
            )
            attrs.keywords = [playlist.name]
            return (
                CSSearchableItem(
                    uniqueIdentifier: "playlist:\(playlist.id)",
                    domainIdentifier: kPlaylistDomain,
                    attributeSet: attrs
                ),
                .none
            )
        }
    }

    nonisolated static func searchableSongAttributes(
        _ song: Song, artistDisplayName: String?
    ) -> CSSearchableItemAttributeSet {
        let attrs = CSSearchableItemAttributeSet(contentType: .audio)
        attrs.title = song.title
        attrs.displayName = song.title
        attrs.album = song.albumTitle
        attrs.artist = artistDisplayName
        attrs.contentDescription = [artistDisplayName, song.albumTitle].compactMap { $0 }.joined(separator: " — ")
        attrs.keywords = [song.title, artistDisplayName, song.albumTitle].compactMap { $0 }
        if song.duration > 0 { attrs.duration = NSNumber(value: song.duration) }
        return attrs
    }

    /// Spotlight renders results in its own process, which cannot open files
    /// in the app container, so the thumbnail travels as data. A thumbnailURL
    /// into Application Support showed only the generic icon.
    private nonisolated static func attachThumbnail(
        _ cover: CoverSource?,
        to attrs: CSSearchableItemAttributeSet,
        pass: ThumbnailPass,
        directoryURL: URL
    ) -> ThumbnailOutcome {
        guard let cover else { return .none }
        let url = thumbnailURL(for: cover, directoryURL: directoryURL)
        if let data = try? Data(contentsOf: url), !data.isEmpty {
            attrs.thumbnailData = data
            return .attached
        }
        guard pass == .generating else { return .deferred }
        // A cover that cannot be decoded stays without a thumbnail until it
        // changes; retrying it every run would only repeat the failure.
        if let data = makeThumbnail(for: cover, at: url) {
            attrs.thumbnailData = data
        }
        return .generated
    }

    private nonisolated static func thumbnailURL(
        for cover: CoverSource,
        directoryURL: URL
    ) -> URL {
        let cacheKey = SHA256.hash(data: Data(cover.contentIdentifier.utf8))
            .prefix(20)
            .map { String(format: "%02x", $0) }
            .joined()
        return directoryURL.appendingPathComponent("\(cacheKey).jpg")
    }

    /// Writes a persistent 128 px JPEG keyed by the cover's content identity.
    /// Builds decode at most eight new covers per batch; later runs and
    /// metadata-only updates read the cached file.
    private nonisolated static func makeThumbnail(for cover: CoverSource, at url: URL) -> Data? {
        let encoded: Data? = autoreleasepool {
            guard let raw = MetadataAssetStore.shared.readCoverData(named: cover.fileName),
                  !ArtworkImageCompatibility.hasRedundantJPEGSampling(raw) else {
                return nil
            }
            let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(raw as CFData, sourceOptions) else {
                return nil
            }
            let thumbnailOptions = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: 128,
            ] as CFDictionary
            guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(
                source,
                0,
                thumbnailOptions
            ) else {
                return nil
            }
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(
                output,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            ) else {
                return nil
            }
            CGImageDestinationAddImage(destination, thumbnail, [
                kCGImageDestinationLossyCompressionQuality: 0.7,
            ] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { return nil }
            return output as Data
        }
        guard let encoded else { return nil }
        do {
            try encoded.write(to: url, options: .atomic)
        } catch {
            spotlightError("thumbnail cache write", error)
        }
        return encoded
    }

    private nonisolated static func applyBatch(
        to index: CSSearchableIndex,
        deletingIdentifiers: [String],
        searchableItems: [CSSearchableItem],
        clientState: Data
    ) async throws {
        enqueueBatchMutations(
            to: index,
            deletingIdentifiers: deletingIdentifiers,
            searchableItems: searchableItems
        )
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, any Error>) in
            index.endBatch(withClientState: clientState) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    /// The completion-handler variants are intentional inside a Core Spotlight
    /// batch: mutations are enqueued synchronously, and the single awaited
    /// commit point is `endBatch` below.
    private nonisolated static func enqueueBatchMutations(
        to index: CSSearchableIndex,
        deletingIdentifiers: [String],
        searchableItems: [CSSearchableItem]
    ) {
        index.beginBatch()
        if !deletingIdentifiers.isEmpty {
            index.deleteSearchableItems(
                withIdentifiers: deletingIdentifiers,
                completionHandler: nil
            )
        }
        if !searchableItems.isEmpty {
            index.indexSearchableItems(searchableItems, completionHandler: nil)
        }
    }

    private nonisolated static func deleteDomains(
        _ domains: [String],
        from index: CSSearchableIndex
    ) async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, any Error>) in
            index.deleteSearchableItems(withDomainIdentifiers: domains) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    nonisolated static func fetchClientState(
        from index: CSSearchableIndex
    ) async -> ClientStateResult {
        await withCheckedContinuation { continuation in
            index.fetchLastClientState { data, error in
                continuation.resume(returning: ClientStateResult(data: data, error: error))
            }
        }
    }

    private nonisolated static func pauseBetweenBatches() async -> Bool {
        do {
            try await Task.sleep(for: interBatchDelay)
            return !Task.isCancelled
        } catch {
            return false
        }
    }

    nonisolated static var canPerformIndexing: Bool {
        switch ProcessInfo.processInfo.thermalState {
        case .serious, .critical:
            return false
        case .nominal, .fair:
            break
        @unknown default:
            return false
        }
        #if os(iOS)
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            return false
        }
        #endif
        return true
    }

    private nonisolated static let hexDigits = Array("0123456789abcdef".utf8)

    nonisolated static func contentSignature(_ fields: [String?]) -> String {
        var encoded = Data()
        for field in fields {
            guard let field else {
                encoded.append(0)
                continue
            }
            encoded.append(1)
            let bytes = Data(field.utf8)
            var length = UInt64(bytes.count).bigEndian
            withUnsafeBytes(of: &length) { encoded.append(contentsOf: $0) }
            encoded.append(bytes)
        }
        // 十几万张专辑、艺人每次都要算一遍,不走 `String(format:)`。
        let digest = SHA256.hash(data: encoded)
        return String(unsafeUninitializedCapacity: 32) { digits in
            for (offset, byte) in digest.prefix(16).enumerated() {
                digits[offset * 2] = hexDigits[Int(byte >> 4)]
                digits[offset * 2 + 1] = hexDigits[Int(byte & 15)]
            }
            return 32
        }
    }

    nonisolated static func clientState(
        for manifest: SpotlightIndexManifest
    ) -> Data {
        var hasher = SHA256()
        hasher.update(data: Data("schema:\(manifest.schemaVersion)\n".utf8))
        if let revision = manifest.recoveryRevision {
            hasher.update(data: Data("recovery:\(revision.uuidString)\n".utf8))
        }
        for identifier in manifest.signaturesByIdentifier.keys.sorted() {
            hasher.update(data: Data(identifier.utf8))
            hasher.update(data: Data([0]))
            hasher.update(data: Data((manifest.signaturesByIdentifier[identifier] ?? "").utf8))
            hasher.update(data: Data([0x0A]))
        }
        let digest = hasher.finalize()
            .prefix(16)
            .map { String(format: "%02x", $0) }
            .joined()
        return Data("v\(manifest.schemaVersion):\(digest)".utf8)
    }

    nonisolated static func loadManifest(from url: URL) -> SpotlightIndexManifest? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SpotlightIndexManifest.self, from: data)
    }

    private nonisolated static func saveManifest(
        _ manifest: SpotlightIndexManifest,
        to url: URL
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(manifest).write(to: url, options: .atomic)
    }
}

private final class SpotlightSearchDiagnosticGate: @unchecked Sendable {
    private let lock = NSLock()
    private var lastStart = Date.distantPast
    private var running = false

    func begin() -> Bool {
        lock.withLock {
            guard !running, Date().timeIntervalSince(lastStart) >= 60 else { return false }
            running = true
            lastStart = Date()
            return true
        }
    }

    func end() { lock.withLock { running = false } }
}

struct SpotlightSearchItemFields: Sendable {
    let title: String?
    let displayName: String?
    let keywords: [String]?
    let contentVersion: String?
}

struct SpotlightSearchQueryResult: Sendable {
    let count: Int
    let items: [String: SpotlightSearchItemFields]
    let failure: String?

    func summary(for identifier: String) -> String {
        failure ?? "\(items[identifier] == nil ? "miss" : "hit")(count=\(count))"
    }
}

private final class SpotlightDiagnosticQuery: @unchecked Sendable {
    private let lock = NSLock()
    private var query: CSSearchQuery?
    private var continuation: CheckedContinuation<SpotlightSearchQueryResult, Never>?
    private var identifiers: Set<String> = []
    private var matched: [String: SpotlightSearchItemFields] = [:]
    private var count = 0

    func start(_ query: CSSearchQuery, identifiers: Set<String>, continuation: CheckedContinuation<SpotlightSearchQueryResult, Never>) {
        lock.withLock {
            self.query = query
            self.identifiers = identifiers
            self.continuation = continuation
        }
        query.foundItemsHandler = { [weak self] items in self?.append(items) }
        query.completionHandler = { [weak self] error in
            let failure = error.map { "error(\(($0 as NSError).domain):\(($0 as NSError).code))" }
            self?.finish(failure: failure)
        }
        query.start()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [self] in finish(failure: "timeout") }
    }

    private func append(_ items: [CSSearchableItem]) {
        lock.withLock {
            guard continuation != nil else { return }
            count += items.count
            for item in items where identifiers.contains(item.uniqueIdentifier) {
                matched[item.uniqueIdentifier] = SpotlightSearchItemFields(
                    title: item.attributeSet.title, displayName: item.attributeSet.displayName,
                    keywords: item.attributeSet.keywords,
                    contentVersion: item.attributeSet.value(forCustomKey: spotlightContentVersionKey()) as? String
                )
            }
        }
    }

    private func finish(failure: String?) {
        let completed = lock.withLock { () -> (CheckedContinuation<SpotlightSearchQueryResult, Never>, CSSearchQuery?, SpotlightSearchQueryResult)? in
            guard let continuation else { return nil }
            let result = SpotlightSearchQueryResult(count: count, items: matched, failure: failure)
            let query = self.query
            self.query = nil
            self.continuation = nil
            return (continuation, query, result)
        }
        guard let (continuation, query, result) = completed else { return }
        if failure != nil { query?.cancel() }
        continuation.resume(returning: result)
    }
}

#if !os(tvOS)
/// 查询结果分批从别的线程回来,收在这里。
private final class IndexedSignatureCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var found: [String: String] = [:]

    func append(_ items: [CSSearchableItem]) {
        lock.lock()
        defer { lock.unlock() }
        for item in items where kSpotlightDomains.contains(item.domainIdentifier ?? "") {
            found[item.uniqueIdentifier] = item.attributeSet.value(forCustomKey: spotlightContentVersionKey()) as? String ?? ""
        }
    }

    func signatures() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return found
    }
}
#endif

enum SpotlightItem: Sendable, Equatable {
    case song(id: String)
    case album(id: String)
    case artist(id: String)
    case playlist(id: String)
}
