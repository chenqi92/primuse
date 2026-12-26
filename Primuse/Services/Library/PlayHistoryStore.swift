import Foundation
import PrimuseKit

/// entries 是最近播放的有界缓存。持久历史、排行、同步由 ListeningLedger 提供。
@MainActor
@Observable
final class PlayHistoryStore {

    private(set) var entries: [Entry] = [] {
        didSet { entriesMutation &+= 1 }
    }
    @ObservationIgnored private(set) var entriesMutation: UInt64 = 0
    @ObservationIgnored private var playCountsCache: (mutation: UInt64, counts: [String: Int])?
    /// Legacy override sets retained for unit tests and pre-content history entries.
    // crash-pattern: allow song-id-collection-property legacy spoken-word override IDs for pre-content history entries and tests
    var spokenWordSongIDs: Set<String> = []
    // crash-pattern: allow song-id-collection-property legacy ambient override IDs for pre-content history entries and tests
    var ambientSongIDs: Set<String> = []
    private(set) var classificationRevision = 0
    private(set) var resolutionRevision = 0
    var podcastListeningTotals: SpokenWordListeningTotals = .zero
    @ObservationIgnored var podcastListeningTotalsCache: PodcastListeningTotalsCache?
    @ObservationIgnored var podcastStatsObservers: Set<UUID> = []
    @ObservationIgnored var podcastStatsRefresh: Task<Void, Never>?
    @ObservationIgnored var podcastStatsScanCount = 0
    @ObservationIgnored weak var library: MusicLibrary?
    @ObservationIgnored private var classificationInputs: SpokenWordClassificationInputs?
    @ObservationIgnored private var classificationLegacyIDs: Set<String> = []
    @ObservationIgnored private var classificationLegacyAmbientIDs: Set<String> = []
    @ObservationIgnored private var classificationLibraryGeneration: UInt64?
    @ObservationIgnored private var classificationLibraryID: ObjectIdentifier?
    @ObservationIgnored private var classificationObserver: NSObjectProtocol?
    @ObservationIgnored var openingLedger: Task<ListeningLedger, Error>?
    @ObservationIgnored var historyMigration: Task<ListeningLedger, Error>?
    @ObservationIgnored var historyWrites: Task<Void, Error>?
    @ObservationIgnored var readyLedger: ListeningLedger?
    @ObservationIgnored var linkedBasis: SongResolutionBasis?
    @ObservationIgnored var needsHistoryFallback = false
    var ledgerRevision = 0
    var ledgerResetRevision: UInt64 = 0
    @ObservationIgnored var historyWriteFailure: Error?
    @ObservationIgnored var archiveClassificationTask: Task<Void, Never>?
    @ObservationIgnored private var classificationRecoveryTask: Task<Void, Never>?
    /// 判定依据变了的那一轮:记录里的歌在主线程外读,读好了回主线程套回(`reclassifyEntries(with:)`)。
    @ObservationIgnored var classificationPass: Task<Void, Never>?
    // crash-pattern: allow song-id-collection-property 仅存历史窗口内按原 ID 找不到的歌曲映射，上界为 maxRetainedEntries (5000)
    @ObservationIgnored private var resolvedSongIDsByHistoryID: [String: [String]] = [:]
    /// 在 `songResolutionBasis` 下已经认过的历史歌曲 ID(在曲库里的与找不到的都算),上界为 maxRetainedEntries (5000)。
    @ObservationIgnored private var songResolutionCheckedIDs: Set<String> = []
    @ObservationIgnored private var songResolutionBasis: SongResolutionBasis?
    /// 正在等或正在跑的那一轮补认;同样的一轮再排一次不重来。
    @ObservationIgnored private var songResolutionWork: SongResolutionWork?
    @ObservationIgnored private var songResolutionTask: Task<Void, Never>?
    @ObservationIgnored private var songResolutionLastFullRun: ContinuousClock.Instant?
    /// 真正去目录(或内存)认过几轮,测试据此确认没有白扫。
    @ObservationIgnored private(set) var songResolutionRuns = 0
    /// 排一轮补认之前等这么久:一次合并、一次发布连着来时只认一次。
    @ObservationIgnored var songResolutionDebounce: Duration = .seconds(2)
    /// 依据变了的整份重认,两轮之间至少隔这么久(扫描进歌时每一批都会动成员修订号)。
    @ObservationIgnored var songResolutionMinimumFullInterval: Duration = .seconds(60)
    private let spokenWordStore: SpokenWordStore
    let usesPersistentHistory: Bool
    /// 单调递增, `entries` 每变一次就 +1。云同步用它判断预先编码好的
    /// payload 还配不配得上当前这份历史。
    @ObservationIgnored private(set) var revision = 0
    private let storeURL: URL
    private let defaults: UserDefaults
    private var saveTask: Task<Void, Never>?

    // 当前会话 — beginSession / tick / endSession 三段式跟 Scrobble 同步,
    // 由 AudioPlayerService 在同样的 hook 点调用。
    private var currentSong: Song?
    private var currentStartedAt: Date?
    /// 实听累计秒数 — 由播放时钟按真实播放增量累加。不能用播放位置的
    /// high-water mark: 那样把进度条拖过阈值再切歌也会记成一次完整播放,
    /// 实听时长还会被记成拖到的位置。
    private var currentListenedSec: TimeInterval = 0
    /// 计入规则, 以及本机记录跟不跟它 (`ScrobbleSettingsStore`)。
    private let localListenRule: @MainActor () -> (rule: ListenCountRule, followsRule: Bool)

