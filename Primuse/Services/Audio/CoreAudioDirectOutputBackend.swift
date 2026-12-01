#if os(macOS)
import AVFoundation
import CoreAudio
import Foundation
import PrimuseKit
import Synchronization

extension CoreAudioHardwareSampleFormat {
    init?(asbd: AudioStreamBasicDescription) {
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mChannelsPerFrame > 0,
              asbd.mChannelsPerFrame <= 8,
              asbd.mBytesPerFrame > 0 else { return nil }
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let isSignedInt = asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0
        let isInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        let isBigEndian = asbd.mFormatFlags & kAudioFormatFlagIsBigEndian != 0
        let isNonMixable = asbd.mFormatFlags & kAudioFormatFlagIsNonMixable != 0
        let isAlignedHigh = asbd.mFormatFlags & kAudioFormatFlagIsAlignedHigh != 0
        let channels = Int(asbd.mChannelsPerFrame)
        let bytesPerChannel = isInterleaved
            ? Int(asbd.mBytesPerFrame) / channels
            : Int(asbd.mBytesPerFrame)
        guard bytesPerChannel > 0 else { return nil }
        if isInterleaved, bytesPerChannel * channels != Int(asbd.mBytesPerFrame) { return nil }

        let encoding: Encoding
        if isFloat, asbd.mBitsPerChannel == 32, bytesPerChannel == 4 {
            encoding = .float32
        } else if isSignedInt, asbd.mBitsPerChannel == 16, bytesPerChannel == 2 {
            encoding = .signedInt16
        } else if isSignedInt, asbd.mBitsPerChannel == 24, bytesPerChannel == 3 {
            encoding = .signedInt24Packed
        } else if isSignedInt, asbd.mBitsPerChannel == 24, bytesPerChannel == 4 {
            encoding = isAlignedHigh ? .signedInt24In32High : .signedInt24In32Low
        } else if isSignedInt, asbd.mBitsPerChannel == 32, bytesPerChannel == 4 {
            encoding = .signedInt32
        } else {
            return nil
        }

        self.init(
            encoding: encoding,
            channelCount: channels,
            isInterleaved: isInterleaved,
            isBigEndian: isBigEndian,
            isNonMixable: isNonMixable,
            bytesPerFrame: Int(asbd.mBytesPerFrame)
        )
    }
}

private func coreAudioDirectIOProc(
    _ inDevice: AudioObjectID,
    _ inNow: UnsafePointer<AudioTimeStamp>,
    _ inInputData: UnsafePointer<AudioBufferList>,
    _ inInputTime: UnsafePointer<AudioTimeStamp>,
    _ outOutputData: UnsafeMutablePointer<AudioBufferList>,
    _ inOutputTime: UnsafePointer<AudioTimeStamp>,
    _ inClientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let inClientData else { return noErr }
    let state = Unmanaged<CoreAudioDirectOutputBackend.RenderState>
        .fromOpaque(inClientData)
        .takeUnretainedValue()
    state.render(into: outOutputData)
    return noErr
}

/// Native macOS Core Audio HAL output backend built directly on
/// `AudioDeviceCreateIOProcID` + `AudioDeviceStart`.
///
/// Bypasses `AVAudioEngine`'s `Float32`/384 kHz graph so opt-in High-Fidelity
/// Direct playback can drive non-mixable Integer Mode (`kAudioFormatFlagIsNonMixable`),
/// 705.6/768 kHz PCM, and DSD256/DSD512 DoP directly into hardware DMA buffers.
final class CoreAudioDirectOutputBackend: DirectAudioOutputBackend, @unchecked Sendable {
    final class RenderState: @unchecked Sendable {
        let ringBuffer: CoreAudioPCMRingBuffer
        let hardwareFormat: CoreAudioHardwareSampleFormat
        let isDSDCarrier: Bool
        let playing = Atomic<Bool>(false)
        let renderedFrames = Atomic<Int64>(0)
        private let volumeBits = Atomic<UInt64>(Double(1.0).bitPattern)
        var ditherState: UInt64 = 0x517c_c1b7_2722_0a95
        var dopMarkerOdd = false

        init(
            ringBuffer: CoreAudioPCMRingBuffer,
            hardwareFormat: CoreAudioHardwareSampleFormat,
            isDSDCarrier: Bool
        ) {
            self.ringBuffer = ringBuffer
            self.hardwareFormat = hardwareFormat
            self.isDSDCarrier = isDSDCarrier
        }

