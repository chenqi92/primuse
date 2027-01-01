import Foundation
import Observation
import PrimuseKit

/// 「只用于这首歌」在播放器里要记的几样东西。放在对象里,理由同 `TransitionBoundaryState`。
@MainActor
@Observable
final class SongSpeedPitchState {
    /// 正在放的这首按哪份歌名、艺人和长度去认(整首的)。速度键、锁屏和引擎用的都是按这一份认出来的值。
    var playing: Song?
    /// 要接在后面的那首,同上;每次判断接不接得上时重新认。
    @ObservationIgnored var upcoming: Song?
    /// 队列是从哪张歌单、专辑点播的(#743);不是从歌单、专辑来的为 nil。
    @ObservationIgnored var queueCollection = AudioPlayerService.restoredSpeedPitchCollection()
    /// 正在放的这首开始放时,队列是从哪里点播的。
    var playingCollection: SpeedPitchCollection?
    /// 引擎正按哪一份放着这首,跟着通用值时为 nil。换走时要靠它知道该改回去,那时已经问不到上一首了。
    @ObservationIgnored var applied: MusicSpeedPitch?
    /// 上一首还在淡出时,正在放的这首换了标签或长度:淡完再认。
    @ObservationIgnored var settlesAfterCrossfade = false
    /// 开关打开、关上时,这首歌和通用值各用多少。
    @ObservationIgnored var songSwitch = SongSpeedPitchSwitch()
    /// Tests: 用临时的存档,不碰 `SongSpeedPitchStore.shared`。
    @ObservationIgnored var storeOverride: SongSpeedPitchStore?
}

/// 哪些内容能单独设速度与升降调:由 Primuse 自己出声的音乐。
/// Apple Music 的歌由系统播放器出声,变不了速和调;有声书、播客按书、按节目记速度;电台是直播流。
enum SongSpeedPitchAvailability {
    @MainActor
    static func supports(_ song: Song) -> Bool {
        song.sourceID != AppleMusicLibraryService.systemSourceID
            && !song.id.hasPrefix(RadioStation.playbackSongIDPrefix)
            && !PodcastPlaybackSong.isEpisode(song)
            && !SpokenWordStore.shared.isSpokenWord(song)
    }
}

/// 每首歌自己的速度与升降调(REQ-495)在播放器里的用法。
///
/// 放哪一首就按哪一首的来(`requestedPlaybackRate(for:)`、`requestedPitchSemitones(for:)`),没单独设过的用通用值。
/// 变速变调的单元接在两首歌的混音之后,只有一个,所以前后两首听起来不一样时不能连着放,也不能叠着放:
/// 无缝和淡入淡出都让开,前一首按自己的速度放完,下一首从头起播时才换(`speedAndPitchCarryOver`)。
///
/// 同一首歌在别的设备上、重新加过音乐源以后 id 不一样,靠歌名、艺人和长度认(`SongSpeedPitchSyncPolicy`)。这几样放着
/// 放着会变:标签读到了、解码器报了真正的长度。所以正在放的这首按哪一份认,换歌时定下来,之后只在 `settle` 里换,
/// 换的同时让引擎跟上;别处都只读定好的那一份。
///
/// 一首都没单独设过时,这里的每个判断第一步就返回,和没有这个功能时一样。
extension AudioPlayerService {
    private var songSpeedPitchState: SongSpeedPitchState { transitionBoundary.songSpeedPitch }

    var songSpeedPitchStore: SongSpeedPitchStore { songSpeedPitchState.storeOverride ?? .shared }

    /// 播放页、菜单里的速度与升降调控件读写的那一份。
    var speedPitch: MusicSpeedPitchControls { MusicSpeedPitchControls(player: self) }

    // MARK: - 用哪一份

    /// `song` 自己的速度与升降调;跟着通用值、或者这类内容不能单独设时为 nil。
    /// 播放页、菜单在 body 里反复问,所以只看已经认好的那一份和内存里的小存档,不碰曲库。
    func ownSpeedPitch(for song: Song?) -> MusicSpeedPitch? {
        let store = songSpeedPitchStore
        guard let song, !store.isEmpty,
              let value = store.value(for: settledIdentity(of: song)),
              SongSpeedPitchAvailability.supports(song) else { return nil }
        return value
    }

    /// 不跟着通用值时用的那一份:先看这首歌自己的,再看点播它的歌单、专辑的。
    func assignedSpeedPitch(for song: Song?) -> MusicSpeedPitch? {
        ownSpeedPitch(for: song) ?? collectionSpeedPitch(for: song)?.value
    }

