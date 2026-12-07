#if os(tvOS)
import Accelerate
import AVFoundation
import Foundation
import MediaPlayer
import MediaToolbox
import Observation
import Network
import os.lock
import PrimuseKit

private enum TVSpectrumConfiguration {
    /// 电视面板一排要排 130 多根柱子。32 带时一个频段被摊成四根等高的柱子,
    /// 波形糊成色块;1024 点 FFT 有 512 个 bin,96 带仍是每带多个 bin。
    static let bandCount = 96
    static let windowSize = 1024
    /// 时间平滑系数是按原来 40 ms 一次的轮询调出来的, 分析更勤时按真实间隔折算。
    static let smoothingReferenceInterval: TimeInterval = 0.04
}

enum TVPlaybackInput: CaseIterable, Equatable, Sendable {
    case direction, focusChanged, menu, modalDismissed, systemPlay, systemPause, systemToggle
}

enum TVPlaybackRoutingAction: Equatable, Sendable {
    case none, resume, pause, toggle
}

enum TVPlaybackCommandOwner: Equatable, Sendable {
    case swiftUIForeground, mediaRemoteCommandCenter
}

enum TVPlaybackCommandRoutingPolicy {
    static let foregroundOwner: TVPlaybackCommandOwner = .swiftUIForeground
    static let externalOwner: TVPlaybackCommandOwner = .mediaRemoteCommandCenter

    static func action(for input: TVPlaybackInput) -> TVPlaybackRoutingAction {
        switch input {
        case .systemPlay: return .resume
        case .systemPause: return .pause
        case .systemToggle: return .toggle
        case .direction, .focusChanged, .menu, .modalDismissed: return .none
        }
    }
}

/// tvOS 真实音频播放引擎 —— AVPlayer + AVAudioSession + Now Playing Info / 遥控中心。
/// 只播纯 https 流(由 PrimuseKit 的 StreamResolver 解析得到的 URL)。
@MainActor
@Observable
final class TVAudioEngine {

    private(set) var status: Status = .idle
    private(set) var isPlaying = false {
        didSet {
            if isPlaying && !oldValue { currentTimeAnchor = Date() }
            guard oldValue != isPlaying, spectrumAnalysisEnabled else { return }
            if isPlaying {
                startSpectrumPolling()
            } else {
                suspendSpectrumPolling()
            }
        }
    }
    private(set) var currentTime: Double = 0 {
        didSet { currentTimeAnchor = Date() }
    }
    /// `currentTime` 最后一次被刷新的时刻。AVPlayer 的周期观察器每 0.25 秒才回调
    /// 一次,歌词若直接读 `currentTime`,一秒里只有 4 个不同的值 —— 逐字扫光就会
    /// 四格一跳(看着像掉帧),而且平均落后半个周期(看着像慢一拍)。
    /// 有了这个锚点就能按墙上时钟把中间的时间补出来,与 iPhone / Mac 同一套做法。
    @ObservationIgnored private(set) var currentTimeAnchor = Date()
    private(set) var duration: Double = 0
    /// Earliest point a seek may reach: the start of the song's playback
    /// range while one applies, otherwise 0. Set per selection.
    @ObservationIgnored private(set) var playbackFloor: Double = 0
    private(set) var isVideoMode = false
    private(set) var isLiveStream = false
    /// 32 个真实频段，供环形声谱与实时波形直接观察。没有采样时始终为零。
    private(set) var spectrumLevels: [Float] = Array(repeating: 0, count: TVSpectrumConfiguration.bandCount)
    /// 同一份频段，读它不建立观察。自己按 TimelineView 定节奏的层（神经共鸣）用它：
    /// 读观察的那份，每发布一次频谱就多重画一遍，帧率上限形同虚设。
    @ObservationIgnored private(set) var latestSpectrumLevels: [Float] = Array(repeating: 0, count: TVSpectrumConfiguration.bandCount)

    /// 挂频谱时发现没有音轨可读的那一项(部分直播流)。只对眼前这一项有效。
    private var spectrumUnavailableItemID: ObjectIdentifier?

    // MARK: 外部播放器接管(Apple Music)

    /// 系统播放器(MusicKit `ApplicationMusicPlayer`)是否正在接管播放。
    ///
    /// Apple Music 是 DRM 流,只有 MusicKit 自己能播,而且它独占音频会话。
    /// 但整个界面读的是这台引擎的 `currentTime` / `isPlaying` / `status`,
    /// 所以接管期间引擎自身停机、仍然作为全 app 唯一的播放状态出口 ——
    /// 进度条、逐字歌词、正在播放页都不必知道换了播放器。
    private(set) var isExternallyDriven = false

    @ObservationIgnored private var externalTransport: ExternalTransport?
    @ObservationIgnored private var externalOwnsAudioSession = false

    private(set) var karaokePracticeRate: Double = 1
    /// 有声内容的语速(0.5–2)。由 TVStore 按正在播的这本书设置,音乐为 1。
    private(set) var spokenWordRate: Double = 1

    // MARK: 章节标记(有声内容)

    /// 当前这一条文件里的章节标记;没有或不需要时为空。
    private(set) var chapters: [MediaChapter] = []
    /// 下一次载入要不要读章节标记。TVStore 在起播有声内容前置上,音乐不读。
    @ObservationIgnored var wantsChapters = false
    @ObservationIgnored private var chapterTask: Task<Void, Never>?

    /// A practice loop can consume the natural end before queue advancement.
    @ObservationIgnored var karaokeLoopStartAtEnd: (() -> TimeInterval?)?

    /// 一曲播完回调(队列推进用;Phase 1 可空)。
    var onEnded: (() -> Void)?
    var onFailure: ((String) -> Void)?
    var onLiveMetadata: ((String) -> Void)?
    var onRemotePlay: (() -> Void)?
    var onRemotePause: (() -> Void)?
    var onRemoteTogglePlayPause: (() -> Void)?
    var onRemotePreviousTrack: (() -> Void)?
    var onRemoteNextTrack: (() -> Void)?

    private var player: AVPlayer
    private var timeObserver: Any?
    private var timeObservationID: UUID?
    private var endObserver: NSObjectProtocol?
    private var stalledObserver: NSObjectProtocol?
    private var segmentBoundaryObserver: Any?
    private var itemStatusObs: NSKeyValueObservation?
    private var playerStatusObs: NSKeyValueObservation?
    private var playerTimeControlObs: NSKeyValueObservation?
    private var sessionCategoryConfigured = false
    private var sessionIsActive = false
    /// 会话启停是同步的跨进程调用。暂停时的停用要通知其他 app,实测在主线程卡 600ms 以上,
    /// 所以排到这条串行队列上做;激活也经过它,先后顺序不会颠倒。
    private let sessionQueue = DispatchQueue(label: "tv.audiosession", qos: .userInitiated)
    @ObservationIgnored private var pendingSessionDeactivation: Task<Void, Never>?
    private var resourceLoader: TVStreamResourceLoader?   // 自定义播放头时强引用(delegate 弱持有)
    private var protocolLoader: TVProtocolResourceLoader?  // 协议直连(SMB/NFS/FTP/SFTP)时强引用
    private var activeItemID: ObjectIdentifier?
    private var playbackSegment = TVPlaybackSegment(cueStartTime: nil, cueEndTime: nil, storedDuration: 0)
    private var segmentEndHandled = false
    private var pendingStartID: UUID?
    @ObservationIgnored private var pendingSeekID: UUID?
    private var failureReportedForSelection = false
    @ObservationIgnored private var liveStallTask: Task<Void, Never>?
    /// Watches a requested song that is not producing audio: ends the wait
    /// once the device has been offline a few seconds, or the buffer has not
    /// grown for a while (see `startWaitWatchdog`).
    @ObservationIgnored private var waitWatchdogTask: Task<Void, Never>?
    /// Why the current selection failed, when the network was the reason.
    /// The store does not retry such a failure on its own: Play retries it.
    private(set) var lastRemoteFailure: RemoteReadFailure?
    @ObservationIgnored private var audioSessionObservers: [NSObjectProtocol] = []
    private var shouldResumeAfterInterruption = false
    private var liveMetadataOutput: AVPlayerItemMetadataOutput?
    private var liveMetadataReceiver: TVLiveMetadataReceiver?
    private var liveStartedAt: Date?
    /// 这一次选歌(`prepareForSelection`)的时刻,出声后记一行用了多久就清掉;
    /// 真机日志靠它比较切歌之间的空白(#209)。
    @ObservationIgnored private var selectionRequestedAt: TimeInterval?
    @ObservationIgnored private var selectionStartRoute = ""
    @ObservationIgnored private let spectrumPipeline = TVRealtimeSpectrumPipeline(
        windowSize: TVSpectrumConfiguration.windowSize
    )
    /// 全屏页按「画面帧率」设置给出的频谱发布节奏。
    @ObservationIgnored private(set) var spectrumPacing = ImmersiveFrameRateMode.defaultValue
        .spectrumPacing(displayMaximumFramesPerSecond: 60)
    @ObservationIgnored private var spectrumTimer: Timer?
    @ObservationIgnored private var processingTap: MTAudioProcessingTap?
    /// `processingTap` 挂在哪个条目上。关掉频谱分析时节点不拆(见 `setSpectrumAnalysisEnabled`),
    /// 换歌以后它还指着上一首,用这个区分。
    @ObservationIgnored private var tappedItemID: ObjectIdentifier?
    /// 这首歌播放期间开过频谱分析:下一首起播时就把取样节点挂上,之后再进全屏不用中途换 audioMix。
    /// 一整首都没用过,下一首就不再挂。
    @ObservationIgnored private var spectrumUsedOnCurrentItem = false
    @ObservationIgnored private weak var tappedMixer: AVAudioMixerNode?
    @ObservationIgnored private var spectrumTask: Task<Void, Never>?
    @ObservationIgnored private var spectrumSetupTask: Task<Void, Never>?
    @ObservationIgnored private var spectrumAnalysisEnabled = false
    /// Karaoke vocal reduction runs in the same AVPlayer tap as the spectrum.
    @ObservationIgnored let karaokeProcessor = TVKaraokeProcessor()
    @ObservationIgnored private var karaokeTapWanted = false
    @ObservationIgnored private let replayGainControl = TVReplayGainControl()
    @ObservationIgnored private var replayGainEnabled = false
    @ObservationIgnored private var replayGainVolume: Float = 1
    var replayGainPlaybackInfo = ReplayGainPlaybackInfo(enabled: false)
    @ObservationIgnored private var mixVolume: Float = 1
    /// The karaoke processor sits in the playing item's tap. False on the
    /// SFB / live PCM paths, which karaoke does not cover.
    private(set) var isKaraokeTapInstalled = false
    @ObservationIgnored private var remotePreviousTrackCommandEnabled = false
    @ObservationIgnored private var remoteNextTrackCommandEnabled = false
    private var liveRequest: LiveRequest?

    // 非原生格式(APE/WavPack/DSD 等 AVPlayer 解不了的)走 SFBAudioEngine。两引擎并列,
    // usingSFB 决定 play/pause/seek/时间读取走哪一个。
    @ObservationIgnored private lazy var sfb: TVSFBEngine = {
        let e = TVSFBEngine()
        e.onEnded = { [weak self] generation in
            self?.handleSFBEnded(generation: generation)
        }
        e.onStateChange = { [weak self] generation in
            self?.syncFromSFB(generation: generation)
        }
        e.onFailure = { [weak self] generation, message in
            self?.handleSFBFailure(message, generation: generation)
        }
        return e
    }()
    private var usingSFB = false
    private var activeSFBGeneration: TVSFBEngine.Generation?
    /// Where `loadDecoded` positioned the decoder, until `startPlayback` uses it.
    @ObservationIgnored private var sfbStartedAtPhysicalTime: Double?
    @ObservationIgnored private var sfbTimer: Timer?
    @ObservationIgnored private var decodedTemporaryFileURL: URL?
    @ObservationIgnored private var loadedMediaKey: String?
    @ObservationIgnored private var parkedSameMediaKey: String?
    @ObservationIgnored private var reusedCurrentItemForSelection = false
    @ObservationIgnored private var activeSFBDecoder: TVLocalDecoder = .sfbAudioEngine
    @ObservationIgnored private var parkedDecodedFile: (key: String, url: URL, decoder: TVLocalDecoder)?
    @ObservationIgnored private var radioLiveStreamSource: RadioLiveStreamSource?
    @ObservationIgnored private var radioLiveStreamTask: Task<Void, Never>?
    @ObservationIgnored private let radioFLACDecoder = RadioFLACAudioDecoder()
    @ObservationIgnored private let livePCMEngine = AVAudioEngine()
    @ObservationIgnored private let livePCMNode = AVAudioPlayerNode()
    @ObservationIgnored private var livePCMNodeAttached = false
    @ObservationIgnored private var usingLivePCM = false
    @ObservationIgnored private var livePCMBufferGate: TVLivePCMBufferGate?
    @ObservationIgnored private var livePCMTimer: Timer?
    @ObservationIgnored private var decodedRadioURLs: Set<String> = []
    @ObservationIgnored private var rejectedDecodedRadioURLs: Set<String> = []
    @ObservationIgnored private var liveDidAttemptDecodedFallback = false
    @ObservationIgnored private var liveDecodedFallbackNeedsValidation = false

    private var npTitle = ""
    private var npArtist = ""
    private var npAlbum = ""

    @ObservationIgnored private let managesSystemPlayback: Bool
    @ObservationIgnored private let makePlayer: () -> AVPlayer

    init(managesSystemPlayback: Bool = true, makePlayer: @escaping () -> AVPlayer = { AVPlayer() }) {
        self.managesSystemPlayback = managesSystemPlayback
        self.makePlayer = makePlayer
        self.player = makePlayer()
        player.automaticallyWaitsToMinimizeStalling = true
        if managesSystemPlayback {
            TVNetworkPathRecorder.start()
            setupAudioSessionObservers()
            setupRemoteCommands()
        }
    }
    /// 上一次替歌曲请求的输出采样率;nil 表示没请求过,会话保持系统默认。
    @ObservationIgnored private var requestedOutputSampleRate: Double?

    // MARK: 载入 / 传输

    var downloadProgress: Double?
}

extension TVAudioEngine {
    /// 设置里「匹配歌曲采样率」的开关,只存在这台 Apple TV 上。
    static let matchSongSampleRateKey = "tv.playback.matchSongSampleRate"

    /// 暂停后等一会儿再到后台队列停用:很快又按播放就不用停,遥控器的暂停键也不再等这次调用。
    private static let pausedSessionDeactivationDelay: Duration = .seconds(2)
}

extension TVAudioEngine {
    enum Status: Equatable { case idle, loading, playing, paused, failed(String) }
    var displayPlayer: AVPlayer { player }