        func setVolume(_ value: Float) {
            let clamped = isDSDCarrier ? 1.0 : (value.isFinite ? Double(min(max(value, 0), 1)) : 1.0)
            volumeBits.store(clamped.bitPattern, ordering: .releasing)
        }

        var currentVolume: Float {
            Float(Double(bitPattern: volumeBits.load(ordering: .acquiring)))
        }

        func render(into outputList: UnsafeMutablePointer<AudioBufferList>) {
            let buffers = UnsafeMutableAudioBufferListPointer(outputList)
            guard buffers.count > 0 else { return }
            let bpf = hardwareFormat.bytesPerFrame
            guard bpf > 0, let firstData = buffers[0].mData else {
                zeroBuffers(buffers)
                return
            }
            let frameCount = Int(buffers[0].mDataByteSize) / bpf
            guard frameCount > 0 else { return }

            var ptrTuple = (firstData, firstData, firstData, firstData, firstData, firstData, firstData, firstData)
            let dstCount = min(buffers.count, 8)
            withUnsafeMutablePointer(to: &ptrTuple) { tuplePtr in
                let rawPtrs = UnsafeMutableRawPointer(tuplePtr)
                    .assumingMemoryBound(to: UnsafeMutableRawPointer.self)
                for i in 0..<dstCount {
                    if let data = buffers[i].mData {
                        rawPtrs[i] = data
                    }
                }
                guard playing.load(ordering: .acquiring) else {
                    if isDSDCarrier {
                        CoreAudioSamplePacker.fillDoPIdle(
                            destinationBuffers: UnsafePointer(rawPtrs),
                            destinationBufferCount: dstCount,
                            frameCount: frameCount,
                            format: hardwareFormat,
                            dopMarkerOdd: &dopMarkerOdd
                        )
                    } else {
                        zeroBuffers(buffers)
                    }
                    return
                }
                let gain = isDSDCarrier ? 1.0 : Double(bitPattern: volumeBits.load(ordering: .acquiring))
                let rendered = ringBuffer.readAndPack(
                    frameCount: frameCount,
                    destinationBuffers: UnsafePointer(rawPtrs),
                    destinationBufferCount: dstCount,
                    format: hardwareFormat,
                    gain: gain,
                    isDSDCarrier: isDSDCarrier,
                    ditherState: &ditherState,
                    dopMarkerOdd: &dopMarkerOdd
                )
                if rendered > 0 {
                    renderedFrames.wrappingAdd(Int64(rendered), ordering: .releasing)
                }
            }
        }

        private func zeroBuffers(_ buffers: UnsafeMutableAudioBufferListPointer) {
            for i in 0..<buffers.count {
                if let data = buffers[i].mData {
                    memset(data, 0, Int(buffers[i].mDataByteSize))
                }
            }
        }
    }

    private struct StagedBuffer {
        let buffer: AVAudioPCMBuffer
        var consumedFrames: Int
        let endFrame: Int64
    }

    private struct PendingCompletion {
        let endFrame: Int64
        let handler: @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void
    }

    let deviceID: AudioDeviceID
    let streamID: AudioStreamID
    let sampleRate: Double
    let channelCount: AVAudioChannelCount
    let hardwareFormat: CoreAudioHardwareSampleFormat
    let isDSDCarrier: Bool

    private let renderState: RenderState
    private let feederQueue = DispatchQueue(label: "com.primuse.coreaudio-direct-feeder", qos: .userInitiated)
    private let stateLock = NSLock()
    private let startIOProc: (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus
    private let simulatesStartFailure: Bool
    private var ioProcID: AudioDeviceIOProcID?
    private var retainedClientData: UnsafeMutableRawPointer?
    private var feederTimer: DispatchSourceTimer?
    private var propertyListeners: [(objectID: AudioObjectID, address: AudioObjectPropertyAddress, block: AudioObjectPropertyListenerBlock)] = []

    private var stagedBuffers: [StagedBuffer] = []
    private var pendingCompletions: [PendingCompletion] = []
    private var isStarted = false
    private var isTornDown = false

    private let onNeedsRecovery: @Sendable (String) -> Void

    var isPlaying: Bool {
        stateLock.withLock { isStarted && !isTornDown } && renderState.playing.load(ordering: .acquiring)
    }

    var isIntegerMode: Bool {
        hardwareFormat.isNonMixable && hardwareFormat.encoding != .float32
    }

    var currentVolume: Float {
        renderState.currentVolume
    }

    static func validateHardwareFormat(
        _ hwFormat: CoreAudioHardwareSampleFormat,
        streamSampleRate: Double,
        requestedSampleRate: Double,
        requestedChannels: AVAudioChannelCount,
        isDSDCarrier: Bool
    ) throws {
        guard abs(streamSampleRate - requestedSampleRate) < 1,
              hwFormat.channelCount >= Int(requestedChannels) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
        }
        if isDSDCarrier, !hwFormat.supportsDirectDoP {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
        }
    }

