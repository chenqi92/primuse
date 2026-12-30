import Foundation
@preconcurrency import WatchConnectivity
import SwiftUI
import WidgetKit
import AVFoundation

/// Watch 端的播放状态镜像。
///
/// 通过 WatchConnectivity 跟 iPhone 端的 `WatchSessionBridge` 配对:
/// - 接收 `sendMessage` (包含状态字段 + 可选封面 JPEG)
/// - 接收 `applicationContext` (latest-only 快照, 不可达时的 fallback)
/// - 接收 `userInfo` (表盘优先状态 / 队列)
/// - 通过 `sendMessage` 发控制指令 (toggle / next / prev / seek / playSong)
@MainActor
@Observable
final class WatchPlayerStore: NSObject, WCSessionDelegate {
    var songID: String = ""
    var title: String = ""
    var artist: String = ""
    var album: String = ""
    var isPlaying: Bool = false
    var isLoading: Bool = false
    var isLiveStream: Bool = false
    var duration: TimeInterval = 0
    var currentTime: TimeInterval = 0
    /// 跟随 iPhone 推过来的 ThemeService accentColor; 默认深海青。
    var accent: Color = Color(red: 0.078, green: 0.490, blue: 0.541)
    var currentLyric: String = ""
    var queueCount: Int = 0
    var coverImage: UIImage?
    /// iPhone 是否在线 (paired + reachable)。不在线时 UI 显示提示。
    var isReachable: Bool = false
    private(set) var showsDisconnected = false
    @ObservationIgnored private var connectionPresentation = WatchConnectionPresentation()
    private(set) var showsPlaybackInterface = false
    private var connectionRecoveryTask: Task<Void, Never>?
    /// 当前播放队列 ── iPhone 端推过来, 跟 iPhone 上"播放列表"一致。
    var queue: [WatchLibrarySong] = []
    /// iPhone 端队列的真实总长度。超大队列被 WatchSessionBridge 按字节截断后,
    /// `queue` 只含前若干首, 这里保留完整数目供 UI 提示。未截断时等于 queue.count。
    var queueTotalCount: Int = 0
    /// iPhone 端队列是否因超过 payload 上限被截断 (只推了前若干首)。
    var queueTruncated: Bool = false

    // MARK: 「更多」页与播放键

    /// 这首能不能标喜欢 (曲库里的歌、播客单集), 和锁屏那颗心同一口径。
    var canLike: Bool = false
    var isLiked: Bool = false
    /// 音乐才有播放方式; 电台和有声内容没有。
    var offersPlaybackModes: Bool = false
    var playbackMode: WatchPlaybackMode = .sequential
    /// 队列不到两首时随机打不开, 轮换时跳过。
    var allowsShuffle: Bool = false
    /// 有声内容的快进快退秒数; 0 表示是音乐, 显示上一首 / 下一首。
    var skipBackwardSeconds: Int = 0
    var skipForwardSeconds: Int = 0
    var skipBackwardSymbol: String = "gobackward.15"
    var skipForwardSymbol: String = "goforward.30"
    /// 电台收藏不止一台时, 上一首 / 下一首就是换台。
    var canSwitchStation: Bool = false
    /// 这首有没有歌词 (间奏时 currentLyric 也是空的, 靠它区分)。
    var hasLyrics: Bool = false
    var nextLyric: String = ""
    /// iPhone 现在把声音放到哪。kind: iphone / headphones / bluetooth / airplay / car / display / cast / other。
    var outputName: String = ""
    var outputKind: String = ""
    /// 主色够亮时播放键上的图标改用深色, 不然白色主题下白底白字。
    var accentIsLight: Bool = false
    /// iPhone 音量刚变过一次就加一 (转表冠、按 iPhone 音量键都算)。正在播放页平时藏着
    /// 音量控件, 看到它变才亮出来。
    private(set) var volumeActivity = 0
    /// 已经处理过的最近一次音量变化 (iPhone 的时间戳), 同一次变化随后续状态重复推来时不再算。
    private var lastVolumeChangedAt: TimeInterval = 0

    @ObservationIgnored private var phoneLyrics: WatchLyricWindow?
    private var sentTimeAnchor: TimeInterval = 0
    private var sentCurrentTime: TimeInterval = 0
    /// iPhone 那边的实际倍速 (有声书常开 1.5、2 倍), 外推进度按它走。
    var playbackRate: Double = 1
    var canToggleVoiceBoost: Bool = false
    var voiceBoostEnabled: Bool = false
    var canCycleSmartSpeed: Bool = false
    var smartSpeedLevel: String = "off"
    var canCyclePlaybackRate: Bool = false

    /// 用户最近一次主动 toggle play/pause 的时刻。1 秒内收到 iPhone 推过来
    /// 跟乐观值矛盾的 isPlaying 时暂不采纳 (大概率是命令到达 iPhone 之前
    /// 飞出的 stale 消息), 等命令处理完真实状态会盖过乐观值。
    private var lastUserToggleAt: Date = .distantPast
    /// 同理: 用户最近一次主动 seek 的时刻。1 秒内 iPhone 推过来的 currentTime
    /// 如果偏离乐观值 >2s 视为 stale, 忽略。
    private var lastUserSeekAt: Date = .distantPast
    /// 喜欢和播放方式同样先改本地, 窗口期内不让在途的旧状态改回去。
    private var lastUserLikeAt: Date = .distantPast
    private var lastUserModeAt: Date = .distantPast
    #if DEBUG
    /// 截图用的演示数据 (启动环境变量 PRIMUSE_WATCH_DEMO), 开着时不让真实连接状态覆盖。
    private(set) var isDemo = false
    /// PRIMUSE_WATCH_DEMO_SCREEN: 启动后直接打开的那一页 (queue / options / seek)。
    private(set) var demoScreen = ""
    #endif