    /// 眼前这首拿不到声音数据:Apple Music 交给系统播放器、MV、读不到音轨的直播流。
    /// 全屏页据此写明跟着声音动的效果为什么停着。
    var isSpectrumSourceUnavailable: Bool {
        if isExternallyDriven || isVideoMode { return true }
        guard let spectrumUnavailableItemID, !usingSFB else { return false }
        return spectrumUnavailableItemID == activeItemID
    }

    /// 外部驱动时的传输控制,由接管的播放器安装。装上之后 `pause()` / `play()` /
    /// `seek(to:)` 一律转交出去 —— 这样界面与遥控中心的调用点一个都不用改。
    struct ExternalTransport {
        let pause: @MainActor () -> Void
        let resume: @MainActor () -> Void
        let seek: @MainActor (Double) -> Void
        /// 引擎被停下时一并放下外部播放器。任何调用 `stop()` 的路径都会走到这里,
        /// 所以不会出现「引擎以为自己停了、系统播放器还在出声」。
        let stop: @MainActor () -> Void
    }

    /// 交出音频会话并进入外部驱动模式。调用方随后用 `updateExternalPlayback`
    /// 把系统播放器的状态回灌进来。
    func beginExternalPlayback(duration: Double, transport: ExternalTransport, ownsAudioSession: Bool = false) {
        stop()
        isExternallyDriven = true
        externalTransport = transport
        externalOwnsAudioSession = ownsAudioSession
        isLiveStream = false
        isVideoMode = false
        self.duration = duration.isFinite && duration > 0 ? duration : 0
        currentTime = 0
        isPlaying = false
        status = .loading
        resetSpectrumLevels()
        if ownsAudioSession { activateAudioSession() }
    }

    /// 回灌系统播放器的状态。`currentTime` 的 `didSet` 会顺带刷新外推锚点,
    /// 所以逐字歌词在外部驱动下同样按帧推进。
    func updateExternalPlayback(currentTime: Double, duration: Double?, isPlaying: Bool,
                                status externalStatus: Status? = nil, spectrum: [Float]? = nil) {
        guard isExternallyDriven else { return }
        let previousSecond = Int(self.currentTime)
        let previousStatus = status
        if let duration, duration.isFinite, duration > 0, duration != self.duration {
            self.duration = duration
        }
        if currentTime.isFinite, currentTime >= 0,
           abs(currentTime - self.currentTime) >= 0.02 || (!isPlaying && currentTime != self.currentTime) {
            self.currentTime = currentTime
        }
        if self.isPlaying != isPlaying { self.isPlaying = isPlaying }
        let resolved: Status = externalStatus ?? (isPlaying ? .playing : .paused)
        if status != resolved { status = resolved }
        if spectrumAnalysisEnabled, let spectrum { publishSpectrumLevels(spectrum) }
        if externalStatus != nil, previousSecond != Int(self.currentTime) || previousStatus != status {
            updateNowPlayingInfo()
        }
    }

    /// 外部播放器把整条队列放完了。走引擎自己的结束回调,队列推进逻辑与本机播放同一条。
    func externalPlaybackDidEnd() {
        guard isExternallyDriven else { return }
        isPlaying = false
        status = .paused
        onEnded?()
    }

    func failExternalPlayback(_ message: String) {
        guard isExternallyDriven else { return }
        isPlaying = false
        status = .failed(message)
    }

    /// 退出外部驱动模式。`stop()` 自己会放下外部播放器并把状态清回 idle。
    func endExternalPlayback() {
        guard isExternallyDriven else { return }
        stop()
    }

    /// 把两次时间回调之间的空档按墙上时钟补出来,供逐字歌词这种需要按帧推进的
    /// 绘制使用。外推量由 `PlaybackClockFreezePolicy` 限幅(最多 1 秒),暂停、
    /// 缓冲或播放结束时自动停在最后一个真实时间上,不会越跑越远。
    func interpolatedTime(at date: Date = Date()) -> TimeInterval {
        let advanced = PlaybackClockFreezePolicy.frozenTime(
            cachedCurrentTime: currentTime,
            currentTimeAnchor: currentTimeAnchor,
            eventTime: date,
            isAdvancing: isPlaying && status != .loading,
            duration: 0
        )
        let time = currentTime + (advanced - currentTime) * effectivePlaybackRate
        return !isLiveStream && duration > 0 ? min(time, duration) : time
    }
    var supportsKaraokePractice: Bool {
        !isExternallyDriven && !isLiveStream && !usingSFB && !usingLivePCM
    }
    /// 能不能变速:AVPlayer 用自带的变速,SFB / FFmpeg 解码的文件经 `TVSFBEngine` 里的变速单元;
    /// 直播与外部驱动(AirPlay 接管)按 1× 播。
    var supportsPlaybackRate: Bool { !isExternallyDriven && !isLiveStream && !usingLivePCM }
    private var effectivePlaybackRate: Double {
        guard supportsPlaybackRate else { return 1 }
        if usingSFB { return spokenWordRate }
        // 卡拉OK练习与听书不会同时发生;练习速度在用时优先。
        return karaokePracticeRate != 1 ? karaokePracticeRate : spokenWordRate
    }

    func setSpokenWordRate(_ rate: Double) {
        let clamped = Double(SpokenWordPlaybackRatePolicy.clamped(Float(rate)))
        guard clamped != spokenWordRate else { return }
        currentTime = interpolatedTime()
        spokenWordRate = clamped
        // SFB 那边的变速单元每换一个文件都要重建,速度记在它自己那里,换文件后照样生效。
        sfb.setPlaybackRate(Float(clamped))
        player.defaultRate = Float(effectivePlaybackRate)
        player.currentItem?.audioTimePitchAlgorithm = .timeDomain
        if isPlaying, supportsKaraokePractice { player.rate = Float(effectivePlaybackRate) }
        updateNowPlayingInfo()
    }

    /// AVPlayer 路径:从资产里读章节元数据。经 resource loader 按需取 moov 所在的那几段,
    /// 不会为此把整本书下载下来(与 iPhone 读本机文件得到的是同一份章节)。
    private func loadChapters(from asset: AVAsset, expectedItemID: ObjectIdentifier) {
        chapterTask?.cancel()
        chapters = []
        // 只有有声内容要章节;当节目听的视频(#365)放画面时照样读。
        guard wantsChapters, playbackSegment.physicalStart == 0 else { return }
        // AVAsset 的 async load 接口本身是线程安全的,只是类型没标 Sendable。
        nonisolated(unsafe) let chapterAsset = asset
        chapterTask = Task { [weak self] in
            let found = await Self.readChapters(from: chapterAsset)
            guard !Task.isCancelled, let self, self.activeItemID == expectedItemID else { return }
            self.applyChapters(found)
        }
    }

    /// 在主线程之外读章节,只把 `MediaChapter` 交回来。
    nonisolated private static func readChapters(from asset: AVAsset) async -> [MediaChapter] {
        let groups = (try? await asset.loadChapterMetadataGroups(
            bestMatchingPreferredLanguages: Locale.preferredLanguages
        )) ?? []
        var result: [MediaChapter] = []
        for (index, group) in groups.enumerated() {
            let start = group.timeRange.start.seconds
            guard start.isFinite, start >= 0 else { continue }
            var title = ""
            if let item = AVMetadataItem.metadataItems(
                from: group.items,
                filteredByIdentifier: .commonIdentifierTitle
            ).first {
                title = (try? await item.load(.stringValue)) ?? ""
            }
            result.append(MediaChapter(startTime: start, title: title.isEmpty ? String(index + 1) : title))
        }
        return result
    }