    init(
        deviceID: AudioDeviceID,
        sampleRate: Double,
        channelCount: AVAudioChannelCount,
        isDSDCarrier: Bool,
        startIOProc: @escaping (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus = AudioDeviceStart,
        onNeedsRecovery: @escaping @Sendable (String) -> Void
    ) throws {
        guard let streamID = ExclusiveOutputDeviceController.firstOutputStreamID(deviceID: deviceID),
              let virtualASBD = ExclusiveOutputDeviceController.streamVirtualFormat(streamID: streamID),
              let hwFormat = CoreAudioHardwareSampleFormat(asbd: virtualASBD) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
        }
        try Self.validateHardwareFormat(
            hwFormat,
            streamSampleRate: virtualASBD.mSampleRate,
            requestedSampleRate: sampleRate,
            requestedChannels: channelCount,
            isDSDCarrier: isDSDCarrier
        )

        self.deviceID = deviceID
        self.streamID = streamID
        self.sampleRate = virtualASBD.mSampleRate
        self.channelCount = AVAudioChannelCount(hwFormat.channelCount)
        self.hardwareFormat = hwFormat
        self.isDSDCarrier = isDSDCarrier
        self.startIOProc = startIOProc
        self.simulatesStartFailure = false
        self.onNeedsRecovery = onNeedsRecovery

        // ~0.5 s lock-free ring buffer, bounded to <= 524,288 frames (~4 MB stereo).
        let targetFrames = min(max(16_384, Int((virtualASBD.mSampleRate * 0.5).rounded())), 524_288)
        let ring = CoreAudioPCMRingBuffer(channelCount: hwFormat.channelCount, minimumFrameCapacity: targetFrames)
        let state = RenderState(ringBuffer: ring, hardwareFormat: hwFormat, isDSDCarrier: isDSDCarrier)
        self.renderState = state

        let clientData = Unmanaged.passRetained(state).toOpaque()
        var procID: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcID(deviceID, coreAudioDirectIOProc, clientData, &procID)
        guard status == noErr, let procID else {
            Unmanaged<RenderState>.fromOpaque(clientData).release()
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        self.ioProcID = procID
        self.retainedClientData = clientData
        installPropertyListeners()
    }

    /// Offline constructor for deterministic unit testing of ring-buffer, DoP idle
    /// frames, format rejection, and runtime start-failure fallback paths.
    init(
        offlineFormat: CoreAudioHardwareSampleFormat,
        sampleRate: Double,
        isDSDCarrier: Bool,
        simulatesStartFailure: Bool = false
    ) throws {
        try Self.validateHardwareFormat(
            offlineFormat,
            streamSampleRate: sampleRate,
            requestedSampleRate: sampleRate,
            requestedChannels: AVAudioChannelCount(offlineFormat.channelCount),
            isDSDCarrier: isDSDCarrier
        )
        self.deviceID = AudioDeviceID(kAudioObjectUnknown)
        self.streamID = AudioStreamID(kAudioObjectUnknown)
        self.sampleRate = sampleRate
        self.channelCount = AVAudioChannelCount(offlineFormat.channelCount)
        self.hardwareFormat = offlineFormat
        self.isDSDCarrier = isDSDCarrier
        self.startIOProc = AudioDeviceStart
        self.simulatesStartFailure = simulatesStartFailure
        self.onNeedsRecovery = { _ in }
        let ring = CoreAudioPCMRingBuffer(channelCount: offlineFormat.channelCount, minimumFrameCapacity: 16_384)
        self.renderState = RenderState(ringBuffer: ring, hardwareFormat: offlineFormat, isDSDCarrier: isDSDCarrier)
    }

    deinit {
        tearDown()
    }

    func setVolume(_ value: Float) {
        renderState.setVolume(value)
    }

    func enqueue(
        buffer: AVAudioPCMBuffer,
        startFrame: Int64,
        endFrame: Int64,
        completionHandler: (@Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void)?
    ) {
        feederQueue.async { [weak self] in
            guard let self else {
                completionHandler?(.dataPlayedBack)
                return
            }
            let tornDown = self.stateLock.withLock { self.isTornDown }
            guard !tornDown else {
                completionHandler?(.dataPlayedBack)
                return
            }
            if buffer.frameLength > 0 {
                self.stagedBuffers.append(StagedBuffer(buffer: buffer, consumedFrames: 0, endFrame: endFrame))
            }
            if let completionHandler {
                self.pendingCompletions.append(PendingCompletion(endFrame: endFrame, handler: completionHandler))
            }
            self.pumpFeederLockedOnQueue()
        }
    }

    func play() -> Bool {
        if simulatesStartFailure { return false }
        let tornDown = stateLock.withLock { isTornDown }
        guard !tornDown, let procID = ioProcID else { return false }
        // Drain any already-enqueued buffers into the ring before starting DMA.
        feederQueue.sync { [weak self] in self?.pumpFeederLockedOnQueue() }
        renderState.playing.store(true, ordering: .releasing)
        let alreadyStarted = stateLock.withLock { isStarted }
        if !alreadyStarted {
            let status = startIOProc(deviceID, procID)
            guard status == noErr else {
                renderState.playing.store(false, ordering: .releasing)
                plog("⚠️ Core Audio Direct HAL start failed device=\(deviceID) status=\(status)")
                return false
            }
            stateLock.withLock { isStarted = true }
        }
        startFeederTimer()
        return true
    }

    func pause() {
        renderState.playing.store(false, ordering: .releasing)
        stopFeederTimer()
        let shouldStop = stateLock.withLock { () -> Bool in
            guard isStarted else { return false }
            isStarted = false
            return true
        }
        if shouldStop, let procID = ioProcID {
            _ = AudioDeviceStop(deviceID, procID)
        }
    }

    func resume() -> Bool {
        play()
    }

    func stopAndFlush() {
        pause()
        feederQueue.sync { [weak self] in
            guard let self else { return }
            self.stagedBuffers.removeAll(keepingCapacity: false)
            let completions = self.pendingCompletions
            self.pendingCompletions.removeAll(keepingCapacity: false)
            self.renderState.ringBuffer.reset()
            self.renderState.renderedFrames.store(0, ordering: .releasing)
            for item in completions {
                item.handler(.dataPlayedBack)
            }
        }
    }

    func tearDown() {
        let shouldTearDown = stateLock.withLock { () -> Bool in
            guard !isTornDown else { return false }
            isTornDown = true
            return true
        }
        guard shouldTearDown else { return }
        renderState.playing.store(false, ordering: .releasing)
        stopFeederTimer()
        removePropertyListeners()
        if let procID = ioProcID {
            let wasStarted = stateLock.withLock { () -> Bool in
                let s = isStarted
                isStarted = false
                return s
            }
            if wasStarted { _ = AudioDeviceStop(deviceID, procID) }
            _ = AudioDeviceDestroyIOProcID(deviceID, procID)
            ioProcID = nil
        }
        if let clientData = retainedClientData {
            Unmanaged<RenderState>.fromOpaque(clientData).release()
            retainedClientData = nil
        }
        feederQueue.async { [weak self] in
            guard let self else { return }
            self.stagedBuffers.removeAll(keepingCapacity: false)
            let completions = self.pendingCompletions
            self.pendingCompletions.removeAll(keepingCapacity: false)
            for item in completions {
                item.handler(.dataPlayedBack)
            }
        }
    }

    func renderedClockSample() -> (sampleTime: Int64, sampleRate: Double)? {
        guard isPlaying else { return nil }
        return (renderState.renderedFrames.load(ordering: .acquiring), sampleRate)
    }

    func diagnosticSummary() -> String {
        "coreAudioDirect dev=\(deviceID) sr=\(Int(sampleRate)) ch=\(channelCount) enc=\(hardwareFormat.encoding) intMode=\(isIntegerMode) dsd=\(isDSDCarrier) played=\(isPlaying) underruns=\(renderState.ringBuffer.underrunCount)"
    }

    /// Deterministic offline render hook exercising the exact real-time DMA packer path.
    @discardableResult
    func renderOffline(into outputList: UnsafeMutablePointer<AudioBufferList>, playing: Bool = true) -> Int64 {
        if playing {
            feederQueue.sync { [weak self] in self?.pumpFeederLockedOnQueue() }
        }
        renderState.playing.store(playing, ordering: .releasing)
        let before = renderState.renderedFrames.load(ordering: .relaxed)
        renderState.render(into: outputList)
        let after = renderState.renderedFrames.load(ordering: .acquiring)
        if playing {
            feederQueue.sync { [weak self] in self?.drainCompletionsOnQueue() }
        }
        return after - before
    }

    // MARK: - Feeder Queue

    private func startFeederTimer() {
        feederQueue.async { [weak self] in
            guard let self, self.feederTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.feederQueue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in
                self?.pumpFeederLockedOnQueue()
                self?.drainCompletionsOnQueue()
            }
            self.feederTimer = timer
            timer.resume()
        }
    }

