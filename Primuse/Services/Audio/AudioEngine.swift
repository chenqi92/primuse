import AudioToolbox
import AVFoundation
import CoreMotion
import Foundation
import PrimuseKit

/// Which of the two player nodes a scheduling call addresses.
enum PlayerNodeRole: Sendable {
    case primary
    case crossfade
}

final class PlayerNodeRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var primaryNode: AVAudioPlayerNode?
    private var crossfadeNode: AVAudioPlayerNode?
    private var sampleBufferBackend: AirPlaySampleBufferBackend?
    private var primaryTimeline = PlaybackTimelineTracker()
    private var crossfadeTimeline = PlaybackTimelineTracker()
    private var primarySilence = TrailingSilenceTracker()
    private var crossfadeSilence = TrailingSilenceTracker()
    private var primarySmartSpeed = SmartSpeedTimeline()
    private var crossfadeSmartSpeed = SmartSpeedTimeline()
    private let smartSpeedAnnotations = NSMapTable<AVAudioPCMBuffer, SmartSpeedCutsBox>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .strongMemory
    )

    func attach(_ node: AVAudioPlayerNode?, to role: PlayerNodeRole) {
        lock.lock()
        switch role {
        case .primary: primaryNode = node
        case .crossfade: crossfadeNode = node
        }
        lock.unlock()
    }

    func attachSampleBufferBackend(_ backend: AirPlaySampleBufferBackend?) {
        lock.lock()
        sampleBufferBackend = backend
        lock.unlock()
    }

    func node(for role: PlayerNodeRole) -> AVAudioPlayerNode? {
        lock.lock()
        defer { lock.unlock() }
        return role == .primary ? primaryNode : crossfadeNode
    }

    /// Rotates both nodes and both timelines together after a crossfade, so the
    /// incoming node keeps the frame cursor it accumulated while fading in.
    func swapRoles() {
        lock.lock()
        swap(&primaryNode, &crossfadeNode)
        swap(&primaryTimeline, &crossfadeTimeline)
        swap(&primarySilence, &crossfadeSilence)
        swap(&primarySmartSpeed, &crossfadeSmartSpeed)
        lock.unlock()
    }

    func resetTimeline(for role: PlayerNodeRole) {
        lock.lock()
        switch role {
        case .primary:
            primaryTimeline.reset()
            primarySilence.reset()
            primarySmartSpeed.reset()
        case .crossfade:
            crossfadeTimeline.reset()
            crossfadeSilence.reset()
            crossfadeSmartSpeed.reset()
        }
        lock.unlock()
    }

    /// 智能速度的流在交出缓冲之前登记它带的接缝;排进节点时换算成节点时间线上的帧号。
    func annotateSmartSpeedCuts(_ cuts: [SmartSpeedCut], for buffer: AVAudioPCMBuffer) {
        guard !cuts.isEmpty else { return }
        let box = SmartSpeedCutsBox(cuts)
        lock.lock()
        smartSpeedAnnotations.setObject(box, forKey: buffer)
        lock.unlock()
    }

    /// `role` 节点上 `start ... end`(节点帧号,两头都含)之间智能速度拿掉的帧数。
    /// 顺手丢掉 `start` 之前的接缝:它们属于已经播过去的歌。
    func smartSpeedRemovedFrames(on role: PlayerNodeRole, from start: Int64, through end: Int64) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        switch role {
        case .primary:
            guard !primarySmartSpeed.isEmpty else { return 0 }
            if primarySmartSpeed.count > Self.smartSpeedTimelineCompactionCount {
                primarySmartSpeed.discard(before: start)
            }
            return primarySmartSpeed.removedFrames(from: start, through: end)
        case .crossfade:
            guard !crossfadeSmartSpeed.isEmpty else { return 0 }
            if crossfadeSmartSpeed.count > Self.smartSpeedTimelineCompactionCount {
                crossfadeSmartSpeed.discard(before: start)
            }
            return crossfadeSmartSpeed.removedFrames(from: start, through: end)
        }
    }

    private static let smartSpeedTimelineCompactionCount = 4_096

    @discardableResult
    func schedule(
        _ buffer: AVAudioPCMBuffer,
        on role: PlayerNodeRole
    ) -> PlaybackTimelineTracker.BoundaryToken? {
        let audibleEnd = Self.audibleEnd(of: buffer)
        lock.lock()
        defer { lock.unlock() }
        if role == .primary, let backend = sampleBufferBackend {
            let startFrame = primaryTimeline.scheduledFrameCursor
            let token = record(frames: Int64(buffer.frameLength), audibleEnd: audibleEnd, smartSpeedOf: buffer, on: .primary)
            backend.enqueue(buffer: buffer, startFrame: startFrame, endFrame: primaryTimeline.scheduledFrameCursor, completionHandler: nil)
            return token
        }
        guard let node = role == .primary ? primaryNode : crossfadeNode else { return nil }
        node.scheduleBuffer(buffer)
        return record(frames: Int64(buffer.frameLength), audibleEnd: audibleEnd, smartSpeedOf: buffer, on: role)
    }

    @discardableResult
    func schedule(
        _ buffer: AVAudioPCMBuffer,
        on role: PlayerNodeRole,
        completionCallbackType: AVAudioPlayerNodeCompletionCallbackType,
        completionHandler: @escaping @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void
    ) -> PlaybackTimelineTracker.BoundaryToken? {
        let audibleEnd = Self.audibleEnd(of: buffer)
        lock.lock()
        defer { lock.unlock() }
        if role == .primary, let backend = sampleBufferBackend {
            let startFrame = primaryTimeline.scheduledFrameCursor
            let token = record(frames: Int64(buffer.frameLength), audibleEnd: audibleEnd, smartSpeedOf: buffer, on: .primary)
            backend.enqueue(
                buffer: buffer,
                startFrame: startFrame,
                endFrame: primaryTimeline.scheduledFrameCursor,
                completionHandler: completionHandler
            )
            return token
        }
        guard let node = role == .primary ? primaryNode : crossfadeNode else { return nil }
        node.scheduleBuffer(buffer, completionCallbackType: completionCallbackType, completionHandler: completionHandler)
        return record(frames: Int64(buffer.frameLength), audibleEnd: audibleEnd, smartSpeedOf: buffer, on: role)
    }

    @discardableResult
    func commitBoundary(
        _ token: PlaybackTimelineTracker.BoundaryToken,
        on role: PlayerNodeRole
    ) -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        switch role {
        case .primary: return primaryTimeline.commitBoundary(token)
        case .crossfade: return crossfadeTimeline.commitBoundary(token)
        }
    }

    /// The silent frames that close what is scheduled on `role`, and the
    /// timeline frame they end at.
    func trailingSilence(on role: PlayerNodeRole) -> (endFrame: Int64, silentFrames: Int64) {
        lock.lock()
        defer { lock.unlock() }
        switch role {
        case .primary: return (primaryTimeline.scheduledFrameCursor, primarySilence.silentFrames)
        case .crossfade: return (crossfadeTimeline.scheduledFrameCursor, crossfadeSilence.silentFrames)
        }
    }

    func isLive(_ token: PlaybackTimelineTracker.BoundaryToken, on role: PlayerNodeRole) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return role == .primary ? primaryTimeline.isLive(token) : crossfadeTimeline.isLive(token)
    }

    /// Caller must already hold `lock`.
    private func record(
        frames: Int64,
        audibleEnd: Int64?,
        smartSpeedOf buffer: AVAudioPCMBuffer,
        on role: PlayerNodeRole
    ) -> PlaybackTimelineTracker.BoundaryToken? {
        // 音乐和没开智能速度时表是空的,不查。
        let cuts: [SmartSpeedCut]?
        if smartSpeedAnnotations.count > 0, let box = smartSpeedAnnotations.object(forKey: buffer) {
            smartSpeedAnnotations.removeObject(forKey: buffer)
            cuts = box.cuts
        } else {
            cuts = nil
        }
        switch role {
        case .primary:
            let start = primaryTimeline.scheduledFrameCursor
            let token = primaryTimeline.recordScheduledFrames(frames)
            if token != nil {
                primarySilence.record(frameCount: frames, audibleEnd: audibleEnd)
                for cut in cuts ?? [] {
                    primarySmartSpeed.record(cutAt: start + Int64(cut.frameOffset), removedFrames: Int64(cut.removedFrames))
                }
            }
            return token
        case .crossfade:
            let start = crossfadeTimeline.scheduledFrameCursor
            let token = crossfadeTimeline.recordScheduledFrames(frames)
            if token != nil {
                crossfadeSilence.record(frameCount: frames, audibleEnd: audibleEnd)
                for cut in cuts ?? [] {
                    crossfadeSmartSpeed.record(cutAt: start + Int64(cut.frameOffset), removedFrames: Int64(cut.removedFrames))
                }
            }
            return token
        }
    }

    /// About -60 dBFS: quieter samples count as the closing silence a
    /// sample-rate switch may start in.
    private static let silenceThreshold: Float = 0.001

    /// The frame just past the buffer's last sample above the silence
    /// threshold, or nil when the whole buffer is silent. A format it cannot
    /// read counts as audible to the end, so nothing is ever cut on a guess.
    private static func audibleEnd(of buffer: AVAudioPCMBuffer) -> Int64? {
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frameCount > 0, channelCount > 0 else { return Int64(frameCount) }
        let interleaved = buffer.format.isInterleaved

        func scan<T>(_ channels: UnsafePointer<UnsafeMutablePointer<T>>, isAudible: (T) -> Bool) -> Int64? {
            var frame = frameCount - 1
            while frame >= 0 {
                for channel in 0..<channelCount {
                    let sample = interleaved
                        ? channels[0][frame * channelCount + channel]
                        : channels[channel][frame]
                    if isAudible(sample) { return Int64(frame + 1) }
                }
                frame -= 1
            }
            return nil
        }

        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            guard let data = buffer.floatChannelData else { return Int64(frameCount) }
            return scan(data) { abs($0) > silenceThreshold }
        case .pcmFormatInt16:
            guard let data = buffer.int16ChannelData else { return Int64(frameCount) }
            let threshold = Int32(silenceThreshold * Float(Int16.max))
            return scan(data) { abs(Int32($0)) > threshold }
        case .pcmFormatInt32:
            guard let data = buffer.int32ChannelData else { return Int64(frameCount) }
            let threshold = Int64(silenceThreshold * Float(Int32.max))
            return scan(data) { abs(Int64($0)) > threshold }
        default:
            return Int64(frameCount)
        }
    }
}

/// `NSMapTable` 的值要是对象。
final class SmartSpeedCutsBox: Sendable {
    let cuts: [SmartSpeedCut]
    init(_ cuts: [SmartSpeedCut]) { self.cuts = cuts }
}

/// 输出图引擎的编号，配置变化通知靠它认出是哪张图发的。编号只增不复用：
/// 旧图释放后新图分到同一个地址，也不会被当成旧图。
struct AudioEngineGraphToken: Equatable, Sendable {
    fileprivate let generation: UInt64
}

/// `AVAudioEngineConfigurationChange` 在 Core Audio 自己的线程上发出。换输出设备、
/// 改采样率时，旧引擎可能正释放到一半，这时取到的强引用并不能让它多活；回调要是把
/// 引擎带进 Task、过后再释放，释放的就是已经销毁的对象（1.11.3(99) Mac 闪退）。
/// 所以回调只在发出线程上当场把引擎换成编号，之后只传编号。
final class AudioEngineGraphRegistry: @unchecked Sendable {
    static let shared = AudioEngineGraphRegistry()

    private let lock = NSLock()
    private var nextGeneration: UInt64 = 1
    private var liveGraphs: [ObjectIdentifier: UInt64] = [:]

    func register(_ engine: AVAudioEngine) -> AudioEngineGraphToken {
        lock.lock()
        defer { lock.unlock() }
        let generation = nextGeneration
        nextGeneration += 1
        liveGraphs[ObjectIdentifier(engine)] = generation
        return AudioEngineGraphToken(generation: generation)
    }

    func unregister(_ engine: AVAudioEngine) {
        lock.lock()
        defer { lock.unlock() }
        liveGraphs.removeValue(forKey: ObjectIdentifier(engine))
    }

    /// 只在通知回调里同步调用：不留 `object` 的引用，也不把它交给别的线程。
    func token(forNotificationObject object: Any?) -> AudioEngineGraphToken? {
        guard let object else { return nil }
        let identifier = ObjectIdentifier(object as AnyObject)
        lock.lock()
        defer { lock.unlock() }
        return liveGraphs[identifier].map(AudioEngineGraphToken.init(generation:))
    }
}

@MainActor
@Observable
final class AudioEngine {
    private let volumeDefaults: UserDefaults
    private var requestedVolume: Float = 1
    #if os(iOS)
    /// iPhone / iPad 的「应用内音量」(#463)此刻是否生效:设置打开、且是音效输出(高保真直通图里
    /// 没有混音器,加不了增益)。由 `AudioPlayerService` 按设置写入。
    private(set) var applicationVolumeEnabled = false
    #endif
    /// 直通图这一刻搬的是不是 DoP/DSD 码流。DSD 的样本里装的是 1bit 码流，
    /// 乘任何系数都会变成噪声，所以这种图不能加增益。
    private(set) var usesDSDCarrier = false
    /// 高保真直通 PCM 图是否接入 64-bit EQ / ReplayGain 处理器。
    private(set) var directProcessorRequested = false
    /// 高保真直通 PCM 请求了 64-bit 处理器，但输出格式不受支持（如超过 8 声道或非交错 Float32 以外的格式）而退回纯直通。
    private(set) var directProcessorFormatUnsupported = false
    #if os(iOS)
    /// Rates the current route has refused. iOS treats a preferred rate as a
    /// wish, so the plan for a gapless boundary asks the route's history
    /// rather than assuming a switch that would only end in a restart.
    @ObservationIgnored private var refusedPreferredSampleRates: (routeKey: String, rates: Set<Int>) = ("", [])
    #endif
    #if os(macOS)
    @ObservationIgnored private let outputDefaults: UserDefaults
    private(set) var followsSystemOutput: Bool
    private(set) var selectedOutputDeviceUID: String?
    @ObservationIgnored private let outputDeviceManager = AudioOutputDeviceManager()

