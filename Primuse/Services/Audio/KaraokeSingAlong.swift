import AVFoundation
import Foundation
import Observation
import os
import PrimuseKit
#if canImport(UIKit)
import UIKit
#endif

/// 伴唱:平时听歌时把正在放的歌换成 AI 分离出的伴奏,原唱压到选定的音量。不开麦克风、不打分、
/// 歌词照常,跟着播放页走;开关和原唱音量记在本机(模型和分离缓存也都在本机)。
///
/// 和卡拉OK共用分离模型、分离缓存与播放图里的人声消除单元(`AudioEngine.karaokeControl`)。
/// 舞台打开时伴唱先撤下自己挂的人声轨、不再碰那个单元(`karaokeWillStart`),舞台关上后接着来
/// (`karaokeDidStop`)。伴唱只在挂着人声轨时写那个单元,没挂时单元保持默认值。
///
/// 当前片段分离好、对齐上以后原唱在约 0.3 秒里淡出。分离要用 GPU,App 在后台时
/// 停着、回前台接着来,所以前台时提前分离接下来两首,锁屏听也能接上。规则在 Kit 的 `KaraokeSingAlongPolicy`。
@MainActor
@Observable
final class KaraokeSingAlong {

    private(set) var isEnabled: Bool
    private(set) var mix: KaraokeSingAlongMix
    private(set) var phase: KaraokeSingAlongPhase = .off
    /// `phase` 去掉进度:系统菜单读它,分离进度一点点涨时菜单不重建。
    private(set) var menuPhase: KaraokeSingAlongPhase = .off

    @ObservationIgnored private weak var player: AudioPlayerService?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var loopTask: Task<Void, Never>?
    /// 开着的卡拉OK舞台数;大于 0 时伴唱不碰消除单元。
    @ObservationIgnored private var karaokeHolds = 0
    /// 人声轨挂在消除单元上,伴唱此刻占着它。
    @ObservationIgnored private var ownsRenderControl = false
    /// AI 人声轨尚未就绪或不可用时,伴唱占着实时频谱人声消除作为即时消音与无缝桥接。
    @ObservationIgnored private var ownsSpectralReduction = false
    /// 播放页按住跟唱期间临时接管麦克风参考音高采样与伴唱压低比例。
    @ObservationIgnored private var capturesVocalForQuickSing = false
    @ObservationIgnored private var quickSingMixOverride: KaraokeSingAlongMix?
    @ObservationIgnored private var stemSongID: String?
    @ObservationIgnored private var stemTrack: KaraokeStemTrack?
    @ObservationIgnored private var retiredStems: [KaraokeStemTrack] = []
    @ObservationIgnored private var stemLoadTask: Task<Void, Never>?
    /// 关掉、换到放不了伴唱的歌时,原唱先淡回来,再把人声轨撤下。
    @ObservationIgnored private var fadeOutTask: Task<Void, Never>?
    @ObservationIgnored private var lockPolicy = KaraokeStemLockPolicy(tolerance: 2)
    @ObservationIgnored private var lockPolicyEpoch = -1
    @ObservationIgnored private var stemGain = KaraokeStemGainEstimator()
    @ObservationIgnored private var isAligning = false
    @ObservationIgnored private var lastAlignment: ContinuousClock.Instant?
    /// 伴唱自己发起的分离;跳过去不再要的就取消。卡拉OK舞台、为电视分离的不在这里,不会被取消。
    // crash-pattern: allow song-id-collection-property in-flight stem separation requests started by SingAlong (<= active + 1 prefetched)
    @ObservationIgnored private var requestedSongIDs: Set<String> = []
    // crash-pattern: allow song-id-collection-property songs whose unreadable stem file was retried once in this session
    @ObservationIgnored private var retriedSongIDs: Set<String> = []
    /// 人声轨文件读不出来的次数:第一次删掉重分,第二次就当这首分离失败。
    @ObservationIgnored private var loadFailures: [String: Int] = [:]
    @ObservationIgnored private var currentSongID: String?
    /// 这次启动以来放过歌,或者用户自己打开过伴唱、点过重试。在那之前不为恢复出来、停着的歌下载和分离。
    @ObservationIgnored private var hasReasonToSeparate = false
    @ObservationIgnored private var lastPrefetchCheck: ContinuousClock.Instant?
    @ObservationIgnored private var prefetchTask: Task<Void, Never>?
    @ObservationIgnored private var activityID: UUID?
    @ObservationIgnored private var publishedActivity: PlayerActivityStatus?
    /// 卡拉OK舞台「只听伴奏」交过来、舞台关上那一拍接上的人声轨。
    @ObservationIgnored private var pendingHandoff: StemHandoff?