    init(
        storeURL: URL? = nil,
        temporaryLedger: Bool = false,
        defaults: UserDefaults = .standard,
        spokenWordStore: SpokenWordStore = .shared,
        localListenRule: @escaping @MainActor () -> (rule: ListenCountRule, followsRule: Bool) = {
            let settings = ScrobbleSettingsStore.shared
            return (settings.listenCountRule, settings.countsListeningHistoryByRule)
        }
    ) {
        self.defaults = defaults
        self.spokenWordStore = spokenWordStore
        self.localListenRule = localListenRule
        self.usesPersistentHistory = storeURL == nil
        #if os(tvOS)
        let docs = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent("Primuse", isDirectory: true)
        #else
        let docs = FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory)
            .appendingPathComponent("Primuse", isDirectory: true)
        #endif
        try? FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        self.storeURL = storeURL ?? docs.appendingPathComponent("play_history.json")
        clearedAt = defaults.object(forKey: Self.clearedAtDefaultsKey) as? Date
        if !usesPersistentHistory { load() }
        openHistory(at: self.storeURL, importArchives: usesPersistentHistory, temporaryLedger: temporaryLedger)
        refreshClassification()
        if storeURL == nil {
            classificationObserver = NotificationCenter.default.addObserver(
                forName: .primuseSpokenWordDidChange, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.refreshClassification() }
            }
        }
    }

    // MARK: - Session lifecycle (AudioPlayerService 调用)

    /// 用户开始播放新歌 — 启动 session, 如果有上一首未结算的先 flush。
    /// Set while a medley plays: slices of songs are not listens, and counting
    /// them would crowd the stats and the recommendations with every song
    /// the medley touched.
    var isRecordingSuspended = false
    /// 串烧时设了「记录串烧收听时长」:片段照记,只看最低秒数(`MedleyListeningRecordPolicy`)。
    var recordsMedleySlices = false

    /// 用户最近一次「清空听歌记录」的时刻。清空必须作为事实同步出去: 光把本机
    /// 表清空, 云端那份、别的设备那份下一轮又会整份并回来。早于这一刻的记录在
    /// 哪台设备上都不再算数。
    private(set) var clearedAt: Date? {
        didSet { defaults.set(clearedAt, forKey: Self.clearedAtDefaultsKey) }
    }
}

extension PlayHistoryStore {
    /// 单条播放事件 — 当用户听歌超过阈值时由 AudioPlayerService 触发记入。
    struct Entry: Codable, Identifiable, Hashable, Sendable {
        var id: String { "\(songID)-\(Int64(playedAt.timeIntervalSince1970))" }
        let songID: String
        let songTitle: String
        let artistName: String
        let albumTitle: String
        /// 这次开始播的 wall-clock 时间。
        let playedAt: Date
        /// 用户实际听了多长 (秒)。<阈值不会进入这里, 所以最小值
        /// 在 `recordedThresholdSec` 附近。
        let listenedSec: TimeInterval
        let sourceID: String
        var content: Content? = nil

        var listeningEvent: HomeListeningEvent { event(songDuration: nil) }

        func event(songDuration: TimeInterval?) -> HomeListeningEvent {
            let resolvedDuration = songDuration ?? content?.duration
            let resolvedSourceID = content?.sourceID ?? (sourceID.isEmpty ? nil : sourceID)
            return HomeListeningEvent(
                songID: songID, playedAt: playedAt, listenedSeconds: listenedSec,
                songTitle: songTitle, artistName: artistName, albumTitle: albumTitle,
                songDuration: resolvedDuration,
                sourceID: resolvedSourceID,
                filePath: content?.filePath
            )
        }

        func listeningSpace(spokenWordSongIDs: Set<String>) -> ListeningSpace {
            Classification(legacySpokenWordIDs: spokenWordSongIDs).space(for: self)
        }
    }

    /// 随历史记录保存，来源停用、文件移除和跨设备同步后仍能识别内容。
    struct Content: Hashable, Sendable {
        var kind: ListeningSpace
        var filePath: String?
        var genre: String?
        var serverLibraryID: String?
        var sourceID: String?
        var duration: TimeInterval? = nil
        var year: Int? = nil
        var artworkKey: String? = nil
    }

    struct Classification: Sendable {
        var library: LibraryCatalogSongLookup? = nil
        var inputs: SpokenWordClassificationInputs = .empty
        var legacySpokenWordIDs: Set<String> = []
        /// 曲库此刻认成环境音的歌;记录里没有内容、曲库里也找不到时按它认。
        var legacyAmbientIDs: Set<String> = []
        var recoveredContent: [String: Content] = [:]
        /// 一批记录里的歌按 id 一起读好的那一行(`resolvingSongs(for:)`),至多物化上限那么多首,只活在一次判定里。
        var resolvedSongs: [String: Song?]?

        func space(for entry: Entry) -> ListeningSpace {
            let identity = ListeningHistorySpacePolicy.space(
                songID: entry.songID, sourceID: entry.sourceID, spokenWordSongIDs: []
            )
            if identity != .music { return identity }
            let content = recoveredContent[entry.songID] ?? entry.content
            let recorded: ListeningSpace? = content.map { $0.kind == .ambient && !inputs.separatesAmbient ? .music : $0.kind }
            if let song = librarySong(id: entry.songID) {
                let kind = inputs.kind(of: song)
                // 文件夹后来标成了「其他」「不放进资料库」:听过的照旧算记录里的那一类,没记的照它本来是什么算。
                return kind.isPlacementOnly ? recorded ?? space(inputs.listeningKind(of: song)) : space(kind)
            }
            if let kind = inputs.overrides[entry.songID] { return space(kind) }
            if let kind = inputs.folderRules.kind(sourceID: content?.sourceID ?? entry.sourceID,
                                                  filePath: content?.filePath ?? "",
                                                  serverLibraryID: content?.serverLibraryID), !kind.isPlacementOnly {
                return space(kind)
            }
            if let recorded { return recorded }
            if legacySpokenWordIDs.contains(entry.songID) { return .spokenWord }
            return legacyAmbientIDs.contains(entry.songID) ? .ambient : .music
        }

