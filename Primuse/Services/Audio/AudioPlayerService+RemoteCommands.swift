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

#if os(iOS)
extension AudioPlayerService {
    // 设置变化和音频图切换可能在不同的主线程任务里生效，两边都就绪后再接受点击。
    var controlCenterVolumePosition: Double? {
        guard playbackSettings.applicationVolumeEnabled, playbackSettings.outputMode == .effects,
              showsApplicationVolume, audioEngine.applicationGainIsAvailable, castingController == nil else { return nil }
        return ApplicationVolumeCurve.position(forGain: audioEngine.userVolume)
    }

    func adjustAppVolumeFromControlCenter(increase: Bool) {
        guard let current = controlCenterVolumePosition else { return }
        // 以播放页滑块的位置为准，直接给增益加减 0.05 会跳过低音量区。
        let next = current + (increase ? 0.05 : -0.05)
        // 消除反复换算 Float 增益时的舍入误差，确保最后一格精确到达静音或满格。
        let epsilon = Double(Float.ulpOfOne)
        let gain: Float
        if next <= epsilon {
            gain = 0
        } else if next >= 1 - epsilon {
            gain = 1
        } else {
            gain = ApplicationVolumeCurve.gain(forPosition: next)
        }
        if gain != audioEngine.userVolume { setPlaybackVolume(gain) }
    }

    func connectAppVolumeControls(
        to bridge: PrimuseIntentBridge,
        defaults: UserDefaults? = UserDefaults(suiteName: PrimuseConstants.appGroupIdentifier),
        reload: @escaping @MainActor (String) -> Void = { ControlCenter.shared.reloadControls(ofKind: $0) }
    ) {
        let publish: @MainActor (Double?) -> Void = { position in
            guard let defaults, AppVolumeControlState.update(position: position, in: defaults) else { return }
            reload(AppVolumeControlState.downKind)
            reload(AppVolumeControlState.upKind)
        }
        bridge.adjustApplicationVolume = { [weak self] increase in
            guard let self else { return }
            self.adjustAppVolumeFromControlCenter(increase: increase)
            publish(self.controlCenterVolumePosition)
        }
        observeAppVolumeControls(publish)
    }

    private func observeAppVolumeControls(_ publish: @escaping @MainActor (Double?) -> Void) {
        let position = withObservationTracking {
            controlCenterVolumePosition
        } onChange: { [weak self] in
            // 播放页连续拖动时合并刷新，控制中心自身的点击则在 intent 返回前发布。
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                self?.observeAppVolumeControls(publish)
            }
        }
        publish(position)
    }
}
#endif

extension AudioPlayerService {
    // MARK: - Remote Commands

    // 车机场景可能先于手机的延迟注册任务连接。不要在首屏已显示后再拆掉重装。
    func installRemoteCommandsIfNeeded(publish: Bool = true) {
        if !hasInstalledRemoteCommands { setupRemoteCommands(publish: publish) }
    }

    func setupRemoteCommands(publish: Bool = true) {
        hasInstalledRemoteCommands = true
        mediaRemote.removeAllTargets()
        mediaRemote.registerPlayTarget { [weak self] in
            guard let self else { return .noActionableNowPlayingItem }
            let status = self.handleRemotePlayCommand()
            self.scheduleNowPlayingTransportRepublish(command: "play", status: status)
            return status
        }
        mediaRemote.registerPauseTarget { [weak self] in
            guard let self else { return .noActionableNowPlayingItem }
            let status = self.handleRemotePauseCommand()
            self.scheduleNowPlayingTransportRepublish(command: "pause", status: status)
            return status
        }
        mediaRemote.registerTogglePlayPauseTarget { [weak self] in
            guard let self else { return .noActionableNowPlayingItem }
            let status = self.handleRemoteToggleCommand()
            self.scheduleNowPlayingTransportRepublish(command: "toggle", status: status)
            return status
        }
        mediaRemote.registerNextTrackTarget { [weak self] in
            self?.handleRemoteNextTrackCommand() ?? .noActionableNowPlayingItem
        }
        mediaRemote.registerPreviousTrackTarget { [weak self] in
            self?.handleRemotePreviousTrackCommand() ?? .noActionableNowPlayingItem
        }
        mediaRemote.registerChangePlaybackPositionTarget { [weak self] positionTime in
            guard let self else { return .noActionableNowPlayingItem }
            let status = self.handleRemoteChangePlaybackPositionCommand(positionTime)
            self.scheduleNowPlayingTransportRepublish(command: "changePlaybackPosition", status: status)
            return status
        }
        mediaRemote.registerLikeTarget { [weak self] isNegative in
            guard let self else { return .noActionableNowPlayingItem }
            return self.handleRemoteLikeCommand(isNegative: isNegative)
        }
        mediaRemote.registerChangeShuffleModeTarget { [weak self] shuffleType in
            guard let self else { return .noActionableNowPlayingItem }
            return self.handleRemoteChangeShuffleModeCommand(shuffleType)
        }
        mediaRemote.registerChangeRepeatModeTarget { [weak self] repeatType in
            guard let self else { return .noActionableNowPlayingItem }
            return self.handleRemoteChangeRepeatModeCommand(repeatType)
        }
        mediaRemote.setSupportedPlaybackRates(RemoteCommandTransportPolicy.supportedPlaybackRates)
        mediaRemote.registerChangePlaybackRateTarget { [weak self] playbackRate in
            guard let self else { return .noActionableNowPlayingItem }
            return self.handleRemoteChangePlaybackRateCommand(playbackRate)
        }
        setupSpokenWordRemoteCommands()
        lastWrittenRemoteCommandAvailability = nil
        if publish { updateNowPlayingInfo() }
    }