    /// 投放时由对方设备出声,变不了速,这一份先不算;回到本机播放时再用。
    private func assignedSpeedPitchInEffect(for song: Song?) -> MusicSpeedPitch? {
        isCastingMode ? nil : assignedSpeedPitch(for: song)
    }

    func musicPlaybackRate(for song: Song?) -> Float {
        assignedSpeedPitchInEffect(for: song)?.rate ?? playbackSettings.playbackRate
    }

    func musicPitchSemitones(for song: Song?) -> Int {
        assignedSpeedPitchInEffect(for: song)?.pitchSemitones ?? playbackSettings.pitchSemitones
    }

    func speedPitchMode(for song: Song?) -> PlaybackSpeedPitchMode {
        assignedSpeedPitchInEffect(for: song)?.mode ?? playbackSettings.speedPitchMode
    }

    /// 放 `song` 的效果图里要不要变速变调单元。投放时也按这首自己的算:图是回到本机播放时才建的。
    func wantsVarispeedUnit(for song: Song?) -> Bool {
        (assignedSpeedPitch(for: song)?.mode ?? playbackSettings.speedPitchMode) == .varispeed
    }

    // MARK: - 按哪一份认

    /// 认好的那一份;不是正在放的、也不是要接的下一首时,就看手上这份。
    private func settledIdentity(of song: Song) -> Song {
        let state = songSpeedPitchState
        if let playing = state.playing, playing.id == song.id { return playing }
        if let upcoming = state.upcoming, upcoming.id == song.id { return upcoming }
        return wholeCopy(of: song)
    }

    /// 手上这份,整首的。串烧手上只有一段,那一段的长度不是这首歌的,当作还不知道。
    private func wholeCopy(of song: Song) -> Song {
        var whole = song.withoutAppliedPlaybackRange
        if medleySongIDs.contains(song.id) { whole.duration = 0 }
        return whole
    }

    /// 现在知道的最新的一份:队列里的可能是标签还没读到时排进去的。要按 id 查曲库,只在换歌、排下一首、
    /// 改开关这些时候用,不在界面的 body 里用。
    private func latestIdentity(of song: Song) -> Song {
        let copy = wholeCopy(of: song)
        guard var latest = library?.storedSong(id: song.id) else { return copy }
        if latest.duration <= 0 { latest.duration = copy.duration }
        return latest
    }

    // MARK: - 换歌

    /// 换了条目。能走到这里,要么前一首的声音已经停了,要么两首听起来一样,所以不会改到还在响的那一首。
    /// 有声内容、有自己的值的歌,引擎按新的这一条重设。
    func followSpeedPitch(ofItem song: Song?, involvesSpokenWord: Bool) {
        let state = songSpeedPitchState
        state.songSwitch.songBegan()
        state.settlesAfterCrossfade = false
        state.upcoming = nil
        state.playingCollection = state.queueCollection
        state.playing = songSpeedPitchStore.isEmpty ? nil : song.map { latestIdentity(of: $0) }
        if let playing = state.playing { songSpeedPitchStore.complete(with: playing) }
        audioEngine.graphIncludesVarispeedUnit = wantsVarispeedUnit(for: song)
        let previous = state.applied
        state.applied = assignedSpeedPitch(for: song)
        let involvesOwnValues = previous != nil || state.applied != nil
        if involvesSpokenWord || (involvesOwnValues && !engineRunsRequestedSpeedAndPitch) { applyPlaybackRate() }
    }

    private var engineRunsRequestedSpeedAndPitch: Bool {
        let linksPitch = isVarispeedEffective
        return audioEngine.varispeedEnabled == linksPitch
            && abs(audioEngine.playbackRate - requestedPlaybackRate) < VarispeedPolicy.unityTolerance
            && audioEngine.userPitchCents == PlaybackPitchPolicy.cents(forSemitones: linksPitch ? 0 : requestedPitchSemitones)
    }

    /// 从 `current` 接到 `next`,变速变调的单元是不是什么都不用改。两首都没有自己的值时一律算是,照原来的规则接。
    func speedAndPitchCarryOver(from current: Song, to next: Song) -> Bool {
        guard current.id != next.id,
              assignedSpeedPitch(for: current) != nil || assignedSpeedPitch(for: next) != nil else { return true }
        return appliedSpeedPitch(for: current).soundsLike(appliedSpeedPitch(for: next))
    }

    /// 正在放的这首接到 `next` 时的同一个判断,先按曲库里最新的把 `next` 认一遍。播放器决定怎么接时用这个;
    /// 界面用上面那个,不查曲库。
    func speedAndPitchCarryOver(into next: Song?) -> Bool {
        guard !songSpeedPitchStore.isEmpty, let next, let current = currentSong, next.id != current.id else { return true }
        songSpeedPitchState.upcoming = latestIdentity(of: next)
        return speedAndPitchCarryOver(from: current, to: next)
    }