    /// SFB / FFmpeg 路径:文件已经下到本地,直接解析 ISO base media 的章节。
    private func loadChapters(fromLocalFile url: URL) {
        chapterTask?.cancel()
        chapters = []
        guard wantsChapters,
              ["m4a", "m4b", "mp4", "m4v", "mov", "alac"].contains(url.pathExtension.lowercased()) else { return }
        chapterTask = Task { [weak self] in
            let parsed = await Task.detached(priority: .utility) { () -> [MediaChapter] in
                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return [] }
                return ISOBaseMediaChapterParser.chapters(in: data)
            }.value
            guard !Task.isCancelled, let self, self.decodedTemporaryFileURL == url else { return }
            self.applyChapters(parsed)
        }
    }

    private func applyChapters(_ found: [MediaChapter]) {
        let sorted = found.sorted { $0.startTime < $1.startTime }
        chapters = sorted.count > 1 ? sorted : []
        if !chapters.isEmpty {
            plog("📺 TV chapters: \(chapters.count) marks")
        }
    }

    func setKaraokePracticeRate(_ rate: Double) {
        let clamped = rate.isFinite ? min(1, max(0.5, rate)) : 1
        guard clamped != karaokePracticeRate else { return }
        currentTime = interpolatedTime()
        karaokePracticeRate = clamped
        player.defaultRate = Float(effectivePlaybackRate)
        player.currentItem?.audioTimePitchAlgorithm = .timeDomain
        if isPlaying, supportsKaraokePractice { player.rate = Float(effectivePlaybackRate) }
        updateNowPlayingInfo()
    }

    private func restartKaraokeLoopAtEnd() -> Bool {
        guard supportsKaraokePractice, let start = karaokeLoopStartAtEnd?() else { return false }
        startPlayback(at: start, autoPlay: true, forceSeek: true)
        return true
    }

    /// Where the playing song starts inside its file: a CUE track's start,
    /// 0 for an ordinary file. The karaoke tap sees file time.
    var playbackPhysicalStart: TimeInterval { playbackSegment.physicalStart }

    private struct LiveRequest: Sendable {
        let id: UUID
        let url: URL
        let headers: [String: String]
        /// 电台改名时就地更新(`updateLiveTitle`),断线重连沿用新名字。
        var title: String
        let subtitle: String
        let format: String
        let streamFormat: RadioStreamFormat
        /// 源内电台的流地址由音乐源解析出来,可能带鉴权头、也可能落在自签证书
        /// 的私有主机上,只有这类才需要自定义 scheme 的 resource loader。
        let isSourceBacked: Bool
    }

    var isReadyForPreparedPlayback: Bool {
        pendingStartID == nil && parkedSameMediaKey == nil
            && (usingSFB || player.currentItem?.status == .readyToPlay) && status == .paused
    }

    var wantsSpectrumAnalysis: Bool { spectrumAnalysisEnabled }

    func setMixVolume(_ volume: Float) {
        mixVolume = volume.isFinite ? min(1, max(0, volume)) : 1
        applyAVPlayerMixVolume()
        sfb.setMixVolume(volume)
    }

    func setReplayGain(enabled: Bool, volume: Float) {
        replayGainEnabled = enabled
        replayGainVolume = enabled && volume.isFinite ? min(ReplayGainPolicy.maximumLinearGain, max(0, volume)) : 1
        replayGainControl.setGain(replayGainVolume)
        sfb.setReplayGain(replayGainVolume)
        applyAVPlayerMixVolume()
        if enabled, !usingSFB, !usingLivePCM, !currentItemHasTap,
           let item = player.currentItem, let activeItemID {
            installAVPlayerSpectrumTap(on: item, expectedItemID: activeItemID)
        }
    }

    var replayGainFileURL: URL? {
        if let decodedTemporaryFileURL { return decodedTemporaryFileURL }
        guard let url = (player.currentItem?.asset as? AVURLAsset)?.url, url.isFileURL else { return nil }
        return url
    }

    private func applyAVPlayerMixVolume() {
        player.volume = mixVolume * (currentItemHasTap ? 1 : min(1, replayGainVolume))
    }

    /// The two medley decks are reused and never own system controls or the audio session.
    func releaseAuxiliaryPlayback() {
        stop()
        itemStatusObs?.invalidate()
        playerTimeControlObs?.invalidate()
    }

    // 注:引擎随 app 生命周期存在(TVStore 持有,单例式),观察者用 [weak self]
    // 无循环引用;不写 deinit 清理(Swift 6 deinit 无法访问 MainActor 隔离属性)。

    // MARK: 音频会话(真正播放时才激活)

    private func activateAudioSession() {
        guard managesSystemPlayback else { return }
        pendingSessionDeactivation?.cancel()
        pendingSessionDeactivation = nil
        do {
            let s = AVAudioSession.sharedInstance()
            if !sessionCategoryConfigured {
                try s.setCategory(.playback, mode: .default)
                try s.setSupportsMultichannelContent(true)
                sessionCategoryConfigured = true
            }
            // 排在队列上还没做完的停用之后。
            try sessionQueue.sync { try AVAudioSession.sharedInstance().setActive(true) }
            sessionIsActive = true
        } catch {
            plog("TVAudioEngine: audio session error \(error)")
        }
    }

    /// 起播前请求这首歌的 HDMI 输出采样率。tvOS 27 起 Apple TV 4K(第三代)接功放时
    /// 输出能跟着切;更早的系统、机型和电视喇叭固定 48 kHz,请求被忽略,播放页照实
    /// 写出被重采样。传 nil(开关关着、视频、采样率未知)时,只有请求过才改回 48 kHz。
    func requestOutputSampleRate(_ sampleRate: Double?) {
        guard managesSystemPlayback else { return }
        guard let target = sampleRate ?? requestedOutputSampleRate.map({ _ in
            OutputSampleRateRequestPolicy.televisionDefaultSampleRate
        }) else { return }
        requestedOutputSampleRate = sampleRate
        let session = AVAudioSession.sharedInstance()
        guard abs(session.preferredSampleRate - target) >= 1 else { return }
        do {
            try session.setPreferredSampleRate(target)
            plog("📺 TV preferred sample rate \(target) actual=\(session.sampleRate)")
        } catch {
            plog("📺 TV preferred sample rate \(target) rejected: \(error)")
        }
    }

    /// 停止、交给外部播放器之前:当场停用,做完才返回。
    private func deactivateAudioSession() {
        guard managesSystemPlayback else { return }
        pendingSessionDeactivation?.cancel()
        pendingSessionDeactivation = nil
        guard sessionIsActive else {
            // 暂停排出去的停用可能还在做;等它做完,MusicKit 起播才不会抢会话。
            sessionQueue.sync {}
            return
        }
        do {
            try sessionQueue.sync {
                try AVAudioSession.sharedInstance().setActive(
                    false,
                    options: .notifyOthersOnDeactivation
                )
            }
            sessionIsActive = false
        } catch {
            plog("TVAudioEngine: audio session deactivation error \(error)")
        }
    }

    private func deactivateAudioSessionAfterPause() {
        guard managesSystemPlayback, sessionIsActive else { return }
        pendingSessionDeactivation?.cancel()
        pendingSessionDeactivation = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.pausedSessionDeactivationDelay)
            guard let self, !Task.isCancelled else { return }
            self.pendingSessionDeactivation = nil
            guard self.sessionIsActive, !self.isPlaying else { return }
            self.sessionIsActive = false
            self.sessionQueue.async { [weak self] in
                do {
                    try AVAudioSession.sharedInstance().setActive(
                        false,
                        options: .notifyOthersOnDeactivation
                    )
                } catch {
                    plog("TVAudioEngine: audio session deactivation error \(error)")
                    // 没停掉就仍按活跃算,停止时会再试一次。
                    Task { @MainActor [weak self] in self?.sessionIsActive = true }
                }
            }
        }
    }

    func failPreparation(_ message: String) {
        guard status == .loading, !hasPreparedAudio else { return }
        discardParkedMedia()
        downloadProgress = nil
        isPlaying = false
        status = .failed(message)
        updateNowPlayingInfo()
    }

    private func discardParkedMedia(tearingDownItem: Bool = true) {
        if let parked = parkedDecodedFile {
            parkedDecodedFile = nil
            _ = try? TVDecodedTemporaryFilePolicy.removeIfManaged(parked.url, in: FileManager.default.temporaryDirectory)
        }
        guard parkedSameMediaKey != nil else { return }
        parkedSameMediaKey = nil
        guard tearingDownItem else { return }
        player.pause()
        player.replaceCurrentItem(with: nil)
        activeItemID = nil
        loadedMediaKey = nil
        resourceLoader = nil
        protocolLoader = nil
    }

    func primeLoadingMetadata(title: String, artist: String, album: String, duration: Double) {
        guard status == .loading, !isLiveStream else { return }
        npTitle = title; npArtist = artist; npAlbum = album
        if duration.isFinite, duration > 0 { self.duration = duration }
        guard managesSystemPlayback, !title.isEmpty else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title, MPMediaItemPropertyArtist: artist, MPMediaItemPropertyAlbumTitle: album,
            MPNowPlayingInfoPropertyPlaybackRate: 0.0, MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if self.duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = self.duration }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// Synchronously detaches the previous track before an asynchronous resolver
    /// starts. Keeping the audio session active avoids an avoidable route handoff
    /// between adjacent queue items, while all track-specific state is cleared.
    func prepareForSelection(startAt seconds: Double, seekFloor: Double = 0, preservingMediaKey: String? = nil) {
        setReplayGain(enabled: false, volume: 1)
        removePeriodicObserver()
        selectionRequestedAt = ProcessInfo.processInfo.systemUptime
        selectionStartRoute = ""
        reusedCurrentItemForSelection = false
        playbackFloor = seekFloor.isFinite ? max(0, seekFloor) : 0
        downloadProgress = nil
        clearLiveState()
        let canPreserve = preservingMediaKey != nil && !isLiveStream && !isExternallyDriven
            && !isVideoMode && !failureReportedForSelection
        var preservedAVItem = false
        if canPreserve, let key = preservingMediaKey, !key.isEmpty {
            if usingSFB, loadedMediaKey == key, let url = decodedTemporaryFileURL {
                discardParkedMedia()
                parkedDecodedFile = (key, url, activeSFBDecoder)
                decodedTemporaryFileURL = nil
                loadedMediaKey = key
            } else if parkedDecodedFile?.key == key {
                if parkedSameMediaKey != nil { discardParkedMedia() }
            } else if (loadedMediaKey == key || parkedSameMediaKey == key),
                      let item = player.currentItem, item.status == .readyToPlay, player.status != .failed {
                if let parked = parkedDecodedFile {
                    parkedDecodedFile = nil
                    _ = try? TVDecodedTemporaryFilePolicy.removeIfManaged(parked.url, in: FileManager.default.temporaryDirectory)
                }
                parkedSameMediaKey = key
                loadedMediaKey = key
                preservedAVItem = true
            } else {
                discardParkedMedia()
            }
        } else {
            discardParkedMedia()
        }
        if preservedAVItem { suspendSpectrumPolling() } else { resetSFBIfNeeded() }
        itemStatusObs?.invalidate(); itemStatusObs = nil
        playerTimeControlObs?.invalidate(); playerTimeControlObs = nil
        removeEndObserver()
        removeSegmentBoundaryObserver()
        removeStalledObserver()
        pendingStartID = nil
        player.pause()
        if !preservedAVItem {
            player.replaceCurrentItem(with: nil)
            resourceLoader = nil
            protocolLoader = nil
            if parkedDecodedFile == nil { loadedMediaKey = nil }
        }
        activeItemID = nil
        isVideoMode = false
        isPlaying = false
        currentTime = seconds.isFinite ? max(0, seconds) : 0
        duration = 0
        playbackSegment = TVPlaybackSegment(cueStartTime: nil, cueEndTime: nil, storedDuration: 0)
        segmentEndHandled = false
        failureReportedForSelection = false
        lastRemoteFailure = nil
        status = .loading
        if managesSystemPlayback {
            if var info = MPNowPlayingInfoCenter.default().nowPlayingInfo, !npTitle.isEmpty {
                info[MPNowPlayingInfoPropertyPlaybackRate] = 0.0
                MPNowPlayingInfoCenter.default().nowPlayingInfo = info
            } else {
                MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            }
            disableRemoteTransportCommands()
        }
    }

    @discardableResult
    func retargetParkedAVPlayerItem(
        mediaKey: String, title: String, artist: String, album: String,
        duration: Double, cueStartTime: Double?, cueEndTime: Double?
    ) -> Bool {
        guard !mediaKey.isEmpty, parkedSameMediaKey == mediaKey,
              !isLiveStream, !isExternallyDriven, !isVideoMode, !usingSFB,
              player.status != .failed,
              let item = player.currentItem, item.status == .readyToPlay else {
            discardParkedMedia()
            return false
        }
        parkedSameMediaKey = nil
        loadedMediaKey = mediaKey
        npTitle = title; npArtist = artist; npAlbum = album
        configurePlaybackSegment(cueStartTime: cueStartTime, cueEndTime: cueEndTime, storedDuration: duration)
        currentTime = 0
        status = .loading
        failureReportedForSelection = false
        lastRemoteFailure = nil
        selectionStartRoute = "reused item"
        finishLoad(item: item, reusingCurrentItem: true)
        return true
    }

    func takeParkedDecodedFile(for mediaKey: String) -> (url: URL, decoder: TVLocalDecoder)? {
        guard !mediaKey.isEmpty, let parked = parkedDecodedFile, parked.key == mediaKey,
              FileManager.default.fileExists(atPath: parked.url.path) else {
            discardParkedMedia()
            return nil
        }
        parkedDecodedFile = nil
        return (parked.url, parked.decoder)
    }

    func load(url: URL, headers: [String: String] = [:], fileExtension: String? = nil,
              title: String, artist: String, album: String, duration: Double,
              cueStartTime: Double? = nil, cueEndTime: Double? = nil) {
        load(url: url, headers: headers, fileExtension: fileExtension,
             title: title, artist: artist, album: album, duration: duration,
             isVideo: false, cueStartTime: cueStartTime, cueEndTime: cueEndTime)
    }

    /// Refreshes the visible/system metadata after an opportunistic tag read.
    /// The playback request generation is validated by the coordinator before
    /// this method is called, so the values cannot leak onto a newer track.
    func updateCatalogMetadata(
        title: String,
        artist: String,
        album: String,
        duration: Double
    ) {
        guard !isLiveStream else { return }
        npTitle = title
        npArtist = artist
        npAlbum = album
        if duration.isFinite, duration > 0 {
            let hasSegment = playbackSegment.requiresInitialSeek || playbackSegment.physicalEnd != nil
            configurePlaybackSegment(cueStartTime: hasSegment ? playbackSegment.physicalStart : nil,
                                     cueEndTime: playbackSegment.physicalEnd, storedDuration: duration)
        }
        updateNowPlayingInfo()
    }

    /// `transferSourceID`:流解析自哪个源。收到它的字节就说明这个源连得上
    /// (见 `StreamResolverRegistry.recordTransfer`)。
    func load(url: URL, headers: [String: String] = [:], fileExtension: String? = nil,
              title: String, artist: String, album: String, duration: Double, isVideo: Bool,
              cueStartTime: Double? = nil, cueEndTime: Double? = nil,
              seed: TVPlaybackSeed? = nil, transferSourceID: String? = nil, mediaKey: String? = nil) {
        discardParkedMedia()
        loadedMediaKey = mediaKey
        clearLiveState()
        resetSFBIfNeeded()
        isVideoMode = isVideo
        npTitle = title; npArtist = artist; npAlbum = album
        configurePlaybackSegment(cueStartTime: cueStartTime, cueEndTime: cueEndTime, storedDuration: duration)
        currentTime = 0
        status = .loading
        failureReportedForSelection = false
        lastRemoteFailure = nil
        let item: AVPlayerItem
        // 所有 http(s) 流都走 resource loader:它能接受自签证书(个人 NAS)、带自定义头
        // (UA/Bearer)、按 Range 取数支持 seek。裸 AVPlayerItem(url:) 对自签证书会
        // 直接「Cannot Open」。file:// 等非网络 scheme 才直连。
        if (url.scheme == "https" || url.scheme == "http"),
           let masked = TVStreamResourceLoader.maskedURL(from: url) {
            let loader = TVStreamResourceLoader(
                realURL: url,
                headers: headers,
                fileExtension: fileExtension,
                seed: seed,
                transferSourceID: transferSourceID
            )
            let asset = AVURLAsset(url: masked)
            asset.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: "tv.resourceloader"))
            resourceLoader = loader
            protocolLoader = nil
            item = AVPlayerItem(asset: asset)
        } else {
            resourceLoader = nil
            protocolLoader = nil
            item = AVPlayerItem(url: url)
        }
        selectionStartRoute = seed == nil ? "stream" : "stream, seeded"
        plog("📺 TV engine.load host=\(url.host ?? "?") scheme=\(url.scheme ?? "?") headers=\(headers.count) dur=\(duration)")
        finishLoad(item: item)
    }

    func loadLiveRadio(
        url: URL,
        headers: [String: String] = [:],
        title: String,
        subtitle: String,
        format: String,
        streamFormat: RadioStreamFormat,
        isSourceBacked: Bool = false
    ) {
        // 电台流是 44.1 / 48 kHz,上一首歌请求过的高采样率不能留给它。
        requestOutputSampleRate(nil)
        let request = LiveRequest(
            id: UUID(),
            url: url,
            headers: headers,
            title: title,
            subtitle: subtitle,
            format: format,
            streamFormat: streamFormat,
            isSourceBacked: isSourceBacked
        )
        let urlKey = url.absoluteString
        let knownDecoded = streamFormat == .flac
            || RadioStreamFormat.inferred(from: url) == .flac
            || decodedRadioURLs.contains(urlKey)
        liveDidAttemptDecodedFallback = knownDecoded || rejectedDecodedRadioURLs.contains(urlKey)
        liveDecodedFallbackNeedsValidation = false
        liveRequest = request
        startLiveRadio(request)
    }

    /// 正在播的电台改了名:只换标题并重发系统「正在播放」信息,不重连。
    /// 留着的直播请求一起改,断线重连(`startLiveRadio(liveRequest)`)不会把旧名字带回来。
    func updateLiveTitle(_ title: String) {
        guard isLiveStream, liveRequest != nil, npTitle != title else { return }
        liveRequest?.title = title
        npTitle = title
        updateNowPlayingInfo()
    }

    private func startLiveRadio(_ request: LiveRequest) {
        discardParkedMedia(tearingDownItem: false)
        loadedMediaKey = nil
        reusedCurrentItemForSelection = false
        removePeriodicObserver()
        resetSFBIfNeeded()
        itemStatusObs?.invalidate(); itemStatusObs = nil
        playerTimeControlObs?.invalidate(); playerTimeControlObs = nil
        removeEndObserver()
        removeSegmentBoundaryObserver()
        removeStalledObserver()
        pendingStartID = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        activeItemID = nil
        resourceLoader = nil
        protocolLoader = nil
        isVideoMode = false
        isLiveStream = true
        npTitle = request.title; npArtist = request.subtitle; npAlbum = request.format
        duration = 0; currentTime = 0
        isPlaying = false
        status = .loading
        liveStartedAt = nil
        failureReportedForSelection = false
        lastRemoteFailure = nil
        playbackSegment = TVPlaybackSegment(cueStartTime: nil, cueEndTime: nil, storedDuration: 0)
        segmentEndHandled = false

        if request.streamFormat == .flac
            || RadioStreamFormat.inferred(from: request.url) == .flac
            || decodedRadioURLs.contains(request.url.absoluteString) {
            startDecodedLiveRadio(request)
            return
        }

        let item: AVPlayerItem
        // 只有需要自定义 HTTP 头的源内电台才走 resource loader。公网电台必须把
        // 真实地址交给 AVPlayer 自己的媒体加载器 —— iPhone / Mac 一直是这么做的
        // (`RadioPlaybackController`),自定义 scheme 那条通道是按 Range 取字节的
        // 文件通道:直播流没有 Content-Length、不支持 Range,内容信息里拿不到
        // contentType、长度是 0,AVFoundation 于是把这个地址判成
        // 「unsupported URL」;明文台还要在 loader 队列里等一个弹不出来的信任
        // 确认,并被那条 HTTP 通道的绝对超时掐断。
        if request.isSourceBacked || !request.headers.isEmpty,
           (request.url.scheme == "https" || request.url.scheme == "http"),
           let masked = TVStreamResourceLoader.maskedURL(from: request.url) {
            let loader = TVStreamResourceLoader(
                realURL: request.url,
                headers: request.headers,
                fileExtension: request.url.pathExtension,
                isLiveStream: true
            )
            let asset = AVURLAsset(url: masked)
            asset.resourceLoader.setDelegate(
                loader,
                queue: DispatchQueue(label: "tv.radio.resourceloader")
            )
            resourceLoader = loader
            item = AVPlayerItem(asset: asset)
        } else {
            resourceLoader = nil
            item = AVPlayerItem(url: request.url)
        }
        item.preferredForwardBufferDuration = 3
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = false
        let requestID = request.id
        let receiver = TVLiveMetadataReceiver { [weak self] title in
            Task { @MainActor [weak self] in
                guard let self,
                      self.isLiveStream,
                      self.liveRequest?.id == requestID else { return }
                self.npArtist = title
                self.onLiveMetadata?(title)
                self.updateNowPlayingInfo()
            }
        }
        let output = AVPlayerItemMetadataOutput(identifiers: nil)
        output.setDelegate(receiver, queue: .main)
        item.add(output)
        liveMetadataReceiver = receiver
        liveMetadataOutput = output
        finishLoad(item: item)
        play()
    }

    private func startDecodedLiveRadio(_ request: LiveRequest) {
        activateAudioSession()
        let source = RadioLiveStreamSource(
            url: request.url,
            headers: request.headers
        ) { [weak self] metadata in
            Task { @MainActor [weak self] in
                guard let self,
                      self.isLiveStream,
                      self.liveRequest?.id == request.id,
                      self.radioLiveStreamSource != nil else { return }
                // 带内元数据现在还带着配图地址等信息，tvOS 这一屏只用得上文本。
                guard let text = metadata.displayText else { return }
                self.npArtist = text
                self.onLiveMetadata?(text)
                self.updateNowPlayingInfo()
            }
        }
        radioLiveStreamSource = source
        radioLiveStreamTask = Task { @MainActor [weak self, source] in
            guard let self else { return }
            do {
                let prepared = try await source.prepare()
                guard !Task.isCancelled,
                      self.isLiveStream,
                      self.radioLiveStreamSource === source else { return }
                guard let outputFormat = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2) else {
                    throw NSError(domain: "com.welape.yuanyin.tv-radio", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: String(localized: "radio_live_error_output")])
                }
                let stream = self.radioFLACDecoder.decode(from: source, prepared: prepared, outputFormat: outputFormat)
                var iterator = stream.makeAsyncIterator()
                guard let firstBuffer = try await iterator.next() else {
                    throw NSError(domain: "com.welape.yuanyin.tv-radio", code: 2,
                                  userInfo: [NSLocalizedDescriptionKey: String(localized: "radio_live_error_no_frames")])
                }
                guard !Task.isCancelled, self.isLiveStream, self.radioLiveStreamSource === source else { return }

                try self.configureLivePCM(format: outputFormat)
                let gate = TVLivePCMBufferGate(limit: 6)
                self.livePCMBufferGate = gate
                guard await gate.acquire(), !Task.isCancelled, self.isLiveStream,
                      self.liveRequest?.id == request.id, self.radioLiveStreamSource === source,
                      self.usingLivePCM else { return }
                self.scheduleLivePCM(firstBuffer, gate: gate)
                // The engine can stop while the gate is awaited (an interruption
                // or a route change); starting the node then must fail, not crash.
                guard PrimuseStartPlayerNode(self.livePCMNode) else {
                    throw NSError(domain: "com.welape.yuanyin.tv-radio", code: 3,
                                  userInfo: [NSLocalizedDescriptionKey: String(localized: "radio_live_error_output")])
                }
                self.decodedRadioURLs.insert(request.url.absoluteString)
                self.rejectedDecodedRadioURLs.remove(request.url.absoluteString)
                self.liveDecodedFallbackNeedsValidation = false
                self.isPlaying = true
                self.status = .playing
                self.liveStartedAt = Date()
                self.startLivePCMPolling()
                self.updateNowPlayingInfo()

                while let buffer = try await iterator.next() {
                    guard await gate.acquire(),
                          !Task.isCancelled,
                          self.isLiveStream,
                          self.liveRequest?.id == request.id,
                          self.radioLiveStreamSource === source,
                          self.usingLivePCM else { return }
                    self.scheduleLivePCM(buffer, gate: gate)
                }
                guard !Task.isCancelled,
                      self.isLiveStream,
                      self.radioLiveStreamSource === source else { return }
                self.handleSFBFailure(PMString("ext.tv.playback.failed"))
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled,
                      self.isLiveStream,
                      self.radioLiveStreamSource === source else { return }
                self.handleSFBFailure(error.localizedDescription)
            }
        }
    }

    /// 协议直连(SMB / NFS / FTP / SFTP):用 ByteRangeReader 经 AVAssetResourceLoaderDelegate
    /// 把原生协议字节流喂给 AVPlayer,不经 iPhone 中继。
    func load(reader: ByteRangeReader, fileExtension: String?,
              title: String, artist: String, album: String, duration: Double,
              cueStartTime: Double? = nil, cueEndTime: Double? = nil) {
        load(reader: reader, fileExtension: fileExtension,
             title: title, artist: artist, album: album, duration: duration,
             isVideo: false, cueStartTime: cueStartTime, cueEndTime: cueEndTime)
    }

    func load(reader: ByteRangeReader, fileExtension: String?,
              title: String, artist: String, album: String, duration: Double, isVideo: Bool,
              cueStartTime: Double? = nil, cueEndTime: Double? = nil, mediaKey: String? = nil) {
        discardParkedMedia()
        loadedMediaKey = mediaKey
        clearLiveState()
        resetSFBIfNeeded()
        isVideoMode = isVideo
        npTitle = title; npArtist = artist; npAlbum = album
        configurePlaybackSegment(cueStartTime: cueStartTime, cueEndTime: cueEndTime, storedDuration: duration)
        currentTime = 0
        status = .loading
        failureReportedForSelection = false
        lastRemoteFailure = nil
        guard let url = TVProtocolResourceLoader.makeURL() else {
            reportFailure(PMString("ext.tv.playback.cannotBuildURL"))
            return
        }
        let loader = TVProtocolResourceLoader(reader: reader, fileExtension: fileExtension)
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: "tv.protoloader"))
        protocolLoader = loader
        resourceLoader = nil
        selectionStartRoute = reader is TVSeededByteRangeReader ? "protocol, seeded" : "protocol"
        plog("📺 TV engine.load(reader) ext=\(fileExtension ?? "?") dur=\(duration)")
        finishLoad(item: AVPlayerItem(asset: asset))
    }

    private func applySegmentEnd(to item: AVPlayerItem, expectedItemID: ObjectIdentifier) {
        removeSegmentBoundaryObserver()
        if let physicalEnd = playbackSegment.physicalEnd {
            item.forwardPlaybackEndTime = CMTime(seconds: physicalEnd, preferredTimescale: 600)
            installSegmentBoundaryObserver(expectedItemID: expectedItemID)
        } else {
            item.forwardPlaybackEndTime = .invalid
        }
    }

    /// 挂 KVO 状态观察 + 上播放器 + 刷新 Now Playing。两条 load 路径与同文件复用路径共用。
    private func finishLoad(item: AVPlayerItem, reusingCurrentItem: Bool = false) {
        removePeriodicObserver()
        removeEndObserver()
        removeSegmentBoundaryObserver()
        removeStalledObserver()
        itemStatusObs?.invalidate(); itemStatusObs = nil
        reusedCurrentItemForSelection = reusingCurrentItem
        if !reusingCurrentItem { replaceFailedPlayerIfNeeded() }
        item.allowedAudioSpatializationFormats = .multichannel
        if !isLiveStream, !isVideoMode { item.preferredForwardBufferDuration = 30 }
        let observedItemID = ObjectIdentifier(item)
        activeItemID = observedItemID
        if reusingCurrentItem {
            item.forwardPlaybackEndTime = .invalid
        } else {
            applySegmentEnd(to: item, expectedItemID: observedItemID)
        }
        itemStatusObs = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            // KVO 回调在属性变更线程上同步执行,AVFoundation 不保证主线程投递(.failed 尤其常落后台队列),
            // 故显式跳主线程,不能用 assumeIsolated 假设隔离。
            let status = item.status
            let errorMessage = item.error?.localizedDescription
            let remoteFailure = TVRemoteFailureText.failure(for: item.error)
            let itemDuration = item.duration.seconds
            Task { @MainActor [weak self, weak item] in
                guard let self, let item, self.player.currentItem === item,
                      self.activeItemID == observedItemID else { return }
                switch status {
                case .readyToPlay:
                    plog("📺 TV engine: item readyToPlay dur=\(itemDuration)")
                case .failed:
                    let msg = errorMessage ?? PMString("ext.tv.playback.failed")
                    plog("📺 TV engine: item FAILED — \(msg)")
                    if self.beginDecodedLiveRadioFallbackIfNeeded() {
                        return
                    }
                    if let remoteFailure, !self.isLiveStream {
                        self.reportRemoteFailure(remoteFailure)
                    } else {
                        self.reportFailure(msg)
                    }
                default: break
                }
            }
        }
        if !reusingCurrentItem { player.replaceCurrentItem(with: item) }
        playerStatusObs = player.observe(\.status, options: [.initial, .new]) { [weak self, weak item] observedPlayer, _ in
            guard observedPlayer.status == .failed else { return }
            let message = observedPlayer.error?.localizedDescription ?? PMString("ext.tv.playback.failed")
            let remoteFailure = TVRemoteFailureText.failure(for: observedPlayer.error)
            Task { @MainActor [weak self, weak observedPlayer, weak item] in
                guard let self, let observedPlayer, let item,
                      self.player === observedPlayer, self.player.currentItem === item,
                      self.activeItemID == observedItemID else { return }
                if let remoteFailure, !self.isLiveStream {
                    self.reportRemoteFailure(remoteFailure)
                } else {
                    self.reportFailure(message)
                }
            }
        }
        addPeriodicObserver(expectedItemID: observedItemID)
        if !isLiveStream { startWaitWatchdog(expectedItemID: observedItemID) }
        if !reusingCurrentItem { loadChapters(from: item.asset, expectedItemID: observedItemID) }
        playerTimeControlObs?.invalidate()
        playerTimeControlObs = player.observe(\.timeControlStatus, options: [.new]) {
            [weak self] player, _ in
            let timeControlStatus = player.timeControlStatus
            Task { @MainActor [weak self] in
                guard let self, self.activeItemID == observedItemID else { return }
                guard self.isLiveStream else {
                    if timeControlStatus == .playing { self.noteAudibleStart() }
                    return
                }
                switch timeControlStatus {
                case .playing:
                    self.liveStallTask?.cancel()
                    self.liveStallTask = nil
                    if self.liveStartedAt == nil { self.liveStartedAt = Date() }
                    self.isPlaying = true
                    self.status = .playing
                case .waitingToPlayAtSpecifiedRate:
                    self.scheduleLiveStallRecovery(expectedItemID: observedItemID)
                case .paused:
                    break
                @unknown default:
                    self.scheduleLiveStallRecovery(expectedItemID: observedItemID)
                }
            }
        }
        installStalledObserver(for: item, expectedItemID: observedItemID)
        let carriesSpectrumTap = spectrumUsedOnCurrentItem
        spectrumUsedOnCurrentItem = spectrumAnalysisEnabled
        if reusingCurrentItem, currentItemHasTap {
            applyAVPlayerMixVolume()
            if spectrumAnalysisEnabled { startSpectrumPolling() }
        } else if spectrumAnalysisEnabled || karaokeTapWanted || replayGainEnabled || carriesSpectrumTap {
            installAVPlayerSpectrumTap(on: item, expectedItemID: observedItemID, carriesOver: carriesSpectrumTap)
        } else {
            isKaraokeTapInstalled = false
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] notification in
            guard let endedItem = notification.object as? AVPlayerItem else { return }
            let endedItemID = ObjectIdentifier(endedItem)
            MainActor.assumeIsolated {
                self?.handleAVPlayerItemEnded(endedItemID: endedItemID)
            }
        }
        updateNowPlayingInfo()
    }

    /// 非原生格式:用 SFBAudioEngine 或 FFmpeg 解码播放已下载到本地的文件(AVPlayer 解不了的格式)。
    func loadDecoded(
        fileURL: URL, decoder: TVLocalDecoder, title: String, artist: String, album: String,
        duration: Double, cueStartTime: Double? = nil, cueEndTime: Double? = nil,
        startAt logicalTime: Double = 0, mediaKey: String? = nil
    ) throws {
        discardParkedMedia()
        loadedMediaKey = mediaKey
        activeSFBDecoder = decoder
        removePeriodicObserver()
        clearLiveState()
        resetSFBIfNeeded()
        activateAudioSession()
        isVideoMode = false
        // 让 AVPlayer 静音让位。
        removeEndObserver()
        player.replaceCurrentItem(with: nil)
        activeItemID = nil
        resourceLoader = nil
        protocolLoader = nil
        npTitle = title; npArtist = artist; npAlbum = album
        configurePlaybackSegment(cueStartTime: cueStartTime, cueEndTime: cueEndTime, storedDuration: duration)
        currentTime = 0
        status = .loading
        failureReportedForSelection = false
        lastRemoteFailure = nil
        decodedTemporaryFileURL = fileURL
        selectionStartRoute = "decoded"
        usingSFB = true
        startSFBPolling()
        // CUE rows start inside the shared image even at visible time zero.
        let startTarget = playbackSegment.physicalTime(forLogicalTime: logicalTime)
        sfbStartedAtPhysicalTime = startTarget
        do {
            activeSFBGeneration = try sfb.play(
                url: fileURL,
                decoder: decoder,
                startingAt: startTarget
            )
            loadChapters(fromLocalFile: fileURL)
            if spectrumAnalysisEnabled { installSFBSpectrumTap() }
            isPlaying = true
            status = .playing
            plog("📺 TV engine.loadDecoded(\(decoder)) \(fileURL.lastPathComponent) dur=\(duration)")
        } catch {
            activeSFBGeneration = nil
            sfbStartedAtPhysicalTime = nil
            sfb.stop()
            usingSFB = false
            stopSFBPolling()
            loadedMediaKey = nil
            removeDecodedTemporaryFile()
            reportFailure(error.localizedDescription)
            plog("📺 TV engine: SFB decode FAILED — \(error.localizedDescription)")
            updateNowPlayingInfo()
            throw error
        }
        updateNowPlayingInfo()
    }

    @discardableResult
    func play() -> Bool {
        if let externalTransport {
            if externalOwnsAudioSession { activateAudioSession() }
            externalTransport.resume()
            isPlaying = true
            status = .playing
            if externalOwnsAudioSession { updateNowPlayingInfo() }
            return true
        }
        activateAudioSession()
        if isLiveStream, player.currentItem == nil, !usingLivePCM, let liveRequest {
            startLiveRadio(liveRequest)
            return true
        }
        if usingSFB {
            guard sfb.isPlaying || sfb.resume() else {
                isPlaying = false
                if case .failed = status {
                    // Preserve the actionable decoder error until a new load.
                } else {
                    status = .paused
                }
                updateNowPlayingInfo()
                return false
            }
            if sfbTimer == nil { startSFBPolling() }
            noteAudibleStart()
        } else {
            guard player.currentItem != nil, parkedSameMediaKey == nil else {
                isPlaying = false
                if case .failed = status {
                    // Preserve the actionable transport error until a new load.
                } else {
                    status = .paused
                }
                updateNowPlayingInfo()
                return false
            }
            player.defaultRate = Float(effectivePlaybackRate)
            player.currentItem?.audioTimePitchAlgorithm = .timeDomain
            player.play()
        }
        if isLiveStream, !usingLivePCM {
            // A live AVPlayer has only been asked to start at this point. Its
            // time-control observer establishes the audible start and avoids
            // presenting a stalled connection as already playing.
            isPlaying = player.timeControlStatus == .playing
            status = isPlaying ? .playing : .loading
            if isPlaying, liveStartedAt == nil { liveStartedAt = Date() }
        } else {
            isPlaying = true
            status = .playing
        }
        updateNowPlayingInfo()
        return true
    }

    /// Starts the prepared item on its logical timeline. CUE rows require an
    /// initial physical seek even when their visible time is zero; defer
    /// AVPlayer playback until that seek has completed to avoid leaking audio
    /// from the first track in the shared image.
    func startPlayback(at logicalTime: Double, autoPlay: Bool, forceSeek: Bool = false) {
        guard !isLiveStream else {
            if autoPlay { _ = play() } else { pause() }
            return
        }
        if !autoPlay { selectionRequestedAt = nil }
        let target = playbackSegment.physicalTime(forLogicalTime: logicalTime)
        currentTime = playbackSegment.logicalTime(forPhysicalTime: target)
        pendingStartID = nil

        if usingSFB {
            // `loadDecoded` already started the decoder here, and the player
            // ignores a seek until decoding has begun.
            let startedThere = sfbStartedAtPhysicalTime.map { abs($0 - target) < 0.05 } ?? false
            sfbStartedAtPhysicalTime = nil
            if !startedThere { sfb.seek(target) }
            if autoPlay {
                _ = play()
            } else {
                sfb.pause()
                stopSFBPolling()
                isPlaying = false
                status = .paused
                updateNowPlayingInfo()
                deactivateAudioSessionAfterPause()
            }
            return
        }

        guard let activeItemID, let item = player.currentItem else {
            reportFailure(PMString("ext.tv.playback.failed"))
            return
        }
        let wasReusedItem = reusedCurrentItemForSelection
        reusedCurrentItemForSelection = false
        let currentPhysical = item.currentTime().seconds
        let needsSeek = wasReusedItem
            ? (forceSeek || !currentPhysical.isFinite || abs(currentPhysical - target) > 0.08)
            : (target > 0 || forceSeek)
        guard needsSeek else {
            if wasReusedItem { applySegmentEnd(to: item, expectedItemID: activeItemID) }
            if autoPlay {
                _ = play()
                if wasReusedItem { noteAudibleStart() }
            } else {
                pause()
            }
            return
        }

        player.pause()
        removeSegmentBoundaryObserver()
        item.forwardPlaybackEndTime = .invalid
        pendingSeekID = nil
        let startID = UUID()
        pendingStartID = startID
        player.seek(
            to: CMTime(seconds: target, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        ) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, finished, self.pendingStartID == startID,
                      self.activeItemID == activeItemID, let current = self.player.currentItem else { return }
                self.pendingStartID = nil
                self.currentTime = self.playbackSegment.logicalTime(forPhysicalTime: target)
                self.applySegmentEnd(to: current, expectedItemID: activeItemID)
                if autoPlay {
                    _ = self.play()
                } else {
                    self.isPlaying = false
                    self.status = .paused
                    self.updateNowPlayingInfo()
                    self.deactivateAudioSessionAfterPause()
                }
            }
        }
    }

    func pause() {
        if let externalTransport {
            externalTransport.pause()
            isPlaying = false
            status = .paused
            if externalOwnsAudioSession {
                deactivateAudioSessionAfterPause()
                updateNowPlayingInfo()
            }
            return
        }
        pendingStartID = nil
        liveStallTask?.cancel()
        liveStallTask = nil
        if isLiveStream {
            removeEndObserver()
            removeSegmentBoundaryObserver()
            removeStalledObserver()
            if usingSFB || usingLivePCM {
                resetSFBIfNeeded()
            } else {
                player.pause()
                player.replaceCurrentItem(with: nil)
            }
            activeItemID = nil
            liveMetadataOutput = nil
            liveMetadataReceiver = nil
            liveStartedAt = nil
            isPlaying = false
            resetSpectrumLevels()
            currentTime = 0
            status = .paused
            updateNowPlayingInfo()
            deactivateAudioSessionAfterPause()
            return
        }
        if usingSFB {
            sfb.pause()
            stopSFBPolling()
        } else {
            player.pause()
        }
        selectionRequestedAt = nil
        isPlaying = false
        resetSpectrumLevels()
        status = .paused
        updateNowPlayingInfo()
        deactivateAudioSessionAfterPause()
    }

    /// 选歌之后第一次出声:记下离选歌过了多久、走的哪条路(直连流 / 协议直连 / 本机解码,
    /// 有没有用上预取的开头)。暂停着开始的不算。
    private func noteAudibleStart() {
        guard !isLiveStream, let requestedAt = selectionRequestedAt else { return }
        selectionRequestedAt = nil
        let milliseconds = Int(((ProcessInfo.processInfo.systemUptime - requestedAt) * 1_000).rounded())
        plog("📺 TV engine: audible \(milliseconds)ms after the start request (\(selectionStartRoute)) '\(npTitle)'")
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func setRemoteTrackCommandAvailability(previous: Bool, next: Bool) {
        remotePreviousTrackCommandEnabled = previous
        remoteNextTrackCommandEnabled = next
        let commands = MPRemoteCommandCenter.shared()
        commands.previousTrackCommand.isEnabled = previous
        commands.nextTrackCommand.isEnabled = next
    }

    var hasPreparedAudio: Bool {
        usingSFB || (player.currentItem != nil && parkedSameMediaKey == nil)
    }

    func stop() {
        discardParkedMedia(tearingDownItem: false)
        loadedMediaKey = nil
        reusedCurrentItemForSelection = false
        removePeriodicObserver()
        if let externalTransport {
            self.externalTransport = nil
            isExternallyDriven = false
            externalTransport.stop()
            externalOwnsAudioSession = false
        }
        resetSFBIfNeeded()
        removeEndObserver()
        removeSegmentBoundaryObserver()
        removeStalledObserver()
        pendingStartID = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        activeItemID = nil
        resourceLoader = nil
        protocolLoader = nil
        isVideoMode = false
        clearLiveState()
        npTitle = ""; npArtist = ""; npAlbum = ""
        isPlaying = false
        currentTime = 0
        playbackSegment = TVPlaybackSegment(cueStartTime: nil, cueEndTime: nil, storedDuration: 0)
        segmentEndHandled = false
        status = .idle
        if managesSystemPlayback {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            disableRemoteTransportCommands()
        }
        deactivateAudioSession()
    }

    func seek(to seconds: Double) {
        // A song playing its playback range is only heard from the range start.
        let seconds = max(playbackFloor, seconds.isFinite ? seconds : 0)
        if let externalTransport {
            let target = max(0, duration > 0 ? min(seconds, duration) : seconds)
            externalTransport.seek(target)
            currentTime = target
            return
        }
        guard !isLiveStream else { return }
        pendingStartID = nil
        let target = playbackSegment.physicalTime(forLogicalTime: seconds)
        currentTime = playbackSegment.logicalTime(forPhysicalTime: target)
        if usingSFB {
            sfb.seek(target)
            updateNowPlayingInfo()
            return
        }
        let seekID = UUID()
        pendingSeekID = seekID
        let expectedItemID = activeItemID
        player.seek(
            to: CMTime(seconds: target, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        ) { [weak self] finished in
            // seek completion 回调走 AVPlayer 内部串行队列,不保证主线程,显式跳主线程而非 assumeIsolated。
            Task { @MainActor in
                guard let self, self.activeItemID == expectedItemID else { return }
                if self.pendingSeekID == seekID {
                    self.pendingSeekID = nil
                    if finished, let secs = self.player.currentItem?.currentTime().seconds, secs.isFinite {
                        self.currentTime = self.playbackSegment.logicalTime(forPhysicalTime: secs)
                    }
                }
                self.updateNowPlayingInfo()
            }
        }
    }

    // MARK: 实时频谱

    /// Only spectrum-backed immersive themes opt into PCM taps and FFT work.
    /// Other screens no longer receive an invisible 25Hz observable update.
    func setSpectrumAnalysisEnabled(_ enabled: Bool) {
        guard spectrumAnalysisEnabled != enabled else { return }
        spectrumAnalysisEnabled = enabled
        if enabled {
            spectrumUsedOnCurrentItem = true
            installCurrentSpectrumSource()
        } else {
            // 只停分析,不拆这首歌上已经挂着的取样节点:AVPlayer 播放中途换 audioMix 会重建音频管线,
            // 歌会停一下(进出全屏、全屏里开关播放列表和效果选择器都会走到这里)。节点留到换歌,
            // 再打开时直接接着用。
            stopSpectrumAnalysis()
            if karaokeTapWanted { installCurrentKaraokeTap() }
        }
    }

    /// 停掉分析和轮询,频谱归零;取样节点和管线的格式都留着(`reset()` 会清掉格式,节点不会再配置一次)。
    private func stopSpectrumAnalysis() {
        if !replayGainEnabled && !karaokeTapWanted {
            spectrumSetupTask?.cancel()
            spectrumSetupTask = nil
        }
        spectrumTask?.cancel()
        spectrumTask = nil
        resetSpectrumLevels()
    }

    /// 正在播的这个条目上挂着取样节点。
    private var currentItemHasTap: Bool {
        processingTap != nil && activeItemID != nil && tappedItemID == activeItemID
    }

    /// Puts the karaoke processor into (or takes it out of) the playing
    /// item's audio tap.
    func setKaraokeTapEnabled(_ enabled: Bool) {
        guard karaokeTapWanted != enabled else { return }
        karaokeTapWanted = enabled
        if enabled {
            installCurrentKaraokeTap()
        } else if !spectrumAnalysisEnabled && !replayGainEnabled {
            clearSpectrumSource()
        }
    }

    private func installCurrentKaraokeTap() {
        guard karaokeTapWanted, !usingSFB, !usingLivePCM, !currentItemHasTap,
              let item = player.currentItem, let activeItemID else { return }
        installAVPlayerSpectrumTap(on: item, expectedItemID: activeItemID)
    }

    private func installCurrentSpectrumSource() {
        guard spectrumAnalysisEnabled else { return }
        if usingSFB {
            installSFBSpectrumTap()
        } else if usingLivePCM {
            installMixerSpectrumTap(on: livePCMEngine.mainMixerNode)
        } else if currentItemHasTap {
            plog("📺 TV engine: spectrum resumes on the attached tap")
            startSpectrumPolling()
        } else if let item = player.currentItem, let activeItemID {
            installAVPlayerSpectrumTap(on: item, expectedItemID: activeItemID)
        }
    }

    /// AVPlayer 解码后的公共处理节点:按开关应用 ReplayGain、伴奏处理及频谱取样。
    /// - Parameter carriesOver: 上一首开过频谱分析,这一首起播时先挂上节点(此刻还没在出声)。
    private func installAVPlayerSpectrumTap(
        on item: AVPlayerItem,
        expectedItemID: ObjectIdentifier,
        carriesOver: Bool = false
    ) {
        guard spectrumAnalysisEnabled || karaokeTapWanted || replayGainEnabled || carriesOver else { return }
        spectrumSetupTask?.cancel()
        spectrumSetupTask = Task { [weak self, weak item] in
            guard let item else { return }
            do {
                let tracks = try await item.asset.loadTracks(withMediaType: .audio)
                if tracks.isEmpty, !Task.isCancelled, let self, self.activeItemID == expectedItemID {
                    self.spectrumUnavailableItemID = expectedItemID
                }
                guard !Task.isCancelled,
                      let self,
                      self.spectrumAnalysisEnabled || self.karaokeTapWanted || self.replayGainEnabled || carriesOver,
                      self.activeItemID == expectedItemID,
                      let track = tracks.first,
                      let tap = TVAudioProcessingTapFactory.make(context: TVAudioTapContext(
                          pipeline: self.spectrumPipeline,
                          karaoke: TVKaraokeTapRenderer(processor: self.karaokeProcessor),
                          replayGain: TVReplayGainRenderer(control: self.replayGainControl)
                      )) else {
                    return
                }

                let parameters = AVMutableAudioMixInputParameters(track: track)
                parameters.audioTapProcessor = tap
                let mix = AVMutableAudioMix()
                mix.inputParameters = [parameters]
                item.audioMix = mix
                self.processingTap = tap
                self.tappedItemID = expectedItemID
                self.applyAVPlayerMixVolume()
                self.isKaraokeTapInstalled = true
                self.spectrumUnavailableItemID = nil
                plog("📺 TV engine: spectrum tap attached carriesOver=\(carriesOver)")
                if self.spectrumAnalysisEnabled { self.startSpectrumPolling() }
            } catch {
                // 部分直播流没有可枚举的 AVAssetTrack；这时保持零频谱，绝不伪造数据。
                plog("TVAudioEngine: spectrum track unavailable — \(error.localizedDescription)")
                if let self, self.activeItemID == expectedItemID {
                    self.spectrumUnavailableItemID = expectedItemID
                }
            }
        }
    }

    private func installSFBSpectrumTap() {
        guard spectrumAnalysisEnabled else { return }
        sfb.modifyProcessingGraph { [weak self] engine in
            self?.installMixerSpectrumTap(on: engine.mainMixerNode)
        }
    }

    private func installMixerSpectrumTap(on mixer: AVAudioMixerNode) {
        guard spectrumAnalysisEnabled else { return }
        if tappedMixer === mixer {
            startSpectrumPolling()
            return
        }
        if let tappedMixer { _ = PrimuseRemoveNodeTap(tappedMixer, 0) }
        tappedMixer = nil
        let format = mixer.outputFormat(forBus: 0)
        guard format.sampleRate.isFinite, format.sampleRate > 0, format.channelCount > 0 else {
            return
        }
        spectrumPipeline.setSampleRate(format.sampleRate)
        guard TVMixerSpectrumTap.install(
            on: mixer,
            bufferSize: AVAudioFrameCount(spectrumPipeline.windowSize),
            format: format,
            pipeline: spectrumPipeline
        ) else {
            return
        }
        tappedMixer = mixer
        startSpectrumPolling()
    }

    /// 换节奏时只重启轮询任务, tap 与分析器的平滑状态都保留。
    func setSpectrumPacing(_ value: SpectrumPublishPacing) {
        guard spectrumPacing != value else { return }
        spectrumPacing = value
        guard spectrumTask != nil else { return }
        spectrumTask?.cancel()
        spectrumTask = nil
        startSpectrumPolling()
    }

    private func startSpectrumPolling() {
        guard !isExternallyDriven, spectrumAnalysisEnabled, isPlaying, spectrumTask == nil else { return }
        let pipeline = spectrumPipeline
        let pacing = spectrumPacing
        spectrumTask = Task.detached(priority: .userInitiated) { [weak self, pipeline] in
            var playout = TVSpectrumPlayoutState()
            let interval = Duration.seconds(pacing.pollInterval)
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { break }
                guard let next = pipeline.analyze(
                    pacing: pacing,
                    playout: &playout,
                    bandCount: TVSpectrumConfiguration.bandCount
                ) else { continue }
                await MainActor.run { [weak self] in
                    guard let self, self.spectrumAnalysisEnabled, self.isPlaying else { return }
                    self.publishSpectrumLevels(next)
                }
            }
        }
    }

    private func suspendSpectrumPolling() {
        spectrumTask?.cancel()
        spectrumTask = nil
        resetSpectrumLevels()
    }

    private func clearSpectrumSource() {
        spectrumSetupTask?.cancel()
        spectrumSetupTask = nil
        spectrumTask?.cancel()
        spectrumTask = nil
        if let tappedMixer {
            _ = PrimuseRemoveNodeTap(tappedMixer, 0)
        }
        tappedMixer = nil
        if player.currentItem?.audioMix != nil {
            plog("📺 TV engine: spectrum tap detached")
            player.currentItem?.audioMix = nil
        }
        processingTap = nil
        tappedItemID = nil
        isKaraokeTapInstalled = false
        spectrumPipeline.reset()
        resetSpectrumLevels()
    }

    private func resetSpectrumLevels() {
        guard spectrumLevels.contains(where: { $0 != 0 }) else { return }
        publishSpectrumLevels(Array(repeating: 0, count: TVSpectrumConfiguration.bandCount))
    }

    private func publishSpectrumLevels(_ levels: [Float]) {
        spectrumLevels = levels
        latestSpectrumLevels = levels
    }

    // MARK: SFB(非原生格式)引擎切换 / 状态镜像

    /// 切回 AVPlayer 路径前,确保 SFB 引擎停掉、轮询取消。
    private func resetSFBIfNeeded() {
        clearSpectrumSource()
        radioLiveStreamTask?.cancel()
        radioLiveStreamTask = nil
        radioLiveStreamSource?.cancel()
        radioLiveStreamSource = nil
        livePCMBufferGate?.cancel()
        livePCMBufferGate = nil
        stopLivePCMPolling()
        if usingLivePCM {
            livePCMNode.stop()
            livePCMEngine.stop()
            livePCMEngine.reset()
            usingLivePCM = false
        }
        activeSFBGeneration = nil
        sfbStartedAtPhysicalTime = nil
        if usingSFB { sfb.stop(); usingSFB = false; stopSFBPolling() }
        removeDecodedTemporaryFile()
    }

    private func configureLivePCM(format: AVAudioFormat) throws {
        livePCMNode.stop()
        livePCMEngine.stop()
        livePCMEngine.reset()
        if !livePCMNodeAttached {
            livePCMEngine.attach(livePCMNode)
            livePCMNodeAttached = true
        }
        livePCMEngine.disconnectNodeOutput(livePCMNode)
        // connect 不接受格式时抛 Objective-C 异常, 经垫片转成错误交给电台的失败处理。
        var connectError: NSError?
        guard PrimuseConnectNodes(livePCMEngine, livePCMNode, livePCMEngine.mainMixerNode, format, &connectError) else {
            plog("⚠️ TV live PCM connect failed for sr\(format.sampleRate)/ch\(format.channelCount): \(connectError?.localizedDescription ?? "unknown")")
            throw connectError ?? NSError(domain: "PrimuseAudioEngine", code: 1)
        }
        if spectrumAnalysisEnabled {
            installMixerSpectrumTap(on: livePCMEngine.mainMixerNode)
        }
        livePCMEngine.prepare()
        try livePCMEngine.start()
        usingLivePCM = true
    }

    private func scheduleLivePCM(
        _ buffer: AVAudioPCMBuffer,
        gate: TVLivePCMBufferGate
    ) {
        livePCMNode.scheduleBuffer(
            buffer,
            completionCallbackType: .dataConsumed
        ) { _ in gate.release() }
    }

    private func startLivePCMPolling() {
        stopLivePCMPolling()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.usingLivePCM else { return }
                if let startedAt = self.liveStartedAt {
                    self.currentTime = max(0, Date().timeIntervalSince(startedAt))
                }
                self.isPlaying = self.livePCMNode.isPlaying
                self.updateNowPlayingInfo()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        livePCMTimer = timer
    }

    private func stopLivePCMPolling() {
        livePCMTimer?.invalidate()
        livePCMTimer = nil
    }

    private func removeDecodedTemporaryFile() {
        guard let fileURL = decodedTemporaryFileURL else { return }
        decodedTemporaryFileURL = nil
        do {
            try TVDecodedTemporaryFilePolicy.removeIfManaged(
                fileURL,
                in: FileManager.default.temporaryDirectory
            )
        } catch {
            plog("📺 TV engine: temporary decode cleanup failed — \(error.localizedDescription)")
        }
    }

    /// SFB 无 AVPlayer 的 periodicTimeObserver,用定时器把 currentTime/duration/isPlaying 镜像进
    /// @Observable 属性,供正在播放页进度与传输键读取。
    private func startSFBPolling() {
        stopSFBPolling()
        let interval = playbackSegment.physicalEnd == nil ? 0.25 : 0.05
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncFromSFB(generation: nil) }
        }
        RunLoop.main.add(t, forMode: .common)
        sfbTimer = t
    }

    private func stopSFBPolling() {
        sfbTimer?.invalidate()
        sfbTimer = nil
    }

    private func syncFromSFB(generation: TVSFBEngine.Generation?) {
        guard usingSFB else { return }
        if let generation, generation != activeSFBGeneration { return }
        let previousSecond = Int(currentTime)
        let previousPlaying = isPlaying
        let previousDuration = duration
        if isLiveStream, let liveStartedAt {
            currentTime = max(0, Date().timeIntervalSince(liveStartedAt))
        } else {
            // No time until the first frame is audible; keep the start
            // position shown meanwhile.
            if let t = sfb.currentTime {
                if playbackSegment.hasReachedPhysicalEnd(t) {
                    handleSFBEnded(generation: activeSFBGeneration)
                    return
                }
                if t.isFinite {
                    let logical = playbackSegment.logicalTime(forPhysicalTime: t)
                    if abs(logical - currentTime) >= 0.02 || !sfb.isPlaying && logical != currentTime {
                        currentTime = logical
                    }
                }
            }
            if duration <= 0, sfb.duration > 0 {
                duration = playbackSegment.logicalTime(forPhysicalTime: sfb.duration)
            }
        }
        let nextPlaying = sfb.isPlaying
        if isPlaying != nextPlaying { isPlaying = nextPlaying }
        if Int(currentTime) != previousSecond || isPlaying != previousPlaying || duration != previousDuration {
            updateNowPlayingInfo()
        }
    }

    private func handleSFBEnded(generation: TVSFBEngine.Generation?) {
        guard usingSFB,
              !segmentEndHandled,
              generation == nil || generation == activeSFBGeneration else { return }
        segmentEndHandled = true
        handleEnded()
    }

    private func handleSFBFailure(
        _ message: String,
        generation: TVSFBEngine.Generation? = nil
    ) {
        guard usingSFB || radioLiveStreamSource != nil else { return }
        if let generation, generation != activeSFBGeneration { return }
        if radioLiveStreamSource != nil,
           liveDecodedFallbackNeedsValidation,
           let url = liveRequest?.url {
            rejectedDecodedRadioURLs.insert(url.absoluteString)
            liveDecodedFallbackNeedsValidation = false
        }
        resetSFBIfNeeded()
        reportFailure(message)
    }

    func seekToFraction(_ f: Double) {
        guard !isLiveStream, duration > 0 else { return }
        seek(to: duration * max(0, min(1, f)))
    }

    func skip(by delta: Double) {
        guard !isLiveStream else { return }
        seek(to: currentTime + delta)
    }

    // MARK: 内部

    /// A failed AVPlayer cannot accept another playable item; retry needs a new player.
    private func replaceFailedPlayerIfNeeded() {
        guard player.status == .failed else { return }
        let volume = player.volume
        let isMuted = player.isMuted
        player.pause()
        player.replaceCurrentItem(with: nil)
        player = makePlayer()
        player.automaticallyWaitsToMinimizeStalling = true
        player.volume = volume
        player.isMuted = isMuted
        plog("📺 TV engine: replaced failed AVPlayer")
    }

    private func removePeriodicObserver() {
        timeObservationID = nil
        pendingSeekID = nil
        guard let timeObserver else { return }
        player.removeTimeObserver(timeObserver)
        self.timeObserver = nil
    }

    private func addPeriodicObserver(expectedItemID: ObjectIdentifier) {
        let observationID = UUID()
        timeObservationID = observationID
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                // Removing an observer does not retract callbacks already queued for the old song.
                guard let self, self.timeObservationID == observationID,
                      self.activeItemID == expectedItemID,
                      let item = self.player.currentItem,
                      ObjectIdentifier(item) == expectedItemID else { return }
                if self.isLiveStream {
                    if let startedAt = self.liveStartedAt,
                       self.player.timeControlStatus == .playing {
                        self.currentTime = max(0, Date().timeIntervalSince(startedAt))
                    }
                    if self.player.timeControlStatus == .playing {
                        self.liveStallTask?.cancel()
                        self.liveStallTask = nil
                        if self.status != .loading {
                            self.status = .playing
                        }
                    }
                } else if self.pendingStartID == nil, self.pendingSeekID == nil, time.seconds.isFinite {
                    if self.playbackSegment.hasReachedPhysicalEnd(time.seconds) {
                        self.handleAVPlayerSegmentEnded(expectedItemID: ObjectIdentifier(item))
                        return
                    }
                    self.currentTime = self.playbackSegment.logicalTime(forPhysicalTime: time.seconds)
                }
                self.isPlaying = (self.player.timeControlStatus == .playing)
                if !self.isLiveStream, self.duration <= 0 {
                    let d = item.duration.seconds
                    if d.isFinite, d > 0 {
                        self.duration = self.playbackSegment.logicalTime(
                            forPhysicalTime: d
                        )
                    }
                }
                if item.status == .failed {
                    if !self.isLiveStream, let remoteFailure = TVRemoteFailureText.failure(for: item.error) {
                        self.reportRemoteFailure(remoteFailure)
                    } else {
                        self.reportFailure(
                            item.error?.localizedDescription
                                ?? PMString("ext.tv.playback.failed")
                        )
                    }
                }
            }
        }
    }

    private func removeEndObserver() {
        guard let endObserver else { return }
        NotificationCenter.default.removeObserver(endObserver)
        self.endObserver = nil
    }

    private func installSegmentBoundaryObserver(expectedItemID: ObjectIdentifier) {
        guard let physicalEnd = playbackSegment.physicalEnd else { return }
        segmentBoundaryObserver = player.addBoundaryTimeObserver(
            forTimes: [NSValue(time: CMTime(seconds: physicalEnd, preferredTimescale: 600))],
            queue: .main
        ) { [weak self] in
            MainActor.assumeIsolated {
                self?.handleAVPlayerSegmentEnded(expectedItemID: expectedItemID)
            }
        }
    }

    private func removeSegmentBoundaryObserver() {
        guard let segmentBoundaryObserver else { return }
        player.removeTimeObserver(segmentBoundaryObserver)
        self.segmentBoundaryObserver = nil
    }

    private func handleAVPlayerSegmentEnded(expectedItemID: ObjectIdentifier) {
        guard !segmentEndHandled,
              activeItemID == expectedItemID,
              player.currentItem.map(ObjectIdentifier.init) == expectedItemID else { return }
        if restartKaraokeLoopAtEnd() { return }
        segmentEndHandled = true
        player.pause()
        removeSegmentBoundaryObserver()
        removeEndObserver()
        activeItemID = nil
        handleEnded()
    }

    private func handleAVPlayerItemEnded(endedItemID: ObjectIdentifier) {
        guard PlaybackEndIdentityPolicy.shouldAdvance(
            endedItemID: endedItemID,
            activeItemID: activeItemID,
            currentItemID: player.currentItem.map(ObjectIdentifier.init)
        ) else {
            plog("📺 TV engine: ignored stale didPlayToEnd notification")
            return
        }
        if restartKaraokeLoopAtEnd() { return }
        // Make the accepted end transition single-shot before advancing the
        // queue. A repeat/new selection installs a fresh item-bound observer.
        removeEndObserver()
        removeSegmentBoundaryObserver()
        removeStalledObserver()
        activeItemID = nil
        handleEnded()
    }

    private func handleEnded() {
        plog("📺 TV engine: didPlayToEnd → advance")
        if usingSFB {
            if let key = loadedMediaKey, !key.isEmpty, let url = decodedTemporaryFileURL {
                discardParkedMedia()
                parkedDecodedFile = (key, url, activeSFBDecoder)
                decodedTemporaryFileURL = nil
            }
            resetSFBIfNeeded()
        }
        pendingStartID = nil
        isPlaying = false
        if !isLiveStream { currentTime = duration }
        status = .paused
        onEnded?()
        if status != .loading, parkedDecodedFile != nil {
            discardParkedMedia()
        }
    }

    private func configurePlaybackSegment(cueStartTime: Double?, cueEndTime: Double?, storedDuration: Double) {
        playbackSegment = TVPlaybackSegment(cueStartTime: cueStartTime, cueEndTime: cueEndTime, storedDuration: storedDuration)
        duration = playbackSegment.logicalDuration
        segmentEndHandled = false
    }

    /// A requested song whose audio is not arriving. AVPlayer itself waits as
    /// long as it takes, so without this a dropped network left an endless
    /// spinner. Ends the wait, keeping the position, once the device has been
    /// offline for a few seconds, or nothing new has buffered for
    /// `RangeFetchDeadline.defaultStallLimit`. A slow network whose buffer is
    /// still growing is left to finish.
    private func startWaitWatchdog(expectedItemID: ObjectIdentifier) {
        waitWatchdogTask?.cancel()
        let deadline = RangeFetchDeadline(stallLimit: RangeFetchDeadline.defaultStallLimit, totalLimit: 24 * 3600)
        waitWatchdogTask = Task { @MainActor [weak self] in
            var waitStartedAt: TimeInterval?
            var lastProgressAt: TimeInterval = 0
            var bufferedAtLastProgress: Double = 0
            var sawProgress = false
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.activeItemID == expectedItemID, let item = self.player.currentItem,
                      ObjectIdentifier(item) == expectedItemID, !self.isLiveStream, !self.usingSFB else { return }
                // Waiting only counts once Play was asked for: a paused restore
                // that has not started yet is not a stalled playback.
                let wantsAudio = self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                    || (self.selectionRequestedAt != nil && (self.pendingStartID != nil || self.status == .loading))
                guard wantsAudio else { waitStartedAt = nil; continue }
                let now = ProcessInfo.processInfo.systemUptime
                let buffered = Self.bufferedSeconds(of: item)
                guard let startedAt = waitStartedAt else {
                    waitStartedAt = now; lastProgressAt = now
                    bufferedAtLastProgress = buffered; sawProgress = false
                    continue
                }
                if buffered > bufferedAtLastProgress + 0.05 {
                    bufferedAtLastProgress = buffered; lastProgressAt = now; sawProgress = true
                }
                if RemoteReadFailurePolicy.classify(
                    now: now, startedAt: startedAt, offlineSince: NetworkPathState.unavailableSince,
                    lastConnectivityFailureAt: nil, lastSlowStallAt: nil,
                    lastTransferAt: sawProgress ? lastProgressAt : nil,
                    minimumOfflineDuration: RemoteReadFailurePolicy.sustainedOfflineInterval
                ) == .noConnection {
                    plog("📺 TV engine: no network for \(Int(RemoteReadFailurePolicy.sustainedOfflineInterval))s while waiting for audio; stopping at \(String(format: "%.1f", self.currentTime))s")
                    self.reportRemoteFailure(.noConnection)
                    return
                }
                if deadline.verdict(startedAt: startedAt, lastActivityAt: lastProgressAt, now: now) != .waiting {
                    let failure: RemoteReadFailure = sawProgress ? .tooSlow : .noConnection
                    plog("📺 TV engine: nothing buffered for \(Int(deadline.stallLimit))s while waiting (\(failure)); stopping at \(String(format: "%.1f", self.currentTime))s")
                    self.reportRemoteFailure(failure)
                    return
                }
            }
        }
    }

    private static func bufferedSeconds(of item: AVPlayerItem) -> Double {
        item.loadedTimeRanges.reduce(0) { total, value in
            let duration = value.timeRangeValue.duration.seconds
            return duration.isFinite ? total + max(0, duration) : total
        }
    }

    /// Stops the selection for a network reason with the matching message.
    private func reportRemoteFailure(_ failure: RemoteReadFailure) {
        lastRemoteFailure = failure
        reportFailure(TVRemoteFailureText.message(for: failure))
    }

    private func reportFailure(_ message: String) {
        guard !failureReportedForSelection else { return }
        failureReportedForSelection = true
        discardParkedMedia(tearingDownItem: false)
        loadedMediaKey = nil
        reusedCurrentItemForSelection = false
        removePeriodicObserver()
        pendingStartID = nil
        liveStallTask?.cancel()
        liveStallTask = nil
        player.pause()
        itemStatusObs?.invalidate()
        itemStatusObs = nil
        removeEndObserver()
        removeSegmentBoundaryObserver()
        removeStalledObserver()
        player.replaceCurrentItem(with: nil)
        activeItemID = nil
        resourceLoader = nil
        protocolLoader = nil
        liveMetadataOutput = nil
        liveMetadataReceiver = nil
        isPlaying = false
        status = .failed(message)
        updateNowPlayingInfo()
        // Call out only after local state is terminal. The owner may
        // synchronously select a replacement item from this callback.
        onFailure?(message)
    }

    private func installStalledObserver(
        for item: AVPlayerItem,
        expectedItemID: ObjectIdentifier
    ) {
        guard isLiveStream else { return }
        stalledObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.playbackStalledNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleLiveStallRecovery(expectedItemID: expectedItemID)
            }
        }
    }

    private func scheduleLiveStallRecovery(expectedItemID: ObjectIdentifier) {
        guard isLiveStream,
              activeItemID == expectedItemID,
              liveStallTask == nil else { return }
        let requestID = liveRequest?.id
        let delay: Duration = liveStartedAt == nil ? .seconds(20) : .seconds(8)
        liveStallTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self,
                  self.isLiveStream,
                  self.liveRequest?.id == requestID,
                  self.activeItemID == expectedItemID,
                  self.player.currentItem.map(ObjectIdentifier.init) == expectedItemID,
                  self.player.timeControlStatus != .playing else { return }
            self.liveStallTask = nil
            self.reportFailure(PMString("ext.tv.playback.failed"))
        }
    }

    private func removeStalledObserver() {
        liveStallTask?.cancel(); liveStallTask = nil
        waitWatchdogTask?.cancel(); waitWatchdogTask = nil
        playerTimeControlObs?.invalidate(); playerTimeControlObs = nil
        playerStatusObs?.invalidate(); playerStatusObs = nil
        guard let stalledObserver else { return }
        NotificationCenter.default.removeObserver(stalledObserver)
        self.stalledObserver = nil
    }

    private func setupAudioSessionObservers() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        audioSessionObservers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] note in
            let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let rawOptions = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            MainActor.assumeIsolated {
                self?.handleAudioSessionInterruption(
                    rawType: rawType,
                    rawOptions: rawOptions
                )
            }
        })
        audioSessionObservers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMediaServicesReset() }
        })
        audioSessionObservers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] note in
            let rawReason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            MainActor.assumeIsolated { self?.handleAudioRouteChange(rawReason: rawReason) }
        })
    }

    private func handleAudioSessionInterruption(rawType: UInt?, rawOptions: UInt?) {
        guard let rawType,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        switch type {
        case .began:
            shouldResumeAfterInterruption = isPlaying || (isLiveStream && status == .loading)
            if externalOwnsAudioSession { externalTransport?.pause() }
            liveStallTask?.cancel()
            liveStallTask = nil
            isPlaying = false
            if status == .playing { status = .paused }
            updateNowPlayingInfo()
        case .ended:
            let systemAllowsResume = AVAudioSession.InterruptionOptions(rawValue: rawOptions ?? 0)
                .contains(.shouldResume)
            let shouldResume = shouldResumeAfterInterruption && systemAllowsResume
            shouldResumeAfterInterruption = false
            guard shouldResume else { return }
            sessionIsActive = false
            if isLiveStream {
                reportFailure(PMString("ext.tv.playback.failed"))
            } else {
                _ = play()
            }
        @unknown default:
            shouldResumeAfterInterruption = false
        }
    }

    private func handleMediaServicesReset() {
        let shouldResume = isPlaying
            || shouldResumeAfterInterruption
            || (isLiveStream && status == .loading)
        sessionCategoryConfigured = false
        sessionIsActive = false
        guard shouldResume else { return }
        if isLiveStream {
            reportFailure(PMString("ext.tv.playback.failed"))
        } else {
            _ = play()
        }
    }

    private func handleAudioRouteChange(rawReason: UInt?) {
        guard let rawReason,
              let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason),
              reason == .oldDeviceUnavailable,
              isPlaying else { return }
        sessionIsActive = false
        activateAudioSession()
    }

    // MARK: Now Playing Info / 遥控

    private func updateNowPlayingInfo() {
        guard managesSystemPlayback else { return }
        let hasCurrentItem = isExternallyDriven || (isLiveStream ? liveRequest != nil : hasPreparedAudio)
        let projection = NowPlayingPlaybackProjectionPolicy.projection(
            hasCurrentItem: hasCurrentItem,
            isPlaying: isPlaying,
            isLoading: status == .loading,
            preferredPlaybackRate: effectivePlaybackRate
        )
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: npTitle,
            MPMediaItemPropertyArtist: npArtist,
            MPMediaItemPropertyAlbumTitle: npAlbum,
            MPNowPlayingInfoPropertyPlaybackRate: projection.playbackRate,
        ]
        if isLiveStream {
            info[MPNowPlayingInfoPropertyIsLiveStream] = true
        } else {
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
            if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        }
        info[MPNowPlayingInfoPropertyMediaType] = isVideoMode
            ? MPNowPlayingInfoMediaType.video.rawValue
            : MPNowPlayingInfoMediaType.audio.rawValue
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.isEnabled = projection.playCommandEnabled
        commands.pauseCommand.isEnabled = projection.pauseCommandEnabled
        commands.togglePlayPauseCommand.isEnabled = hasCurrentItem && (status != .loading || isLiveStream)
        commands.changePlaybackPositionCommand.isEnabled = !isLiveStream
        commands.skipForwardCommand.isEnabled = !isLiveStream
        commands.skipBackwardCommand.isEnabled = !isLiveStream
        commands.previousTrackCommand.isEnabled = remotePreviousTrackCommandEnabled
        commands.nextTrackCommand.isEnabled = remoteNextTrackCommandEnabled
    }

    private func setupRemoteCommands() {
        let c = MPRemoteCommandCenter.shared()
        [c.playCommand, c.pauseCommand, c.togglePlayPauseCommand, c.changePlaybackPositionCommand,
         c.skipForwardCommand, c.skipBackwardCommand, c.previousTrackCommand, c.nextTrackCommand].forEach {
            $0.removeTarget(nil)
        }
        [c.playCommand, c.pauseCommand, c.togglePlayPauseCommand, c.previousTrackCommand, c.nextTrackCommand].forEach {
            $0.isEnabled = false
        }
        c.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.handleRemotePlaybackInput(.systemPlay) }
            return .success
        }
        c.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.handleRemotePlaybackInput(.systemPause) }
            return .success
        }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.handleRemotePlaybackInput(.systemToggle) }
            return .success
        }
        c.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent, self?.isLiveStream != true else {
                return .commandFailed
            }
            let position = e.positionTime
            Task { @MainActor in self?.seek(to: position) }
            return .success
        }
        c.skipForwardCommand.preferredIntervals = [10]
        c.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(by: 10) }
            return .success
        }
        c.skipBackwardCommand.preferredIntervals = [10]
        c.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(by: -10) }
            return .success
        }
        c.previousTrackCommand.addTarget { [weak self] _ in
            guard let self, self.remotePreviousTrackCommandEnabled, let cb = self.onRemotePreviousTrack else {
                return .noSuchContent
            }
            Task { @MainActor in cb() }
            return .success
        }
        c.nextTrackCommand.addTarget { [weak self] _ in
            guard let self, self.remoteNextTrackCommandEnabled, let cb = self.onRemoteNextTrack else {
                return .noSuchContent
            }
            Task { @MainActor in cb() }
            return .success
        }
    }

    private func handleRemotePlaybackInput(_ input: TVPlaybackInput) {
        switch TVPlaybackCommandRoutingPolicy.action(for: input) {
        case .resume: if let onRemotePlay { onRemotePlay() } else { play() }
        case .pause: if let onRemotePause { onRemotePause() } else { pause() }
        case .toggle: if let onRemoteTogglePlayPause { onRemoteTogglePlayPause() } else { togglePlayPause() }
        case .none: break
        }
    }

    private func disableRemoteTransportCommands() {
        let c = MPRemoteCommandCenter.shared()
        [c.playCommand, c.pauseCommand, c.togglePlayPauseCommand, c.changePlaybackPositionCommand,
         c.skipForwardCommand, c.skipBackwardCommand, c.previousTrackCommand, c.nextTrackCommand].forEach {
            $0.isEnabled = false
        }
    }

    private func clearLiveState() {
        removeStalledObserver()
        radioLiveStreamTask?.cancel(); radioLiveStreamTask = nil
        radioLiveStreamSource?.cancel(); radioLiveStreamSource = nil
        isLiveStream = false
        liveRequest = nil; liveStartedAt = nil
        liveMetadataOutput = nil; liveMetadataReceiver = nil
        liveDidAttemptDecodedFallback = false
        liveDecodedFallbackNeedsValidation = false
        shouldResumeAfterInterruption = false
    }

    private func beginDecodedLiveRadioFallbackIfNeeded() -> Bool {
        guard isLiveStream, let request = liveRequest, !liveDidAttemptDecodedFallback,
              request.streamFormat == .automatic,
              RadioStreamFormat.inferred(from: request.url) == .automatic,
              !rejectedDecodedRadioURLs.contains(request.url.absoluteString) else {
            return false
        }
        liveDidAttemptDecodedFallback = true
        liveDecodedFallbackNeedsValidation = true
        itemStatusObs?.invalidate(); itemStatusObs = nil
        playerTimeControlObs?.invalidate(); playerTimeControlObs = nil
        removeEndObserver()
        removeStalledObserver()
        player.pause()
        player.replaceCurrentItem(with: nil)
        activeItemID = nil
        liveMetadataOutput = nil; liveMetadataReceiver = nil
        status = .loading
        startDecodedLiveRadio(request)
        return true
    }

    // MARK: DEBUG 冒烟测试 — 用公开 mp3 证明引擎真出声(模拟器可验,不靠听)

    #if DEBUG
    func runSmokeTest(viaLoader: Bool = false) {
        guard let url = URL(string: "https://www.soundhelix.com/examples/mp3/SoundHelix-Song-1.mp3") else { return }
        load(url: url, headers: viaLoader ? ["X-Primuse-Test": "1"] : [:],
             title: "Smoke Test", artist: "Primuse", album: "", duration: 0)
        play()
        Task { @MainActor in
            var passed = false
            for _ in 0..<30 {
                try? await Task.sleep(nanoseconds: 300_000_000)
                if player.timeControlStatus == .playing, currentTime > 0.4 { passed = true; break }
            }
            let msg = passed
                ? "AUDIO_SMOKE_PASS t=\(String(format: "%.2f", currentTime))"
                : "AUDIO_SMOKE_FAIL tc=\(player.timeControlStatus.rawValue) t=\(String(format: "%.2f", currentTime)) status=\(status)"
            Self.writeSmokeResult(msg)
        }
    }

    private static func writeSmokeResult(_ msg: String) {
        plog(msg)
        if let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            try? msg.write(to: dir.appendingPathComponent("audio_smoke_result.txt"),
                           atomically: true, encoding: .utf8)
        }
    }
    #endif
}

