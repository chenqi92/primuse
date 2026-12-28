import AVFoundation
import Combine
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

@MainActor
private enum NowPlayingTimelineRegistry {
    static var states: [ObjectIdentifier: NowPlayingTrackTimelineState] = [:]
}

extension AudioPlayerService {
    /// 有声书在锁屏、CarPlay 上写的两行:书名和正在听的章节,和播放页同一份名字(`spokenWordNames`)。
    var audiobookNowPlayingPresentation: NowPlayingLyricsMetadataPresentation? {
        guard currentItemIsAudiobook, let names = spokenWordNames else { return nil }
        return NowPlayingLyricsMetadataPresentation(
            title: names.title, artist: names.secondLine ?? "", lyricLineID: nil
        )
    }

    private var systemNowPlayingAlbumTitle: String {
        if isLiveRadio { return currentRadioStation?.name ?? "" }
        // 车机把歌手和专辑写在一行:播客的节目名已经在歌手那一格,这里写主持人。
        return spokenWordNames?.albumLine ?? currentSong?.albumTitle ?? ""
    }

    func observeNowPlayingArtworkCache() {
        // 锁屏补图跟随播放器生命周期，不能依赖 SwiftUI 场景仍在接收更新。
        nowPlayingArtworkCacheObservation = NotificationCenter.default
            .publisher(for: .primuseArtworkDidCache)
            .compactMap { $0.object as? String }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] songID in
                MainActor.assumeIsolated {
                    self?.retryNowPlayingArtwork(afterCachingSongID: songID)
                }
            }
    }

    func bumpCoverRevision() {
        coverRevision &+= 1
    }

    /// 标识一份 nowPlayingInfo 快照里"除歌词行与进度之外"的全部内容。只有
    /// 这些值都没变时, 歌词行推进才可以复用上一份字典和同一个封面对象。
    struct NowPlayingInfoSnapshotKey: Equatable {
        let songID: String
        let itemIdentity: CarTitleLyricsPresentationPolicy.ItemIdentity?
        let artworkRevision: Int
        let albumTitle: String
        let duration: TimeInterval
        let isLiveStream: Bool
        let isMusicVideo: Bool
        let queueCount: Int
        let queueIndex: Int
        let chapterCount: Int
        let chapterIndex: Int?
    }

    func updateNowPlayingInfo(
        artwork: MPMediaItemArtwork? = nil,
        artworkSongID: String? = nil,
        lyricsLineOnly: Bool = false
    ) {
        let signpost = PrimuseSignposts.hitch.beginInterval("player.nowPlayingPublish")
        defer { PrimuseSignposts.hitch.endInterval("player.nowPlayingPublish", signpost) }
        applyLaunchPositionPreferenceIfRestoring()
        #if os(iOS)
        publishLyricsActivityProbe()
        #endif
        let (projection, actualPlaybackIsActive) = currentNowPlayingProjection()
        lastPublishedPlaybackWasActive = actualPlaybackIsActive
        synchronizeRemoteCommandAvailability(projection)

        guard let song = currentSong else {
            clearNowPlayingInfo()
            return
        }
        defer {
            synchronizeSystemPlaybackState(projection.playbackRate > 0 ? .playing : .paused)
        }

        #if os(iOS)
        let playbackTime = systemLyricsPlaybackTime()
        #else
        let playbackTime = currentTime
        #endif
        let timeline = resolveNowPlayingTimeline(for: song, playbackTime: playbackTime)
        let publishedDuration = timeline.duration
        let elapsedTime = timeline.elapsed
        #if os(iOS)
        let lyricsPresentation = lockScreenLyricsPresentation(at: elapsedTime)
        #endif

        #if os(iOS)
        // 歌词行推进只改标题/副标题与进度。复用上一份快照与其中同一个
        // MPMediaItemArtwork 实例, MediaRemote 就不必在主线程上重新序列化
        // 768 px 位图; 快照身份不一致时照常走下面的完整重建。
        if lyricsLineOnly,
           artwork == nil,
           let cachedKey = cachedNowPlayingInfoKey,
           cachedKey == currentNowPlayingInfoSnapshotKey(publishedDuration: publishedDuration),
           var info = cachedNowPlayingInfo {
            info[MPMediaItemPropertyTitle] = lyricsPresentation.title
            info[MPMediaItemPropertyArtist] = lyricsPresentation.artist
            info[MPNowPlayingInfoPropertyPlaybackRate] = projection.playbackRate
            if !isLiveRadio { setPlaybackPosition(&info, elapsed: elapsedTime, duration: publishedDuration) }
            mediaRemote.nowPlayingInfo = info
            logCarPlayNowPlayingSnapshot(info, event: "publish.lyrics")
            cachedNowPlayingInfo = info
            lastPublishedLockScreenLyricsPresentation = lyricsPresentation
            noteLockScreenLyricsPublished()
            return
        }
        #endif

        // Build a fresh snapshot; artwork is carried forward only when its
        // ownership still matches the current song.
        var info = [String: Any]()
        let names = spokenWordNames
        spokenWordNamesCache.published = names
        var publishedTitle = names?.title ?? currentSong?.title ?? ""
        var publishedArtist = names?.secondLine ?? displayedArtistName(for: currentSong) ?? ""
        #if os(iOS)
        publishedTitle = lyricsPresentation.title
        publishedArtist = lyricsPresentation.artist
        lastPublishedLockScreenLyricsPresentation = lyricsPresentation
        #endif
        info[MPMediaItemPropertyTitle] = publishedTitle
        info[MPMediaItemPropertyArtist] = publishedArtist
        info[MPNowPlayingInfoPropertyExternalContentIdentifier] = nowPlayingItemIdentity?.externalContentIdentifier
        #if os(iOS)
        info[MPMediaItemPropertyPersistentID] = nowPlayingItemIdentity.map { NSNumber(value: $0.persistentID) }
        #endif
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = 1.0
        info[MPNowPlayingInfoPropertyPlaybackRate] = projection.playbackRate
        info[MPNowPlayingInfoPropertyMediaType] = isMusicVideoPlaybackActive
            ? MPNowPlayingInfoMediaType.video.rawValue
            : MPNowPlayingInfoMediaType.audio.rawValue
        if isLiveRadio {
            info[MPMediaItemPropertyAlbumTitle] = currentRadioStation?.name ?? ""
            info[MPNowPlayingInfoPropertyIsLiveStream] = true
        } else {
            info[MPMediaItemPropertyAlbumTitle] = systemNowPlayingAlbumTitle
            info[MPMediaItemPropertyPlaybackDuration] = publishedDuration
            setPlaybackPosition(&info, elapsed: elapsedTime, duration: publishedDuration)
        }
        if !isLiveRadio, queueEntries.indices.contains(currentIndex) {
            info[MPNowPlayingInfoPropertyPlaybackQueueCount] = queueEntries.count
            info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = currentIndex
        }
        if !isLiveRadio, !spokenWordChapters.isEmpty {
            info[MPNowPlayingInfoPropertyChapterCount] = spokenWordChapters.count
            if let chapterIndex = currentChapterIndex, spokenWordChapters.indices.contains(chapterIndex) {
                info[MPNowPlayingInfoPropertyChapterNumber] = chapterIndex
            }
        }

        // Publish asynchronously resolved artwork together with the complete
        // current-track snapshot. Ordinary progress/state refreshes may reuse
        // it only while it still belongs to this same song.
        if let artwork,
           artworkSongID == currentSong?.id {
            info[MPMediaItemPropertyArtwork] = artwork
        } else if NowPlayingArtworkPublicationPolicy.shouldReuseArtwork(
            ownedBy: publishedArtworkSongID,
            for: currentSong?.id
        ), let existingArtwork = cachedNowPlayingArtwork ?? (mediaRemote.nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork) {
            info[MPMediaItemPropertyArtwork] = existingArtwork
        } else if let songID = currentSong?.id,
                  let cachedArtwork = nowPlayingArtworkCache.object(forKey: Self.systemArtworkCacheKey(for: currentSong) as NSString) {
            // 切歌后的第一份快照必须已带新歌封面: 蓝牙 AVRCP 车机只在这
            // 一刻采样封面, 之后同曲目的补发不会被重新拉取。
            info[MPMediaItemPropertyArtwork] = cachedArtwork
            publishedArtworkSongID = songID
        }
        // 记住这份完整快照与它携带的封面对象: 下一次歌词行推进直接在它上面
        // 改两个字符串和进度, 不再重建字典, 也不再换封面。
        let publishedArtwork = info[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork
        if publishedArtwork !== cachedNowPlayingArtwork {
            cachedNowPlayingArtwork = publishedArtwork
            nowPlayingArtworkRevision &+= 1
        }
        lockScreenMotionArtworkPublisher.decorate(&info, song: song, player: self)
        mediaRemote.nowPlayingInfo = info
        logCarPlayNowPlayingSnapshot(info, event: "publish.full")
        logNowPlayingPublishIfNeeded(info, songID: song.id, songTitle: names?.title ?? song.title)
        cachedNowPlayingInfo = info
        cachedNowPlayingInfoKey = currentNowPlayingInfoSnapshotKey(publishedDuration: publishedDuration)
        #if os(iOS)
        noteLockScreenLyricsPublished()
        #endif
    }

    private func resolveNowPlayingTimeline(
        for song: Song,
        playbackTime: TimeInterval
    ) -> NowPlayingTimelineResolution {
        if isLiveRadio {
            return NowPlayingTimelineResolution(
                duration: 0,
                elapsed: 0,
                discardedStaleDuration: false,
                discardedStaleElapsed: false
            )
        }
        let songMetadataDuration: TimeInterval
        if song.appliedPlaybackRange != nil || medleySongIDs.contains(song.id) {
            songMetadataDuration = song.duration.sanitizedDuration
        } else {
            songMetadataDuration = AudioDurationPolicy.playbackHandoffDuration(
                snapshot: song.duration,
                latestLibrary: library?.song(id: song.id)?.duration
            ).sanitizedDuration
        }
        let hasPendingSeekForSong = (playID != nil && pendingLocalSeek?.playID == playID)
            || pendingSystemAudioSeek?.songID == song.id
            || pendingAppleMusicRestoredPosition?.songID == song.id
        let preservesInitialPosition = isRestoringPlaybackSession
            || needsPlaybackRecovery
            || currentItemIsSpokenWord
            || hasPendingSeekForSong
        let key = ObjectIdentifier(self)
        var state = NowPlayingTimelineRegistry.states[key] ?? NowPlayingTrackTimelineState()
        let resolution = state.resolve(
            songID: song.id,
            songDuration: songMetadataDuration,
            playerDuration: duration,
            playbackTime: playbackTime,
            openingTime: song.appliedPlaybackRange?.start ?? 0,
            preservesInitialPosition: preservesInitialPosition
        )
        if resolution.discardedStaleDuration {
            duration = resolution.duration
            state.notePlayerDurationSanitized()
        }
        NowPlayingTimelineRegistry.states[key] = state
        return resolution
    }

    private func setPlaybackPosition(_ info: inout [String: Any], elapsed: TimeInterval, duration: TimeInterval) {
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        // 方向盘直接控制 MusicKit 时，车机可能保留旧的推算时钟。同步提供实际播放比例。
        if isCarPlayConnected, isAppleMusicMode, !isCastingMode, duration.isFinite, duration > 0, elapsed.isFinite {
            info[MPNowPlayingInfoPropertyPlaybackProgress] = Float(min(1, max(0, elapsed / duration)))
        } else {
            info.removeValue(forKey: MPNowPlayingInfoPropertyPlaybackProgress)
        }
    }

    struct CarPlayMusicClock {
        let requestID: UUID
        let entryID: UUID?
        let songID: String
        let elapsed: TimeInterval
        let uptime: TimeInterval
        let playing: Bool
        let waitingForProgress: Bool
    }

    /// MusicKit 可直接处理车机指令，原生会话切换后车机未必继续按速率推算。
    /// 复用已有的播放采样，同曲连续播放时每秒至多校准一次，不重建封面和命令。
    func synchronizeCarPlayMusicClock(
        requestID: UUID, entryID: UUID?, snapshotPublished: Bool,
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        guard activeAppleMusicRequestID == requestID else { return }
        guard isCarPlayConnected, isAppleMusicMode, !isCastingMode, !isLoading,
              let songID = currentSong?.id, currentTime.isFinite, currentTime >= 0 else {
            carPlayMusicClock = nil
            return
        }
        let previous = carPlayMusicClock
        let transition = previous?.requestID != requestID || previous?.entryID != entryID
            || previous?.songID != songID || previous?.playing != isPlaying
        if let previous, !transition {
            let delta = currentTime - previous.elapsed
            let expected = previous.playing ? uptime - previous.uptime : 0
            let started = previous.waitingForProgress && delta > 0.05
            let seek = abs(delta - expected) > (isPlaying ? 1.5 : 0.25)
            guard started || seek || (isPlaying && expected >= 1 && delta > 0.05) else { return }
        }
        carPlayMusicClock = CarPlayMusicClock(
            requestID: requestID, entryID: entryID, songID: songID, elapsed: currentTime,
            uptime: uptime, playing: isPlaying, waitingForProgress: transition && isPlaying
        )
        guard !snapshotPublished else { return }
        if !transition, let key = cachedNowPlayingInfoKey,
           key == currentNowPlayingInfoSnapshotKey(), var info = cachedNowPlayingInfo {
            setPlaybackPosition(&info, elapsed: currentTime, duration: key.duration)
            info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
            mediaRemote.nowPlayingInfo = info
            cachedNowPlayingInfo = info
            logCarPlayNowPlayingSnapshot(info, event: "publish.musicClock")
        } else {
            updateNowPlayingInfo()
        }
    }

    private func synchronizeSystemPlaybackState(_ state: MPNowPlayingPlaybackState) {
        #if os(iOS) && targetEnvironment(simulator)
        guard #available(iOS 27, *) else { return }
        let mixesWithOthers = AVAudioSession.sharedInstance().categoryOptions.contains(.mixWithOthers)
        let desired: MPNowPlayingPlaybackState = mixesWithOthers ? .stopped : state
        if mediaRemote.playbackState != desired { mediaRemote.playbackState = desired }
        #elseif os(macOS)
        if mediaRemote.playbackState != state { mediaRemote.playbackState = state }
        #endif
    }

    private func currentNowPlayingInfoSnapshotKey(publishedDuration: TimeInterval? = nil) -> NowPlayingInfoSnapshotKey? {
        guard let songID = currentSong?.id else { return nil }
        let hasQueuePosition = !isLiveRadio && queueEntries.indices.contains(currentIndex)
        let chapterCount = isLiveRadio ? 0 : spokenWordChapters.count
        let chapterIndex = (!isLiveRadio && currentChapterIndex.map { spokenWordChapters.indices.contains($0) } == true)
            ? currentChapterIndex
            : nil
        return NowPlayingInfoSnapshotKey(
            songID: songID,
            itemIdentity: nowPlayingItemIdentity,
            artworkRevision: nowPlayingArtworkRevision,
            albumTitle: systemNowPlayingAlbumTitle,
            duration: publishedDuration ?? duration,
            isLiveStream: isLiveRadio,
            isMusicVideo: isMusicVideoPlaybackActive,
            queueCount: hasQueuePosition ? queueEntries.count : 0,
            queueIndex: hasQueuePosition ? currentIndex : -1,
            chapterCount: chapterCount,
            chapterIndex: chapterIndex
        )
    }

    /// 丢弃增量发布用的快照缓存。任何绕过 `updateNowPlayingInfo` 改动系统
    /// 快照的地方都必须调用它, 下一次发布会重新构建完整字典。
    private func invalidateCachedNowPlayingInfo() {
        cachedNowPlayingInfo = nil
        cachedNowPlayingInfoKey = nil
        cachedNowPlayingArtwork = nil
        nowPlayingArtworkRevision &+= 1
    }

    #if os(iOS)
    /// 任何一次完整或增量发布都重置歌词限流窗口, 并清掉待补发标记。
    private func noteLockScreenLyricsPublished() {
        lastLockScreenLyricsPublishAt = Date()
        pendingLockScreenLyricsPublish = false
    }
    #endif

    func clearNowPlayingInfo() {
        nowPlayingArtworkLoadTask?.cancel()
        nowPlayingArtworkLoadTask = nil
        nowPlayingArtworkPrefetchTask?.cancel()
        nowPlayingArtworkPrefetchTask = nil
        prefetchingArtworkSongID = nil
        nowPlayingArtworkLoadTokens.removeAll()
        lastArtworkSongID = nil
        publishedArtworkSongID = nil
        NowPlayingTimelineRegistry.states[ObjectIdentifier(self)] = nil
        invalidateCachedNowPlayingInfo()
        lockScreenMotionArtworkPublisher.reset()
        #if os(macOS)
        if mediaRemote.nowPlayingInfo != nil { mediaRemote.nowPlayingInfo = nil }
        #else
        mediaRemote.nowPlayingInfo = nil
        #endif
        logCarPlayNowPlayingSnapshot(nil, event: "publish.clear")
        synchronizeSystemPlaybackState(.stopped)
    }

    /// 远程控制中心各命令的可用性投影。每个属性写入都是一次 MediaRemote
    /// XPC, 而歌词行推进每隔几秒就会走一遍发布路径 —— 先把状态投影出来,
    /// 只有真的变了才写。
    struct RemoteCommandAvailability: Equatable {
        let play: Bool
        let pause: Bool
        let togglePlayPause: Bool
        let changePlaybackPosition: Bool
        let nextTrack: Bool
        let previousTrack: Bool
        let skipForward: Bool
        let skipBackward: Bool
        let skipForwardSeconds: Int
        let skipBackwardSeconds: Int
        let like: Bool
        let likeIsActive: Bool
        let changeShuffleMode: Bool
        let shuffleType: RemoteShuffleType
        let changeRepeatMode: Bool
        let repeatType: RemoteRepeatType
        let changePlaybackRate: Bool
    }

    private func currentNowPlayingProjection() -> (
        projection: NowPlayingPlaybackProjection,
        actualPlaybackIsActive: Bool
    ) {
        let actualPlaybackIsActive = isPlaybackActuallyActive
        // 原生播客流由 AVPlayer 自己变速(`applyPlaybackRate`),照实发布;其余系统播放器
        // 只放 1×,要变速会先退回 PCM 引擎。
        let preferredRate = !isAppleMusicMode && (!isSystemAudioPlaybackActive || systemAudioUsesNativePodcastStream)
            ? Double(requestedPlaybackRate)
            : 1
        let projection = NowPlayingPlaybackProjectionPolicy.projection(
            hasCurrentItem: currentSong != nil,
            isPlaying: actualPlaybackIsActive,
            isLoading: isLoading,
            preferredPlaybackRate: preferredRate
        )
        return (projection, actualPlaybackIsActive)
    }

    func syncRemoteTransportModesIfNeeded() {
        let (projection, _) = currentNowPlayingProjection()
        synchronizeRemoteCommandAvailability(projection)
    }

    typealias TransportActions = (backward: NowPlayingSkipControlsPolicy.Action, forward: NowPlayingSkipControlsPolicy.Action)

    func transportActions(
        for content: NowPlayingSkipControlsPolicy.Content, carPlay: CarPlayLayoutConfiguration?
    ) -> TransportActions {
        #if os(iOS)
        let musicUsesSkip = playbackSettings.musicLockScreenUsesSkip
        #else
        // 手机的锁屏偏好会经 iCloud 同步，Mac 的音乐媒体键始终切歌。
        let musicUsesSkip = false
        #endif
        return NowPlayingSkipControlsPolicy.actions(
            content: content, audiobookUsesChapters: playbackSettings.spokenWordLockScreenUsesChapters,
            musicUsesSkip: musicUsesSkip, backwardSeconds: spokenWordSkipBackwardSeconds,
            forwardSeconds: spokenWordSkipForwardSeconds, carPlay: carPlay
        )
    }

    var remoteTransportActions: TransportActions {
        let content: NowPlayingSkipControlsPolicy.Content
        if isLiveRadio { content = .liveRadio }
        else {
            switch currentListeningSpace {
            case .music: content = .music
            case .spokenWord: content = .audiobook
            case .podcast: content = .podcast
            default: content = .other
            }
        }
        #if os(iOS)
        return transportActions(for: content, carPlay: isCarPlayConnected ? CarPlaySettingsStore.shared.configuration : nil)
        #else
        return transportActions(for: content, carPlay: nil)
        #endif
    }

    private func synchronizeRemoteCommandAvailability(
        _ projection: NowPlayingPlaybackProjection
    ) {
        // 播客单集不在曲库里,喜欢记在播客自己那份。
        let isPodcastEpisode = PodcastPlaybackSong.isEpisode(currentSong)
        // 搜索里点播的 Apple Music 歌按它同步进曲库的那一行算;还没加进资料库时不给喜欢。
        let likeRowID = library.flatMap { library in
            currentSong.flatMap { NowPlayingLibraryActions.libraryRowID(for: $0, library: library) }
        }
        let canLikeCurrentSong = !isLiveRadio && (isPodcastEpisode || likeRowID != nil)
        let likeIsActive = canLikeCurrentSong
            && (currentSong.map {
                isPodcastEpisode
                    ? PodcastStore.shared.isLiked(episodeID: $0.id)
                    : likeRowID.map { library?.isLiked(songID: $0) ?? false } ?? false
            } ?? false)
        #if os(iOS)
        let likeVisible = playbackSettings.lockScreenShowsLike
        #else
        let likeVisible = true
        #endif
        let actions = remoteTransportActions
        let canNavigate = currentSong != nil && (!isLiveRadio || radioStationOrder.count > 1)
        let inSpokenQueue = currentItemIsAudiobook || currentListeningSpace == .podcast
        let availability = RemoteCommandAvailability(
            play: projection.playCommandEnabled,
            pause: projection.pauseCommandEnabled,
            togglePlayPause: currentSong != nil,
            changePlaybackPosition: playbackCapabilities.canSeek,
            nextTrack: canNavigate && actions.forward.skipSeconds == nil
                && (!inSpokenQueue || (actions.forward == .track ? hasNextBookItem : canGoToNextSpokenWordPart)),
            previousTrack: canNavigate && actions.backward.skipSeconds == nil
                && (!inSpokenQueue || actions.backward != .track || hasPreviousBookItem),
            skipForward: actions.forward.skipSeconds != nil,
            skipBackward: actions.backward.skipSeconds != nil,
            skipForwardSeconds: actions.forward.skipSeconds ?? spokenWordSkipForwardSeconds,
            skipBackwardSeconds: actions.backward.skipSeconds ?? spokenWordSkipBackwardSeconds,
            like: NowPlayingSkipControlsPolicy.showsLike(
                canLike: canLikeCurrentSong,
                likeVisible: likeVisible
            ),
            likeIsActive: likeIsActive,
            changeShuffleMode: RemoteCommandTransportPolicy.canChangeShuffleMode(
                hasCurrentItem: currentSong != nil,
                isLiveRadio: isLiveRadio,
                isSpokenWord: currentItemIsSpokenWord
            ),
            shuffleType: RemoteCommandTransportPolicy.remoteShuffleType(shuffleEnabled: shuffleEnabled),
            changeRepeatMode: RemoteCommandTransportPolicy.canChangeRepeatMode(
                hasCurrentItem: currentSong != nil,
                isLiveRadio: isLiveRadio
            ),
            repeatType: RemoteCommandTransportPolicy.remoteRepeatType(for: repeatMode),
            changePlaybackRate: canChangeRemotePlaybackRate
        )
        // 本进程是这些属性的唯一写者, 缓存值因此就是系统当前状态。切歌、
        // 队列变化、喜欢状态变化都会让投影变化并立刻写下去。
        guard availability != lastWrittenRemoteCommandAvailability else { return }
        if availability.skipForwardSeconds != lastWrittenRemoteCommandAvailability?.skipForwardSeconds
            || availability.skipBackwardSeconds != lastWrittenRemoteCommandAvailability?.skipBackwardSeconds {
            mediaRemote.setSkipIntervals(forward: availability.skipForwardSeconds, backward: availability.skipBackwardSeconds)
        }
        lastWrittenRemoteCommandAvailability = availability
        mediaRemote.applyCommandAvailability(availability)
    }

    /// Loads cover art for a track transition or an explicit same-track refresh.
    func updateNowPlayingArtworkIfNeeded(
        forceReload: Bool = false,
        preservingCurrentArtworkWhileLoading: Bool = false
    ) {
        let songID = currentSong?.id
        guard forceReload || songID != lastArtworkSongID else { return }
        if songID != lastArtworkSongID {
            sourceManager?.refreshArtworkForPlayingSong(currentSong)
        }
        // A token prevents stale publication, but it does not stop the old
        // ImageIO work. Cancel both the former current-song load and its
        // speculative prefetch before starting the new track so rapid skips
        // cannot accumulate sustained decode work on SpringBoard's behalf.
        nowPlayingArtworkLoadTask?.cancel()
        nowPlayingArtworkLoadTask = nil
        nowPlayingArtworkPrefetchTask?.cancel()
        nowPlayingArtworkPrefetchTask = nil
        prefetchingArtworkSongID = nil
        nowPlayingArtworkLoadTokens.removeAll()
        lastArtworkSongID = songID

        let shouldClearArtwork = NowPlayingArtworkPublicationPolicy
            .shouldClearArtworkBeforeLoading(
                isSameItemRefresh: preservingCurrentArtworkWhileLoading
            )
        if shouldClearArtwork {
            publishedArtworkSongID = nil
            // 缓存的那份快照还带着上一张封面; 让下一次发布重建完整快照,
            // 否则歌词行的增量发布会把已经撤下的封面又贴回去。
            invalidateCachedNowPlayingInfo()
        }

        // 内存缓存命中: 立即随完整快照发布新歌封面, 不经过"无封面"的
        // 中间态 —— 蓝牙车机只会采样切歌那一刻的快照。
        if let songID,
           let cachedArtwork = nowPlayingArtworkCache.object(forKey: Self.systemArtworkCacheKey(for: currentSong) as NSString) {
            publishedArtworkSongID = songID
            updateNowPlayingInfo(artwork: cachedArtwork, artworkSongID: songID)
            prefetchUpcomingNowPlayingArtwork()
            return
        }

        // A track transition must drop the previous song's image immediately.
        // A same-track refresh does the opposite: keep the current complete
        // snapshot until the replacement has decoded, then publish the new
        // MPMediaItemArtwork in one assignment. Bluetooth AVRCP head units may
        // otherwise sample the temporary nil and ignore the later same-track
        // artwork update.
        if shouldClearArtwork {
            var nowInfo = mediaRemote.nowPlayingInfo ?? [:]
            nowInfo[MPMediaItemPropertyArtwork] = nil
            LockScreenMotionArtworkPublisher.removeEntries(from: &nowInfo)
            mediaRemote.nowPlayingInfo = nowInfo
            logCarPlayNowPlayingSnapshot(nowInfo, event: "publish.artworkRemoval")
            invalidateCachedNowPlayingInfo()
        }

        guard let songID else { return }
        let artworkCacheKey = Self.systemArtworkCacheKey(for: currentSong)
        let loadToken = UUID()
        nowPlayingArtworkLoadTokens[songID] = loadToken
        let coverRef = currentSong?.coverArtFileName
        let capturedSourceID = currentSong?.sourceID
        let capturedFilePath = currentSong?.filePath
        let capturedFileFormat = currentSong?.fileFormat
        let capturedSourceManager = sourceManager

        nowPlayingArtworkLoadTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard self != nil else { return }
            let loadedImage = await Self.loadSystemArtworkImage(
                songID: songID,
                coverRef: coverRef,
                sourceID: capturedSourceID,
                filePath: capturedFilePath,
                fileFormat: capturedFileFormat,
                sourceManager: capturedSourceManager
            )
            guard !Task.isCancelled else { return }

            await MainActor.run { [weak self] in
                guard let self else { return }
                guard self.nowPlayingArtworkLoadTokens[songID] == loadToken else { return }
                self.nowPlayingArtworkLoadTask = nil
                self.nowPlayingArtworkLoadTokens[songID] = nil
                let loadedArtwork = loadedImage.map(Self.makeArtwork(from:))
                if let image = loadedImage, let loadedArtwork {
                    // 歌已切走也照样入缓存: 切回来 / 之后再播到这首时,
                    // 第一份快照就能同步带图。
                    self.nowPlayingArtworkCache.setObject(
                        loadedArtwork,
                        forKey: artworkCacheKey as NSString,
                        cost: Self.nowPlayingArtworkCost(image)
                    )
                }
                guard self.currentSong?.id == songID else { return }
                // NSCache may evict immediately under memory pressure; publish
                // the decoded artwork directly instead of reading it back.
                if let artwork = loadedArtwork ?? self.nowPlayingArtworkCache.object(forKey: artworkCacheKey as NSString) {
                    self.publishedArtworkSongID = songID
                    self.updateNowPlayingInfo(artwork: artwork, artworkSongID: songID)
                } else if shouldClearArtwork {
                    self.publishedArtworkSongID = nil
                    self.updateNowPlayingInfo()
                    // 哪儿都取不到封面:开了「播放时补上缺失的封面」时过几秒在线找一张。
                    if loadedImage == nil, let song = self.currentSong { PlaybackArtworkAutoFill.noteMissingArtwork(for: song) }
                } else {
                    // Reload failure is not permission to discard the artwork
                    // already published for this same item.
                    self.updateNowPlayingInfo()
                }
                self.prefetchUpcomingNowPlayingArtwork()
            }
        }
    }

    /// 预载队列下一首的封面进内存缓存。前进到该曲目时, 切歌后的第一份
    /// 系统快照就能同步带上封面(蓝牙车机唯一的采样时机)。shuffle 的
    /// 下一首由 nextSongInQueue 与真实前进路径保持一致。
    private func prefetchUpcomingNowPlayingArtwork() {
        guard !isLiveRadio, !isCastingMode else { return }
        guard let next = nextSongInQueue(),
              !next.id.isEmpty,
              next.id != currentSong?.id else { return }
        let artworkCacheKey = Self.systemArtworkCacheKey(for: next)
        if let cached = nowPlayingArtworkCache.object(forKey: artworkCacheKey as NSString) {
            // 锁屏全屏的那份也提前备好: 切歌时和这张方块封面同一份快照发出去, 不会先方后满。
            lockScreenMotionArtworkPublisher.prefetch(song: next, artwork: cached, player: self)
            return
        }
        guard prefetchingArtworkSongID != next.id else { return }
        prefetchingArtworkSongID = next.id

        let songID = next.id
        let coverRef = next.coverArtFileName
        let sourceID = next.sourceID
        let filePath = next.filePath
        let fileFormat = next.fileFormat
        let capturedSourceManager = sourceManager
        nowPlayingArtworkPrefetchTask = Task.detached(priority: .utility) { [weak self] in
            guard self != nil else { return }
            let image = await Self.loadSystemArtworkImage(
                songID: songID,
                coverRef: coverRef,
                sourceID: sourceID,
                filePath: filePath,
                fileFormat: fileFormat,
                sourceManager: capturedSourceManager
            )
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.prefetchingArtworkSongID == songID {
                    self.prefetchingArtworkSongID = nil
                    self.nowPlayingArtworkPrefetchTask = nil
                }
                var artwork: MPMediaItemArtwork?
                if let image {
                    let made = Self.makeArtwork(from: image)
                    self.nowPlayingArtworkCache.setObject(
                        made,
                        forKey: artworkCacheKey as NSString,
                        cost: Self.nowPlayingArtworkCost(image)
                    )
                    artwork = made
                }
                // 还是下一首时才备锁屏那份(没有封面时动态素材照样能备)。
                if self.nextSongInQueue()?.id == next.id {
                    self.lockScreenMotionArtworkPublisher.prefetch(song: next, artwork: artwork, player: self)
                }
            }
        }
    }

    nonisolated private static func systemArtworkCacheKey(for song: Song?) -> String {
        "\(song?.id ?? "")|\(song?.coverArtFileName ?? "")|\(MetadataAssetStore.shared.artworkFreshnessToken(sourceID: song?.sourceID, reference: song?.coverArtFileName))"
    }

    /// Tier 1-4 逐级解析系统封面。命中网络/内嵌数据时把原图写入磁盘缓存,
    /// 返回值统一走降采样解码。detached 上下文执行。
    nonisolated private static func loadSystemArtworkImage(
        songID: String,
        coverRef: String?,
        sourceID: String?,
        filePath: String?,
        fileFormat: AudioFormat?,
        sourceManager: SourceManager?
    ) async -> PlatformImage? {
        guard !Task.isCancelled else { return nil }

        // Apple Music 的本地选图和 MusicKit 专用引用共用同一解析顺序，
        // 让锁屏与播放页显示同一张封面。
        if sourceID == AppleMusicLibraryIdentity.sourceID, let filePath, !filePath.isEmpty {
            let song = Song(
                id: songID,
                title: "",
                fileFormat: fileFormat ?? .aac,
                filePath: filePath,
                sourceID: AppleMusicLibraryIdentity.sourceID,
                coverArtFileName: coverRef
            )
            return await AppleMusicSongArtwork.image(for: song, pixelSize: 768, mirrorsIntoSongCache: false)
        }

        if let sourceManager {
            // 本地封面补读、同名替换不会改变引用。让下层解码缓存跟随实际内容，
            // 否则清掉系统封面缓存后仍会取回替换前的图片。
            let contentID = MetadataAssetStore.shared.displayCoverIdentity(
                songID: songID, reference: coverRef, sourceID: sourceID
            ) ?? ""
            return await CachedArtworkView.resolveImage(
                coverRef: coverRef, songID: songID, size: 256,
                sourceID: sourceID, filePath: filePath, fileFormat: fileFormat,
                sourceManager: sourceManager, cacheDiscriminator: contentID
            )
        }
        guard let data = MetadataAssetStore.shared.displayCoverData(songID: songID, reference: coverRef, sourceID: sourceID) else { return nil }
        return decodeArtworkImage(from: data)
    }

    /// 从原始图片数据解码封面, 统一降采样到 ≤768px 并强制立即解码。
    /// 锁屏/车机的显示尺寸远小于原图; 蓝牙 AVRCP 封面走 OBEX 慢速通道,
    /// 超大位图会显著拖慢传输甚至失败, 懒解码则会把解码开销转嫁给
    /// MPMediaItemArtwork 的系统回调队列。
    nonisolated private static func decodeArtworkImage(from data: Data) -> PlatformImage? {
        guard !Task.isCancelled, data.count <= 16 * 1_024 * 1_024 else { return nil }
        // ImageIO 没有 SVG 解码器(电台台标常见), 播放页能画出来的矢量图这里也要能画。
        if SVGImageSupport.looksLikeSVG(data) {
            return SVGArtworkRasterizer.makeCGImage(from: data, maximumPixelSize: 768)
                .map(PlatformImage.fromCGImage)
        }
        guard ArtworkImageCompatibility.isCompleteImage(data),
              !ArtworkImageCompatibility.hasRedundantJPEGSampling(data) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 768,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, [
                kCGImageSourceShouldCache: false,
              ] as CFDictionary),
              let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        #if os(iOS)
        return UIImage(cgImage: cgImage)
        #else
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        #endif
    }

    /// Force-refreshes Now Playing artwork after an in-place cover replacement.
    /// The old published image remains visible until the new image is ready.
    func forceRefreshNowPlayingArtwork() {
        if let songID = currentSong?.id {
            nowPlayingArtworkCache.removeObject(forKey: Self.systemArtworkCacheKey(for: currentSong) as NSString)
        }
        bumpCoverRevision()
        updateNowPlayingArtworkIfNeeded(
            forceReload: true,
            preservingCurrentArtworkWhileLoading: true
        )
        // 小组件的封面按封面内容去重,重发一次就换成新图(不然要等到下一次切歌、暂停)。
        updatePlaybackState()
    }

    /// Artwork extraction can finish after playback has already attempted its
    /// initial lookup. Apple Music stores imported art under a separate key.
    func retryNowPlayingArtwork(afterCachingSongID cacheKey: String) {
        guard let currentSong,
              cacheKey == currentSong.id || (currentSong.sourceID == AppleMusicLibraryIdentity.sourceID
                  && cacheKey == AppleMusicLibraryService.importedArtworkCacheKey(songID: currentSong.id))
        else { return }
        nowPlayingArtworkCache.removeObject(forKey: Self.systemArtworkCacheKey(for: currentSong) as NSString)
        lastWidgetCoverKey = nil
        updateNowPlayingArtworkIfNeeded(
            forceReload: true,
            preservingCurrentArtworkWhileLoading: true
        )
        updatePlaybackState()
    }

    /// 退到后台、内存告警时调用: 系统封面缓存里只留当前这首(锁屏、车机还在显示它),
    /// 预取的下一首和之前几首的位图放掉, 再用到时照原来的路径加载。
    func trimNowPlayingArtworkCacheToCurrentItem() {
        let key = Self.systemArtworkCacheKey(for: currentSong) as NSString
        let current = currentSong == nil ? nil : nowPlayingArtworkCache.object(forKey: key)
        nowPlayingArtworkCache.removeAllObjects()
        guard let current else { return }
        let size = current.bounds.size
        nowPlayingArtworkCache.setObject(current, forKey: key, cost: max(0, Int(size.width * size.height * 4)))
    }

    /// 退到后台时调用(不论在不在放歌): 系统封面缓存里只留当前这首(锁屏、控制中心、车机
    /// 正在显示)和已经预取好的下一首(蓝牙车机只在切歌那一刻同步取一次封面), 之前几首的位图放掉。
    func trimNowPlayingArtworkCacheForBackground() {
        var songs: [Song] = []
        if let currentSong { songs.append(currentSong) }
        if !isLiveRadio, !isCastingMode, let next = nextSongInQueue(), next.id != currentSong?.id {
            songs.append(next)
        }
        let kept = songs.compactMap { song -> (key: NSString, artwork: MPMediaItemArtwork)? in
            let key = Self.systemArtworkCacheKey(for: song) as NSString
            return nowPlayingArtworkCache.object(forKey: key).map { (key, $0) }
        }
        nowPlayingArtworkCache.removeAllObjects()
        for entry in kept {
            let size = entry.artwork.bounds.size
            nowPlayingArtworkCache.setObject(entry.artwork, forKey: entry.key, cost: max(0, Int(size.width * size.height * 4)))
        }
    }

    func updateNowPlayingArtwork(_ image: PlatformImage) {
        guard let songID = currentSong?.id else { return }
        lastArtworkSongID = songID
        publishedArtworkSongID = songID
        let artwork = Self.makeArtwork(from: image)
        nowPlayingArtworkCache.setObject(
            artwork,
            forKey: Self.systemArtworkCacheKey(for: currentSong) as NSString,
            cost: Self.nowPlayingArtworkCost(image)
        )
        updateNowPlayingInfo(
            artwork: artwork,
            artworkSongID: songID
        )
    }

    /// Creates MPMediaItemArtwork with a non-isolated requestHandler closure.
    /// Must be nonisolated so the closure doesn't inherit @MainActor isolation —
    /// MediaPlayer calls the handler on a background dispatch queue.
    nonisolated private static func makeArtwork(from image: PlatformImage) -> MPMediaItemArtwork {
        let safeImage = image
        return MPMediaItemArtwork(boundsSize: image.size) { _ in safeImage }
    }

    nonisolated private static func nowPlayingArtworkCost(_ image: PlatformImage) -> Int {
        #if os(iOS)
        if let cgImage = image.cgImage {
            return cgImage.bytesPerRow * cgImage.height
        }
        let pixelWidth = image.size.width * image.scale
        let pixelHeight = image.size.height * image.scale
        return max(0, Int(pixelWidth * pixelHeight * 4))
        #else
        return max(0, Int(image.size.width * image.size.height * 4))
        #endif
    }
}

