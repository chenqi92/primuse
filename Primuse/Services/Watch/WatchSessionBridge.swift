#if os(iOS)
import AVFoundation
import Foundation
import ImageIO
import Observation
import UIKit
import SwiftUI
@preconcurrency import WatchConnectivity
import PrimuseKit

/// iPhone 端的 Apple Watch 桥（可达走 `sendMessage`，不可达走 `updateApplicationContext` / `transferUserInfo`）。
@MainActor
final class WatchSessionBridge: NSObject {
    static let shared = WatchSessionBridge()

    private let session: WCSession?
    private weak var player: AudioPlayerService?
    private weak var library: MusicLibrary?
    private weak var theme: ThemeService?
    /// 仅推送状态变化，手表根据时间锚点自行外推播放进度。
    private var lastPushedSongID: String = ""
    private var lastPushedIsPlaying: Bool = false
    private var lastPushedIsLoading: Bool = false
    private var lastPushedIsLiveStream: Bool = false
    private var lastPushedTitle: String = ""
    private var lastPushedArtist: String = ""
    private var lastPushedLyric: String = ""
    /// Quantized RGB of the last delivered artwork accent. Cover extraction is
    /// asynchronous, so the color can change after the first state for a song.
    private var lastPushedAccentSignature: UInt32?
    /// 手表「更多」页与播放键用的其余状态(喜欢、播放方式、有声书快进快退、
    /// 下一句歌词、声音输出到哪)。任一项变了就再推一次。
    private var lastPushedExtras: WatchStateExtras?
    /// iPhone 现在的声音输出。读 currentRoute 要问一次音频会话, 不放进 0.5s 的
    /// tick 里反复读, 只在线路变化时刷新。
    private var cachedOutput = WatchOutputRoute(name: "", kind: "")
    private var routeChangeObserver: NSObjectProtocol?
    /// 最近一次 iPhone 音量变化的时刻 (手表转表冠、按音量键都算)。手表平时把音量控件藏着,
    /// 收到它才亮出来, 停下一会儿再淡出。手表 App 自己收不到表冠转动, 只能靠这边告诉它。
    private var lastVolumeChangeSignal: Date?
    private var volumeObservation: NSKeyValueObservation?
    /// 最近一次已投递封面或确认无封面的 lookup key (`songID|coverRef`)。
    private var lastSentCoverKey: String?
    private var missingCoverKey: String?
    /// 最近一次编码好的封面 JPEG + 其 songID（不可达走 applicationContext 时补上封面）。
    private var lastCoverJPEG: Data?
    private var lastCoverJPEGSongID: String?
    private var coverLoadingSongID: String?
    private var lastLibraryHash: Int = 0
    private var lastQueueSnapshotRevision: Int?
    private var queueDeliveryRetryNotBefore: Date?
    private var queueDeliveryFailureCount = 0
    private var queueTransferSequence = 0
    private var queueDigestDebounceTask: Task<Void, Never>?
    private var stateRequestResponseTask: Task<Void, Never>?
    private var complication = WatchComplicationDelivery()
    private var complicationTask: Task<Void, Never>?
    private var latestState: [String: Any] = [:]
    private var cachedLyricsForSongID: String?
    private var cachedLyrics: [LyricLine] = []
    private var cachedLyricsHasBackground = false
    private var lyricsLoadTask: Task<Void, Never>?
    private var stateTickerTask: Task<Void, Never>?
    private var transportObservationArmed = false

