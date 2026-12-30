import AVFoundation
#if os(macOS)
import CoreAudio
#endif
import CoreMedia
import Foundation
import PrimuseKit

extension AudioEngine {
    // MARK: - Playback Rate & Varispeed

    /// True when the local effects graph is currently stretching time and pitch together via `AVAudioUnitVarispeed`.
    var isVarispeedActive: Bool {
        outputMode == .effects && varispeedEnabled && varispeedNode != nil && VarispeedPolicy.isActiveRate(playbackRate)
    }

    /// The built effects graph does not carry the optional nodes the settings now ask for
    /// (`graphIncludesVarispeedUnit` / `graphIncludesHapticsTap`); `configure` rebuilds it.
    var effectsGraphExtrasNeedRebuild: Bool {
        guard isSetUp, outputMode == .effects else { return false }
        #if os(iOS)
        if (hapticsTapMixer != nil) != graphIncludesHapticsTap { return true }
        #endif
        return (varispeedNode != nil) != graphIncludesVarispeedUnit
    }

    /// Simultaneously updates playback rate, content type, user key shift, and Varispeed mode
    /// so `PlaybackTimePitchProcessor` and `AVAudioUnitVarispeed` never multiply rates.
    func applyPlaybackRate(
        _ rate: Float,
        userPitchCents: Float = 0,
        isSpokenWord: Bool = false,
        varispeedEnabled: Bool = false
    ) {
        let previousRate = playbackRate
        let previousVarispeed = self.varispeedEnabled
        playbackRate = SpokenWordPlaybackRatePolicy.clampedEngineRate(rate, isSpokenWord: isSpokenWord)
        self.userPitchCents = userPitchCents
        playbackIsSpokenWord = isSpokenWord
        self.varispeedEnabled = varispeedEnabled && !isSpokenWord
        applyPitchToGraph()
        if usesAirPlaySampleBufferBackend { applyRateToAirPlaySampleBufferBackend() }
        if abs(previousRate - playbackRate) >= VarispeedPolicy.unityTolerance || previousVarispeed != self.varispeedEnabled {
            notifyMusicHapticsLifecycle(.rateChanged)
        }
    }

    // MARK: - Karaoke

    /// 效果图里有没有挂上人声消除单元(高保真直通图没有)。
    var supportsKaraokeVocalReduction: Bool {
        outputMode == .effects && karaokeVocalNode != nil
    }

    /// 升降调只作用在播放图上; 麦克风走自己的引擎, 不会被一起变调。
    func applyKaraokePitch(cents: Float) {
        karaokePitchCents = cents
        applyPitchToGraph()
    }

    /// 播放速度旁的整体升降调。有声内容、电台由调用方传 0。
    func applyUserPitch(cents: Float) {
        userPitchCents = cents
        applyPitchToGraph()
    }

    var combinedPitchCents: Float {
        PlaybackPitchPolicy.combinedCents(userCents: userPitchCents, karaokeCents: karaokePitchCents)
    }

    /// Enforces mutual exclusion between pitch-preserving time stretching (`PlaybackTimePitchProcessor`)
    /// and linked speed/pitch stretching (`AVAudioUnitVarispeed`) so rates never multiply.
    func applyPitchToGraph() {
        guard outputMode == .effects else { return }
        let safeRate = SpokenWordPlaybackRatePolicy.clampedEngineRate(playbackRate, isSpokenWord: playbackIsSpokenWord)

        // Until the graph is rebuilt with the varispeed unit, keep the requested speed through
        // time stretching so the clock rate published for progress and lyrics stays true.
        if varispeedEnabled && !playbackIsSpokenWord, let varispeed = varispeedNode {
            // Keep timePitchProcessor at 1.0x rate (only applying karaoke stage key shift if active).
            timePitchProcessor?.apply(
                rate: 1.0,
                pitchCents: karaokePitchCents,
                isSpokenWord: false
            )
            if VarispeedPolicy.isActiveRate(safeRate) {
                if varispeed.bypass {
                    varispeed.reset()
                }
                varispeed.rate = safeRate
                varispeed.bypass = false
            } else {
                varispeed.rate = 1.0
                varispeed.bypass = true
            }
        } else {
            // Disable varispeed first so rates can never multiply across the handoff.
            if let varispeed = varispeedNode {
                varispeed.rate = 1.0
                varispeed.bypass = true
            }
            timePitchProcessor?.apply(
                rate: safeRate,
                pitchCents: combinedPitchCents,
                isSpokenWord: playbackIsSpokenWord
            )
        }
    }