    private func stopFeederTimer() {
        feederQueue.async { [weak self] in
            guard let self else { return }
            self.feederTimer?.cancel()
            self.feederTimer = nil
        }
    }

    private func pumpFeederLockedOnQueue() {
        while !stagedBuffers.isEmpty {
            let entry = stagedBuffers[0]
            let totalFrames = Int(entry.buffer.frameLength)
            let remaining = totalFrames - entry.consumedFrames
            guard remaining > 0 else {
                stagedBuffers.removeFirst()
                continue
            }
            guard let channelData = entry.buffer.floatChannelData else {
                stagedBuffers.removeFirst()
                continue
            }
            let srcChannels = Int(entry.buffer.format.channelCount)
            guard srcChannels > 0 else {
                stagedBuffers.removeFirst()
                continue
            }
            var ptrTuple = (
                UnsafePointer(channelData[0]), UnsafePointer(channelData[0]),
                UnsafePointer(channelData[0]), UnsafePointer(channelData[0]),
                UnsafePointer(channelData[0]), UnsafePointer(channelData[0]),
                UnsafePointer(channelData[0]), UnsafePointer(channelData[0])
            )
            let count = min(srcChannels, 8)
            let written: Int = withUnsafeMutablePointer(to: &ptrTuple) { tuplePtr in
                let ptrs = UnsafeMutableRawPointer(tuplePtr)
                    .assumingMemoryBound(to: UnsafePointer<Float>.self)
                for ch in 0..<count {
                    ptrs[ch] = UnsafePointer(channelData[ch])
                }
                return renderState.ringBuffer.write(
                    sourceChannels: UnsafePointer(ptrs),
                    sourceChannelCount: count,
                    frameOffset: entry.consumedFrames,
                    frameCount: remaining
                )
            }
            if written <= 0 { break }
            if written >= remaining {
                stagedBuffers.removeFirst()
            } else {
                stagedBuffers[0].consumedFrames += written
                break
            }
        }
    }