    /// 上次写给 Complication 的曲目与播放状态 ── 表盘跟歌词无关, 进度圈自己走。
    /// 缓存它, 仅当其中任一字段变化时才 write + reload timeline, 避免播放有歌词的歌
    /// 时每隔几秒的歌词行推送都触发一次 reload, 耗尽 watchOS 每日刷新预算。
    @ObservationIgnored private var lastComplicationKey: WatchComplicationRefreshPolicy.Key?
    /// 上次写给表盘的「这首从哪一刻开始放」(播放中) 或「停在第几秒」(暂停)。
    /// 表盘的进度圈自己走, 只有拖了进度、偏差超过几秒才需要重写。
    @ObservationIgnored private var lastComplicationPosition: TimeInterval?

    private let session: WCSession?
    @ObservationIgnored private var sessionRefresh = WatchSessionRefresh()
    @ObservationIgnored private var delayedPlayback = DelayedWatchPlayback()
    nonisolated private let stateDelivery = WatchStateDelivery()
    nonisolated let offlineStorage: WatchOfflineStorage?
    let offlinePlayer = WatchOfflinePlayer()
    private(set) var offlineFiles: [WatchOfflineFile] = []
    var offlineError: String?
    @ObservationIgnored private var latestPhoneState: (snapshot: ContextSnapshot, cover: CoverUpdate)?
    @ObservationIgnored private var phoneQueue: [WatchLibrarySong] = []
    @ObservationIgnored private var phoneQueueTotal = 0
    @ObservationIgnored private var phoneQueueTruncated = false
    @ObservationIgnored private var hasDeferredPhoneState = false
    @ObservationIgnored private var hasDeferredPhoneQueue = false
    private var tickerTask: Task<Void, Never>?
    @ObservationIgnored private var tickerTaskInterval: UInt64?
    @ObservationIgnored private var isSceneDimmed = false
    private var lastOfflineCoverIdentity: ObjectIdentifier?
    private var hasDeliveredInitialOfflineCover = false
    @ObservationIgnored private var offlineReloadTask: Task<Void, Never>?
    @ObservationIgnored private var complicationTask: Task<Void, Never>?
    @ObservationIgnored private var pendingComplicationCover: CoverUpdate?

    override init() {
        do {
            let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("OfflineMusic", isDirectory: true)
            offlineStorage = try WatchOfflineStorage(root: root)
            var values = URLResourceValues(); values.isExcludedFromBackup = true
            var directory = root; try? directory.setResourceValues(values)
        } catch {
            offlineStorage = nil
            offlineError = error.localizedDescription
        }
        session = WCSession.isSupported() ? WCSession.default : nil
        super.init()
        offlinePlayer.onChange = { [weak self] in self?.updateOfflineState(includeCover: true) }
        offlinePlayer.onVolumeChange = { [weak self] in self?.volumeActivity &+= 1 }
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if let demo = environment["PRIMUSE_WATCH_DEMO"] {
            demoScreen = environment["PRIMUSE_WATCH_DEMO_SCREEN"] ?? ""
            applyDemo(demo)
            refreshTicker()
            return
        }
        #endif
        session?.delegate = self
        activateSessionIfNeeded()
        refreshTicker()
    }
}

extension WatchPlayerStore {
    private var updatesPlaybackInterface: Bool { connectionPresentation.isActive || isSceneDimmed }

    var usesSkipIntervals: Bool { skipBackwardSeconds > 0 && skipForwardSeconds > 0 }
    /// 上一首 / 下一首两颗键在不在: 音乐和有声内容都在, 电台只有能换台时在。
    var showsSideTransport: Bool { !isLiveStream || canSwitchStation }

    /// 队列被截断时的提示文案 (例如「仅显示前 300 首, 共 412 首」), 未截断返回 nil。
    /// UI 可直接绑定此属性在列表顶部给出说明, 避免用户误以为队列只有这么多。
    var queueTruncationNotice: String? {
        guard queueTruncated else { return nil }
        return WatchString("ext.watch.queue.truncationNotice", queue.count, queueTotalCount)
    }
    var isOfflinePlayback: Bool { offlinePlayer.current != nil }
    var showsPhoneDisconnected: Bool { showsDisconnected && !isOfflinePlayback }

    /// 进度与歌词共用前台 100ms、落腕常亮 1s 的时钟。后台、暂停、加载中或没歌时停。
    private var desiredTickerInterval: UInt64? {
        let uiActive: Bool
        #if DEBUG
        uiActive = connectionPresentation.isActive || isDemo
        #else
        uiActive = connectionPresentation.isActive
        #endif
        guard uiActive || isSceneDimmed else { return nil }
        let interval: UInt64 = uiActive ? 100_000_000 : 1_000_000_000
        if isOfflinePlayback { return offlinePlayer.isPlaying ? interval : nil }
        return isPlaying && !isLoading && hasSong ? interval : nil
    }

    private func extrapolateCurrentTimeOnce() {
        if isOfflinePlayback {
            let time = offlinePlayer.currentTime
            if abs(time - currentTime) >= 0.02 { currentTime = time }
            if !offlinePlayer.lyrics.isEmpty {
                showLyricLines(WatchOfflineLyric.visibleLines(offlinePlayer.lyrics, at: time))
            }
            return
        }
        guard isPlaying, !isLoading, hasSong else { return }
        let nextTime = WatchPlaybackClock.position(sample: sentCurrentTime, anchor: sentTimeAnchor,
            now: Date().timeIntervalSince1970, duration: isLiveStream ? 0 : duration,
            rate: playbackRate, playing: isPlaying, loading: isLoading)
        if abs(nextTime - currentTime) >= 0.02 { currentTime = nextTime }
        if let phoneLyrics { showLyricLines(phoneLyrics.visibleLines(at: nextTime)) }
    }