        func enriching(_ entry: Entry) -> Entry {
            var entry = entry
            let kind = space(for: entry)
            if let song = librarySong(id: entry.songID) {
                let songDuration: TimeInterval? = song.duration.isFinite && song.duration > 0
                    ? song.duration : entry.content?.duration
                entry.content = Content(kind: kind, filePath: song.filePath,
                                        genre: song.genre, serverLibraryID: song.serverLibraryID,
                                        sourceID: song.sourceID, duration: songDuration,
                                year: song.year, artworkKey: song.coverArtFileName)
            } else if entry.content != nil || recoveredContent[entry.songID] != nil || kind != .music || inputs.overrides[entry.songID] != nil {
                var content = recoveredContent[entry.songID] ?? entry.content ?? Content(kind: kind)
                content.kind = kind
                if content.duration == nil { content.duration = entry.content?.duration }
                entry.content = content
            }
            // 没有任何证据的旧记录保持未知，不能把暂未装载的曲库判定固化成音乐。
            return entry
        }

        /// 源重建会换 ID。仅在标题、艺人、专辑完整且所有匹配项分类一致时恢复旧记录。
        func recoveringLegacyEntries(_ entries: [Entry]) -> Self {
            func key(title: String, artist: String?, album: String?) -> [String]? {
                let fields = [title, artist ?? "", album ?? ""].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                guard fields.allSatisfy({ !$0.isEmpty }), !PlaceholderArtistPolicy.isPlaceholder(fields[1]) else { return nil }
                return fields
            }
            let unresolved = entries.filter { $0.content == nil && librarySong(id: $0.songID) == nil }
            let wanted = Set(unresolved.compactMap { key(title: $0.songTitle, artist: $0.artistName, album: $0.albumTitle) })
            guard !wanted.isEmpty, let library else { return self }
            let wantedTitles = Set(wanted.map { $0[0] })
            var matches: [[String]: Content] = [:]
            var ambiguous: Set<[String]> = []
            try? library.catalog.forEachSong(.everything) { _, song in
                guard !Task.isCancelled else { return false }
                guard wantedTitles.contains(song.title.trimmingCharacters(in: .whitespacesAndNewlines)),
                      let key = key(title: song.title, artist: song.artistName, album: song.albumTitle),
                      wanted.contains(key) else { return true }
                let kind = space(inputs.listeningKind(of: song))
                if let previous = matches[key], previous.kind != kind { ambiguous.insert(key) }
                matches[key] = Content(kind: kind, filePath: song.filePath, genre: song.genre,
                                       serverLibraryID: song.serverLibraryID, sourceID: song.sourceID)
                return true
            }
            var result = self
            for entry in unresolved {
                guard let key = key(title: entry.songTitle, artist: entry.artistName, album: entry.albumTitle),
                      !ambiguous.contains(key), let content = matches[key] else { continue }
                result.recoveredContent[entry.songID] = content
            }
            return result
        }

        /// 记录里直接读到的修正与标签没经过「单独归类环境音」那道开关:关着时环境音按音乐算。
        private func space(_ kind: ListeningContentKind) -> ListeningSpace {
            ListeningHistorySpacePolicy.space(of: kind == .ambient && !inputs.separatesAmbient ? .music : kind)
        }
    }

    static let shared = PlayHistoryStore()

    /// 触发记录的最低实听时长。短于这个的会被认为是用户跳过, 不计入
    /// 统计避免污染 Top 排行。设置里打开「本机统计也按计入规则」后, 音乐还要
    /// 听够 `ListenCountRule` (见 `recordsListen`)。
    static let recordedThresholdSec: TimeInterval = 30

    /// 近期缓存的上限，历史库与聚合查询不受此限制。
    nonisolated static let maxRetainedEntries = 5000

    /// 每首歌各被播放过几次。歌单页每次重绘都要读, 原来每读一次都把整份历史折叠一遍。
    /// 读它同时登记对 `entries` 的观察, 和直接读历史时一样。
    var playCountsBySongID: [String: Int] {
        _ = entries
        if let cache = playCountsCache, cache.mutation == entriesMutation { return cache.counts }
        var counts: [String: Int] = [:]
        for entry in entries {
            counts[entry.songID, default: 0] += 1
        }
        playCountsCache = (entriesMutation, counts)
        return counts
    }

    /// `playCountsBySongID` 的版本, 按它缓存排序结果。
    var playCountsVersion: UInt64 {
        _ = entries
        return entriesMutation &+ UInt64(ledgerRevision)
    }

    /// 正在听的那首歌截至此刻的实听秒数(不记拖动位置), 供随机切歌反馈判断早跳。
    func activeListenedSeconds(for songID: String?) -> TimeInterval? {
        guard let songID, currentSong?.id == songID else { return nil }
        return currentListenedSec
    }

    static func loadedSongLookup(for library: MusicLibrary) -> LibraryCatalogSongLookup? {
        library.authoritativeCatalogLookup ?? library.lookupOutsideTheModel
    }

    /// 只要按 id 查歌时用它,不必取 `classification`(那个每取一次都要现并一遍有声条目集合)。
    var catalogSongLookup: LibraryCatalogSongLookup? { library.flatMap(Self.loadedSongLookup(for:)) }

    var classification: Classification {
        Classification(
            library: catalogSongLookup, inputs: spokenWordStore.classificationSnapshot,
            legacySpokenWordIDs: spokenWordSongIDs.union(spokenWordStore.positions.keys).union(spokenWordStore.finishedAt.keys),
            legacyAmbientIDs: ambientSongIDs
        )
    }

    func expandingResolvedSongIDs(_ ids: [String]) -> [String] {
        _ = resolutionRevision
        return ListeningSongIdentity.expandingCandidateIDs(ids, candidates: resolvedSongIDsByHistoryID)
    }

    /// 补认出的整份映射(历史歌曲 ID → 本机候选),给在主线程外排榜的地方带走;至多 maxRetainedEntries 项。
    var resolvedHistoryCandidates: [String: [String]] {
        _ = resolutionRevision
        return resolvedSongIDsByHistoryID
    }

    func resolvedSong(for entry: Entry, in library: MusicLibrary?) -> Song? {
        _ = resolutionRevision
        guard let library else { return nil }
        if let direct = library.visibleSong(id: entry.songID) { return direct }
        return resolvedSongIDsByHistoryID[entry.songID]?.lazy.compactMap { library.visibleSong(id: $0) }.first
    }