    #if os(iOS)
    // 暂停时重连，车机可能沿用手机的换曲指令。进入播放页时重新发布，过渡中的旧指令按当前左右键处理。
    func refreshCarPlayNowPlayingInfo() {
        lastWrittenRemoteCommandAvailability = nil
        updateNowPlayingInfo()
    }
    #endif

    func handleRemoteNextTrackCommand() -> MPRemoteCommandHandlerStatus {
        guard currentSong != nil else { return .noActionableNowPlayingItem }
        logRemoteCommand("nextTrackCommand")
        let action = remoteTransportActions.forward
        if isCarPlayConnected, let seconds = action.skipSeconds {
            skipSpokenWord(by: TimeInterval(seconds))
        } else if currentItemIsAudiobook || (currentListeningSpace == .podcast && action == .track) {
            if action == .track {
                guard hasNextBookItem else { return .noSuchContent }
                skipToNextBookItem()
            } else {
                guard canGoToNextSpokenWordPart else { return .noSuchContent }
                goToNextSpokenWordPart()
            }
        } else {
            Task { [weak self] in await self?.next() }
        }
        return .success
    }

    func handleRemotePreviousTrackCommand() -> MPRemoteCommandHandlerStatus {
        guard currentSong != nil else { return .noActionableNowPlayingItem }
        logRemoteCommand("previousTrackCommand")
        let action = remoteTransportActions.backward
        if isCarPlayConnected, let seconds = action.skipSeconds {
            skipSpokenWord(by: -TimeInterval(seconds))
        } else if currentItemIsAudiobook || (currentListeningSpace == .podcast && action == .track) {
            if action == .track {
                guard hasPreviousBookItem else { return .noSuchContent }
                skipToPreviousBookItem()
            } else {
                goToPreviousSpokenWordPart()
            }
        } else {
            Task { [weak self] in await self?.previous() }
        }
        return .success
    }

    func handleRemoteChangePlaybackPositionCommand(
        _ positionTime: TimeInterval
    ) -> MPRemoteCommandHandlerStatus {
        logRemoteCommand(
            "changePlaybackPositionCommand",
            detail: "target=\(String(format: "%.1f", positionTime))"
        )
        let hasCompletedDownload = currentSong.map { completedFullDownloadURL(for: $0) != nil } ?? false
        let decision = RemoteSeekCommandPolicy.decision(
            hasCurrentItem: currentSong != nil,
            canSeek: playbackCapabilities.canSeek,
            isRemoteRouteManaged: isAppleMusicMode || isCastingMode,
            hasActiveStreamingDownloadPreparation: activeStreamingDownloadPreparation != nil,
            isFullDownloadStreamingDecoder: activeDecoderKind == .streaming,
            hasCompletedFullDownloadFile: hasCompletedDownload,
            requestedPosition: positionTime
        )
        switch decision {
        case .noActionableItem:
            return .noActionableNowPlayingItem
        case .rejectAndRepublishCurrentProgress:
            updateNowPlayingInfo()
            logCarPlayNowPlayingSnapshot(
                mediaRemote.nowPlayingInfo,
                event: "seek.rejected"
            )
            return .commandFailed
        case .acceptSeek(let targetTime):
            logCarPlayNowPlayingSnapshot(
                mediaRemote.nowPlayingInfo,
                event: "seek.received"
            )
            seek(to: targetTime)
            logCarPlayNowPlayingSnapshot(
                mediaRemote.nowPlayingInfo,
                event: "seek.returned"
            )
            return .success
        }
    }

    /// 系统转来的遥控指令不带来源, 只能靠当时的现场推断是谁发的:
    /// App 在前台且走扬声器 → 多半是手表「正在播放」或 Siri;
    /// 后台 → 锁屏 / 控制中心 / 灵动岛; 蓝牙或车机线路 → 耳机、方向盘按键。
    private func logRemoteCommand(_ name: String, detail: String? = nil) {
        var fields = [
            "position=\(String(format: "%.1f", currentTime))/\(String(format: "%.1f", duration))",
            "playing=\(isPlaying)",
            "song=\(currentSong?.id.prefix(8) ?? "nil")",
        ]
        #if os(iOS)
        let appState = switch UIApplication.shared.applicationState {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "unknown"
        }
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
            .map { $0.portType.rawValue }
            .joined(separator: ",")
        fields.append("app=\(appState)")
        fields.append("outputs=[\(outputs)]")
        #endif
        if let detail { fields.append(detail) }
        plog("🎛️ MediaRemote \(name) fired \(fields.joined(separator: " "))")
    }