    private func appliedSpeedPitch(for song: Song) -> AppliedMusicSpeedPitch {
        AppliedMusicSpeedPitch(
            rate: requestedPlaybackRate(for: song),
            pitchSemitones: requestedPitchSemitones(for: song),
            linksPitchToSpeed: isVarispeedEffective(for: song)
        )
    }

    // MARK: - 标签、长度变了以后

    /// 还是这一首,手上那份换了:标签读到了、长度解出来了、改了歌名。在别的 id 下按歌名认出来的值可能跟着出现或消失。
    func followSpeedPitch(ofCopyReplacing previous: Song?) {
        guard !songSpeedPitchStore.isEmpty, let song = currentSong, let previous else { return }
        let was = wholeCopy(of: previous), now = wholeCopy(of: song)
        // 还没认过(这首开始放时存档是空的):换之前按的就是原来那份。
        if songSpeedPitchState.playing == nil { songSpeedPitchState.playing = was }
        var identity = latestIdentity(of: song)
        // 解码器报的长度先到手上这份,晚一步才写进曲库。
        if now.duration > 0, now.duration != was.duration { identity.duration = now.duration }
        settle(identity)
    }

    /// 按这一份认正在放的这首。认出来的值和引擎正用着的不一样了,就和改了值时一样,让引擎、锁屏和过渡一起跟上。
    private func settle(_ identity: Song) {
        let state = songSpeedPitchState
        // 上一首还没淡完。两首共用那一个变速变调的单元,现在换会改到还听得见的上一首。
        guard committedCrossfade == nil else {
            state.settlesAfterCrossfade = true
            return
        }
        let isKnown = state.playing.map {
            $0.title == identity.title && $0.artistName == identity.artistName && $0.duration == identity.duration
        } ?? false
        if !isKnown {
            state.playing = identity
            songSpeedPitchStore.complete(with: identity)
        }
        speedPitchSourceDidChange()
    }

    /// 正在放的这首换了用哪一份:和引擎正用着的不一样才动。
    func speedPitchSourceDidChange() {
        if assignedSpeedPitch(for: currentSong) != songSpeedPitchState.applied { currentSpeedPitchDidChange() }
    }

    /// 淡入淡出交接完、或者作废了,上一首不再出声:中间换过标签或长度的,现在再认一遍。
    func settleSpeedPitchAfterCrossfade() {
        guard songSpeedPitchState.settlesAfterCrossfade else { return }
        songSpeedPitchState.settlesAfterCrossfade = false
        // 走到这里时交接才做了一半,等它做完再动引擎。
        Task { @MainActor [weak self] in
            guard let self, let song = self.currentSong else { return }
            self.settle(self.latestIdentity(of: song))
        }
    }

    /// 队列里一首歌的长度刚解出来。它正是要接的下一首、认出来的速度和这首又不一样,就重新决定怎么接。
    func replanBoundaryIfSpeedPitchDiffers(into songID: String) {
        guard !songSpeedPitchStore.isEmpty, let next = nextQueueEntryInQueue()?.song, next.id == songID,
              !speedAndPitchCarryOver(into: next) else { return }
        replanBoundaryAfterSpeedPitchChange()
    }

    // MARK: - 改了以后

    /// 有歌的值变了:在这台设备上改的、在歌曲信息里去掉的,或者别的设备同步来的。
    func observeSongSpeedPitch() {
        NotificationCenter.default.addObserver(
            forName: .primuseSongSpeedPitchDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let sender = notification.object.map { ObjectIdentifier($0 as AnyObject) }
            MainActor.assumeIsolated {
                guard let self else { return }
                self.songSpeedPitchDidChange(in: sender)
            }
        }
    }

    private func songSpeedPitchDidChange(in sender: ObjectIdentifier?) {
        guard let song = currentSong, sender == ObjectIdentifier(songSpeedPitchStore), !isLiveRadio else { return }
        // 存档刚有第一条:这首开始放那会儿还没认过。
        if songSpeedPitchState.playing == nil { songSpeedPitchState.playing = latestIdentity(of: song) }
        currentSpeedPitchDidChange()
    }

    /// 正在放的这首该是多少变了。
    private func currentSpeedPitchDidChange() {
        songSpeedPitchState.applied = assignedSpeedPitch(for: currentSong)
        syncEffectsGraphExtras()
        applyPlaybackRate()
        // 系统侧的进度按发布的速度往前推,和改通用值时一样要马上重发。
        updateNowPlayingInfo()
        updatePlaybackState()
        #if os(iOS)
        publishWidgetLyricsIfNeeded()
        #endif
        replanBoundaryAfterSpeedPitchChange()
    }