private actor TVLivePCMBufferGate {
    private let limit: Int
    private var inFlight = 0
    private var cancelled = false
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    func acquire() async -> Bool {
        guard !cancelled else { return false }
        if inFlight < limit {
            inFlight += 1
            return true
        }
        return await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    nonisolated func release() {
        Task { await signal() }
    }

    nonisolated func cancel() {
        Task { await cancelAll() }
    }

    private func signal() {
        guard !cancelled else { return }
        if waiters.isEmpty {
            inFlight = max(0, inFlight - 1)
        } else {
            waiters.removeFirst().resume(returning: true)
        }
    }

    private func cancelAll() {
        cancelled = true
        inFlight = 0
        let continuations = waiters
        waiters.removeAll()
        continuations.forEach { $0.resume(returning: false) }
    }
}

private struct TVMetadataItemBox: @unchecked Sendable {
    let item: AVMetadataItem
}

private final class TVLiveMetadataReceiver: NSObject, AVPlayerItemMetadataOutputPushDelegate, @unchecked Sendable {
    private let onTitle: @Sendable (String) -> Void

    init(onTitle: @escaping @Sendable (String) -> Void) {
        self.onTitle = onTitle
    }

    nonisolated func metadataOutput(
        _ output: AVPlayerItemMetadataOutput,
        didOutputTimedMetadataGroups groups: [AVTimedMetadataGroup],
        from track: AVPlayerItemTrack?
    ) {
        let titleItems = groups.flatMap(\.items).compactMap { item -> TVMetadataItemBox? in
            let key = (item.key.map { String(describing: $0) } ?? "").lowercased()
            let commonKey = item.commonKey?.rawValue.lowercased() ?? ""
            guard key.contains("title") || key.contains("streamtitle") || commonKey == "title" else {
                return nil
            }
            return TVMetadataItemBox(item: item)
        }
        guard !titleItems.isEmpty else { return }
        Task { [onTitle] in
            for itemBox in titleItems.reversed() {
                guard let rawValue = try? await itemBox.item.load(.stringValue) else { continue }
                let title = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty else { continue }
                onTitle(title)
                return
            }
        }
    }
}

/// 轮询任务自己持有的读取进度：匀速档的游标与「省电」档上次分析到的位置。
private struct TVSpectrumPlayoutState {
    var cursor = SpectrumPlayoutCursor()
    var analyzedWritten: Int64 = 0
}

/// 音频回调只把第一个声道整批写进采样环；FFT 始终在后台轮询任务执行。
private final class TVRealtimeSpectrumPipeline: @unchecked Sendable {
    let windowSize: Int

    private let ring = SpectrumSampleRing()
    private var analysisSamples: [Float]
    private var analysisLock = os_unfair_lock_s()
    private var formatLock = os_unfair_lock_s()
    private var acceptsFloat32 = false
    private var sampleStride = 1
    private var sampleRate: Double = 0
    private let analyzer: TVSpectrumFFTAnalyzer

    init(windowSize: Int) {
        self.windowSize = windowSize
        self.analysisSamples = Array(repeating: 0, count: windowSize)
        self.analyzer = TVSpectrumFFTAnalyzer(
            log2n: Int(log2(Double(windowSize))),
            bandCount: TVSpectrumConfiguration.bandCount
        )
    }

    func configure(format: AudioStreamBasicDescription) {
        os_unfair_lock_lock(&formatLock)
        acceptsFloat32 = format.mFormatID == kAudioFormatLinearPCM
            && (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
            && format.mBitsPerChannel == 32
        sampleStride = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
            ? 1
            : max(Int(format.mChannelsPerFrame), 1)
        sampleRate = format.mSampleRate
        os_unfair_lock_unlock(&formatLock)
    }

    /// 混音器 tap 不经过 `configure`，安装时单独告知采样率。
    func setSampleRate(_ value: Double) {
        os_unfair_lock_lock(&formatLock)
        sampleRate = value
        os_unfair_lock_unlock(&formatLock)
    }

    func fill(from buffer: AVAudioPCMBuffer) {
        guard let channel = buffer.floatChannelData else { return }
        ring.write(channel[0], frameCount: Int(buffer.frameLength))
    }

    func fill(from buffers: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        os_unfair_lock_lock(&formatLock)
        let supported = acceptsFloat32
        let stride = sampleStride
        os_unfair_lock_unlock(&formatLock)
        guard supported, frameCount > 0 else { return }

        let list = UnsafeMutableAudioBufferListPointer(buffers)
        guard let first = list.first, let data = first.mData else { return }
        let availableFrames = Int(first.mDataByteSize) / MemoryLayout<Float>.size / max(stride, 1)
        let frames = min(frameCount, availableFrames)
        guard frames > 0 else { return }
        ring.write(data.assumingMemoryBound(to: Float.self), frameCount: frames, stride: stride)
    }

    /// 按发布节奏取一窗分析；位置没往前走时返回 nil，界面沿用上一帧。
    func analyze(
        pacing: SpectrumPublishPacing,
        playout: inout TVSpectrumPlayoutState,
        bandCount: Int
    ) -> [Float]? {
        os_unfair_lock_lock(&analysisLock)
        defer { os_unfair_lock_unlock(&analysisLock) }
        os_unfair_lock_lock(&formatLock)
        let rate = sampleRate
        os_unfair_lock_unlock(&formatLock)
        let state = ring.state()
        let windowEnd: Int64
        var elapsed: TimeInterval?
        switch pacing {
        case .onArrival:
            guard state.written > 0, state.written != playout.analyzedWritten else { return nil }
            playout.analyzedWritten = state.written
            windowEnd = state.written
        case .paced:
            guard let step = playout.cursor.advance(
                state: state,
                nowUptime: DispatchTime.now().uptimeNanoseconds,
                sampleRate: rate
            ) else { return nil }
            windowEnd = step.end
            if step.advancedFrames > 0 {
                elapsed = Double(step.advancedFrames) / rate
            }
        }
        analysisSamples.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            ring.copyWindow(endingAt: windowEnd, count: windowSize, into: base)
        }
        return analyzer.bandLevels(samples: analysisSamples, bandCount: bandCount, elapsed: elapsed)
    }

    func reset() {
        ring.reset()
        os_unfair_lock_lock(&formatLock)
        acceptsFloat32 = false
        sampleStride = 1
        sampleRate = 0
        os_unfair_lock_unlock(&formatLock)
    }
}

private enum TVMixerSpectrumTap {
    static func install(
        on node: AVAudioMixerNode,
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat,
        pipeline: TVRealtimeSpectrumPipeline
    ) -> Bool {
        var error: NSError?
        return PrimuseInstallNodeTap(node, 0, bufferSize, format, { buffer, _ in
            pipeline.fill(from: buffer)
        }, &error)
    }
}

/// What one AVPlayer tap feeds: the spectrum pipeline always reads, the
/// karaoke renderer may rewrite the audio first. The tap owns it: retained
/// at creation, released in the tap's `finalize`.
private final class TVAudioTapContext: @unchecked Sendable {
    let pipeline: TVRealtimeSpectrumPipeline
    let karaoke: TVKaraokeTapRenderer
    let replayGain: TVReplayGainRenderer

    init(pipeline: TVRealtimeSpectrumPipeline, karaoke: TVKaraokeTapRenderer, replayGain: TVReplayGainRenderer) {
        self.pipeline = pipeline
        self.karaoke = karaoke
        self.replayGain = replayGain
    }
}

private enum TVAudioProcessingTapFactory {
    static func make(context: TVAudioTapContext) -> MTAudioProcessingTap? {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passRetained(context).toOpaque(),
            init: { _, clientInfo, storageOut in
                storageOut.pointee = clientInfo
            },
            finalize: { tap in
                Unmanaged<TVAudioTapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, maxFrames, processingFormat in
                let context = Unmanaged<TVAudioTapContext>
                    .fromOpaque(MTAudioProcessingTapGetStorage(tap))
                    .takeUnretainedValue()
                context.pipeline.configure(format: processingFormat.pointee)
                context.replayGain.configure(processingFormat.pointee)
                context.karaoke.configure(format: processingFormat.pointee, maxFrames: Int(maxFrames))
            },
            unprepare: { tap in
                Unmanaged<TVAudioTapContext>
                    .fromOpaque(MTAudioProcessingTapGetStorage(tap))
                    .takeUnretainedValue()
                    .karaoke.unprepare()
            },
            process: { tap, frameCount, _, bufferList, frameCountOut, flagsOut in
                var timeRange = CMTimeRange()
                let status = MTAudioProcessingTapGetSourceAudio(
                    tap,
                    frameCount,
                    bufferList,
                    flagsOut,
                    &timeRange,
                    frameCountOut
                )
                guard status == noErr, frameCountOut.pointee > 0 else { return }
                let context = Unmanaged<TVAudioTapContext>
                    .fromOpaque(MTAudioProcessingTapGetStorage(tap))
                    .takeUnretainedValue()
                let start = timeRange.start
                context.replayGain.process(bufferList, frames: Int(frameCountOut.pointee))
                context.karaoke.process(
                    bufferList: bufferList,
                    frameCount: Int(frameCountOut.pointee),
                    startOfStream: flagsOut.pointee & kMTAudioProcessingTapFlag_StartOfStream != 0,
                    sourceTime: start.isValid && start.isNumeric ? start.seconds : nil
                )
                context.pipeline.fill(from: bufferList, frameCount: frameCountOut.pointee)
            }
        )
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault,
            &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects,
            &tap
        )
        guard status == noErr, let tap else {
            // No tap means no finalize: balance the retain here.
            Unmanaged<TVAudioTapContext>.fromOpaque(callbacks.clientInfo!).release()
            return nil
        }
        return tap
    }
}

