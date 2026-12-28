#if os(iOS)
import AVFoundation
import Foundation
import Observation
import PrimuseKit

/// 混音里的一路:哪一段声音、显示的名字、这一路的音量。
struct AmbientSoundMixerChannel: Identifiable, Equatable, Sendable {
    let songID: String
    let title: String
    var volume: Float

    var id: String { songID }
}

/// 混音器放一路声音用的播放器。正式用 `AmbientSoundFileVoice`(循环播放一个本地文件)。
@MainActor
protocol AmbientSoundMixerVoice: AnyObject {
    var volume: Float { get set }
    var isPlaying: Bool { get }
    @discardableResult func play() -> Bool
    func pause()
    func stop()
}

/// 混音器要和它互斥的主播放器:混音开始放时它停下,它重新出声时混音停下。
@MainActor
protocol AmbientSoundMixerPrimaryPlayback: AnyObject {
    var isPlaying: Bool { get }
    var isLoading: Bool { get }
    func pauseForAmbientMixer()
}

/// 系统的音频中断(来电、闹钟、别的 App 占用声音)。
enum AmbientSoundMixerInterruption: Equatable, Sendable {
    case began
    case ended(shouldResume: Bool)
}

/// 放一份存下的混音的结果。
enum AmbientSoundMixLoadResult: Equatable, Sendable {
    /// 换上了;另有 `skippedCount` 段曲库里没了或本机打不开,没放。
    case played(skippedCount: Int)
    /// 一段都放不了,原来的混音没动。
    case noneAvailable
    /// 还没换上就被停掉、换成别的或关掉了。
    case cancelled
}

/// 环境音混音:同时循环放几段本机上的环境音,每段单独调音量,可以一起暂停、接着放或全部停掉。
///
/// - 归 App 管(`shared`),不归混音页:关掉混音页、离开环境音页都接着放,跟音乐一样在后台出声;
///   要停得点「停止混音」(混音页或环境音页上那张卡)。
/// - 只放本机上直接打得开的整段文件(见 `AmbientSoundMixerLocalFiles`),不下载、不放远程媒体;
///   找不到的段记进 `lastUnavailableSongID`,主播放器的队列不动。
/// - 和主播放器互斥:混音开始出声时先暂停主播放器;主播放器重新出声时混音暂停。
/// - 跟着主播放器的睡眠定时走(`SleepTimerSignal`):最后一段跟音乐同一条曲线渐弱,到点暂停(不清空)。
/// - 音频会话归 App 的 `AudioSessionManager` 管:这里只请它激活,不改类别、不停用会话。
/// - 中断开始时暂停;中断结束时只有系统建议恢复、而且中断前确实在放才接着放。
/// - `close()` 之后停掉并释放所有播放器,注销通知,之后的操作都不再生效(App 的那一个不关)。
@MainActor
@Observable
final class AmbientSoundMixer {
    /// 正在混的几路,按加入的顺序。
    private(set) var channels: [AmbientSoundMixerChannel] = []
    /// 混音这边是不是在出声(暂停、被中断、被主播放器接走时都是 false)。
    private(set) var isPlaying = false
    /// 正在找本机文件的段:段 id → 这一次请求的标记(移除或停掉后晚到的结果按标记丢掉)。
    private(set) var pendingRequests: [String: UUID] = [:]
    /// 只在最近一次打开失败的声音旁标出错误。
    private(set) var lastUnavailableSongID: String?
    /// 现在这份混音来自哪份存下的混音(放的那份,或刚存成的那份);混音页据此给「更新」。清空后为 nil。
    private(set) var loadedMixID: String?
    /// 正在找文件、准备换上的那份存下的混音。
    private(set) var loadingMixID: String?
    /// 是否允许环境音混音与常规音乐/有声书同时叠播。
    private(set) var playsAlongsideMusic: Bool
    /// 混音器的独立总音量（0...1），与主播放器音量解耦。
    private(set) var masterVolume: Float
    @ObservationIgnored private(set) var isClosed = false
    @ObservationIgnored private let defaults: UserDefaults?