    func waitForMissingSongResolution() async {
        await songResolutionTask?.value
    }

    func refreshClassification(library: MusicLibrary? = nil) {
        if let library { self.library = library }
        defer { scheduleMissingSongResolution() }
        let context = classification
        let generation = self.library?.songMutationGenerationForMaintenance
        let libraryID = self.library.map(ObjectIdentifier.init)
        guard context.inputs != classificationInputs || context.legacySpokenWordIDs != classificationLegacyIDs
                || context.legacyAmbientIDs != classificationLegacyAmbientIDs
                || generation != classificationLibraryGeneration || libraryID != classificationLibraryID else { return }
        classificationInputs = context.inputs
        classificationLegacyIDs = context.legacySpokenWordIDs
        classificationLegacyAmbientIDs = context.legacyAmbientIDs
        classificationLibraryGeneration = generation
        classificationLibraryID = libraryID
        classificationRevision &+= 1
        refreshLedgerClassification(context)
        // 记录里的歌在主线程外一批读好,回到主线程才逐条判定、套回(启动时在主线程上读几千首要卡零点几秒)。
        reclassifyEntries(with: context)
    }

    func scheduleLegacyClassificationRecovery(_ context: Classification) {
        classificationRecoveryTask?.cancel()
        let snapshot = entries
        let generation = classificationRevision
        guard context.library != nil,
              snapshot.contains(where: { $0.content == nil && context.librarySong(id: $0.songID) == nil }) else {
            classificationRecoveryTask = nil
            return
        }
        classificationRecoveryTask = Task { [weak self] in
            // 认完后在主线程上套回记录:套之前在这里重新一批读好,套的时候不再逐条点查。
            let worker = Task.detached(priority: .utility) {
                context.recoveringLegacyEntries(snapshot).resolvingSongs(for: snapshot)
            }
            let resolved = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self, !Task.isCancelled, generation == classificationRevision else { return }
            let originals = Dictionary(snapshot.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            // A clear, remote correction or new play may arrive during recovery.
            let enriched = entries.map { entry in
                originals[entry.id] == entry ? resolved.enriching(entry) : entry
            }
            guard enriched != entries else { return }
            replaceEntries(enriched)
            scheduleSave()
            notifyChanged()
        }
    }

    func waitForClassificationRecovery() async {
        await waitForClassification()
        await classificationRecoveryTask?.value
    }

    /// 后台给按原 ID 在当前曲库里找不到的历史条目补上本机可见副本映射（跨设备同源但 songID 不同）。
    /// 每次发布、每首歌播完都会来问一次:依据(`SongResolutionBasis`)没变时只认新出现的历史 ID,
    /// 一个新的也没有就什么都不做。歌曲模型不在内存里时照样从目录认。
    func scheduleMissingSongResolution() {
        guard let library, let basis = Self.songResolutionBasis(for: library) else { return }
        let historyIDs = Set(entries.map(\.songID))
        let isFull = songResolutionBasis != basis
        let wanted = isFull ? historyIDs : historyIDs.subtracting(songResolutionCheckedIDs)
        if !isFull { keepResolvedSongIDs(for: historyIDs) }
        guard !wanted.isEmpty else { return }
        let work = SongResolutionWork(basis: basis, historyIDs: wanted, isFull: isFull)
        guard songResolutionWork != work else { return }
        songResolutionTask?.cancel()
        songResolutionWork = work
        let snapshot = entries.filter { wanted.contains($0.songID) }
        var delay = songResolutionDebounce
        if isFull, let last = songResolutionLastFullRun {
            delay = max(delay, songResolutionMinimumFullInterval - last.duration(to: .now))
        }
        songResolutionTask = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, let library = self.library, ObjectIdentifier(library) == basis.libraryID else { return }
            let resolved = await Self.resolveMissingSongIDs(for: snapshot, in: library)
            guard !Task.isCancelled, self.songResolutionWork == work else { return }
            self.songResolutionWork = nil
            // 此刻答不了(目录读不了、歌曲模型也不在内存里):不记成认过,下次再来。
            guard let resolved else { return }
            self.songResolutionRuns &+= 1
            let keep = Set(self.entries.map(\.songID))
            var next = work.isFull ? [:] : self.resolvedSongIDsByHistoryID.filter { !wanted.contains($0.key) }
            for (id, candidates) in resolved { next[id] = candidates }
            next = next.filter { keep.contains($0.key) }
            if work.isFull {
                self.songResolutionCheckedIDs = wanted.intersection(keep)
                self.songResolutionLastFullRun = .now
            } else {
                self.songResolutionCheckedIDs.formUnion(wanted)
                self.songResolutionCheckedIDs.formIntersection(keep)
            }
            self.songResolutionBasis = basis
            if self.resolvedSongIDsByHistoryID != next {
                let updates = Dictionary(uniqueKeysWithValues: wanted.map { ($0, next[$0] ?? []) })
                self.writeHistory { try $0.link(updates) }
                self.resolvedSongIDsByHistoryID = next
                self.resolutionRevision &+= 1
            }
        }
    }

    /// 历史变短(滚出窗口、清空)时补认结果跟着去掉不在的那些。
    private func keepResolvedSongIDs(for historyIDs: Set<String>) {
        songResolutionCheckedIDs.formIntersection(historyIDs)
        let kept = resolvedSongIDsByHistoryID.filter { historyIDs.contains($0.key) }
        guard kept.count != resolvedSongIDsByHistoryID.count else { return }
        resolvedSongIDsByHistoryID = kept
        resolutionRevision &+= 1
    }

    /// The plays that were music.
    var musicEntries: [Entry] {
        Self.musicEntries(entries, classification: classification)
    }

    /// 订阅播客的单集和电台不在曲库里，靠记录自己的 ID 认出来，同样不算音乐。
    nonisolated static func musicEntries(_ entries: [Entry], excluding spokenWordSongIDs: Set<String> = [],
                                        classification: Classification? = nil) -> [Entry] {
        let context = (classification ?? Classification(legacySpokenWordIDs: spokenWordSongIDs)).resolvingSongs(for: entries)
        return entries.filter { context.space(for: $0) == .music }
    }