    /// 直通图上一次写应用级输出音量是否成功。
    private(set) var directOutputVolumeIsSupported = false
    private let hardwareSampleRateNegotiator = HardwareSampleRateNegotiator()
    /// 设置里的「独占输出设备」。打开后由下一次配图去拿设备。
    var exclusiveOutputRequested = false {
        didSet {
            guard oldValue, !exclusiveOutputRequested else { return }
            releaseExclusiveOutput(restoringFormats: true)
        }
    }
    /// 独占的结果，给设置页、播放页和输出设备面板显示。
    private(set) var exclusiveOutputStatus: ExclusiveOutputStatus = .inactive
    private let exclusiveOutputController = ExclusiveOutputDeviceController()
    private var exclusiveOutputIdleReleaseTask: Task<Void, Never>?
    /// 跟随系统输出时，这一轮独占认定的设备。设备被独占后系统会把默认输出挪到
    /// 别的设备上，「系统默认」不能再当目标；图也要钉在这台设备上，不然会跟着跑。
    private var exclusiveSessionDeviceID: AudioDeviceID?
    private var systemDefaultOutputListener: AudioObjectPropertyListenerBlock?
    /// 暂停、停下或换歌后多久放掉独占：换歌通常在这之内就重新出声，不必来回拿放。
    private static let exclusiveOutputIdleReleaseDelay: Duration = .seconds(2)
    #endif
    var engine: AVAudioEngine? {
        didSet {
            guard engine !== oldValue else { return }
            if let oldValue { AudioEngineGraphRegistry.shared.unregister(oldValue) }
            engineGraphToken = engine.map { AudioEngineGraphRegistry.shared.register($0) }
        }
    }
    /// 当前图在 `AudioEngineGraphRegistry` 里的编号。
    @ObservationIgnored private var engineGraphToken: AudioEngineGraphToken?
    var playerNode: AVAudioPlayerNode?
    private var crossfadePlayerNode: AVAudioPlayerNode?
    private var playerMixer: AVAudioMixerNode?  // Mixes the spatial output before EQ
    private var environmentNode: AVAudioEnvironmentNode?
    private(set) var eqNode: AVAudioUnitEffect?
    private(set) var compressorNode: AVAudioUnitEffect?
    private(set) var reverbNode: AVAudioUnitReverb?
    /// 混响并联在压缩器后面:干声、混响(固定 100% 湿)各走一个混音节点,再汇进
    /// `reverbOutputMixer`。干湿比和混响的余量都落在这三个节点的音量上,改动平滑过渡;
    /// 混响自己的 wetDryMix 一改就是硬切,会咔哒。
    private var reverbDryMixer: AVAudioMixerNode?
    private var reverbWetMixer: AVAudioMixerNode?
    private var reverbOutputMixer: AVAudioMixerNode?
    var timePitchProcessor: PlaybackTimePitchProcessor?
    /// 变速变调单元与音乐触感的取样混音器只在用户打开对应功能后才串进效果图(下次建图时生效,
    /// 播放服务按设置写这两个开关);没打开的人,效果图和以前逐样本相同。
    var varispeedNode: AVAudioUnitVarispeed?
    var varispeedEnabled = false
    @ObservationIgnored var graphIncludesVarispeedUnit = false
    #if os(iOS)
    var hapticsTapMixer: AVAudioMixerNode?
    @ObservationIgnored var graphIncludesHapticsTap = false
    #endif
    @ObservationIgnored var onMusicHapticsLifecycleEvent: (@MainActor (AudioEngineHapticsEvent) -> Void)?
    var playbackRate: Float = 1
    var playbackIsSpokenWord = false
    /// 卡拉OK人声消除, 夹在播放混音器和 EQ 之间, 淡入淡出/无缝衔接的两路
    /// 已经混成一路再处理。关闭时渲染里直接透传, 没有延迟。
    var karaokeVocalNode: AVAudioUnitEffect?
    /// 跨图重建保留的卡拉OK开关与回读状态, 渲染线程只读它。
    nonisolated let karaokeControl = KaraokeRenderControl()
    /// 卡拉OK升降调(音分)。只在卡拉OK开着时非零, 图重建后要重新套上。
    var karaokePitchCents: Float = 0
    /// 播放速度旁的整体升降调(音分, #332)。和卡拉OK的分开存: 舞台每拍都写它那份、关页写 0,
    /// 节点上写的是两者之和(`PlaybackPitchPolicy.combinedCents`), 谁也不覆盖谁。
    var userPitchCents: Float = 0

    private(set) var isPlaying = false {
        didSet {
            if isPlaying != oldValue, spatialHeadTrackingEnabled { updateSpatialHeadTracking() }
            if isPlaying != oldValue { notifyMusicHapticsLifecycle(isPlaying ? .started : .paused) }
        }
    }
    private(set) var outputFormat: AVAudioFormat?
    private(set) var observedOutputSampleRate: Double = 0
    private(set) var observedOutputRateIsSystemManaged = false
    @ObservationIgnored var sampleBufferBackend: AirPlaySampleBufferBackend?
    private(set) var usesAirPlaySampleBufferBackend = false
    @ObservationIgnored var airPlaySampleBufferRequested = false
    @ObservationIgnored var onSampleBufferBackendNeedsRecovery: ((TimeInterval?, String) -> Void)?
    @ObservationIgnored var onSampleBufferBackendFailed: ((Error?) -> Void)?
    #if os(iOS)
    @ObservationIgnored nonisolated(unsafe) private var outputRouteObserver: NSObjectProtocol?
    #endif
    private(set) var spatialAudioEnabled = false
    private(set) var spatialHeadTrackingEnabled = false
    private(set) var outputMode: AudioOutputMode = .effects

    private(set) var isSetUp = false
    private var playbackClockReadsSuspended = true
    /// Owns both player nodes and their scheduled-frame timelines so decode
    /// pumps can schedule without hopping back to the main actor.
    nonisolated let nodeRegistry = PlayerNodeRegistry()
    private var directSourceFormat: AVAudioFormat?
    private var hardwareConfigurationRecoveryState = AudioHardwareConfigurationRecoveryState()
    #if os(macOS)
    /// A pinned route must be applied to AUHAL before graph formats are read.
    private var pendingGraphOutputDeviceID: AudioDeviceID?
    private var configuredHardwareOutput: (deviceID: AudioDeviceID, format: AVAudioFormat, sampleRate: Double)?
    #endif
    // A retained manager owns a request, including the interval before Core Motion reports it active.
    @ObservationIgnored private var headphoneMotionManager: CMHeadphoneMotionManager?
    var transportFadeTask: Task<Void, Never>?
    var transportFadeRestoreVolume: Float?
    /// The primary node's steady-state volume: unity, or the ReplayGain volume
    /// of the song it started playing. Transport fades and crossfade ramps move
    /// the node away from it and come back to it. Gapless successors keep it
    /// and carry their own gain in their samples instead.
    var primaryProgramVolume: Float = 1

    private var engineIdleShutdownTask: Task<Void, Never>?

    /// DLNA 后台保活用 ── 喂一段 -90 dB 的极小振幅 buffer 让 iOS audio
    /// background mode 不挂起进程, NWListener 才能持续接 SSDP / control 请求。
    /// 真歌在播时主路径已经撑住 session, 这两个 nil; 真歌停 + DLNA 后台保活
    /// 开启时挂上去。开关由 DLNARendererService 调度。
    private var keepAlivePlayerNode: AVAudioPlayerNode?
    private var keepAliveBuffer: AVAudioPCMBuffer?
    /// A separate minimal graph keeps DLNA control sockets alive while the
    /// selected playback graph is DSP-free. It never changes or connects a
    /// mixer into the high-fidelity playback engine.
    private var standaloneKeepAliveEngine: AVAudioEngine?

    /// Sample time offset for gapless track transitions.
    /// When gapless transitions happen without stopping the playerNode,
    /// this tracks the cumulative sample offset so currentTime resets to 0.
    var sampleTimeOffset: Int64 = 0
    /// Song time at the primary node's zero point. A song playing a playback
    /// range opens at the range start but keeps its own timeline, so its
    /// clock starts there instead of at 0. A seek encodes its target in
    /// `sampleTimeOffset` and sets this back to 0.
    var timelineOrigin: TimeInterval = 0
    /// The same for the crossfade node's incoming song; becomes the primary
    /// origin when the nodes swap.
    var crossfadeTimelineOrigin: TimeInterval = 0

    @ObservationIgnored private let startGraph: (AVAudioEngine) throws -> Void
    @ObservationIgnored private let makeHeadphoneMotionManager: () -> CMHeadphoneMotionManager?
    @ObservationIgnored private let connectDirectOutput: @MainActor (AVAudioEngine, AVAudioNode, AVAudioFormat) throws -> Void
    @ObservationIgnored var hardwareSupportsDoPCarrierOverride: ((AVAudioFormat) -> Bool)?

    init(
        volumeDefaults: UserDefaults = .standard,
        outputDefaults: UserDefaults = .standard,
        startGraph: @escaping (AVAudioEngine) throws -> Void = { try $0.start() },
        makeHeadphoneMotionManager: @escaping () -> CMHeadphoneMotionManager? = {
            let status = CMHeadphoneMotionManager.authorizationStatus()
            guard status == .authorized || status == .notDetermined else { return nil }
            return CMHeadphoneMotionManager()
        },
        connectDirectOutput: @escaping @MainActor (AVAudioEngine, AVAudioNode, AVAudioFormat) throws -> Void = {
            engine, source, format in
            try AudioEngine.connect(source, to: engine.outputNode, format: format, in: engine)
        }
    ) {
        self.volumeDefaults = volumeDefaults
        self.startGraph = startGraph
        self.makeHeadphoneMotionManager = makeHeadphoneMotionManager
        self.connectDirectOutput = connectDirectOutput
        #if os(macOS)
        self.outputDefaults = outputDefaults
        let savedOutputUID = outputDefaults.string(forKey: Self.outputDeviceUIDKey)
        selectedOutputDeviceUID = savedOutputUID
        // 旧版本只保存了 false，无法据此恢复一台具体设备。
        followsSystemOutput = savedOutputUID == nil
            || (outputDefaults.object(forKey: Self.followsSystemKey) as? Bool ?? true)
        outputDeviceManager.onDevicesChanged = { [weak self] in self?.refreshOutputRouting() }
        #endif
        #if !os(iOS)
        let saved = volumeDefaults.object(forKey: Self.volumeKey) as? Float ?? 1
        requestedVolume = saved.isFinite ? min(max(saved, 0), 1) : 1
        #endif
        #if os(iOS)
        // 停着的时候换输出(插拔 DAC、连蓝牙)不会触发引擎的配置变更,只有路由通知。
        // 蓝牙这类输出连上后采样率会再协商一下,过一会儿再读一次。
        outputRouteObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.outputRouteDidChange() }
        }
        #endif
    }

    deinit {
        #if os(iOS)
        if let outputRouteObserver {
            NotificationCenter.default.removeObserver(outputRouteObserver)
        }
        #endif
    }

    /// 上一次读主节点时钟时,这一首到那里为止被智能速度拿掉的文件时长(秒)。跳转、换歌后从 0 算起。
    @ObservationIgnored private(set) var primarySmartSpeedSkippedDuration: TimeInterval = 0

}

extension AudioEngine {
    private static let transportFadeStepCount = 6
    private static let transportFadeStepDuration: Duration = .milliseconds(8)
    /// How long the render graph stays live after a transport pause: long
    /// enough for the effect chain to drain its tail, and for a quick
    /// Play/Pause reversal to reuse the live graph. It must stay short —
    /// iOS derives the Control Center / lock screen play-pause glyph from
    /// whether the app's audio IO is still running, not from the published
    /// playback rate, so a running engine keeps showing Pause after a pause.
    private static let engineIdleShutdownDelay: Duration = .milliseconds(300)

    // MARK: - Output device routing (macOS only)