    private override init() {
        if WCSession.isSupported() {
            session = WCSession.default
        } else {
            session = nil
        }
        super.init()
        session?.delegate = self
        session?.activate()
        cachedOutput = Self.readOutputRoute()
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.cachedOutput = Self.readOutputRoute()
                // 暂停时 ticker 挂着, 戴上或摘下耳机要在这里补推一次。
                self.pushIfMeaningfulChange()
            }
        }
        volumeObservation = AVAudioSession.sharedInstance().observe(
            \.outputVolume,
            options: [.old, .new]
        ) { [weak self] _, change in
            guard change.oldValue != change.newValue else { return }
            Task { @MainActor [weak self] in
                self?.noteOutputVolumeChange()
            }
        }
        let center = NotificationCenter.default
        center.addObserver(forName: UserDefaults.didChangeNotification, object: UserDefaults.standard, queue: nil) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let player = self.player, player.isLiveRadio,
                      self.session?.activationState == .activated else { return }
                let showsVoiceBoost = player.canToggleCurrentRadioVoiceEnhancement
                    && NowPlayingRadioControlLayout.isVoiceBoostControlShown()
                if self.lastPushedExtras?.canToggleVoiceBoost != showsVoiceBoost {
                    self.pushIfMeaningfulChange()
                }
            }
        }
        // 歌放到一半才刮削到或改过歌词: 换歌时读的那份已经过期, 重读一次。
        center.addObserver(forName: .primuseLyricsDidCache, object: nil, queue: .main) { [weak self] note in
            guard let songID = note.userInfo?["songID"] as? String else { return }
            MainActor.assumeIsolated { self?.reloadLyricsIfCurrent(songID: songID) }
        }
        center.addObserver(forName: .primuseLyricsDidChange, object: nil, queue: .main) { [weak self] note in
            guard let songID = note.object as? String else { return }
            MainActor.assumeIsolated { self?.reloadLyricsIfCurrent(songID: songID) }
        }
    }

    private func reloadLyricsIfCurrent(songID: String) {
        guard let song = player?.currentSong, song.id == songID else { return }
        // 只读写好的缓存。再走一遍加载会去问来源、又写一次缓存, 通知就绕成了圈。
        lyricsLoadTask?.cancel()
        lyricsLoadTask = Task { [weak self] in
            let cached = await MetadataAssetStore.shared.cachedLyrics(forSongID: songID) ?? []
            let lines = SpokenWordTranscriptOffsetStore.shared.presenting(cached, for: song)
            guard !Task.isCancelled, let self, self.player?.currentSong?.id == songID else { return }
            self.lyricsLoadTask = nil
            // 缓存被清掉(删了歌词), 或者打断的是换歌时那次还没读完的加载: 照常读一遍。
            guard !lines.isEmpty else { self.refreshLyricsCache(for: song); return }
            self.cachedLyricsForSongID = songID
            self.cachedLyrics = lines
            self.cachedLyricsHasBackground = lines.contains { !($0.background?.isEmpty ?? true) }
            self.pushIfMeaningfulChange()
        }
    }

    /// 音量在变: 立刻推一次, 不等 0.5 秒的 tick (暂停时 tick 还挂着)。连着转表冠时
    /// 0.3 秒最多推一次 ── 手表只要知道「还在调」, 不需要每一格的值。
    private func noteOutputVolumeChange() {
        // 手表 App 没开着就没人看, 按 iPhone 音量键时不必一直改后台上下文。
        guard session?.isReachable == true else { return }
        let now = Date()
        if let last = lastVolumeChangeSignal, now.timeIntervalSince(last) < 0.3 { return }
        lastVolumeChangeSignal = now
        pushIfMeaningfulChange()
    }

    /// App 启动时调用 ── 注入依赖；只有已安装 Watch app 时才保留 ticker。
    func attach(player: AudioPlayerService, library: MusicLibrary, theme: ThemeService) {
        self.player = player
        self.library = library
        self.theme = theme
        refreshStateTicker()
    }

    private func refreshStateTicker() {
        guard let session,
              session.activationState == .activated,
              session.isPaired,
              session.isWatchAppInstalled else {
            stateTickerTask?.cancel()
            stateTickerTask = nil
            complicationTask?.cancel()
            complication = WatchComplicationDelivery()
            latestState = [:]
            queueDigestDebounceTask?.cancel()
            queueDigestDebounceTask = nil
            lastLibraryHash = 0
            lastQueueSnapshotRevision = nil
            resetQueueDeliveryRetry()
            return
        }
        guard stateTickerTask == nil else { return }
        startStateTicker()
    }

    private func startStateTicker() {
        // 状态与队列独立去重。暂停时挂起，恢复后立即补发变化。
        stateTickerTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.observeTransportChange()
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self else { return }
                guard let player = self.player else { continue }
                self.pushIfMeaningfulChange()
                self.pushLibraryDigest()

                let shouldKeepTicking = WatchStateTickerPolicy.shouldRunTicker(
                    isPlaying: player.isPlaying,
                    isLoading: player.isLoading,
                    hasCurrentSong: player.currentSong != nil
                ) || self.hasPendingQueueDeliveryRetry
                guard !shouldKeepTicking else { continue }

                await self.waitForPlaybackStateChange()
                guard !Task.isCancelled else { return }
                // 恢复后立刻补一次, 不等下一个 0.5s。
                self.pushIfMeaningfulChange()
                self.pushLibraryDigest()
            }
        }
    }

    /// 队列投递失败后的退避重试仍然要靠 tick 驱动, 有待重试就别挂起。
    private var hasPendingQueueDeliveryRetry: Bool {
        guard let queueDeliveryRetryNotBefore else { return false }
        return Date() < queueDeliveryRetryNotBefore
    }

    /// 挂起 ticker, 直到播放状态 (播放/加载/换歌/seek) 或队列发生变化。
    ///
    /// `withObservationTracking` 是一次性的, 所以每次挂起都重新注册一次;
    /// 首次触发即返回, 由调用方的循环在下一次挂起时重新武装。任务被取消时
    /// `for await` 会立即结束, ticker 不会滞留。
    private func waitForPlaybackStateChange() async {
        guard let player else { return }
        let theme = self.theme
        let wakeUps = AsyncStream<Void> { continuation in
            withObservationTracking {
                _ = player.isPlaying
                _ = player.isLoading
                _ = player.currentSong?.id
                _ = player.currentTime
                // queueEntries 的任何改动 (含重排) 都会触发, 暂停时改队列
                // 也能把新快照推到 watch。
                _ = player.queueCount
                _ = player.shuffleEnabled
                _ = player.repeatMode
                _ = player.radioStreamFormat
                _ = player.radioResolvedStreamURL
                _ = player.playbackSettings.outputMode
                _ = player.playbackSettings.spokenWordPlaybackRate
                _ = player.playbackSettings.spokenWordVoiceBoostEnabled
                _ = player.playbackSettings.spokenWordSmartSpeedEnabled
                _ = player.playbackSettings.spokenWordSmartSpeedLevel
                _ = SpokenWordStore.shared.revision
                _ = SpokenWordAudioEffectsPreferences.shared.revision
                // 在 iPhone 上点了喜欢, 手表上的心也要跟着变。
                _ = self.likeState(for: player.currentSong)
                // 封面主色是异步提取的: 暂停时换歌, 颜色可能比状态晚到,
                // 这里跟一下免得 watch 停在上一首的主色。
                _ = theme?.accentColor
            } onChange: {
                continuation.yield(())
            }
        }
        for await _ in wakeUps { break }
    }

    /// 播放中的暂停、换歌当场推送，不等下一拍: 本机暂停后音频约 0.35 秒停下，之后 iPhone 随时可能被挂起，
    /// 0.25 秒合并后的那条表盘传输要在这之前交给系统。同一时刻只挂一个观察，触发后由下一拍重新挂上。
    private func observeTransportChange() {
        guard !transportObservationArmed, let player else { return }
        transportObservationArmed = true
        withObservationTracking {
            _ = (player.isPlaying, player.isLoading, player.currentSong?.id)
        } onChange: {
            Task { @MainActor in
                WatchSessionBridge.shared.transportObservationArmed = false
                WatchSessionBridge.shared.pushIfMeaningfulChange()
            }
        }
    }

    /// 检查"meaningful state" 是否变了 (排除 currentTime 这种自然流逝的字段)。
    /// 变了才推一次 ── 避免持续推送跟 watch 乐观更新撞车。
    private func pushIfMeaningfulChange(force: Bool = false) {
        guard let session, session.activationState == .activated, session.isPaired,
              session.isWatchAppInstalled else { return }
        guard let player else { return }

        let song = player.currentSong
        let songID = song?.id ?? ""
        let isPlaying = player.isPlaying
        let isLoading = player.isLoading
        let isLiveStream = player.isLiveRadio
        let title = song?.title ?? ""
        let artist = song.flatMap { library?.artistDisplayName(for: $0) } ?? ""
        let lyric = isLiveStream ? "" : currentLyricLine(song: song, time: player.currentTime)
        let accentSignature = currentAccentSignature()
        let extras = currentExtras(song: song, time: player.currentTime)

        let songChanged = songID != lastPushedSongID
        let coreStateChanged = songChanged
            || isPlaying != lastPushedIsPlaying
            || isLoading != lastPushedIsLoading
            || isLiveStream != lastPushedIsLiveStream
            || title != lastPushedTitle
            || artist != lastPushedArtist
            || accentSignature != lastPushedAccentSignature
            || extras.withoutTransientFields != lastPushedExtras?.withoutTransientFields
        let lyricOrTransientChanged = lyric != lastPushedLyric || extras != lastPushedExtras

        guard WatchBridgeDeliveryPolicy.shouldDeliverStateUpdate(
            force: force,
            isReachable: session.isReachable,
            coreStateChanged: coreStateChanged,
            lyricOrTransientChanged: lyricOrTransientChanged
        ) else { return }

        if songChanged {
            refreshLyricsCache(for: song)
        }

        lastPushedSongID = songID
        lastPushedIsPlaying = isPlaying
        lastPushedIsLoading = isLoading
        lastPushedIsLiveStream = isLiveStream
        lastPushedTitle = title
        lastPushedArtist = artist
        lastPushedLyric = lyric
        lastPushedAccentSignature = accentSignature
        lastPushedExtras = extras

        let coverKey = WatchBridgeDeliveryPolicy.coverLookupKey(songID: song?.id, coverArtFileName: song?.coverArtFileName)
        let needCover = WatchBridgeDeliveryPolicy.shouldFetchCover(
            currentKey: coverKey,
            lastDeliveredCoverKey: lastSentCoverKey,
            missingCoverKey: missingCoverKey,
            inFlightCoverSongID: coverLoadingSongID,
            currentSongID: song?.id
        )
        push(song: song, isPlaying: isPlaying, isLoading: isLoading,
             lyric: lyric, includeCover: needCover)
    }

    private func push(song: Song?, isPlaying: Bool, isLoading: Bool,
                      lyric: String, includeCover: Bool) {
        var payload = stateScalars(song: song, isPlaying: isPlaying, isLoading: isLoading, lyric: lyric)
        let cached = includeCover && song?.id == lastCoverJPEGSongID ? lastCoverJPEG : nil
        if let cached { payload["coverJPEG"] = cached }
        plog("⌚️ deliver payload reachable=\(session?.isReachable ?? false) playing=\(isPlaying) loading=\(isLoading) cover=\(includeCover)")
        deliver(payload)

        guard let song else {
            lastSentCoverKey = nil
            missingCoverKey = nil
            lastCoverJPEG = nil
            lastCoverJPEGSongID = nil
            return
        }
        guard includeCover else { return }

        let songID = song.id
        let expectedKey = WatchBridgeDeliveryPolicy.coverLookupKey(songID: songID, coverArtFileName: song.coverArtFileName)
        if cached != nil {
            lastSentCoverKey = expectedKey
            missingCoverKey = nil
            return
        }
        guard coverLoadingSongID != songID else { return }
        coverLoadingSongID = songID
        let songTitle = song.title
        let coverRef = song.coverArtFileName
        Task.detached(priority: .utility) {
            let cover = await Self.coverJPEG(for: song)
            await MainActor.run {
                let bridge = Self.shared
                if bridge.coverLoadingSongID == songID { bridge.coverLoadingSongID = nil }
                guard let player = bridge.player, let current = player.currentSong, current.id == songID else { return }
                let liveKey = WatchBridgeDeliveryPolicy.coverLookupKey(
                    songID: songID, coverArtFileName: current.coverArtFileName
                ) ?? expectedKey
                if let cover {
                    bridge.missingCoverKey = nil
                    bridge.lastSentCoverKey = liveKey
                    bridge.lastCoverJPEG = cover
                    bridge.lastCoverJPEGSongID = songID
                    plog("⌚️ pushing cover \(cover.count)B for \(songTitle)")
                } else {
                    bridge.missingCoverKey = liveKey
                    plog("⌚️ no cover available for \(songTitle) (ref=\(coverRef ?? "nil"))")
                    guard let id = bridge.lastCoverJPEGSongID, id != songID else { return }
                    bridge.lastCoverJPEG = nil
                    bridge.lastCoverJPEGSongID = nil
                }
                var withCover = bridge.stateScalars(song: current, isPlaying: player.isPlaying,
                                                   isLoading: player.isLoading, lyric: bridge.lastPushedLyric)
                withCover["coverJPEG"] = cover ?? Data()
                bridge.deliver(withCover)
            }
        }
    }

    /// 首发和封面补发使用同一份字段，避免手表因缺字段回落默认值。
    private func stateScalars(song: Song?, isPlaying: Bool, isLoading: Bool,
                              lyric: String) -> [String: Any] {
        let (r, g, b) = currentAccentRGB()
        let extras = currentExtras(song: song, time: player?.currentTime ?? 0)
        // currentTimeAnchor 用 Date() (推送时刻), 不用 player 内部 anchor ──
        // player anchor 可能是几秒前的, 让 watch 外推得到未来时间, 跳变就来了。
        var payload: [String: Any] = [
            "type": "state",
            "songID": song?.id ?? "",
            "title": song?.title ?? "",
            "artist": song.flatMap { library?.artistDisplayName(for: $0) } ?? "",
            "album": song?.albumTitle ?? "",
            "isPlaying": isPlaying,
            "isLoading": isLoading,
            "isLiveStream": player?.isLiveRadio ?? false,
            "duration": player?.isLiveRadio == true ? 0 : (player?.duration ?? 0),
            "currentTime": player?.currentTime ?? 0,
            "currentTimeAnchor": Date().timeIntervalSince1970,
            "queueCount": player?.isLiveRadio == true ? 0 : (player?.queueCount ?? 0),
            "currentLyric": player?.isLiveRadio == true ? "" : lyric,
            "accentR": r, "accentG": g, "accentB": b,
        ]
        payload.merge(extras.payload) { _, new in new }
        return payload
    }

    private func deliver(_ payload: [String: Any], retry: Bool = false) {
        guard let session, session.activationState == .activated, session.isPaired, session.isWatchAppInstalled,
              let anchor = payload["currentTimeAnchor"] as? TimeInterval else { return }
        let realtime = session.isReachable && !retry
        let state = WatchComplicationDelivery.State(songID: payload["songID"] as? String ?? "",
                                                     isPlaying: payload["isPlaying"] as? Bool ?? false)
        let enabled = !realtime && session.isComplicationEnabled
        let loading = payload["isLoading"] as? Bool ?? false
        let action = complication.update(state, isLoading: loading,
                                         realtime: realtime, enabled: enabled,
                                         remaining: enabled ? session.remainingComplicationUserInfoTransfers : 0,
                                         hasWidget: !realtime && !enabled && session.receivedApplicationContext["hasNowPlayingWidget"] as? Bool == true,
                                         uptime: ProcessInfo.processInfo.systemUptime, messageAnchor: anchor)
        latestState = payload
        if realtime {
            session.sendMessage(payload, replyHandler: nil, errorHandler: Self.failureHandler(anchor))
        } else if !loading {
            if payload["coverJPEG"] == nil, let cover = lastCoverJPEG,
               let id = lastCoverJPEGSongID, payload["songID"] as? String == id {
                latestState["coverJPEG"] = cover
            }
            do { try session.updateApplicationContext(latestState) }
            catch { plog("⌚️ updateApplicationContext failed: \(error)") }
        }
        guard action != .keep else { return }
        complicationTask?.cancel()
        guard case .schedule(let delay) = action else { return }
        complicationTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.flushComplication()
        }
    }

    private func flushComplication() {
        guard let session, session.activationState == .activated, session.isPaired,
              session.isWatchAppInstalled, let player else { return }
        let state = WatchComplicationDelivery.State(songID: player.currentSong?.id ?? "", isPlaying: player.isPlaying)
        guard let channel = complication.take(
            state, isLoading: player.isLoading,
            enabled: session.isComplicationEnabled, remaining: session.remainingComplicationUserInfoTransfers,
            hasWidget: session.receivedApplicationContext["hasNowPlayingWidget"] as? Bool == true,
            uptime: ProcessInfo.processInfo.systemUptime
        ) else { return }
        // 替换优先级不会移除旧 userInfo，主动撤销以免旧歌排队唤醒手表。
        for transfer in session.outstandingUserInfoTransfers where transfer.userInfo["complicationState"] as? Bool == true {
            transfer.cancel()
        }
        var info = latestState
        info["complicationState"] = true
        switch channel {
        case .priority:
            _ = session.transferCurrentComplicationUserInfo(info)
            plog("⌚️ complicationState submitted remaining=\(session.remainingComplicationUserInfoTransfers)")
        case .smartStack:
            info.removeValue(forKey: "coverJPEG")
            _ = session.transferUserInfo(info)
            plog("⌚️ complicationState submitted smartStack")
        }
    }

    // WCSession 在后台调用。之后同一状态的推送可能已按这条去重，撤回假定后补发最新快照，不倒灌失败的旧消息。
    nonisolated private static func failureHandler(_ anchor: TimeInterval) -> @Sendable (Error) -> Void {
        { error in
            Task { @MainActor in
                plog("⌚️ sendMessage failed: \(error.localizedDescription)")
                guard shared.complication.messageFailed(anchor: anchor) else { return }
                shared.deliver(shared.latestState, retry: true)
            }
        }
    }

    /// 推送当前播放队列摘要（reachable 走 sendMessage，不可达走 transferUserInfo，55KB 安全截断并短窗口防抖合并）。
    func pushLibraryDigest() {
        guard let session, session.activationState == .activated, session.isPaired,
              session.isWatchAppInstalled, let player else { return }
        if let retryNotBefore = queueDeliveryRetryNotBefore, Date() < retryNotBefore { return }
        guard lastLibraryHash == 0 || lastQueueSnapshotRevision != player.watchQueueSnapshotRevision else { return }
        guard queueDigestDebounceTask == nil else { return }
        let delay = WatchBridgeDeliveryPolicy.queueDigestCoalesceDelay(isReachable: session.isReachable)
        queueDigestDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.queueDigestDebounceTask = nil
            self.flushLibraryDigestNow()
        }
    }

    private func flushLibraryDigestNow() {
        guard let session, session.activationState == .activated, session.isPaired,
              session.isWatchAppInstalled, let player else { return }
        if let retryNotBefore = queueDeliveryRetryNotBefore, Date() < retryNotBefore { return }
        let queueRevision = player.watchQueueSnapshotRevision
        guard lastLibraryHash == 0 || lastQueueSnapshotRevision != queueRevision else { return }

        let snapshot = player.makeWatchQueueDigestSnapshot(
            byteBudget: 55_000,
            perItemOverhead: 24,
            artistConfiguration: library?.artistNameConfiguration ?? .defaultValue
        )
        if snapshot.digest == lastLibraryHash {
            lastQueueSnapshotRevision = queueRevision
            return
        }

        let payload: [String: Any] = [
            "libraryKind": "queue",
            "songIDs": snapshot.songIDs,
            "titles": snapshot.titles,
            "artists": snapshot.artists,
            "totalCount": snapshot.totalCount,
            "truncated": snapshot.isTruncated,
        ]
        plog("⌚️ pushQueueDigest sent=\(snapshot.songIDs.count)/\(snapshot.totalCount) bytes~\(snapshot.estimatedPayloadBytes) truncated=\(snapshot.isTruncated) reachable=\(session.isReachable)")

        for transfer in session.outstandingUserInfoTransfers
        where transfer.userInfo["libraryKind"] as? String == "queue" {
            transfer.cancel()
        }
        queueTransferSequence &+= 1

        if session.isReachable {
            session.sendMessage(payload, replyHandler: nil, errorHandler: Self.libraryDigestErrorHandler)
            queueDeliveryRetryNotBefore = nil
        } else {
            var queued = payload
            queued["queueSequence"] = queueTransferSequence
            _ = session.transferUserInfo(queued)
        }
        lastLibraryHash = snapshot.digest
        lastQueueSnapshotRevision = queueRevision
    }

    private func recordQueueDeliveryFailure() {
        lastLibraryHash = 0
        queueDeliveryFailureCount = min(queueDeliveryFailureCount + 1, 6)
        let delaySeconds = min(60, 1 << min(queueDeliveryFailureCount, 5))
        queueDeliveryRetryNotBefore = Date().addingTimeInterval(
            TimeInterval(delaySeconds)
        )
    }

    private func resetQueueDeliveryRetry() {
        queueDeliveryFailureCount = 0
        queueDeliveryRetryNotBefore = nil
    }

    /// 队列推送失败时把 lastLibraryHash 清零, 让下个 0.5s tick 自动重发这版
    /// 队列。nonisolated `@Sendable` ── WCSession 在后台 queue 调用。
    nonisolated static let libraryDigestErrorHandler: @Sendable (Error) -> Void = { error in
        Task { @MainActor in
            plog("⌚️ pushQueueDigest sendMessage failed: \(error.localizedDescription) — will retry")
            WatchSessionBridge.shared.recordQueueDeliveryFailure()
        }
    }

    // MARK: - Helpers

    /// 拿当前 ThemeService 的 accent 拆成 RGB Double。读不到时退回默认深海青。
    private func currentAccentRGB() -> (Double, Double, Double) {
        let color = theme?.accentColor ?? ThemeService.defaultAccent
        // 手表只有深色界面:随外观变的主题色(「白色」「品红」)取深色那一档,
        // 不然手机在浅色外观时「白色」会按近黑推过去,黑底上看不见。
        let ui = UIColor(color).resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ui.getRed(&r, green: &g, blue: &b, alpha: &a)
        return (Double(r), Double(g), Double(b))
    }

    private func currentAccentSignature() -> UInt32 {
        let (r, g, b) = currentAccentRGB()
        func quantized(_ component: Double) -> UInt32 {
            UInt32((max(0, min(1, component)) * 255).rounded())
        }
        return (quantized(r) << 16) | (quantized(g) << 8) | quantized(b)
    }

    /// 手表上除歌名、进度以外的状态。电台只有切台, 有声内容换成快进快退,
    /// 喜欢的口径和锁屏那颗心一样(曲库里的歌和播客单集)。
    private func currentExtras(song: Song?, time: TimeInterval) -> WatchStateExtras {
        var extras = WatchStateExtras()
        if let renderer = player?.castingRenderer {
            extras.outputName = renderer.friendlyName
            extras.outputKind = "cast"
        } else {
            extras.outputName = cachedOutput.name
            extras.outputKind = cachedOutput.kind
        }
        extras.volumeChangedAt = lastVolumeChangeSignal?.timeIntervalSince1970 ?? 0
        guard let player, let song else { return extras }
        extras.canSwitchStation = player.canSwitchRadioStation
        populateSpokenWordEffectsExtras(&extras, player: player)
        guard !player.isLiveRadio else { return extras }
        // 倍速播放时手表按这个速度往前推进度, 表盘进度圈也按它算哪一刻放完。
        // 走系统播放器时倍速不生效 (会先退回 PCM 引擎), 按 1 倍报。
        if !player.isSystemAudioPlaybackActive {
            extras.playbackRate = Double(player.requestedPlaybackRate)
        }
        let like = likeState(for: song)
        extras.canLike = like.canLike
        extras.isLiked = like.isLiked
        if player.currentItemIsSpokenWord {
            extras.skipBackwardSeconds = player.spokenWordSkipBackwardSeconds
            extras.skipForwardSeconds = player.spokenWordSkipForwardSeconds
            extras.skipBackwardSymbol = player.spokenWordSkipBackwardSymbol
            extras.skipForwardSymbol = player.spokenWordSkipForwardSymbol
        } else {
            extras.offersPlaybackModes = true
            extras.playbackMode = PlaybackOrderMode(
                shuffleEnabled: player.shuffleEnabled,
                repeatMode: player.repeatMode
            ).rawValue
            // 和队列页那颗键一样: 不到两首时随机打不开。
            extras.allowsShuffle = player.queueCount >= 2
        }
        if song.id == cachedLyricsForSongID, !cachedLyrics.isEmpty {
            extras.hasLyrics = true
            extras.nextLyric = nextLyricLine(time: time)
        }
        return extras
    }

    private func likeState(for song: Song?) -> (canLike: Bool, isLiked: Bool) {
        guard let song, let player, !player.isLiveRadio else { return (false, false) }
        if PodcastPlaybackSong.isEpisode(song) {
            return (true, PodcastStore.shared.isLiked(episodeID: song.id))
        }
        guard let library, library.song(id: song.id) != nil else { return (false, false) }
        return (true, library.isLiked(songID: song.id))
    }

    /// 手表按的是「设成喜欢 / 取消」而不是「切换」: 重发一次不会又改回去。
    /// 带上手表当时看到的那首, 期间换了歌就不动。
    private func setLikedFromWatch(_ liked: Bool, songID: String?) {
        guard let player, let song = player.currentSong,
              songID == nil || songID == song.id else { return }
        let state = likeState(for: song)
        guard state.canLike, state.isLiked != liked else { return }
        if PodcastPlaybackSong.isEpisode(song) {
            player.toggleLikeForCurrentPodcastEpisode()
        } else {
            library?.setLiked(songID: song.id, isLiked: liked, propagatesServerMutation: true)
            player.republishNowPlayingSurfaces()
        }
    }

    /// 和队列页「播放方式」键同一套: 换到哪一种由两个开关决定, 随机要队列够两首。
    private func applyPlaybackModeFromWatch(_ mode: PlaybackOrderMode) {
        guard let player, !player.isLiveRadio, !player.currentItemIsSpokenWord else { return }
        if mode == .shuffle, player.queueCount < 2 { return }
        player.applyPlaybackOrderMode(mode)
    }

    /// 当前这句之后的下一句(手表歌词面板里淡显在下面)。
    private func nextLyricLine(time: TimeInterval) -> String {
        guard let index = cachedLyrics.firstIndex(where: { $0.timestamp > time }) else { return "" }
        return cachedLyrics[index].text
    }

    /// 从缓存的歌词数组里找当前 time 应该高亮的行。无歌词返回空字符串。
    /// 缓存由 `refreshLyricsCache` 在换歌时异步填充, 这里只 sync 查找。
    private func currentLyricLine(song: Song?, time: TimeInterval) -> String {
        guard let song, song.id == cachedLyricsForSongID, !cachedLyrics.isEmpty else {
            return ""
        }
        var lower = 0
        var upper = cachedLyrics.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if cachedLyrics[middle].timestamp <= time {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        guard lower > 0 else { return "" }
        let line = cachedLyrics[lower - 1]
        guard cachedLyricsHasBackground else { return line.text }
        let activeBackground = cachedLyrics
            .flatMap { $0.background ?? [] }
            .filter { LyricVoiceTimelinePolicy.isActive($0, at: time) }
        return ([line.text] + activeBackground.map(\.text)).joined(separator: "\n")
    }

    /// 与播放页共用歌词加载路径，包含按歌曲 ID 缓存及来源侧车歌词。
    private func refreshLyricsCache(for song: Song?) {
        lyricsLoadTask?.cancel()
        lyricsLoadTask = nil
        if song?.id != cachedLyricsForSongID {
            cachedLyrics = []
            cachedLyricsHasBackground = false
            cachedLyricsForSongID = nil
        }
        guard let song else {
            cachedLyricsForSongID = nil
            cachedLyrics = []
            cachedLyricsHasBackground = false
            return
        }
        let songID = song.id
        lyricsLoadTask = Task { [weak self] in
            let lines = await LyricsLoader.loadForDisplay(for: song, sourceManager: AppServices.shared.sourceManager)
            guard !Task.isCancelled, let self, self.player?.currentSong?.id == songID else { return }
            self.cachedLyricsForSongID = songID
            self.cachedLyrics = lines
            self.cachedLyricsHasBackground = lines.contains { !($0.background?.isEmpty ?? true) }
            self.lyricsLoadTask = nil
            self.pushIfMeaningfulChange()
        }
    }

    /// 同步读封面 + 缩到 240×240 像素 JPEG。
    ///
    /// 查找顺序:
    /// 1. songID-hashed 名 (新架构 cache 都存在这里, 命中率高)
    /// 2. song.coverArtFileName (旧 sidecar / 已知 ref)
    /// 3. Apple Music 的歌: 资料库歌的引用是 `musicKit://`, 上面两步都读不到,
    ///    走 CarPlay 同一条官方封面查找
    ///
    /// 输出大小目标 < 45KB 留余地给状态字段 ── sendMessage 总 payload 上限
    /// ~64KB, 之前 200×200 0.7 的封面单张就 50-60KB 直接超了。
    nonisolated private static func coverJPEG(for song: Song) async -> Data? {
        let store = MetadataAssetStore.shared
        var raw: Data?
        let hashedName = store.expectedCoverFileName(for: song.id)
        raw = store.readCoverData(named: hashedName)
        if raw == nil, let ref = song.coverArtFileName {
            raw = store.readCoverData(named: ref)
        }
        var image: UIImage? = raw.flatMap { data in
            autoreleasepool {
                guard let source = CGImageSourceCreateWithData(
                    data as CFData,
                    [kCGImageSourceShouldCache: false] as CFDictionary
                ), let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: Self.watchCoverPixelSize,
                ] as CFDictionary) else {
                    return UIImage(data: data)
                }
                return UIImage(cgImage: cgImage)
            }
        }
        if image == nil, song.sourceID == AppleMusicLibraryIdentity.sourceID {
            image = await AppleMusicSongArtwork.image(
                for: song, pixelSize: 300, mirrorsIntoSongCache: false
            )
        }
        guard let img = image else { return nil }

        let side = CGFloat(Self.watchCoverPixelSize)
        let target = CGSize(width: side, height: side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        let scaled = renderer.image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: target))
            let size = img.size
            if size.width > 0, size.height > 0 {
                let scale = max(target.width / size.width, target.height / size.height)
                let drawSize = CGSize(width: size.width * scale, height: size.height * scale)
                img.draw(in: CGRect(
                    x: (target.width - drawSize.width) / 2,
                    y: (target.height - drawSize.height) / 2,
                    width: drawSize.width,
                    height: drawSize.height
                ))
            }
        }
        // 先试 0.6, 超 45KB 降到 0.4。watch 屏幕小, 0.4 视觉差异极小。
        if let d = scaled.jpegData(compressionQuality: 0.6), d.count <= 45_000 {
            return d
        }
        return scaled.jpegData(compressionQuality: 0.4)
    }

    /// 手表播放页封面放大后约 115pt，46/49mm 上约 230 像素；低于这个会被拉大发糊。
    nonisolated private static let watchCoverPixelSize = 240
}

