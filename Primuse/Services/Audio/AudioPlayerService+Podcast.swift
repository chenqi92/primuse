import Foundation
import PrimuseKit

/// 播客单集的播放。单集是带虚拟来源的 `Song`(`PodcastPlaybackSong`),流派是 Podcast,
/// 所以续播、跳转键、变速、睡眠定时都走有声内容那一套;这里只补单集自己的几件事:
///
/// - 起播前探一次音频文件:很多节目动态插播广告,feed 里写的长度和真实文件对不上,
///   分段请求又要求长度一分不差;顺带记下跳转后的 CDN 地址,之后的分段请求不再每段都经一次下载统计;
/// - 有本机下载就放本机文件;
/// - 片头跳过、片尾提前结束(每档节目自己设);
/// - feed 里带的章节(Podlove 内联、Podcasting 2.0 章节文件)。
extension AudioPlayerService {
    /// DLNA 投放和播客单集:都是一个外部地址,不属于任何音乐源 —— 不写源的音频缓存、
    /// 元数据直接按地址取、拿不到长度时用渐进解码。
    func isExternalURLItem(_ song: Song?) -> Bool {
        isDLNACast(song) || PodcastPlaybackSong.isEpisode(song)
    }

    // MARK: - Liking

    /// 喜欢或取消正在放的这一集(播客自己的喜欢,不进「我喜欢」歌单)。锁屏上的心跟着变。
    func toggleLikeForCurrentPodcastEpisode() {
        guard let song = currentSong else { return }
        toggleLike(forPodcastEpisode: song)
    }

    func toggleLike(forPodcastEpisode song: Song) {
        guard PodcastPlaybackSong.isEpisode(song) else { return }
        PodcastStore.shared.toggleLiked(episodeID: song.id)
        if currentSong?.id == song.id { republishNowPlayingSurfaces() }
    }

    // MARK: - Starting

    /// 播一集。`continuing` 是播完接着放的单集(已按收听顺序排好,不含这一集);
    /// 「连续播放」关着时只放这一集。`position` 给了就从那里开始(节目说明里的时间点)。
    func playPodcast(
        _ episode: PodcastEpisode,
        continuing: [PodcastEpisode] = [],
        from position: TimeInterval? = nil
    ) async {
        let store = PodcastStore.shared
        let continuous = UserDefaults.standard.object(forKey: PodcastPlaybackSettings.continuousPlaybackKey) as? Bool ?? true
        let queue = [episode] + (continuous ? continuing.filter { $0.id != episode.id } : [])
        let songs = queue.map { item in
            PodcastPlaybackSong.song(for: item, show: store.show(id: item.showID))
        }
        // 听完的重放从头开始,和书架重放一本听完的书一样。
        if store.state(for: episode).isFinished {
            store.setPlayed(false, episode: episode)
        }
        if let position {
            pendingSpokenWordSeekOverride = (episode.id, position)
        }
        // 已经是这一集(在放或停着):只是继续,不重新加载,也不换掉连续播放排好的后续单集。
        if currentSong?.id == episode.id, position == nil {
            if !isPlaying { togglePlayPause() }
            return
        }
        PodcastQueueMemoryStore.shared.clear()
        await play(queue: songs, startingAt: 0)
    }

    // MARK: - Remembered Podcast Queue

    func rememberCurrentPodcastQueue(
        outgoing: Song? = nil,
        store: PodcastQueueMemoryStore = .shared
    ) {
        guard let song = outgoing ?? currentSong,
              listeningSpace(of: song) == .podcast,
              queueEntries.indices.contains(currentIndex),
              queueEntries[currentIndex].song.id == song.id else { return }
        let items = queueEntries.map { entry in
            PodcastQueueMemoryStore.Item(
                id: entry.song.id,
                title: entry.song.title,
                subtitle: (entry.song.albumTitle?.isEmpty == false ? entry.song.albumTitle : nil) ?? entry.song.artistName,
                coverRef: entry.song.coverArtFileName
            )
        }
        store.save(items: items, currentIndex: currentIndex)
    }

    var rememberedPodcastQueueSummary: (lead: PodcastQueueMemoryStore.Item, remainingCount: Int)? {
        guard currentListeningSpace != .podcast,
              let memory = PodcastQueueMemoryStore.shared.memory,
              let plan = PodcastQueueMemoryPolicy.restored(
                  songIDs: memory.items.map(\.id),
                  currentIndex: memory.currentIndex,
                  isFinished: { SpokenWordStore.shared.isFinished(songID: $0) }
              ),
              let firstID = plan.songIDs.first,
              let lead = memory.items.first(where: { $0.id == firstID }) else { return nil }
        return (lead, plan.songIDs.count)
    }