    /// Seconds spent in `space` during `range` (calendar windows, like the
    /// stats page and spoken-word/podcast shelf strips).
    func listeningSeconds(for space: ListeningSpace, in range: Range, now: Date = Date(), calendar: Calendar = ListeningCalendar.current) -> TimeInterval {
        let context = classification
        let cutoff = range.statisticsStartDate(now: now, calendar: calendar)
        return Self.listenedSeconds(entries.filter {
            $0.playedAt.timeIntervalSinceReferenceDate >= cutoff.timeIntervalSinceReferenceDate
                && $0.playedAt.timeIntervalSinceReferenceDate <= now.timeIntervalSinceReferenceDate
                && context.space(for: $0) == space
        })
    }

    /// Seconds spent on spoken word in `range` (calendar windows, like the
    /// stats page).
    func spokenWordListeningSeconds(in range: Range, now: Date = Date(), calendar: Calendar = ListeningCalendar.current) -> TimeInterval {
        listeningSeconds(for: .spokenWord, in: range, now: now, calendar: calendar)
    }

    nonisolated static func listenedSeconds(_ entries: [Entry]) -> TimeInterval {
        entries.reduce(0) { $0 + ($1.listenedSec.isFinite ? max(0, $1.listenedSec) : 0) }
    }

    func beginSession(song: Song) {
        endSession()
        guard !isRecordingSuspended else { return }
        currentSong = song
        currentStartedAt = Date()
        currentListenedSec = 0
    }

    /// 进度更新 — 跟 ScrobbleService 同步触发, 传本次 tick 真实播放了多少秒。
    /// 拖进度条跳过的区间不算实听, 回拖重听的区间也不会重复计。
    func tick(playedDelta: TimeInterval) {
        guard currentSong != nil, playedDelta.isFinite, playedDelta > 0 else { return }
        currentListenedSec += playedDelta
    }

    /// 结束 session — 用户主动停 / 切歌 / 播完。低于阈值不写入。
    func endSession() {
        guard let song = currentSong, let startedAt = currentStartedAt else { return }
        defer {
            currentSong = nil
            currentStartedAt = nil
            currentListenedSec = 0
        }
        guard recordsListen(of: song, listenedSec: currentListenedSec) else { return }
        record(song: song, startedAt: startedAt, listenedSec: currentListenedSec)
    }

    /// 听满 `recordedThresholdSec` 就记; 跟随计入规则时音乐还要听够那条规则, 有声内容、
    /// 播客、电台只看前一条 (它们的收听时长要照记)。
    private func recordsListen(of song: Song, listenedSec: TimeInterval) -> Bool {
        if recordsMedleySlices {
            return MedleyListeningRecordPolicy.recordsSlice(listenedSeconds: listenedSec, minimumListenSeconds: Self.recordedThresholdSec)
        }
        let (rule, followsRule) = localListenRule()
        let isMusic = followsRule
            && ListeningHistorySpacePolicy.space(songID: song.id, sourceID: song.sourceID, spokenWordSongIDs: []) == .music
            && ListeningHistorySpacePolicy.space(of: spokenWordStore.kind(for: song)) == .music
        var duration = song.duration
        if isMusic, !(duration.isFinite && duration > 0) {
            // Apple Music 等播放后才知道时长的歌, 曲库里那份已经补上了。按 id 取这一行
            // (歌曲模型不在内存里时曲库照样答), 不为它取整库的查找表。
            duration = library?.storedSong(id: song.id)?.duration ?? 0
        }
        return rule.recordsLocalListen(
            listenedSeconds: listenedSec,
            duration: duration,
            followsRule: isMusic,
            minimumListenSeconds: Self.recordedThresholdSec
        )
    }

    // MARK: - 写入

    /// 直接写一条 entry —— 测试 / 数据导入用。普通播放走 session 三段式。
    func record(song: Song, startedAt: Date, listenedSec: TimeInterval) {
        guard listenedSec >= Self.recordedThresholdSec else { return }
        var entry = Entry(
            songID: song.id,
            songTitle: song.title,
            artistName: song.artistName ?? "",
            albumTitle: song.albumTitle ?? "",
            playedAt: startedAt,
            listenedSec: listenedSec,
            sourceID: song.sourceID
        )
        let kind = spokenWordStore.kind(for: song)
        let identity = ListeningHistorySpacePolicy.space(songID: song.id, sourceID: song.sourceID, spokenWordSongIDs: [])
        let rawDuration = song.duration.isFinite && song.duration > 0
            ? song.duration : (library?.storedSong(id: song.id)?.duration ?? 0)
        let songDuration: TimeInterval? = rawDuration.isFinite && rawDuration > 0 ? rawDuration : nil
        entry.content = Content(kind: identity != .music ? identity : ListeningHistorySpacePolicy.space(of: kind),
                                filePath: song.filePath, genre: song.genre, serverLibraryID: song.serverLibraryID,
                                sourceID: song.sourceID, duration: songDuration,
                                year: song.year, artworkKey: song.coverArtFileName)
        let play = entry.ledgerPlay
        writeHistory(reset: false) { try $0.insert([play]) }
        let overflow = max(0, entries.count + 1 - Self.maxRetainedEntries)
        let evicted = Array(entries.suffix(overflow))
        entries.insert(entry, at: 0)
        if overflow > 0 { entries.removeLast(overflow) }
        updatePodcastListeningTotals(afterRecording: entry, evicted: evicted)
        scheduleSave()
        notifyChanged()
        scheduleMissingSongResolution()
    }
    private static let clearedAtDefaultsKey = "primuse.listeningStats.clearedAt"

