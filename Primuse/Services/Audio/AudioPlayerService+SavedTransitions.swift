import Foundation
import PrimuseKit

/// 播放页「更多」› 把到下一首的过渡存下来:编辑器打开时冻结的那一对歌,以及两首这次放得到的那一段。
struct SavedTransitionEditorRequest: Identifiable, Equatable {
    /// 正在放的这首(整首,不带播放时间段)。
    let from: Song
    /// 队列里的下一首(整首)。
    let to: Song
    /// 两首这次放得到的那一段(歌曲时间);开着播放时间段时是那一段。编辑器的滑块按它定范围。
    let outgoing: SavedSongTransitionPolicy.Span
    let incoming: SavedSongTransitionPolicy.Span
    /// 没存过时混合默认多长:设置里的淡入淡出时长。
    let defaultLength: TimeInterval

    var id: String { from.id + "->" + to.id }
}

/// 用户存下的「这一首接那一首」的过渡(#519 第二步)在播放器里的用法。
///
/// 只在淡入淡出开着(音效输出)时用,哪种淡入淡出模式都用;串烧、手动切歌、有声内容、电台、播客、
/// Apple Music 的歌、走视频管线的歌,以及速度或升降调不一样的两首歌都不用。决定照旧按边界缓存(缓存键里带着存档的修订号),
/// 每拍不重新查。时间都是歌曲时间:A 在 `blendStart` 开始混,B 从 `incomingStart` 放起。
extension AudioPlayerService {
    var savedTransitionStore: SavedSongTransitionStore {
        transitionBoundary.savedTransitionStoreOverride ?? .shared
    }

    /// 编辑器里「试听」从混合点前几秒放起。
    static var savedTransitionPreviewLead: TimeInterval { 4 }

    /// 从 `current` 接到 `next` 时存的过渡(还没按这次的长度夹);用不上时 nil。
    func savedTransition(from current: Song, to next: Song, settings: PlaybackSettings) -> SavedSongTransition? {
        guard settings.outputMode == .effects, settings.crossfadeEnabled, !isMedleyActive, current.id != next.id,
              let saved = savedTransitionStore.transition(from: current, to: next),
              ListeningSpaceTransitionPolicy.allowsCrossfade(from: listeningSpace(of: current), to: listeningSpace(of: next)),
              !shouldBypassContinuousAudioTransition(for: next),
              speedAndPitchCarryOver(from: current, to: next) else { return nil }
        return saved
    }

    /// 这一处边界用的那份:按两首歌这次放得到的那一段夹好,换成边界规则认的 `SavedTransition`。
    /// 放不下(哪首太短、长度不明)时 nil,这一处照常按别的规则走。夹过或放不下都记一行日志,同一对只记一次。
    func savedBoundaryTransition(current: Song, next: Song, settings: PlaybackSettings) -> TransitionBoundaryPolicy.SavedTransition? {
        guard let saved = savedTransition(from: current, to: next, settings: settings) else { return nil }
        let incoming = songApplyingPlaybackRange(next)
        let currentLength = duration > 0 && currentSong?.id == current.id ? duration : current.duration
        let applied = SavedSongTransitionPolicy.applied(
            saved,
            outgoing: .init(start: current.appliedPlaybackRange?.start ?? 0, end: currentLength),
            incoming: .init(start: incoming.appliedPlaybackRange?.start ?? 0, end: incoming.duration)
        )
        let pair = [current.id, next.id]
        if applied?.clampedFields.isEmpty != true, transitionBoundary.loggedSavedPair != pair {
            transitionBoundary.loggedSavedPair = pair
            let songs = "\(String(current.id.prefix(8)))->\(String(next.id.prefix(8)))"
            if let applied {
                plog("Saved transition \(songs) clamped to the songs' lengths: \(applied.clampedFields.joined(separator: ", "))")
            } else {
                plog("Saved transition \(songs) does not fit the songs' lengths; not used")
            }
        }
        return applied?.boundaryTransition()
    }

    /// 正在放的这首要按存的过渡接进 `song`:`song` 的开头不再按智能模式切静音,用户挑的起点要原样。
    func savedTransitionOpens(into song: Song, settings: PlaybackSettings) -> Bool {
        guard pendingManualSkipCrossfade == nil, let current = currentSong else { return false }
        return savedTransition(from: current, to: song, settings: settings) != nil
    }