    @discardableResult
    func resumeRememberedPodcastQueue(store: PodcastQueueMemoryStore = .shared) async -> Bool {
        guard let memory = store.memory,
              let plan = PodcastQueueMemoryPolicy.restored(
                  songIDs: memory.items.map(\.id),
                  currentIndex: memory.currentIndex,
                  isFinished: { SpokenWordStore.shared.isFinished(songID: $0) }
              ) else {
            store.clear()
            return false
        }
        let podcastStore = PodcastStore.shared
        podcastStore.loadIfNeeded()
        let songs: [Song] = plan.songIDs.compactMap { id in
            if let found = podcastStore.episode(id: id) {
                return PodcastPlaybackSong.song(for: found.episode, show: found.show)
            }
            return library?.visibleSong(id: id)
        }
        guard !songs.isEmpty else {
            store.clear()
            return false
        }
        store.clear()
        await play(queue: songs, startingAt: 0)
        return true
    }

    /// 起播前的准备(`play(song:)` 里、取地址之前调)。探到的长度写回 `currentSong`
    /// 和队列里的那一项,拖动进度、断流恢复都按它来。
    ///
    /// 最多等探测 `PodcastEnclosureProbePolicy.startupWait`:统计跳转链很长的节目在慢网下探不完,
    /// 就先按没有长度的路子起播,探测在后台跟完;跟到时这次起播还没出声,就换成分段播放重新起播。
    func preparePodcastEpisodeForPlayback(_ song: Song) async -> Song {
        guard PodcastPlaybackSong.isEpisode(song) else { return song }
        let song = withPodcastVideoReference(song)
        if PodcastPlaybackSong.hasSeparateVideo(song), usesVideoPipeline(for: song) { return song }
        if let local = PodcastDownloadStore.shared.localURL(for: song.id) {
            let size = (try? FileManager.default.attributesOfItem(atPath: local.path)[.size] as? Int64) ?? song.fileSize
            return replacingPodcastFileSize(song, with: size)
        }
        guard let enclosure = URL(string: song.filePath) else { return song }
        // 视频单集(画面或只放声音)交给系统播放器,它自己跟跳转、自己做分段:不为它先探一遍。
        if PodcastPlaybackSong.isVideoEpisode(song), !PodcastPlaybackSong.hasSeparateVideo(song),
           usesVideoPipeline(for: song) || prefersNativePodcastAudioPlayback(for: song, url: enclosure) {
            return song
        }
        let cache = PodcastEnclosureProbeCache.shared
        let probe: PodcastNetwork.EnclosureProbe?
        if let known = cache.probe(forEpisodeID: song.id) {
            probe = known
        } else {
            let task = cache.resolve(episodeID: song.id, enclosure: enclosure)
            let wait = await IntentResponseDeadline.race(
                within: .seconds(PodcastEnclosureProbePolicy.startupWait),
                { PodcastProbeWait.finished(await task.value) },
                onTimeout: { PodcastProbeWait.stillRunning }
            )
            switch wait {
            case .finished(let result):
                probe = result
            case .stillRunning:
                plog("🎙️ '\(song.title)': enclosure probe still running after \(Int(PodcastEnclosureProbePolicy.startupWait))s, starting without ranges")
                adoptPodcastProbeWhenReady(task, songID: song.id, startPlayID: playID)
                return replacingPodcastFileSize(song, with: 0)
            }
        }
        guard let probe else {
            // 探不到(服务器不认、超时):长度当未知,走渐进解码,别按 feed 里可能不准的长度分段读。
            plog("🎙️ '\(song.title)': enclosure probe failed, playing without ranges")
            return replacingPodcastFileSize(song, with: 0)
        }
        plog("🎙️ '\(song.title)': range=\(probe.supportsRange) size=\(probe.totalLength / 1024)KB host=\(probe.finalURL.host ?? "?")")
        return replacingPodcastFileSize(song, with: probe.supportsRange ? probe.totalLength : 0)
    }