    func clearAll() {
        replaceEntries([])
        clearSongResolutionCache()
        try? FileManager.default.removeItem(at: storeURL)
        if usesPersistentHistory { try? FileManager.default.removeItem(at: storeURL.appendingPathExtension("recovery")) }
        let cutoff = Date()
        clearedAt = cutoff
        writeHistory { try $0.clear(before: cutoff, all: true) }
        if usesPersistentHistory { PlayHistoryArchiver.removeAll() }
        notifyChanged()
    }

    // MARK: - Cloud sync hooks

    var entriesForSync: [Entry] { entries }

    func mergeRemoteEntries(_ remoteEntries: [Entry], remoteClearedAt: Date? = nil, pendingUpload: Bool = false) {
        if let remoteClearedAt, remoteClearedAt > (clearedAt ?? .distantPast) {
            clearedAt = remoteClearedAt
            writeHistory { try $0.clear(before: remoteClearedAt) }
        }
        let cutoff = clearedAt ?? .distantPast
        let survivingRemote = remoteEntries.filter { $0.playedAt.timeIntervalSinceReferenceDate >= cutoff.timeIntervalSinceReferenceDate }
        let survivingLocal = entries.filter { $0.playedAt.timeIntervalSinceReferenceDate >= cutoff.timeIntervalSinceReferenceDate }
        guard !survivingRemote.isEmpty || survivingLocal.count != entries.count else { return }
        let previous = entries
        var mergedByID = Dictionary(
            survivingLocal.map { ($0.id, $0) },
            uniquingKeysWith: { lhs, rhs in lhs.playedAt.timeIntervalSinceReferenceDate >= rhs.playedAt.timeIntervalSinceReferenceDate ? lhs : rhs }
        )
        let context = classification.resolvingSongs(for: survivingRemote)
        for var entry in survivingRemote {
            let localContent = mergedByID[entry.id]?.content
            if var remoteContent = entry.content {
                // 旧版本的设备同步来的那份不带时长,本机记过的留着。
                if remoteContent.duration == nil { remoteContent.duration = localContent?.duration }
                entry.content = remoteContent
            } else {
                entry.content = localContent
            }
            entry = context.enriching(entry)
            mergedByID[entry.id] = entry
        }
        let plays = survivingRemote.compactMap { mergedByID[$0.id]?.ledgerPlay }
        if !plays.isEmpty {
            writeHistory { try $0.insert(plays, pending: pendingUpload) }
            if library != nil {
                linkedBasis = nil
                refreshLedgerClassification(classification)
            }
        }
        let merged = mergedByID.values.sorted { $0.playedAt > $1.playedAt }
        let window = Array(merged.prefix(Self.maxRetainedEntries))
        guard window != previous else { return }
        replaceEntries(window)
        scheduleSave()
        notifyChanged(origin: "remote")
        scheduleLegacyClassificationRecovery(context)
        scheduleMissingSongResolution()
    }

    func clearFromRemote() {
        let cutoff = Date()
        clearedAt = cutoff
        writeHistory { try $0.clear(before: cutoff, all: true) }
        if usesPersistentHistory { PlayHistoryArchiver.removeAll() }
        replaceEntries([])
        clearSongResolutionCache()
        try? FileManager.default.removeItem(at: storeURL)
        if usesPersistentHistory { try? FileManager.default.removeItem(at: storeURL.appendingPathExtension("recovery")) }
        notifyChanged(origin: "remote")
    }

    private func clearSongResolutionCache() {
        songResolutionTask?.cancel()
        songResolutionTask = nil
        songResolutionWork = nil
        songResolutionBasis = nil
        songResolutionCheckedIDs = []
        if !resolvedSongIDsByHistoryID.isEmpty {
            resolvedSongIDsByHistoryID = [:]
            resolutionRevision &+= 1
        }
    }

    /// CloudKit 游标马上要落盘: 攒着的那次两秒写现在就写, 免得进程在这两秒里
    /// 被杀, 刚并进来的远端记录丢了却再也拉不回来。
    func flushPendingSave() {
        guard saveTask != nil else { return }
        saveTask?.cancel()
        saveTask = nil
        saveNow()
    }

    // MARK: - 查询 / 聚合

    enum Range: String, CaseIterable, Identifiable, Sendable {
        case all, last7Days, last30Days, last90Days, week, month, year
        var id: String { rawValue }

        var rollingDays: Int? {
            switch self {
            case .last7Days: 7
            case .last30Days: 30
            case .last90Days: 90
            case .week, .month, .year, .all: nil
            }
        }

        /// Discovery measures elapsed time. Charts include today and the preceding N−1 calendar dates.
        func startDate(now: Date = Date(), calendar: Calendar = ListeningCalendar.current) -> Date {
            let days: Int
            switch self {
            case .week, .last7Days: days = 7
            case .month, .last30Days: days = 30
            case .last90Days: days = 90
            case .year: days = 365
            case .all: return .distantPast
            }
            return calendar.date(byAdding: .day, value: -days, to: now) ?? now
        }

        func statisticsStartDate(now: Date = Date(), calendar: Calendar = ListeningCalendar.current) -> Date {
            if let days = rollingDays {
                let today = calendar.startOfDay(for: now)
                let first = calendar.date(byAdding: .day, value: 1 - days, to: today) ?? today
                return calendar.startOfDay(for: first)
            }
            return HomeListeningPeriod(rawValue: rawValue)?.interval(now: now, calendar: calendar).start ?? .distantPast
        }
    }

    // Discovery uses these rolling windows for "not recently played". Calendar
    // statistics must not make yesterday's songs stale when a new month starts.
    func entries(in range: Range, now: Date = Date()) -> [Entry] {
        let cutoff = range.startDate(now: now)
        return entries.filter { $0.playedAt.timeIntervalSinceReferenceDate >= cutoff.timeIntervalSinceReferenceDate && $0.playedAt.timeIntervalSinceReferenceDate <= now.timeIntervalSinceReferenceDate }
    }

    func statisticsEntries(in range: Range, now: Date = Date(), calendar: Calendar = ListeningCalendar.current) -> [Entry] {
        let cutoff = range.statisticsStartDate(now: now, calendar: calendar)
        return entries.filter { $0.playedAt.timeIntervalSinceReferenceDate >= cutoff.timeIntervalSinceReferenceDate && $0.playedAt.timeIntervalSinceReferenceDate <= now.timeIntervalSinceReferenceDate }
    }