    /// 渲染 → 扬声器的延迟, 录音对齐人声时要补上。
    var outputPresentationLatency: TimeInterval {
        engine?.outputNode.presentationLatency ?? 0
    }

    /// 录音时抓伴奏: 变调之后、主音量之前, 所以录下来的电平不跟音量滑块走。
    /// 可视化已经占了 mainMixer 的 tap, 同一个总线只能挂一个。
    var karaokeRecordingTapNode: AVAudioNode? {
        outputMode == .effects ? timePitchProcessor?.spectralNode : nil
    }

    // MARK: - Output Route Capabilities

    #if os(macOS)
    static func nominalSampleRate(deviceID: AudioDeviceID) -> Double {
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

    static func availableNominalSampleRates(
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

    static func transportType(deviceID: AudioDeviceID) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport) == noErr ? transport : nil
    }

    static func isAirPlayOutput(deviceID: AudioDeviceID) -> Bool {
        transportType(deviceID: deviceID) == kAudioDeviceTransportTypeAirPlay
    }

    static func isSystemManagedWirelessOutput(deviceID: AudioDeviceID) -> Bool {
        guard let transport = transportType(deviceID: deviceID) else { return false }
        return transport == kAudioDeviceTransportTypeAirPlay
            || transport == kAudioDeviceTransportTypeBluetooth
            || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    /// 供 AVPlayer 绑定与引擎一致的输出设备；跟随系统输出时为 nil。
    var avPlayerOutputDeviceUniqueID: String? {
        followsSystemOutput ? nil : selectedOutputDeviceUID
    }
    #endif

    var outputRouteIsAirPlay: Bool {
        #if os(iOS)
        return AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
        #elseif os(macOS)
        return isTargetOutputRouteAirPlay
        #else
        return false
        #endif
    }

    var outputRouteSampleRateIsSystemManaged: Bool {
        #if os(iOS)
        let session = AudioSessionManager.shared
        return session.outputRouteIsSystemManagedWireless || session.outputRouteIsBuiltIn
        #elseif os(macOS)
        return effectiveOutputDeviceID.map(Self.isSystemManagedWirelessOutput(deviceID:)) ?? false
        #else
        return false
        #endif
    }

    /// 只记端口类型，不记设备名称或 UID。系统读数、播放页上一次读数和播放图格式可能暂时不同。
    var sampleRateRouteDiagnostic: String {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let ports = session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
        let route = "iOS ports=[\(ports)] preferredHz=\(session.preferredSampleRate)"
        #elseif os(macOS)
        let transport: String
        switch effectiveOutputDeviceID.flatMap({ Self.transportType(deviceID: $0) }) {
        case kAudioDeviceTransportTypeBuiltIn: transport = "builtIn"
        case kAudioDeviceTransportTypeAirPlay: transport = "airPlay"
        case kAudioDeviceTransportTypeBluetooth: transport = "bluetooth"
        case kAudioDeviceTransportTypeBluetoothLE: transport = "bluetoothLE"
        case kAudioDeviceTransportTypeUSB: transport = "usb"
        case kAudioDeviceTransportTypeHDMI: transport = "hdmi"
        case nil: transport = "unknown"
        default: transport = "other"
        }
        let route = "macOS transport=\(transport) followsSystem=\(followsSystemOutput)"
        #else
        let route = "other"
        #endif
        return "\(route) systemHz=\(currentHardwareSampleRate) observedHz=\(observedOutputSampleRate) graphHz=\(outputFormat?.sampleRate ?? 0)"
    }

    // MARK: - AirPlay 2 Sample-Buffer Backend Integration

    func makeAirPlaySampleBufferBackend() throws -> (backend: AirPlaySampleBufferBackend, format: AVAudioFormat) {
        let resolvedRate = AirPlayBufferedPlaybackPolicy.sampleRate(source: nil, hardware: currentHardwareSampleRate)
        let channels: AVAudioChannelCount = outputMode == .highFidelity
            ? max(1, directSourceFormat?.channelCount ?? 2)
            : 2
        guard let format = AVAudioFormat.standardFloatPCM(sampleRate: resolvedRate, channels: channels) else {
            throw NSError(domain: "PrimuseAudioEngine", code: 10)
        }
        let backend = AirPlaySampleBufferBackend(
            channelCount: channels,
            onNeedsRecovery: { [weak self] backend, flushTime, reason in
                Task { @MainActor [weak self] in
                    guard self?.sampleBufferBackend === backend else { return }
                    self?.onSampleBufferBackendNeedsRecovery?(flushTime, reason)
                }
            },
            onFailure: { [weak self] backend, error in
                Task { @MainActor [weak self] in
                    guard self?.sampleBufferBackend === backend else { return }
                    self?.onSampleBufferBackendFailed?(error)
                }
            }
        )
        #if os(macOS)
        backend.setAudioOutputDeviceUniqueID(avPlayerOutputDeviceUniqueID)
        #endif
        plog("📡 AirPlay 2 sample-buffer backend ready deviceHz=\(Int(resolvedRate)) ch=\(channels) mode=\(outputMode.rawValue)")
        return (backend, format)
    }

    func applyVolumeToAirPlaySampleBufferBackend() {
        guard let backend = sampleBufferBackend else { return }
        let userGain: Float
        #if os(iOS)
        userGain = applicationVolumeEnabled ? userVolume : 1
        #else
        userGain = userVolume
        #endif
        let split = AirPlayBufferedPlaybackPolicy.gainSplit(
            userVolume: userGain,
            programVolume: usesDSDCarrier ? 1 : primaryProgramVolume
        )
        backend.setVolume(rendererVolume: split.rendererVolume, sampleScale: split.sampleScale)
    }

    // MARK: - High-Fidelity Direct Processor & Program Gain Helpers

    var isDirectProcessingBypassed: Bool {
        usesDSDCarrier || directProcessorFormatUnsupported
    }

    /// Mixer-free `AVAudioPlayerNode -> outputNode` graphs ignore `playerNode.volume`
    /// (`AVAudioMixing` gain lives on the downstream mixer). Only run transport gain
    /// ramps when an active mixer or 64-bit direct processor can actually scale audio;
    /// plain High-Fidelity Direct pauses/resumes immediately without a dead delay.
    var supportsTransportGainFade: Bool {
        guard !usesDSDCarrier, !usesAirPlaySampleBufferBackend else { return false }
        #if os(macOS)
        if usesCoreAudioDirectBackend { return coreAudioDirectBackend != nil }
        #endif
        if outputMode == .highFidelity {
            return eqNode?.auAudioUnit is ParametricEqualizerUnit
        }
        return playerNode != nil
    }

    static func canAttachDirectProcessor(for format: AVAudioFormat) -> Bool {
        format.commonFormat == .pcmFormatFloat32
            && !format.isInterleaved
            && format.channelCount > 0
            && format.channelCount <= 8
    }

    var primaryNodeGain: Float {
        if outputMode == .highFidelity {
            if !usesDSDCarrier, let unit = eqNode?.auAudioUnit as? ParametricEqualizerUnit {
                return Float(unit.mailbox.programGain)
            }
            return 1
        }
        return playerNode?.volume ?? 1
    }

    func applyPrimaryNodeGain(_ linear: Float) {
        if outputMode == .highFidelity {
            if !usesDSDCarrier, let unit = eqNode?.auAudioUnit as? ParametricEqualizerUnit {
                unit.mailbox.setProgramGain(Double(linear))
            } else {
                playerNode?.volume = 1
            }
            return
        }
        playerNode?.volume = linear
    }

    func applyProgramVolume(_ volume: Float) {
        let canApplyProgramGain = !isDirectProcessingBypassed
            && (outputMode == .effects || usesAirPlaySampleBufferBackend || eqNode != nil)
        let linear = canApplyProgramGain && volume.isFinite ? max(0, volume) : 1
        primaryProgramVolume = linear
        if usesAirPlaySampleBufferBackend {
            applyVolumeToAirPlaySampleBufferBackend()
            return
        }
        if transportFadeTask != nil {
            transportFadeRestoreVolume = linear
        } else {
            applyPrimaryNodeGain(linear)
        }
    }

    func resetPlayerVolume() {
        cancelTransportFade(restoreVolume: false)
        primaryProgramVolume = 1
        if usesAirPlaySampleBufferBackend { applyVolumeToAirPlaySampleBufferBackend() }
        applyPrimaryNodeGain(1.0)
    }

    func restorePrimaryProgramVolume() {
        cancelTransportFade(restoreVolume: false)
        if usesAirPlaySampleBufferBackend { applyVolumeToAirPlaySampleBufferBackend() }
        applyPrimaryNodeGain(primaryProgramVolume)
    }

    func applyRateToAirPlaySampleBufferBackend() {
        guard let backend = sampleBufferBackend else { return }
        let rate: Float = outputMode == .effects ? SpokenWordPlaybackRatePolicy.clampedEngineRate(playbackRate, isSpokenWord: playbackIsSpokenWord) : 1
        backend.setPlaybackRate(rate, isSpokenWord: playbackIsSpokenWord)
    }

    #if os(macOS)
    func syncAirPlaySampleBufferOutputDevice() {
        sampleBufferBackend?.setAudioOutputDeviceUniqueID(avPlayerOutputDeviceUniqueID)
    }
    #endif
}

/// Thread-safe AirPlay 2 Enhanced Buffering backend built on `AVSampleBufferAudioRenderer`
/// and `AVSampleBufferRenderSynchronizer`. Receives decoded `AVAudioPCMBuffer` chunks from
/// `PlayerNodeRegistry`, packs them into owned interleaved Float32 `CMSampleBuffer`s with
/// exact sample-clock PTS, and manages backpressure, `.dataPlayedBack` completion callbacks,
/// and automatic-flush recovery.
final class AirPlaySampleBufferBackend: DirectAudioOutputBackend, @unchecked Sendable {
    private struct SampleBufferBox: @unchecked Sendable {
        let buffer: CMSampleBuffer
        let sampleRate: Double
        let generation: UInt64
    }