    /// 正在放的这首和下一首能不能连着放可能跟着变了:过渡重新决定。已经接在这首后面的下一首是按原来的结论排的,
    /// 放掉,免得它的开头先用这首的速度响一下;正在准备的淡入淡出到提交时会再核对一遍。
    func replanBoundaryAfterSpeedPitchChange() {
        guard !songSpeedPitchStore.isEmpty, !isLiveRadio, !isAppleMusicMode, !isCastingMode else { return }
        transitionSuccessorMayHaveChanged()
        reschedulePreparedStartIfOpeningChanged()
        guard !speedAndPitchCarryOver(into: nextQueueEntryInQueue()?.song),
              let transition = gaplessPreparationTransition else { return }
        let successorIsQueued = transition.prepared?.hasScheduledBuffers == true
        discardPreparedSuccessorForTraversalChange()
        // 排进播放节点的缓冲拿不回来,只能从现在的位置重新起一遍。
        guard successorIsQueued, canRebuildOutputPipelineForSettingsChange else { return }
        syncPlaybackProgressFromEngine()
        seek(to: currentTime, startPlaying: isPlaying)
    }

    // MARK: - 开关

    /// 在播放页上改了通用值(或者歌单、专辑的值):记下改之前的样子,接着打开「只用于这首歌」时放回去(`SongSpeedPitchSwitch`)。
    func noteBaseSpeedPitchAdjusted(from before: MusicSpeedPitch) {
        songSpeedPitchState.songSwitch.generalAdjusted(from: before, to: baseSpeedPitch)
    }

    /// 「只用于这首歌」。打开时现在的数归这首,刚才在播放页上动过的通用值放回去;关上时这首回到通用值。
    /// 从整个设过的歌单、专辑点播时,「通用值」换成那张歌单、专辑的。
    func setSpeedPitchOnlyForCurrentSong(_ isOn: Bool) {
        guard let song = currentSong, SongSpeedPitchAvailability.supports(song) else { return }
        let own = ownSpeedPitch(for: song)
        guard (own != nil) != isOn else { return }
        let general = baseSpeedPitch
        let recorded = songForSpeedPitchRecord(song)
        if let own {
            songSpeedPitchState.songSwitch.turnOff(own: own, general: general)
            songSpeedPitchStore.remove(for: recorded)
        } else {
            let values = songSpeedPitchState.songSwitch.turnOn(general: general)
            // 先给这首记上再改通用值,正在响的这首才不会先跟着通用值跳一下。
            songSpeedPitchStore.set(values.own, for: recorded)
            baseSpeedPitch = values.general
        }
        plog("Speed and pitch for '\(song.title)' now follow \(isOn ? "the song's own values" : "the general setting")")
    }

    /// 记下来的歌名、艺人和长度要是整首歌最新的,别的设备靠它们认歌。
    func songForSpeedPitchRecord(_ song: Song) -> Song {
        if let playing = songSpeedPitchState.playing, playing.id == song.id { return playing }
        return latestIdentity(of: song)
    }

    /// Siri、快捷指令点歌时说的速度(「用 1.5 倍速播放……」)给谁。
    ///
    /// 只点了一首、它又有自己的值:记给它自己,通用的不动 —— 改通用的话这首听不出来,别的歌反倒都变了。
    /// 这首跟着通用值,或者点的是一串歌:改通用的那一档,一串里单独设过的仍按自己的放。整个设过的专辑改它自己的。
    func setSpeed(_ rate: Float, requestedFor songs: [Song]) {
        let only = songs.count == 1 ? songs.first : nil
        if let only, only.id == currentSong?.id {
            // 和在播放页上调一样。
            speedPitch.playbackRate = rate
            return
        }
        if let only, !songSpeedPitchStore.isEmpty, SongSpeedPitchAvailability.supports(only) {
            let whole = latestIdentity(of: only)
            if var values = songSpeedPitchStore.value(for: whole) {
                values.setRate(rate)
                songSpeedPitchStore.set(values, for: whole)
                return
            }
        }
        // 点的正好是整个设过的一张专辑:同样的道理,记给那张专辑。
        if songs.count > 1, let albumID = songs.first?.albumID, songs.allSatisfy({ $0.albumID == albumID }),
           var values = songSpeedPitchStore.value(for: .album(albumID)) {
            values.setRate(rate)
            songSpeedPitchStore.set(values, for: .album(albumID))
            return
        }
        playbackSettings.playbackRate = rate
    }
}
