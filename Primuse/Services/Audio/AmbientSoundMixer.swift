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

/// 环境音混音:同时循环放几段本机上的环境音,每段单独调音量,可以一起暂停、接着放或全部停掉。
///
/// - 只放本机上直接打得开的整段文件(见 `AmbientSoundMixerLocalFiles`),不下载、不放远程媒体;
///   找不到的段记进 `lastUnavailableSongID`,主播放器的队列不动。
/// - 和主播放器互斥:混音开始出声时先暂停主播放器;主播放器重新出声时混音暂停。
/// - 音频会话归 App 的 `AudioSessionManager` 管:这里只请它激活,不改类别、不停用会话。
/// - 中断开始时暂停;中断结束时只有系统建议恢复、而且中断前确实在放才接着放。
/// - `close()` 之后停掉并释放所有播放器,注销通知,之后的操作都不再生效。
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
    @ObservationIgnored private(set) var isClosed = false

    @ObservationIgnored private var voices: [String: any AmbientSoundMixerVoice] = [:]
    @ObservationIgnored private weak var primary: (any AmbientSoundMixerPrimaryPlayback)?
    @ObservationIgnored private let resolveLocalFile: @MainActor (Song) async -> URL?
    @ObservationIgnored private let makeVoice: @MainActor (URL) throws -> any AmbientSoundMixerVoice
    @ObservationIgnored private let activateSession: @MainActor () -> Bool
    @ObservationIgnored private let observers = AmbientSoundMixerObservers()
    @ObservationIgnored private var isInterrupted = false
    @ObservationIgnored private var resumesAfterInterruption = false

    init(
        primary: (any AmbientSoundMixerPrimaryPlayback)?,
        resolveLocalFile: @escaping @MainActor (Song) async -> URL?,
        makeVoice: @escaping @MainActor (URL) throws -> any AmbientSoundMixerVoice,
        activateSession: @escaping @MainActor () -> Bool
    ) {
        self.primary = primary
        self.resolveLocalFile = resolveLocalFile
        self.makeVoice = makeVoice
        self.activateSession = activateSession
        observeSystemInterruptions()
        observePrimaryPlayback()
    }
}

extension AmbientSoundMixer {
    /// 一次最多混几路。每路是一个边读边解的文件播放器,再多既听不出层次,也白占解码和内存。
    nonisolated static let maximumChannels = 5
    /// 新加的一路先放到这个音量,叠上几路也不会一下子太响。
    nonisolated static let defaultVolume: Float = 0.6

    /// App 里用的混音器:文件来自 `AmbientSoundMixerLocalFiles`,会话请 `AudioSessionManager` 激活。
    static func live(sourceManager: SourceManager, player: AudioPlayerService) -> AmbientSoundMixer {
        AmbientSoundMixer(
            primary: player,
            resolveLocalFile: { song in
                await AmbientSoundMixerLocalFiles.url(for: song, sourceManager: sourceManager)
            },
            makeVoice: { url in try AmbientSoundFileVoice(url: url) },
            activateSession: { AudioSessionManager.shared.activatePlaybackSession() }
        )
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
        voice.volume = Self.defaultVolume
        voices[song.id] = voice
        channels.append(AmbientSoundMixerChannel(songID: song.id, title: song.title, volume: Self.defaultVolume))
        // 中断期间加的先不出声,等中断结束或用户点播放。
        guard !isInterrupted else { return }
        startPlayback()
    }

    /// 移出一路(找文件中的也取消)。最后一路移走后混音就停了。
    func remove(_ songID: String) {
        pendingRequests[songID] = nil
        voices.removeValue(forKey: songID)?.stop()
        channels.removeAll { $0.songID == songID }
        if channels.isEmpty {
            isPlaying = false
            resumesAfterInterruption = false
        }
    }

    /// 单独调一路的音量(0…1),不影响别的几路。
    func setVolume(_ volume: Float, for songID: String) {
        guard volume.isFinite, let index = channels.firstIndex(where: { $0.songID == songID }) else { return }
        let clamped = min(max(volume, 0), 1)
        channels[index].volume = clamped
        voices[songID]?.volume = clamped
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

    /// 全部停掉、清空,页面还开着可以重新挑。
    func stop() {
        pendingRequests.removeAll()
        let stopped = voices
        voices.removeAll()
        for voice in stopped.values { voice.stop() }
        channels.removeAll()
        isPlaying = false
        resumesAfterInterruption = false
    }

    /// 关掉混音页时:停掉并释放所有播放器,注销通知。之后的调用都不再生效。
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
            // 系统的「建议恢复」只是允许,还得是中断前在放、主播放器没有接着出声。
            guard shouldResume, resumes, primary?.isPlaying != true else { return }
            startPlayback()
        }
    }

    /// 主播放器重新出声:混音停下(也不再在中断结束后自己接着放)。
    func primaryPlaybackDidChange() {
        guard !isClosed, primary?.isPlaying == true, isPlaying || resumesAfterInterruption else { return }
        pause()
    }

    @discardableResult
    private func startPlayback() -> Bool {
        guard !isClosed, !channels.isEmpty else { return false }
        if !isPlaying {
            guard activateSession() else { return false }
        }
        if let primary, primary.isPlaying || primary.isLoading {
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
#endif
