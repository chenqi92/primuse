import Combine
import Foundation
import MusicKit
import PrimuseKit

enum AppleMusicFeatureSettings {
    static let syncUserLibraryKey = AppleMusicLibraryPreferences.syncUserLibraryKey
    static let catalogSearchEnabledKey = "primuse.appleMusic.catalogSearchEnabled"
    static let autoAddToSmartPlaylistsKey = "primuse.appleMusic.autoAddToSmartPlaylists"
    static let autoAddToSmartPlaylistsByDefault = true

    static var syncUserLibraryEnabled: Bool {
        AppleMusicLibraryPreferences.syncUserLibraryEnabled
    }
    static var catalogSearchEnabled: Bool {
        bool(forKey: catalogSearchEnabledKey, defaultValue: true)
    }
    static var autoAddToSmartPlaylistsEnabled: Bool {
        autoAddToSmartPlaylistsEnabled(in: .standard)
    }
    static func autoAddToSmartPlaylistsEnabled(in defaults: UserDefaults) -> Bool {
        bool(forKey: autoAddToSmartPlaylistsKey, defaultValue: autoAddToSmartPlaylistsByDefault, in: defaults)
    }
    private static func bool(forKey key: String, defaultValue: Bool, in defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: key) != nil else { return defaultValue }
        return defaults.bool(forKey: key)
    }
}

/// 「还没授权」时告诉用户去哪里授权。两个平台的入口不在一处: iOS 的授权在
/// 音乐源管理里 Apple Music 那一行上完成 (已经没有 设置 → Apple Music 这一页),
/// macOS 的 设置 → Apple Music 还在。文案因此按平台分开, 调用方不要直接写 key。
enum AppleMusicAuthorizationGuidance {
    /// 同步、播放因未授权而失败时的说明。
    static var notAuthorizedMessage: String {
        #if os(macOS)
        String(localized: "apple_music_library_not_authorized")
        #else
        String(localized: "apple_music_library_not_authorized_in_sources")
        #endif
    }

    /// 搜索页 Apple Music 分区里「尚未授权」的提示。
    static var searchNotDeterminedNotice: String {
        #if os(macOS)
        String(localized: "apple_music_notice_notDetermined")
        #else
        String(localized: "apple_music_notice_notDetermined_in_sources")
        #endif
    }
}

/// Apple Music 桥 ── 仅做"在搜索里多挂一组结果 + 调系统播放器开播"这件事,
/// 不试图把 Apple Music 歌混进 MusicLibrary。原因:
/// - Apple Music 是 DRM 流, 必须经 `ApplicationMusicPlayer` 才能播,我们自己
///   的 `AudioPlayerService` 走 AVAudioEngine 不能解。两个 player 各管各
///   的,共享的只有"用户在 Primuse UI 里选了一首 Apple Music 歌就跳到系统侧
///   开播"这一刻。
/// - 把 Apple Music 歌持久化进库会让 CloudKit 同步逻辑、本地缓存策略、
///   metadata backfill 都得理解一种新 song type, 改动面巨大。
///
/// 当前能力:
/// 1. 申请 Apple Music 授权 (iOS 在音乐源管理里 Apple Music 那一行上点,
///    macOS 在 设置 → Apple Music; 见 `AppleMusicAuthorizationGuidance`)
/// 2. 用户搜索时同步查询 Apple Music catalog,搜歌结果回填给 UI
/// 3. 点 Apple Music 那条结果 → `ApplicationMusicPlayer.shared` 开播
///
/// 用户没订阅 Apple Music 时, `ApplicationMusicPlayer.play()` 会抛 error
/// (`MusicSubscriptionError.privilegesNotGranted`), 我们把它转成
/// `lastPlaybackError` 让 UI 提示用户去订阅。
@MainActor
@Observable
final class AppleMusicService {

    private(set) var authState: AuthState = .notDetermined
    private(set) var libraryAccess: AppleMusicLibraryAccess?

    /// 置位后由挂在根视图上的 `appleMusicSubscriptionOffer()` 接住，弹出系统的
    /// Apple Music 订阅页。只有 `canBecomeSubscriber` 为真时才置位 —— 地区不支持
    /// 的用户弹了也订不了，那种情况仍然只给一句说明。
    var subscriptionOfferRequested = false
    /// 触发订阅页的那首歌的目录 ID，交给系统让订阅页显示对应的曲目信息。
    private(set) var subscriptionOfferItemID: String?

    private(set) var searchResults: [MusicKit.Song] = []
    /// 同一次目录搜索里的艺人与专辑, 搜索页放在歌曲上面。
    private(set) var artistSearchResults: [MusicKit.Artist] = []
    private(set) var albumSearchResults: [MusicKit.Album] = []
    private(set) var isSearching = false
    /// 最近一次播放调用如果失败 (未订阅 / 国家不可用 / 网络),把错误信息
    /// 暴露给 UI 弹 banner。成功后被清空。
    private(set) var lastPlaybackError: String?
    /// 最近一次搜索的错误信息 — UI 可以用它给用户解释 "为什么 Apple
    /// Music 段没结果"。nil 表示搜索成功 / 还没搜索过。
    private(set) var lastSearchError: String?
    /// 最近一次成功搜索拿到的命中数 — 用来区分 "搜索失败" 和 "结果就是 0"。
    private(set) var lastSearchHitCount: Int = -1
    /// 当前正在 Apple Music 侧播放的歌 — UI 用来在 mini player / NowPlayingAccessory
    /// 显示。Apple Music 是 ApplicationMusicPlayer 系统侧播放, 跟我们自己的
    /// AudioPlayerService.currentSong 是两套, 但 AudioPlayerService 会做镜像把这
    /// 个值同步到自己的 currentSong, 让 NowPlayingView 复用同一个 player。
    private(set) var hasNowPlayingSong = false
    private(set) var nowPlayingSong: MusicKit.Song? {
        didSet {
            let hasSong = nowPlayingSong != nil
            if hasNowPlayingSong != hasSong { hasNowPlayingSong = hasSong }
        }
    }
    /// Primuse song ID projected directly from MusicKit's raw current entry.
    /// When it differs from the canonical library projection,
    /// AudioPlayerService uses it once to rescue metadata cached by older
    /// builds under the transient catalog-derived ID.
    private(set) var nowPlayingRawSongID: String?
    private(set) var playbackAudio: PlaybackAudio?
    /// Apple Music 是否正在播放 (从 ApplicationMusicPlayer.playbackStatus 转过来)。
    private(set) var isAppleMusicPlaying: Bool = false
    /// ApplicationMusicPlayer.playbackTime 镜像 ── AudioPlayerService 通过观察这个
    /// 把进度条接到 Apple Music。0.5s polling 一次, NowPlayingView 的 interpolatedTime
    /// 在两次采样之间线性外推, 体验跟本地播放一致。
    private(set) var currentPlaybackTime: TimeInterval = 0
    /// 当前曲目时长 ── 从 nowPlayingSong.duration 派生, 跟 playbackTime 同源更新。
    private(set) var currentDuration: TimeInterval = 0
    /// queue.entries 的 PrimuseKit.Song 投影, 给 NowPlayingView 的队列视图用。
    // crash-pattern: allow library-array-property active MusicKit playback queue projection bounded by QueueWindowPolicy
    private(set) var queueSongs: [PrimuseKit.Song] = []
    private(set) var nowPlayingQueueEntryID: UUID?
    @ObservationIgnored private var managedQueueEntryIDs: [String: UUID] = [:]
    @ObservationIgnored private var managedQueueProjection: ManagedQueueProjection?
    @ObservationIgnored private var installedManagedQueue = AppleMusicQueueInstallationCache()
    @ObservationIgnored private var managedQueueEdit: (id: UUID, intent: AppleMusicQueueRebuildPolicy.EditIntent)?
    @ObservationIgnored private var lastObservedEntryID: String?
    @ObservationIgnored private var returnPosition = AppleMusicReturnPositionPolicy()
    @ObservationIgnored private var recoveredWithSingleItem = false
    @ObservationIgnored private var catalogSubstituteFor: MusicKit.Song?
    @ObservationIgnored private(set) var rejectedLibraryItemRequestID: UUID?
    /// repeat / shuffle 状态投影 ── 映射成 PrimuseKit.RepeatMode 让 NowPlayingView
    /// 的循环按钮 / 随机按钮可以直接读 + 写。
    private(set) var repeatModeMirror: PrimuseKit.RepeatMode = .off
    private(set) var shuffleEnabledMirror: Bool = false
    /// Every observable playback field belongs to this request. Callers and
    /// mirrors must match both its ID and phase before consuming a result.
    private(set) var playbackRequestState: PlaybackRequestState?