    /// 按 `desiredTickerInterval` 外推 currentTime: 间隔变了就换一个任务, 不需要了就停。
    private func refreshTicker() {
        guard let interval = desiredTickerInterval else {
            tickerTask?.cancel()
            tickerTask = nil
            tickerTaskInterval = nil
            return
        }
        guard tickerTask == nil || tickerTaskInterval != interval else { return }
        tickerTask?.cancel()
        tickerTaskInterval = interval
        tickerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                guard !Task.isCancelled, let self else { return }
                guard self.desiredTickerInterval == interval else {
                    self.tickerTask = nil
                    self.tickerTaskInterval = nil
                    self.refreshTicker()
                    return
                }
                self.extrapolateCurrentTimeOnce()
            }
        }
    }

    /// 进度条 0...1。duration 为 0 时返回 0 避免 NaN。
    var progress: Double {
        guard duration > 0 else { return 0 }
        return min(1, max(0, currentTime / duration))
    }

    var hasSong: Bool { !songID.isEmpty }

    // MARK: - Commands → iPhone

    /// 乐观更新 ── 点击立即翻转本地 isPlaying, 让按钮图标 / 进度外推
    /// 立刻响应。iPhone 处理完命令后会回推真实状态, 200ms 内对齐;
    /// 万一命令失败, 1 秒窗口期过后 iPhone 推送会自动校正。
    func togglePlayPause() {
        if isOfflinePlayback { offlinePlayer.toggle(); return }
        guard canSendRealtimeCommand else {
            requestCurrentState()
            return
        }
        let previousPlaying = isPlaying
        let previousLoading = isLoading
        let previousCurrentTime = currentTime
        let previousSentTime = sentCurrentTime
        let previousAnchor = sentTimeAnchor
        if isLiveStream {
            let wasConnected = isPlaying || isLoading
            isPlaying = !wasConnected
            isLoading = false
        } else {
            isPlaying.toggle()
        }
        lastUserToggleAt = Date()
        if isPlaying {
            // 切到 "playing" 时校准外推基准, 否则 currentTime 会从 0 跳。
            sentCurrentTime = currentTime
            sentTimeAnchor = Date().timeIntervalSince1970
        }
        refreshTicker()
        send(["command": "togglePlayPause"]) { [weak self, issued = lastUserToggleAt] in
            guard let self, self.lastUserToggleAt == issued else { return }
            self.isPlaying = previousPlaying
            self.isLoading = previousLoading
            self.currentTime = previousCurrentTime
            if let lyrics = self.phoneLyrics { self.showLyricLines(lyrics.visibleLines(at: previousCurrentTime)) }
            self.sentCurrentTime = previousSentTime
            self.sentTimeAnchor = previousAnchor
            self.refreshTicker()
        }
    }
    func next() {
        if isOfflinePlayback { offlinePlayer.advance(); return }
        guard showsSideTransport else { return }
        send(["command": "next"])
    }
    func previous() {
        if isOfflinePlayback { offlinePlayer.advance(backwards: true); return }
        guard showsSideTransport else { return }
        send(["command": "previous"])
    }
    func seek(to time: TimeInterval) {
        if isOfflinePlayback { offlinePlayer.seek(time); return }
        guard !isLiveStream else { return }
        #if DEBUG
        if isDemo {
            _ = moveOptimistically(to: time)
            return
        }
        #endif
        guard canSendRealtimeCommand else {
            requestCurrentState()
            return
        }
        let rollback = moveOptimistically(to: time)
        send(["command": "seek", "time": currentTime], rollback: rollback)
    }

    /// 有声内容的快退 / 快进。iPhone 按同一套规则落点, 回推后对齐。
    func skipBackward() { skip(by: -skipBackwardSeconds, command: "skipBackward") }
    func skipForward() { skip(by: skipForwardSeconds, command: "skipForward") }

    private func skip(by seconds: Int, command: String) {
        guard usesSkipIntervals, !isLiveStream else { return }
        guard canSendRealtimeCommand else {
            requestCurrentState()
            return
        }
        let rollback = moveOptimistically(to: currentTime + TimeInterval(seconds))
        send(["command": command], rollback: rollback)
    }

    /// 先把本地进度挪过去, 返回发送失败时的还原。
    private func moveOptimistically(to time: TimeInterval) -> @MainActor @Sendable () -> Void {
        let previousTime = currentTime
        let previousSentTime = sentCurrentTime
        let previousAnchor = sentTimeAnchor
        let clamped = min(max(0, time), duration)
        lastUserSeekAt = Date()
        currentTime = clamped
        if let phoneLyrics { showLyricLines(phoneLyrics.visibleLines(at: clamped)) }
        sentCurrentTime = clamped
        sentTimeAnchor = Date().timeIntervalSince1970
        return { [weak self, issued = lastUserSeekAt] in
            guard let self, self.lastUserSeekAt == issued else { return }
            self.currentTime = previousTime
            if let lyrics = self.phoneLyrics { self.showLyricLines(lyrics.visibleLines(at: previousTime)) }
            self.sentCurrentTime = previousSentTime
            self.sentTimeAnchor = previousAnchor
        }
    }

    /// 发「设成喜欢 / 取消」而不是「切换」, 重发也不会改回去; 带上 songID, 期间换歌 iPhone 就不动。
    func setLiked(_ liked: Bool) {
        guard canLike else { return }
        guard canSendRealtimeCommand else {
            requestCurrentState()
            return
        }
        let previous = isLiked
        isLiked = liked
        lastUserLikeAt = Date()
        send(["command": "setLiked", "liked": liked, "songID": songID]) { [weak self] in
            self?.isLiked = previous
        }
    }

    /// 和 iPhone 队列页「播放方式」键一样轮换: 顺序 → 列表循环 → 单曲循环 → 随机。
    func cyclePlaybackMode() {
        if isOfflinePlayback {
            offlinePlayer.mode = offlinePlayer.mode.next(allowsShuffle: offlinePlayer.queue.count > 1)
            updateOfflineState()
            return
        }
        guard offersPlaybackModes else { return }
        guard canSendRealtimeCommand else {
            requestCurrentState()
            return
        }
        let previous = playbackMode
        let target = playbackMode.next(allowsShuffle: allowsShuffle)
        playbackMode = target
        lastUserModeAt = Date()
        send(["command": "setPlaybackMode", "mode": target.rawValue]) { [weak self] in
            self?.playbackMode = previous
        }
    }
    func requestCurrentState() {
        guard connectionPresentation.isActive, let session, session.activationState == .activated else { return }
        // 从手表主动查询可以唤醒 iPhone；抬腕时不要先用瞬时可达性挡住恢复。
        session.sendMessage(["command": "requestState"], replyHandler: nil,
                            errorHandler: Self.makeStateRequestErrorHandler(store: self))
    }

    func activateSessionIfNeeded() {
        guard let session, session.delegate === self, session.activationState == .notActivated,
              sessionRefresh.beginActivation() else { return }
        session.activate()
    }

    func prepareToFinishConnectivityRefresh() -> Bool {
        guard stateDelivery.isIdle else { return false }
        guard let session else { return true }
        let activated = session.activationState == .activated
        guard sessionRefresh.canFinish(activated: activated, pending: session.hasContentPending) else { return false }
        guard activated else { return true }
        // 有时后台唤醒先于代理回调。只补收本地尚未应用的快照，避免重复解码和刷新。
        let context = session.receivedApplicationContext
        let anchor = latestPhoneState?.snapshot.currentTimeAnchor ?? SharedNowPlayingState.lastPhoneAnchor
        guard DelayedWatchPlayback.isNewer(context, than: anchor) else { return true }
        receivePhoneState(context)
        return false
    }

    nonisolated private static func makeStateRequestErrorHandler(store: WatchPlayerStore) -> @Sendable (Error) -> Void {
        { [weak store] _ in
            Task { @MainActor in
                guard let store, store.connectionPresentation.isActive,
                      let session = store.session, session.activationState == .activated else { return }
                if !session.outstandingUserInfoTransfers.contains(where: {
                    $0.userInfo["command"] as? String == "requestState"
                }) {
                    session.transferUserInfo(["command": "requestState"])
                }
            }
        }
    }

    /// `dimmed`: 场景 inactive(落腕常亮)。这时不算活跃, 但计时器按秒继续走。
    func setActive(_ active: Bool, dimmed: Bool = false) {
        #if DEBUG
        if isDemo { return }
        #endif
        // 只有从前台落腕才延续常亮。后台唤醒也可能先经过 inactive。
        isSceneDimmed = !active && dimmed && updatesPlaybackInterface
        connectionPresentation.setActive(active, reachable: canSendRealtimeCommand, now: Date())
        refreshConnectionPresentation()
        if active {
            if !isOfflinePlayback {
                if hasDeferredPhoneQueue { presentPhoneQueue() }
                if hasDeferredPhoneState, let state = latestPhoneState {
                    presentContext(state.snapshot, cover: state.cover, isOffline: false)
                    hasDeferredPhoneState = false
                }
            }
            showsPlaybackInterface = connectionPresentation.hasEnteredForeground
            activateSessionIfNeeded()
            WatchWidgetAvailability.report(to: session)
            refreshOfflineFilesIfNeeded()
            extrapolateCurrentTimeOnce()
            requestCurrentState()
        }
        refreshTicker()
    }
    func play(songID: String) {
        if isOfflinePlayback, let file = offlineFiles.first(where: { $0.id == songID }) { playOffline(file); return }
        send(["command": "playSong", "songID": songID])
    }

    func playOffline(_ file: WatchOfflineFile) {
        guard file.isAudio, let offlineStorage else { return }
        offlinePlayer.play(file, in: offlineFiles.filter(\.isAudio), storage: offlineStorage)
    }

    func returnToPhone() {
        offlinePlayer.stop()
        lastOfflineCoverIdentity = nil
        hasDeliveredInitialOfflineCover = false
        pendingComplicationCover = nil
        presentPhoneQueue()
        coverImage = nil
        applyContext(latestPhoneState?.snapshot ?? ContextSnapshot([:]), cover: latestPhoneState?.cover ?? .clear)
        requestCurrentState()
    }

    func reloadOfflineFiles() {
        connectionPresentation.offlineFilesChanged()
        refreshOfflineFilesIfNeeded()
    }

    private func refreshOfflineFilesIfNeeded() {
        guard connectionPresentation.takeOfflineRefresh(playingOffline: isOfflinePlayback) else { return }
        guard let storage = offlineStorage else {
            offlineFiles = []
            return
        }
        offlineReloadTask?.cancel()
        offlineReloadTask = Task { [weak self] in
            let files = await Task.detached(priority: .utility) { storage.files() }.value
            guard !Task.isCancelled, let self else { return }
            self.offlineFiles = files
            if self.isOfflinePlayback {
                self.offlinePlayer.updateQueue(files.filter(\.isAudio))
                if !self.offlinePlayer.isLoading { self.offlinePlayer.reloadCompanions() }
            }
        }
    }

    func removeOffline(_ file: WatchOfflineFile) {
        do {
            if offlinePlayer.current?.id == file.id { returnToPhone() }
            try offlineStorage?.remove(file.path)
            reloadOfflineFiles()
        } catch { offlineError = WatchString("ext.watch.offline.fileFailed") + "\n" + error.localizedDescription }
    }

    private func updateOfflineState(includeCover: Bool = false) {
        guard let file = offlinePlayer.current else { return }
        let lines = WatchOfflineLyric.visibleLines(offlinePlayer.lyrics, at: offlinePlayer.currentTime)
        let output = AVAudioSession.sharedInstance().currentRoute.outputs.first
        let snapshot = ContextSnapshot([
            "songID": file.id, "title": file.title, "artist": file.artist, "album": file.album,
            "isPlaying": offlinePlayer.isPlaying, "isLoading": offlinePlayer.isLoading,
            "duration": offlinePlayer.duration, "currentTime": offlinePlayer.currentTime,
            "currentTimeAnchor": Date().timeIntervalSince1970, "queueCount": offlinePlayer.queue.count,
            "hasLyrics": !offlinePlayer.lyrics.isEmpty, "currentLyric": lines.current, "nextLyric": lines.next,
            "offersPlaybackModes": true, "playbackMode": offlinePlayer.mode.rawValue,
            "allowsShuffle": offlinePlayer.queue.count > 1,
            "outputName": output?.portName ?? "Apple Watch",
            "outputKind": WatchOfflineOutputRoute.kind(portType: output?.portType),
            "accentR": 0.078, "accentG": 0.490, "accentB": 0.541,
        ])
        let currentCoverIdentity = offlinePlayer.cover.map(ObjectIdentifier.init)
        let coverUpdate: CoverUpdate
        if includeCover, !offlinePlayer.isLoading,
           !hasDeliveredInitialOfflineCover || currentCoverIdentity != lastOfflineCoverIdentity {
            lastOfflineCoverIdentity = currentCoverIdentity
            hasDeliveredInitialOfflineCover = true
            coverUpdate = offlinePlayer.cover.map(CoverUpdate.image) ?? .clear
        } else {
            coverUpdate = .unchanged
        }
        applyContext(snapshot, cover: coverUpdate, isOffline: true)
        if queue.count != offlinePlayer.queue.count
            || zip(queue, offlinePlayer.queue).contains(where: { $0.id != $1.id }) {
            queue = offlinePlayer.queue.map { WatchLibrarySong(id: $0.id, title: $0.title, artist: $0.artist) }
            queueTotalCount = queue.count
            queueTruncated = false
        }
    }

    var canSendRealtimeCommand: Bool {
        guard let session else { return false }
        return session.activationState == .activated && session.isReachable
    }

    func send(
        _ message: [String: Any],
        rollback: (@MainActor @Sendable () -> Void)? = nil
    ) {
        guard let session, session.activationState == .activated else {
            rollback?()
            return
        }
        if session.isReachable {
            session.sendMessage(
                message,
                replyHandler: nil,
                errorHandler: Self.makeSendErrorHandler(store: self, rollback: rollback)
            )
            return
        }
        // iPhone 不可达 ── 控制类指令必须实时, 排队几小时后才执行的暂停 /
        // 切歌 / 拖进度对用户是惊吓而非帮助; 这里直接丢弃, 重新接通后用户
        // 重新点一次按钮即可。
        // 只有 requestState 这种幂等查询安全排队, 因为它"任意时刻拉最新状态"
        // 总是有意义的, 而且会在双方重新可达时被自然替换。
        let cmd = message["command"] as? String ?? ""
        if cmd == "requestState" {
            session.transferUserInfo(message)
        } else {
            rollback?()
            print("⌚️ drop \(cmd) — iPhone unreachable")
        }
    }

    /// WCSession 会在后台 queue 调用 errorHandler。handler 本体必须在
    /// nonisolated 上下文形成, 再显式切回 MainActor 访问 store 状态。
    nonisolated private static func makeSendErrorHandler(
        store: WatchPlayerStore,
        rollback: (@MainActor @Sendable () -> Void)?
    ) -> @Sendable (Error) -> Void {
        { [weak store] error in
            print("⌚️ sendMessage error: \(error.localizedDescription)")
            Task { @MainActor in
                rollback?()
                store?.requestCurrentState()
            }
        }
    }

    // MARK: - WCSessionDelegate

    nonisolated func session(_ session: WCSession,
                             activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {
        Task { @MainActor in
            self.sessionRefresh.activationCompleted()
            self.setReachable(self.canSendRealtimeCommand)
            if self.connectionPresentation.isActive { WatchWidgetAvailability.report(to: self.session) }
            self.requestCurrentState()
        }
    }

    nonisolated func session(_ session: WCSession,
                             didReceiveMessage message: [String: Any]) {
        if let kind = message["libraryKind"] as? String {
            applyLibraryUserInfo(kind: kind, message: message)
            return
        }
        receivePhoneState(message, holdsProcess: false)
    }

    nonisolated private func applyLibraryUserInfo(kind: String, message: [String: Any]) {
        guard kind == "queue" else { return }
        let ids = message["songIDs"] as? [String] ?? []
        let titles = message["titles"] as? [String] ?? []
        let artists = message["artists"] as? [String] ?? []
        let songs = zip(zip(ids, titles), artists).map { pair, artist in
            WatchLibrarySong(id: pair.0, title: pair.1, artist: artist)
        }
        // Wave B 的截断退路: 超大队列被按字节截断后, iPhone 端带上完整总数与
        // truncated 标记。缺省 (旧 payload / 未截断) 时 total 落到收到的条数。
        let total = message["totalCount"] as? Int ?? songs.count
        let truncated = message["truncated"] as? Bool ?? false
        Task { @MainActor in self.receivePhoneQueue(songs, total: total, truncated: truncated) }
    }

    private func receivePhoneQueue(_ songs: [WatchLibrarySong], total: Int, truncated: Bool) {
        phoneQueue = songs; phoneQueueTotal = total; phoneQueueTruncated = truncated
        guard !isOfflinePlayback else { return }
        if updatesPlaybackInterface { presentPhoneQueue() }
        else { hasDeferredPhoneQueue = true }
    }

    private func presentPhoneQueue() {
        queue = phoneQueue; queueTotalCount = phoneQueueTotal; queueTruncated = phoneQueueTruncated
        hasDeferredPhoneQueue = false
    }

    nonisolated func session(_ session: WCSession,
                             didReceiveApplicationContext applicationContext: [String: Any]) {
        receivePhoneState(applicationContext)
    }

    nonisolated private func receivePhoneState(_ state: [String: Any], checked: Bool = false, holdsProcess: Bool = true) {
        stateDelivery.begin(holdingProcess: holdsProcess)
        let snap = ContextSnapshot(state)
        let cover = Self.decodeCoverUpdate(state["coverJPEG"] as? Data)
        Task { @MainActor [self] in
            defer { self.stateDelivery.finish() }
            if !checked, !self.updatesPlaybackInterface, !self.isOfflinePlayback, let session = self.session,
               snap.currentTimeAnchor > (self.latestPhoneState?.snapshot.currentTimeAnchor ?? SharedNowPlayingState.lastPhoneAnchor),
               self.delayedPlayback.replaceIfStale(snap, session: session, beginDeliveryHold: { [stateDelivery] in
                   stateDelivery.begin(holdingProcess: true, timeout: .seconds(5))
                   return { stateDelivery.finish() }
               }, receive: { [weak self] in
                   self?.receivePhoneState($0, checked: true)
               }) { return }
            self.applyContext(snap, cover: cover)
            await self.complicationTask?.value
        }
    }

    nonisolated private static func decodeCoverUpdate(_ data: Data?) -> CoverUpdate {
        guard let data else { return .unchanged }
        if data.isEmpty { return .clear }
        return .jpeg(data, decoded: UIImage(data: data))
    }

    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        guard let data = file.metadata?[WatchOfflineFileMetadata.messageKey] as? Data,
              let metadata = try? JSONDecoder().decode(WatchOfflineFileMetadata.self, from: data) else { return }
        var failure: String?
        do {
            guard let offlineStorage else { throw WatchOfflineStorageError.invalidFile }
            try offlineStorage.receive(file.fileURL, metadata: metadata)
        } catch {
            failure = (error as? WatchOfflineStorageError)?.rawValue ?? "invalidFile"
        }
        var receipt: [String: Any] = ["watchFileReceipt": metadata.id]
        if let failure { receipt["error"] = failure }
        session.transferUserInfo(receipt)
        let result = failure
        Task { @MainActor in
            self.reloadOfflineFiles()
            if result != nil { self.offlineError = WatchString("ext.watch.offline.fileFailed") }
        }
    }

    nonisolated func session(_ session: WCSession,
                             didReceiveUserInfo userInfo: [String: Any] = [:]) {
        if ContextSnapshot.isComplicationState(userInfo) {
            receivePhoneState(userInfo)
        } else if let kind = userInfo["libraryKind"] as? String {
            applyLibraryUserInfo(kind: kind, message: userInfo)
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in
            let reachable = self.canSendRealtimeCommand
            self.setReachable(reachable)
            // 跟 iPhone 重新接通, 主动拉一次最新状态。
            if reachable { self.requestCurrentState() }
        }
    }

    private func setReachable(_ reachable: Bool) {
        #if DEBUG
        if isDemo { return }
        #endif
        guard updatesPlaybackInterface else { return }
        connectionPresentation.update(reachable: reachable, now: Date())
        refreshConnectionPresentation()
    }

    private func refreshConnectionPresentation() {
        connectionRecoveryTask?.cancel()
        isReachable = connectionPresentation.isReachable
        showsDisconnected = connectionPresentation.showsDisconnected(at: Date())
        guard connectionPresentation.isActive, !isReachable, !showsDisconnected,
              let since = connectionPresentation.unreachableSince else { return }
        let remaining = max(0, WatchConnectionPresentation.recoveryInterval - Date().timeIntervalSince(since))
        connectionRecoveryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(remaining))
            guard !Task.isCancelled, let self else { return }
            self.setReachable(self.canSendRealtimeCommand)
        }
    }

    fileprivate enum CoverUpdate: Sendable {
        case unchanged
        case clear
        case jpeg(Data, decoded: UIImage?)
        case image(UIImage)
    }

    @MainActor
    private func applyContext(_ snap: ContextSnapshot, cover: CoverUpdate, isOffline: Bool = false) {
        var cover = cover
        if !isOffline {
            // 实时消息、表盘优先投递和 applicationContext 可能乱序到达。
            let newest = latestPhoneState?.snapshot.currentTimeAnchor ?? SharedNowPlayingState.lastPhoneAnchor
            guard snap.currentTimeAnchor >= newest else { return }
            if let previous = latestPhoneState, previous.snapshot.songID == snap.songID, lastComplicationKey?.songID == snap.songID {
                switch (cover, previous.cover) {
                case (.clear, .clear) where !updatesPlaybackInterface || coverImage == nil: cover = .unchanged
                case let (.jpeg(data, _), .jpeg(old, _)) where data == old && (!updatesPlaybackInterface || coverImage != nil): cover = .unchanged
                default: break
                }
            }
            // 后台可能切走又切回原曲，不能沿用进入后台前留在界面上的封面。
            let cachedCover: CoverUpdate = switch cover {
            case .unchanged:
                if let previous = latestPhoneState, previous.snapshot.songID == snap.songID { previous.cover }
                else { .clear }
            default: cover
            }
            latestPhoneState = (snap, cachedCover)
            if isOfflinePlayback { return }
        }
        #if DEBUG
        if isDemo { return }
        #endif
        // 后台只给表盘发布快照。导航栈仍在，写入播放属性会唤起整页布局。
        let present = isOffline || updatesPlaybackInterface
        if !isOffline { hasDeferredPhoneState = !present }
        if present {
            presentContext(snap, cover: cover, isOffline: isOffline)
            refreshTicker()
        }
        switch cover {
        case .unchanged, .jpeg(_, nil): break
        default: pendingComplicationCover = cover
        }
        if !(isOffline && snap.isLoading) {
            publishComplicationIfNeeded(snap, isOffline: isOffline, isPlaying: present ? isPlaying : snap.isPlaying,
                                        currentTime: present ? currentTime : snap.currentTime)
        }
    }

    private func presentContext(_ snap: ContextSnapshot, cover: CoverUpdate, isOffline: Bool) {
        let now = Date()
        let songChanged = snap.songID != songID
        if songChanged {
            coverImage = nil
            if isOffline { lastOfflineCoverIdentity = nil; hasDeliveredInitialOfflineCover = false }
            lastUserToggleAt = .distantPast
            lastUserSeekAt = .distantPast
            lastUserLikeAt = .distantPast
            lastUserModeAt = .distantPast
        }

        songID = snap.songID; title = snap.title; artist = snap.artist; album = snap.album
        isLoading = snap.isLoading; isLiveStream = snap.isLiveStream; duration = snap.duration
        queueCount = snap.queueCount
        hasLyrics = snap.hasLyrics
        accent = Color(red: snap.accentR, green: snap.accentG, blue: snap.accentB)
        accentIsLight = Self.isLight(r: snap.accentR, g: snap.accentG, b: snap.accentB)
        canLike = snap.canLike; offersPlaybackModes = snap.offersPlaybackModes
        allowsShuffle = snap.allowsShuffle
        skipBackwardSeconds = snap.skipBackwardSeconds; skipForwardSeconds = snap.skipForwardSeconds
        if !snap.skipBackwardSymbol.isEmpty { skipBackwardSymbol = snap.skipBackwardSymbol }
        if !snap.skipForwardSymbol.isEmpty { skipForwardSymbol = snap.skipForwardSymbol }
        canSwitchStation = snap.canSwitchStation
        outputName = snap.outputName; outputKind = snap.outputKind; playbackRate = snap.playbackRate
        canToggleVoiceBoost = snap.canToggleVoiceBoost; voiceBoostEnabled = snap.voiceBoostEnabled
        canCycleSmartSpeed = snap.canCycleSmartSpeed; smartSpeedLevel = snap.smartSpeedLevel
        canCyclePlaybackRate = snap.canCyclePlaybackRate
        if snap.volumeChangedAt > lastVolumeChangedAt {
            lastVolumeChangedAt = snap.volumeChangedAt
            if abs(now.timeIntervalSince1970 - snap.volumeChangedAt) < 3 { volumeActivity &+= 1 }
        }
        if !(now.timeIntervalSince(lastUserLikeAt) < 1.5 && snap.isLiked != isLiked) { isLiked = snap.isLiked }
        let snapMode = WatchPlaybackMode(rawValue: snap.playbackMode) ?? .sequential
        if !(now.timeIntervalSince(lastUserModeAt) < 1.5 && snapMode != playbackMode) { playbackMode = snapMode }
        let staleToggle = now.timeIntervalSince(lastUserToggleAt) < 1.0 && snap.isPlaying != isPlaying
        if !staleToggle { isPlaying = snap.isPlaying }
        if !staleToggle, !(now.timeIntervalSince(lastUserSeekAt) < 1.0 && abs(snap.currentTime - currentTime) > 2.0) {
            sentCurrentTime = snap.currentTime; sentTimeAnchor = snap.currentTimeAnchor
            currentTime = isOffline ? snap.currentTime : snap.elapsed(at: now.timeIntervalSince1970, playing: isPlaying, position: snap.currentTime)
            phoneLyrics = isOffline ? nil : snap.lyricWindow
            showLyricLines(phoneLyrics?.visibleLines(at: currentTime) ?? (snap.currentLyric, snap.nextLyric))
        }

        switch cover {
        case .unchanged: break
        case .clear: coverImage = nil
        case .jpeg(_, let decoded): if let decoded { coverImage = decoded }
        case .image(let img): coverImage = img
        }
    }

    private func publishComplicationIfNeeded(_ snap: ContextSnapshot, isOffline: Bool, isPlaying: Bool, currentTime: TimeInterval) {
        let complicationKey = WatchComplicationRefreshPolicy.Key(
            songID: snap.songID, title: snap.title, artist: snap.artist,
            isPlaying: isPlaying, isLiveStream: snap.isLiveStream,
            durationSeconds: Int(exactly: snap.duration.rounded()) ?? 0,
            rateThousandths: Int((snap.playbackRate * 1000).rounded())
        )
        let now = Date().timeIntervalSince1970
        let elapsed = isOffline || updatesPlaybackInterface ? currentTime : snap.elapsed(at: now, playing: isPlaying, position: currentTime)
        let decision = WatchComplicationRefreshPolicy.evaluate(
            key: complicationKey, lastKey: lastComplicationKey, lastPosition: lastComplicationPosition,
            hasPendingCover: pendingComplicationCover != nil, isLiveStream: snap.isLiveStream,
            isLoading: snap.isLoading, isPlaying: isPlaying, duration: snap.duration,
            elapsed: elapsed, playbackRate: snap.playbackRate, now: now
        )
        guard decision.shouldPublish else { return }
        lastComplicationKey = complicationKey
        lastComplicationPosition = decision.nextPosition
        let coverToWrite = pendingComplicationCover
        pendingComplicationCover = nil
        let previous = complicationTask
        let snapshot = (songID: snap.songID, title: snap.title, artist: snap.artist, isPlaying: isPlaying,
                        isLiveStream: snap.isLiveStream, duration: snap.duration, elapsed: elapsed,
                        rate: snap.playbackRate, accent: (snap.accentR, snap.accentG, snap.accentB))
        complicationTask = Task.detached(priority: .utility) {
            await previous?.value
            if let coverToWrite {
                switch coverToWrite {
                case .clear: SharedNowPlayingState.writeCover(nil, songID: snapshot.songID)
                case .jpeg(let data, _): SharedNowPlayingState.writeCover(data, songID: snapshot.songID)
                case .image(let img): SharedNowPlayingState.writeCover(img.jpegData(compressionQuality: 0.7), songID: snapshot.songID)
                case .unchanged: break
                }
            }
            SharedNowPlayingState.write(
                songID: snapshot.songID, title: snapshot.title, artist: snapshot.artist,
                isPlaying: snapshot.isPlaying, isLiveStream: snapshot.isLiveStream,
                duration: snapshot.duration, elapsed: snapshot.elapsed,
                phoneAnchor: isOffline ? nil : snap.currentTimeAnchor,
                playbackRate: snapshot.rate, accent: snapshot.accent
            )
            WidgetCenter.shared.reloadTimelines(ofKind: SharedNowPlayingState.widgetKind)
        }
    }

    /// 相对亮度超过 0.6 就算浅色 (sRGB 近似, 够用来挑图标颜色)。
    static func isLight(r: Double, g: Double, b: Double) -> Bool { 0.2126 * r + 0.7152 * g + 0.0722 * b > 0.6 }

    /// 声音输出到哪的图标。AirPods 一类按系统给的设备名再细分。
    var outputSymbol: String {
        let name = outputName.lowercased()
        let isSpeaker = ["speaker", "soundbar", "soundlink", "音箱", "音响", "音響", "喇叭", "回音壁"].contains(where: name.contains)
        switch outputKind {
        case "iphone": return "iphone"
        case "watch": return "applewatch"
        case "headphones": return "headphones"
        case "bluetooth":
            if let airPods = Self.airPodsSymbol(for: name) { return airPods }
            if name.contains("beats") { return "beats.headphones" }
            return isSpeaker ? "hifispeaker.fill" : "headphones"
        case "airplay":
            if name.contains("homepod") { return "homepod.fill" }
            return (name.contains("apple tv") || name.contains("appletv")) ? "appletv.fill" : (isSpeaker ? "hifispeaker.fill" : "airplayaudio")
        case "car": return "car.fill"
        case "display": return "tv"
        case "cast": return "tv.and.hifispeaker.fill"
        default: return "speaker.wave.2.fill"
        }
    }

    /// iPhone 自己的扬声器显示成「iPhone」, 其余用系统给的设备名。
    var outputDisplayName: String { (outputKind == "iphone" || outputName.isEmpty) ? "iPhone" : outputName }

    private static func airPodsSymbol(for lowered: String) -> String? {
        guard lowered.contains("airpods") else { return nil }
        if lowered.contains("airpods max") { return "airpodsmax" }
        if lowered.contains("airpods pro") { return "airpodspro" }
        let p4 = #"airpods\s*(?:[\(\（\[][^0-9\)\）\]]{0,6})?4(?![0-9])"#, p3 = #"airpods\s*(?:[\(\（\[][^0-9\)\）\]]{0,6})?3(?![0-9])"#
        return lowered.range(of: p4, options: .regularExpression) != nil ? "airpods.gen4" : (lowered.range(of: p3, options: .regularExpression) != nil ? "airpods.gen3" : "airpods")
    }
}