    private struct PendingCompletion {
        let endFrame: Int64
        let generation: UInt64
        let handler: @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void
    }

    private let channelCount: AVAudioChannelCount
    private let timescale = AirPlayBufferedPlaybackPolicy.timelineTimescale
    private let renderer = AVSampleBufferAudioRenderer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let queue = DispatchQueue(label: "com.primuse.airplay-sample-buffer", qos: .userInitiated)
    private let stateLock = NSLock()

    private let onNeedsRecovery: @Sendable (AirPlaySampleBufferBackend, TimeInterval?, String) -> Void
    private let onFailure: @Sendable (AirPlaySampleBufferBackend, Error?) -> Void

    private var formatDescription: CMAudioFormatDescription?
    private var formatRate: Double = 0
    private var failedRate: Double?
    private var statusObserver: NSKeyValueObservation?
    var hasFailed: Bool { stateLock.withLock { failed } }

    func takeFailedRate() -> Double? {
        stateLock.withLock {
            defer { failedRate = nil }
            return failedRate
        }
    }

    private var sampleScale: Float = 1
    private var timelineGeneration: UInt64 = 1
    private var pendingCompletions: [PendingCompletion] = []
    private var isPlayingState = false
    private var hasStarted = false
    private var isTornDown = false
    private var failed = false