extension AudioPlayerService {
    /// 记录提交给 MediaPlayer 的本地快照；不代表 CarPlay 已完成显示。
    func logCarPlayNowPlayingSnapshot(_ info: [String: Any]?, event: String) {
        #if os(iOS)
        guard FileLogger.isDiagnosticModeActive,
              let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? CPTemplateApplicationScene }).first else { return }
        let controller = scene.interfaceController
        let top = controller.topTemplate
        let template = top.map { String(describing: type(of: $0)) } ?? "nil"
        let foreground = scene.activationState == .foregroundActive
        let fullScreen = top is CPNowPlayingTemplate
        let elapsed = (info?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? NSNumber)?.doubleValue ?? -1
        let rate = (info?[MPNowPlayingInfoPropertyPlaybackRate] as? NSNumber)?.doubleValue ?? -1
        let publishedDuration = (info?[MPMediaItemPropertyPlaybackDuration] as? NSNumber)?.doubleValue ?? -1
        let itemID = info?[MPNowPlayingInfoPropertyExternalContentIdentifier] as? String ?? "nil"
        let titleHash = (info?[MPMediaItemPropertyTitle] as? String).map { String(StableFNV1a64.hash($0)) } ?? "nil"
        let persistentID = (info?[MPMediaItemPropertyPersistentID] as? NSNumber)?.stringValue ?? "nil"
        pdiag(
            "CarPlay NowPlaying event=\(event) uptime=\(String(format: "%.3f", ProcessInfo.processInfo.systemUptime)) "
                + "template=\(template) foreground=\(foreground) fullScreen=\(fullScreen) "
                + "presented=\(controller.presentedTemplate != nil) songID=\(currentSong?.id ?? "nil") "
                + "publishedSongID=\(itemID) persistentID=\(persistentID) titleHash=\(titleHash) "
                + "current=\(String(format: "%.3f", currentTime)) elapsed=\(String(format: "%.3f", elapsed)) "
                + "duration=\(publishedDuration) rate=\(rate) playing=\(isPlaying) "
                + "active=\(isPlaybackActuallyActive) loading=\(isLoading) remoteBuffering=\(isRemotePlaybackBuffering) "
                + "artwork=\(info?[MPMediaItemPropertyArtwork] != nil)"
        )
        #endif
    }

    /// 诊断:整份「正在播放」快照换了歌或隔了一分钟才记一行(锁屏歌词的逐行增量不记)。
    /// 锁屏、控制中心、灵动岛不见了的时候,对得上当时发出去的是什么。
    func logNowPlayingPublishIfNeeded(_ info: [String: Any], songID: String, songTitle: String) {
        let now = ProcessInfo.processInfo.systemUptime
        guard songID != lastLoggedNowPlayingSongID || now - lastNowPlayingLogUptime >= 60 else { return }
        lastLoggedNowPlayingSongID = songID
        lastNowPlayingLogUptime = now
        let rate = info[MPNowPlayingInfoPropertyPlaybackRate] as? Double ?? -1
        let elapsed = info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double ?? -1
        let duration = info[MPMediaItemPropertyPlaybackDuration] as? Double ?? -1
        let hasArtwork = info[MPMediaItemPropertyArtwork] != nil
        let hasMotionArtwork = info.keys.contains { $0.contains("AnimatedArtwork") }
        let titleIsLyrics = (info[MPMediaItemPropertyTitle] as? String).map { $0 != songTitle } ?? false
        #if os(iOS)
        let appState: String
        switch UIApplication.shared.applicationState {
        case .active: appState = "active"
        case .inactive: appState = "inactive"
        case .background: appState = "background"
        @unknown default: appState = "unknown"
        }
        #else
        let appState = "n/a"
        #endif
        plog("🔈 Now Playing published songID=\(songID) rate=\(rate) elapsed=\(elapsed.finiteInt()) duration=\(duration.finiteInt()) artwork=\(hasArtwork) motion=\(hasMotionArtwork) lyricTitle=\(titleIsLyrics) app=\(appState)")
    }

    /// 系统转来的遥控指令不带来源, 只能靠当时的现场推断是谁发的:
    /// App 在前台且走扬声器 → 多半是手表「正在播放」或 Siri;
    /// 后台 → 锁屏 / 控制中心 / 灵动岛; 蓝牙或车机线路 → 耳机、方向盘按键。
    func remoteCommandLogFields(detail: String? = nil) -> [String] {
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
        #elseif os(macOS)
        fields.append(contentsOf: audioEngine.macRemoteCommandRouteFields)
        #endif
        if let detail { fields.append(detail) }
        return fields
    }
}