    #if os(macOS)
    private static func systemDefaultOutputDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id
        )
        return status == noErr && id != AudioDeviceID(kAudioObjectUnknown) ? id : nil
    }

    private static func nominalSampleRate(deviceID: AudioDeviceID) -> Double {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Double = 0
        var size = UInt32(MemoryLayout<Double>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate)
        return status == noErr ? rate : 0
    }

    private static func availableNominalSampleRates(
        deviceID: AudioDeviceID
    ) -> [AudioValueRange]? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyAvailableNominalSampleRates,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            deviceID, &address, 0, nil, &dataSize
        ) == noErr, dataSize >= MemoryLayout<AudioValueRange>.size else {
            return nil
        }
        var ranges = [AudioValueRange](
            repeating: AudioValueRange(mMinimum: 0, mMaximum: 0),
            count: Int(dataSize) / MemoryLayout<AudioValueRange>.size
        )
        let status = ranges.withUnsafeMutableBytes { bytes in
            AudioObjectGetPropertyData(
                deviceID, &address, 0, nil, &dataSize, bytes.baseAddress!
            )
        }
        return status == noErr ? ranges : nil
    }

    private static func deviceIsAlive(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &alive) == noErr
            && alive != 0
    }

    private static func shouldRequestNominalSampleRate(
        _ targetHz: Double,
        deviceID: AudioDeviceID,
        currentRate: Double
    ) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable = DarwinBoolean(false)
        let propertyIsSettable = AudioObjectIsPropertySettable(
            deviceID, &address, &settable
        ) == noErr && settable.boolValue
        return DirectPCMOutputSampleRatePolicy.shouldRequestNominalSampleRateChange(
            requestedSampleRate: targetHz,
            currentHardwareSampleRate: currentRate,
            propertyIsSettable: propertyIsSettable,
            requestedRateIsSupported: availableNominalSampleRates(deviceID: deviceID)?
                .contains { range in
                    targetHz >= range.mMinimum && targetHz <= range.mMaximum
                },
            isSystemManagedWirelessOutput: isSystemManagedWirelessOutput(deviceID: deviceID)
        )
    }

    private static func observeHardwareSampleRate(
        deviceID: AudioDeviceID,
        followsSystem: Bool,
        callback: @escaping @Sendable (HardwareSampleRateNegotiator.Event) -> Void
    ) throws -> @MainActor () -> Void {
        let queue = DispatchQueue(label: "com.primuse.hardware-sample-rate")
        var registrations: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
        func removeListeners() {
            for (object, address, listener) in registrations {
                var address = address
                AudioObjectRemovePropertyListenerBlock(object, &address, queue, listener)
            }
        }
        var properties: [(AudioObjectID, AudioObjectPropertySelector, HardwareSampleRateNegotiator.Event)] = [
            (deviceID, kAudioDevicePropertyNominalSampleRate, .sampleRateChanged),
            (deviceID, kAudioDevicePropertyDeviceIsAlive, .deviceChanged),
        ]
        if followsSystem {
            properties.append((
                AudioObjectID(kAudioObjectSystemObject),
                kAudioHardwarePropertyDefaultOutputDevice,
                .deviceChanged
            ))
        }
        do {
            for (object, selector, event) in properties {
                var address = AudioObjectPropertyAddress(
                    mSelector: selector,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                // `@Sendable`:CoreAudio 在上面那条串行队列上回调,闭包不能带调用处的隔离(Swift 6 会在别的线程上断言)。
                let listener: AudioObjectPropertyListenerBlock = { @Sendable _, _ in callback(event) }
                let status = AudioObjectAddPropertyListenerBlock(object, &address, queue, listener)
                guard status == noErr else {
                    throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
                }
                registrations.append((object, address, listener))
            }
        } catch {
            removeListeners()
            plog("⚠️ Cannot observe hardware rate changes; keeping the current format: \(error)")
            throw error
        }
        return { removeListeners() }
    }

    private static func applyOutputDevice(
        _ deviceID: AudioDeviceID,
        to engine: AVAudioEngine
    ) throws {
        guard let outputUnit = engine.outputNode.audioUnit else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_Uninitialized))
        }
        // 唯一输出被独占时，系统默认设备暂时为空，新输出单元会关闭 I/O。
        // 只设置 CurrentDevice 不会重新开启，播放节点会一直等不到渲染周期。
        var outputEnabled: UInt32 = 0
        var outputEnabledSize = UInt32(MemoryLayout<UInt32>.size)
        let readStatus = AudioUnitGetProperty(
            outputUnit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output,
            0, &outputEnabled, &outputEnabledSize
        )
        guard readStatus == noErr else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(readStatus))
        }
        if outputEnabled == 0 {
            outputEnabled = 1
            let enableStatus = AudioUnitSetProperty(
                outputUnit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output,
                0, &outputEnabled, UInt32(MemoryLayout<UInt32>.size)
            )
            guard enableStatus == noErr else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(enableStatus))
            }
        }
        var id = deviceID
        let status = AudioUnitSetProperty(
            outputUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &id,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        if status != noErr {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: String(
                    format: String(localized: "audio_output_error_set_device %d"),
                    status
                )
            ])
        }
    }

    /// 先停止旧图，再在新输出单元上绑定设备。修改旧单元后立即销毁会与
    /// HAL 尚未处理完的设备通知竞争，独占切换时可能被拒绝或卡在读硬件格式。
    private func replaceOutputGraph(deviceID: AudioDeviceID) throws {
        guard !isSetUp || currentOutputDeviceID != deviceID else { return }
        let shouldHoldExclusive = exclusiveOutputRequested && isPlaying
        let previousDevice = hardwareOutputDeviceID
        tearDownGraph()
        if exclusiveOutputController.heldDeviceID != deviceID {
            releaseExclusiveOutput(restoringFormats: true)
        }
        if shouldHoldExclusive { claimExclusiveOutput(deviceID: deviceID) }
        pendingGraphOutputDeviceID = deviceID
        defer {
            pendingGraphOutputDeviceID = nil
            // 暂停时也要使旧调度失效，下次恢复才会重新送入当前曲目。
            if let engine {
                NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
            }
        }
        do {
            try setUp()
            hardwareConfigurationRecoveryState.graphRebuiltSuccessfully()
        } catch {
            releaseExclusiveOutput(restoringFormats: true)
            pendingGraphOutputDeviceID = previousDevice
            try? setUp()
            throw error
        }
    }

    /// 把这个 app 的音频输出切到指定的 Core Audio 设备。系统默认输出
    /// 不变 —— 这只影响 Primuse 自己。设备 ID 来自 AudioOutputDeviceManager,
    /// 通常对应内置扬声器、AirPlay 接收器(HomePod / Apple TV)、蓝牙
    /// 耳机等。设备拔掉后会自动回退到系统默认。
    func setOutputDevice(deviceID: AudioDeviceID) throws {
        guard let uid = AudioOutputDeviceManager.deviceUID(for: deviceID),
              AudioOutputDeviceManager.deviceID(forUID: uid) == deviceID,
              Self.deviceIsAlive(deviceID) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioHardwareBadDeviceError))
        }
        try replaceOutputGraph(deviceID: deviceID)
        // 显式钉到了某设备, 退出跟随系统状态并持久化。
        selectedOutputDeviceUID = uid
        followsSystemOutput = false
        outputDefaults.set(uid, forKey: Self.outputDeviceUIDKey)
        outputDefaults.set(false, forKey: Self.followsSystemKey)
        refreshObservedOutputSampleRate()
        NotificationCenter.default.post(name: .primuseAudioOutputSelectionDidChange, object: nil)
    }

    /// 让 Primuse 回到「跟随系统默认输出」—— 用户之前用 picker 钉死过某台设备
    /// (applyDevice 把 CurrentDevice 设成了具体 id)后, 点「跟随系统」把 output
    /// unit 重新指向**当前系统默认输出设备的真实 id**。
    ///
    /// ⚠️ 不能把 CurrentDevice 设成 kAudioObjectUnknown(0): 那不是「跟随默认」,
    /// 而是让 AUHAL 失去有效设备, engine 启动直接报 -10875、所有播放失败。
    func followSystemOutput() throws {
        guard let defaultID = Self.systemDefaultOutputDeviceID() else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioHardwareBadDeviceError))
        }
        try replaceOutputGraph(deviceID: defaultID)
        followsSystemOutput = true
        selectedOutputDeviceUID = nil
        outputDefaults.set(true, forKey: Self.followsSystemKey)
        outputDefaults.removeObject(forKey: Self.outputDeviceUIDKey)
        refreshObservedOutputSampleRate()
        NotificationCenter.default.post(name: .primuseAudioOutputSelectionDidChange, object: nil)
    }

    private static let followsSystemKey = "primuse_output_follows_system"
    private static let outputDeviceUIDKey = "primuse_output_device_uid"

    /// 只回读实际音频单元；切换过程中的旧值不能覆盖用户选择。
    var currentOutputDeviceID: AudioDeviceID? {
        guard let engine, let outputUnit = engine.outputNode.audioUnit else { return nil }
        var id: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioUnitGetProperty(
            outputUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &id,
            &size
        )
        return status == noErr && id != kAudioObjectUnknown ? id : nil
    }

    // MARK: - Exclusive output (macOS only)

    /// 开始出声前调用：要独占就拿下当前输出设备，不该独占就放掉并把位深改回去。
    private func claimExclusiveOutputIfRequested() {
        cancelExclusiveOutputIdleRelease()
        guard exclusiveOutputRequested else {
            releaseExclusiveOutput(restoringFormats: true)
            return
        }
        // 跟随系统输出时，第一次拿设备要等配图那一步把图钉在设备上之后再拿。
        guard !followsSystemOutput || exclusiveSessionDeviceID != nil,
              let deviceID = hardwareOutputDeviceID else { return }
        if let engine, currentOutputDeviceID != deviceID {
            // 暂停时用户换了系统输出：先把图挪过去再拿。
            do {
                try Self.applyOutputDevice(deviceID, to: engine)
                hardwareConfigurationRecoveryState.configurationChanged()
            } catch {
                plog("⚠️ Exclusive output could not move to device=\(deviceID): \(error.localizedDescription)")
                return
            }
        }
        claimExclusiveOutput(deviceID: deviceID)
    }

    private func claimExclusiveOutput(deviceID: AudioDeviceID) {
        let status = exclusiveOutputController.claim(
            deviceID: deviceID,
            isSystemManagedWireless: Self.isSystemManagedWirelessOutput(deviceID: deviceID)
        )
        if status != exclusiveOutputStatus { exclusiveOutputStatus = status }
    }

    /// 起播配图之前调用：这首要独占就先拿下设备，后面切采样率和位深时别的 App
    /// 插不进来。图这时还没换，所以由调用方告诉这首走哪种图。这首没能播起来的话，
    /// 过一会儿照常放掉。
    func prepareExclusiveOutput(requested: Bool, graphMode: AudioOutputMode) {
        exclusiveOutputRequested = requested
        guard requested else {
            releaseExclusiveOutput(restoringFormats: true)
            return
        }
        guard let deviceID = hardwareOutputDeviceID else { return }
        if followsSystemOutput, exclusiveSessionDeviceID != deviceID {
            // 接下来的配图要重建，并钉在这台设备上。
            exclusiveSessionDeviceID = deviceID
            hardwareConfigurationRecoveryState.configurationChanged()
            observeSystemDefaultOutput()
        }
        let previouslyHeldDevice = exclusiveOutputController.heldDeviceID
        claimExclusiveOutput(deviceID: deviceID)
        if previouslyHeldDevice != deviceID,
           exclusiveOutputController.heldDeviceID == deviceID {
            // 拿下独占会改变系统默认路由；旧输出单元可能已经被 HAL 挪走，
            // 必须在独占生效后重新绑定，不能沿用拿独占之前创建的图。
            hardwareConfigurationRecoveryState.configurationChanged()
        }
        if !isActuallyPlaying { scheduleExclusiveOutputIdleRelease() }
    }

    /// 独占时让设备的物理位深跟随这首歌。在采样率协商之后、配图之前调用。
    func matchExclusiveOutputBitDepth(_ targetBitDepth: Int) async {
        guard exclusiveOutputRequested,
              case .exclusive(let deviceName, _) = exclusiveOutputStatus,
              let deviceID = exclusiveOutputController.heldDeviceID,
              deviceID == hardwareOutputDeviceID else { return }
        let bitDepth = await exclusiveOutputController.matchPhysicalBitDepth(
            targetBitDepth,
            deviceID: deviceID
        )
        guard case .exclusive = exclusiveOutputStatus,
              exclusiveOutputController.heldDeviceID == deviceID else { return }
        exclusiveOutputStatus = .exclusive(deviceName: deviceName, bitDepth: bitDepth)
    }

    /// 放掉独占。restoringFormats 是整轮结束(关掉独占、换设备、退出)：改过位深的
    /// 设备改回去，跟随系统输出时下一次配图也不再钉在那台设备上。
    func releaseExclusiveOutput(restoringFormats: Bool) {
        cancelExclusiveOutputIdleRelease()
        exclusiveOutputController.release()
        if restoringFormats {
            exclusiveOutputController.restorePhysicalFormats()
            if exclusiveSessionDeviceID != nil {
                exclusiveSessionDeviceID = nil
                stopObservingSystemDefaultOutput()
                hardwareConfigurationRecoveryState.configurationChanged()
            }
        }
        if exclusiveOutputStatus != .inactive {
            exclusiveOutputStatus = .inactive
        }
    }

    /// 暂停、停下或换歌后不马上放：换歌一般在延时之内就重新出声。到点还没出声
    /// 才放掉，别的 App 这时就能用这台设备了。
    private func scheduleExclusiveOutputIdleRelease() {
        cancelExclusiveOutputIdleRelease()
        guard exclusiveOutputController.heldDeviceID != nil
                || exclusiveOutputStatus != .inactive else { return }
        exclusiveOutputIdleReleaseTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: Self.exclusiveOutputIdleReleaseDelay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.exclusiveOutputIdleReleaseTask = nil
            guard !self.isActuallyPlaying else { return }
            self.releaseExclusiveOutput(restoringFormats: false)
        }
    }

    /// 跟随系统输出、这一轮独占还没结束时盯着系统默认输出：只有没在独占(暂停后
    /// 放掉了)时的变化才是用户换了设备，独占期间的变化是独占本身挪走的。
    private func observeSystemDefaultOutput() {
        guard systemDefaultOutputListener == nil else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.systemDefaultOutputDidChange() }
        }
        guard AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, .main, listener
        ) == noErr else { return }
        systemDefaultOutputListener = listener
    }

    private func stopObservingSystemDefaultOutput() {
        guard let listener = systemDefaultOutputListener else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, .main, listener
        )
        systemDefaultOutputListener = nil
    }

    private func systemDefaultOutputDidChange() {
        guard followsSystemOutput,
              let session = exclusiveSessionDeviceID,
              exclusiveOutputController.heldDeviceID == nil,
              let newDefault = Self.systemDefaultOutputDeviceID(),
              newDefault != session else { return }
        plog("🎧 Exclusive output follows the new system output device=\(newDefault)")
        exclusiveSessionDeviceID = newDefault
        hardwareConfigurationRecoveryState.configurationChanged()
    }

    private func cancelExclusiveOutputIdleRelease() {
        exclusiveOutputIdleReleaseTask?.cancel()
        exclusiveOutputIdleReleaseTask = nil
    }
    #endif

    private static let volumeKey = "primuse_volume"

    #if os(macOS)
    /// 输出单元（AUHAL）的应用级音量参数 `kHALOutputParam_Volume`。
    ///
    /// 它缩放的是本 app 送往设备的数据流，不是设备的硬件音量 —— 系统音量、
    /// 其它 app 的音量都不会跟着动。高保真直通图里没有混音器，这是唯一能给它
    /// 加增益的地方。
    private static let halOutputVolumeParameterID = AudioUnitParameterID(14)

    @discardableResult
    private func applyDirectOutputVolume(_ value: Float) -> Bool {
        guard let outputUnit = engine?.outputNode.audioUnit else {
            directOutputVolumeIsSupported = false
            return false
        }
        let status = AudioUnitSetParameter(
            outputUnit,
            Self.halOutputVolumeParameterID,
            kAudioUnitScope_Global,
            0,
            value,
            0
        )
        if status != noErr, engine?.isRunning == true {
            plog("⚠️ 直通输出音量写不进去, 音量条会退回禁用 status=\(status)")
        }
        directOutputVolumeIsSupported = status == noErr
        return status == noErr
    }
    #endif
}

