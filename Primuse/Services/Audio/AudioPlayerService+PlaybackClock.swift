import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import MediaPlayer
import PrimuseKit
import SFBAudioEngine
#if os(iOS)
import CarPlay
import UIKit
import WidgetKit
#elseif os(macOS)
import AppKit
import UniformTypeIdentifiers
import WidgetKit
#endif

extension AudioPlayerService {
    // MARK: - Position

    /// 放到第几秒。存在 `clockTime` 里：拖动、换歌、续播照常赋值，看着它的页面都会知道。
    var currentTime: TimeInterval {
        get {
            access(keyPath: \.currentTime)
            return clockTime
        }
        set {
            // 位置没变、页面也都知道了就不再告诉，和 `@Observable` 自己生成的写法一样：投屏停着时每秒报来的都是同一个
            // 位置，每报一次就要重画进度条、叫醒手表那边的等待。推算用的起点照样挪到此刻。
            guard clockMovedUnseen || newValue != clockTime else {
                clockTime = newValue
                return
            }
            clockMovedUnseen = false
            withMutation(keyPath: \.currentTime) { clockTime = newValue }
        }
    }

    /// 时钟自己往前走的一格（每半秒一次）。App 在后台、也没有画中画歌词跟着唱时只改数：锁屏歌词、上报、续播照常
    /// 按它走，藏着的进度条和时间不再跟着每秒重画两次。回到前台那一下由 `publishUnseenClock()` 补上。
    func advanceClock(to time: TimeInterval) {
        guard !clockIsFollowed else {
            currentTime = time
            return
        }
        publishClockOnReturn()
        if time != clockTime { clockMovedUnseen = true }
        clockTime = time
    }

    /// 有没有谁看着时钟走。只有 iOS 分得出前后台，别处一直算有。
    private var clockIsFollowed: Bool {
        #if os(iOS)
        !AppBackgroundFlag.flag.isSet || FloatingLyricsService.shared.hasDemand
        #else
        true
        #endif
    }

    private func publishClockOnReturn() {
        guard !publishesClockOnReturn else { return }
        publishesClockOnReturn = true
        AppBackgroundFlag.flag.observe { [weak self] inBackground in
            guard !inBackground else { return }
            Task { @MainActor [weak self] in self?.publishUnseenClock() }
        }
    }

    /// 只通知，不重新赋值：位置是上一格的，再赋一次会把推算用的起点挪到此刻。
    func publishUnseenClock() {
        guard clockMovedUnseen else { return }
        clockMovedUnseen = false
        withMutation(keyPath: \.currentTime) {}
    }

    // MARK: - Time Updates