    /// 起播没等到的探测在后台跟完:这次起播还没出声就换成分段播放重新起播;已经在放就不打断,
    /// 结果留在缓存里给之后的拖动和重播。
    private func adoptPodcastProbeWhenReady(
        _ task: Task<PodcastNetwork.EnclosureProbe?, Never>,
        songID: String,
        startPlayID: UUID?
    ) {
        Task { @MainActor [weak self] in
            guard let probe = await task.value, let self,
                  let song = self.currentSong, song.id == songID, song.fileSize == 0,
                  PodcastEnclosureProbePolicy.restartsWithLateProbe(
                      supportsRange: probe.supportsRange,
                      totalLength: probe.totalLength,
                      startIsCurrent: self.playID == startPlayID,
                      isPlaying: self.isPlaying,
                      playbackIntended: self.interruptionResumePolicy.playbackIsIntended,
                      awaitingInterruptionEnd: self.interruptionResumePolicy.isAwaitingInterruptionEnd
                  ) else { return }
            plog("🎙️ Enclosure probe finished after startup; restarting '\(song.title)' with ranges")
            await self.play(song: self.replacingPodcastFileSize(song, with: probe.totalLength))
        }
    }

    private func replacingPodcastFileSize(_ song: Song, with size: Int64) -> Song {
        guard song.fileSize != size else { return song }
        var updated = song
        updated.fileSize = size
        return replacingPodcastSong(updated)
    }

    /// A failed progressive start may have outlived a Wi-Fi/cellular transition.
    /// Once a fresh Range probe succeeds, the nonzero size prevents another retry.
    /// Without an injected probe this joins the episode's shared probe (the one
    /// startup may still be waiting on) instead of walking the redirect chain again.
    func retryPodcastRangeAfterStartupFailure(
        probeEnclosure: ((URL) async -> PodcastNetwork.EnclosureProbe?)? = nil
    ) async -> Bool {
        let cache = PodcastEnclosureProbeCache.shared
        guard let song = currentSong, PodcastPlaybackSong.isEpisode(song), song.fileSize == 0,
              !isPlaying, interruptionResumePolicy.playbackIsIntended, !Task.isCancelled,
              cache.probe(forEpisodeID: song.id)?.supportsRange != false,
              let enclosure = URL(string: song.filePath) else { return false }
        guard !interruptionResumePolicy.isAwaitingInterruptionEnd else { return true }
        let failedPlayID = playID
        let probe: PodcastNetwork.EnclosureProbe?
        if let probeEnclosure {
            probe = await probeEnclosure(enclosure)
        } else {
            probe = await cache.resolve(episodeID: song.id, enclosure: enclosure).value
        }
        guard playID == failedPlayID, currentSong?.id == song.id,
              !Task.isCancelled, interruptionResumePolicy.playbackIsIntended,
              !interruptionResumePolicy.isAwaitingInterruptionEnd else { return true }
        guard let probe, probe.supportsRange, probe.totalLength > 0 else { return false }
        cache.store(probe, forEpisodeID: song.id)
        let updated = replacingPodcastFileSize(song, with: probe.totalLength)
        plog("🎙️ Podcast startup recovered Range support; retrying current episode")
        await play(song: updated)
        return true
    }

    /// 恢复队列时使用单集当前的视频地址，补齐旧快照并更新刷新后变化的视频链接。
    private func withPodcastVideoReference(_ song: Song) -> Song {
        guard let found = PodcastStore.shared.episode(id: song.id),
              let videoURL = found.episode.videoPlaybackURL,
              song.mvPath != videoURL.absoluteString,
              found.episode.enclosureURL.absoluteString == song.filePath else { return song }
        var updated = song
        updated.mvPath = videoURL.absoluteString
        return replacingPodcastSong(updated)
    }

    private func replacingPodcastSong(_ updated: Song) -> Song {
        if currentSong?.id == updated.id { currentSong = updated }
        for index in queueEntries.indices where queueEntries[index].song.id == updated.id {
            queueEntries[index].song = updated
        }
        return updated
    }

    /// 播客单集实际去哪儿取:本机下载 → 探到的最终地址 → feed 里的原地址。
    func resolvedPodcastURL(for song: Song) -> URL? {
        guard PodcastPlaybackSong.isEpisode(song) else { return nil }
        if let local = PodcastDownloadStore.shared.localURL(for: song.id) { return local }
        // 起播时探到的地址(拖动、断流恢复也接着用它),不退回要再跟一遍统计跳转的原地址。
        if let probe = PodcastEnclosureProbeCache.shared.probe(forEpisodeID: song.id)
            ?? PodcastEnclosureProbeCache.shared.lastProbe(forEpisodeID: song.id).flatMap({
                $0.supportsRange && $0.totalLength == song.fileSize ? $0 : nil
            }) {
            return probe.finalURL
        }
        return URL(string: song.filePath)
    }

    /// 独立视频版本不能误用音频下载或音频探测后的 CDN 地址。
    func resolvedPodcastVideoURL(for song: Song) -> URL? {
        guard PodcastPlaybackSong.isVideoEpisode(song) else { return nil }
        if PodcastPlaybackSong.hasSeparateVideo(song), let path = song.mvPath {
            guard let url = URL(string: path), ["https", "http"].contains(url.scheme?.lowercased() ?? "") else { return nil }
            return url
        }
        return resolvedPodcastURL(for: song)
    }