// MARK: - WCSessionDelegate

extension WatchSessionBridge: WCSessionDelegate {
    nonisolated func session(_ session: WCSession,
                             activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {
        if let error {
            plog("⌚️ WCSession activate error: \(error)")
        } else {
            plog("⌚️ WCSession activated state=\(activationState.rawValue) paired=\(session.isPaired) installed=\(session.isWatchAppInstalled) reachable=\(session.isReachable)")
            Self.logComplicationAvailability(session)
        }
        Task { @MainActor in
            Self.shared.refreshStateTicker()
            WatchFileTransferService.shared.refresh()
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {
        Task { @MainActor in
            Self.shared.refreshStateTicker()
            WatchFileTransferService.shared.refresh()
        }
    }

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        WCSession.default.activate()
    }

    /// 队列传输失败时清除去重记录，留给后续 tick 重试。
    nonisolated func session(_ session: WCSession,
                             didFinish userInfoTransfer: WCSessionUserInfoTransfer,
                             error: Error?) {
        let isQueue = userInfoTransfer.userInfo["libraryKind"] as? String == "queue"
        let sequence = userInfoTransfer.userInfo["queueSequence"] as? Int
        Task { @MainActor in
            guard isQueue else { return }
            // 被新快照撤掉的旧快照, 成败都不影响新的那条。
            guard sequence == nil || sequence == Self.shared.queueTransferSequence else { return }
            if let error {
                plog("⌚️ transferUserInfo didFinish error: \(error.localizedDescription) isQueue=true")
                Self.shared.recordQueueDeliveryFailure()
            } else {
                Self.shared.resetQueueDeliveryRetry()
            }
        }
    }

    /// 后台收包也会短暂可达，刚发过的状态无需再发。抬腕时手表会主动 requestState。
    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in
            if session.isReachable {
                Self.shared.resetQueueDeliveryRetry()
            }
            let last = Self.shared.latestState["currentTimeAnchor"] as? TimeInterval ?? 0
            let stale = Date().timeIntervalSince1970 - last > 4
            Self.shared.pushIfMeaningfulChange(force: session.isReachable && (stale || Self.shared.complication.needsPauseOnContact))
            Self.shared.pushLibraryDigest()
        }
    }