    // Accessed strictly on `queue`.
    private var stagedBuffers: [SampleBufferBox] = []
    private var lastEnqueuedRate: Double = 0
    private var isRequestingMediaData = false

    // Accessed on init/tearDown/MainActor.
    private var periodicTimeObserver: Any?
    private var notificationObservers: [NSObjectProtocol] = []
    private var configuredTimePitchAlgorithm: AVAudioTimePitchAlgorithm
    #if os(macOS)
    private var configuredOutputDeviceUID: String?
    #endif

    var isPlaying: Bool {
        stateLock.withLock { isPlayingState && !isTornDown && !failed }
    }

    init(
        channelCount: AVAudioChannelCount,
        onNeedsRecovery: @escaping @Sendable (AirPlaySampleBufferBackend, TimeInterval?, String) -> Void,
        onFailure: @escaping @Sendable (AirPlaySampleBufferBackend, Error?) -> Void
    ) {
        self.channelCount = max(1, channelCount)
        self.onNeedsRecovery = onNeedsRecovery
        self.onFailure = onFailure
        self.configuredTimePitchAlgorithm = renderer.audioTimePitchAlgorithm

        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        _ = PrimuseSampleBufferAttachRenderer(synchronizer, renderer)
        statusObserver = renderer.observe(\.status) { [weak self] _, _ in
            self?.queue.async { [weak self] in
                guard let self, self.renderer.status == .failed else { return }
                self.failOnQueue(self.renderer.error, at: self.lastEnqueuedRate)
            }
        }

        periodicTimeObserver = synchronizer.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.05, preferredTimescale: 600),
            queue: queue
        ) { [weak self] time in
            self?.handlePeriodicTick(time)
        }