    @ObservationIgnored private var voices: [String: any AmbientSoundMixerVoice] = [:]
    @ObservationIgnored private weak var primary: (any AmbientSoundMixerPrimaryPlayback)?
    @ObservationIgnored private let resolveLocalFile: @MainActor (Song) async -> URL?
    @ObservationIgnored private let makeVoice: @MainActor (URL) throws -> any AmbientSoundMixerVoice
    @ObservationIgnored private let activateSession: @MainActor () -> Bool
    @ObservationIgnored private let observers = AmbientSoundMixerObservers()
    @ObservationIgnored private var isInterrupted = false
    @ObservationIgnored private var resumesAfterInterruption = false
    /// 换上存下的混音那一次的标记:停掉、换另一份之后,晚到的结果按它丢掉。
    @ObservationIgnored private var mixLoadToken: UUID?
    /// 睡眠定时渐弱时每路音量再乘的比例;不在渐弱时是 1。各路自己的音量(`channels`)不跟着变。
    @ObservationIgnored private var sleepFadeLevel: Float = 1

    init(
        primary: (any AmbientSoundMixerPrimaryPlayback)?,
        resolveLocalFile: @escaping @MainActor (Song) async -> URL?,
        makeVoice: @escaping @MainActor (URL) throws -> any AmbientSoundMixerVoice,
        activateSession: @escaping @MainActor () -> Bool,
        defaults: UserDefaults? = nil,
        playsAlongsideMusic: Bool? = nil,
        masterVolume: Float? = nil
    ) {
        self.primary = primary
        self.resolveLocalFile = resolveLocalFile
        self.makeVoice = makeVoice
        self.activateSession = activateSession
        self.defaults = defaults
        self.playsAlongsideMusic = playsAlongsideMusic
            ?? defaults.map { AmbientSoundPreferences.playsAlongsideMusic(in: $0) }
            ?? AmbientSoundPreferences.defaultPlaysAlongsideMusic
        let initialMaster = masterVolume
            ?? defaults.map { AmbientSoundPreferences.masterVolume(in: $0) }
            ?? AmbientSoundPreferences.defaultMasterVolume
        self.masterVolume = initialMaster.isFinite ? min(max(initialMaster, 0), 1) : 1
        observeSystemInterruptions()
        observePrimaryPlayback()
        observeSleepTimer()
    }
}

extension AmbientSoundMixer {
    /// 一次最多混几路。每路是一个边读边解的文件播放器,再多既听不出层次,也白占解码和内存。
    nonisolated static let maximumChannels = AmbientSoundMixLibrary.maximumTracksPerMix
    /// 新加的一路先放到这个音量,叠上几路也不会一下子太响。
    nonisolated static let defaultVolume: Float = AmbientSoundMixLibrary.defaultTrackVolume

    /// App 里的混音器,第一次用到时才建。混音页、环境音页只是打开它、改它,关掉页面它接着放。
    static let shared: AmbientSoundMixer = .live(
        sourceManager: AppServices.shared.sourceManager,
        player: AppServices.shared.playerService
    )

    /// App 里用的混音器:文件来自 `AmbientSoundMixerLocalFiles`,会话请 `AudioSessionManager` 激活。
    static func live(sourceManager: SourceManager, player: AudioPlayerService) -> AmbientSoundMixer {
        AmbientSoundMixer(
            primary: player,
            resolveLocalFile: { song in
                await AmbientSoundMixerLocalFiles.url(for: song, sourceManager: sourceManager)
            },
            makeVoice: { url in try AmbientSoundFileVoice(url: url) },
            activateSession: { AudioSessionManager.shared.activatePlaybackSession() },
            defaults: .standard
        )
    }

    func setPlaysAlongsideMusic(_ enabled: Bool) {
        guard !isClosed, playsAlongsideMusic != enabled else { return }
        playsAlongsideMusic = enabled
        if let defaults {
            AmbientSoundPreferences.setPlaysAlongsideMusic(enabled, in: defaults)
        }
        if !enabled, primary?.isPlaying == true, isPlaying {
            pause()
        }
    }

    func setMasterVolume(_ volume: Float) {
        guard !isClosed, volume.isFinite else { return }
        let clamped = min(max(volume, 0), 1)
        masterVolume = clamped
        if let defaults {
            AmbientSoundPreferences.setMasterVolume(clamped, in: defaults)
        }
        applyVolumes()
    }

    /// 还能不能再加一路(找文件中的也占位置)。
    var canAddMore: Bool {
        !isClosed && channels.count + pendingRequests.count < Self.maximumChannels
    }

    func isMixing(_ songID: String) -> Bool {
        channels.contains { $0.songID == songID }
    }

    func isPending(_ songID: String) -> Bool {
        pendingRequests[songID] != nil
    }