    /// 给 `song`(队列里的下一首,正要准备它的流)准备的流,之后会按存的过渡接进再下一首:它的结尾
    /// 不按智能模式切静音,存的混合点按整首的长度算。再下一首只有队列里已经有了才知道。
    func songClosesIntoSavedTransition(_ song: Song, settings: PlaybackSettings) -> Bool {
        guard settings.crossfadeEnabled, !isMedleyActive, pendingManualSkipCrossfade == nil,
              repeatMode != .one else { return false }
        let targets = upcomingQueueTraversalTargets(maximumCount: 2)
        guard targets.count == 2,
              queueEntries.indices.contains(targets[0].queueIndex),
              queueEntries.indices.contains(targets[1].queueIndex),
              queueEntries[targets[0].queueIndex].song.id == song.id else { return false }
        return savedTransition(from: song, to: queueEntries[targets[1].queueIndex].song, settings: settings) != nil
    }

    /// B 从 `incomingStart`(歌曲时间)放起时,解码器在它这次放的开头之后还要跳过多少秒。
    func savedTransitionOpeningSkip(_ incomingStart: TimeInterval, for song: Song) -> TimeInterval {
        guard incomingStart.isFinite else { return 0 }
        return max(0, incomingStart - (song.appliedPlaybackRange?.start ?? 0))
    }

    // MARK: - 编辑器

    /// 「把到下一首的过渡存下来」那一对:正在放的这首和队列里的下一首,都是音乐、长度已知,
    /// 由本机解码播放(不是 Apple Music、电台、播客、有声内容、投放、串烧、MV)。没有时 nil。
    /// 播放页的菜单在 body 里调它,所以只读队列里已经装好的那几首和内存里的小存档,不碰曲库。
    func savedTransitionEditorRequest() -> SavedTransitionEditorRequest? {
        guard !isMedleyActive, !isAppleMusicMode, !isLiveRadio, !isCastingMode, !isSystemMediaPlaybackActive,
              repeatMode != .one,
              let playing = currentSong, let upcoming = nextQueueEntryInQueue()?.song,
              playing.id != upcoming.id,
              ListeningSpaceTransitionPolicy.allowsCrossfade(from: listeningSpace(of: playing), to: listeningSpace(of: upcoming)),
              !shouldBypassContinuousAudioTransition(for: playing),
              !shouldBypassContinuousAudioTransition(for: upcoming) else { return nil }
        let wholeNext = upcoming.withoutAppliedPlaybackRange
        let nextRange = canApplyPlaybackRange(to: wholeNext) ? SongPlaybackRangeStore.shared.applied(for: wholeNext) : nil
        let playingEnd = duration > 0 ? duration : playing.duration
        let outgoingSpan = SavedSongTransitionPolicy.Span(start: playing.appliedPlaybackRange?.start ?? 0, end: playingEnd)
        let incomingSpan = SavedSongTransitionPolicy.Span(start: nextRange?.start ?? 0, end: nextRange?.end ?? wholeNext.duration)
        guard outgoingSpan.length >= SavedSongTransitionPolicy.shortestBlend,
              incomingSpan.length >= SavedSongTransitionPolicy.shortestBlend else { return nil }
        return SavedTransitionEditorRequest(
            from: playing.withoutAppliedPlaybackRange,
            to: wholeNext,
            outgoing: outgoingSpan,
            incoming: incomingSpan,
            defaultLength: playbackSettings.crossfadeDuration
        )
    }

    /// 「试听」能不能用:这一对正是正在放的这首和队列里的下一首,淡入淡出开着,而且这首结束时
    /// 真会淡到下一首(不是随机时连着放、睡眠定时停在这首、播完停住)。编辑器在 body 里问,不碰曲库。
    func canPreviewSavedTransition(from: Song, to: Song) -> Bool {
        let settings = playbackSettings.snapshot()
        guard settings.outputMode == .effects, settings.crossfadeEnabled, !isMedleyActive, !isCrossfading,
              repeatMode != .one,
              let current = currentSong, current.id == from.id,
              let next = nextQueueEntryInQueue()?.song, next.id == to.id,
              !nextJoinsCurrentAsShuffleLink(next),
              speedAndPitchCarryOver(from: current, to: next),
              sleepStopAfterSongID != current.id,
              !holdsQueueAtCurrentTrackEnd else { return false }
        return true
    }

    /// 试听:把草稿交给存档临时用(不落盘、不同步),从混合点前几秒放起,让过渡照常到点开始。
    /// 跳转会作废还没开始的淡入淡出,所以到点时按的就是这份草稿。
    func previewSavedTransition(_ transition: SavedSongTransition, from: Song, to: Song) {
        guard canPreviewSavedTransition(from: from, to: to) else { return }
        savedTransitionStore.setPreview(transition, from: from, to: to)
        let target = max(currentPlaybackRangeStart, transition.blendStart - Self.savedTransitionPreviewLead)
        seek(to: target, startPlaying: true)
        reschedulePreparedStartIfOpeningChanged()
    }
}