    private var searchTask: Task<Void, Never>?
    private var catalogPlaybackTask: Task<Void, Never>?
    private var playbackStatusObservation: Task<Void, Never>?
    @ObservationIgnored private var externalStateCancellable: AnyCancellable?
    /// Fired once when an Apple Music track that was observed playing reaches
    /// a terminal boundary. AudioPlayerService uses this to advance its queue.
    @ObservationIgnored var onPlaybackEnded: ((UUID) -> Void)?
    /// Direct catalog playback reaches this service without passing through
    /// AudioPlayerService.play(song:). Await the shared ownership handoff so a
    /// remote renderer is stopped before MusicKit starts local audio.
    @ObservationIgnored var preparePlaybackHandoff: (@MainActor (UUID) async -> Bool)?
    /// MusicKit lost this request's queue: AudioPlayerService starts the song again from its own queue at the position.
    @ObservationIgnored var onQueueRebuildNeeded: ((UUID, TimeInterval) -> Void)?
    @ObservationIgnored var queueRebuildPolicy = AppleMusicQueueRebuildPolicy()
    @ObservationIgnored private var hasObservedActivePlayback = false
    @ObservationIgnored private var wasPausedByUser = false
    @ObservationIgnored private var playbackCommandGeneration: UInt64 = 0
    @ObservationIgnored private var isPlaybackInterrupted = false
    /// 最近一次把队列交给 MusicKit 起播的请求。起播确认之前收到的会话打断
    /// 多半是 MusicKit 自己起播造成的, 见 `isSystemStartInFlight`。
    @ObservationIgnored private var systemStartRequestID: UUID?
    /// 因授权、订阅失败的请求: 换哪首 Apple Music 歌都一样放不了。
    @ObservationIgnored private var sourceWideFailureRequestID: UUID?
    @ObservationIgnored private var lastObservedPlaybackTime: TimeInterval?
    @ObservationIgnored private var furthestObservedPlaybackTime: TimeInterval = 0
    @ObservationIgnored private var nearEndStallSampleCount = 0
    @ObservationIgnored private var nativeQueueSnapshot = AppleMusicQueueSnapshotCache()
    private let playbackSettings: PlaybackSettingsStore
    /// 只读:判断 Apple Music 是否还是一个已添加且启用的音乐源。
    @ObservationIgnored private let library: MusicLibrary

    init(playbackSettings: PlaybackSettingsStore, library: MusicLibrary) {
        self.playbackSettings = playbackSettings
        self.library = library
        self.authState = Self.mapStatus(MusicAuthorization.currentStatus)
        plog("AppleMusicService init: authState=\(String(describing: self.authState))")
    }
}

extension AppleMusicService {
    enum PlaybackPhase: Equatable, Sendable {
        case pending
        case started
        case failed(String)
    }

    struct PlaybackRequestState: Equatable, Sendable {
        let id: UUID
        var phase: PlaybackPhase
    }

    struct PlaybackAudio: Equatable, Sendable {
        let requestID: UUID
        let queueEntryID: UUID?
        let itemID: String
        let variant: MusicKit.AudioVariant
    }

    enum AuthState: Sendable {
        case notDetermined
        case denied
        case restricted
        case authorized
    }

    var libraryAccessMessage: String? {
        guard let libraryAccess, !libraryAccess.canPlayCatalogContent else { return nil }
        return String(localized: libraryAccess.canBecomeSubscriber
                      ? "apple_music_needs_subscription" : "apple_music_unavailable")
    }

    func requestSubscriptionOffer(forItemID itemID: String?) {
        subscriptionOfferItemID = itemID
        subscriptionOfferRequested = true
    }

    private struct LibraryAccessFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    func refreshLibraryAccess() async throws -> AppleMusicLibraryAccess {
        authState = Self.mapStatus(MusicAuthorization.currentStatus)
        guard authState == .authorized else {
            libraryAccess = nil
            throw LibraryAccessFailure(message: AppleMusicAuthorizationGuidance.notAuthorizedMessage)
        }
        do {
            let subscription = try await MusicSubscription.current
            let countryCode: String?
            if subscription.canPlayCatalogContent {
                countryCode = try await MusicDataRequest.currentCountryCode
            } else {
                countryCode = try? await MusicDataRequest.currentCountryCode
            }
            try Task.checkCancellation()
            let access = AppleMusicLibraryAccess(
                storefrontCountryCode: countryCode,
                canPlayCatalogContent: subscription.canPlayCatalogContent,
                canBecomeSubscriber: subscription.canBecomeSubscriber
            )
            libraryAccess = access
            return access
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            libraryAccess = nil
            throw LibraryAccessFailure(message: String(localized: "apple_music_subscription_check_failed"))
        }
    }
    private struct ManagedQueueProjection {
        let songs: [MusicKit.Song]
        // crash-pattern: allow song-id-collection-property song IDs of the active MusicKit playback queue window
        let songIDs: [String]
        let entryIDs: [UUID]
        let identities: AppleMusicTrackIdentityIndex
    }
    var activePlaybackRequestID: UUID? { playbackRequestState?.id }
    private static let playbackEndStallSampleThreshold = 6

    /// Apple Music 被添加且启用时才允许目录搜索。
    var catalogSearchIsAvailable: Bool {
        AppleMusicCatalogSearchAvailabilityPolicy.isEnabled(
            catalogSearchEnabled: AppleMusicFeatureSettings.catalogSearchEnabled,
            sourceInstalled: library.appleMusicSourceInstalled,
            disabledSourceIDs: library.disabledSourceIDs
        )
    }

    /// 入口走的是系统弹的授权对话框,首次调有动效, 后续调直接返回现状态。
    func requestAuthorization() async {
        let status = await MusicAuthorization.request()
        self.authState = Self.mapStatus(status)
        plog("Apple Music auth status: \(String(describing: status))")
    }

    func refreshAuthorizationStatus() {
        let live = Self.mapStatus(MusicAuthorization.currentStatus)
        if live != authState {
            plog("Apple Music authState refresh: \(String(describing: self.authState)) → \(String(describing: live))")
            authState = live
        }
    }