    /// 把一段加进混音:先在本机找文件,找到就循环放、和已有的几路一起出声;找不到记为不可用。
    func add(_ song: Song) async {
        guard !isClosed, !isMixing(song.id), !isPending(song.id), canAddMore else { return }
        guard AmbientSoundMixerLocalFiles.isMixable(song) else {
            lastUnavailableSongID = song.id
            return
        }
        let token = UUID()
        pendingRequests[song.id] = token
        let url = await resolveLocalFile(song)
        guard !isClosed, pendingRequests[song.id] == token else { return }
        pendingRequests[song.id] = nil
        let voice: any AmbientSoundMixerVoice
        do {
            guard let url else {
                lastUnavailableSongID = song.id
                return
            }
            voice = try makeVoice(url)
        } catch {
            plog("Ambient mixer could not open a local sound: \(error.localizedDescription)")
            lastUnavailableSongID = song.id
            return
        }
        if lastUnavailableSongID == song.id { lastUnavailableSongID = nil }
        voice.volume = AmbientSoundPreferences.effectiveVoiceVolume(
            channelVolume: Self.defaultVolume, masterVolume: masterVolume, sleepFade: sleepFadeLevel
        )
        voices[song.id] = voice
        channels.append(AmbientSoundMixerChannel(songID: song.id, title: song.title, volume: Self.defaultVolume))
        // 中断期间加的先不出声,等中断结束或用户点播放。
        guard !isInterrupted else { return }
        startPlayback()
    }

    /// 移出一路(找文件中的也取消)。最后一路移走后混音就停了,也不再算哪份存下的混音。
    func remove(_ songID: String) {
        pendingRequests[songID] = nil
        voices.removeValue(forKey: songID)?.stop()
        channels.removeAll { $0.songID == songID }
        if channels.isEmpty {
            isPlaying = false
            resumesAfterInterruption = false
            loadedMixID = nil
        }
    }

    /// 单独调一路的音量(0…1),不影响别的几路。
    func setVolume(_ volume: Float, for songID: String) {
        guard volume.isFinite, let index = channels.firstIndex(where: { $0.songID == songID }) else { return }
        let clamped = min(max(volume, 0), 1)
        channels[index].volume = clamped
        voices[songID]?.volume = AmbientSoundPreferences.effectiveVoiceVolume(
            channelVolume: clamped, masterVolume: masterVolume, sleepFade: sleepFadeLevel
        )
    }

    /// 放一份存下的混音:先按存下的顺序在本机找每段的文件(`songs` 里没有的段、本机找不到或打不开的段跳过),
    /// 一段都放不了时原来的混音不动;能放就换掉原来的混音,各段按存下的音量一起出声。
    /// - Parameter songs: 按 id 从曲库取回的歌(曲库里已经没了的段不在里面)。
    @discardableResult
    func play(_ mix: AmbientSoundMix, songs: [Song]) async -> AmbientSoundMixLoadResult {
        guard !isClosed else { return .cancelled }
        let token = UUID()
        mixLoadToken = token
        loadingMixID = mix.id
        defer {
            if mixLoadToken == token {
                mixLoadToken = nil
                loadingMixID = nil
            }
        }
        let tracks = AmbientSoundMixLibrary.sanitized(mix.tracks)
        var prepared: [(song: Song, voice: any AmbientSoundMixerVoice, volume: Float)] = []
        for track in tracks {
            guard let song = songs.first(where: { $0.id == track.songID }),
                  AmbientSoundMixerLocalFiles.isMixable(song) else { continue }
            let url = await resolveLocalFile(song)
            guard !isClosed, mixLoadToken == token else { return .cancelled }
            guard let url else { continue }
            do {
                let voice = try makeVoice(url)
                prepared.append((song: song, voice: voice, volume: track.volume))
            } catch {
                plog("Ambient mixer could not open a sound of a saved mix: \(error.localizedDescription)")
            }
        }
        guard !prepared.isEmpty else { return .noneAvailable }
        clearChannels()
        for item in prepared {
            item.voice.volume = AmbientSoundPreferences.effectiveVoiceVolume(
                channelVolume: item.volume, masterVolume: masterVolume, sleepFade: sleepFadeLevel
            )
            voices[item.song.id] = item.voice
            channels.append(AmbientSoundMixerChannel(songID: item.song.id, title: item.song.title, volume: item.volume))
        }
        loadedMixID = mix.id
        lastUnavailableSongID = nil
        // 中断期间换上的先不出声,等中断结束或用户点播放。
        if !isInterrupted {
            startPlayback()
        }
        return .played(skippedCount: tracks.count - prepared.count)
    }