    private init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isEnabled = defaults.bool(forKey: Self.enabledKey)
        mix = KaraokeSingAlongMix(stored: defaults.array(forKey: Self.mixKey) as? [Double],
                                  legacy: defaults.string(forKey: Self.levelKey))
    }
}

extension KaraokeSingAlong {
    static let shared = KaraokeSingAlong()

    static let enabledKey = "singAlongEnabled"
    static let levelKey = "singAlongVocalLevel"
    static let mixKey = "singAlongMix"
    /// 原唱淡入淡出的时长(秒)。卡拉OK舞台是一个渲染块里变完,跟手;伴唱是听歌,慢一点不突兀。
    private static let fadeDuration: Float = 0.3
    /// 提前分离接下来的歌,隔多久看一次。
    private static let prefetchCheckInterval: Duration = .seconds(5)

    /// 卡拉OK舞台「只听伴奏」交过来的人声轨:还挂在消除单元上,锁定(对齐结果)也还有效。
    struct StemHandoff {
        let track: KaraokeStemTrack
        let songID: String
        let lockPolicy: KaraokeStemLockPolicy
        let lockPolicyEpoch: Int
        let gain: KaraokeStemGainEstimator
    }

    /// 只在用到时才碰分离服务(它一建出来就去问托管资源包)。
    private var separation: KaraokeSeparationService { .shared }

    // MARK: 开关