extension AudioEngine {
    var isActuallyPlaying: Bool {
        if usesAirPlaySampleBufferBackend { return sampleBufferBackend?.isPlaying == true }
        return engine?.isRunning == true && playerNode?.isPlaying == true
    }
    /// A hardware change was reported and the graph has not been rebuilt for
    /// it yet: what the nodes hold was prepared for the old output.
    var hardwareConfigurationRequiresGraphRebuild: Bool {
        hardwareConfigurationRecoveryState.requiresGraphRebuild
    }

    #if os(iOS)
    private func outputRouteDidChange() {
        refreshObservedOutputSampleRate()
        updateSpatialHeadTracking()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            self?.refreshObservedOutputSampleRate()
            self?.updateSpatialHeadTracking()
        }
    }
    #endif

    /// 重读输出采样率与路由类型;差不到 1Hz 且属性未变时不发布,免得无谓重绘。
    func refreshObservedOutputSampleRate() {
        let rate = currentHardwareSampleRate
        let normalized = rate.isFinite && rate > 0 ? rate : 0
        if abs(normalized - observedOutputSampleRate) >= 1 { observedOutputSampleRate = normalized }
        let managed = outputRouteSampleRateIsSystemManaged
        if managed != observedOutputRateIsSystemManaged { observedOutputRateIsSystemManaged = managed }
    }

    // MARK: - Setup

    /// Selects the render graph used for the next playback session.
    ///
    /// High-fidelity mode connects the primary player straight to the output
    /// node; volume rides on the output unit's own application gain instead of
    /// a mixer, so the signal stays untouched at full volume. The effects graph
    /// retains the spatial, EQ, dynamics, reverb, rate, crossfade and
    /// visualizer chain.
    func configure(
        outputMode: AudioOutputMode,
        directSourceFormat: AVAudioFormat? = nil,
        isDSDCarrier: Bool,
        preferAirPlaySampleBuffer: Bool = false,
        includeDirectProcessor: Bool = false
    ) throws {
        refreshObservedOutputSampleRate()
        let normalizedDirectFormat = outputMode == .highFidelity ? directSourceFormat : nil
        let normalizedDSDCarrier = outputMode == .highFidelity && isDSDCarrier
        let normalizedDirectProcessor = outputMode == .highFidelity && !normalizedDSDCarrier && includeDirectProcessor
        let wantsAirPlaySampleBuffer = preferAirPlaySampleBuffer && !normalizedDSDCarrier && outputRouteIsAirPlay
        let formatChanged: Bool = {
            switch (self.directSourceFormat, normalizedDirectFormat) {
            case (nil, nil): false
            case let (lhs?, rhs?): lhs != rhs
            default: true
            }
        }()
        #if os(macOS)
        let outputDeviceChanged = isSetUp && !usesAirPlaySampleBufferBackend && currentOutputDeviceID != hardwareOutputDeviceID
        let hardwareRateChanged = isSetUp && !usesAirPlaySampleBufferBackend && (configuredHardwareOutput.map { configured in
            let rate = Self.nominalSampleRate(deviceID: configured.deviceID)
            return rate > 0 && abs(rate - configured.sampleRate) >= 1
        } ?? false)
        #else
        let outputDeviceChanged = false
        let hardwareRateChanged = false
        #endif
        guard self.outputMode != outputMode
                || formatChanged
                || outputDeviceChanged
                || hardwareRateChanged
                || self.usesDSDCarrier != normalizedDSDCarrier
                || self.directProcessorRequested != normalizedDirectProcessor
                || self.usesAirPlaySampleBufferBackend != wantsAirPlaySampleBuffer
                || !isSetUp
                || (outputMode == .effects && !wantsAirPlaySampleBuffer && effectsGraphExtrasNeedRebuild)
                || hardwareConfigurationRecoveryState.requiresGraphRebuild else { return }

        #if os(macOS)
        let wasFollowingSystem = followsSystemOutput
        let previousDevice = wasFollowingSystem ? exclusiveOutputDeviceID : hardwareOutputDeviceID
        #endif

        tearDownGraph()
        self.outputMode = outputMode
        self.directSourceFormat = normalizedDirectFormat
        self.usesDSDCarrier = normalizedDSDCarrier
        self.directProcessorRequested = normalizedDirectProcessor
        self.airPlaySampleBufferRequested = wantsAirPlaySampleBuffer
        #if os(macOS)
        pendingGraphOutputDeviceID = previousDevice
        defer { pendingGraphOutputDeviceID = nil }
        #endif
        try setUp()
        hardwareConfigurationRecoveryState.graphRebuiltSuccessfully()
        refreshObservedOutputSampleRate()
    }

    /// Matching the carrier rate does not guarantee that the output accepts
    /// its integer layout. Validate both connection and startup before any
    /// DoP buffers are decoded or scheduled.
    func prepareDSDCarrier(_ format: AVAudioFormat) throws -> Bool {
        try Task.checkCancellation()
        do {
            try configure(outputMode: .highFidelity, directSourceFormat: format, isDSDCarrier: true)
            try start()
            guard let engine, let playerNode,
                  engine.outputConnectionPoints(for: playerNode, outputBus: 0).contains(where: {
                      $0.node === engine.outputNode
                  }) else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_NoConnection))
            }
            return true
        } catch {
            tearDownGraph()
            usesDSDCarrier = false
            directSourceFormat = nil
            if error is CancellationError { throw error }
            plog("DoP output rejected at \(format.sampleRate) Hz; rebuilding as PCM: \(error.localizedDescription)")
            return false
        }
    }

    /// Called from the player after AVAudioEngine reports a hardware change.
    /// The actual teardown happens later in `configure`, never on the engine's
    /// internal notification queue.
    func markHardwareConfigurationChanged() {
        #if os(macOS)
        // 绑定非默认设备本身也会异步发通知。格式没变时只需重新调度曲目，
        // 反复新建并绑定输出单元会再次触发同一通知，使播放恢复陷入循环。
        if let engine, let configuredHardwareOutput,
           currentOutputDeviceID == configuredHardwareOutput.deviceID,
           engine.outputNode.outputFormat(forBus: 0) == configuredHardwareOutput.format,
           abs(Self.nominalSampleRate(deviceID: configuredHardwareOutput.deviceID)
               - configuredHardwareOutput.sampleRate) < 1 {
            refreshObservedOutputSampleRate()
            applyRequestedVolumeToGraph()
            return
        }
        #endif
        hardwareConfigurationRecoveryState.configurationChanged()
        refreshObservedOutputSampleRate()
        // 换设备 / 换采样率会重建输出单元，应用音量得重新写一遍，
        // 否则换完输出音量悄悄回到满格。
        applyRequestedVolumeToGraph()
    }

    private func tearDownGraph() {
        cancelTransportFade(restoreVolume: false)
        cancelEngineIdleShutdown()
        stopSilenceKeepAlive()
        nodeRegistry.resetTimeline(for: .primary)
        nodeRegistry.resetTimeline(for: .crossfade)
        nodeRegistry.attachSampleBufferBackend(nil)
        sampleBufferBackend?.tearDown()
        sampleBufferBackend = nil
        usesAirPlaySampleBufferBackend = false
        notifyMusicHapticsLifecycle(.graphTeardown)
        playerNode?.stop()
        crossfadePlayerNode?.stop()
        engine?.stop()
        stopSpatialHeadTracking()
        engine = nil
        playerNode = nil
        nodeRegistry.attach(nil, to: .primary)
        crossfadePlayerNode = nil
        nodeRegistry.attach(nil, to: .crossfade)
        playerMixer = nil
        environmentNode = nil
        eqNode = nil
        compressorNode = nil
        reverbNode = nil
        reverbDryMixer = nil
        reverbWetMixer = nil
        reverbOutputMixer = nil
        timePitchProcessor = nil
        varispeedNode = nil
        #if os(iOS)
        hapticsTapMixer = nil
        #endif
        karaokeVocalNode = nil
        outputFormat = nil
        #if os(macOS)
        directOutputVolumeIsSupported = false
        configuredHardwareOutput = nil
        scheduleExclusiveOutputIdleRelease()
        #endif
        directProcessorFormatUnsupported = false
        isSetUp = false
        isPlaying = false
        playbackClockReadsSuspended = true
        sampleTimeOffset = 0
        timelineOrigin = 0
        crossfadeTimelineOrigin = 0
    }

    func setUp() throws {
        guard !isSetUp else { return }

        #if os(macOS)
        defer {
            if isSetUp, let engine, let deviceID = currentOutputDeviceID {
                configuredHardwareOutput = (deviceID, engine.outputNode.outputFormat(forBus: 0),
                                            Self.nominalSampleRate(deviceID: deviceID))
            }
        }
        #endif

        nodeRegistry.resetTimeline(for: .primary)
        nodeRegistry.resetTimeline(for: .crossfade)

        if airPlaySampleBufferRequested, !usesDSDCarrier, outputRouteIsAirPlay {
            let created = try makeAirPlaySampleBufferBackend(directSourceFormat: directSourceFormat)
            sampleBufferBackend = created.backend
            usesAirPlaySampleBufferBackend = true
            nodeRegistry.attachSampleBufferBackend(created.backend)
            outputFormat = created.format
            primaryProgramVolume = 1
            spatialAudioEnabled = false
            spatialHeadTrackingEnabled = false
            isSetUp = true
            applyRateToAirPlaySampleBufferBackend()
            restoreVolume()
            return
        }

        let eng = AVAudioEngine()
        let playerA = AVAudioPlayerNode()
        let playerB = AVAudioPlayerNode()

        #if os(macOS)
        if let deviceID = pendingGraphOutputDeviceID
            ?? (followsSystemOutput ? exclusiveOutputDeviceID : hardwareOutputDeviceID) {
            try Self.applyOutputDevice(deviceID, to: eng)
        }
        #endif

        if outputMode == .highFidelity {
            eng.attach(playerA)
            eng.attach(playerB)
            var format = directSourceFormat ?? eng.outputNode.inputFormat(forBus: 0)
            if format.sampleRate == 0 || format.channelCount == 0 {
                format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
            }
            if directProcessorRequested, !usesDSDCarrier, Self.canAttachDirectProcessor(for: format) {
                let eq = ParametricEqualizerUnit.makeNode()
                eng.attach(eq)
                try Self.connect(playerA, to: eq, format: format, in: eng)
                try connectDirectOutput(eng, eq, format)
                self.eqNode = eq
                self.directProcessorFormatUnsupported = false
            } else {
                // DoP must reach the output at unity gain without a mixer or effects.
                self.directProcessorFormatUnsupported = directProcessorRequested && !usesDSDCarrier
                try connectDirectOutput(eng, playerA, format)
            }
            playerA.volume = 1
            playerB.volume = 0
            primaryProgramVolume = 1
            self.engine = eng
            self.playerNode = playerA
            self.crossfadePlayerNode = playerB
            nodeRegistry.attach(playerA, to: .primary)
            nodeRegistry.attach(playerB, to: .crossfade)
            self.outputFormat = format
            self.isSetUp = true
            spatialAudioEnabled = false
            spatialHeadTrackingEnabled = false
            applyRequestedVolumeToGraph()
            notifyMusicHapticsLifecycle(.graphReady)
            return
        }

        let mixer = AVAudioMixerNode()
        let environment = AVAudioEnvironmentNode()
        let eq = ParametricEqualizerUnit.makeNode()
        let compressorDesc = AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_DynamicsProcessor,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        let compressor = AVAudioUnitEffect(audioComponentDescription: compressorDesc)
        let reverb = AVAudioUnitReverb()
        let reverbDry = AVAudioMixerNode()
        let reverbWet = AVAudioMixerNode()
        let reverbOutput = AVAudioMixerNode()
        let timePitch = PlaybackTimePitchProcessor(spectralOverlap: 16)
        let varispeed = graphIncludesVarispeedUnit ? AVAudioUnitVarispeed() : nil
        varispeed?.rate = 1
        varispeed?.bypass = true
        #if os(iOS)
        let hapticsTap = graphIncludesHapticsTap ? AVAudioMixerNode() : nil
        #endif

        // 压缩器一直接在链路里:关着时由 AudioEffectsService 设成不压缩的参数(逐样本透明,
        // 只多 5.3 ms 预读延迟)。旁通是硬切,开关时会咔哒。
        compressor.bypass = false

        // 混响关着时旁通,湿声那一路静音;干湿比由并联的两路音量表示,混响自身全湿。
        reverb.bypass = true

        eng.attach(playerA)
        eng.attach(playerB)
        eng.attach(environment)
        eng.attach(mixer)
        eng.attach(eq)
        eng.attach(compressor)
        eng.attach(reverb)
        eng.attach(reverbDry)
        eng.attach(reverbWet)
        eng.attach(reverbOutput)
        if let timeDomain = timePitch.timeDomainNode { eng.attach(timeDomain) }
        eng.attach(timePitch.spectralNode)
        if let varispeed { eng.attach(varispeed) }
        #if os(iOS)
        if let hapticsTap { eng.attach(hapticsTap) }
        #endif
        let karaokeVocal = KaraokeVocalReducerUnit.makeNode(control: karaokeControl)
        if let karaokeVocal {
            eng.attach(karaokeVocal)
        }

        let mainMixer = eng.mainMixerNode
        var format = mainMixer.outputFormat(forBus: 0)

        if format.sampleRate == 0 || format.channelCount == 0 {
            format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        }

        #if os(macOS)
        // A new engine's main mixer reads 44.1 kHz on macOS whatever the device
        // runs at, and once started it keeps that rate and converts on its way
        // out. Run the effect chain at the device's rate, as
        // `predictedGraphFormat` expects, so a song the device was switched to
        // is not resampled down and back up.
        let deviceRate = eng.outputNode.outputFormat(forBus: 0).sampleRate
        if deviceRate >= DirectPCMOutputSampleRatePolicy.minimumSampleRate,
           deviceRate <= DirectPCMOutputSampleRatePolicy.maximumSampleRate,
           abs(deviceRate - format.sampleRate) >= 1,
           let deviceRateFormat = format.channelLayout.map({
               AVAudioFormat(standardFormatWithSampleRate: deviceRate, channelLayout: $0)
           }) ?? AVAudioFormat(standardFormatWithSampleRate: deviceRate, channels: format.channelCount) {
            format = deviceRateFormat
            try Self.connect(mainMixer, to: eng.outputNode, format: format, in: eng)
        }
        #endif

        // Signal chain: playerA/B → Spatial Environment → mixer → (Karaoke) → EQ → Compressor
        //   → [reverbDry, Reverb → reverbWet] → reverbOutput → TimeDomain → Spectral → mainMixer → output
        // TimePitch 放最后一站, 让 EQ / 压缩 / 混响 都在原速下处理,
        // visualizer 仍挂 mainMixer 拿到变速后的最终输出。
        try Self.connect(playerA, to: environment, format: format, in: eng)
        try Self.connect(playerB, to: environment, format: format, in: eng)
        try Self.connect(environment, to: mixer, format: format, in: eng)
        if let karaokeVocal {
            try Self.connect(mixer, to: karaokeVocal, format: format, in: eng)
            try Self.connect(karaokeVocal, to: eq, format: format, in: eng)
        } else {
            try Self.connect(mixer, to: eq, format: format, in: eng)
        }
        try Self.connect(eq, to: compressor, format: format, in: eng)
        try Self.connect(
            compressor,
            to: [
                AVAudioConnectionPoint(node: reverbDry, bus: 0),
                AVAudioConnectionPoint(node: reverb, bus: 0),
            ],
            format: format,
            in: eng
        )
        try Self.connect(reverb, to: reverbWet, format: format, in: eng)
        try Self.connect(reverbDry, fromBus: 0, to: reverbOutput, toBus: 0, format: format, in: eng)
        try Self.connect(reverbWet, fromBus: 0, to: reverbOutput, toBus: 1, format: format, in: eng)
        try Self.connect(reverbOutput, to: timePitch.inputNode, format: format, in: eng)
        if let timeDomain = timePitch.timeDomainNode {
            try Self.connect(timeDomain, to: timePitch.spectralNode, format: format, in: eng)
        }
        var chainTail: AVAudioNode = timePitch.spectralNode
        if let varispeed {
            try Self.connect(chainTail, to: varispeed, format: format, in: eng)
            chainTail = varispeed
        }
        #if os(iOS)
        if let hapticsTap {
            try Self.connect(chainTail, to: hapticsTap, format: format, in: eng)
            chainTail = hapticsTap
        }
        #endif
        try Self.connect(chainTail, to: mainMixer, format: format, in: eng)
        // 接进图之前设的音量会丢,连好之后再设。压缩器先是不压缩的参数,
        // AudioEffectsService.applySettings 随后按设置改写。
        reverbWet.outputVolume = 0
        reverb.wetDryMix = 100
        AudioUnitSetParameter(
            compressor.audioUnit, kDynamicsProcessorParam_Threshold, kAudioUnitScope_Global, 0,
            CompressorTransitionPolicy.neutralThreshold, 0
        )
        AudioUnitSetParameter(
            compressor.audioUnit, kDynamicsProcessorParam_OverallGain, kAudioUnitScope_Global, 0, 0, 0
        )

        playerB.volume = 0 // crossfade node starts silent

        self.engine = eng
        self.playerNode = playerA
        self.crossfadePlayerNode = playerB
        // Fresh nodes play at unity; the caller re-applies ReplayGain.
        primaryProgramVolume = 1
        nodeRegistry.attach(playerA, to: .primary)
        nodeRegistry.attach(playerB, to: .crossfade)
        self.playerMixer = mixer
        self.environmentNode = environment
        self.eqNode = eq
        self.compressorNode = compressor
        self.reverbNode = reverb
        self.reverbDryMixer = reverbDry
        self.reverbWetMixer = reverbWet
        self.reverbOutputMixer = reverbOutput
        self.timePitchProcessor = timePitch
        self.varispeedNode = varispeed
        #if os(iOS)
        self.hapticsTapMixer = hapticsTap
        #endif
        self.karaokeVocalNode = karaokeVocal
        self.outputFormat = format
        self.isSetUp = true
        applyPitchToGraph()
        applySpatialAudioConfiguration()
        restoreVolume()
        notifyMusicHapticsLifecycle(.graphReady)
    }

    // MARK: - Engine Control

    func start() throws {
        cancelEngineIdleShutdown()
        try setUp()
        if usesAirPlaySampleBufferBackend { return }
        #if os(macOS)
        claimExclusiveOutputIfRequested()
        #endif
        applySpatialAudioConfiguration()
        guard let engine, !engine.isRunning else { return }
        flushEffectChain()
        try startGraph(engine)
        applyRequestedVolumeToGraph()
    }

    func stop() {
        cancelEngineIdleShutdown()
        playbackClockReadsSuspended = true
        nodeRegistry.resetTimeline(for: .primary)
        nodeRegistry.resetTimeline(for: .crossfade)
        sampleTimeOffset = 0
        timelineOrigin = 0
        crossfadeTimelineOrigin = 0
        primarySmartSpeedSkippedDuration = 0
        sampleBufferBackend?.stopAndFlush()
        playerNode?.stop()
        crossfadePlayerNode?.stop()
        engine?.stop()
        stopSpatialHeadTracking()
        isPlaying = false
        #if os(macOS)
        releaseExclusiveOutput(restoringFormats: false)
        #endif
    }

    // MARK: - Hardware format negotiation

    /// Requests a hardware sample rate and returns the rate actually reported
    /// by the active output. Core Audio and AVAudioSession are allowed to
    /// reject the request, so callers must compare the return value before
    /// enabling DoP or claiming a sample-rate-matched path. On macOS a
    /// successful write is asynchronous: wait for HAL confirmation first.
    @discardableResult
    func prepareHardwareSampleRate(_ targetHz: Double) async throws -> Double {
        try Task.checkCancellation()
        guard targetHz >= 8_000, targetHz <= 384_000 else {
            return currentHardwareSampleRate
        }
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let sessionManager = AudioSessionManager.shared
        let currentRate = session.sampleRate
        let shouldStopEngine = DirectPCMOutputSampleRatePolicy.shouldStopEngineBeforePreferredSampleRateChange(
            requestedSampleRate: targetHz,
            currentHardwareSampleRate: currentRate,
            isSystemManagedWirelessOutput: sessionManager.outputRouteIsSystemManagedWireless,
            isBuiltInOutput: sessionManager.outputRouteIsBuiltIn
        )
        if shouldStopEngine || DirectPCMOutputSampleRatePolicy.shouldRequestNominalSampleRateChange(
            requestedSampleRate: targetHz,
            currentHardwareSampleRate: currentRate,
            propertyIsSettable: true,
            requestedRateIsSupported: nil,
            isSystemManagedWirelessOutput: sessionManager.outputRouteIsSystemManagedWireless
        ) {
            if shouldStopEngine, engine?.isRunning == true {
                engine?.stop()
                hardwareConfigurationRecoveryState.configurationChanged()
            }
            _ = sessionManager.setPreferredSampleRate(targetHz, reactivateIfRejected: shouldStopEngine)
            recordPreferredSampleRateOutcome(requested: targetHz, actual: session.sampleRate)
            refreshObservedOutputSampleRate()
        }
        return session.sampleRate
        #elseif os(macOS)
        guard let deviceID = hardwareOutputDeviceID else {
            return 0
        }
        let currentRate = Self.nominalSampleRate(deviceID: deviceID)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard Self.shouldRequestNominalSampleRate(
            targetHz,
            deviceID: deviceID,
            currentRate: currentRate
        ) else { return currentRate }
        let startedAt = ContinuousClock.now
        plog("🎧 Hardware rate request device=\(deviceID) current=\(currentRate) target=\(targetHz)")
        let result = try await hardwareSampleRateNegotiator.prepare(
            targetSampleRate: targetHz,
            deviceID: deviceID,
            readSnapshot: { [self] in
                guard let activeDevice = hardwareOutputDeviceID,
                      Self.deviceIsAlive(activeDevice) else { return nil }
                let rate = Self.nominalSampleRate(deviceID: activeDevice)
                guard rate.isFinite, rate > 0 else { return nil }
                return .init(deviceID: activeDevice, sampleRate: rate)
            },
            observe: { [self] callback in
                // 独占期间系统默认输出会因为独占被挪走，那不是用户换了设备。
                try Self.observeHardwareSampleRate(
                    deviceID: deviceID,
                    followsSystem: followsSystemOutput && exclusiveOutputDeviceID == nil,
                    callback: callback
                )
            },
            requestChange: {
                var rate = targetHz
                let status = AudioObjectSetPropertyData(
                    deviceID, &address, 0, nil,
                    UInt32(MemoryLayout<Double>.size), &rate
                )
                if status != noErr {
                    plog("⚠️ Core Audio rejected sample rate \(targetHz) (status=\(status))")
                }
                return status == noErr
            }
        )
        try Task.checkCancellation()
        let actual = result.snapshot?.sampleRate ?? 0
        plog("🎧 Hardware rate settled device=\(result.snapshot?.deviceID ?? 0) target=\(targetHz) actual=\(actual) result=\(result.reason.rawValue) elapsed=\(startedAt.duration(to: .now))")
        return actual
        #else
        return currentHardwareSampleRate
        #endif
    }

    func cancelHardwareSampleRatePreparation() {
        #if os(macOS)
        hardwareSampleRateNegotiator.cancel()
        #endif
    }

    /// The rate the output will report after `prepareHardwareSampleRate`
    /// with `targetHz`: the target when a request would be made, otherwise
    /// the current rate. iOS only takes the request as a preference, so the
    /// rate reported afterwards still has the final word.
    func predictedHardwareSampleRate(afterRequesting targetHz: Double) -> Double {
        let currentRate = currentHardwareSampleRate
        guard targetHz >= 8_000, targetHz <= 384_000 else { return currentRate }
        #if os(iOS)
        // Built-in speakers stay at the system rate whatever is asked, and a
        // route that already refused this rate will refuse it again.
        let sessionManager = AudioSessionManager.shared
        if sessionManager.outputRouteIsBuiltIn { return currentRate }
        if refusedPreferredSampleRates.routeKey == sessionManager.outputRouteKey,
           refusedPreferredSampleRates.rates.contains(Int(targetHz.rounded())) {
            return currentRate
        }
        return DirectPCMOutputSampleRatePolicy.shouldRequestNominalSampleRateChange(
            requestedSampleRate: targetHz,
            currentHardwareSampleRate: currentRate,
            propertyIsSettable: true,
            requestedRateIsSupported: nil,
            isSystemManagedWirelessOutput: AudioSessionManager.shared
                .outputRouteIsSystemManagedWireless
        ) ? targetHz : currentRate
        #elseif os(macOS)
        guard let deviceID = hardwareOutputDeviceID else { return currentRate }
        return Self.shouldRequestNominalSampleRate(
            targetHz,
            deviceID: deviceID,
            currentRate: currentRate
        ) ? targetHz : currentRate
        #else
        return currentRate
        #endif
    }

    #if os(iOS)
    private func recordPreferredSampleRateOutcome(requested: Double, actual: Double) {
        let routeKey = AudioSessionManager.shared.outputRouteKey
        if refusedPreferredSampleRates.routeKey != routeKey {
            refusedPreferredSampleRates = (routeKey, [])
        }
        let rate = Int(requested.rounded())
        if DirectPCMOutputSampleRatePolicy.hardwareMatches(
            requestedSampleRate: requested,
            actualHardwareSampleRate: actual
        ) {
            refusedPreferredSampleRates.rates.remove(rate)
        } else {
            refusedPreferredSampleRates.rates.insert(rate)
        }
    }
    #endif

    /// The format the graph will render at once the device runs at
    /// `hardwareSampleRate`, so the next song can be decoded before the switch.
    func predictedGraphFormat(
        hardwareSampleRate: Double,
        outputMode mode: AudioOutputMode
    ) -> AVAudioFormat? {
        switch mode {
        case .highFidelity:
            return directPCMFormat(sampleRate: hardwareSampleRate)
        case .effects:
            guard hardwareSampleRate >= DirectPCMOutputSampleRatePolicy.minimumSampleRate,
                  hardwareSampleRate <= DirectPCMOutputSampleRatePolicy.maximumSampleRate,
                  let channels = outputFormat?.channelCount,
                  channels > 0 else { return nil }
            return AVAudioFormat(standardFormatWithSampleRate: hardwareSampleRate, channels: channels)
        }
    }

    /// True when the graph renders exactly `format`, so buffers decoded for it
    /// can be scheduled without conversion.
    func graphRenders(_ format: AVAudioFormat) -> Bool {
        guard let outputFormat else { return false }
        return DirectPCMOutputSampleRatePolicy.hardwareMatches(
            requestedSampleRate: format.sampleRate,
            actualHardwareSampleRate: outputFormat.sampleRate
        )
            && outputFormat.channelCount == format.channelCount
            && outputFormat.commonFormat == format.commonFormat
            && outputFormat.isInterleaved == format.isInterleaved
    }

    /// Builds a fresh graph on the next `configure`, which then reads the
    /// device's settled format instead of trusting the running one.
    func requireGraphRebuild() {
        hardwareConfigurationRecoveryState.configurationChanged()
    }

    /// The silent frames that close what is scheduled on the primary node, and
    /// the timeline frame they end at.
    func primaryTrailingSilence() -> (endFrame: Int64, silentFrames: Int64) {
        nodeRegistry.trailingSilence(on: .primary)
    }

    func isPrimaryTimelineLive(_ token: PlaybackTimelineTracker.BoundaryToken) -> Bool {
        nodeRegistry.isLive(token, on: .primary)
    }

    var primaryRenderedFrame: Int64? {
        if usesAirPlaySampleBufferBackend {
            return playbackClockReadsSuspended ? nil : sampleBufferBackend?.renderedClockSample()?.sampleTime
        }
        return playbackClockSample(for: playerNode)?.sampleTime
    }

    #if os(macOS)
    /// Notifications queued by a graph that has already been replaced must
    /// not stop its successor or seek the newly selected song.
    func ownsConfigurationChange(from graph: AudioEngineGraphToken?) -> Bool {
        guard engine != nil, let graph else { return false }
        return graph == engineGraphToken
    }

    private var hardwareOutputDeviceID: AudioDeviceID? {
        if !followsSystemOutput {
            return selectedOutputDeviceID ?? exclusiveOutputDeviceID ?? Self.systemDefaultOutputDeviceID()
        }
        if let exclusiveOutputDeviceID { return exclusiveOutputDeviceID }
        return Self.systemDefaultOutputDeviceID()
    }

    /// 保存稳定 UID，使用时解析当前 HAL ID；设备拔掉时保留偏好以便重新接入。
    var selectedOutputDeviceID: AudioDeviceID? {
        guard !followsSystemOutput, let selectedOutputDeviceUID,
              let id = AudioOutputDeviceManager.deviceID(forUID: selectedOutputDeviceUID),
              Self.deviceIsAlive(id) else { return nil }
        return id
    }

    /// HAL 可能在拔插时临时回退，偏好与正在运行的图必须重新对齐。
    func refreshOutputRouting() {
        refreshObservedOutputSampleRate()
        guard engine != nil, let deviceID = hardwareOutputDeviceID,
              currentOutputDeviceID != deviceID else { return }
        do {
            try replaceOutputGraph(deviceID: deviceID)
            NotificationCenter.default.post(name: .primuseAudioOutputSelectionDidChange, object: nil)
        } catch {
            plog("⚠️ Could not restore output device=\(deviceID): \(error.localizedDescription)")
        }
    }

    /// 正独占的设备；跟随系统输出时还包括这一轮独占认定的设备(暂停后放掉了也算)。
    private var exclusiveOutputDeviceID: AudioDeviceID? {
        if let held = exclusiveOutputController.heldDeviceID, Self.deviceIsAlive(held) {
            return held
        }
        if followsSystemOutput,
           let session = exclusiveSessionDeviceID,
           Self.deviceIsAlive(session) {
            return session
        }
        return nil
    }

    /// Primuse 实际在往哪台设备输出:跟随系统时是系统默认输出,钉了设备时是钉的那台。
    var effectiveOutputDeviceID: AudioDeviceID? { hardwareOutputDeviceID }
    #endif

    var currentHardwareSampleRate: Double {
        #if os(iOS)
        return AVAudioSession.sharedInstance().sampleRate
        #elseif os(macOS)
        guard let deviceID = hardwareOutputDeviceID else { return 0 }
        return Self.nominalSampleRate(deviceID: deviceID)
        #else
        return outputFormat?.sampleRate ?? 0
        #endif
    }

    /// 输出一次渲染的时长(秒),读不到时为 nil。
    var outputIOBufferDuration: TimeInterval? {
        #if os(iOS)
        return AVAudioSession.sharedInstance().ioBufferDuration
        #elseif os(macOS)
        guard let deviceID = hardwareOutputDeviceID else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var frames: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &frames)
        let rate = Self.nominalSampleRate(deviceID: deviceID)
        guard status == noErr, frames > 0, rate > 0 else { return nil }
        return Double(frames) / rate
        #else
        return nil
        #endif
    }

    /// Builds the PCM format used by the DSP-free graph for a source sample
    /// rate. The channel count follows the active output route; unlike the
    /// sample rate it is not persisted on `Song`.
    func directPCMFormat(sampleRate: Double) -> AVAudioFormat? {
        guard sampleRate >= DirectPCMOutputSampleRatePolicy.minimumSampleRate,
              sampleRate <= DirectPCMOutputSampleRatePolicy.maximumSampleRate else {
            return nil
        }
        let routeChannels = engine?.outputNode.inputFormat(forBus: 0).channelCount
            ?? outputFormat?.channelCount
            ?? 2
        return AVAudioFormat(
            standardFormatWithSampleRate: sampleRate,
            channels: max(1, routeChannels)
        )
    }

    func hardwareSupportsDoPCarrier(_ format: AVAudioFormat) -> Bool {
        if let override = hardwareSupportsDoPCarrierOverride { return override(format) }
        #if os(macOS)
        guard let deviceID = hardwareOutputDeviceID,
              exclusiveOutputController.supportsDoPCarrier(
                  sampleRate: format.sampleRate, channels: format.channelCount, deviceID: deviceID
              ) else { return false }
        #endif
        return DirectPCMOutputSampleRatePolicy.hardwareMatches(
            requestedSampleRate: format.sampleRate,
            actualHardwareSampleRate: currentHardwareSampleRate
        )
    }

    // MARK: - DLNA Background Keep-Alive (主要 iOS 用; macOS 没 background
    // suspend 问题, 但 API 保留跨平台一致, 调用方一律可用)

    /// 启动一个静音 AVAudioPlayerNode 喂极小振幅 buffer ── 让 iOS 的
    /// audio background mode 把 app 标记为 "正在播音频", 进程不被 suspend,
    /// NWListener / POSIX socket 才能在后台继续接 SSDP / control 请求。
    ///
    /// 振幅用 1/32768 (-90 dB FS, 已经在 16-bit 量化噪声以下), 用户听不到。
    /// 用交替正负避免全 0 buffer 被 iOS 静音检测当成"没在播"。
    func startSilenceKeepAlive() {
        #if os(macOS)
        // macOS does not suspend non-playing processes, so spinning a silent
        // CoreAudio AUHAL render loop wastes CPU and prevents hardware sleep.
        return
        #else
        guard keepAlivePlayerNode == nil else { return }
        let keepAliveEngine: AVAudioEngine
        let mainMixer: AVAudioMixerNode
        if outputMode == .effects {
            do { try setUp() } catch {
                plog("⚠️ AudioEngine keepAlive setUp failed: \(error.localizedDescription)")
                return
            }
            guard let engine else { return }
            keepAliveEngine = engine
            mainMixer = engine.mainMixerNode
        } else {
            // Do not materialize mainMixerNode in the direct playback graph.
            // A tiny independent engine owns the silent loop instead.
            let engine = AVAudioEngine()
            keepAliveEngine = engine
            mainMixer = engine.mainMixerNode
            standaloneKeepAliveEngine = engine
        }

        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)
            ?? mainMixer.outputFormat(forBus: 0)
        let frames: AVAudioFrameCount = 4_800   // 0.1s @ 48k
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        buffer.frameLength = frames

        let amplitude: Float = 1.0 / 32_768
        if let channelData = buffer.floatChannelData {
            for ch in 0..<Int(format.channelCount) {
                for i in 0..<Int(frames) {
                    channelData[ch][i] = (i % 2 == 0) ? amplitude : -amplitude
                }
            }
        }

        let node = AVAudioPlayerNode()
        keepAliveEngine.attach(node)
        do {
            try Self.connect(node, to: mainMixer, format: format, in: keepAliveEngine)
        } catch {
            keepAliveEngine.detach(node)
            standaloneKeepAliveEngine = nil
            return
        }
        node.volume = 0.001

        if !keepAliveEngine.isRunning {
            do { try keepAliveEngine.start() } catch {
                plog("⚠️ AudioEngine keepAlive engine.start failed: \(error.localizedDescription)")
                keepAliveEngine.detach(node)
                standaloneKeepAliveEngine = nil
                return
            }
        }

        node.scheduleBuffer(buffer, at: nil, options: [.loops], completionHandler: nil)
        guard startPlayerNode(node) else {
            plog("⚠️ AudioEngine keepAlive node start rejected")
            keepAliveEngine.detach(node)
            standaloneKeepAliveEngine = nil
            return
        }
        keepAlivePlayerNode = node
        keepAliveBuffer = buffer
        plog("🛡 AudioEngine silence keepAlive ON")
        #endif
    }

    func stopSilenceKeepAlive() {
        guard let node = keepAlivePlayerNode else { return }
        node.stop()
        if let standaloneKeepAliveEngine {
            standaloneKeepAliveEngine.stop()
            standaloneKeepAliveEngine.detach(node)
            self.standaloneKeepAliveEngine = nil
        } else {
            engine?.detach(node)
        }
        keepAlivePlayerNode = nil
        keepAliveBuffer = nil
        plog("🛡 AudioEngine silence keepAlive OFF")
    }

    // MARK: - Buffer Scheduling (Primary Node)

    @discardableResult
    func scheduleBuffer(
        _ buffer: AVAudioPCMBuffer
    ) -> PlaybackTimelineTracker.BoundaryToken? {
        nodeRegistry.schedule(buffer, on: .primary)
    }

    /// Schedule buffer with completion callback — use `.dataPlayedBack` for precise track-end detection.
    @discardableResult
    func scheduleBuffer(
        _ buffer: AVAudioPCMBuffer,
        completionCallbackType: AVAudioPlayerNodeCompletionCallbackType,
        completionHandler: @escaping @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void
    ) -> PlaybackTimelineTracker.BoundaryToken? {
        nodeRegistry.schedule(
            buffer,
            on: .primary,
            completionCallbackType: completionCallbackType,
            completionHandler: completionHandler
        )
    }

    // MARK: - Buffer Scheduling (Crossfade Node)

    @discardableResult
    func scheduleCrossfadeBuffer(
        _ buffer: AVAudioPCMBuffer
    ) -> PlaybackTimelineTracker.BoundaryToken? {
        nodeRegistry.schedule(buffer, on: .crossfade)
    }

    @discardableResult
    func scheduleCrossfadeBuffer(
        _ buffer: AVAudioPCMBuffer,
        completionCallbackType: AVAudioPlayerNodeCompletionCallbackType,
        completionHandler: @escaping @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void
    ) -> PlaybackTimelineTracker.BoundaryToken? {
        nodeRegistry.schedule(
            buffer,
            on: .crossfade,
            completionCallbackType: completionCallbackType,
            completionHandler: completionHandler
        )
    }

    // MARK: - Buffer Scheduling (off the main actor)

    /// Entry point for decode pumps that no longer run on the main actor.
    /// Same accounting as `scheduleBuffer`, without the isolation hop per buffer.
    @discardableResult
    nonisolated func scheduleDecodedBuffer(
        _ buffer: AVAudioPCMBuffer,
        on role: PlayerNodeRole,
        completionCallbackType: AVAudioPlayerNodeCompletionCallbackType,
        completionHandler: @escaping @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void
    ) -> PlaybackTimelineTracker.BoundaryToken? {
        nodeRegistry.schedule(
            buffer,
            on: role,
            completionCallbackType: completionCallbackType,
            completionHandler: completionHandler
        )
    }

    @discardableResult
    nonisolated func scheduleDecodedBuffer(
        _ buffer: AVAudioPCMBuffer,
        on role: PlayerNodeRole
    ) -> PlaybackTimelineTracker.BoundaryToken? {
        nodeRegistry.schedule(buffer, on: role)
    }

    func playCrossfadeNode() {
        startPlayerNode(crossfadePlayerNode)
    }

    func stopCrossfadeNode() {
        nodeRegistry.resetTimeline(for: .crossfade)
        crossfadePlayerNode?.stop()
        crossfadePlayerNode?.reset()
    }

    // MARK: - Playback Control

    /// Starts a player node without letting AVFAudio terminate the app.
    ///
    /// `AVAudioPlayerNode.play()` raises an Objective-C exception when the
    /// graph is no longer running by the time the node starts, and an audio
    /// interruption or route change landing between the engine check and this
    /// call is enough to hit that window. Swift cannot catch it, so the start
    /// goes through the Objective-C shim and a rejected start comes back as
    /// `false` for the transport to report.
    @discardableResult
    private func startPlayerNode(_ node: AVAudioPlayerNode?) -> Bool {
        guard let node else { return false }
        return PrimuseStartPlayerNode(node)
    }

    @discardableResult
    func play() -> Bool {
        cancelTransportFade(restoreVolume: true)
        cancelEngineIdleShutdown()
        #if os(macOS)
        defer {
            if !isPlaying { scheduleExclusiveOutputIdleRelease() }
        }
        #endif
        if usesAirPlaySampleBufferBackend {
            #if os(macOS)
            syncAirPlaySampleBufferOutputDevice()
            #endif
            applyVolumeToAirPlaySampleBufferBackend()
            let rate: Float = outputMode == .effects ? SpokenWordPlaybackRatePolicy.clampedEngineRate(playbackRate, isSpokenWord: playbackIsSpokenWord) : 1
            isPlaying = sampleBufferBackend?.play(rate: rate, isSpokenWord: playbackIsSpokenWord) ?? false
            playbackClockReadsSuspended = !isPlaying
            return isPlaying
        }
        if engine == nil || !isSetUp {
            do { try setUp() } catch {
                plog("Failed to set up engine: \(error)")
                isPlaying = false
                return false
            }
        }
        guard let engine else {
            isPlaying = false
            return false
        }
        #if os(macOS)
        claimExclusiveOutputIfRequested()
        #endif
        applySpatialAudioConfiguration()
        if !engine.isRunning {
            flushEffectChain()
            do { try engine.start() } catch {
                plog("Failed to start engine: \(error)")
                isPlaying = false
                return false
            }
        }
        var started = startPlayerNode(playerNode)
        if !started, !engine.isRunning {
            // The graph stopped between the start above and the node start.
            // The audio is still scheduled on the node, so bring the engine
            // back once before giving up on this song.
            flushEffectChain()
            do { try engine.start() } catch {
                plog("Failed to restart engine after a rejected node start: \(error)")
                isPlaying = false
                playbackClockReadsSuspended = true
                return false
            }
            started = startPlayerNode(playerNode)
        }
        isPlaying = started && engine.isRunning
        playbackClockReadsSuspended = !isPlaying
        return isPlaying
    }

    func pause() {
        cancelTransportFade(restoreVolume: true)
        pauseImmediately()
    }

    /// A short Range refill must keep the render graph alive in the
    /// background, while the paused node preserves its sample position.
    func pauseForBuffering() {
        cancelTransportFade(restoreVolume: true)
        cancelEngineIdleShutdown()
        #if os(macOS)
        cancelExclusiveOutputIdleRelease()
        #endif
        pauseImmediately(releasingHardware: false)
    }

    /// Manual transport pauses use a short, cancellable envelope so a quick
    /// Play/Pause reversal never leaves a stale task muting or pausing the new
    /// command. The node's program volume (including ReplayGain) is restored
    /// while paused and reused as the target of the next fade-in.
    func pauseWithFade() {
        guard supportsTransportGainFade, isActuallyPlaying, playerNode != nil else {
            pause()
            return
        }

        let targetVolume = transportFadeRestoreVolume ?? primaryNodeGain
        let startVolume = primaryNodeGain
        cancelTransportFade(restoreVolume: false)
        transportFadeRestoreVolume = targetVolume
        transportFadeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for step in 1...Self.transportFadeStepCount {
                do {
                    try await Task.sleep(for: Self.transportFadeStepDuration)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                let progress = Float(step) / Float(Self.transportFadeStepCount)
                self.applyPrimaryNodeGain(startVolume * Self.fadeOutGain(at: progress))
            }
            guard !Task.isCancelled else { return }
            self.pauseImmediately()
            // ReplayGain may have landed mid-fade and moved the target.
            self.applyPrimaryNodeGain(self.transportFadeRestoreVolume ?? targetVolume)
            self.transportFadeRestoreVolume = nil
            self.transportFadeTask = nil
        }
    }

    private func pauseImmediately(releasingHardware: Bool = true) {
        playbackClockReadsSuspended = true
        if usesAirPlaySampleBufferBackend {
            sampleBufferBackend?.pause()
            isPlaying = false
            return
        }
        playerNode?.pause()
        crossfadePlayerNode?.pause()
        if releasingHardware { scheduleEngineIdleShutdown() }
        #if os(macOS)
        if releasingHardware { scheduleExclusiveOutputIdleRelease() }
        #endif
        isPlaying = false
    }

    @discardableResult
    func resume() -> Bool {
        cancelTransportFade(restoreVolume: true)
        return resumeImmediately()
    }

    /// Starts prepared local audio at the current transport volume and eases
    /// back to the program volume. Reversing a fade-out continues from its
    /// current level instead of producing a gain jump.
    @discardableResult
    func resumeWithFade() -> Bool {
        if !supportsTransportGainFade { return resume() }
        let wasPlaying = isActuallyPlaying
        let currentVolume = primaryNodeGain
        let targetVolume = transportFadeRestoreVolume ?? currentVolume
        cancelTransportFade(restoreVolume: false)
        let startVolume: Float = wasPlaying ? currentVolume : 0
        applyPrimaryNodeGain(startVolume)

        guard resumeImmediately() else {
            applyPrimaryNodeGain(targetVolume)
            return false
        }

        transportFadeRestoreVolume = targetVolume
        transportFadeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for step in 1...Self.transportFadeStepCount {
                do {
                    try await Task.sleep(for: Self.transportFadeStepDuration)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                let progress = Float(step) / Float(Self.transportFadeStepCount)
                let liveTarget = self.transportFadeRestoreVolume ?? targetVolume
                self.applyPrimaryNodeGain(startVolume
                    + (liveTarget - startVolume) * Self.fadeInGain(at: progress))
            }
            guard !Task.isCancelled else { return }
            self.applyPrimaryNodeGain(self.transportFadeRestoreVolume ?? targetVolume)
            self.transportFadeRestoreVolume = nil
            self.transportFadeTask = nil
        }
        return true
    }

    @discardableResult
    private func resumeImmediately() -> Bool {
        cancelEngineIdleShutdown()
        if usesAirPlaySampleBufferBackend {
            let rate: Float = outputMode == .effects ? SpokenWordPlaybackRatePolicy.clampedEngineRate(playbackRate, isSpokenWord: playbackIsSpokenWord) : 1
            isPlaying = sampleBufferBackend?.resume(rate: rate, isSpokenWord: playbackIsSpokenWord) ?? false
            playbackClockReadsSuspended = !isPlaying
            return isPlaying
        }
        #if os(macOS)
        claimExclusiveOutputIfRequested()
        #endif
        applySpatialAudioConfiguration()
        if let engine, !engine.isRunning {
            flushEffectChain()
            do { try engine.start() } catch {
                plog("Failed to restart engine after interruption: \(error)")
                isPlaying = false
                return false
            }
        }
        guard let engine, engine.isRunning else {
            isPlaying = false
            return false
        }
        startPlayerNode(playerNode)
        if (crossfadePlayerNode?.volume ?? 0) > 0 {
            startPlayerNode(crossfadePlayerNode)
        }
        isPlaying = playerNode?.isPlaying ?? false
        playbackClockReadsSuspended = !isPlaying
        return isPlaying
    }

    func stopPlayback() {
        // A seek or song change: the karaoke stem lock and the vocal
        // remover's delay line both belong to the old position.
        karaokeControl.markDiscontinuity()
        notifyMusicHapticsLifecycle(.discontinuity)
        cancelTransportFade(restoreVolume: true)
        playbackClockReadsSuspended = true
        nodeRegistry.resetTimeline(for: .primary)
        sampleTimeOffset = 0
        timelineOrigin = 0
        primarySmartSpeedSkippedDuration = 0
        if usesAirPlaySampleBufferBackend {
            sampleBufferBackend?.stopAndFlush()
            isPlaying = false
            return
        }
        playerNode?.stop()
        playerNode?.reset()
        isPlaying = false
        #if os(macOS)
        scheduleExclusiveOutputIdleRelease()
        #endif
    }

    /// Restart the engine and player node if they were stopped (e.g. by a configuration change).
    @discardableResult
    func restartIfNeeded() -> Bool {
        cancelEngineIdleShutdown()
        if usesAirPlaySampleBufferBackend { return resumeImmediately() }
        guard let engine else {
            isPlaying = false
            return false
        }
        #if os(macOS)
        claimExclusiveOutputIfRequested()
        #endif
        if !engine.isRunning {
            do {
                applySpatialAudioConfiguration()
                flushEffectChain()
                try engine.start()
            } catch {
                plog("Failed to restart engine: \(error)")
                isPlaying = false
                return false
            }
        }
        startPlayerNode(playerNode)
        isPlaying = engine.isRunning && (playerNode?.isPlaying ?? false)
        playbackClockReadsSuspended = !isPlaying
        return isPlaying
    }

    /// Prevents lifecycle callbacks from sampling a render clock whose engine
    /// may already have been stopped by AVFAudio. A successful play/resume
    /// re-enables reads after the node is running again.
    func suspendPlaybackClockReads() {
        playbackClockReadsSuspended = true
    }

    // MARK: - Spatial Audio

    func configureSpatialAudio(enabled: Bool, headTrackingEnabled: Bool) {
        let allowEffects = outputMode == .effects
        spatialAudioEnabled = allowEffects && enabled
        let shouldTrack = spatialAudioEnabled && headTrackingEnabled
        let trackingChanged = spatialHeadTrackingEnabled != shouldTrack
        spatialHeadTrackingEnabled = shouldTrack
        applySpatialAudioConfiguration()
        if trackingChanged { updateSpatialHeadTracking() }
    }

    private func applySpatialAudioConfiguration() {
        guard let environmentNode else { return }

        environmentNode.outputType = spatialAudioEnabled ? .headphones : .auto
        environmentNode.listenerPosition = AVAudio3DPoint(x: 0, y: 0, z: 0)
        environmentNode.distanceAttenuationParameters.referenceDistance = 1
        environmentNode.distanceAttenuationParameters.maximumDistance = 4
        environmentNode.distanceAttenuationParameters.rolloffFactor = 0
        environmentNode.reverbParameters.enable = false

        configureSpatialSource(playerNode)
        configureSpatialSource(crossfadePlayerNode)
    }

    private func configureSpatialSource(_ node: AVAudioPlayerNode?) {
        guard let node else { return }

        node.position = AVAudio3DPoint(x: 0, y: 0, z: -1)
        node.sourceMode = spatialAudioEnabled ? .pointSource : .bypass
        node.renderingAlgorithm = spatialAudioEnabled ? .HRTFHQ : .stereoPassThrough
    }

    private func updateSpatialHeadTracking() {
        guard isPlaying, spatialHeadTrackingEnabled else {
            stopSpatialHeadTracking()
            return
        }
        if let manager = headphoneMotionManager {
            if !manager.isDeviceMotionAvailable { stopSpatialHeadTracking() }
            return
        }
        guard let manager = makeHeadphoneMotionManager(), manager.isDeviceMotionAvailable else { return }
        headphoneMotionManager = manager
        manager.startDeviceMotionUpdates(to: .main) { [weak self, weak manager] motion, error in
            MainActor.assumeIsolated {
                guard let self, let manager, self.headphoneMotionManager === manager else { return }
                if let motion {
                    self.applyHeadphoneMotion(motion)
                } else if error != nil, !manager.isDeviceMotionActive {
                    self.stopSpatialHeadTracking()
                }
            }
        }
    }

    private func stopSpatialHeadTracking() {
        guard let manager = headphoneMotionManager else { return }
        headphoneMotionManager = nil
        manager.stopDeviceMotionUpdates()
        environmentNode?.listenerAngularOrientation = AVAudio3DAngularOrientation(yaw: 0, pitch: 0, roll: 0)
    }

    private func applyHeadphoneMotion(_ motion: CMDeviceMotion) {
        guard spatialAudioEnabled, spatialHeadTrackingEnabled else { return }

        let attitude = motion.attitude
        let radiansToDegrees = 180.0 / Double.pi
        environmentNode?.listenerAngularOrientation = AVAudio3DAngularOrientation(
            yaw: Float(attitude.yaw * radiansToDegrees),
            pitch: Float(attitude.pitch * radiansToDegrees),
            roll: Float(attitude.roll * radiansToDegrees)
        )
    }

    // MARK: - Crossfade Volume

    /// Set volumes for crossfade transition. The caller passes volumes that
    /// are already scaled by each song's program volume, see
    /// `ReplayGainPolicy.crossfadeVolumes`.
    /// primary: volume of the current playerNode (program volume → 0 while fading out)
    /// crossfade: volume of the crossfade node (0 → program volume while fading in)
    func setCrossfadeVolumes(primary: Float, crossfade: Float) {
        guard outputMode == .effects else { return }
        cancelTransportFade(restoreVolume: true)
        playerNode?.volume = primary
        crossfadePlayerNode?.volume = crossfade
    }

    /// Swap primary and crossfade player nodes after a crossfade completes.
    /// `programVolume` is the incoming song's steady-state volume. The ramp has
    /// already landed there, so the swap itself changes nothing audible.
    func swapPlayerNodes(programVolume: Float) {
        let temp = playerNode
        playerNode = crossfadePlayerNode
        crossfadePlayerNode = temp
        nodeRegistry.swapRoles()
        sampleTimeOffset = 0
        timelineOrigin = crossfadeTimelineOrigin
        crossfadeTimelineOrigin = 0

        // Reset the now-inactive crossfade node
        nodeRegistry.resetTimeline(for: .crossfade)
        crossfadePlayerNode?.stop()
        crossfadePlayerNode?.reset()
        crossfadePlayerNode?.volume = 0

        // The incoming song keeps the volume the ramp faded it in to.
        primaryProgramVolume = programVolume
        playerNode?.volume = programVolume
    }

    /// A paused AVAudioEngine freezes its whole render graph. The spatial
    /// environment, the EQ / compressor / reverb chain and the time-pitch node
    /// each hold the tail of whatever was playing, and restarting the engine
    /// pushes that stale tail to the output before any new audio — heard as a
    /// glitch when Play resumes, and as a fragment of the previous song when a
    /// new one starts from a paused transport. Clearing those buffers while the
    /// graph is silent is what keeps the next start clean.
    ///
    /// In high-fidelity direct mode, flush `eqNode` when the 64-bit processor
    /// is attached, and return before touching `mainMixerNode` so a mixer is
    /// never spliced into the direct path.
    private func flushEffectChain() {
        guard let engine else { return }
        eqNode?.reset()
        guard outputMode == .effects else { return }
        environmentNode?.reset()
        playerMixer?.reset()
        compressorNode?.reset()
        reverbNode?.reset()
        reverbDryMixer?.reset()
        reverbWetMixer?.reset()
        reverbOutputMixer?.reset()
        timePitchProcessor?.reset()
        varispeedNode?.reset()
        #if os(iOS)
        hapticsTapMixer?.reset()
        #endif
        karaokeVocalNode?.reset()
        engine.mainMixerNode.reset()
    }

    /// Keeps the graph running briefly across a transport pause, then releases
    /// the hardware. Within the window a resume reuses the live graph; after
    /// it every start flushes the effect chain first, so the stale tail never
    /// reaches the output either way.
    private func scheduleEngineIdleShutdown() {
        cancelEngineIdleShutdown()
        engineIdleShutdownTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: Self.engineIdleShutdownDelay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.engineIdleShutdownTask = nil
            // A transport that came back to life owns the graph again.
            guard !self.isPlaying, self.playerNode?.isPlaying != true else { return }
            self.stopSpatialHeadTracking()
            self.engine?.pause()
            self.flushEffectChain()
        }
    }

    /// Tears down an idle paused `AVAudioEngine` graph after long pauses or
    /// memory pressure so AUAudioUnit render buffers are returned to the system.
    func releaseIdleGraphIfStopped() {
        guard isSetUp, !isPlaying, playerNode?.isPlaying != true, keepAlivePlayerNode == nil else { return }
        tearDownGraph()
    }

    private func cancelEngineIdleShutdown() {
        engineIdleShutdownTask?.cancel()
        engineIdleShutdownTask = nil
    }

    func cancelTransportFade(restoreVolume: Bool) {
        transportFadeTask?.cancel()
        transportFadeTask = nil
        if restoreVolume, let targetVolume = transportFadeRestoreVolume {
            applyPrimaryNodeGain(targetVolume)
        }
        transportFadeRestoreVolume = nil
    }

    private static func fadeInGain(at progress: Float) -> Float {
        let clamped = max(0, min(progress, 1))
        return clamped * clamped * (3 - 2 * clamped)
    }

    private static func fadeOutGain(at progress: Float) -> Float {
        1 - fadeInGain(at: progress)
    }

    // MARK: - Time Tracking

    var currentTime: TimeInterval? {
        guard let sample = playbackTime(for: playerNode, role: .primary, sampleTimeOffset: sampleTimeOffset) else {
            return nil
        }
        primarySmartSpeedSkippedDuration = sample.smartSpeedSkipped
        return sample.time + timelineOrigin
    }

    /// The incoming node owns the visible song as soon as a crossfade commits,
    /// even though it does not become the primary node until the ramp ends.
    var crossfadeCurrentTime: TimeInterval? {
        playbackTime(for: crossfadePlayerNode, role: .crossfade, sampleTimeOffset: 0)
            .map { $0.time + crossfadeTimelineOrigin }
    }

    private func playbackTime(
        for node: AVAudioPlayerNode?,
        role: PlayerNodeRole,
        sampleTimeOffset: Int64
    ) -> (time: TimeInterval, smartSpeedSkipped: TimeInterval)? {
        let sampleTime: Int64
        let sampleRate: Double
        if usesAirPlaySampleBufferBackend, role == .primary {
            guard !playbackClockReadsSuspended,
                  let backend = sampleBufferBackend,
                  backend.isPlaying,
                  let clock = backend.renderedClockSample() else { return nil }
            sampleTime = clock.sampleTime
            sampleRate = clock.sampleRate
        } else {
            guard let playerTime = playbackClockSample(for: node) else { return nil }
            sampleTime = playerTime.sampleTime
            sampleRate = playerTime.sampleRate
        }
        let (adjustedSampleTime, overflow) = sampleTime.subtractingReportingOverflow(sampleTimeOffset)
        guard !overflow else { return nil }
        let removed = nodeRegistry.smartSpeedRemovedFrames(
            on: role,
            from: max(0, sampleTimeOffset),
            through: sampleTime
        )
        let (sourceFrames, removedOverflow) = adjustedSampleTime.addingReportingOverflow(removed)
        guard !removedOverflow else { return nil }
        let time = Double(sourceFrames) / sampleRate
        let skipped = Double(removed) / sampleRate
        return time.isFinite ? (time, skipped.isFinite ? skipped : 0) : nil
    }

    private func playbackClockSample(for node: AVAudioPlayerNode?) -> AVAudioTime? {
        guard !playbackClockReadsSuspended,
              let engine,
              let node,
              node.engine === engine,
              engine.isRunning,
              node.isPlaying,
              let playerTime = PrimusePlayerTimeForNode(node),
              playerTime.sampleRate.isFinite,
              playerTime.sampleRate > 0,
              node.engine === engine,
              engine.isRunning,
              node.isPlaying else {
            return nil
        }
        return playerTime
    }

    /// Moves the gapless zero point to a previously scheduled final buffer.
    /// This never queries AVFAudio from a completion callback, where the
    /// render graph may already be transitioning to another lifecycle state.
    @discardableResult
    func markTrackBoundary(
        _ boundary: PlaybackTimelineTracker.BoundaryToken?
    ) -> Bool {
        guard let boundary,
              let frameCursor = nodeRegistry.commitBoundary(boundary, on: .primary) else {
            return false
        }
        sampleTimeOffset = frameCursor
        return true
    }

    var volume: Float {
        // The control must retain its value before playback prepares a graph
        // and while an output-device change replaces that graph.
        get { applicationGainIsAvailable ? requestedVolume : 1 }
        set { setVolume(newValue) }
    }

    var applicationGainIsAvailable: Bool {
        if outputMode == .effects { return true }
        #if os(macOS)
        if usesAirPlaySampleBufferBackend { return true }
        guard !usesDSDCarrier else { return false }
        return !isSetUp || directOutputVolumeIsSupported
        #else
        return false
        #endif
    }

    /// 用户设定的音量，不受当前播放图是否施加增益影响。
    ///
    /// `volume` 表达的是「当前播放图这一刻的实际增益」，加不了增益的图（DoP /
    /// DSD 直通）下恒为 1。那个语义只对本地链路成立，而电台、MV、系统回退播放
    /// 各自走独立的 AVPlayer，DLNA 上报的也是用户音量 —— 这些路径读 `volume`
    /// 会在切过一次这种图之后统统跳到满音量。它们要的是这个值。
    var userVolume: Float { requestedVolume }

    func setVolume(_ value: Float, persist: Bool = true) {
        guard value.isFinite else { return }
        let clamped = min(max(value, 0), 1)
        // 值没变就不重新赋值 —— 拖动时每个鼠标事件都赋一次会让所有观察它的
        // 视图白重绘一遍。但图里那一级增益每次都要写：图重建之后它是满格的，
        // 用户把滑块推回原值时同样得写一次，否则那一次拖动像没反应。
        if requestedVolume != clamped { requestedVolume = clamped }
        applyRequestedVolumeToGraph()
        if persist { persistVolume() }
    }

    /// 混响并联两路的音量(线性):干声 √(1−w)、湿声 √w,和 AVAudioUnitReverb 的
    /// wetDryMix = w 逐样本一致。
    var reverbDryGain: Float {
        get { reverbDryMixer?.outputVolume ?? 1 }
        set { reverbDryMixer?.outputVolume = newValue }
    }

    var reverbWetGain: Float {
        get { reverbWetMixer?.outputVolume ?? 0 }
        set { reverbWetMixer?.outputVolume = newValue }
    }

    /// 混响之后那一级的整体增益(线性):开着混响时压掉混响抬高的峰值。
    var reverbHeadroomGain: Float {
        get { reverbOutputMixer?.outputVolume ?? 1 }
        set { reverbOutputMixer?.outputVolume = newValue }
    }

    private func applyRequestedVolumeToGraph() {
        guard isSetUp else { return }
        if usesAirPlaySampleBufferBackend {
            applyVolumeToAirPlaySampleBufferBackend()
            return
        }
        if outputMode == .effects {
            engine?.mainMixerNode.outputVolume = requestedVolume
            return
        }
        #if os(macOS)
        guard !usesDSDCarrier else { return }
        applyDirectOutputVolume(requestedVolume)
        #endif
    }

    /// Continuous slider tracking must not broadcast preference changes on
    /// every pointer event. Commit the latest audible value when tracking ends.
    func persistVolume() {
        guard volumeDefaults.object(forKey: Self.volumeKey) as? Float != requestedVolume else { return }
        volumeDefaults.set(requestedVolume, forKey: Self.volumeKey)
    }

    #if os(iOS)
    /// 打开「应用内音量」时读回上次存的值, 关掉时回到单位增益(存着的值留着, 再打开时接着用)。
    /// 返回切换后的用户音量; 开关没变时返回 nil, 调用方不用再同步电台、MV 这些旁路播放器。
    @discardableResult
    func setApplicationVolumeEnabled(_ enabled: Bool) -> Float? {
        guard applicationVolumeEnabled != enabled else { return nil }
        applicationVolumeEnabled = enabled
        var target: Float = 1
        if enabled, let saved = volumeDefaults.object(forKey: Self.volumeKey) as? Float, saved.isFinite {
            target = min(max(saved, 0), 1)
        }
        setVolume(target, persist: false)
        return target
    }
    #endif

    /// Restore saved volume on setup
    func restoreVolume() {
        #if os(iOS)
        // 默认播放页是系统音量条(`MPVolumeView`):再叠一级应用增益,系统音量条上看到的
        // 和实际响度就对不上了,所以没开「应用内音量」时一直是单位增益。开着时音量条调的就是
        // 这一级,图重建后照用户的值写回去。
        playerNode?.volume = 1
        if applicationVolumeEnabled {
            applyRequestedVolumeToGraph()
            return
        }
        requestedVolume = 1
        if usesAirPlaySampleBufferBackend {
            applyVolumeToAirPlaySampleBufferBackend()
        } else if outputMode == .effects {
            engine?.mainMixerNode.outputVolume = 1
        }
        #else
        if outputMode != .effects { playerNode?.volume = 1 }
        applyRequestedVolumeToGraph()
        #endif
    }

    /// 给 visualizer 挂 tap 的节点。效果图取 mainMixerNode ── 输出前最后一站,
    /// 挂 tap 拿到的 buffer 已经过 EQ / compressor / reverb / volume,跟 user 实际
    /// 听到的一致。高保真直通图没有混音器(访问 mainMixerNode 会让 AVAudioEngine
    /// 凭空创建并接线),改取主播放节点的输出:直通时那就是送去硬件的原样信号。
    /// nil 表示 engine 还没 setup,visualizer 直接 stop。
    var visualizerTapNode: AVAudioNode? {
        if outputMode == .effects {
            return effectsMainMixer
        }
        return eqNode ?? playerNode
    }

    /// 效果图的主混音器;高保真直通图没有混音器,返回 nil。
    var effectsMainMixer: AVAudioMixerNode? {
        outputMode == .effects ? engine?.mainMixerNode : nil
    }

    /// 让 visualizer 拿到底层 engine 自己 install/remove tap。
    var engineForVisualizer: AVAudioEngine? {
        engine
    }

    func diagnosticInfo() -> String {
        if usesAirPlaySampleBufferBackend, let backend = sampleBufferBackend {
            return "mode=\(outputMode.rawValue) \(backend.diagnosticSummary())"
        }
        let engRunning = engine?.isRunning ?? false
        let playerPlaying = playerNode?.isPlaying ?? false
        let playerVol = playerNode?.volume ?? -1
        let crossVol = crossfadePlayerNode?.volume ?? -1
        // mainMixerNode does not exist in the direct high-fidelity graph.
        // Merely accessing the property asks AVAudioEngine to create/connect
        // it, which conflicts with the player's existing output connection.
        let mainVol: Float = outputMode == .effects
            ? (engine?.mainMixerNode.outputVolume ?? -1)
            : (applicationGainIsAvailable ? requestedVolume : 1)
        let hasTime = playerNode.map { PrimusePlayerNodeHasRenderTime($0) } ?? false
        return "mode=\(outputMode.rawValue) eng=\(engRunning) player=\(playerPlaying) pVol=\(playerVol) cVol=\(crossVol) mainVol=\(mainVol) hasRenderTime=\(hasTime)"
    }

    func scheduleBufferStream(_ stream: AudioBufferStream) async throws {
        for try await buffer in stream {
            scheduleBuffer(buffer)
        }
    }
}