    /// 现在这份混音刚存成了 `id` 那一份:之后再存就给「更新」。
    func adoptSavedMix(id: String) {
        guard !isClosed, !channels.isEmpty else { return }
        loadedMixID = id
    }

    /// 混音页关上了:混音接着放;只把「无法播放」的标记收起来,下次打开不再挂着旧的。
    func mixerPageDidClose() {
        lastUnavailableSongID = nil
    }

    func togglePlayback() {
        if isPlaying {
            pause()
        } else {
            resume()
        }
    }

    /// 接着放。主播放器在放(或正在起播)就先让它暂停,两边不同时出声。
    func resume() {
        startPlayback()
    }

    func pause() {
        for voice in voices.values { voice.pause() }
        isPlaying = false
        resumesAfterInterruption = false
    }

    /// 全部停掉、清空(正在换上的存下的混音也不换了),页面还开着可以重新挑。
    func stop() {
        cancelMixLoad()
        clearChannels()
    }

    /// 停掉并释放所有播放器,注销通知。之后的调用都不再生效。App 里的那一个(`shared`)不关。
    func close() {
        guard !isClosed else { return }
        stop()
        isClosed = true
        isInterrupted = false
        lastUnavailableSongID = nil
        observers.removeAll()
    }

    func handleInterruption(_ event: AmbientSoundMixerInterruption) {
        guard !isClosed else { return }
        switch event {
        case .began:
            isInterrupted = true
            guard isPlaying else { return }
            for voice in voices.values { voice.pause() }
            isPlaying = false
            resumesAfterInterruption = true
        case .ended(let shouldResume):
            isInterrupted = false
            let resumes = resumesAfterInterruption
            resumesAfterInterruption = false
            // 系统的「建议恢复」只是允许,还得是中断前在放、未开启叠播时主播放器没有接着出声。
            guard shouldResume, resumes, playsAlongsideMusic || primary?.isPlaying != true else { return }
            startPlayback()
        }
    }

    /// 主播放器重新出声:未开启叠播时混音停下(也不再在中断结束后自己接着放)。
    func primaryPlaybackDidChange() {
        guard !isClosed, !playsAlongsideMusic, primary?.isPlaying == true, isPlaying || resumesAfterInterruption else { return }
        pause()
    }

    /// 睡眠定时渐弱到 `level`:每路跟着音乐的同一条曲线变小;1 是还原(定时在渐弱中被取消、延长)。
    func followSleepTimerFade(_ level: Float) {
        guard !isClosed, level.isFinite else { return }
        sleepFadeLevel = min(max(level, 0), 1)
        applyVolumes()
    }

    /// 睡眠定时到点:混音跟音乐同一刻停下。只暂停、不清空,醒来点一下接着放;音量还原,
    /// 中断结束后也不自己接着放;正在找的段和正在换上的混音不再出声。
    func sleepTimerDidRunOut() {
        guard !isClosed else { return }
        cancelMixLoad()
        pendingRequests.removeAll()
        if isPlaying || resumesAfterInterruption {
            pause()
        }
        sleepFadeLevel = 1
        applyVolumes()
    }

    private func applyVolumes() {
        for channel in channels {
            voices[channel.songID]?.volume = AmbientSoundPreferences.effectiveVoiceVolume(
                channelVolume: channel.volume, masterVolume: masterVolume, sleepFade: sleepFadeLevel
            )
        }
    }

    private func cancelMixLoad() {
        mixLoadToken = nil
        loadingMixID = nil
    }

    private func clearChannels() {
        pendingRequests.removeAll()
        let stopped = voices
        voices.removeAll()
        for voice in stopped.values { voice.stop() }
        channels.removeAll()
        loadedMixID = nil
        isPlaying = false
        resumesAfterInterruption = false
    }

    @discardableResult
    private func startPlayback() -> Bool {
        guard !isClosed, !channels.isEmpty else { return false }
        if !isPlaying {
            guard activateSession() else { return false }
        }
        if !playsAlongsideMusic, let primary, primary.isPlaying || primary.isLoading {
            primary.pauseForAmbientMixer()
        }
        var started = false
        for channel in channels {
            if voices[channel.songID]?.play() == true {
                started = true
            }
        }
        isPlaying = started
        if started {
            isInterrupted = false
            resumesAfterInterruption = false
        }
        return started
    }