    /// 触发对 Apple Music catalog 的搜索。200ms debounce 跟 SearchView 自己的
    /// debounce 错开 (这边再叠 200ms 防止用户连击触发多次 catalog 调用)。
    /// 未授权时直接清结果,不试着 silently request 授权 (避免无端弹窗)。
    func search(query: String) {
        guard catalogSearchIsAvailable else {
            clearCatalogSearchResults()
            return
        }

        // 用户可能在外部 (iOS Settings) 修改了授权状态, 重读一次以保持同步。
        // 比 init 时只读一次更可靠 — 用户首次启动 → 去设置授权 → 回 app 搜索
        // 这条路径下 authState 不会陷在 notDetermined。
        let live = Self.mapStatus(MusicAuthorization.currentStatus)
        if live != authState {
            plog("Apple Music authState refresh: \(String(describing: self.authState)) → \(String(describing: live))")
            authState = live
        }

        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard authState == .authorized else {
            clearSearchResultLists()
            lastSearchError = nil
            lastSearchHitCount = -1
            plog("Apple Music search skipped: not authorized (\(String(describing: self.authState)))")
            return
        }
        guard !trimmed.isEmpty else {
            clearSearchResultLists()
            lastSearchError = nil
            lastSearchHitCount = -1
            return
        }
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self, self.catalogSearchIsAvailable else { return }
            await self.runSearch(term: trimmed)
        }
    }

    func clearCatalogSearchResults() {
        searchTask?.cancel()
        searchTask = nil
        clearSearchResultLists()
        isSearching = false
        lastSearchError = nil
        lastSearchHitCount = -1
    }

    private func clearSearchResultLists() {
        searchResults = []
        artistSearchResults = []
        albumSearchResults = []
    }

    private func runSearch(term: String) async {
        guard catalogSearchIsAvailable else {
            clearCatalogSearchResults()
            return
        }
        isSearching = true
        defer { isSearching = false }
        do {
            var request = MusicCatalogSearchRequest(
                term: term,
                types: [MusicKit.Song.self, MusicKit.Album.self, MusicKit.Artist.self]
            )
            request.limit = 25
            let response = try await request.response()
            if !Task.isCancelled, catalogSearchIsAvailable {
                let collectionLimit = AppleMusicCatalogSearchPolicy.collectionResultLimit
                self.searchResults = Array(response.songs)
                self.artistSearchResults = Array(response.artists.prefix(collectionLimit))
                self.albumSearchResults = Array(response.albums.prefix(collectionLimit))
                self.lastSearchError = nil
                self.lastSearchHitCount = response.songs.count
                    + self.artistSearchResults.count + self.albumSearchResults.count
                plog(
                    "Apple Music search '\(term)' → \(response.songs.count) songs, "
                        + "\(self.artistSearchResults.count) artists, \(self.albumSearchResults.count) albums"
                )
            }
        } catch is CancellationError {
            // user 继续打字,旧 query 失效,沉默丢弃
        } catch {
            plog("⚠️Apple Music search failed for '\(term)': \(error.localizedDescription)")
            if !Task.isCancelled, catalogSearchIsAvailable {
                self.clearSearchResultLists()
                self.lastSearchError = error.localizedDescription
                self.lastSearchHitCount = -1
            }
        }
    }

    /// 调系统的 ApplicationMusicPlayer 开播。播放本身完全在系统侧,我们自己
    /// 的 AudioPlayerService 不参与, 跟我们当前播放的 NAS / 云盘歌互不干扰
    /// (但同一时间只能有一个 audio session active, 系统会自动让 Apple Music
    /// 暂停 / 抢占我们的)。
    ///
    /// 之前历史上有过点 row 必闪退的情况, 两个根因:
    /// 1. Info.plist 缺 `NSAppleMusicUsageDescription` → 调 MusicKit 会被 OS
    ///    直接 SIGABORT, 不走 catch。已通过 project.yml 把权限说明加回来。
    /// 2. 用户没有 Apple Music 订阅 / 区域不支持时, ApplicationMusicPlayer
    ///    的 queue 设置 + play() 在某些 iOS 版本会触发底层 assert。这里先
    ///    用 `MusicSubscription.current` 探一下能力, 不能播就直接给 UI 报
    ///    错而不是冒险调 player。
    /// 播放前置 ── 清掉上次失败残留的 lastPlaybackError。目录结果以及资料库里
    /// 仍带 catalog ID 的订阅歌曲保留原有能力检查，避免无订阅时触发 MusicKit
    /// 底层 assert；只有确认不带 catalog 身份的导入/本地资料库歌曲才绕过。
    private func ensurePlayablePreflight(
        for source: AppleMusicPlaybackSource,
        requestID: UUID
    ) async -> Bool {
        guard isPlaybackRequestPending(requestID), !Task.isCancelled else { return false }
        authState = Self.mapStatus(MusicAuthorization.currentStatus)
        guard authState == .authorized else {
            failPlaybackRequest(
                requestID,
                message: AppleMusicAuthorizationGuidance.notAuthorizedMessage,
                stopsSource: true
            )
            return false
        }
        guard AppleMusicSubscriptionGatePolicy.requiresCatalogCapability(for: source) else {
            return true
        }

        do {
            let subscription = try await MusicSubscription.current
            guard isPlaybackRequestPending(requestID), !Task.isCancelled else { return false }
            guard subscription.canPlayCatalogContent else {
                let message = subscription.canBecomeSubscriber
                    ? String(localized: "apple_music_needs_subscription")
                    : String(localized: "apple_music_unavailable")
                failPlaybackRequest(requestID, message: message, stopsSource: true)
                // 还能订阅的话顺手把系统的订阅页请出来 —— 只弹一句"需要订阅"
                // 是条死胡同,用户还得自己去 Apple Music App 里找入口。
                if subscription.canBecomeSubscriber {
                    requestSubscriptionOffer(forItemID: nowPlayingSong?.id.rawValue)
                }
                return false
            }
            return true
        } catch {
            guard isPlaybackRequestPending(requestID), !Task.isCancelled else { return false }
            plog("⚠️Apple Music subscription check failed: \(error.localizedDescription)")
            let failure = userFacingPlaybackFailure(error)
            failPlaybackRequest(
                requestID,
                message: failure.stopsSource ? failure.message : String(localized: "apple_music_subscription_check_failed"),
                stopsSource: failure.stopsSource
            )
            return false
        }
    }

    private func startPreparedQueue(
        songs: [MusicKit.Song],
        startingIndex index: Int,
        queueEntryIDs: [UUID]? = nil,
        commandGeneration: UInt64,
        requestID: UUID
    ) async throws {
        guard isPlaybackRequestPending(requestID),
              playbackCommandGeneration == commandGeneration,
              !wasPausedByUser,
              !Task.isCancelled else {
            throw CancellationError()
        }
        systemStartRequestID = requestID
        let entries = songs.map { MusicPlayer.Queue.Entry($0) }
        setManagedQueueProjection(songs: songs, entryIDs: queueEntryIDs, entries: entries)
        let installationID = installedManagedQueue.begin()
        nowPlayingQueueEntryID = managedQueueEntryIDs[entries[index].id]
        lastObservedEntryID = entries[index].id
        ApplicationMusicPlayer.shared.queue = ApplicationMusicPlayer.Queue(
            entries,
            startingAt: entries[index]
        )
        do {
            // Apple documents this as the step that resolves and buffers the
            // starting entry. Calling play() directly leaves macOS with an
            // unresolved queue and surfaces an opaque MP error instead.
            // Reacquire `shared` at each suspension point: MusicKit's player
            // is not Sendable, so retaining it across await would violate
            // Swift 6 actor isolation even though this service is MainActor.
            try await ApplicationMusicPlayer.shared.prepareToPlay()
        } catch {
            throw QueueStartFailure.preparing(error)
        }

        guard isPlaybackRequestPending(requestID),
              playbackCommandGeneration == commandGeneration,
              !wasPausedByUser,
              !Task.isCancelled else {
            throw CancellationError()
        }

        refreshManagedQueueEntryIDs()
        if let selectedID = managedQueueProjection?.entryIDs[index],
           let selected = ApplicationMusicPlayer.shared.queue.entries.first(where: {
               managedQueueEntryIDs[$0.id] == selectedID
           }) {
            // Selecting the transient entry can choose the first copy of a
            // repeated song. The resolved entry identifies its occurrence.
            if ApplicationMusicPlayer.shared.queue.currentEntry?.id != selected.id {
                ApplicationMusicPlayer.shared.queue.currentEntry = selected
            }
            nowPlayingQueueEntryID = selectedID
            lastObservedEntryID = selected.id
        }

        do {
            try await ApplicationMusicPlayer.shared.play()
        } catch {
            throw QueueStartFailure.playing(error)
        }
        if isPlaybackRequestActive(requestID) {
            rememberInstalledManagedQueue(attemptID: installationID)
            if let queueEntryIDs {
                let player = ApplicationMusicPlayer.shared
                let actual = player.queue.currentEntry.flatMap { managedQueueEntryIDs[$0.id] }
                let matches = actual.map { String($0 == queueEntryIDs[index]) } ?? "unknown"
                plog("Apple Music play returned request=\(requestID.uuidString.prefix(8)) targetIndex=\(index) "
                    + "nativeEntryMatches=\(matches) status=\(player.state.playbackStatus) time=\(player.playbackTime)")
            }
        }
    }

    private func startLibraryQueue(
        songs: [MusicKit.Song], index: Int, entryIDs: [UUID]?, source: AppleMusicPlaybackSource,
        commandGeneration: UInt64, requestID: UUID, requestCanContinue: () -> Bool
    ) async throws {
        let result = try await AppleMusicQueueRecoveryPolicy.startWithRecovery(
            items: songs, index: index, entryIDs: entryIDs, source: source,
            canContinue: {
                self.isPlaybackRequestPending(requestID) && self.playbackCommandGeneration == commandGeneration
                    && !self.wasPausedByUser
            },
            start: { items, selected, ids in
                guard requestCanContinue() else { throw URLError(.cancelled) }
                try await self.startPreparedQueue(
                    songs: items, startingIndex: selected, queueEntryIDs: ids,
                    commandGeneration: commandGeneration, requestID: requestID
                )
            },
            beforeRetry: { failure in
                let ns = failure.underlyingError as NSError
                plog("Apple Music \(failure.stage) failed for \(songs.count)-item queue "
                    + "(domain=\(ns.domain), code=\(ns.code)); retrying selected item after delay")
                ApplicationMusicPlayer.shared.stop()
                try await Task.sleep(for: AppleMusicQueueRecoveryPolicy.retryDelay)
            },
            catalogItem: { song in
                guard let id = await AppleMusicMediaLibraryGate.run({
                    AppleMusicLibraryService.playbackCatalogID(for: song)
                }) else { return nil }
                try Task.checkCancellation()
                guard self.isPlaybackStartAuthorized(requestID) else { throw CancellationError() }
                guard requestCanContinue() else { throw URLError(.cancelled) }
                let request = MusicCatalogResourceRequest<MusicKit.Song>(matching: \.id, equalTo: MusicItemID(rawValue: id))
                let item = try await request.response().items.first
                guard let item, item.id.rawValue == id, item.playParameters != nil else { return nil }
                plog("Apple Music retrying the selected library item by its catalog ID")
                return item
            }
        )
        recoveredWithSingleItem = result == .catalogItem || (result == .singleItem && songs.count > 1)
        catalogSubstituteFor = result == .catalogItem ? songs[index] : nil
    }

     /// 把整段 queue 推给 ApplicationMusicPlayer ── 让用户点资料库里某首歌时
     /// 自动把后续歌曲串成播放上下文, 支持 mini player / 大播放器的下一首/上一首
     /// 按钮; 否则单首 queue 下 skipToNext 实际等同 stop, 体验是"控件没反应"。
     /// startAt 越界自动 clamp 到 0。
     func playUserLibrary(
        songs: [MusicKit.Song],
        startAt index: Int,
        queueEntryIDs: [UUID]? = nil,
        source: AppleMusicPlaybackSource,
        expectedDuration: TimeInterval,
        requestID: UUID,
        requestCanContinue: () -> Bool
     ) async {
         let commandGeneration = playbackCommandGeneration
         guard !songs.isEmpty,
               isPlaybackRequestPending(requestID),
               !wasPausedByUser,
               !Task.isCancelled else { return }
         guard requestCanContinue() else {
             failPlaybackRequest(
                requestID,
                message: String(localized: "playback_error_apple_music_generic")
             )
             return
         }
         let safeIndex = max(0, min(index, songs.count - 1))
         let starting = songs[safeIndex]
         // 不能把所有 MusicLibraryRequest 结果都当成本地文件：订阅过期后，
         // catalog 歌曲仍可能残留在资料库。caller 已根据 play parameters 区分
         // 两者；本地导入绕过，catalog-backed 资料库歌曲继续走防崩预检。
         guard await ensurePlayablePreflight(for: source, requestID: requestID) else {
             return
         }
         guard isPlaybackRequestPending(requestID),
               playbackCommandGeneration == commandGeneration,
               !wasPausedByUser,
               !Task.isCancelled else { return }
         guard requestCanContinue() else {
             failPlaybackRequest(
                requestID,
                message: String(localized: "playback_error_apple_music_generic")
             )
             return
         }
         // caller (AudioPlayerService.playAppleMusicSong) 已经把 Primuse 自己的
         // engine 停掉了, 这里直接接管 audio session。
         let player = ApplicationMusicPlayer.shared
#if os(iOS)
         player.transition = configuredTransition()
#endif
         nowPlayingSong = starting
         let fallbackDuration = expectedDuration.isFinite && expectedDuration > 0
             ? expectedDuration
             : 0
         currentDuration = starting.duration ?? fallbackDuration
         isAppleMusicPlaying = true
         resetPlaybackEndObservation()
         observePlaybackStatusIfNeeded(requestID: requestID)
         do {
             try await startLibraryQueue(
                songs: songs, index: safeIndex, entryIDs: queueEntryIDs, source: source,
                commandGeneration: commandGeneration, requestID: requestID, requestCanContinue: requestCanContinue
             )
             guard isPlaybackRequestPending(requestID),
                   playbackCommandGeneration == commandGeneration,
                   !wasPausedByUser,
                   !Task.isCancelled else {
                 quiesceStalePlaybackIfNeeded(requestID: requestID)
                 return
             }
             guard requestCanContinue() else {
                 player.stop()
                 failPlaybackRequest(
                    requestID,
                    message: String(localized: "playback_error_apple_music_generic")
                 )
                 isAppleMusicPlaying = false
                 resetPlaybackEndObservation()
                 return
             }
             markPlaybackStarted(requestID)
         } catch is CancellationError {
             quiesceStalePlaybackIfNeeded(requestID: requestID)
         } catch {
             guard isPlaybackRequestPending(requestID),
                   playbackCommandGeneration == commandGeneration,
                   !wasPausedByUser,
                   !Task.isCancelled else {
                 quiesceStalePlaybackIfNeeded(requestID: requestID)
                 return
             }
             guard requestCanContinue() else {
                 player.stop()
                 failPlaybackRequest(
                    requestID,
                    message: String(localized: "playback_error_apple_music_generic")
                 )
                 isAppleMusicPlaying = false
                 resetPlaybackEndObservation()
                 return
             }
             logQueueStartFailure(error, context: "library queue")
             if let failure = error as? QueueStartFailure, case .rejectedLibraryItem = failure {
                 rejectedLibraryItemRequestID = requestID
             }
             let failure = userFacingPlaybackFailure(
                error,
                catalogPlaybackWasVerified: AppleMusicSubscriptionGatePolicy.requiresCatalogCapability(for: source)
             )
             failPlaybackRequest(requestID, message: failure.message, stopsSource: failure.stopsSource)
             isAppleMusicPlaying = false
             resetPlaybackEndObservation()
         }
     }

     /// 下一首 / 上一首 ── 走 ApplicationMusicPlayer 自带 queue 操作。
     /// 单首 queue 时 skipToNextEntry 等同 stop, 所以 caller 应通过
     /// playUserLibrary(songs:startAt:) 把上下文塞够再调用。
     @discardableResult
     func skipToNextAppleMusic() async -> Bool {
         guard let requestID = activePlaybackRequestID else { return false }
         do {
             try await ApplicationMusicPlayer.shared.skipToNextEntry()
             return true
         } catch {
             guard isPlaybackRequestActive(requestID), !Task.isCancelled else { return false }
             plog("⚠️Apple Music skipNext failed: \(error.localizedDescription)")
             return false
         }
     }

     @discardableResult
     func skipToPreviousAppleMusic() async -> Bool {
         guard let requestID = activePlaybackRequestID else { return false }
         do {
             try await ApplicationMusicPlayer.shared.skipToPreviousEntry()
             return true
         } catch {
             guard isPlaybackRequestActive(requestID), !Task.isCancelled else { return false }
             plog("⚠️Apple Music skipPrev failed: \(error.localizedDescription)")
             return false
         }
     }

     /// Primuse 托管的队列里切到紧挨着的那一条(#94)。系统里装着的那段当前条就是
     /// `currentEntryID`、挨着的正是 `targetEntryID` 时直接 skipToNext/PreviousEntry,
     /// 不再整段重装 —— 几百首的队列每按一次下一首都重建一遍, 换歌要等好一阵。
     /// 返回 true 表示系统已经停在目标那一条上; false 时调用方照旧重装队列。
     func skipManagedQueueNatively(
         from currentEntryID: UUID,
         to targetEntryID: UUID,
         direction: AppleMusicManagedSkipPolicy.Direction,
         requestID: UUID
     ) async -> Bool {
         guard isPlaybackRequestActive(requestID),
               playbackPhase(for: requestID) == .started,
               managedQueueEdit == nil,
               managedQueueProjection != nil,
               !recoveredWithSingleItem,
               !Task.isCancelled else { return false }
         refreshManagedQueueEntryIDs()
         let entries = ApplicationMusicPlayer.shared.queue.entries
         let nativeCurrentIndex = ApplicationMusicPlayer.shared.queue.currentEntry.flatMap { current in
             entries.firstIndex { $0.id == current.id }
         }
         guard AppleMusicManagedSkipPolicy.canSkipNatively(
             entryIDs: entries.map { managedQueueEntryIDs[$0.id] },
             currentIndex: nativeCurrentIndex,
             currentEntryID: currentEntryID,
             targetEntryID: targetEntryID,
             direction: direction
         ) else { return false }
         do {
             switch direction {
             case .forward: try await ApplicationMusicPlayer.shared.skipToNextEntry()
             case .backward: try await ApplicationMusicPlayer.shared.skipToPreviousEntry()
             }
         } catch {
             guard isPlaybackRequestActive(requestID), !Task.isCancelled else { return false }
             plog("Apple Music managed skip \(direction.rawValue) failed: \(error.localizedDescription)")
             return false
         }
         // skip 返回时 currentEntry 不一定已经换好: 最多等 1 秒看它落到目标那条上。
         for _ in 0..<20 {
             guard isPlaybackRequestActive(requestID),
                   managedQueueEdit == nil,
                   !Task.isCancelled else { return false }
             refreshManagedQueueEntryIDs()
             if let current = ApplicationMusicPlayer.shared.queue.currentEntry,
                let entryID = managedQueueEntryIDs[current.id] {
                 if entryID == targetEntryID {
                     // 换曲由我们发起, 曲末观测窗口按新的一首重开(和轮询里遇到新 entry 一样),
                     // 再立刻同步一拍, 镜像不用等下一次 0.5 秒轮询就能收养这次换歌。
                     lastObservedEntryID = current.id
                     hasObservedActivePlayback = false
                     lastObservedPlaybackTime = nil
                     furthestObservedPlaybackTime = 0
                     nearEndStallSampleCount = 0
                     await tickAppleMusicState(requestID: requestID)
                     return true
                 }
                 if entryID != currentEntryID {
                     plog("Apple Music managed skip \(direction.rawValue) landed on an unexpected entry")
                     return false
                 }
             }
             try? await Task.sleep(for: .milliseconds(50))
         }
         plog("Apple Music managed skip \(direction.rawValue) did not reach the target entry in time")
         return false
     }

    func play(_ song: MusicKit.Song) async {
        let requestID = beginPlaybackRequest()
        // 让 Primuse 自家播放器先停掉, audio session 让给 ApplicationMusicPlayer。
        // 否则: 本地正在播 → 用户点 Apple Music row → ApplicationMusicPlayer 接管
        // audio session, 但 AudioPlayerService.currentSong 还在, mini player
        // 一直显示本地歌, 看不出切换了 (Apple Music 才是当前的实际播放)。
        NotificationCenter.default.post(name: .primuseAppleMusicWillPlay, object: requestID)

        let operation = Task { @MainActor [weak self] in
            guard let self else { return }
            if let preparePlaybackHandoff = self.preparePlaybackHandoff {
                guard await preparePlaybackHandoff(requestID),
                      self.isPlaybackRequestPending(requestID),
                      !Task.isCancelled else { return }
            }
            await self.performCatalogPlay(song, requestID: requestID)
        }
        catalogPlaybackTask = operation
        await operation.value
        if isPlaybackRequestActive(requestID) {
            catalogPlaybackTask = nil
        }
    }

    private func performCatalogPlay(_ song: MusicKit.Song, requestID: UUID) async {
        let commandGeneration = playbackCommandGeneration
        guard !wasPausedByUser else { return }
        // 订阅探测 + 清上次错误 ── 没订阅 / 不支持时直接 bail, 避免触发 player
        // 的边界 case。
        guard await ensurePlayablePreflight(for: .catalog, requestID: requestID) else {
            return
        }
        guard isPlaybackRequestPending(requestID),
              playbackCommandGeneration == commandGeneration,
              !wasPausedByUser,
              !Task.isCancelled else { return }

        let player = ApplicationMusicPlayer.shared
#if os(iOS)
        player.transition = configuredTransition()
#endif
        // 乐观先把 nowPlayingSong 设上 — MusicKit 的 play() 在 iOS 26 上经常误抛
        // MPMusicPlayerControllerErrorDomain error 2 (即便音频实际已经开始播),
        // 不能等 try 成功才设, 否则 UI 永远不显示 mini player。
        nowPlayingSong = song
        currentDuration = song.duration ?? 0
        isAppleMusicPlaying = true
        resetPlaybackEndObservation()
        observePlaybackStatusIfNeeded(requestID: requestID)
        do {
            try await startLibraryQueue(
                songs: [song], index: 0, entryIDs: nil, source: .catalog,
                commandGeneration: commandGeneration, requestID: requestID, requestCanContinue: { true }
            )
            guard isPlaybackRequestPending(requestID),
                  playbackCommandGeneration == commandGeneration,
                  !wasPausedByUser,
                  !Task.isCancelled else {
                quiesceStalePlaybackIfNeeded(requestID: requestID)
                return
            }
            markPlaybackStarted(requestID)
        } catch is CancellationError {
            quiesceStalePlaybackIfNeeded(requestID: requestID)
        } catch {
            guard isPlaybackRequestPending(requestID),
                  playbackCommandGeneration == commandGeneration,
                  !wasPausedByUser,
                  !Task.isCancelled else {
                quiesceStalePlaybackIfNeeded(requestID: requestID)
                return
            }
            logQueueStartFailure(error, context: "catalog item")
            let failure = userFacingPlaybackFailure(error, catalogPlaybackWasVerified: true)
            failPlaybackRequest(requestID, message: failure.message, stopsSource: failure.stopsSource)
            // 不清 nowPlayingSong — 让 mini player 保留, 用户能看到自己点了
            // 哪首歌, 并通过 lastPlaybackError UI 看到错误原因。否则用户
            // 体验是 "点了没反应" + 没 mini player + 看不到任何错误。
            isAppleMusicPlaying = false
            resetPlaybackEndObservation()
        }
    }