    func startTimeUpdater() {
        stopTimeUpdater()
        let clockTicket = playbackClockTickGate.issue()
        lastEngineProgressSample = nil
        nearEndStallSampleCount = 0
        let watchdogTicket = playbackAdvancePolicy.activeTicket
        let timer = Timer(timeInterval: Self.timeUpdateInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.playbackClockTickGate.isCurrent(clockTicket) else { return }
                if self.isLiveRadio {
                    if let startedAt = self.radioPlaybackStartedAt, self.isPlaying {
                        self.advanceClock(to: max(0, Date().timeIntervalSince(startedAt)))
                    }
                    return
                }
                if !self.isCrossfading {
                    await self.sampleDecodedBufferHealth(clockTicket: clockTicket)
                    guard self.playbackClockTickGate.isCurrent(clockTicket),
                          self.remotePlaybackBufferingStartedAt == nil else { return }
                }
                let transitionWasActive = self.isCrossfading
                let clockDecision = self.localPlaybackClockDecision(
                    isTransitioning: transitionWasActive
                )
                if let time = clockDecision.visibleTime {
                    let previousSample = self.lastEngineProgressSample
                    self.advanceClock(to: time.sanitizedDuration)
                    let madeProgress = previousSample.map {
                        self.currentTime > $0 + 0.01
                    } ?? true
                    self.lastEngineProgressSample = self.currentTime
                    #if os(iOS)
                    // 冷启恢复时播放页可能只拿到加载中的暂停位置。用首次有效的渲染时钟重新锚定进度。
                    if (previousSample == nil || !self.lastPublishedPlaybackWasActive),
                       self.isCarPlayConnected, !transitionWasActive, !self.isLoading,
                       madeProgress, self.isPlaybackActuallyActive {
                        self.refreshCarPlayNowPlayingInfo()
                    }
                    #endif

                    // AVAudioPlayerNode normally calls the final-buffer
                    // completion, but it can be lost across route/engine
                    // changes. The old `duration + 1s` check never fired when
                    // the node drained exactly at duration. Detect four
                    // consecutive stalled samples in the final 0.75s instead.
                    let nearEndThreshold = max(
                        self.duration - 0.75,
                        self.duration * 0.98
                    )
                    if clockDecision.shouldRunTrackEndWatchdog,
                       self.duration > 0,
                       self.currentTime >= nearEndThreshold,
                       !self.isLoading,
                       self.isPlaying,
                       !madeProgress {
                        self.nearEndStallSampleCount += 1
                    } else {
                        self.nearEndStallSampleCount = 0
                    }
                    let exceededReportedEnd = self.duration > 0
                        && self.currentTime >= self.duration + 1.0
                    let watchdogShouldAdvance = clockDecision.shouldRunTrackEndWatchdog
                        && (exceededReportedEnd
                            || self.nearEndStallSampleCount >= Self.trackEndStallSampleThreshold)
                    if watchdogShouldAdvance {
                        guard let watchdogTicket else {
                            self.stopTimeUpdater()
                            return
                        }
                        let ownsBoundary = await self.recoverScheduledGaplessBoundary(
                            ticket: watchdogTicket,
                            renderedFrame: self.audioEngine.primaryRenderedFrame,
                            clockIsStalled: self.nearEndStallSampleCount >= Self.trackEndStallSampleThreshold
                        )
                        if !ownsBoundary {
                            plog("⚠️ Track-end watchdog: progress ended at \(self.currentTime)/\(self.duration), forcing queue advance")
                            self.stopTimeUpdater()
                            await self.handleTrackEnd(
                                advanceTicket: watchdogTicket,
                                trigger: "track-end-watchdog"
                            )
                            return
                        }
                        guard self.playbackClockTickGate.isCurrent(clockTicket) else { return }
                    }

                    // Scrobble 进度判断 — 计入规则 (默认 50% 或 4 分钟) 由 service 内部决定。
                    // 传真实 tick 增量而非 currentTime: 否则用户拖进度条到歌曲后段
                    // 一松手就立刻满足阈值, 一秒没真听就误上报到 Last.fm/Navidrome。
                    // 本地播放历史同理, 传的是这一拍真实前进了多少: 向前拖产生的
                    // 大跳跃截到一个 tick, 向后拖是负数按 0 计, 暂停时时钟不前进也是 0。
                    if clockDecision.shouldRecordListeningProgress {
                        ScrobbleService.shared.handleProgressTick(
                            playedDelta: Self.timeUpdateInterval
                        )
                        PlayHistoryStore.shared.tick(
                            playedDelta: previousSample.map {
                                min(Self.timeUpdateInterval, max(0, self.currentTime - $0))
                            } ?? 0
                        )
                    }

                    self.runSpokenWordClockTick()
                    self.followABRepeatLoop()
                    self.updateRepeatOneLoopFade()
                }
                if !transitionWasActive {
                    // Check if crossfade should start
                    self.checkCrossfade()
                }
            }
        }
        // A scheduled timer is installed in the default run-loop mode, which
        // pauses while a SwiftUI List/ScrollView is tracking a drag. Keep the
        // playback clock in the common modes so scrolling a large queue cannot
        // freeze progress, lyrics, Now Playing, or the end-of-track watchdog
        // while the render thread continues producing audio.
        RunLoop.main.add(timer, forMode: .common)
        displayLink = timer
    }

    /// Spoken word: land the resume seek as soon as audio is really running,
    /// then keep the position and the chapter readout current. All of it
    /// no-ops for music. The engine clock and the video pipeline's time
    /// observer both call this every tick.
    func runSpokenWordClockTick() {
        songloftTick()
        if enforceSelectedChapterSleepIfNeeded() { return }
        if currentItemIsSpokenWord {
            applyPendingSpokenWordResumeIfNeeded()
            applyPendingServerSpokenWordResumeIfNeeded()
            rememberSpokenWordPosition()
            applyPodcastOutroSkipIfNeeded()
            applySpokenWordOutroSkipIfNeeded()
            recordSmartSpeedProgress()
        }
        if !spokenWordChapters.isEmpty {
            refreshCurrentChapter()
        }
        if sleepStopAfterChapter != nil {
            enforceChapterSleepLockIfNeeded()
        }
        followSpokenWordChapterRepeatLoop()
    }

    func stopTimeUpdater() {
        playbackClockTickGate.invalidate()
        displayLink?.invalidate()
        displayLink = nil
    }

    // MARK: - Track End

    func handleTrackEnd(
        advanceTicket: PlaybackAdvanceTicket,
        trigger: String,
        transportIsActive: Bool? = nil
    ) async {
        guard automaticAdvanceDecision(
            for: advanceTicket,
            trigger: trigger,
            consume: true,
            transportIsActive: transportIsActive
        ) == .accepted else { return }
        await performTrackEnd(trigger: trigger)
    }

    func handleAppleMusicTrackEnd(requestID: UUID) async {
        guard interruptionResumePolicy.playbackIsIntended,
              activeAppleMusicRequestID == requestID,
              playID == requestID else { return }
        plog("✅ Apple Music queue end accepted request=\(requestID.uuidString.prefix(8))")
        await performTrackEnd(trigger: "apple-music-end")
    }

    /// 单曲循环只在单独准备资料库曲目及目录回退都失败后让行一次，保留下一首的循环模式。
    func skipAfterAppleMusicStartFailure(
        requestID: UUID,
        ticket: PlaybackAdvanceTicket
    ) async {
        let appleMusic = AppServices.shared.appleMusic
        let intended = interruptionResumePolicy.playbackIsIntended
        let rejected = appleMusic.rejectedLibraryItemRequestID == requestID
        guard isPrimuseManagingAppleMusicQueue,
              playID == requestID,
              activeAppleMusicRequestID == requestID,
              case .failed = appleMusic.playbackPhase(for: requestID),
              repeatMode != .one || rejected,
              currentTrackEndStop == nil, sleepStopAfterSongID != currentSong?.id,
              queueEntries.indices.contains(currentIndex),
              let failed = currentSong,
              queueEntries[currentIndex].song.id == failed.id,
              playbackAdvancePolicy.decision(
                for: ticket,
                currentItemID: currentSong?.id,
                playbackIsIntended: intended,
                transportIsActive: intended
              ) == .accepted else { return }
        let successor = upcomingQueueTraversalTargets(
            maximumCount: AppleMusicStartFailureSkipPolicy.maximumSkips + 1, respectsRepeatOne: false
        ).first { target in
            let entry = queueEntries[target.queueIndex]
            return !appleMusicStartFailureSkips.excludes(entry.id)
                && entry.song.id != failed.id
                && (entry.song.sourceID != failed.sourceID || entry.song.filePath != failed.filePath)
        }
        guard let successor else { return }
        guard appleMusicStartFailureSkips.shouldSkip(
            failureStopsSource: appleMusic.failureStopsSource(requestID),
            at: ProcessInfo.processInfo.systemUptime
        ) else {
            plog("Apple Music start failed; staying on this song request=\(requestID.uuidString.prefix(8))")
            return
        }
        guard automaticAdvanceDecision(
            for: ticket,
            trigger: "apple-music-start-failure",
            consume: true,
            transportIsActive: intended
        ) == .accepted else { return }
        plog("Apple Music start failed; skipping to the next song request=\(requestID.uuidString.prefix(8))")
        if rejected { appleMusicStartFailureSkips.reject(queueEntries[currentIndex].id) }
        applyQueueTraversalTarget(successor)
        await play(song: queueEntries[currentIndex].song, caller: "auto-failure:apple-music-start")
    }

    private func performTrackEnd(trigger: String) async {
        plog("⏭️ track end trigger=\(trigger) playID=\(playID?.uuidString.prefix(8) ?? "nil") queueGeneration=\(queueGeneration)")
        if abRepeat.loop == nil { saveSongloft(force: true, ended: true) }
        // 短章节可能在首次定时上报之前播完。以已验过的曲终事件提交书的下一章起点。
        let state = PodcastPlaybackState.shared
        var completing: String?
        if currentItemIsSpokenWord, let song = currentSong, song.appliedPlaybackRange == nil,
           state.positionSaveSuppressedEpisodeID == nil, abRepeat.loop == nil,
           SongloftAudiobookIndex.bookID(song) != nil || AudiobookshelfAPIProtocol.trackReference(from: song.filePath) != nil {
            SpokenWordStore.shared.markFinished(true, songIDs: [song.id])
            pushServerSpokenWordPosition(song: song, position: duration, duration: duration, force: true)
            completing = song.id
            state.positionSaveSuppressedEpisodeID = song.id
        }
        defer {
            if let completing, state.positionSaveSuppressedEpisodeID == completing {
                state.positionSaveSuppressedEpisodeID = nil
            }
        }
        // 曲终停止 sleep 模式 ── 锁定的歌刚播完, 暂停而不是 advance。
        if let lockedID = sleepStopAfterSongID, currentSong?.id == lockedID {
            sleepStopAfterSongID = nil
            stopAtTrackEnd(asAsked: true)  // 进 "已播完但保留 currentSong" 状态, 跟用户手动暂停一致
            return
        }
        // A-B 的 B 就在曲尾:回到 A,不管循环方式。
        if restartABRepeatAtTrackEndIfNeeded() { return }
        if let song = currentSong, song.sourceID == Self.dlnaSourceID {
            let hasUpcomingDLNA = queueEntries.indices.contains(currentIndex + 1)
                && queueEntries[currentIndex + 1].song.sourceID == Self.dlnaSourceID
            switch DLNARendererTransportPolicy.trackEndAction(
                hasPrebufferedUpcomingDLNATrack: hasUpcomingDLNA,
                repeatMode: repeatMode
            ) {
            case .advanceToPreparedUpcoming:
                if !(await next(isAutomaticAdvance: true, caller: "auto:\(trigger)", callerLine: 0)) {
                    stopAtTrackEnd()
                }
            case .replayCurrent:
                await play(song: song)
            case .stopAndReportToController:
                stopAtTrackEnd()
            }
            return
        }
        // 有声书单章循环:回到本章起点(多文件书回文件头/片头后,带章节标记的最后一章回该章起点)。
        if await restartSpokenWordChapterRepeatAtTrackEndIfNeeded() { return }
        // 「单曲播一遍」停在这首上,用不着先把队列续长。
        if currentTrackEndStop == .stay, stopForTrackEndIfNeeded() { return }
        // 音乐队列播完: 续播的相似歌曲通常在这首开始时就已经排上了; 极短的歌
        // 可能还没算完, 等它落地再判断是否到头 (#166)。
        if nextSongInQueue() == nil,
           autoContinuationTask != nil || autoContinuationDecision == .similarSongs {
            let endedPlayID = playID
            await awaitAutoContinuationAtQueueEnd()
            guard playID == endedPlayID else { return }
        }
        if shuffleEnabled, repeatMode != .one, nextSongInQueue() == nil {
            // 歌曲模型不在内存里时要等它装回来才续得上;这一会儿里换过歌就不再往下走。
            let endedPlayID = playID
            await extendExhaustedShuffleHoldingTheSongModel()
            guard playID == endedPlayID else { return }
        }
        // 队列里的停止点标在这首上,或者是「逐首播放」:停下,下一首(含刚续上的)就位。
        if stopForTrackEndIfNeeded() { return }
        switch repeatMode {
        case .one:
            if let song = currentSong.map({ queueRow(behind: $0)?.song ?? $0 }), isSongAvailableForNewPlayback(song) {
                await play(song: song)
            } else if advanceToNextIndex(respectsRepeatOne: false) {
                await play(song: queueEntries[currentIndex].song)
            } else {
                stopAtTrackEnd()
            }
        case .all:
            if !(await next(isAutomaticAdvance: true, caller: "auto:\(trigger)", callerLine: 0)) {
                stopAtTrackEnd()
            }
        case .off:
            // Under shuffle, currentIndex is the queue index of the
            // currently-playing song, not the shufflePosition — so
            // comparing it to queue.count - 1 frequently passed (the
            // last shuffled song often isn't the last in original
            // order) and auto-advance kept generating fresh shuffle
            // rounds even though the user picked repeat-off.
            if nextSongInQueue() != nil {
                await next(isAutomaticAdvance: true, caller: "auto:\(trigger)", callerLine: 0)
            } else {
                if isMedleyActive {
                    // 串烧停在这里只可能是队列里没有下一段了；记下还剩多少段，
                    // 好和「准备失败被跳过」的日志对上。
                    plog("🎛️ Medley: no slice after \(currentIndex + 1)/\(queueEntries.count); stopping")
                }
                // 没下一首 —— 进 "已播完" 状态而不是 stop() 全清。
                // 否则 currentSong 一旦为 nil, 上层各种 sheet (刮削 /
                // SongInfo / AddToPlaylist) 内容是空的就白屏, mini
                // player 也闪一下消失体验很差。
                stopAtTrackEnd()
            }
        }
    }
}