private final class TVSpectrumFFTAnalyzer: @unchecked Sendable {
    private let n: Int
    private var window: [Float]
    private let fft: vDSP.FFT<DSPSplitComplex>?
    private var windowed: [Float]
    private var real: [Float]
    private var imaginary: [Float]
    private var magnitudes: [Float]
    private var roots: [Float]
    private var bands: [Float]
    private var spectrallySmoothed: [Float]
    private var temporallySmoothed: [Float]

    init(log2n: Int, bandCount: Int) {
        n = 1 << log2n
        var window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        self.window = window
        fft = vDSP.FFT(
            log2n: vDSP_Length(log2n),
            radix: .radix2,
            ofType: DSPSplitComplex.self
        )
        windowed = Array(repeating: 0, count: n)
        real = Array(repeating: 0, count: n / 2)
        imaginary = Array(repeating: 0, count: n / 2)
        magnitudes = Array(repeating: 0, count: n / 2)
        roots = Array(repeating: 0, count: n / 2)
        bands = Array(repeating: 0, count: bandCount)
        spectrallySmoothed = Array(repeating: 0, count: bandCount)
        temporallySmoothed = Array(repeating: 0, count: bandCount)
    }

    func bandLevels(samples: [Float], bandCount: Int, elapsed: TimeInterval? = nil) -> [Float] {
        guard samples.count >= n, let fft, bandCount > 0 else {
            return Array(repeating: 0, count: max(bandCount, 0))
        }
        if bands.count != bandCount {
            bands = Array(repeating: 0, count: bandCount)
            spectrallySmoothed = Array(repeating: 0, count: bandCount)
            temporallySmoothed = Array(repeating: 0, count: bandCount)
        }

        vDSP_vmul(samples, 1, window, 1, &windowed, 1, vDSP_Length(n))

        windowed.withUnsafeBytes { bytes in
            guard let source = bytes.bindMemory(to: DSPComplex.self).baseAddress else { return }
            real.withUnsafeMutableBufferPointer { realBuffer in
                imaginary.withUnsafeMutableBufferPointer { imaginaryBuffer in
                    var split = DSPSplitComplex(realp: realBuffer.baseAddress!, imagp: imaginaryBuffer.baseAddress!)
                    vDSP_ctoz(source, 2, &split, 1, vDSP_Length(n / 2))
                }
            }
        }
        real.withUnsafeMutableBufferPointer { realBuffer in
            imaginary.withUnsafeMutableBufferPointer { imaginaryBuffer in
                var split = DSPSplitComplex(realp: realBuffer.baseAddress!, imagp: imaginaryBuffer.baseAddress!)
                fft.forward(input: split, output: &split)
                vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(n / 2))
            }
        }
        var rootCount = Int32(n / 2)
        vvsqrtf(&roots, magnitudes, &rootCount)
        var fftScale = Float(2) / Float(n)
        roots.withUnsafeMutableBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            vDSP_vsmul(baseAddress, 1, &fftScale, baseAddress, 1, vDSP_Length(n / 2))
        }

        let binCount = n / 2
        let minimumBin = 2
        let logarithmicMinimum = log(Float(minimumBin))
        let logarithmicMaximum = log(Float(binCount - 1))
        let step = (logarithmicMaximum - logarithmicMinimum) / Float(bandCount)

        for band in 0..<bandCount {
            let lower = Int(exp(logarithmicMinimum + Float(band) * step))
            let upper = min(
                max(lower + 1, Int(exp(logarithmicMinimum + Float(band + 1) * step))),
                binCount
            )
            var sum: Float = 0
            for index in lower..<upper { sum += roots[index] }
            let average = sum / Float(max(1, upper - lower))
            let decibels = 20 * log10f(max(1e-7, average))
            let normalized = min(max((decibels + 72) / 64, 0), 1)
            bands[band] = normalized < 0.035 ? 0 : powf(normalized, 0.72)
        }

        if bandCount > 2 {
            spectrallySmoothed[0] = bands[0]
            spectrallySmoothed[bandCount - 1] = bands[bandCount - 1]
            for index in 1..<(bandCount - 1) {
                spectrallySmoothed[index] = bands[index - 1] * 0.18
                    + bands[index] * 0.64
                    + bands[index + 1] * 0.18
            }
        } else {
            for index in 0..<bandCount { spectrallySmoothed[index] = bands[index] }
        }

        let reference = TVSpectrumConfiguration.smoothingReferenceInterval
        let attack = SpectrumTemporalSmoothing.blend(base: 0.72, elapsed: elapsed, reference: reference)
        let decay = SpectrumTemporalSmoothing.blend(base: 0.18, elapsed: elapsed, reference: reference)
        for index in 0..<bandCount {
            let old = temporallySmoothed[index]
            let target = spectrallySmoothed[index]
            let blend: Float = target >= old ? attack : decay
            temporallySmoothed[index] = old + (target - old) * blend
        }

        // Force one tiny 32-float output copy. Every FFT work buffer above is
        // retained and reused; the audio callback never participates in COW.
        return temporallySmoothed.withUnsafeBufferPointer { Array($0) }
    }
}
/// How a network failure reads on the TV, shared by the engine and the
/// playback coordinator so both say the same thing.
enum TVRemoteFailureText {
    static func message(for failure: RemoteReadFailure) -> String {
        switch failure {
        case .noConnection: PMString("ext.tv.playback.noConnection")
        case .tooSlow: PMString("ext.tv.playback.tooSlow")
        }
    }