    func observeLikedSongChanges() {
        let observer = NotificationCenter.default.addObserver(
            forName: .primusePlaylistsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let ids = notification.userInfo?["ids"] as? [String]
            guard ids?.contains(MusicLibrary.likedSongsPlaylistID) ?? true else { return }
            Task { @MainActor [weak self] in
                self?.republishNowPlayingSurfaces()
            }
        }
        libraryRemovalObservers.append(observer)
    }

    func handleRemoteLikeCommand(isNegative: Bool) -> MPRemoteCommandHandlerStatus {
        guard !isLiveRadio,
              let songID = currentSong?.id else {
            return .noActionableNowPlayingItem
        }
        logRemoteCommand("likeCommand", detail: "liked=\(!isNegative)")
        if PodcastPlaybackSong.isEpisode(currentSong) {
            let store = PodcastStore.shared
            guard let episode = store.episode(id: songID)?.episode
                ?? store.likedEpisodes().first(where: { $0.episode.id == songID })?.episode else {
                return .noActionableNowPlayingItem
            }
            store.setLiked(!isNegative, episode: episode)
            republishNowPlayingSurfaces()
            return .success
        }
        guard let library, let song = currentSong,
              let rowID = NowPlayingLibraryActions.libraryRowID(for: song, library: library) else {
            return .noActionableNowPlayingItem
        }

        library.setLiked(
            songID: rowID,
            isLiked: !isNegative,
            propagatesServerMutation: true
        )
        republishNowPlayingSurfaces()
        return .success
    }

    func handleRemoteChangeShuffleModeCommand(
        _ shuffleType: MPShuffleType
    ) -> MPRemoteCommandHandlerStatus {
        guard currentSong != nil else { return .noActionableNowPlayingItem }
        guard RemoteCommandTransportPolicy.canChangeShuffleMode(
            hasCurrentItem: true,
            isLiveRadio: isLiveRadio,
            isSpokenWord: currentItemIsSpokenWord
        ) else {
            return .commandFailed
        }
        let target = RemoteCommandTransportPolicy.shuffleEnabled(for: Self.remoteShuffleType(from: shuffleType))
        guard target != shuffleEnabled else { return .success }
        logRemoteCommand("changeShuffleModeCommand", detail: "shuffle=\(target)")
        shuffleEnabled = target
        return .success
    }

    func handleRemoteChangeRepeatModeCommand(
        _ repeatType: MPRepeatType
    ) -> MPRemoteCommandHandlerStatus {
        guard currentSong != nil else { return .noActionableNowPlayingItem }
        guard RemoteCommandTransportPolicy.canChangeRepeatMode(
            hasCurrentItem: true,
            isLiveRadio: isLiveRadio
        ) else {
            return .commandFailed
        }
        let target = RemoteCommandTransportPolicy.repeatMode(for: Self.remoteRepeatType(from: repeatType))
        guard target != repeatMode else { return .success }
        logRemoteCommand("changeRepeatModeCommand", detail: "repeat=\(target.rawValue)")
        repeatMode = target
        return .success
    }

    var canChangeRemotePlaybackRate: Bool {
        RemoteCommandTransportPolicy.canChangePlaybackRate(
            hasCurrentItem: currentSong != nil,
            isLiveRadio: isLiveRadio,
            isAppleMusicMode: isAppleMusicMode,
            isCastingMode: isCastingMode,
            isSystemAudioPlaybackActive: isSystemAudioPlaybackActive,
            isSpokenWord: currentItemIsSpokenWord
        )
    }

    func handleRemoteChangePlaybackRateCommand(
        _ playbackRate: Float
    ) -> MPRemoteCommandHandlerStatus {
        guard currentSong != nil else { return .noActionableNowPlayingItem }
        guard canChangeRemotePlaybackRate,
              let sanitized = RemoteCommandTransportPolicy.sanitizedPlaybackRate(playbackRate) else {
            return .commandFailed
        }
        logRemoteCommand("changePlaybackRateCommand", detail: "rate=\(String(format: "%.2f", sanitized))")
        setSpokenWordRateForCurrentBook(sanitized)
        return .success
    }

    static func remoteShuffleType(from shuffleType: MPShuffleType) -> RemoteShuffleType {
        switch shuffleType {
        case .off: return .off
        case .items: return .items
        case .collections: return .collections
        @unknown default: return .off
        }
    }

    static func mediaPlayerShuffleType(from shuffleType: RemoteShuffleType) -> MPShuffleType {
        switch shuffleType {
        case .off: return .off
        case .items: return .items
        case .collections: return .collections
        }
    }

    static func remoteRepeatType(from repeatType: MPRepeatType) -> RemoteRepeatType {
        switch repeatType {
        case .off: return .off
        case .one: return .one
        case .all: return .all
        @unknown default: return .off
        }
    }

    static func mediaPlayerRepeatType(from repeatType: RemoteRepeatType) -> MPRepeatType {
        switch repeatType {
        case .off: return .off
        case .one: return .one
        case .all: return .all
        }
    }

    /// 正在放的这首能不能标「不喜欢」(#193): 得是曲库里的音乐。电台、播客单集不在曲库里,
    /// 有声书的章节本来就不会被随机或推荐挑中。
    var canDislikeCurrentSong: Bool {
        guard !isLiveRadio, !currentItemIsSpokenWord,
              let songID = currentSong?.id,
              let library else { return false }
        return library.song(id: songID) != nil
    }