    private func observePrimaryPlayback() {
        guard !isClosed, let primary else { return }
        withObservationTracking {
            _ = primary.isPlaying
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isClosed else { return }
                self.primaryPlaybackDidChange()
                self.observePrimaryPlayback()
            }
        }
    }

    private func observeSystemInterruptions() {
        let session = AVAudioSession.sharedInstance()
        for name in AmbientSoundMixerInterruption.notificationNames {
            let token = NotificationCenter.default.addObserver(
                forName: name, object: session, queue: nil
            ) { [weak self] notification in
                guard let event = AmbientSoundMixerInterruption(notification) else { return }
                Task { @MainActor [weak self] in
                    self?.handleInterruption(event)
                }
            }
            observers.add(token)
        }
    }

    /// 只听自己那个主播放器的睡眠定时。定时在主线程上同步发通知,这里当场处理,渐弱和到点不会错序。
    private func observeSleepTimer() {
        guard let primary else { return }
        let center = NotificationCenter.default
        let fade = center.addObserver(forName: SleepTimerSignal.fade, object: primary, queue: nil) { [weak self] notification in
            guard let level = SleepTimerSignal.level(in: notification) else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.followSleepTimerFade(level) }
            } else {
                Task { @MainActor in self?.followSleepTimerFade(level) }
            }
        }
        observers.add(fade)
        let ranOut = center.addObserver(forName: SleepTimerSignal.ranOut, object: primary, queue: nil) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.sleepTimerDidRunOut() }
            } else {
                Task { @MainActor in self?.sleepTimerDidRunOut() }
            }
        }
        observers.add(ranOut)
    }
}

extension AmbientSoundMixerInterruption {
    /// 和 `AudioSessionManager` 听同一组通知:iOS 27 起是停用和恢复建议,之前是中断通知。
    static var notificationNames: [Notification.Name] {
        if #available(iOS 27.0, *) {
            return [AVAudioSession.didBecomeInactiveNotification, AVAudioSession.resumptionRecommendationNotification]
        }
        return [AVAudioSession.interruptionNotification]
    }

    init?(_ notification: Notification) {
        guard let userInfo = notification.userInfo else { return nil }
        if #available(iOS 27.0, *) {
            switch notification.name {
            case AVAudioSession.didBecomeInactiveNotification:
                guard let context = userInfo[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext,
                      context.source == .system else { return nil }
                self = .began
                return
            case AVAudioSession.resumptionRecommendationNotification:
                guard let context = userInfo[AVAudioSession.resumptionContextKey]
                    as? AVAudioSession.ResumptionContext else { return nil }
                self = .ended(shouldResume: context.recommendation == .shouldResume)
                return
            default:
                break
            }
        }
        guard notification.name == AVAudioSession.interruptionNotification,
              let rawType = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return nil }
        switch type {
        case .began:
            self = .began
        case .ended:
            let options = AVAudioSession.InterruptionOptions(
                rawValue: userInfo[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            )
            self = .ended(shouldResume: options.contains(.shouldResume))
        @unknown default:
            return nil
        }
    }
}

/// 混音能放哪些文件:本地源自己的文件(`directLocalFileURL`,打开不产生任何传输),
/// iCloud 里还没下载到本机的不算。CUE 分轨、光盘镜像分轨、流地址整段放会放错,也不算。不为混音下载任何东西。
enum AmbientSoundMixerLocalFiles {
    nonisolated static func isMixable(_ song: Song) -> Bool {
        !song.isStreamDescriptor && !song.isCueTrack && !song.isDiscImageTrack
    }

    @MainActor
    static func url(for song: Song, sourceManager: SourceManager) async -> URL? {
        guard isMixable(song),
              let url = await sourceManager.directLocalFileURL(for: song),
              url.isFileURL,
              !(await UbiquitousPlaybackFile.needsDownload(url)) else { return nil }
        return url
    }
}

/// 一路循环播放的本地文件:系统文件播放器边读边解,不把整段解进内存;不碰音频会话。
@MainActor
final class AmbientSoundFileVoice: AmbientSoundMixerVoice {
    private let player: AVAudioPlayer

    init(url: URL) throws {
        let player = try AVAudioPlayer(contentsOf: url)
        player.numberOfLoops = -1
        player.prepareToPlay()
        self.player = player
    }