#if DEBUG
extension WatchPlayerStore {
    /// 截图用的演示状态: PRIMUSE_WATCH_DEMO = music / lyrics / lyricsLong / audiobook / radio / offline / empty。
    /// 不连 iPhone；进度调节只更新演示时钟，其他按键仍走原有命令路径。
    fileprivate func applyDemo(_ kind: String) {
        isDemo = true
        showsPlaybackInterface = true
        isReachable = kind != "offline"
        showsDisconnected = !isReachable
        guard kind != "empty", kind != "offline" else { return }

        songID = "demo-current"
        isPlaying = true
        accent = Color(red: 0.86, green: 0.36, blue: 0.42)
        outputKind = "bluetooth"
        outputName = "AirPods Pro"
        queue = (1...14).map { index in
            WatchLibrarySong(
                id: index == 4 ? "demo-current" : "demo-\(index)",
                title: index == 4 ? "Midnight City Lights" : "Demo Track \(index)",
                artist: "Demo Artist"
            )
        }
        queueTotalCount = queue.count

        switch kind {
        case "audiobook":
            title = "Chapter 3: The Long Road Home"
            artist = "Demo Narrator"
            duration = 3_725
            sentCurrentTime = 1_284
            skipBackwardSeconds = 15
            skipForwardSeconds = 30
            skipBackwardSymbol = "gobackward.15"
            skipForwardSymbol = "goforward.30"
            canLike = false
        case "radio":
            title = "Demo FM 101.7"
            artist = ""
            isLiveStream = true
            canSwitchStation = true
            sentCurrentTime = 312
        default:
            title = "Midnight City Lights"
            artist = "Demo Artist"
            duration = 241
            sentCurrentTime = 87
            canLike = true
            isLiked = true
            offersPlaybackModes = true
            playbackMode = .repeatAll
            allowsShuffle = true
            hasLyrics = true
            currentLyric = kind == "lyricsLong"
                ? "Every street light hums along with the song we never wrote, and every window on the avenue answers with a chorus only the night can hear"
                : "Every street light hums along with the song we never wrote"
            nextLyric = "And the city keeps the time for us"
            if kind == "lyrics" || kind == "lyricsLong" {
                UserDefaults.standard.set(true, forKey: "watch.nowPlaying.showsLyrics")
            } else {
                UserDefaults.standard.removeObject(forKey: "watch.nowPlaying.showsLyrics")
            }
        }
        currentTime = sentCurrentTime
        sentTimeAnchor = Date().timeIntervalSince1970
        coverImage = Self.demoCover(accent: accent)
    }

    private static func demoCover(accent: Color) -> UIImage? {
        let renderer = ImageRenderer(content:
            ZStack {
                LinearGradient(
                    colors: [accent, Color(red: 0.18, green: 0.12, blue: 0.35)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Image(systemName: "music.note")
                    .font(.system(size: 60, weight: .bold))
                    .foregroundStyle(.white.opacity(0.85))
            }
            .frame(width: 160, height: 160)
        )
        renderer.scale = 2
        return renderer.uiImage
    }
}
#endif