    private func drainCompletionsOnQueue() {
        let played = renderState.renderedFrames.load(ordering: .acquiring)
        while let first = pendingCompletions.first, first.endFrame <= played {
            pendingCompletions.removeFirst()
            first.handler(.dataPlayedBack)
        }
    }

    // MARK: - Core Audio Hardware Listeners

    private func installPropertyListeners() {
        let specs: [(AudioObjectID, AudioObjectPropertyAddress, String)] = [
            (
                deviceID,
                AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyNominalSampleRate,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                ),
                "nominalSampleRateChanged"
            ),
            (
                streamID,
                AudioObjectPropertyAddress(
                    mSelector: kAudioStreamPropertyVirtualFormat,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                ),
                "virtualFormatChanged"
            ),
            (
                deviceID,
                AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyDeviceIsAlive,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                ),
                "deviceDisconnected"
            ),
        ]
        for (objectID, addr, reason) in specs {
            var mutableAddr = addr
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self else { return }
                let tornDown = self.stateLock.withLock { self.isTornDown }
                guard !tornDown else { return }
                self.onNeedsRecovery(reason)
            }
            if AudioObjectAddPropertyListenerBlock(objectID, &mutableAddr, DispatchQueue.main, block) == noErr {
                propertyListeners.append((objectID, addr, block))
            }
        }
    }

    private func removePropertyListeners() {
        let listeners = propertyListeners
        propertyListeners.removeAll()
        for item in listeners {
            var addr = item.address
            _ = AudioObjectRemovePropertyListenerBlock(item.objectID, &addr, DispatchQueue.main, item.block)
        }
    }
}
#endif