    /// A transport error that means the source could not be reached: no
    /// network, a dropped or refused connection, or a request that never got
    /// an answer. Looks through AVFoundation's wrapping to the URL error.
    static func failure(for error: Error?) -> RemoteReadFailure? {
        guard let error else { return nil }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost,
                 NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost,
                 NSURLErrorDNSLookupFailed, NSURLErrorDataNotAllowed,
                 NSURLErrorTimedOut, NSURLErrorInternationalRoamingOff:
                return .noConnection
            default:
                break
            }
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return failure(for: underlying)
        }
        return nil
    }
}

/// Feeds `NetworkPathState` on the TV, so waits on remote audio can tell
/// that the device has no network at all.
enum TVNetworkPathRecorder {
    nonisolated(unsafe) private static var monitor: NWPathMonitor?
    private static let lock = NSLock()

    static func start() {
        lock.lock()
        defer { lock.unlock() }
        guard monitor == nil else { return }
        let pathMonitor = NWPathMonitor()
        pathMonitor.pathUpdateHandler = { path in
            NetworkPathState.record(unsatisfied: path.status == .unsatisfied)
        }
        pathMonitor.start(queue: DispatchQueue(label: "com.welape.primuse.tv.network-path"))
        monitor = pathMonitor
    }
}
#endif