    func prefersNativePodcastAudioPlayback(for song: Song, url: URL) -> Bool {
        guard PodcastPlaybackSong.isVideoEpisode(song),
              !PodcastPlaybackSong.hasSeparateVideo(song),
              !usesVideoPipeline(for: song),
              song.cueStartTime == nil, song.cueEndTime == nil,
              song.appliedPlaybackRange == nil else { return false }
        return url.isFileURL || ["https", "http"].contains(url.scheme?.lowercased() ?? "")
    }

    /// 下一集提前探好,换集时少等一个来回。和起播、章节共用同一次探测。
    func prefetchUpcomingPodcastEpisode() {
        guard let next = nextQueueEntryInQueue()?.song,
              PodcastPlaybackSong.isEpisode(next),
              PodcastDownloadStore.shared.localURL(for: next.id) == nil,
              let enclosure = URL(string: next.filePath) else { return }
        _ = PodcastEnclosureProbeCache.shared.resolve(episodeID: next.id, enclosure: enclosure)
    }

    // MARK: - Player page

    /// 播放页两侧小键这一下走的是章还是集(旁白据此说「下一章」还是「下一集」)。
    var podcastForwardUnit: PodcastQueueNavigationPolicy.Unit {
        PodcastQueueNavigationPolicy.forwardUnit(
            chapterCount: spokenWordChapters.count,
            currentChapterIndex: currentChapterIndex
        )
    }

    var podcastBackwardUnit: PodcastQueueNavigationPolicy.Unit {
        PodcastQueueNavigationPolicy.backwardUnit(chapterCount: spokenWordChapters.count)
    }

    /// 播放页「标为已播放」:队列里还有下一集就接着放,没有就停下。
    ///
    /// 记位置会把听完的单集重新打开,所以先让这一集最后记一次(换集或暂停时),再标听完。
    func markCurrentPodcastEpisodePlayed() {
        guard let song = currentSong else { return }
        markPodcastEpisodePlayed(for: song)
    }

    /// 针对打开菜单时快照的播客单集标为已播放；若已自动切集，只标记旧单集而不误跳过新单集。
    func markPodcastEpisodePlayed(for song: Song) {
        guard PodcastPlaybackSong.isEpisode(song),
              let found = PodcastStore.shared.episode(id: song.id) else { return }
        let store = PodcastStore.shared
        guard currentSong?.id == song.id else {
            store.setPlayed(true, episode: found.episode)
            return
        }
        if hasNextBookItem {
            // 换集时起播会先给上一集记一次位置,那会把刚标的「听完」又打开。
            PodcastPlaybackState.shared.positionSaveSuppressedEpisodeID = song.id
            store.setPlayed(true, episode: found.episode)
            skipToNextBookItem()
        } else {
            // 先停(停的时候照常记位置),再标听完。之后又接着听,自动存档会照常把它重新打开。
            pause()
            store.setPlayed(true, episode: found.episode)
        }
    }

    // MARK: - Per-item setup

    /// 换到一集时(`handleSpokenWordItemChange` 里调):没有续播位置就按节目设置跳过片头;
    /// 带上 feed 里的章节。
    func preparePodcastItem(_ song: Song) {
        guard PodcastPlaybackSong.isEpisode(song),
              let found = PodcastStore.shared.episode(id: song.id) else { return }
        PodcastPlaybackState.shared.outroHandledEpisodeID = nil
        PodcastPlaybackState.shared.positionSaveSuppressedEpisodeID = nil
        let skip = SpokenWordIntroOutro(
            introSeconds: found.show.settings.skipIntroSeconds,
            outroSeconds: found.show.settings.skipOutroSeconds
        )
        if skip.introSeconds > 0, pendingSpokenWordSeekOverride == nil {
            let resume = SpokenWordStore.shared.resumePosition(for: song)
            let episodeDuration = found.episode.duration ?? 0
            let total = episodeDuration > 0 ? episodeDuration : song.duration
            if let target = SpokenWordIntroOutroPolicy.startPosition(resume: resume, duration: total, skip: skip),
               target != resume {
                pendingSpokenWordSeekOverride = (song.id, target)
            }
        }
        if !found.episode.chapters.isEmpty {
            spokenWordChapters = found.episode.chapters.map(\.mediaChapter)
            refreshCurrentChapter()
        } else {
            // feed 指的 JSON,没有就读音频文件里的 ID3 章节(MP3 单集多半只写在那里)。
            let songID = song.id
            let episode = found.episode
            Task { @MainActor [weak self] in
                let chapters = await PodcastChapterLoader.chapters(for: episode)
                guard let self, self.currentSong?.id == songID, self.originalSpokenWordChapters.isEmpty, !chapters.isEmpty else { return }
                self.spokenWordChapters = chapters
                self.refreshCurrentChapter()
                plog("🎙️ Chapters: \(chapters.count) marks for '\(song.title)'")
            }
        }
    }

