#if os(macOS)
import AppKit
import AVFoundation
import CoreAudio
import Foundation
import os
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
        let sampleRate: Double
        let isDSDCarrier: Bool
        let playing = Atomic<Bool>(false)
        let renderedFrames = Atomic<Int64>(0)
        private let volumeBits = Atomic<UInt64>(Double(1.0).bitPattern)
        private let transportFadeBits = Atomic<UInt64>(Double(1.0).bitPattern)
        private let snapGainFlag = Atomic<Bool>(true)
        private var renderedGain: Double = 1.0
        var ditherState: UInt64 = 0x517c_c1b7_2722_0a95
        var dopMarkerOdd = false

        init(
            ringBuffer: CoreAudioPCMRingBuffer,
            hardwareFormat: CoreAudioHardwareSampleFormat,
            sampleRate: Double,
            isDSDCarrier: Bool
        ) {
            self.ringBuffer = ringBuffer
            self.hardwareFormat = hardwareFormat
            self.sampleRate = max(8_000, sampleRate)
            self.isDSDCarrier = isDSDCarrier
        }

        func setVolume(_ value: Float) {
            let clamped = isDSDCarrier ? 1.0 : (value.isFinite ? Double(min(max(value, 0), 1)) : 1.0)
            volumeBits.store(clamped.bitPattern, ordering: .releasing)
        }

        var currentVolume: Float {
            Float(Double(bitPattern: volumeBits.load(ordering: .acquiring)))
        }

        func setTransportFadeGain(_ value: Float, snapRenderedGain: Bool = false) {
            let clamped = isDSDCarrier ? 1.0 : (value.isFinite ? Double(min(max(value, 0), 1)) : 1.0)
            transportFadeBits.store(clamped.bitPattern, ordering: .releasing)
            if snapRenderedGain {
                snapGainFlag.store(true, ordering: .releasing)
            }
        }

        var currentTransportFadeGain: Float {
            Float(Double(bitPattern: transportFadeBits.load(ordering: .acquiring)))
        }

        func render(into outputList: UnsafeMutablePointer<AudioBufferList>) {
            let buffers = UnsafeMutableAudioBufferListPointer(outputList)
            guard buffers.count > 0 else { return }
            let bpf = hardwareFormat.bytesPerFrame
            guard bpf > 0 else {
                zeroBuffers(buffers, from: 0)
                return
            }
            let targetBufferCount = hardwareFormat.isInterleaved
                ? 1
                : min(min(hardwareFormat.channelCount, buffers.count), 8)
            // Explicitly silence any extra output streams beyond the primary stream
            // so multi-stream devices never loop stale DMA buffers.
            zeroBuffers(buffers, from: targetBufferCount)

            var frameCount = Int.max
            var hasWritableTarget = false
            for i in 0..<targetBufferCount {
                guard buffers[i].mData != nil else { continue }
                let bufferFrames = Int(buffers[i].mDataByteSize) / bpf
                frameCount = min(frameCount, bufferFrames)
                hasWritableTarget = true
            }
            guard hasWritableTarget, frameCount > 0 else {
                zeroBuffers(buffers, from: 0)
                return
            }

            var ptrTuple: (
                UnsafeMutableRawPointer?, UnsafeMutableRawPointer?,
                UnsafeMutableRawPointer?, UnsafeMutableRawPointer?,
                UnsafeMutableRawPointer?, UnsafeMutableRawPointer?,
                UnsafeMutableRawPointer?, UnsafeMutableRawPointer?
            ) = (nil, nil, nil, nil, nil, nil, nil, nil)
            withUnsafeMutablePointer(to: &ptrTuple) { tuplePtr in
                let rawPtrs = UnsafeMutableRawPointer(tuplePtr)
                    .assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
                for i in 0..<targetBufferCount {
                    rawPtrs[i] = buffers[i].mData
                }
                guard playing.load(ordering: .acquiring) else {
                    if isDSDCarrier {
                        CoreAudioSamplePacker.fillDoPIdle(
                            destinationBuffers: UnsafePointer(rawPtrs),
                            destinationBufferCount: targetBufferCount,
                            frameCount: frameCount,
                            format: hardwareFormat,
                            dopMarkerOdd: &dopMarkerOdd
                        )
                    } else {
                        zeroBuffers(buffers, from: 0)
                    }
                    return
                }
                let startGain: Double
                let endGain: Double
                if isDSDCarrier {
                    startGain = 1.0
                    endGain = 1.0
                    renderedGain = 1.0
                } else {
                    let userGain = Double(bitPattern: volumeBits.load(ordering: .acquiring))
                    let fadeGain = Double(bitPattern: transportFadeBits.load(ordering: .acquiring))
                    let targetGain = userGain * fadeGain
                    if snapGainFlag.exchange(false, ordering: .acquiringAndReleasing)
                        || abs(targetGain - renderedGain) <= 1e-7 {
                        startGain = targetGain
                        endGain = targetGain
                        renderedGain = targetGain
                    } else {
                        startGain = renderedGain
                        let rampFrames = max(64.0, sampleRate * 0.005)
                        let fraction = min(1.0, Double(frameCount) / rampFrames)
                        let nextGain = renderedGain + (targetGain - renderedGain) * fraction
                        endGain = abs(targetGain - nextGain) <= 1e-6 ? targetGain : nextGain
                        renderedGain = endGain
                    }
                }
                let rendered = ringBuffer.readAndPack(
                    frameCount: frameCount,
                    destinationBuffers: UnsafePointer(rawPtrs),
                    destinationBufferCount: targetBufferCount,
                    format: hardwareFormat,
                    gain: startGain,
                    endGain: endGain,
                    isDSDCarrier: isDSDCarrier,
                    ditherState: &ditherState,
                    dopMarkerOdd: &dopMarkerOdd
                )
                if rendered > 0 {
                    renderedFrames.wrappingAdd(Int64(rendered), ordering: .releasing)
                }
            }
        }

        private func zeroBuffers(_ buffers: UnsafeMutableAudioBufferListPointer, from startIndex: Int) {
            guard startIndex < buffers.count else { return }
            for i in startIndex..<buffers.count {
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

    private struct ReplayEntry {
        let buffer: AVAudioPCMBuffer
        let callbackType: AVAudioPlayerNodeCompletionCallbackType
        let completion: (@Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void)?
    }

    private struct PendingCompletion {
        let endFrame: Int64
        let callbackType: AVAudioPlayerNodeCompletionCallbackType
        let handler: @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void
    }

    /// POD-only handle & lifecycle flags guarded by `OSAllocatedUnfairLock` (never stores closures).
    private struct HandleState: Sendable {
        var ioProcID: AudioDeviceIOProcID?
        var retainedClientDataAddress: UInt = 0
        var hardwarePropertyListenersAttached = false
        var isStarted = false
        var isTornDown = false
    }

    private static let feederQueueKey = DispatchSpecificKey<Void>()

    let deviceID: AudioDeviceID
    let streamID: AudioStreamID
    let sampleRate: Double
    let channelCount: AVAudioChannelCount
    let hardwareFormat: CoreAudioHardwareSampleFormat
    let isDSDCarrier: Bool

    private let renderState: RenderState
    private let feederQueue = DispatchQueue(label: "com.primuse.coreaudio-direct-feeder", qos: .userInitiated)
    private let handleLock = OSAllocatedUnfairLock(initialState: HandleState())
    private let listenerLock = NSLock()
    private let startIOProc: (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus
    private let isOfflineTestBackend: Bool
    private let simulatesStartFailure: Bool
    private var feederTimer: DispatchSourceTimer?
    private var propertyListeners: [(objectID: AudioObjectID, address: AudioObjectPropertyAddress, block: AudioObjectPropertyListenerBlock)] = []
    private var workspaceObservers: [NSObjectProtocol] = []

    private var stagedBuffers: [StagedBuffer] = []
    private var preStartReplayEntries: [ReplayEntry] = []
    private var pendingCompletions: [PendingCompletion] = []

    private let onNeedsRecovery: @Sendable (String) -> Void

    var isPlaying: Bool {
        handleLock.withLock { $0.isStarted && !$0.isTornDown } && renderState.playing.load(ordering: .acquiring)
    }

    var isIOProcStarted: Bool {
        handleLock.withLock { $0.isStarted && !$0.isTornDown }
    }

    var hasActiveHardwarePropertyListeners: Bool {
        handleLock.withLock { $0.hardwarePropertyListenersAttached && !$0.isTornDown }
    }

    var renderedFrameCount: Int64 {
        renderState.renderedFrames.load(ordering: .acquiring)
    }

    var isIntegerMode: Bool {
        hardwareFormat.isNonMixable && hardwareFormat.encoding != .float32
    }

    var currentVolume: Float {
        renderState.currentVolume
    }

    var currentTransportFadeGain: Float {
        renderState.currentTransportFadeGain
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
        self.isOfflineTestBackend = false
        self.simulatesStartFailure = false
        self.onNeedsRecovery = onNeedsRecovery

        // ~0.5 s lock-free ring buffer, bounded to <= 524,288 frames (~4 MB stereo).
        let targetFrames = min(max(16_384, Int((virtualASBD.mSampleRate * 0.5).rounded())), 524_288)
        let ring = CoreAudioPCMRingBuffer(channelCount: hwFormat.channelCount, minimumFrameCapacity: targetFrames)
        let state = RenderState(
            ringBuffer: ring,
            hardwareFormat: hwFormat,
            sampleRate: virtualASBD.mSampleRate,
            isDSDCarrier: isDSDCarrier
        )
        self.renderState = state

        let clientData = Unmanaged.passRetained(state).toOpaque()
        var procID: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcID(deviceID, coreAudioDirectIOProc, clientData, &procID)
        guard status == noErr, let procID else {
            Unmanaged<RenderState>.fromOpaque(clientData).release()
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        self.ioProcID = nil
        feederQueue.setSpecific(key: Self.feederQueueKey, value: ())
        let clientDataAddress = UInt(bitPattern: clientData)
        handleLock.withLock {
            $0.ioProcID = procID
            $0.retainedClientDataAddress = clientDataAddress
        }
        installPropertyListeners()
    }

    private var ioProcID: AudioDeviceIOProcID? {
        get { handleLock.withLock { $0.ioProcID } }
        set { handleLock.withLock { $0.ioProcID = newValue } }
    }

    /// Offline constructor for deterministic unit testing of ring-buffer, DoP idle
    /// frames, format rejection, and runtime start-failure fallback paths.
    init(
        offlineFormat: CoreAudioHardwareSampleFormat,
        sampleRate: Double,
        isDSDCarrier: Bool,
        simulatesStartFailure: Bool = false,
        onNeedsRecovery: (@Sendable (String) -> Void)? = nil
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
        self.isOfflineTestBackend = true
        self.simulatesStartFailure = simulatesStartFailure
        self.onNeedsRecovery = onNeedsRecovery ?? { _ in }
        feederQueue.setSpecific(key: Self.feederQueueKey, value: ())
        handleLock.withLock { $0.hardwarePropertyListenersAttached = onNeedsRecovery != nil }
        let ring = CoreAudioPCMRingBuffer(channelCount: offlineFormat.channelCount, minimumFrameCapacity: 16_384)
        self.renderState = RenderState(
            ringBuffer: ring,
            hardwareFormat: offlineFormat,
            sampleRate: sampleRate,
            isDSDCarrier: isDSDCarrier
        )
    }

    func simulateHardwarePropertyEventForTesting(reason: String) {
        let active = handleLock.withLock { $0.hardwarePropertyListenersAttached && !$0.isTornDown }
        guard active else { return }
        onNeedsRecovery(reason)
    }

    deinit {
        tearDown()
    }

    func setVolume(_ value: Float) {
        renderState.setVolume(value)
    }

    func setTransportFadeGain(_ value: Float, snapRenderedGain: Bool = false) {
        renderState.setTransportFadeGain(value, snapRenderedGain: snapRenderedGain)
    }

    func enqueue(
        buffer: AVAudioPCMBuffer,
        startFrame: Int64,
        endFrame: Int64,
        completionHandler: (@Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void)?
    ) {
        enqueue(
            buffer: buffer,
            startFrame: startFrame,
            endFrame: endFrame,
            completionCallbackType: .dataPlayedBack,
            completionHandler: completionHandler
        )
    }

    func enqueue(
        buffer: AVAudioPCMBuffer,
        startFrame: Int64,
        endFrame: Int64,
        completionCallbackType: AVAudioPlayerNodeCompletionCallbackType,
        completionHandler: (@Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void)?
    ) {
        feederQueue.async { [weak self] in
            guard let self else {
                completionHandler?(completionCallbackType)
                return
            }
            let tornDown = self.handleLock.withLock { $0.isTornDown }
            guard !tornDown else {
                completionHandler?(completionCallbackType)
                return
            }
            if buffer.frameLength > 0 {
                self.stagedBuffers.append(StagedBuffer(buffer: buffer, consumedFrames: 0, endFrame: endFrame))
                if self.renderState.renderedFrames.load(ordering: .acquiring) == 0 {
                    self.preStartReplayEntries.append(ReplayEntry(
                        buffer: buffer,
                        callbackType: completionCallbackType,
                        completion: completionHandler
                    ))
                }
            }
            if let completionHandler {
                self.pendingCompletions.append(PendingCompletion(
                    endFrame: endFrame,
                    callbackType: completionCallbackType,
                    handler: completionHandler
                ))
            }
            self.pumpFeederLockedOnQueue()
        }
    }

    func play() -> Bool {
        if simulatesStartFailure { return false }
        let tornDown = handleLock.withLock { $0.isTornDown }
        guard !tornDown else { return false }
        if isOfflineTestBackend {
            withFeederQueueSync { pumpFeederLockedOnQueue() }
            renderState.playing.store(true, ordering: .releasing)
            handleLock.withLock { $0.isStarted = true }
            return true
        }
        guard let procID = handleLock.withLock({ $0.ioProcID }) else { return false }
        // Drain any already-enqueued buffers into the ring before starting DMA.
        withFeederQueueSync { pumpFeederLockedOnQueue() }
        renderState.playing.store(true, ordering: .releasing)
        let alreadyStarted = handleLock.withLock { $0.isStarted }
        if !alreadyStarted {
            let status = startIOProc(deviceID, procID)
            guard status == noErr else {
                renderState.playing.store(false, ordering: .releasing)
                plog("⚠️ Core Audio Direct HAL start failed device=\(deviceID) status=\(status)")
                return false
            }
            handleLock.withLock { $0.isStarted = true }
        }
        startFeederTimer()
        return true
    }

    func pause() {
        renderState.playing.store(false, ordering: .releasing)
        stopFeederTimer()
        // Keep a DoP IOProc running so the render callback emits valid alternating
        // DoP idle frames while paused; `stopDeviceIfIdle()` stops it once the
        // idle-release grace window expires (or on stop / teardown / sleep).
        guard !isDSDCarrier else { return }
        stopDeviceIOProcIfStarted()
    }

    func stopDeviceIfIdle() {
        guard !renderState.playing.load(ordering: .acquiring) else { return }
        stopDeviceIOProcIfStarted()
    }

    private func stopDeviceIOProcIfStarted() {
        let procID = handleLock.withLock { state -> AudioDeviceIOProcID? in
            guard state.isStarted else { return nil }
            state.isStarted = false
            return state.ioProcID
        }
        if let procID {
            _ = AudioDeviceStop(deviceID, procID)
        }
    }

    func resume() -> Bool {
        play()
    }

    func stopAndFlush() {
        pause()
        stopDeviceIOProcIfStarted()
        let completions = withFeederQueueSync { () -> [PendingCompletion] in
            preStartReplayEntries.removeAll(keepingCapacity: false)
            stagedBuffers.removeAll(keepingCapacity: false)
            let current = pendingCompletions
            pendingCompletions.removeAll(keepingCapacity: false)
            renderState.ringBuffer.reset()
            renderState.renderedFrames.store(0, ordering: .releasing)
            renderState.setTransportFadeGain(1.0, snapRenderedGain: true)
            return current
        }
        for item in completions {
            item.handler(item.callbackType)
        }
    }

    struct FallbackBuffer {
        let buffer: AVAudioPCMBuffer
        let callbackType: AVAudioPlayerNodeCompletionCallbackType
        let completion: (@Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void)?
    }

    /// Transfers unplayed PCM buffers and completion handlers out of this backend
    /// without invoking them prematurely, so a synchronous start-failure fallback
    /// can replay the exact queued audio on `AVAudioEngine`.
    func drainUnplayedBuffersForFallback() -> [FallbackBuffer] {
        withFeederQueueSync { () -> [FallbackBuffer] in
            let played = renderState.renderedFrames.load(ordering: .acquiring)
            if played == 0, !preStartReplayEntries.isEmpty {
                let entries = preStartReplayEntries.map {
                    FallbackBuffer(buffer: $0.buffer, callbackType: $0.callbackType, completion: $0.completion)
                }
                preStartReplayEntries.removeAll(keepingCapacity: false)
                stagedBuffers.removeAll(keepingCapacity: false)
                pendingCompletions.removeAll(keepingCapacity: false)
                renderState.ringBuffer.reset()
                return entries
            }

            var result: [FallbackBuffer] = []
            let ringFrames = renderState.ringBuffer.availableToRead
            if ringFrames > 0,
               let pcmFormat = AVAudioFormat.standardFloatPCM(sampleRate: sampleRate, channels: channelCount),
               let ringBuffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(ringFrames)),
               let channelData = ringBuffer.floatChannelData {
                let chCount = Int(channelCount)
                let ptrs = (0..<chCount).map { channelData[$0] }
                let read = ptrs.withUnsafeBufferPointer { buf in
                    renderState.ringBuffer.readRawFloat(into: buf.baseAddress!, channelCount: chCount, maxFrames: ringFrames)
                }
                if read > 0 {
                    ringBuffer.frameLength = AVAudioFrameCount(read)
                    result.append(FallbackBuffer(buffer: ringBuffer, callbackType: .dataPlayedBack, completion: nil))
                }
            }

            var remainingCompletions = pendingCompletions
            for entry in stagedBuffers {
                let total = Int(entry.buffer.frameLength)
                let unread = total - entry.consumedFrames
                guard unread > 0 else { continue }
                let outBuffer: AVAudioPCMBuffer
                if entry.consumedFrames == 0 {
                    outBuffer = entry.buffer
                } else if let sliced = AVAudioPCMBuffer(pcmFormat: entry.buffer.format, frameCapacity: AVAudioFrameCount(unread)),
                          let srcData = entry.buffer.floatChannelData,
                          let dstData = sliced.floatChannelData {
                    let channels = Int(entry.buffer.format.channelCount)
                    for ch in 0..<channels {
                        dstData[ch].update(from: srcData[ch].advanced(by: entry.consumedFrames), count: unread)
                    }
                    sliced.frameLength = AVAudioFrameCount(unread)
                    outBuffer = sliced
                } else {
                    continue
                }
                var matched: [PendingCompletion] = []
                while let first = remainingCompletions.first, first.endFrame <= entry.endFrame {
                    matched.append(first)
                    remainingCompletions.removeFirst()
                }
                let capturedMatched = matched
                let callbackType = capturedMatched.last?.callbackType ?? .dataPlayedBack
                let completion: (@Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void)? = capturedMatched.isEmpty
                    ? nil
                    : { @Sendable type in
                        for item in capturedMatched { item.handler(type) }
                    }
                result.append(FallbackBuffer(buffer: outBuffer, callbackType: callbackType, completion: completion))
            }

            if !remainingCompletions.isEmpty, let lastIndex = result.indices.last {
                let trailing = remainingCompletions.map(\.handler)
                let existing = result[lastIndex].completion
                let callbackType = remainingCompletions.last?.callbackType ?? result[lastIndex].callbackType
                let merged: @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void = { @Sendable type in
                    existing?(type)
                    for handler in trailing { handler(type) }
                }
                result[lastIndex] = FallbackBuffer(
                    buffer: result[lastIndex].buffer,
                    callbackType: callbackType,
                    completion: merged
                )
            }

            preStartReplayEntries.removeAll(keepingCapacity: false)
            stagedBuffers.removeAll(keepingCapacity: false)
            pendingCompletions.removeAll(keepingCapacity: false)
            renderState.ringBuffer.reset()
            return result
        }
    }

    func tearDown(invokePendingCompletions: Bool = true) {
        let teardownState = handleLock.withLock { state -> (procID: AudioDeviceIOProcID?, wasStarted: Bool, clientDataAddress: UInt)? in
            guard !state.isTornDown else { return nil }
            state.isTornDown = true
            let wasStarted = state.isStarted
            state.isStarted = false
            let procID = state.ioProcID
            state.ioProcID = nil
            let clientDataAddress = state.retainedClientDataAddress
            state.retainedClientDataAddress = 0
            return (procID, wasStarted, clientDataAddress)
        }
        guard let teardownState else { return }
        renderState.playing.store(false, ordering: .releasing)
        removePropertyListeners()
        if let procID = teardownState.procID {
            if teardownState.wasStarted { _ = AudioDeviceStop(deviceID, procID) }
            _ = AudioDeviceDestroyIOProcID(deviceID, procID)
        }
        if let clientData = UnsafeMutableRawPointer(bitPattern: teardownState.clientDataAddress) {
            Unmanaged<RenderState>.fromOpaque(clientData).release()
        }
        let completions = withFeederQueueSync { () -> [PendingCompletion] in
            feederTimer?.cancel()
            feederTimer = nil
            preStartReplayEntries.removeAll(keepingCapacity: false)
            stagedBuffers.removeAll(keepingCapacity: false)
            let current = pendingCompletions
            pendingCompletions.removeAll(keepingCapacity: false)
            return invokePendingCompletions ? current : []
        }
        for item in completions {
            item.handler(item.callbackType)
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
            withFeederQueueSync { pumpFeederLockedOnQueue() }
        }
        renderState.playing.store(playing, ordering: .releasing)
        let before = renderState.renderedFrames.load(ordering: .relaxed)
        renderState.render(into: outputList)
        let after = renderState.renderedFrames.load(ordering: .acquiring)
        if playing {
            withFeederQueueSync { drainCompletionsOnQueue() }
        }
        return after - before
    }

    // MARK: - Feeder Queue

    private func withFeederQueueSync<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: Self.feederQueueKey) != nil {
            return body()
        }
        return feederQueue.sync(execute: body)
    }

    private func startFeederTimer() {
        feederQueue.async { [weak self] in
            guard let self, self.feederTimer == nil, !self.handleLock.withLock({ $0.isTornDown }) else { return }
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
        if played > 0, !preStartReplayEntries.isEmpty {
            preStartReplayEntries.removeAll(keepingCapacity: false)
        }
        var ready: [PendingCompletion] = []
        while let first = pendingCompletions.first, first.endFrame <= played {
            ready.append(pendingCompletions.removeFirst())
        }
        for item in ready {
            item.handler(item.callbackType)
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
                let active = self.handleLock.withLock { $0.hardwarePropertyListenersAttached && !$0.isTornDown }
                guard active else { return }
                self.onNeedsRecovery(reason)
            }
            if AudioObjectAddPropertyListenerBlock(objectID, &mutableAddr, DispatchQueue.main, block) == noErr {
                listenerLock.withLock { propertyListeners.append((objectID, addr, block)) }
                handleLock.withLock { $0.hardwarePropertyListenersAttached = true }
            }
        }

        // Observe unexpected IOProc stops (driver crash, USB reset, daemon restart).
        let isRunningAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunning,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var mutableRunningAddr = isRunningAddr
        let runningBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            let active = self.handleLock.withLock { $0.hardwarePropertyListenersAttached && !$0.isTornDown }
            guard active, self.isPlaying, !Self.deviceIsRunning(self.deviceID) else { return }
            self.renderState.playing.store(false, ordering: .releasing)
            self.handleLock.withLock { $0.isStarted = false }
            self.stopFeederTimer()
            self.onNeedsRecovery("deviceStoppedUnexpectedly")
        }
        if AudioObjectAddPropertyListenerBlock(deviceID, &mutableRunningAddr, DispatchQueue.main, runningBlock) == noErr {
            listenerLock.withLock { propertyListeners.append((deviceID, isRunningAddr, runningBlock)) }
            handleLock.withLock { $0.hardwarePropertyListenersAttached = true }
        }

        // Observe HAL processor overloads while actively playing.
        let overloadAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDeviceProcessorOverload,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var mutableOverloadAddr = overloadAddr
        let overloadBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            let active = self.handleLock.withLock { $0.hardwarePropertyListenersAttached && !$0.isTornDown }
            guard active, self.isPlaying else { return }
            self.onNeedsRecovery("processorOverload")
        }
        if AudioObjectAddPropertyListenerBlock(deviceID, &mutableOverloadAddr, DispatchQueue.main, overloadBlock) == noErr {
            listenerLock.withLock { propertyListeners.append((deviceID, overloadAddr, overloadBlock)) }
            handleLock.withLock { $0.hardwarePropertyListenersAttached = true }
        }

        // Observe system sleep / wake so DMA & non-mixable formats are restored cleanly before sleep
        // and rebuilt after wake instead of silently hanging.
        let center = NSWorkspace.shared.notificationCenter
        let sleepToken = center.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, !self.handleLock.withLock({ $0.isTornDown }) else { return }
            self.onNeedsRecovery("systemWillSleep")
        }
        let wakeToken = center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, !self.handleLock.withLock({ $0.isTornDown }) else { return }
            self.onNeedsRecovery("systemDidWake")
        }
        listenerLock.withLock {
            workspaceObservers.append(contentsOf: [sleepToken, wakeToken])
        }
    }

    func detachHardwarePropertyListeners() {
        handleLock.withLock { $0.hardwarePropertyListenersAttached = false }
        let listeners = listenerLock.withLock { () -> [(objectID: AudioObjectID, address: AudioObjectPropertyAddress, block: AudioObjectPropertyListenerBlock)] in
            let current = propertyListeners
            propertyListeners.removeAll()
            return current
        }
        for item in listeners {
            var addr = item.address
            _ = AudioObjectRemovePropertyListenerBlock(item.objectID, &addr, DispatchQueue.main, item.block)
        }
    }

    private func removePropertyListeners() {
        detachHardwarePropertyListeners()
        let observers = listenerLock.withLock { () -> [NSObjectProtocol] in
            let current = workspaceObservers
            workspaceObservers.removeAll()
            return current
        }
        let center = NSWorkspace.shared.notificationCenter
        for observer in observers {
            center.removeObserver(observer)
        }
    }

    private static func deviceIsRunning(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunning,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &running) == noErr && running != 0
    }
}
#endif