        let center = NotificationCenter.default
        notificationObservers.append(center.addObserver(
            forName: PrimuseSampleBufferWasFlushedAutomaticallyNotification(),
            object: renderer,
            queue: nil
        ) { [weak self] notification in
            let seconds = PrimuseSampleBufferFlushTimeSeconds(notification)
            self?.handleAutomaticFlush(flushTimeSeconds: seconds.isFinite ? seconds : nil)
        })
        notificationObservers.append(center.addObserver(
            forName: PrimuseSampleBufferOutputConfigurationDidChangeNotification(),
            object: renderer,
            queue: nil
        ) { [weak self] _ in
            self?.handleOutputConfigurationDidChange()
        })
        notificationObservers.append(center.addObserver(
            forName: AVSampleBufferRenderSynchronizer.rateDidChangeNotification,
            object: synchronizer,
            queue: nil
        ) { [weak self] _ in
            self?.handleSynchronizerRateDidChange()
        })
    }

    deinit {
        tearDown()
    }

    #if os(macOS)
    func setAudioOutputDeviceUniqueID(_ uid: String?) {
        queue.async { [weak self] in
            guard let self else { return }
            let tornDown = self.stateLock.withLock { self.isTornDown }
            guard !tornDown, self.configuredOutputDeviceUID != uid else { return }
            self.configuredOutputDeviceUID = uid
            self.renderer.audioOutputDeviceUniqueID = uid
        }
    }
    #endif

    func setVolume(rendererVolume: Float, sampleScale: Float) {
        let clampedVolume = rendererVolume.isFinite ? min(max(rendererVolume, 0), 1) : 1
        let clampedScale = sampleScale.isFinite ? max(1, sampleScale) : 1
        stateLock.withLock { self.sampleScale = clampedScale }
        queue.async { [weak self] in
            guard let self else { return }
            let tornDown = self.stateLock.withLock { self.isTornDown }
            guard !tornDown else { return }
            self.renderer.volume = clampedVolume
        }
    }

    func setPlaybackRate(_ rate: Float, isSpokenWord: Bool) {
        let safeRate = SpokenWordPlaybackRatePolicy.clampedEngineRate(rate, isSpokenWord: isSpokenWord)
        let algorithm: AVAudioTimePitchAlgorithm = isSpokenWord ? .timeDomain : .spectral
        queue.async { [weak self] in
            guard let self else { return }
            let (tornDown, playing) = self.stateLock.withLock { (self.isTornDown, self.isPlayingState) }
            guard !tornDown else { return }
            if self.configuredTimePitchAlgorithm != algorithm {
                self.configuredTimePitchAlgorithm = algorithm
                self.renderer.audioTimePitchAlgorithm = algorithm
            }
            if playing, abs(self.synchronizer.rate - safeRate) >= 0.001 {
                self.synchronizer.setRate(safeRate, time: .invalid)
            }
        }
    }

    func play(rate: Float, isSpokenWord: Bool) -> Bool {
        let safeRate = SpokenWordPlaybackRatePolicy.clampedEngineRate(rate, isSpokenWord: isSpokenWord)
        let algorithm: AVAudioTimePitchAlgorithm = isSpokenWord ? .timeDomain : .spectral
        return queue.sync {
            let (tornDown, isFailed, alreadyStarted) = stateLock.withLock { (isTornDown, failed, hasStarted) }
            guard !tornDown, !isFailed else { return false }
            if configuredTimePitchAlgorithm != algorithm {
                configuredTimePitchAlgorithm = algorithm
                renderer.audioTimePitchAlgorithm = algorithm
            }
            let startTime: CMTime = alreadyStarted ? .invalid : .zero
            synchronizer.setRate(safeRate, time: startTime)
            stateLock.withLock {
                hasStarted = true
                isPlayingState = true
            }
            return true
        }
    }

    func pause() {
        queue.sync {
            let tornDown = stateLock.withLock { isTornDown }
            guard !tornDown else { return }
            synchronizer.setRate(0, time: .invalid)
            stateLock.withLock { isPlayingState = false }
        }
    }

    func resume(rate: Float, isSpokenWord: Bool = false) -> Bool {
        let safeRate = SpokenWordPlaybackRatePolicy.clampedEngineRate(rate, isSpokenWord: isSpokenWord)
        return queue.sync {
            let (tornDown, isFailed) = stateLock.withLock { (isTornDown, failed) }
            guard !tornDown, !isFailed else { return false }
            synchronizer.setRate(safeRate, time: .invalid)
            stateLock.withLock {
                hasStarted = true
                isPlayingState = true
            }
            return true
        }
    }

    func stopAndFlush() {
        let orphaned = queue.sync { () -> [PendingCompletion] in
            let tornDown = stateLock.withLock { isTornDown }
            if !tornDown {
                synchronizer.setRate(0, time: .zero)
                stopRequestingMediaDataOnQueue()
                PrimuseSampleBufferFlush(renderer)
                stagedBuffers.removeAll(keepingCapacity: false)
            }
            return stateLock.withLock {
                timelineGeneration &+= 1
                isPlayingState = false
                hasStarted = false
                let pending = pendingCompletions
                pendingCompletions.removeAll(keepingCapacity: false)
                return pending
            }
        }
        for entry in orphaned {
            entry.handler(.dataPlayedBack)
        }
    }

    func tearDown() {
        let (shouldTearDown, observers, timeObserver, orphaned) = stateLock.withLock {
            () -> (Bool, [NSObjectProtocol], Any?, [PendingCompletion]) in
            guard !isTornDown else { return (false, [], nil, []) }
            isTornDown = true
            isPlayingState = false
            hasStarted = false
            timelineGeneration &+= 1
            let obs = notificationObservers
            notificationObservers.removeAll(keepingCapacity: false)
            let periodic = periodicTimeObserver
            periodicTimeObserver = nil
            let pending = pendingCompletions
            pendingCompletions.removeAll(keepingCapacity: false)
            return (true, obs, periodic, pending)
        }
        guard shouldTearDown else { return }
        statusObserver?.invalidate()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        if let timeObserver {
            synchronizer.removeTimeObserver(timeObserver)
        }
        queue.sync {
            synchronizer.setRate(0, time: .zero)
            stopRequestingMediaDataOnQueue()
            PrimuseSampleBufferFlush(renderer)
            stagedBuffers.removeAll(keepingCapacity: false)
            PrimuseSampleBufferDetachRenderer(synchronizer, renderer)
        }
        for entry in orphaned {
            entry.handler(.dataPlayedBack)
        }
    }

    func enqueue(
        buffer: AVAudioPCMBuffer,
        startFrame: Int64,
        endFrame: Int64,
        completionHandler: (@Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void)?
    ) {
        let rate = buffer.format.sampleRate
        let (generation, scale, formatDesc, tornDown, isFailed) = stateLock.withLock {
            if formatRate != rate {
                formatRate = rate
                formatDescription = Self.makeFormatDescription(sampleRate: rate, channelCount: channelCount)
            }
            // Release failed packets on flush, after recovery invalidates the old play ID.
            if let completionHandler, !isTornDown {
                pendingCompletions.append(
                    PendingCompletion(endFrame: endFrame, generation: timelineGeneration, handler: completionHandler)
                )
            }
            return (timelineGeneration, sampleScale, formatDescription, isTornDown, failed)
        }
        guard !tornDown else { completionHandler?(.dataPlayedBack); return }
        guard !isFailed else { return }
        guard let formatDesc,
              let sampleBuffer = Self.makeSampleBuffer(
                from: buffer,
                startFrame: startFrame,
                timescale: timescale,
                formatDescription: formatDesc,
                targetChannels: channelCount,
                sampleScale: scale
              ) else {
            queue.async { [weak self] in
                guard let self, self.stateLock.withLock({ self.timelineGeneration == generation }) else { return }
                self.failOnQueue(nil, at: rate)
            }
            return
        }
        let box = SampleBufferBox(buffer: sampleBuffer, sampleRate: rate, generation: generation)
        queue.async { [weak self] in
            self?.enqueueOnQueue(box)
        }
    }

    func renderedClockSample() -> (sampleTime: Int64, sampleRate: Double)? {
        let tornDown = stateLock.withLock { isTornDown || failed }
        guard !tornDown else { return nil }
        let mediaTime = synchronizer.currentTime()
        guard mediaTime.isValid, mediaTime.isNumeric else { return nil }
        let scaled = CMTimeConvertScale(mediaTime, timescale: timescale, method: .default)
        let frame = max(0, scaled.value)
        return (frame, Double(timescale))
    }

    func diagnosticSummary() -> String {
        let (playing, pending, isFailed) = stateLock.withLock {
            (isPlayingState, pendingCompletions.count, failed)
        }
        let seconds = synchronizer.currentTime().seconds
        let t = seconds.isFinite ? String(format: "%.2f", seconds) : "nan"
        return "backend=AVSampleBufferAudioRenderer playing=\(playing) rate=\(synchronizer.rate) t=\(t)s pending=\(pending) failed=\(isFailed)"
    }

    // MARK: - Queue-Serialized Internals

    private func enqueueOnQueue(_ box: SampleBufferBox) {
        let (currentGeneration, tornDown, isFailed) = stateLock.withLock {
            (timelineGeneration, isTornDown, failed)
        }
        guard !tornDown, !isFailed, box.generation == currentGeneration else { return }
        stagedBuffers.append(box)
        drainStagedBuffersOnQueue()
    }

    private func drainStagedBuffersOnQueue() {
        let (currentGeneration, tornDown, isFailed) = stateLock.withLock {
            (timelineGeneration, isTornDown, failed)
        }
        guard !tornDown, !isFailed else {
            stagedBuffers.removeAll(keepingCapacity: false)
            stopRequestingMediaDataOnQueue()
            return
        }
        while let head = stagedBuffers.first {
            if head.generation != currentGeneration {
                stagedBuffers.removeFirst()
                continue
            }
            guard PrimuseSampleBufferIsReadyForMoreMediaData(renderer) else { break }
            stagedBuffers.removeFirst()
            lastEnqueuedRate = head.sampleRate
            var enqueueError: NSError?
            if !PrimuseSampleBufferEnqueue(renderer, head.buffer, &enqueueError) {
                failOnQueue(enqueueError, at: head.sampleRate)
                return
            }
        }
        if !stagedBuffers.isEmpty {
            if !isRequestingMediaData {
                isRequestingMediaData = true
                PrimuseSampleBufferRequestMediaDataWhenReady(renderer, queue) { [weak self] in
                    self?.drainStagedBuffersOnQueue()
                }
            }
        } else {
            stopRequestingMediaDataOnQueue()
        }
    }

    private func failOnQueue(_ error: Error?, at rate: Double) {
        let shouldNotify = stateLock.withLock {
            guard !failed, !isTornDown else { return false }
            failed = true
            failedRate = rate
            isPlayingState = false
            return true
        }
        guard shouldNotify else { return }
        stagedBuffers.removeAll(keepingCapacity: false)
        stopRequestingMediaDataOnQueue()
        plog("⚠️ AirPlay buffer \(rate) Hz failed: \(error?.localizedDescription ?? "unknown")")
        onFailure(self, error)
    }

    private func stopRequestingMediaDataOnQueue() {
        guard isRequestingMediaData else { return }
        isRequestingMediaData = false
        PrimuseSampleBufferStopRequestingMediaData(renderer)
    }

    private func handlePeriodicTick(_ time: CMTime) {
        guard time.isValid, time.isNumeric else { return }
        let currentFrame = max(0, CMTimeConvertScale(time, timescale: timescale, method: .default).value)
        let ready: [PendingCompletion] = stateLock.withLock {
            guard !isTornDown, !failed, !pendingCompletions.isEmpty else { return [] }
            var completed: [PendingCompletion] = []
            while let first = pendingCompletions.first,
                  first.generation == timelineGeneration,
                  first.endFrame <= currentFrame {
                completed.append(pendingCompletions.removeFirst())
            }
            return completed
        }
        for entry in ready {
            entry.handler(.dataPlayedBack)
        }
    }

    private func handleAutomaticFlush(flushTimeSeconds: TimeInterval?) {
        queue.async { [weak self] in
            guard let self else { return }
            let shouldRecover = self.stateLock.withLock { () -> Bool in
                guard !self.isTornDown, !self.failed, self.hasStarted else { return false }
                self.timelineGeneration &+= 1
                return true
            }
            guard shouldRecover else { return }
            self.stopRequestingMediaDataOnQueue()
            PrimuseSampleBufferFlush(self.renderer)
            self.stagedBuffers.removeAll(keepingCapacity: false)
            plog("📡 AirPlay sample-buffer flushed automatically at \(flushTimeSeconds.map { String(format: "%.2fs", $0) } ?? "unknown")")
            self.onNeedsRecovery(self, flushTimeSeconds, "automatic-flush")
        }
    }

    private func handleOutputConfigurationDidChange() {
        queue.async { [weak self] in
            guard let self else { return }
            let shouldRecover = self.stateLock.withLock { !self.isTornDown && self.hasStarted }
            guard shouldRecover else { return }
            plog("📡 AirPlay sample-buffer output configuration changed")
            self.onNeedsRecovery(self, nil, "output-configuration-changed")
        }
    }

    private func handleSynchronizerRateDidChange() {
        let rate = synchronizer.rate
        stateLock.withLock {
            guard !isTornDown else { return }
            if rate <= 0 { isPlayingState = false }
        }
    }

    // MARK: - Packed Interleaved Float32 CMSampleBuffer Construction

    private static func makeFormatDescription(
        sampleRate: Double,
        channelCount: AVAudioChannelCount
    ) -> CMAudioFormatDescription? {
        let bytesPerSample = UInt32(MemoryLayout<Float>.size)
        let bytesPerFrame = bytesPerSample * channelCount
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsFloat | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channelCount,
            mBitsPerChannel: bytesPerSample * 8,
            mReserved: 0
        )
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = switch channelCount {
        case 1: kAudioChannelLayoutTag_Mono
        case 2: kAudioChannelLayoutTag_Stereo
        default: kAudioChannelLayoutTag_DiscreteInOrder | channelCount
        }
        var formatDescription: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: MemoryLayout<AudioChannelLayout>.size,
            layout: &layout,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDescription
        )
        return status == noErr ? formatDescription : nil
    }

    private static func makeSampleBuffer(
        from buffer: AVAudioPCMBuffer,
        startFrame: Int64,
        timescale: CMTimeScale,
        formatDescription: CMAudioFormatDescription,
        targetChannels: AVAudioChannelCount,
        sampleScale: Float
    ) -> CMSampleBuffer? {
        let frameCount = Int(buffer.frameLength)
        let channels = Int(targetChannels)
        let sourceChannels = Int(buffer.format.channelCount)
        guard frameCount > 0, channels > 0, sourceChannels > 0 else { return nil }

        let totalSamples = frameCount * channels
        let byteCount = totalSamples * MemoryLayout<Float>.size
        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        var rawPtr: UnsafeMutablePointer<CChar>?
        var lengthAtOffset = 0
        guard CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: nil,
            dataPointerOut: &rawPtr
        ) == kCMBlockBufferNoErr,
              let rawPtr,
              lengthAtOffset >= byteCount else {
            return nil
        }

        let dst = UnsafeMutableRawPointer(rawPtr).bindMemory(to: Float.self, capacity: totalSamples)
        let applyScale = abs(sampleScale - 1) > 0.0001
        let interleaved = buffer.format.isInterleaved

        func scaled(_ value: Float) -> Float {
            applyScale ? min(max(value * sampleScale, -1), 1) : value
        }

        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            guard let data = buffer.floatChannelData else { return nil }
            if interleaved, sourceChannels == channels {
                let src = data[0]
                if !applyScale {
                    dst.update(from: src, count: totalSamples)
                } else {
                    for i in 0..<totalSamples { dst[i] = min(max(src[i] * sampleScale, -1), 1) }
                }
            } else if !interleaved, channels == 2, sourceChannels >= 2 {
                let left = data[0]
                let right = data[1]
                if !applyScale {
                    for i in 0..<frameCount {
                        dst[i * 2] = left[i]
                        dst[i * 2 + 1] = right[i]
                    }
                } else {
                    for i in 0..<frameCount {
                        dst[i * 2] = min(max(left[i] * sampleScale, -1), 1)
                        dst[i * 2 + 1] = min(max(right[i] * sampleScale, -1), 1)
                    }
                }
            } else if !interleaved {
                for i in 0..<frameCount {
                    for ch in 0..<channels {
                        let srcCh = min(ch, sourceChannels - 1)
                        dst[i * channels + ch] = scaled(data[srcCh][i])
                    }
                }
            } else {
                let src = data[0]
                for i in 0..<frameCount {
                    for ch in 0..<channels {
                        let srcCh = min(ch, sourceChannels - 1)
                        dst[i * channels + ch] = scaled(src[i * sourceChannels + srcCh])
                    }
                }
            }
        case .pcmFormatInt16:
            guard let data = buffer.int16ChannelData else { return nil }
            let inv = Float(1.0 / Double(Int16.max))
            for i in 0..<frameCount {
                for ch in 0..<channels {
                    let srcCh = min(ch, sourceChannels - 1)
                    let raw = interleaved ? data[0][i * sourceChannels + srcCh] : data[srcCh][i]
                    dst[i * channels + ch] = scaled(Float(raw) * inv)
                }
            }
        case .pcmFormatInt32:
            guard let data = buffer.int32ChannelData else { return nil }
            let inv = Float(1.0 / Double(Int32.max))
            for i in 0..<frameCount {
                for ch in 0..<channels {
                    let srcCh = min(ch, sourceChannels - 1)
                    let raw = interleaved ? data[0][i * sourceChannels + srcCh] : data[srcCh][i]
                    dst[i * channels + ch] = scaled(Float(raw) * inv)
                }
            }
        default:
            return nil
        }

        var sampleBuffer: CMSampleBuffer?
        let pts = CMTime(value: startFrame, timescale: timescale)
        let createStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: frameCount,
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        return createStatus == noErr ? sampleBuffer : nil
    }
}