    nonisolated private static func logComplicationAvailability(_ session: WCSession) {
        guard session.activationState == .activated, session.isWatchAppInstalled else { return }
        plog("⌚️ complicationState enabled=\(session.isComplicationEnabled) remaining=\(session.remainingComplicationUserInfoTransfers)")
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Self.logComplicationAvailability(session)
        Task { @MainActor in
            Self.shared.refreshStateTicker()
            WatchFileTransferService.shared.refresh()
            Self.shared.pushIfMeaningfulChange(force: true)
            Self.shared.pushLibraryDigest()
        }
    }

    nonisolated func session(_ session: WCSession,
                             didReceiveMessage message: [String: Any]) {
        let cmd = WatchCommand(message)
        Task { @MainActor in
            await Self.shared.handleCommand(cmd)
        }
    }

    nonisolated func session(_ session: WCSession,
                             didReceiveMessage message: [String: Any],
                             replyHandler: @escaping ([String: Any]) -> Void) {
        if message["command"] as? String == "latestWidgetState" {
            var state = session.applicationContext
            state.removeValue(forKey: "coverJPEG")
            replyHandler(state)
            return
        }
        let cmd = WatchCommand(message)
        replyHandler(["ok": true])
        Task { @MainActor in
            await Self.shared.handleCommand(cmd)
        }
    }

    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        guard let metadata = WatchFileTransferService.metadata(fileTransfer.file.metadata) else { return }
        let failure = error?.localizedDescription
        Task { @MainActor in WatchFileTransferService.shared.finished(id: metadata.id, error: failure) }
    }

    nonisolated func session(_ session: WCSession,
                             didReceiveUserInfo userInfo: [String: Any] = [:]) {
        if let id = userInfo["watchFileReceipt"] as? String {
            let error = userInfo["error"] as? String
            Task { @MainActor in WatchFileTransferService.shared.acknowledge(id: id, error: error) }
            return
        }
        // 防御 ── transferUserInfo 是排队投递, 一条命令可能在 watch 离线
        // 几小时后才到达 iPhone。控制类指令 (next/pause/seek/playSong) 此时
        // 执行只会让用户惊吓, 直接丢弃; 只接受幂等的 requestState (无副作用,
        // 拿当下最新状态)。Watch 端 send() 也已在不可达时丢弃控制命令,
        // 这里是防旧 build / 残留消息的二道防线。
        let cmd = WatchCommand(userInfo)
        guard WatchQueuedCommandPolicy.acceptsQueuedDelivery(command: cmd.command) else {
            plog("⌚️ drop stale userInfo cmd=\(cmd.command)")
            return
        }
        Task { @MainActor in
            await Self.shared.handleCommand(cmd)
        }
    }

    @MainActor
    private func handleCommand(_ cmd: WatchCommand) async {
        guard let player else { return }
        switch cmd.command {
        case "togglePlayPause":
            player.togglePlayPause()
        case "play":
            if !player.isPlaying { player.togglePlayPause() }
        case "pause":
            if player.isPlaying { player.pause() }
        case "next":
            // 电台收藏了不止一台时, 上一首 / 下一首就是换台(和锁屏一致)。
            guard !player.isLiveRadio || player.canSwitchRadioStation else { return }
            await player.next(caller: "watch")
        case "previous":
            guard !player.isLiveRadio || player.canSwitchRadioStation else { return }
            await player.previous(caller: "watch")
        case "skipForward":
            guard player.currentItemIsSpokenWord, !player.isLiveRadio else { return }
            player.skipSpokenWordForward()
        case "skipBackward":
            guard player.currentItemIsSpokenWord, !player.isLiveRadio else { return }
            player.skipSpokenWordBackward()
        case "setLiked":
            guard let liked = cmd.liked else { return }
            setLikedFromWatch(liked, songID: cmd.songID)
        case "setPlaybackMode":
            guard let mode = cmd.mode.flatMap(PlaybackOrderMode.init(rawValue:)) else { return }
            applyPlaybackModeFromWatch(mode)
        case "seek":
            guard !player.isLiveRadio else { return }
            if let t = cmd.time { player.seek(to: t) }
        case "requestState":
            guard stateRequestResponseTask == nil else { return }
            stateRequestResponseTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                guard let self else { return }
                self.stateRequestResponseTask = nil
                self.lastSentCoverKey = nil
                self.missingCoverKey = nil
                self.lastLibraryHash = 0
                if self.lyricsLoadTask == nil {
                    self.refreshLyricsCache(for: self.player?.currentSong)
                }
                self.pushIfMeaningfulChange(force: true)
                self.pushLibraryDigest()
            }
            return
        case "playSong":
            guard let id = cmd.songID, let library else { return }
            // 用户播放入口必须走 visible* API: 歌曲所属源在 watch 队列快照推送
            // 之后被停用时, 不能再让 iPhone 播放已停用源的歌曲。与 ContentView
            // 等其它外部播放入口口径一致。
            if let song = library.visibleSong(id: id) {
                await player.play(song: song, caller: "watch")
            } else {
                // 未命中 (源已停用 / 队列已变) ── 清掉去重 hash 强推一次最新
                // 队列, 让 watch 列表自我修正。注意推送的是 player.queue, 仅当
                // 队列变了才会过 hash 去重; 这里置 0 确保即便队列未变也会重发,
                // 把 watch 端可能残留的旧快照覆盖掉。
                lastLibraryHash = 0
                pushLibraryDigest()
            }
        default:
            if !handleSpokenWordEffectsCommand(cmd.command, player: player) {
                plog("⌚️ unknown command: \(cmd.command)")
                return
            }
        }
        // 控制类指令处理后立刻强推一次最新状态 (含新 currentTime, 让 watch
        // 校准外推基准), 不等 0.5s tick。
        pushIfMeaningfulChange(force: true)
    }
}
#endif