#if os(iOS)
    /// MusicKit currently exposes only none/fixed crossfade on iOS. Smart
    /// boundary analysis requires decoded PCM, which DRM catalog streams do not
    /// expose, so Apple Music intentionally honors the duration as a fixed fade.
    private func configuredTransition() -> MusicKit.MusicPlayer.Transition {
        let settings = playbackSettings.snapshot()
        if settings.outputMode == .effects, settings.crossfadeEnabled {
            return .crossfade(duration: settings.crossfadeDuration)
        }
        return .none
    }
#endif

    private func playbackPositionForRestore(_ requestID: UUID) -> TimeInterval {
        if managedQueueEdit != nil || queueRebuildPolicy.lostQueueRequestID == requestID {
            return currentPlaybackTime
        }
        if let id = nowPlayingQueueEntryID, returnPosition.isCorrecting(id, at: ProcessInfo.processInfo.systemUptime) {
            return currentPlaybackTime
        }
        return ApplicationMusicPlayer.shared.playbackTime
    }

    /// Explicit commands stay idempotent when Lock Screen sends Play or Pause
    /// after MusicKit's state changed independently of Primuse's last mirror.
    @discardableResult
    func pauseAppleMusic() -> Bool {
        guard let requestID = activePlaybackRequestID else { return false }
        let playbackTime = playbackPositionForRestore(requestID)
        returnPosition = .init()
        playbackCommandGeneration &+= 1
        if playbackTime.isFinite, playbackTime >= 0 {
            currentPlaybackTime = playbackTime
        }
        if ApplicationMusicPlayer.shared.state.playbackStatus == .playing {
            ApplicationMusicPlayer.shared.pause()
        }
        isAppleMusicPlaying = false
        wasPausedByUser = true
        managedQueueEdit?.intent.pause()
        externalStateCancellable?.cancel()
        externalStateCancellable = nil
        playbackStatusObservation?.cancel()
        playbackStatusObservation = nil
        observeExternalResumeWhilePaused(requestID: requestID)
        return true
    }

    private func observeExternalResumeWhilePaused(requestID: UUID) {
        externalStateCancellable?.cancel()
        externalStateCancellable = ApplicationMusicPlayer.shared.state.objectWillChange
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isPlaybackRequestActive(requestID), self.managedQueueEdit == nil else { return }
                    if ApplicationMusicPlayer.shared.state.playbackStatus == .playing {
                        self.externalStateCancellable?.cancel()
                        self.externalStateCancellable = nil
                        self.wasPausedByUser = false
                        self.observePlaybackStatusIfNeeded(requestID: requestID)
                        await self.tickAppleMusicState(requestID: requestID)
                    }
                }
            }
    }

    @discardableResult
    func resumeAppleMusic() -> Bool {
        guard let requestID = activePlaybackRequestID else { return false }
        externalStateCancellable?.cancel()
        externalStateCancellable = nil
        playbackCommandGeneration &+= 1
        let commandGeneration = playbackCommandGeneration
        let player = ApplicationMusicPlayer.shared
        let resumeEntryID = player.queue.currentEntry?.id
        if managedQueueEdit == nil, player.state.playbackStatus != .playing,
           !queueRebuildPolicy.resumesInPlace(requestID: requestID, hasCurrentEntry: resumeEntryID != nil),
           let onQueueRebuildNeeded {
            plog("Apple Music has no queue to resume; rebuilding at \(String(format: "%.1f", currentPlaybackTime))s")
            onQueueRebuildNeeded(requestID, currentPlaybackTime)
            return true
        }
        wasPausedByUser = false
        isPlaybackInterrupted = false
        lastPlaybackError = nil
        observePlaybackStatusIfNeeded(requestID: requestID)
        if managedQueueEdit != nil {
            managedQueueEdit?.intent.requestPlay()
            return true
        }
        if player.state.playbackStatus == .playing {
            isAppleMusicPlaying = true
            return true
        }
        let resumeTime = playbackPositionForRestore(requestID)
        Task { @MainActor [weak self] in
            guard let self,
                  self.isPlaybackRequestActive(requestID),
                  self.playbackCommandGeneration == commandGeneration,
                  !self.wasPausedByUser else { return }
            do {
                try await AppleMusicQueueRecoveryPolicy.resumePlayback(
                    hasCurrentEntry: resumeEntryID != nil,
                    canContinue: {
                        self.isPlaybackRequestActive(requestID)
                            && self.playbackCommandGeneration == commandGeneration
                            && !self.wasPausedByUser
                            && ApplicationMusicPlayer.shared.queue.currentEntry?.id == resumeEntryID
                    },
                    isPlaying: { ApplicationMusicPlayer.shared.state.playbackStatus == .playing },
                    play: { try await ApplicationMusicPlayer.shared.play() },
                    prepare: { try await ApplicationMusicPlayer.shared.prepareToPlay() },
                    restorePosition: {
                        if resumeTime.isFinite, resumeTime >= 0 {
                            ApplicationMusicPlayer.shared.playbackTime = resumeTime
                        }
                    },
                    onRetry: { error in
                        let nsError = error as NSError
                        plog("Apple Music resume failed (domain=\(nsError.domain), code=\(nsError.code)); retrying prepare after delay")
                    }
                )
            } catch is CancellationError {
                self.quiesceStalePlaybackIfNeeded(requestID: requestID)
                return
            } catch {
                guard self.isPlaybackRequestActive(requestID),
                      self.playbackCommandGeneration == commandGeneration,
                      !self.wasPausedByUser,
                      !Task.isCancelled,
                      ApplicationMusicPlayer.shared.queue.currentEntry?.id == resumeEntryID else {
                    self.quiesceStalePlaybackIfNeeded(requestID: requestID)
                    return
                }
                self.logQueueStartFailure(error, context: "resume")
                if !self.handleLostQueue(error, requestID: requestID, position: resumeTime, trigger: .resume) {
                    self.lastPlaybackError = self.userFacingPlaybackFailure(error).message
                }
            }
            guard self.isPlaybackRequestActive(requestID),
                  self.playbackCommandGeneration == commandGeneration,
                  !self.wasPausedByUser,
                  !Task.isCancelled else {
                self.quiesceStalePlaybackIfNeeded(requestID: requestID)
                return
            }
            self.isAppleMusicPlaying = ApplicationMusicPlayer.shared.state.playbackStatus == .playing
        }
        return true
    }

    /// Mini-player toggle delegates to the same explicit operations used by
    /// remote Play and Pause commands.
    func togglePlayPauseAppleMusic() {
        if ApplicationMusicPlayer.shared.state.playbackStatus == .playing {
            _ = pauseAppleMusic()
        } else {
            _ = resumeAppleMusic()
        }
    }

    func stopAppleMusic() {
        playbackCommandGeneration &+= 1
        catalogPlaybackTask?.cancel()
        catalogPlaybackTask = nil
        playbackRequestState = nil
        resetPublishedPlaybackState()
    }

    private func resetPublishedPlaybackState() {
        // 先取消 polling, 否则 stop() 不清空 queue, 下个 tick 会从残留的
        // queue.currentEntry 把 nowPlayingSong 复活, mini player 关不掉。
        externalStateCancellable?.cancel()
        externalStateCancellable = nil
        playbackStatusObservation?.cancel()
        playbackStatusObservation = nil
        resetPlaybackEndObservation()
        ApplicationMusicPlayer.shared.stop()
        nowPlayingSong = nil
        nowPlayingRawSongID = nil
        nowPlayingQueueEntryID = nil
        managedQueueEntryIDs = [:]
        managedQueueProjection = nil
        installedManagedQueue.reset()
        managedQueueEdit = nil
        lastObservedEntryID = nil
        returnPosition = .init()
        recoveredWithSingleItem = false
        catalogSubstituteFor = nil
        rejectedLibraryItemRequestID = nil
        isAppleMusicPlaying = false
        currentPlaybackTime = 0
        currentDuration = 0
        queueSongs = []
        nativeQueueSnapshot = AppleMusicQueueSnapshotCache()
        lastPlaybackError = nil
    }

    /// 监听 ApplicationMusicPlayer.state, 把 playbackStatus / playbackTime / queue
     /// / repeatMode / shuffleMode 同步到本类的镜像字段。AudioPlayerService 通过
     /// @Observable 自动拿到这些变化, 投影成自己的 currentTime / queue / repeat
     /// 等让 NowPlayingView 复用同一份 UI。
     ///
     /// 0.5s polling ── ApplicationMusicPlayer 是 Combine ObservableObject 但跨
     /// actor 订阅麻烦, polling 简单可靠; NowPlayingView 的 interpolatedTime 在两次
     /// 采样间做线性外推, 进度条不会卡。
     private func observePlaybackStatusIfNeeded(requestID: UUID) {
         guard isPlaybackRequestActive(requestID), playbackStatusObservation == nil else { return }
         playbackStatusObservation = Task { [weak self] in
             while !Task.isCancelled {
                 try? await Task.sleep(for: .milliseconds(500))
                 guard let self,
                       self.isPlaybackRequestActive(requestID),
                       !Task.isCancelled else { return }
                 await self.tickAppleMusicState(requestID: requestID)
             }
         }
     }

     private func tickAppleMusicState(requestID: UUID) async {
         guard isPlaybackRequestActive(requestID),
               playbackPhase(for: requestID) == .started,
               managedQueueEdit == nil,
               !Task.isCancelled else { return }
         let player = ApplicationMusicPlayer.shared
         let status = player.state.playbackStatus
         let nowPlaying = status == .playing
         if status == .interrupted, !isPlaybackInterrupted { markPlaybackInterrupted() }
         // A failed replacement can expose another library copy until Play
         // reinstalls the lost queue. Keep the selected row and its position.
         if !nowPlaying, queueRebuildPolicy.lostQueueRequestID == requestID {
             playbackAudio = nil
             isAppleMusicPlaying = false
             return
         }
         refreshManagedQueueEntryIDs()
         let currentEntry = player.queue.currentEntry
         let entryID = currentEntry.flatMap { managedQueueEntryIDs[$0.id] }
         var playbackTime = player.playbackTime
         if nowPlaying || status == .paused, !isPlaybackInterrupted, !wasPausedByUser, let entryID {
             let uptime = ProcessInfo.processInfo.systemUptime
             let crossfade = playbackSettings.outputMode == .effects && playbackSettings.crossfadeEnabled
                ? playbackSettings.crossfadeDuration : 0
             if returnPosition.observe(entryID: entryID, time: playbackTime, at: uptime,
                                       crossfade: crossfade, isPlaying: nowPlaying) {
                 guard player.queue.currentEntry?.id == currentEntry?.id else { return }
                 plog("Apple Music restarting returning queue entry at zero, previous time=\(playbackTime)")
                 player.playbackTime = 0
                 playbackTime = 0
             } else if returnPosition.isCorrecting(entryID, at: uptime) {
                 playbackTime = 0
             }
         }
         let rawSong: MusicKit.Song? = {
             guard status != .stopped, let currentEntry else { return nil }
             // A catalog fallback still represents the selected library row, even with duplicate recordings.
             if let catalogSubstituteFor, player.queue.entries.count == 1 { return catalogSubstituteFor }
             if let song = Self.song(in: currentEntry) { return song }
             // A resolved local-file entry may have title/subtitle but no item.
             // Use the song belonging to this verified queue occurrence.
             guard let entryID = managedQueueEntryIDs[currentEntry.id],
                   let projection = managedQueueProjection,
                   let index = projection.entryIDs.firstIndex(of: entryID) else { return nil }
             return projection.songs[index]
         }()
         let canonicalSong = rawSong.map { AppServices.shared.appleMusicLibrary.canonicalForNowPlaying($0) }
#if os(iOS)
         // MusicKit 可能在同一首歌中切换档位；读取时队列已切歌就等下一次采样。
         var audio: PlaybackAudio?
         if nowPlaying || status == .paused, let canonicalSong, let variant = player.state.audioVariant,
            player.queue.currentEntry?.id == currentEntry?.id {
             audio = PlaybackAudio(requestID: requestID, queueEntryID: entryID,
                                   itemID: canonicalSong.id.rawValue, variant: variant)
         }
         if playbackAudio != audio { playbackAudio = audio }
#endif
         // 新条目可能先以暂停状态出现。确认换曲就清掉上一首的进度，收尾时仅重建原生 ID 则保留。
         let changedTrack = status != .stopped && AppleMusicPlaybackEndPolicy.changedTrack(
             previousEntry: nowPlayingQueueEntryID, currentEntry: entryID,
             previousSong: nowPlayingSong?.id.rawValue, currentSong: canonicalSong?.id.rawValue)
         if let entry = currentEntry, changedTrack ||
            (entry.id != lastObservedEntryID && (nowPlaying || furthestObservedPlaybackTime <= 5)) {
             lastObservedEntryID = entry.id
             hasObservedActivePlayback = false
             lastObservedPlaybackTime = nil
             furthestObservedPlaybackTime = 0
             nearEndStallSampleCount = 0
         }
         if nowPlayingQueueEntryID != entryID { nowPlayingQueueEntryID = entryID }

         // Refresh duration before evaluating the end state. MusicKit can
         // publish the first useful duration and the terminal status in
         // adjacent polling ticks.
         if let duration = canonicalSong?.duration ?? rawSong?.duration {
             currentDuration = duration
         } else if changedTrack {
             currentDuration = 0
         }

         if nowPlaying {
             hasObservedActivePlayback = true
             // A real backwards jump while still playing is a seek/restart,
             // not a natural-end time reset. Start the watchdog window over.
             if let previous = lastObservedPlaybackTime,
                playbackTime < previous - 1 {
                 furthestObservedPlaybackTime = playbackTime
                 nearEndStallSampleCount = 0
             } else {
                 furthestObservedPlaybackTime = max(furthestObservedPlaybackTime, playbackTime)
             }

             let madeProgress = lastObservedPlaybackTime.map {
                 playbackTime > $0 + 0.05
             } ?? true
             let nearEnd = AppleMusicPlaybackEndPolicy.isNearEnd(
                 duration: currentDuration,
                 playbackTime: playbackTime,
                 furthestObservedTime: furthestObservedPlaybackTime
             )
             if nearEnd && !madeProgress {
                 nearEndStallSampleCount += 1
             } else {
                 nearEndStallSampleCount = 0
             }
             if AppleMusicAudioSessionInterruptionPolicy.shouldClearSuppression(
                isPlaying: nowPlaying,
                madeProgress: madeProgress
             ) {
                 isPlaybackInterrupted = false
             }
         }
         lastObservedPlaybackTime = playbackTime

         let nearEnd = AppleMusicPlaybackEndPolicy.isNearEnd(
             duration: currentDuration,
             playbackTime: playbackTime,
             furthestObservedTime: furthestObservedPlaybackTime
         )
         let nativePosition = currentEntry.flatMap { current in
             player.queue.entries.firstIndex(where: { $0.id == current.id })
         }
         let hasNativeContinuation = nativePosition.map { $0 + 1 < player.queue.entries.count } == true
             || player.state.repeatMode == .all || player.state.repeatMode == .one
         let clockReset = AppleMusicPlaybackEndPolicy.clockResetAfterPlayback(
             playbackTime: playbackTime,
             furthestObservedTime: furthestObservedPlaybackTime,
             hasCurrentEntry: currentEntry != nil,
             duration: currentDuration
         )
         let endedAfterPlaying = !hasNativeContinuation && AppleMusicPlaybackEndPolicy.shouldAdvance(
             hasObservedActivePlayback: hasObservedActivePlayback,
             isStopped: status == .stopped,
             isPaused: status == .paused,
             wasPausedByUser: wasPausedByUser,
             isPlaybackInterrupted: isPlaybackInterrupted,
             isNearEnd: nearEnd,
             clockResetAfterPlayback: clockReset,
             reachedDuration: currentDuration > 0 && playbackTime.isFinite && playbackTime >= currentDuration,
             stalledNearEndSampleCount: nearEndStallSampleCount,
             stallSampleThreshold: Self.playbackEndStallSampleThreshold
         )
         // 播过之后停下却没判成曲末 —— 这一跃迁就是"播完不跳下一首"的现场。
         // 每次跃迁只打一行, 把判定用到的每个量都带上, 下次日志能直接定位。
         if hasObservedActivePlayback || changedTrack, !nowPlaying, !endedAfterPlaying, isAppleMusicPlaying {
             plog(
                 "⏸️ Apple Music stopped without an end verdict "
                     + "status=\(String(describing: status)) time=\(playbackTime) "
                     + "furthest=\(furthestObservedPlaybackTime) duration=\(currentDuration) "
                     + "nearEnd=\(nearEnd) clockReset=\(clockReset) "
                     + "interrupted=\(isPlaybackInterrupted) pausedByUser=\(wasPausedByUser) "
                     + "nativeContinuation=\(hasNativeContinuation) entries=\(player.queue.entries.count) changedTrack=\(changedTrack)"
             )
         }
         if isAppleMusicPlaying != nowPlaying {
             isAppleMusicPlaying = nowPlaying
         }
         if nowPlaying, lastPlaybackError != nil {
             lastPlaybackError = nil
         }
         // player 已 stop (用户点停止 / queue 自然播完) 时, 不再从残留 queue 回填
         // nowPlayingSong ── 否则 stopAppleMusic() 清掉的值会被复活, mini player
         // 关不掉。stopped 直接收摊本 tick。
         if endedAfterPlaying {
             plog("⏭️ Apple Music track end detected status=\(String(describing: status)) time=\(playbackTime) furthest=\(furthestObservedPlaybackTime) duration=\(currentDuration) stalledSamples=\(nearEndStallSampleCount)")
             resetPlaybackEndObservation()
             guard isPlaybackRequestActive(requestID),
                   playbackPhase(for: requestID) == .started else { return }
             onPlaybackEnded?(requestID)
             return
         }
         if status == .stopped {
             resetPlaybackEndObservation()
             return
         }
         // Publish from the current native occurrence even when a local-file
         // entry exposes only display metadata instead of a resolved Song.
         if let rawSong, let canonical = canonicalSong {
             let rawSongID = AppleMusicLibraryService.primuseSongID(forItemID: rawSong.id.rawValue)
             if nowPlayingRawSongID != rawSongID {
                 nowPlayingRawSongID = rawSongID
             }
             if nowPlayingSong?.id != canonical.id {
                 nowPlayingSong = canonical
             }
         }
         let pt = playbackTime
         // 浮点数微抖动也会触发 @Observable 通知, 0.05s 以内不动 cuts 掉低频闪烁。
         if abs(pt - currentPlaybackTime) > 0.05 {
             currentPlaybackTime = pt
         }
         // 托管队列由 Primuse 持有，消费者不会采用系统快照。读取全部 entry.item
         // 会同步查询 MediaLibrary，所以要在解析条目之前跳过这份无效投影。
         if let projected = nativeQueueSnapshot.snapshotIfChanged(
             primuseOwnsCanonicalQueue: managedQueueProjection != nil,
             entryIDs: { player.queue.entries.map(\.id) },
             project: {
                 let libraryService = AppServices.shared.appleMusicLibrary
                 return player.queue.entries.compactMap { entry -> PrimuseKit.Song? in
                     guard case .song(let song) = entry.item else { return nil }
                     return libraryService.canonicalPrimuseSong(for: song)
                 }
             }
         ) {
             if projected.map(\.id) != queueSongs.map(\.id) {
                 queueSongs = projected
             }
         }
         // repeat / shuffle 镜像
         let r = Self.mapRepeat(player.state.repeatMode)
         if r != repeatModeMirror { repeatModeMirror = r }
         let sh = (player.state.shuffleMode == .songs)
         if sh != shuffleEnabledMirror { shuffleEnabledMirror = sh }
     }

     /// 跳到指定时间 ── 直接赋值 playbackTime。系统 player 0.2s 内响应,
     /// AudioPlayerService.seek 调过来不需要 await。
     func seekAppleMusic(to time: TimeInterval) {
         returnPosition = .init()
         ApplicationMusicPlayer.shared.playbackTime = max(0, time)
         currentPlaybackTime = max(0, time)
     }

     /// Audio-session interruptions are not natural track endings. Keep the
     /// near-end watchdog suppressed until MusicKit's clock actually resumes.
     /// Do not turn an interruption into an explicit user pause: starting
     /// ApplicationMusicPlayer itself interrupts Primuse's dormant local
     /// AVAudioSession during a normal local-to-DRM queue transition.
     func markPlaybackInterrupted() {
         returnPosition = .init()
         playbackCommandGeneration &+= 1
         managedQueueEdit?.intent.pause()
         isPlaybackInterrupted = true
         nearEndStallSampleCount = 0
     }

     /// 起播还没确认时收到的打断: 同样压住曲末判定, 但不推进命令代数 ——
     /// 推进了, 正在进行的起播会把自己当成过期请求, 把刚出声的歌暂停掉。
     func markStartInterrupted() {
         isPlaybackInterrupted = true
         nearEndStallSampleCount = 0
     }

     /// 起播交接结束可以解除抑制。已播放的歌曲仍停着时，等用户播放或系统时钟再次前进。
     func markInterruptionEnded() {
         if !hasObservedActivePlayback || ApplicationMusicPlayer.shared.state.playbackStatus == .playing {
             isPlaybackInterrupted = false
         }
     }

     /// Starts a request generation synchronously, before AudioPlayerService
     /// installs its mirror. Every asynchronous lookup, preflight and playback
     /// result must still match this ID before it can publish state.
     @discardableResult
     func beginPlaybackRequest(id requestID: UUID = UUID()) -> UUID {
         playbackCommandGeneration &+= 1
         catalogPlaybackTask?.cancel()
         catalogPlaybackTask = nil
         // Publish the new owner before resetting observable fields so a
         // suspended mirror from the previous request rejects those changes.
         playbackRequestState = PlaybackRequestState(id: requestID, phase: .pending)
         resetPublishedPlaybackState()
         return requestID
     }

     func isPlaybackRequestActive(_ requestID: UUID) -> Bool {
         PlaybackRequestGenerationPolicy.shouldApplyResult(
             requestID: requestID,
             activeRequestID: activePlaybackRequestID,
             isCancelled: false
         )
     }

     func isPlaybackStartAuthorized(_ requestID: UUID) -> Bool {
         isPlaybackRequestActive(requestID) && !wasPausedByUser
     }

     private func quiesceStalePlaybackIfNeeded(requestID: UUID) {
         guard isPlaybackRequestActive(requestID),
               wasPausedByUser || isPlaybackInterrupted else { return }
         ApplicationMusicPlayer.shared.pause()
         isAppleMusicPlaying = false
     }

     func isPlaybackRequestPending(_ requestID: UUID) -> Bool {
         isPlaybackRequestActive(requestID)
             && playbackRequestState?.phase == .pending
     }

     /// 这个请求失败的原因换一首 Apple Music 歌也一样, 跳过去没有意义。
     func failureStopsSource(_ requestID: UUID) -> Bool {
         sourceWideFailureRequestID == requestID
     }

     /// 队列已经交给 MusicKit、还在等它确认起播。
     func isSystemStartInFlight(_ requestID: UUID) -> Bool {
         systemStartRequestID == requestID && isPlaybackRequestPending(requestID)
     }

     func playbackPhase(for requestID: UUID) -> PlaybackPhase? {
         guard playbackRequestState?.id == requestID else { return nil }
         return playbackRequestState?.phase
     }

     func failPlaybackRequest(_ requestID: UUID, message: String, stopsSource: Bool = false) {
         guard isPlaybackRequestPending(requestID) else { return }
         if stopsSource { sourceWideFailureRequestID = requestID }
         externalStateCancellable?.cancel()
         externalStateCancellable = nil
         playbackStatusObservation?.cancel()
         playbackStatusObservation = nil
         ApplicationMusicPlayer.shared.stop()
         playbackRequestState = PlaybackRequestState(
             id: requestID,
             phase: .failed(message)
         )
         lastPlaybackError = message
         isAppleMusicPlaying = false
         currentPlaybackTime = 0
     }

     private func markPlaybackStarted(_ requestID: UUID) {
         guard isPlaybackRequestPending(requestID) else { return }
         playbackRequestState = PlaybackRequestState(id: requestID, phase: .started)
         lastPlaybackError = nil
     }

     func cancelPlaybackRequest(_ requestID: UUID) {
         guard isPlaybackRequestActive(requestID) else { return }
         catalogPlaybackTask?.cancel()
         catalogPlaybackTask = nil
         playbackRequestState = nil
         resetPublishedPlaybackState()
     }

     private func setManagedQueueProjection(
         songs: [MusicKit.Song],
         entryIDs: [UUID]?,
         entries: [MusicKit.MusicPlayer.Queue.Entry]
     ) {
         installedManagedQueue.reset()
         guard let entryIDs, entryIDs.count == songs.count,
               entries.count == songs.count,
               Set(entryIDs).count == entryIDs.count,
               Set(entries.map(\.id)).count == entries.count else {
             managedQueueProjection = nil
             managedQueueEntryIDs = [:]
             return
         }
         managedQueueProjection = ManagedQueueProjection(
             songs: songs,
             songIDs: songs.map { $0.id.rawValue },
             entryIDs: entryIDs,
             identities: AppleMusicTrackIdentityIndex(songs.map(AppleMusicLibraryService.trackIdentity))
         )
         managedQueueEntryIDs = Dictionary(uniqueKeysWithValues: zip(entries.map(\.id), entryIDs))
     }

     private func rememberInstalledManagedQueue(attemptID: UUID) {
         guard let projection = managedQueueProjection else { return }
         let nativeEntryIDs = ApplicationMusicPlayer.shared.queue.entries.map(\.id)
         installedManagedQueue.complete(
             attemptID: attemptID, songIDs: projection.songIDs, entryIDs: projection.entryIDs,
             nativeEntryIDs: nativeEntryIDs
         )
         #if DEBUG && os(iOS)
         if PlayerUIUpdateDiagnostics.isEnabled {
             plog("UIProbe managedQueue installed requested=\(projection.entryIDs.count) accepted=\(nativeEntryIDs.count)")
         }
         #endif
     }

     private static func song(in entry: MusicKit.MusicPlayer.Queue.Entry) -> MusicKit.Song? {
         if case .song(let song) = entry.item { return song }
         return entry.transientItem as? MusicKit.Song
     }

     private func managedSongID(
         for entry: MusicKit.MusicPlayer.Queue.Entry, projection: ManagedQueueProjection
     ) -> String? {
         AppleMusicQueueMirrorPolicy.songID(
             resolvedIdentity: Self.song(in: entry).map(AppleMusicLibraryService.trackIdentity),
             entryTitle: entry.title, entrySubtitle: entry.subtitle, identities: projection.identities
         )
     }

     private func refreshManagedQueueEntryIDs() {
         guard let projection = managedQueueProjection else { return }
         let entries = ApplicationMusicPlayer.shared.queue.entries
         if entries.contains(where: { managedQueueEntryIDs[$0.id] == nil }),
            let resolved = AppleMusicQueueMirrorPolicy.resolvedEntryIDs(
             nativeEntryIDs: entries.map(\.id),
             nativeSongIDs: entries.map { managedSongID(for: $0, projection: projection) },
             expectedSongIDs: projection.songIDs, queueEntryIDs: projection.entryIDs
         ) {
             managedQueueEntryIDs.merge(resolved) { _, new in new }
         }
         // currentEntry can resolve before the corresponding entries snapshot.
         if let current = ApplicationMusicPlayer.shared.queue.currentEntry,
            managedQueueEntryIDs[current.id] == nil,
            let entryID = AppleMusicQueueMirrorPolicy.uniqueEntryID(
                songID: managedSongID(for: current, projection: projection),
                expectedSongIDs: projection.songIDs, queueEntryIDs: projection.entryIDs
            ) {
             managedQueueEntryIDs[current.id] = entryID
         }
     }

     /// Rebuild an edited queue without confusing repeated occurrences in MusicKit.
     func updateManagedQueue(
         songs: [MusicKit.Song],
         entryIDs: [UUID],
         currentEntryID: UUID,
         repeatMode: PrimuseKit.RepeatMode,
         requestID: UUID
     ) async {
         guard isPlaybackRequestActive(requestID), playbackPhase(for: requestID) == .started,
               !Task.isCancelled, !recoveredWithSingleItem,
               songs.count == entryIDs.count,
               Set(entryIDs).count == entryIDs.count,
               let selectedIndex = entryIDs.firstIndex(of: currentEntryID) else { return }
         refreshManagedQueueEntryIDs()
         // Queue edits may arrive before the next mirror tick, or after a
         // native advance. Validate against the current native occurrence.
         guard let current = ApplicationMusicPlayer.shared.queue.currentEntry,
               managedQueueEntryIDs[current.id] == currentEntryID else { return }
         let requestedSongIDs = songs.map { $0.id.rawValue }
         let nativeEntryIDs = ApplicationMusicPlayer.shared.queue.entries.map(\.id)
         if managedQueueEdit == nil,
            installedManagedQueue.matches(
                songIDs: requestedSongIDs,
                entryIDs: entryIDs,
                nativeEntryIDs: nativeEntryIDs
            ) == true {
             setAppleMusicRepeat(repeatMode == .all && nativeEntryIDs.count != entryIDs.count ? .off : repeatMode)
             ApplicationMusicPlayer.shared.state.shuffleMode = .off
             #if DEBUG && os(iOS)
             if PlayerUIUpdateDiagnostics.isEnabled {
                 plog("UIProbe managedQueue reuse count=\(entryIDs.count)")
             }
             #endif
             return
         }
         if managedQueueEdit == nil,
            ApplicationMusicPlayer.shared.queue.entries.map({ managedQueueEntryIDs[$0.id] }) == entryIDs {
             setAppleMusicRepeat(repeatMode)
             ApplicationMusicPlayer.shared.state.shuffleMode = .off
             let installationID = installedManagedQueue.begin()
             installedManagedQueue.complete(
                 attemptID: installationID, songIDs: requestedSongIDs, entryIDs: entryIDs,
                 nativeEntryIDs: nativeEntryIDs
             )
             return
         }
         let updateID = UUID()
         let player = ApplicationMusicPlayer.shared
         let initialIntent = managedQueueEdit?.intent ?? AppleMusicQueueRebuildPolicy.EditIntent(
             nativeIsPlaying: player.state.playbackStatus == .playing,
             pausedByUser: wasPausedByUser, interrupted: isPlaybackInterrupted)
         let nativePosition = playbackPositionForRestore(requestID)
         currentPlaybackTime = nativePosition.isFinite ? max(0, nativePosition) : 0
         managedQueueEdit = (updateID, initialIntent)
         defer { if managedQueueEdit?.id == updateID { managedQueueEdit = nil } }
         // The mirror is suspended during replacement, so sample native interruptions after each await.
         func activeIntent() -> AppleMusicQueueRebuildPolicy.EditIntent? {
             guard isPlaybackRequestActive(requestID), managedQueueEdit?.id == updateID, !Task.isCancelled else { return nil }
             if player.state.playbackStatus == .interrupted, !isPlaybackInterrupted { markPlaybackInterrupted() }
             return managedQueueEdit?.intent
         }
         let entries = songs.map { MusicKit.MusicPlayer.Queue.Entry($0) }
         setManagedQueueProjection(songs: songs, entryIDs: entryIDs, entries: entries)
         let installationID = installedManagedQueue.begin()
         plog("Apple Music managed queue replace count=\(entryIDs.count) native=\(nativeEntryIDs.count) targetIndex=\(selectedIndex) playing=\(initialIntent.shouldPlay)")
         player.queue = ApplicationMusicPlayer.Queue(entries, startingAt: entries[selectedIndex])
         var reachedPlay = false
         do {
             try await ApplicationMusicPlayer.shared.prepareToPlay()
             guard let intent = activeIntent() else { return }
             refreshManagedQueueEntryIDs()
             guard let selected = player.queue.entries.first(where: {
                 managedQueueEntryIDs[$0.id] == currentEntryID
             }) else { return }
             if player.queue.currentEntry?.id != selected.id {
                 guard player.state.playbackStatus != .playing else { return }
                 player.queue.currentEntry = selected
             }
             nowPlayingQueueEntryID = currentEntryID
             lastObservedEntryID = selected.id
             setAppleMusicRepeat(repeatMode)
             player.state.shuffleMode = .off
             if intent.shouldPlay {
                 reachedPlay = true
                 try await ApplicationMusicPlayer.shared.play()
                 guard let latest = activeIntent(), let active = player.queue.currentEntry,
                       managedQueueEntryIDs[active.id] == currentEntryID else { return }
                 if !latest.shouldPlay, player.state.playbackStatus == .playing { player.pause() }
             } else if player.state.playbackStatus != .interrupted {
                 player.pause()
             }
             // The mirror is suspended during the edit, but an explicit seek
             // still updates this value and takes precedence over the snapshot.
             guard let active = player.queue.currentEntry, managedQueueEntryIDs[active.id] == currentEntryID else { return }
             player.playbackTime = currentPlaybackTime
             rememberInstalledManagedQueue(attemptID: installationID)
             queueRebuildPolicy.recordInstalled(requestID: requestID)
         } catch {
             guard let intent = activeIntent() else { return }
             if reachedPlay || player.state.playbackStatus == .playing, let active = player.queue.currentEntry,
                managedQueueEntryIDs[active.id] != currentEntryID { return }
             let failure: QueueStartFailure = reachedPlay ? .playing(error) : .preparing(error)
             logQueueStartFailure(failure, context: "queue edit")
             // The replaced queue is gone either way; MusicKit keeps failing until one is installed again.
             handleLostQueue(failure, requestID: requestID, position: currentPlaybackTime, trigger: intent.trigger)
         }
     }

     func retainCurrentManagedQueueEntry() {
         installedManagedQueue.reset()
         refreshManagedQueueEntryIDs()
         guard let current = ApplicationMusicPlayer.shared.queue.currentEntry,
               let entryID = managedQueueEntryIDs[current.id],
               let projection = managedQueueProjection,
               let index = projection.entryIDs.firstIndex(of: entryID) else { return }
         managedQueueProjection = ManagedQueueProjection(
             songs: [projection.songs[index]],
             songIDs: [projection.songIDs[index]], entryIDs: [entryID], identities: projection.identities
         )
         managedQueueEntryIDs = [current.id: entryID]
         ApplicationMusicPlayer.shared.queue.entries = [current]
         prepareForPrimuseManagedQueue()
     }

     /// Primuse supplies the already ordered segment; MusicKit must not
     /// independently shuffle it or repeat across an unavailable boundary.
     func prepareForPrimuseManagedQueue() {
         ApplicationMusicPlayer.shared.state.repeatMode = MusicKit.MusicPlayer.RepeatMode.none
         ApplicationMusicPlayer.shared.state.shuffleMode = .off
         repeatModeMirror = .off
         shuffleEnabledMirror = false
     }

     private func resetPlaybackEndObservation() {
         playbackAudio = nil
         hasObservedActivePlayback = false
         wasPausedByUser = false
         isPlaybackInterrupted = false
         lastObservedPlaybackTime = nil
         furthestObservedPlaybackTime = 0
         nearEndStallSampleCount = 0
     }

     func setAppleMusicRepeat(_ mode: PrimuseKit.RepeatMode) {
         let mk: MusicKit.MusicPlayer.RepeatMode
         switch mode {
         case .off: mk = MusicKit.MusicPlayer.RepeatMode.none
         case .all: mk = .all
         case .one: mk = .one
         }
         ApplicationMusicPlayer.shared.state.repeatMode = mk
         repeatModeMirror = mode
     }

     func setAppleMusicShuffle(_ enabled: Bool) {
         ApplicationMusicPlayer.shared.state.shuffleMode = enabled ? .songs : .off
         shuffleEnabledMirror = enabled
     }

     private static func mapRepeat(_ mk: MusicKit.MusicPlayer.RepeatMode?) -> PrimuseKit.RepeatMode {
         switch mk {
         case .one: return .one
         case .all: return .all
         default: return .off
         }
     }

    private static func mapStatus(_ status: MusicAuthorization.Status) -> AuthState {
        switch status {
        case .authorized: return .authorized
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .notDetermined
        }
    }
}