    struct SongPlaybackStats: Equatable, Sendable {
        let playCount: Int
        let lastPlayedAt: Date?
    }

    /// 播放次数只统计已经通过 session 阈值的记录，且受当前历史保留窗口限制。
    func playbackStats(forSongID songID: String) -> SongPlaybackStats {
        var count = 0
        var lastPlayedAt: Date?
        for entry in entries where entry.songID == songID {
            count += 1
            if let currentLastPlayedAt = lastPlayedAt {
                if entry.playedAt > currentLastPlayedAt {
                    lastPlayedAt = entry.playedAt
                }
            } else {
                lastPlayedAt = entry.playedAt
            }
        }
        return SongPlaybackStats(playCount: count, lastPlayedAt: lastPlayedAt)
    }

    struct RankedItem: Identifiable, Hashable, Sendable {
        let id: String
        let title: String
        let subtitle: String
        let playCount: Int
        let totalSec: TimeInterval
        /// 封面取哪首歌的：这一项里听得最多的那首。
        var artworkSongID: String? = nil
        /// 这一项里的全部歌曲 ID(`artworkSongID` 不在曲库里时按此顺序往后找)。
        // crash-pattern: allow song-id-collection-property candidate song IDs for one ranked row bounded by maxRetainedEntries (5,000)
        var songIDs: [String] = []

        /// 封面用的那首：听得最多的那份已经不在曲库里时，换同一首歌（或这一项里别的歌）还在的一份。
        @MainActor func artworkSong(in library: MusicLibrary?) -> Song? {
            guard let library else { return nil }
            let candidates = artworkCandidateSongIDs.lazy.compactMap { library.unobservedVisibleSong(id: $0) }
            return candidates.first(where: { $0.isPlayable }) ?? candidates.first
        }

        @MainActor var artworkCandidateSongIDs: [String] {
            let base = artworkSongID.map { [$0] + songIDs } ?? songIDs
            return PlayHistoryStore.shared.expandingResolvedSongIDs(base)
        }
    }

    // Rankings and summaries are music only; see `spokenWordSongIDs`.
    func topSongs(in range: Range, limit: Int = 20) -> [RankedItem] {
        Self.rankedItems(from: musicEntries(in: range), category: .songs, limit: limit)
    }

    func topArtists(in range: Range, limit: Int = 20) -> [RankedItem] {
        Self.rankedItems(from: musicEntries(in: range), category: .artists, limit: limit,
                         artistNameConfiguration: ArtistNameConfiguration.load(from: .standard))
    }

    func topAlbums(in range: Range, limit: Int = 20) -> [RankedItem] {
        Self.rankedItems(from: musicEntries(in: range), category: .albums, limit: limit)
    }

    func musicEntries(in range: Range, now: Date = Date()) -> [Entry] {
        Self.musicEntries(entries(in: range, now: now), classification: classification)
    }

    /// - Parameters:
    ///   - durations: 曲库里查到的歌曲长度。同一首歌在几个源里各有一份时合成一项，
    ///     有长度才能把歌名歌手相同、长度差得多的版本分开（见 `ListeningSongIdentity`）。
    ///   - songKeys: 同一首歌的分组（`songIdentityKeys`），同一份记录排好几张榜时算一次传进来。
    ///     不传时歌曲榜自己算；艺人、专辑榜的分组只影响「几首歌」，不传就按歌曲 ID 数 ——
    ///     首页在主线程上取艺人榜只要名字，不必为此认一遍歌。
    nonisolated static func rankedItems(
        from entries: [Entry], category: HomeListeningCategory, limit: Int,
        durations: [String: TimeInterval] = [:], songKeys: [String: String]? = nil,
        artistNameConfiguration: ArtistNameConfiguration = .defaultValue,
        resolvedCandidates: [String: [String]] = [:],
        extraEvents: [HomeListeningEvent] = []
    ) -> [RankedItem] {
        HomeListeningRanking.ranks(
            events: entries.map { $0.event(songDuration: durations[$0.songID]) } + extraEvents, songs: [:], folders: nil,
            period: .all, category: category, songKeys: songKeys ?? (category == .songs ? nil : [:]),
            artistNameConfiguration: artistNameConfiguration
        ).prefix(limit).map { rank in
            let expandedIDs = ListeningSongIdentity.expandingCandidateIDs(
                rank.songGroups.flatMap { $0 }, candidates: resolvedCandidates
            )
            return RankedItem(
                // 歌曲榜一项就是一首歌：用听得最多的那份。
                id: category == .songs ? (rank.songGroups.first?.first ?? rank.id) : rank.id,
                title: rank.title,
                subtitle: category == .artists
                    ? String(format: String(localized: "stats_unique_songs_format"), rank.songGroups.count)
                    : rank.subtitle,
                playCount: rank.playCount,
                totalSec: rank.listenedSeconds,
                artworkSongID: rank.artworkSongID,
                songIDs: expandedIDs
            )
        }
    }

    /// 按天聚合的播放数 (热力图用)。返回 [日期: 当天播放次数],
    /// 跨度从 `range` 起点到今天, 缺失的日子值为 0。
    /// 总览数字 (顶部摘要卡用)。
    struct Summary: Sendable {
        let totalPlays: Int
        let totalSec: TimeInterval
        let activeDays: Int
        let uniqueSongs: Int
    }

    func summary(in range: Range) -> Summary {
        Self.summary(for: musicEntries(in: range))
    }

    func statisticsSummary(in range: Range) -> Summary {
        Self.summary(for: Self.musicEntries(statisticsEntries(in: range), classification: classification))
    }