    /// App 启动时接上播放器;上次开着就接着开。模型不在了(被删掉、被系统清掉)不自己去下,
    /// 开关回到关。
    func attach(_ player: AudioPlayerService) {
        self.player = player
        guard isEnabled else { return }
        // 问模型在不在要碰托管资源包,不放在启动的那一拍里。
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, self.isEnabled, self.loopTask == nil else { return }
            guard KaraokeSingAlongPolicy.staysEnabledAtLaunch(model: self.modelStatus) else {
                plog("🎤 SingAlong: the AI model is not on this device, turning off")
                self.store(enabled: false)
                return
            }
            self.startLoop()
        }
    }

    var modelStatus: KaraokeSingAlongModelStatus {
        switch separation.modelState {
        case .unsupportedSystem: .unsupportedSystem
        case .notDownloaded: .notDownloaded
        case .downloading(let fraction): .downloading(fraction)
        case .ready: .ready
        case .failed: .failed
        }
    }

    /// 模型尚未就绪时，调用方先展示下载按钮和大小，用户确认后再启用。
    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        if enabled {
            let model = modelStatus
            guard KaraokeSingAlongPolicy.canEnable(model: model) else { return }
            store(enabled: true)
            hasReasonToSeparate = true
            if KaraokeSingAlongPolicy.downloadsModelOnEnable(model) {
                separation.downloadModel()
            }
            player?.reconcilePlaybackGraphForSingAlong()
            startLoop()
            tick()
        } else {
            store(enabled: false)
            stopLoop()
            player?.reconcileAirPlaySampleBufferBackend()
        }
        plog("🎤 SingAlong: \(enabled ? "on" : "off") mix=\(mix.stored)")
    }

    /// 供播放页按住唱在录唱期间压低原唱并打开参考音高采样，结束时恢复用户原本的混音比例。
    func setQuickSingCapture(active: Bool, mixOverride: KaraokeSingAlongMix?) {
        capturesVocalForQuickSing = active
        quickSingMixOverride = active ? mixOverride : nil
        applyRenderSettings(adjustingMix: true)
    }

    private var effectiveMix: KaraokeSingAlongMix {
        quickSingMixOverride ?? mix
    }

    func setMix(_ value: KaraokeSingAlongMix) {
        guard value != mix else { return }
        mix = value
        applyRenderSettings(adjustingMix: true)
        defaults.set(value.stored, forKey: Self.mixKey)
        if let preset = value.preset { defaults.set(preset.rawValue, forKey: Self.levelKey) }
    }

    private func store(enabled: Bool) {
        isEnabled = enabled
        defaults.set(enabled, forKey: Self.enabledKey)
    }

    /// 菜单里的「重试」:模型没下下来就重下,这首没分离成就重分。
    func retry() {
        guard isEnabled, let player else { return }
        hasReasonToSeparate = true
        if separation.modelState == .failed {
            separation.downloadModel()
        } else if let song = player.currentSong {
            if (loadFailures[song.id] ?? 0) >= 2 {
                loadFailures[song.id] = nil
                separation.discardStem(for: song)
            }
            if separation.state(for: song) == .failed {
                requestSeparation(of: song)
            }
        }
        tick()
    }

    /// 「保留和声」换了分离模型、新模型就在本机:挂着的人声轨是换之前的模型分的,撤下来,
    /// 这一拍按新模型装上分好的或重新分离。分离服务已经停掉了正在分的歌。
    func separationModelDidChange() {
        if let handoff = pendingHandoff {
            pendingHandoff = nil
            drop(handoff)
        }
        guard isEnabled, karaokeHolds == 0 else { return }
        removeStem()
        requestedSongIDs.removeAll()
        retriedSongIDs.removeAll()
        loadFailures.removeAll()
        tick()
    }

    /// 为什么没成:模型下载或这首分离失败的原因。
    var failureReason: String? {
        switch menuPhase {
        case .modelFailed:
            return separation.modelFailureReason
        case .songFailed:
            return player?.currentSong.flatMap { separation.songFailureReasons[$0.id] }
        default:
            return nil
        }
    }

    // MARK: 卡拉OK舞台

    /// 卡拉OK舞台要接手消除单元:同一拍里先把伴唱的人声轨撤下,舞台再装自己的。
    func karaokeWillStart() {
        karaokeHolds += 1
        guard karaokeHolds == 1 else { return }
        prefetchTask?.cancel()
        prefetchTask = nil
        if let handoff = pendingHandoff {
            pendingHandoff = nil
            drop(handoff)
        }
        removeStem()
        releaseSpectralReduction()
        KaraokeQuickSingController.shared.stopForStageEntry()
        clearActivity()
        if isEnabled { setPhase(.yieldingToKaraoke) }
    }

    /// 舞台关了:开着伴唱就马上接回来,不等下一拍。
    func karaokeDidStop() {
        karaokeHolds = max(0, karaokeHolds - 1)
        guard karaokeHolds == 0 else { return }
        guard isEnabled else {
            if let handoff = pendingHandoff {
                pendingHandoff = nil
                drop(handoff)
            }
            return
        }
        tick()
    }

    /// 「只听伴奏」:舞台收尾前把人声轨交过来,舞台关上那一拍(`karaokeDidStop` 里的 `tick`)接上。
    func receiveStem(_ handoff: StemHandoff) {
        pendingHandoff = handoff
    }

    // MARK: 每一拍

    private func startLoop() {
        guard loopTask == nil else { return }
        loopTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let interval = self.tick()
                if self.player?.isPlaying == true {
                    try? await Task.sleep(for: interval)
                } else {
                    await self.waitForStateChangeWhileIdle()
                }
            }
        }
    }

    private func waitForStateChangeWhileIdle() async {
        guard isEnabled, let player, !player.isPlaying else { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumed = OSAllocatedUnfairLock(initialState: false)
                let resumeOnce: @Sendable () -> Void = {
                    let shouldResume = resumed.withLock { state -> Bool in
                        guard !state else { return false }
                        state = true
                        return true
                    }
                    if shouldResume { continuation.resume() }
                }
                withObservationTracking {
                    _ = self.isEnabled
                    _ = self.karaokeHolds
                    _ = player.isPlaying
                    _ = player.currentSong?.id
                    _ = self.separation.modelState
                    if let songID = player.currentSong?.id {
                        _ = self.separation.songStates[songID]
                    }
                } onChange: {
                    resumeOnce()
                }
                if Task.isCancelled || player.isPlaying || !self.isEnabled {
                    resumeOnce()
                }
            }
        } onCancel: {}
    }

    private func stopLoop() {
        loopTask?.cancel()
        loopTask = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        if let handoff = pendingHandoff {
            pendingHandoff = nil
            drop(handoff)
        }
        releaseRenderControl(fadingOut: true)
        releaseSpectralReduction()
        // 关掉以后,为伴唱发起、还没分完的分离不再占 GPU。
        cancelRequestedSeparations(keeping: [])
        currentSongID = nil
        lastPrefetchCheck = nil
        clearActivity()
        setPhase(.off)
    }

    /// 返回到下一拍的间隔:放着歌时 0.25 秒(换歌后尽快换上人声轨、没锁定时尽快对齐),
    /// 暂停时 1 秒。
    @discardableResult
    private func tick() -> Duration {
        guard isEnabled, let player else { return .seconds(1) }
        guard karaokeHolds == 0 else {
            setPhase(.yieldingToKaraoke)
            return .seconds(1)
        }
        let model = modelStatus
        if KaraokeSingAlongPolicy.turnsOff(model: model) {
            plog("🎤 SingAlong: the AI model was removed, turning off")
            setEnabled(false)
            return .seconds(1)
        }
        if player.isPlaying { hasReasonToSeparate = true }
        let song = player.currentSong
        if song?.id != currentSongID {
            currentSongID = song?.id
            songDidChange(player: player)
        }
        if player.isSystemAudioPlaybackActive {
            player.reconcilePlaybackGraphForSingAlong()
        }
        let availability = Self.availability(of: player)
        let wantsStem = KaraokeSingAlongPolicy.wantsStem(
            isEnabled: true,
            isKaraokeActive: false,
            availability: availability,
            model: model
        )
        let canReduceLocally = availability == .available && player.audioEngine.supportsKaraokeVocalReduction
        if let handoff = pendingHandoff {
            pendingHandoff = nil
            if wantsStem, handoff.songID == song?.id {
                adopt(handoff)
            } else {
                drop(handoff)
            }
        }
        if let song, wantsStem {
            updateStem(for: song, player: player)
        } else if !wantsStem {
            releaseRenderControl(fadingOut: true)
        }
        if !canReduceLocally {
            releaseSpectralReduction()
        } else if !ownsRenderControl {
            ownsSpectralReduction = true
        }
        applyRenderSettings()
        if player.isPlaying {
            alignIfDue(player: player)
        }

        let isStemLoaded = ownsRenderControl && fadeOutTask == nil && stemSongID != nil && stemSongID == song?.id
            && (stemTrack?.preview?.range.contains(Self.frame(in: player)) ?? true)
        let control = player.audioEngine.karaokeControl
        setPhase(KaraokeSingAlongPolicy.phase(
            isEnabled: true,
            isKaraokeActive: false,
            availability: availability,
            model: model,
            song: isStemLoaded ? nil : song.map(songStatus(of:)),
            hold: song.flatMap(hold(of:)),
            isStemLoaded: isStemLoaded,
            isStemLocked: isStemLoaded && control.isStemLocked,
            waitsForPlayback: !hasReasonToSeparate
        ))
        updateActivity(songID: song?.id)
        if player.isPlaying {
            prefetchIfDue(player: player)
        }
        return player.isPlaying ? .milliseconds(250) : .seconds(1)
    }

    private func setPhase(_ newPhase: KaraokeSingAlongPhase) {
        if phase != newPhase { phase = newPhase }
        let coarse = newPhase.withoutProgress
        if menuPhase != coarse { menuPhase = coarse }
    }

    /// 伴唱此刻能不能作用在正在放的东西上;卡拉OK舞台用它决定给不给「只听伴奏」。
    static func availability(of player: AudioPlayerService) -> KaraokeSingAlongAvailability {
        let song = player.currentSong
        let engine = player.audioEngine
        let isHighFidelity = player.outputMode(for: song) == .highFidelity
        // 效果图搭好了却没有消除单元(单元没装上):和系统播放器一样放不了伴唱。
        let lacksVocalUnit = !isHighFidelity && engine.outputFormat != nil && !engine.supportsKaraokeVocalReduction
        return KaraokeSingAlongAvailability.resolve(
            hasSong: song != nil,
            isSpokenWordOrRadio: player.currentItemIsSpokenWord || player.isLiveRadio || player.currentItemIsAmbient,
            isAppleMusic: player.isAppleMusicMode,
            isCasting: player.isCastingMode,
            isHighFidelityOutput: isHighFidelity,
            isSpatialAudio: engine.spatialAudioEnabled,
            isSystemPlayback: player.isSystemMediaPlaybackActive || lacksVocalUnit,
            isMedley: player.isMedleyActive
        )
    }

    private func songStatus(of song: Song) -> KaraokeSingAlongSongStatus {
        if (loadFailures[song.id] ?? 0) >= 2 { return .failed }
        switch separation.state(for: song) {
        case .idle: return .idle
        case .preparing: return .preparing
        case .separating(let fraction): return .separating(fraction)
        case .ready: return .ready
        case .unsupported: return .unsupported
        case .failed: return .failed
        }
    }

    private func hold(of song: Song) -> KaraokeSingAlongHold? {
        switch separation.holdReasons[song.id] {
        case .cooling?: .cooling
        case .background?: .background
        case nil: nil
        }
    }

    // MARK: 换歌

    private func songDidChange(player: AudioPlayerService) {
        let upcoming = player.nextSongsInQueue(count: KaraokeSingAlongPolicy.prefetchDepth)
        let current = player.currentSong.map { [$0] } ?? []
        // 跳过去的歌不再分离,省下 GPU 和流量。
        cancelRequestedSeparations(keeping: Set((current + upcoming).map(\.id)))
        prefetchTask?.cancel()
        prefetchTask = nil
        lastPrefetchCheck = nil
        let keeping = current + upcoming
        Task { @MainActor in
            await KaraokeSeparationService.shared.trimCache(
                maximumBytes: KaraokeSingAlongPolicy.stemCacheLimitBytes,
                keeping: keeping
            )
        }
    }

    private func cancelRequestedSeparations(keeping kept: Set<String>) {
        guard !requestedSongIDs.isEmpty else { return }
        for id in requestedSongIDs.subtracting(kept) {
            separation.cancel(id)
        }
        requestedSongIDs.formIntersection(kept)
    }

    /// 只记自己真正发起的:已经有人在分(卡拉OK舞台、为电视分离)的歌不算。
    private func requestSeparation(of song: Song) {
        guard let sourceManager = player?.sourceManager else { return }
        switch separation.state(for: song) {
        case .idle, .failed: break
        case .preparing, .separating, .ready, .unsupported: return
        }
        separation.prepare(song, sourceManager: sourceManager)
        if separation.state(for: song) == .preparing {
            requestedSongIDs.insert(song.id)
            plog("🎤 SingAlong: separating \(song.id.prefix(8))")
        }
    }

    // MARK: 人声轨

    private static func frame(in player: AudioPlayerService) -> Int {
        let time = player.interpolatedTime()
        guard time.isFinite, time >= 0, time <= KaraokeSeparationService.maximumDuration else { return 0 }
        return Int(time * KaraokeSeparationService.modelSampleRate)
    }

    func playbackFrame(for songID: String) -> Int? {
        guard isEnabled, karaokeHolds == 0, let player, player.isPlaying,
              player.currentSong?.id == songID, Self.availability(of: player) == .available else { return nil }
        return Self.frame(in: player)
    }

    private func updateStem(for song: Song, player: AudioPlayerService) {
        let graphRate = player.audioEngine.outputFormat?.sampleRate ?? 0
        if stemSongID != nil, stemSongID != song.id { removeStem() }
        if let track = stemTrack, graphRate > 0, !track.matches(graphSampleRate: graphRate) { removeStem() }
        if let track = stemTrack {
            cancelFadeOut()
            if track.preview == nil { return }
        }
        guard stemLoadTask == nil else { return }
        let status = songStatus(of: song)
        if status == .ready {
            guard graphRate > 0 else { return }
            loadStem(for: song, graphRate: graphRate)
            return
        }
        if case .separating = status {
            let frame = Self.frame(in: player)
            guard graphRate > 0, let preview = separation.preview(for: song.id, at: frame) else {
                if stemTrack != nil { removeStem() }
                return
            }
            if let current = stemTrack?.preview, current.url == preview.url, current.range.contains(frame) {
                let remaining = current.range.upperBound - frame
                if remaining > Int(2 * KaraokeSeparationService.modelSampleRate)
                    || preview.range.upperBound <= current.range.upperBound { return }
            }
            loadStem(for: song, graphRate: graphRate, preview: preview)
            return
        }
        if stemTrack != nil { removeStem() }
        switch KaraokeSingAlongPolicy.separationRequest(
            for: status,
            alreadyRetried: retriedSongIDs.contains(song.id),
            waitsForPlayback: !hasReasonToSeparate
        ) {
        case .start:
            requestSeparation(of: song)
        case .retry:
            retriedSongIDs.insert(song.id)
            plog("🎤 SingAlong: retrying failed separation once \(song.id.prefix(8))")
            requestSeparation(of: song)
        case .skip:
            break
        }
    }

    private func loadStem(for song: Song, graphRate: Double, preview: KaraokeStemFile.Preview? = nil) {
        stemSongID = song.id
        stemLoadTask = Task { @MainActor [weak self] in
            let track = await KaraokeSeparationService.shared.loadStem(for: song, graphSampleRate: graphRate, preview: preview)
            guard !Task.isCancelled, let self, self.stemSongID == song.id else { return }
            self.stemLoadTask = nil
            guard self.isEnabled, self.karaokeHolds == 0, let player = self.player,
                  player.currentSong?.id == song.id, let rate = player.audioEngine.outputFormat?.sampleRate,
                  abs(rate - graphRate) < 0.5 else {
                self.removeStem()
                return
            }
            if let preview {
                // A completed job moves the partial file. Allow the next tick to load
                // the final track; a stale window is never a corrupt cache entry.
                let frame = Self.frame(in: player)
                guard track != nil, preview.range.contains(frame),
                      self.separation.preview(for: song.id, at: frame)?.url == preview.url else { return }
            }
            guard let track else {
                // 文件读不出来:删掉重分一次;再读不出来就当这首分离失败,菜单里能重试。
                self.removeStem()
                let failures = (self.loadFailures[song.id] ?? 0) + 1
                self.loadFailures[song.id] = failures
                plog("⚠️ SingAlong: stem for \(song.id.prefix(8)) could not be read (\(failures))")
                KaraokeSeparationService.shared.discardStem(for: song)
                return
            }
            self.install(track, control: player.audioEngine.karaokeControl)
            plog("🎤 SingAlong: stem loaded \(song.id.prefix(8)) frames=\(track.frames) rate=\(Int(track.sampleRate))")
        }
    }

    /// 接上舞台交过来的人声轨:不重装、不推进对齐的轮次,舞台的锁定接着用,原唱不会先漏出来;
    /// 减去的量从舞台的人声音量在 0.3 秒里过渡到伴唱这一档。
    private func adopt(_ handoff: StemHandoff) {
        removeStem()
        ownsSpectralReduction = false
        stemTrack = handoff.track
        stemSongID = handoff.songID
        lockPolicy = handoff.lockPolicy
        lockPolicyEpoch = handoff.lockPolicyEpoch
        stemGain = handoff.gain
        lastAlignment = nil
        ownsRenderControl = true
        applyRenderSettings()
        let locked = player?.audioEngine.karaokeControl.isStemLocked ?? false
        plog("🎤 SingAlong: took over the karaoke stage's stem \(handoff.songID.prefix(8)) locked=\(locked)")
    }

    /// 交过来却用不上(换了歌、伴唱没开着、又开了一场卡拉OK):从消除单元上撤下,样本留一会儿。
    private func drop(_ handoff: StemHandoff) {
        if let control = player?.audioEngine.karaokeControl {
            control.installStem(nil)
            control.bridgesStem = false
            control.stemScale = 1
            control.stemFadeDuration = 0
            control.reduction = 1
        }
        retire(handoff.track)
    }

    private func retire(_ track: KaraokeStemTrack) {
        retiredStems.append(track)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.retiredStems.removeAll { $0 === track }
        }
    }

    private func install(_ track: KaraokeStemTrack, control: KaraokeRenderControl) {
        let previous = stemTrack
        let keepLock = previous?.preview != nil && control.isStemLocked
        stemTrack = track
        if !keepLock {
            let tolerance = abs(track.graphSampleRate - track.sampleRate) < 0.5
                ? 2
                : max(2, Int(ceil(track.graphSampleRate / track.sampleRate)) * 2)
            lockPolicy = KaraokeStemLockPolicy(tolerance: tolerance)
            stemGain.reset()
            lastAlignment = nil
        }
        ownsSpectralReduction = false
        control.isActive = false
        control.capturesVocal = capturesVocalForQuickSing
        control.stemBridge = .singAlong
        control.installStem(track, keepingAlignment: keepLock)
        if let previous { retire(previous) }
        ownsRenderControl = true
        applyRenderSettings()
    }

    /// 分离、对齐或人声轨过弱时由频谱消音接替，混音比例仍由用户控制。
    private func applyRenderSettings(adjustingMix: Bool = false) {
        guard let player else { return }
        let control = player.audioEngine.karaokeControl
        let currentMix = effectiveMix
        if ownsRenderControl, fadeOutTask == nil {
            ownsSpectralReduction = false
            control.isActive = false
            control.capturesVocal = capturesVocalForQuickSing
            control.stemBridge = .singAlong
            control.stemFadeDuration = adjustingMix && control.isStemLocked ? 0.035 : Self.fadeDuration
            control.reduction = Float(1 - currentMix.vocal)
            control.backingGain = Float(currentMix.backing)
            control.stemScale = Float(stemGain.scale(appliesTo: player))
        } else if ownsSpectralReduction, fadeOutTask == nil {
            control.isActive = true
            control.capturesVocal = capturesVocalForQuickSing
            control.bridgesStem = false
            control.stemFadeDuration = adjustingMix ? 0.035 : Self.fadeDuration
            control.reduction = Float(1 - currentMix.vocal)
            control.backingGain = Float(currentMix.backing)
        }
    }

    private func releaseSpectralReduction() {
        guard ownsSpectralReduction else { return }
        ownsSpectralReduction = false
        if let control = player?.audioEngine.karaokeControl, !ownsRenderControl {
            control.isActive = false
            control.capturesVocal = false
            control.bridgesStem = false
            control.backingGain = 1
        }
    }

    /// 不再挂人声轨:听歌时先让原唱淡回来再撤;换给卡拉OK舞台时立刻撤。
    private func releaseRenderControl(fadingOut: Bool) {
        stemLoadTask?.cancel()
        stemLoadTask = nil
        guard ownsRenderControl, let player else {
            stemSongID = nil
            return
        }
        guard fadingOut else {
            removeStem()
            return
        }
        guard fadeOutTask == nil else { return }
        let control = player.audioEngine.karaokeControl
        control.isActive = false
        control.bridgesStem = false
        control.capturesVocal = false
        control.stemFadeDuration = Self.fadeDuration
        control.reduction = 0
        control.backingGain = 1
        fadeOutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(Self.fadeDuration * 1000) + 150))
            guard !Task.isCancelled, let self else { return }
            self.fadeOutTask = nil
            self.removeStem()
        }
    }

    /// 淡出途中又要这首的人声轨(开关来回点、可用性闪了一下):接着用,下一次写设置时减回去。
    private func cancelFadeOut() {
        guard let task = fadeOutTask else { return }
        task.cancel()
        fadeOutTask = nil
    }

    private func removeStem() {
        fadeOutTask?.cancel()
        fadeOutTask = nil
        stemLoadTask?.cancel()
        stemLoadTask = nil
        if ownsRenderControl, let player {
            let control = player.audioEngine.karaokeControl
            // 先从渲染线程撤下,样本再留一会儿:可能有一个渲染周期已经拿着它的地址。
            control.installStem(nil)
            control.bridgesStem = false
            control.stemScale = 1
            control.stemFadeDuration = 0
            control.reduction = 1
        }
        ownsRenderControl = false
        if let track = stemTrack {
            retire(track)
        }
        stemTrack = nil
        stemSongID = nil
        lockPolicy.reset()
        stemGain.reset()
        lastAlignment = nil
    }

    // MARK: 对齐

    /// 和卡拉OK舞台同一套互相关对齐;没锁定时每 0.25 秒一次,锁定后每 2 秒复核一次。
    private func alignIfDue(player: AudioPlayerService) {
        guard ownsRenderControl, fadeOutTask == nil, !isAligning,
              let track = stemTrack, player.isPlaying else { return }
        let control = player.audioEngine.karaokeControl
        let epoch = control.currentEpoch
        if epoch != lockPolicyEpoch {
            lockPolicy.reset()
            lockPolicyEpoch = epoch
        }
        let interval = KaraokeSingAlongPolicy.alignmentInterval(
            isLocked: control.isStemLocked,
            needsGainEstimate: player.playbackSettings.replayGainEnabled && !stemGain.isSettled
        )
        let now = ContinuousClock.now
        if let last = lastAlignment, now - last < interval { return }
        let targetWindow = 8_192
        let graphRate = track.graphSampleRate
        let liveWindow = abs(graphRate - track.sampleRate) < 0.5
            ? targetWindow
            : min(control.inputRing.capacity / 2, max(targetWindow, Int((Double(targetWindow) * graphRate / track.sampleRate).rounded())))
        guard let live = control.inputRing.latestWindow(liveWindow) else { return }
        lastAlignment = now
        let rate = track.sampleRate
        let search = KaraokeStemAligner.searchWindow(
            playbackTime: player.interpolatedTime(),
            outputPresentationLatency: player.audioEngine.outputPresentationLatency,
            sampleRate: rate,
            windowLength: targetWindow,
            isLocked: control.isStemLocked
        )
        isAligning = true
        Task { @MainActor [weak self] in
            let result = await KaraokeStemAlignmentResult.compute(
                track: track,
                live: live.samples,
                liveSampleRate: graphRate,
                windowLength: targetWindow,
                predictedIndex: search.predictedIndex,
                radius: search.radius
            )
            guard let self else { return }
            self.isAligning = false
            guard self.stemTrack === track,
                  control.currentEpoch == epoch,
                  let result,
                  result.match.confidence >= KaraokeStemAligner.lockConfidence else { return }
            let matchedGraphIndex = abs(graphRate - rate) < 0.5
                ? result.match.stemIndex
                : Int((Double(result.match.stemIndex) * graphRate / rate).rounded())
            let delta = matchedGraphIndex - (live.endIndex - liveWindow)
            if let adopted = self.lockPolicy.record(delta: delta) {
                control.publishLock(delta: adopted, epoch: epoch)
                plog("🎤 SingAlong: stem locked delta=\(adopted) confidence=\(String(format: "%.2f", result.match.confidence))")
            }
            if let gain = result.gain, delta == self.lockPolicy.lockedDelta {
                self.stemGain.record(gain)
                self.applyRenderSettings()
            }
        }
    }

    // MARK: 提前分离

    /// 前台、设备不热、没开低电量模式时,把接下来的歌先分离好;一次只备一首,
    /// 只备文件已经在本机的(本地源,或已经缓存下来的),不为提前分离整首下载。
    private func prefetchIfDue(player: AudioPlayerService) {
        guard prefetchTask == nil, let sourceManager = player.sourceManager else { return }
        let now = ContinuousClock.now
        if let last = lastPrefetchCheck, now - last < Self.prefetchCheckInterval { return }
        lastPrefetchCheck = now
        let thermal = ProcessInfo.processInfo.thermalState
        guard KaraokeSingAlongPolicy.prefetchesUpcoming(
            current: phase,
            isForeground: Self.isForeground,
            isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            isHot: thermal == .serious || thermal == .critical
        ), !hasSeparationInFlight else { return }
        let depth = KaraokeSingAlongPolicy.prefetchDepth
        guard let next = player.nextSongsInQueue(count: depth).first(where: { song in
            song.sourceID != AppleMusicLibraryService.systemSourceID
                && !SpokenWordStore.shared.isSpokenWord(song)
                && song.duration <= KaraokeSeparationService.maximumDuration
                && !KaraokeCompanionPolicy.isInstrumental(KaraokeSession.companionCandidate(song))
                && songStatus(of: song) == .idle
        }) else { return }
        prefetchTask = Task { @MainActor [weak self] in
            var isOnDevice = await KaraokeSeparationService.isReadableWithoutDownload(sourceManager.directLocalFileURL(for: next))
            if !isOnDevice {
                isOnDevice = await sourceManager.cachedURLForBackgroundRead(for: next) != nil
            }
            guard !Task.isCancelled, let self else { return }
            self.prefetchTask = nil
            guard isOnDevice, self.isEnabled, self.karaokeHolds == 0,
                  self.player?.nextSongsInQueue(count: depth).contains(where: { $0.id == next.id }) == true,
                  self.songStatus(of: next) == .idle else { return }
            plog("🎤 SingAlong: separating upcoming \(next.id.prefix(8)) ahead")
            self.requestSeparation(of: next)
        }
    }

    private var hasSeparationInFlight: Bool {
        requestedSongIDs.contains { id in
            switch separation.songStates[id] {
            case .preparing?, .separating?: true
            default: false
            }
        }
    }

    private static var isForeground: Bool {
        #if canImport(UIKit)
        UIApplication.shared.applicationState == .active
        #else
        true
        #endif
    }

    // MARK: 播放页底部的进度

    /// 分离、下载模型时在播放页底部那行写「伴唱准备中」和进度:用户开着伴唱却还听到原唱,
    /// 得看得出是在准备、不是没起作用。起作用以后就不再占地方。
    private func updateActivity(songID: String?) {
        let progress: Double?
        switch phase {
        // 分离完了、正在装人声轨:一转眼的事(没在放时要等播放图搭好),不挂。
        case .preparing(let fraction, _) where fraction != 1:
            progress = fraction
        case .downloadingModel(let fraction):
            progress = fraction
        default:
            clearActivity()
            return
        }
        let id = activityID ?? UUID()
        activityID = id
        let status = PlayerActivityStatus(
            id: id,
            songID: songID,
            title: String(localized: "sing_along_activity_preparing"),
            progress: progress
        )
        guard status != publishedActivity else { return }
        publishedActivity = status
        PlayerActivityStore.shared.publish(status)
    }

    private func clearActivity() {
        guard let id = activityID else { return }
        PlayerActivityStore.shared.remove(id)
        activityID = nil
        publishedActivity = nil
    }
}

extension KaraokeStemGainEstimator {
    /// 减人声轨时乘的比例。不开 ReplayGain 时消除单元之前的音量本来就是 1。开着时用播放器实际
    /// 加在消除单元之前的增益(`AudioPlayerService.karaokeStemProgramGain`),拿不到时才用对齐估计:
    /// 遮罩分离的人声轨带着和伴奏相关的串音,最小二乘估计偏大,减多了原唱反而更响。
    func scale(replayGainEnabled: Bool, exactGain: Float?) -> Double {
        guard replayGainEnabled else { return 1 }
        return exactGain.map { Double($0) } ?? scale
    }
}