    /// 「不喜欢」正在放的这首: 记下来, 并像按下一首一样切走。已经不喜欢时再点只撤销记录,
    /// 不切歌。
    func toggleDislikeForCurrentSong() {
        guard let song = currentSong else { return }
        toggleDislike(for: song)
    }

    /// 针对打开菜单时快照的歌曲切换「不喜欢」；仅当它仍是当前播放曲目时才切走，避免自然切歌后误跳过下一首。
    func toggleDislike(for song: Song) {
        guard !isRadioPlaybackSong(song),
              !PodcastPlaybackSong.isEpisode(song),
              !SpokenWordStore.shared.isSpokenWord(song),
              let library,
              library.song(id: song.id) != nil else { return }
        let dislikes = !library.isDisliked(songID: song.id)
        library.setDisliked(songID: song.id, isDisliked: dislikes)
        guard dislikes, currentSong?.id == song.id else { return }
        Task { [weak self] in await self?.next() }
    }

    /// MediaRemote may finish dispatching the originating command after the
    /// first synchronous Now Playing assignment. Re-publish the latest complete
    /// snapshot on the next main-actor turn, while a generation and item ID
    /// prevent a late command from restoring stale transport metadata.
    private func scheduleNowPlayingTransportRepublish(
        command: String,
        status: MPRemoteCommandHandlerStatus
    ) {
        let statusDescription = String(describing: status)
        guard let songID = currentSong?.id else {
            plog("MediaRemote \(command) completed status=\(statusDescription) item=nil")
            return
        }
        nowPlayingTransportRepublishGeneration &+= 1
        let generation = nowPlayingTransportRepublishGeneration
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self,
                  self.nowPlayingTransportRepublishGeneration == generation,
                  self.currentSong?.id == songID else { return }
            self.updateNowPlayingInfo()
            let publishedRate = (
                self.mediaRemote.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate]
                    as? NSNumber
            )?.doubleValue
            plog(
                "MediaRemote \(command) completed status=\(statusDescription) "
                    + "active=\(self.isPlaybackActuallyActive) "
                    + "publishedRate=\(publishedRate.map { String($0) } ?? "nil")"
            )
        }
    }

    private func handleRemotePlayCommand() -> MPRemoteCommandHandlerStatus {
        let action = RemotePlayCommandPolicy.action(
            hasCurrentItem: currentSong != nil,
            isPlaybackActuallyActive: isPlaybackActive,
            isLoading: isLoading,
            playbackIsIntended: interruptionResumePolicy.playbackIsIntended
        )
        switch action {
        case .noActionableItem:
            return .noActionableNowPlayingItem
        case .alreadyPlaying, .awaitInFlightRequest:
            return .success
        case .retryLoadingPlayback:
            retryLoadingPlaybackFromRemote()
            return .success
        case .resume:
            let expectsSynchronousEngineResult = !isAppleMusicMode
                && !isCastingMode
                && !isAtTrackEnd
                && !needsPlaybackRecovery
                && hasPreparedLocalPlayback
            resume()
            if expectsSynchronousEngineResult, !isPlaybackActuallyActive {
                return .commandFailed
            }
            return .success
        }
    }

    private func handleRemotePauseCommand() -> MPRemoteCommandHandlerStatus {
        guard currentSong != nil else { return .noActionableNowPlayingItem }
        guard isPlaybackActuallyActive else {
            // A remote Pause during an interruption is still an explicit user
            // decision. Route it through the real transport stop so loading
            // radio/MusicKit/cast work cannot start after the command.
            pause()
            return .success
        }
        let isAsynchronousRoute = isCastingMode
        pause()
        return isAsynchronousRoute || !isPlaying ? .success : .commandFailed
    }

    private func handleRemoteToggleCommand() -> MPRemoteCommandHandlerStatus {
        isPlaybackActive ? handleRemotePauseCommand() : handleRemotePlayCommand()
    }

    private func retryLoadingPlaybackFromRemote() {
        guard currentSong != nil else { return }
        if isAppleMusicMode || isLiveRadio || isCastingMode {
            resume()
            return
        }
        registerPlayIntent()
        seek(
            to: currentTime,
            startPlaying: true,
            isRecovery: needsPlaybackRecovery
        )
    }

    // MARK: - Sleep Timer

    func scheduleSleep(minutes: Int) {
        scheduleSleep(until: Date().addingTimeInterval(TimeInterval(max(1, minutes) * 60)))
    }

    /// 按停止时刻定时:自定义时长与「到几点停」都落到这里。
    func scheduleSleep(until endDate: Date) {
        cancelSleep()
        let now = Date()
        sleepTimerStartDate = now
        startSleepCountdown(until: max(endDate, now.addingTimeInterval(1)))
    }

    /// 正在倒数的定时往后推几分钟;没在倒数(只锁了曲终 / 章节)时从现在起算一个新的。
    func extendSleep(minutes: Int) {
        guard let current = sleepTimerEndDate else {
            scheduleSleep(minutes: minutes)
            return
        }
        let endDate = SleepTimerSchedulePolicy.extendedEndDate(current, byMinutes: minutes, now: Date())
        // 换掉等待中的任务;正在渐弱时取消会先把音量还回去。
        sleepTimerTask?.cancel()
        startSleepCountdown(until: endDate)
    }

    /// 「计时结束时播完当前这首」(本机偏好,睡眠定时面板里的开关)。
    var sleepTimerFinishesTrack: Bool {
        get { UserDefaults.standard.bool(forKey: SleepTimerSchedulePolicy.finishesTrackPreferenceKey) }
        set { UserDefaults.standard.set(newValue, forKey: SleepTimerSchedulePolicy.finishesTrackPreferenceKey) }
    }

    var sleepTimerShakeToExtend: Bool {
        get { UserDefaults.standard.bool(forKey: SleepTimerShakeExtendPolicy.preferenceKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: SleepTimerShakeExtendPolicy.preferenceKey)
            syncSleepTimerShakeExtender()
        }
    }

    /// 摇一摇的传感器只在定时的最后几分钟、正在播放时开;定时、开关或播放状态变了都来这里重新判。
    func syncSleepTimerShakeExtender() {
        SleepTimerShakeExtender.shared.sync(
            activeEndDate: sleepTimerEndDate,
            enabled: sleepTimerShakeToExtend,
            isPlaying: isPlaying,
            resync: { [weak self] in self?.syncSleepTimerShakeExtender() },
            onExtend: { [weak self] in self?.handleSleepTimerShakeExtension() }
        )
    }

    @discardableResult
    func handleSleepTimerShakeExtension(now: Date = Date()) -> Bool {
        guard sleepTimerShakeToExtend,
              SleepTimerShakeExtender.shared.consumeShakeIfEligible(endDate: sleepTimerEndDate, now: now) else {
            return false
        }
        plog("🌙 Sleep timer extended by \(SleepTimerShakeExtendPolicy.defaultExtensionMinutes)m via shake")
        extendSleep(minutes: SleepTimerShakeExtendPolicy.defaultExtensionMinutes)
        return true
    }

    private func startSleepCountdown(until endDate: Date) {
        sleepTimerEndDate = endDate
        syncSleepTimerShakeExtender()
        sleepTimerTask = Task {
            // Wait until the fade begins, then bring the level down over the
            // last half minute so falling asleep does not end on a hard cut.
            let fadeStart = max(0, endDate.timeIntervalSinceNow - SleepFadePolicy.fadeDuration)
            do {
                try await Task.sleep(for: .seconds(fadeStart))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            // 要等这首播完的,到点前不渐弱:到点时这首还剩多久按到点那一刻算。
            if self.sleepTimerWillFinishTrack(after: endDate.timeIntervalSinceNow) {
                do {
                    try await Task.sleep(for: .seconds(max(0, endDate.timeIntervalSinceNow)))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                if self.sleepTimerWillFinishTrack(after: 0), let songID = self.currentSong?.id {
                    plog("🌙 Sleep timer ran out; letting '\(self.currentSong?.title ?? "")' finish")
                    self.sleepTimerTask = nil
                    self.sleepTimerEndDate = nil
                    self.sleepTimerStartDate = nil
                    self.sleepStopAfterSongID = songID
                    SleepTimerShakeExtender.shared.stop()
                    return
                }
                if self.currentItemIsSpokenWord {
                    PodcastPlaybackState.shared.sleepTimerPausedSongID = self.currentSong?.id
                }
                self.pause()
                self.announceSleepTimerRanOut()
                self.sleepTimerEndDate = nil
                self.sleepTimerStartDate = nil
                SleepTimerShakeExtender.shared.stop()
                return
            }
            let restoreVolume = self.audioEngine.userVolume
            while true {
                let remaining = endDate.timeIntervalSinceNow
                if remaining <= 0 { break }
                let level = SleepFadePolicy.volume(remaining: remaining)
                self.setPlaybackVolume(restoreVolume * level, persist: false)
                // 环境音混音跟着同一条曲线渐弱。
                self.announceSleepTimerFade(level)
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    // Cancelled mid-fade: give the listener their level back.
                    self.setPlaybackVolume(restoreVolume, persist: false)
                    self.announceSleepTimerFade(1)
                    return
                }
            }
            if self.currentItemIsSpokenWord {
                PodcastPlaybackState.shared.sleepTimerPausedSongID = self.currentSong?.id
            }
            self.pause()
            self.announceSleepTimerRanOut()
            self.setPlaybackVolume(restoreVolume, persist: false)
            self.sleepTimerEndDate = nil
            self.sleepTimerStartDate = nil
            SleepTimerShakeExtender.shared.stop()
        }
    }

    /// 渐弱走到 `level` 这一步(1 是还原),告诉跟着定时走的环境音混音(`SleepTimerSignal`)。
    private func announceSleepTimerFade(_ level: Float) {
        NotificationCenter.default.post(name: SleepTimerSignal.fade, object: self, userInfo: [SleepTimerSignal.levelKey: level])
    }

    /// 定时到点、播放器刚暂停:混音同一刻停下。
    private func announceSleepTimerRanOut() {
        NotificationCenter.default.post(name: SleepTimerSignal.ranOut, object: self)
    }

    /// 定时再过 `delay` 秒到点时,当前这首要不要播完再停。
    private func sleepTimerWillFinishTrack(after delay: TimeInterval) -> Bool {
        guard currentSong != nil, isPlaying else { return false }
        return SleepTimerSchedulePolicy.shouldFinishTrack(
            isEnabled: sleepTimerFinishesTrack,
            isMusic: currentListeningSpace == .music,
            isLiveRadio: isLiveRadio,
            trackDuration: duration,
            position: currentTime + max(0, delay)
        )
    }

    /// 曲终停止 ── 锁定当前曲目, 等它自然播完时自动暂停。如果用户手动
    /// 切歌, `play(song:)` 会取消这个旧锁；currentSong 为空则不激活。
    func scheduleSleepAtTrackEnd() {
        cancelSleep()
        sleepStopAfterSongID = currentSong?.id
    }

    func cancelSleep() {
        selectedChapterSleep = nil
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepTimerEndDate = nil
        sleepTimerStartDate = nil
        sleepStopAfterSongID = nil
        sleepStopAfterChapter = nil
        sleepStopAfterBook = nil
        SleepTimerShakeExtender.shared.stop()
    }

    // MARK: - DLNA Casting Media Resolution, Gapless Preload & Runtime Keep-Alive

    struct CastResolvedMedia {
        let metadata: DLNACastTrackMetadata
        let mediaToken: String?
        let artworkToken: String?
        let usesLocalServer: Bool
    }

    var shouldMaintainCastingKeepAlive: Bool {
        RemoteRendererTransportPolicy.shouldMaintainCastingKeepAlive(
            isCasting: isCastingMode,
            isPlaying: isPlaying,
            servesLocalMedia: castingSession.servesLocalMedia,
            // 放到最后一首时队列会自己续上相似的歌或随机续歌，那也得有人在后台把下一首推过去。
            hasUpcomingTrack: nextSongInQueue() != nil
                || autoContinuationDecision != QueueContinuationPolicy.Decision.none
        )
    }

    func syncCastingRuntimeKeepAlive() {
        #if os(macOS)
        let shouldHoldActivity = isCastingMode && (isPlaying || castingSession.servesLocalMedia)
        if shouldHoldActivity {
            if castingActivityToken == nil {
                castingActivityToken = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .latencyCritical],
                    reason: "Primuse DLNA media casting"
                )
            }
        } else if let token = castingActivityToken {
            ProcessInfo.processInfo.endActivity(token)
            castingActivityToken = nil
        }
        #else
        if shouldMaintainCastingKeepAlive {
            _ = AudioSessionManager.shared.activatePlaybackSession()
            audioEngine.startSilenceKeepAlive(restartingIfStalled: true)
        } else if isCastingMode {
            audioEngine.stopSilenceKeepAlive()
        }
        #endif
    }

    func resetCastingSessionState() {
        castingPreloadTask?.cancel()
        castingPreloadTask = nil
        castingSession.reset()
        DLNAMediaServer.shared.setPinnedTokens([])
        #if os(macOS)
        if let token = castingActivityToken {
            ProcessInfo.processInfo.endActivity(token)
            castingActivityToken = nil
        }
        #else
        audioEngine.stopSilenceKeepAlive()
        #endif
    }

    func loadCastTrack(
        _ metadata: DLNACastTrackMetadata,
        on controller: RemoteRendererController,
        generation: UInt64
    ) async throws -> Bool {
        for attempt in 1...RemoteRendererTransportPolicy.maximumLoadAttempts {
            let state = attempt == 1
                ? await controller.currentTransportState()
                : RemoteRendererTransportState.unknown
            guard castingCommandGeneration == generation,
                  castingController === controller else { return false }
            if RemoteRendererTransportPolicy.requiresStopBeforeLoading(state) {
                try? await controller.stop()
                try? await Task.sleep(for: .milliseconds(RemoteRendererTransportPolicy.stopSettleMilliseconds))
                guard castingCommandGeneration == generation,
                      castingController === controller else { return false }
            }
            try await controller.setAVTransportURI(metadata)
            guard castingCommandGeneration == generation,
                  castingController === controller else { return false }
            if await castTrackIsLoaded(metadata.uri, on: controller) { return true }
            plog("⚠️ Cast: \(controller.renderer.friendlyName) still reports the previous track (attempt \(attempt))")
        }
        return false
    }

    func castTrackIsLoaded(_ uri: String, on controller: RemoteRendererController) async -> Bool {
        for confirmation in 1...2 {
            do {
                let reported = try await controller.getCurrentURI()
                if RemoteRendererTransportPolicy.didLoadRequestedURI(reported: reported, requested: uri) {
                    return true
                }
            } catch {
                return true
            }
            if confirmation == 1 {
                try? await Task.sleep(for: .milliseconds(RemoteRendererTransportPolicy.uriReadbackRetryMilliseconds))
            }
        }
        return false
    }

    func scheduleCastingNextTrackPreload(
        currentSong: Song,
        controller: RemoteRendererController,
        generation: UInt64
    ) {
        castingPreloadTask?.cancel()
        castingPreloadTask = nil
        guard castingSession.nextURISupportedByRenderer,
              !currentSong.isCueTrack,
              repeatMode != .one,
              sleepStopAfterSongID != currentSong.id,
              eachTrackStop == nil else { return }
        guard let nextSong = nextSongInQueue(),
              nextSong.id != currentSong.id,
              nextSong.sourceID != AppleMusicLibraryService.systemSourceID,
              !nextSong.isCueTrack else { return }

        castingPreloadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !Task.isCancelled,
                  self.castingCommandGeneration == generation,
                  self.castingController === controller,
                  self.currentSong?.id == currentSong.id else { return }
            do {
                let nextMedia = try await self.resolveCastMedia(for: nextSong, renderer: controller.renderer)
                guard !Task.isCancelled,
                      self.castingCommandGeneration == generation,
                      self.castingController === controller,
                      self.currentSong?.id == currentSong.id else { return }
                let preloaded = DLNACastingSessionState.PreloadedTrack(
                    song: nextSong,
                    uri: nextMedia.metadata.uri,
                    mediaToken: nextMedia.mediaToken,
                    artworkToken: nextMedia.artworkToken,
                    usesLocalServer: nextMedia.usesLocalServer
                )
                self.castingSession.preloadedNext = preloaded
                DLNAMediaServer.shared.setPinnedTokens(self.castingSession.pinnedMediaTokens)
                try await controller.setNextAVTransportURI(nextMedia.metadata)
                plog("📡 Cast: preloaded next '\(nextSong.title)' [\(nextMedia.metadata.mimeType)]")
            } catch {
                guard self.castingCommandGeneration == generation,
                      self.castingController === controller else { return }
                self.castingSession.clearPreloadedNext()
                DLNAMediaServer.shared.setPinnedTokens(self.castingSession.pinnedMediaTokens)
                let code = (error as NSError).code
                if code == 401 || code == 500 || code == 501 {
                    self.castingSession.nextURISupportedByRenderer = false
                }
                plog("📡 Cast: SetNextAVTransportURI skipped (\(error.localizedDescription))")
            }
        }
    }

    func commitPreloadedCastAdvance(
        controller: RemoteRendererController,
        generation: UInt64,
        reportedTime: TimeInterval,
        reportedDuration: TimeInterval
    ) {
        guard let preloaded = castingSession.preloadedNext else { return }
        if nextSongInQueue()?.id == preloaded.song.id {
            _ = advanceToNextIndex(respectsRepeatOne: false)
        }
        castingSession.activeURI = preloaded.uri
        castingSession.activeMediaToken = preloaded.mediaToken
        castingSession.activeArtworkToken = preloaded.artworkToken
        castingSession.activeUsesLocalServer = preloaded.usesLocalServer
        castingSession.cueStartOffset = preloaded.song.cueStartTime ?? 0
        castingSession.cueEndTime = preloaded.song.cueEndTime
        castingSession.clearPreloadedNext()
        DLNAMediaServer.shared.setPinnedTokens(castingSession.pinnedMediaTokens)

        let outgoingDuration = duration
        let incomingSongDuration = preloaded.song.duration.sanitizedDuration
        let relativeTime = max(0, reportedTime - castingSession.cueStartOffset)
        let looksLikeOutgoingTail = (outgoingDuration > 0 && abs(reportedDuration - outgoingDuration) < 0.5 && relativeTime >= outgoingDuration - 2)
            || (incomingSongDuration > 0 && relativeTime >= incomingSongDuration)
        currentSong = preloaded.song
        currentTime = looksLikeOutgoingTail ? 0 : relativeTime
        duration = incomingSongDuration > 0
            ? incomingSongDuration
            : (looksLikeOutgoingTail ? 0 : max(0, reportedDuration))
        castingObservedRendererPlayback = true
        beginAutomaticAdvanceTransport(itemID: preloaded.song.id, reason: "cast-gapless-next")
        syncCastingRuntimeKeepAlive()
        updateNowPlayingInfo()
        updatePlaybackState()
        plog("📡 Cast: gapless advanced → '\(preloaded.song.title)'")
        scheduleCastingNextTrackPreload(
            currentSong: preloaded.song,
            controller: controller,
            generation: generation
        )
    }

    /// 为 DLNA 渲染器解析源码直通地址（含 DSD64–DSD512）：
    /// 1. 本机/已缓存原文件（含 SACD ISO 拆出的 `.dff`）→ 经 `DLNAMediaServer` 256 KB 双缓冲分发；
    /// 2. 局域网无鉴权明文 HTTP 源（UPnP / LAN NAS）→ 渲染器直拉，零中转；
    /// 3. SMB / NFS / WebDAV / 网盘 / HTTPS / 需鉴权源 → 经 `DLNAMediaServer` 实时 Range 代理（免整首落盘）。
    func resolveCastMedia(for song: Song, renderer: RemoteRenderer) async throws -> CastResolvedMedia {
        let sinks = renderer.sinkProtocolInfo
        var artworkURI: String?
        var artworkToken: String?
        if let coverData = await MetadataAssetStore.shared.cachedCoverData(forSongID: song.id), !coverData.isEmpty {
            let img = DLNAMediaMIME.imageMIMEType(for: coverData)
            if let reg = try? DLNAMediaServer.shared.registerMemoryData(
                coverData, suggestedName: "cover.\(img.ext)", mimeType: img.mime
            ) {
                artworkURI = reg.url.absoluteString
                artworkToken = reg.token
            }
        }

        func makeLocalMedia(url: URL) throws -> CastResolvedMedia {
            let ext = DLNAMediaMIME.resourceExtension(for: url, sourcePath: song.filePath, fileFormat: song.fileFormat)
            let mime = DLNAMediaMIME.negotiatedMIMEType(forExtension: ext, sinkProtocolInfo: sinks)
            let name = (song.title.isEmpty ? "track" : song.title) + "." + (ext.isEmpty ? "bin" : ext)
            let reg = try DLNAMediaServer.shared.registerFile(localURL: url, suggestedName: name, mimeType: mime)
            let diskSize = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber
            let meta = DLNACastTrackMetadata.from(
                song: song, uri: reg.url.absoluteString, fileExtension: ext,
                sinkProtocolInfo: sinks, actualFileSize: diskSize?.int64Value, artworkURI: artworkURI
            )
            return CastResolvedMedia(metadata: meta, mediaToken: reg.token, artworkToken: artworkToken, usesLocalServer: true)
        }

        func makeDirectMedia(url: URL) -> CastResolvedMedia {
            let ext = DLNAMediaMIME.resourceExtension(
                for: url, isTranscoded: SourceManager.isTranscodedStreamURL(url),
                sourcePath: song.filePath, fileFormat: song.fileFormat
            )
            let meta = DLNACastTrackMetadata.from(
                song: song, uri: url.absoluteString, fileExtension: ext,
                sinkProtocolInfo: sinks, artworkURI: artworkURI
            )
            return CastResolvedMedia(metadata: meta, mediaToken: nil, artworkToken: artworkToken, usesLocalServer: false)
        }

        if let manager = sourceManager,
           !song.isDiscImageTrack,
           let source = AppServices.shared.sourcesStore.source(id: song.sourceID),
           source.type != .local,
           song.sourceID != "dlna",
           !PodcastPlaybackSong.isEpisode(song) {
            if let cached = manager.cachedURL(for: song) {
                return try makeLocalMedia(url: cached)
            }
            let conn = manager.connector(for: source)
            try await conn.connect()
            let directCandidate = try? await conn.streamingURL(for: song.filePath)
            let isTranscoded = directCandidate.map { SourceManager.isTranscodedStreamURL($0) } ?? false
            let route = DLNACastDeliveryPolicy.route(
                directHTTPURL: directCandidate,
                isTranscoded: isTranscoded,
                usesAlternateTLSIdentity: source.alternateTLSValidationHostname != nil,
                supportsRangeStreaming: source.supportsRangeStreaming,
                fileSize: song.fileSize,
                isDiscImageTrack: song.isDiscImageTrack,
                isStreamDescriptor: song.isStreamDescriptor,
                requiresCustomHeaders: Self.castNeedsCustomHeaders(sourceID: source.id, url: directCandidate)
            )
            switch route {
            case .directHTTP(let directURL):
                return makeDirectMedia(url: directURL)
            case .proxyRangeStream:
                let ext = DLNAMediaMIME.resourceExtension(for: nil, sourcePath: song.filePath, fileFormat: song.fileFormat)
                let mime = DLNAMediaMIME.negotiatedMIMEType(forExtension: ext, sinkProtocolInfo: sinks)
                let name = (song.title.isEmpty ? "track" : song.title) + "." + (ext.isEmpty ? "bin" : ext)
                let remotePath = song.filePath
                let reg = try DLNAMediaServer.shared.registerRemoteStream(
                    size: song.fileSize, suggestedName: name, mimeType: mime
                ) { offset, length in
                    try await conn.fetchRange(path: remotePath, offset: offset, length: length)
                }
                let meta = DLNACastTrackMetadata.from(
                    song: song, uri: reg.url.absoluteString, fileExtension: ext,
                    sinkProtocolInfo: sinks, actualFileSize: song.fileSize, artworkURI: artworkURI
                )
                return CastResolvedMedia(metadata: meta, mediaToken: reg.token, artworkToken: artworkToken, usesLocalServer: true)
            case .fallbackResolvedURL:
                break
            case .unavailableWithoutProxy:
                throw Self.castCannotUseCustomHeadersError(title: song.title)
            }
        }

        let url = try await resolvedURL(for: song, transcodePlanOverride: .original)
        if url.isFileURL {
            if await UbiquitousPlaybackFile.needsDownload(url) {
                try await UbiquitousPlaybackFile.download(
                    url,
                    isOffline: { @MainActor in
                        NetworkMonitor.shared.hasDeterminedPath && !NetworkMonitor.shared.isReachable
                    },
                    isCurrent: { !Task.isCancelled }
                )
            }
            return try makeLocalMedia(url: url)
        }
        if url.scheme == "http" || url.scheme == "https" {
            if Self.castNeedsCustomHeaders(sourceID: song.sourceID, url: url) {
                throw Self.castCannotUseCustomHeadersError(title: song.title)
            }
            return makeDirectMedia(url: url)
        }
        throw NSError(
            domain: "Primuse.DLNA", code: -10,
            userInfo: [NSLocalizedDescriptionKey: "Source \"\(song.title)\" cannot be streamed to DLNA (scheme=\(url.scheme ?? "?"))"]
        )
    }
}