    var volume: Float {
        get { player.volume }
        set { player.volume = newValue }
    }

    var isPlaying: Bool { player.isPlaying }

    var loopsIndefinitely: Bool { player.numberOfLoops < 0 }

    var currentTime: TimeInterval { player.currentTime }

    @discardableResult
    func play() -> Bool { player.play() }

    func pause() { player.pause() }

    func stop() { player.stop() }
}

extension AudioPlayerService: AmbientSoundMixerPrimaryPlayback {
    func pauseForAmbientMixer() {
        pause()
    }
}

/// 混音器登记的系统通知;关掉或释放混音器时一并注销。
private final class AmbientSoundMixerObservers: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [any NSObjectProtocol] = []

    func add(_ token: any NSObjectProtocol) {
        lock.withLock { tokens.append(token) }
    }

    func removeAll() {
        let removed: [any NSObjectProtocol] = lock.withLock {
            let current = tokens
            tokens.removeAll()
            return current
        }
        for token in removed {
            NotificationCenter.default.removeObserver(token)
        }
    }

    deinit {
        removeAll()
    }
}

/// 存下来的环境音混音(环境音页上混音器下面那一排,#636)。
///
/// 和均衡器的命名预设一样:整份存在本机 UserDefaults 的一个 JSON 里(`AmbientSoundMixLibrary.storageKey`),
/// 随「导出设置」备份、导入(`OfflineSettingsCatalog`),不经 iCloud 同步。只记歌曲 id 和音量。
@MainActor
@Observable
final class AmbientSoundMixStore {
    private(set) var library: AmbientSoundMixLibrary
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        library = AmbientSoundMixLibrary.decode(defaults.data(forKey: AmbientSoundMixLibrary.storageKey))
    }
}

extension AmbientSoundMixStore {
    static let shared = AmbientSoundMixStore()

    var mixes: [AmbientSoundMix] { library.mixes }

    var canSaveNew: Bool { library.canAddMore }

    func mix(id: String?) -> AmbientSoundMix? {
        guard let id else { return nil }
        return library.mix(id: id)
    }

    /// 存新混音时名字框里先填的名字(「我的混音 1」……跳过已经用了的编号)。
    var suggestedName: String {
        library.suggestedName(format: String(localized: "ambient_mix_default_name_format"))
    }

    /// 把混音器里现在的几段存成一份新的混音,返回它;名字为空、一段都没有、份数到上限时返回 nil。
    @discardableResult
    func save(named name: String, channels: [AmbientSoundMixerChannel]) -> AmbientSoundMix? {
        guard let mix = library.add(named: name, tracks: Self.tracks(channels)) else { return nil }
        persist()
        return mix
    }

    /// 用混音器里现在的几段换掉 `id` 那一份(名字不变)。
    @discardableResult
    func update(id: String, channels: [AmbientSoundMixerChannel]) -> Bool {
        guard library.update(id: id, tracks: Self.tracks(channels)) else { return false }
        persist()
        return true
    }

    @discardableResult
    func rename(id: String, to name: String) -> Bool {
        guard library.rename(id: id, to: name) else { return false }
        persist()
        return true
    }

    func delete(id: String) {
        guard library.mix(id: id) != nil else { return }
        library.remove(id: id)
        persist()
    }

    /// 混音器里现在的几段和 `mix` 存下的一样(段、顺序、音量):「更新」没有东西可存。
    func isUnchanged(_ mix: AmbientSoundMix, channels: [AmbientSoundMixerChannel]) -> Bool {
        mix.hasSameTracks(as: Self.tracks(channels))
    }

    /// 导入设置备份之后,按刚写进去的值重读。
    func reloadAfterOfflineImport() {
        library = AmbientSoundMixLibrary.decode(defaults.data(forKey: AmbientSoundMixLibrary.storageKey))
    }

    private static func tracks(_ channels: [AmbientSoundMixerChannel]) -> [AmbientSoundMix.Track] {
        channels.map { AmbientSoundMix.Track(songID: $0.songID, volume: $0.volume) }
    }

    private func persist() {
        if library.mixes.isEmpty {
            defaults.removeObject(forKey: AmbientSoundMixLibrary.storageKey)
        } else if let data = library.encoded() {
            defaults.set(data, forKey: AmbientSoundMixLibrary.storageKey)
        }
    }
}
#endif