    /// - Parameter songKeys: 同一首歌的分组（`songIdentityKeys`）。只有统计页显示「听过几首」，
    ///   它传进来；首页、小组件只用次数和时长，不传时 `uniqueSongs` 按歌曲 ID 数。
    nonisolated static func summary(
        for entries: [Entry], calendar: Calendar = ListeningCalendar.current, songKeys: [String: String] = [:]
    ) -> Summary {
        Summary(
            totalPlays: entries.count,
            totalSec: listenedSeconds(entries),
            activeDays: Set(entries.map { calendar.startOfDay(for: $0.playedAt) }).count,
            uniqueSongs: Set(entries.map { songKeys[$0.songID] ?? $0.songID }).count
        )
    }

    /// 同一首歌在几个源里各有一份时的组键（`keys[id] ?? id`）；`durations` 见 `rankedItems`。
    nonisolated static func songIdentityKeys(
        _ entries: [Entry], durations: [String: TimeInterval] = [:]
    ) -> [String: String] {
        ListeningSongIdentity.groupKeys(
            events: entries.map { $0.event(songDuration: durations[$0.songID]) }, songs: [:]
        )
    }

    // MARK: - Persistence

    func flush() {
        saveTask?.cancel()
        saveTask = nil
        saveNow()
    }

    func remapSongIDs(_ replacements: [String: String]) {
        if !replacements.isEmpty { writeHistory { try $0.link(replacements.mapValues { [$0] }, permanent: true) } }
        guard entries.contains(where: { replacements[$0.songID] != nil }) else { return }
        replaceEntries(entries.map { entry in
            Entry(songID: replacements[entry.songID] ?? entry.songID,
                  songTitle: entry.songTitle, artistName: entry.artistName,
                  albumTitle: entry.albumTitle, playedAt: entry.playedAt,
                  listenedSec: entry.listenedSec, sourceID: entry.sourceID, content: entry.content)
        })
        flush()
        notifyChanged()
        scheduleMissingSongResolution()
    }

    func replaceEntries(_ replacement: [Entry]) {
        entries = replacement
        invalidatePodcastListeningTotals()
    }

    private func load() {
        guard let data = try? Data(contentsOf: storeURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let loaded = try? decoder.decode([Entry].self, from: data) else { return }
        // 按 playedAt 降序保证插入端不变
        let cutoff = clearedAt ?? .distantPast
        entries = Array(loaded.filter {
            $0.playedAt.timeIntervalSinceReferenceDate >= cutoff.timeIntervalSinceReferenceDate
        }.sorted { $0.playedAt > $1.playedAt }.prefix(Self.maxRetainedEntries))
    }

    func scheduleSave() {
        guard !usesPersistentHistory || needsHistoryFallback else { return }
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            saveNow()
        }
    }

    private func saveNow() {
        guard !usesPersistentHistory || needsHistoryFallback else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(entries) else { return }
        let destination = usesPersistentHistory ? storeURL.appendingPathExtension("recovery") : storeURL
        try? data.write(to: destination, options: .atomic)
    }

    /// `origin` 让 CloudKit 的观察者分得清这是本机播放还是远端并进来的, 后者
    /// 不能再当成本机改动传回云端。
    func notifyChanged(origin: String = "local") {
        revision &+= 1
        NotificationCenter.default.post(
            name: .primuseListeningStatsDidChange,
            object: self,
            userInfo: ["origin": origin]
        )
    }
}

extension Notification.Name {
    static let primuseListeningStatsDidChange = Notification.Name("primuse.listeningStatsDidChange")
}

/// 记录里的内容类别会经 iCloud 同步到别的设备,也写进本机文件。没有环境音的版本解不出 "ambient",
/// 一条解不出整批记录都会丢,所以环境音照它们认得的音乐写,另加一个它们会忽略的 `ambient` 标记。
extension PlayHistoryStore.Content: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, filePath, genre, serverLibraryID, sourceID, ambient, duration, year, artworkKey
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let stored = try container.decode(ListeningSpace.self, forKey: .kind)
        let isAmbient = try container.decodeIfPresent(Bool.self, forKey: .ambient) ?? false
        kind = isAmbient && stored == .music ? .ambient : stored
        filePath = try container.decodeIfPresent(String.self, forKey: .filePath)
        genre = try container.decodeIfPresent(String.self, forKey: .genre)
        serverLibraryID = try container.decodeIfPresent(String.self, forKey: .serverLibraryID)
        sourceID = try container.decodeIfPresent(String.self, forKey: .sourceID)
        year = try container.decodeIfPresent(Int.self, forKey: .year)
        artworkKey = try container.decodeIfPresent(String.self, forKey: .artworkKey)
        let decodedDuration = try container.decodeIfPresent(TimeInterval.self, forKey: .duration)
        duration = decodedDuration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind == .ambient ? ListeningSpace.music : kind, forKey: .kind)
        try container.encodeIfPresent(filePath, forKey: .filePath)
        try container.encodeIfPresent(genre, forKey: .genre)
        try container.encodeIfPresent(serverLibraryID, forKey: .serverLibraryID)
        try container.encodeIfPresent(sourceID, forKey: .sourceID)
        try container.encodeIfPresent(year, forKey: .year)
        try container.encodeIfPresent(artworkKey, forKey: .artworkKey)
        if kind == .ambient { try container.encode(true, forKey: .ambient) }
        if let duration, duration.isFinite, duration > 0 { try container.encode(duration, forKey: .duration) }
    }
}

/// Navigation history contains entity IDs only, separate from listening statistics
/// and from the user's explicit queue checkpoints.
@MainActor @Observable
final class RecentPlaybackStore {
    static let shared = RecentPlaybackStore()
    private(set) var items: [RecentPlaybackItem]
    @ObservationIgnored private let defaults: UserDefaults
    private static let key = "primuse.recentPlayback.entities.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        items = defaults.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([RecentPlaybackItem].self, from: $0) }
            .map { RecentPlaybackHistory.merging($0) } ?? []
    }

    func record(_ item: RecentPlaybackItem) {
        var item = item
        item.playedAt = Date()
        items = RecentPlaybackHistory.merging([item] + items)
        if let data = try? JSONEncoder().encode(items) { defaults.set(data, forKey: Self.key) }
    }
}