    /// 播放时钟每拍调:离结尾不到节目设的片尾秒数,就当这集听完,经曲终流程决定停下还是放下一集。
    func applyPodcastOutroSkipIfNeeded() {
        guard let song = currentSong, PodcastPlaybackSong.isEpisode(song),
              let found = PodcastStore.shared.episode(id: song.id) else { return }
        let skip = SpokenWordIntroOutro(
            introSeconds: found.show.settings.skipIntroSeconds,
            outroSeconds: found.show.settings.skipOutroSeconds
        )
        let total = duration > 0 ? duration : (found.episode.duration ?? song.duration)
        applyOutroSkipIfNeeded(for: song, skip: skip, totalDuration: total, trigger: "podcast-outro") {
            plog("🎙️ Skipping the last \(skip.outroSeconds)s of '\(song.title)'")
            PodcastStore.shared.setPlayed(true, episode: found.episode)
        }
    }

    func applyOutroSkipIfNeeded(
        for song: Song,
        skip: SpokenWordIntroOutro,
        totalDuration: TimeInterval,
        trigger: String,
        markFinished: () -> Void
    ) {
        guard isPlaying else { return }
        if !SpokenWordIntroOutroPolicy.shouldSkipOutro(position: currentTime, duration: totalDuration, skip: skip) {
            if PodcastPlaybackState.shared.outroHandledEpisodeID == song.id {
                PodcastPlaybackState.shared.outroHandledEpisodeID = nil
                PodcastPlaybackState.shared.positionSaveSuppressedEpisodeID = nil
            }
            return
        }
        guard PodcastPlaybackState.shared.outroHandledEpisodeID != song.id,
              let ticket = localPipelineAdvanceTicket ?? playbackAdvancePolicy.activeTicket,
              automaticAdvanceDecision(for: ticket, trigger: trigger, consume: false,
                                       transportIsActive: isPlaying) == .accepted else { return }
        PodcastPlaybackState.shared.outroHandledEpisodeID = song.id
        PodcastPlaybackState.shared.positionSaveSuppressedEpisodeID = song.id
        markFinished()
        SpokenWordStore.shared.persistLocally()
        let endedPlayID = playID
        Task { @MainActor [weak self] in
            guard let self, self.currentSong?.id == song.id, self.playID == endedPlayID else { return }
            await self.handleTrackEnd(advanceTicket: ticket, trigger: trigger, transportIsActive: self.isPlaying)
        }
    }
}

/// 起播等探测的结果:等到了(可能是探不到),或者到时限还在探。
private enum PodcastProbeWait {
    case finished(PodcastNetwork.EnclosureProbe?)
    case stillRunning
}

/// 播放相关的全局开关。
/// 播放器扩展里存不了的几样状态。
@MainActor
final class PodcastPlaybackState {
    static let shared = PodcastPlaybackState()
    /// 这一条(播客单集,或设了片尾的有声书章节)的片尾已经处理过,别每拍再触发一次。
    var outroHandledEpisodeID: String?
    /// 这一条刚标成听完、正在换下一条(或续播时换去了别的设备听到的那条):换走时别再给它记位置
    /// (记位置会把听完重新打开,或把它变成最新的一条)。换到别的条目时清掉。
    var positionSaveSuppressedEpisodeID: String?
    /// 最近一次因睡眠定时到点而暂停的有声条目 ID：下次继续播放时多回退一段，补回淡出入睡前的片段。
    var sleepTimerPausedSongID: String?
}

/// Reads episode metadata saved by older versions before it was included in
/// the playback session snapshot.
@MainActor
final class PodcastPlaybackMemory {
    static let shared = PodcastPlaybackMemory()

    private let url: URL = {
        #if os(tvOS)
        let base = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        #else
        let base = FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory)
        #endif
        return base.appendingPathComponent("Primuse/Podcasts/now-playing-queue.json")
    }()

    /// 同步读:文件只有几十集的元数据。
    func songs() -> [Song] {
        guard let data = try? Data(contentsOf: url),
              let songs = try? JSONDecoder().decode([Song].self, from: data) else { return [] }
        return songs
    }
}
