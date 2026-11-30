#if os(macOS)
import AppKit
import AVFoundation
import CoreAudio
import Foundation
import PrimuseKit
import Synchronization

/// 「独占输出设备」此刻的结果，给设置页、播放页和输出设备面板显示。
enum ExclusiveOutputStatus: Equatable {
    /// 没开、不在高保真直通，或这一刻没在出声。
    case inactive
    /// Primuse 正独占这台输出设备；bitDepth 是设备此刻的整数物理位深，读不到时为 nil。
    case exclusive(deviceName: String?, bitDepth: Int?)
    /// 别的 App 正独占这台设备，按共享方式输出。
    case heldByOtherApp(name: String?)
    /// AirPlay、蓝牙这类输出或不支持独占的设备，按共享方式输出。
    case unsupported
    /// 系统拒绝了独占请求，按共享方式输出。
    case failed

    /// 没能独占时的原因；没开或正常独占时为 nil。
    var fallbackDescription: String? {
        switch self {
        case .inactive, .exclusive:
            nil
        case .heldByOtherApp(let name?):
            String(format: String(localized: "exclusive_output_held_by_app %@"), name)
        case .heldByOtherApp(nil):
            String(localized: "exclusive_output_held_by_other_app")
        case .unsupported:
            String(localized: "exclusive_output_unsupported")
        case .failed:
            String(localized: "exclusive_output_failed")
        }
    }

    /// 播放页规格行末尾的短标记。
    var nowPlayingLabel: String? {
        switch self {
        case .inactive: nil
        case .exclusive: String(localized: "exclusive_output_active")
        case .heldByOtherApp, .unsupported, .failed: String(localized: "exclusive_output_shared")
        }
    }

    /// 输出设备面板底部那一行。跟随系统输出时系统默认会被挪到别的设备上，
    /// 所以要写出独占的是哪台。
    var pickerDescription: String? {
        switch self {
        case .exclusive(let name?, let bitDepth?):
            String(
                format: String(localized: "exclusive_output_active_device_bit_depth %@ %lld"),
                name, bitDepth
            )
        case .exclusive(let name?, nil):
            String(format: String(localized: "exclusive_output_active_device %@"), name)
        case .exclusive(nil, let bitDepth?):
            String(format: String(localized: "exclusive_output_active_bit_depth %lld"), bitDepth)
        case .exclusive(nil, nil):
            String(localized: "exclusive_output_active_detail")
        case .inactive, .heldByOtherApp, .unsupported, .failed:
            fallbackDescription
        }
    }
}

/// Core Audio 的 hog mode 与输出流物理格式。只在主线程上用。
///
/// 独占跟着出声走：开始出声前拿下，暂停或停止一会儿后放掉，别的 App 在暂停时
/// 照常能用这台设备。改过物理位深的设备记下原来的格式，关掉独占、换设备、
/// 退出时改回去；只有设备还停在我们设的格式上才改回，用户自己在「音频 MIDI
/// 设置」里改过的不动。
@MainActor
final class ExclusiveOutputDeviceController {
    private(set) var heldDeviceID: AudioDeviceID?

    private struct FormatOverride {
        let streamID: AudioStreamID
        let original: AudioStreamBasicDescription
        var applied: AudioStreamBasicDescription
    }

    private var formatOverrides: [AudioDeviceID: FormatOverride] = [:]

    // MARK: - Hog mode

    func claim(deviceID: AudioDeviceID, isSystemManagedWireless: Bool) -> ExclusiveOutputStatus {
        if let held = heldDeviceID, held != deviceID { release() }
        let currentPID = getpid()
        guard let ownerPID = Self.hogModeOwner(deviceID: deviceID) else { return .unsupported }
        let owner = ExclusiveOutputOwner(hogModePID: ownerPID, currentPID: currentPID)
        switch ExclusiveOutputClaimPolicy.decision(
            owner: owner,
            isSettable: Self.hogModeIsSettable(deviceID: deviceID),
            isSystemManagedWireless: isSystemManagedWireless
        ) {
        case .alreadyHeld:
            heldDeviceID = deviceID
            return .exclusive(
                deviceName: Self.deviceName(deviceID: deviceID),
                bitDepth: physicalBitDepth(deviceID: deviceID)
            )
        case .unsupported:
            return .unsupported
        case .heldByOther(let pid):
            return .heldByOtherApp(name: Self.applicationName(pid: pid))
        case .claim:
            // 写入的值被忽略：没人独占时写一次就归本进程。
            var value = currentPID
            var address = Self.hogModeAddress
            let status = AudioObjectSetPropertyData(
                deviceID, &address, 0, nil, UInt32(MemoryLayout<pid_t>.size), &value
            )
            let newOwner = Self.hogModeOwner(deviceID: deviceID)
                .map { ExclusiveOutputOwner(hogModePID: $0, currentPID: currentPID) }
            guard status == noErr, newOwner == .thisProcess else {
                plog("⚠️ Exclusive output refused device=\(deviceID) status=\(status) owner=\(String(describing: newOwner))")
                if case .otherProcess(let pid)? = newOwner {
                    return .heldByOtherApp(name: Self.applicationName(pid: pid))
                }
                return .failed
            }
            heldDeviceID = deviceID
            plog("🎧 Exclusive output claimed device=\(deviceID)")
            return .exclusive(
                deviceName: Self.deviceName(deviceID: deviceID),
                bitDepth: physicalBitDepth(deviceID: deviceID)
            )
        }
    }

    func release() {
        guard let deviceID = heldDeviceID else { return }
        heldDeviceID = nil
        guard Self.deviceIsAlive(deviceID),
              let ownerPID = Self.hogModeOwner(deviceID: deviceID) else { return }
        let owner = ExclusiveOutputOwner(hogModePID: ownerPID, currentPID: getpid())
        // 同一个属性写一次是拿、再写一次是放：不是自己占着就绝不能写。
        guard ExclusiveOutputClaimPolicy.shouldWriteToRelease(owner: owner) else { return }
        var value = pid_t(-1)
        var address = Self.hogModeAddress
        let status = AudioObjectSetPropertyData(
            deviceID, &address, 0, nil, UInt32(MemoryLayout<pid_t>.size), &value
        )
        plog("🎧 Exclusive output released device=\(deviceID) status=\(status)")
    }

    // MARK: - Physical bit depth

    /// 把设备的物理格式换成与目标位深最接近的整数格式，采样率与声道数不变。
    /// `preferNonMixable` 为真时优先选择非混音 Integer Mode 物理格式，供原生
    /// Core Audio Direct HAL 后端绕过系统混音器与浮点转换直接输出。
    /// 返回设备此刻的整数物理位深。
    func matchPhysicalBitDepth(
        _ targetBitDepth: Int,
        deviceID: AudioDeviceID,
        preferNonMixable: Bool = false
    ) async -> Int? {
        guard let streamID = Self.firstOutputStream(deviceID: deviceID),
              let current = Self.physicalFormat(streamID: streamID) else { return nil }
        let available = Self.availablePhysicalFormats(streamID: streamID)
        let candidates = available.map { ranged in
            PhysicalOutputBitDepthPolicy.Candidate(
                bitsPerChannel: Int(ranged.mFormat.mBitsPerChannel),
                channelCount: Int(ranged.mFormat.mChannelsPerFrame),
                isLinearPCM: ranged.mFormat.mFormatID == kAudioFormatLinearPCM,
                isFloat: ranged.mFormat.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                isMixable: ranged.mFormat.mFormatFlags & kAudioFormatFlagIsNonMixable == 0,
                minimumSampleRate: ranged.mSampleRateRange.mMinimum,
                maximumSampleRate: ranged.mSampleRateRange.mMaximum
            )
        }
        guard let index = PhysicalOutputBitDepthPolicy.select(
            from: candidates,
            sampleRate: current.mSampleRate,
            channelCount: Int(current.mChannelsPerFrame),
            targetBitDepth: targetBitDepth,
            preferNonMixable: preferNonMixable
        ) else {
            return Self.integerBitDepth(current)
        }
        var chosen = available[index].mFormat
        chosen.mSampleRate = current.mSampleRate
        guard !Self.sameLayout(chosen, current, ignoringSampleRate: false),
              Self.physicalFormatIsSettable(streamID: streamID) else {
            return Self.integerBitDepth(current)
        }
        var address = Self.physicalFormatAddress
        let status = AudioObjectSetPropertyData(
            streamID, &address, 0, nil,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &chosen
        )
        guard status == noErr else {
            plog("⚠️ Exclusive output bit depth rejected device=\(deviceID) target=\(targetBitDepth) nonMixable=\(preferNonMixable) status=\(status)")
            return Self.integerBitDepth(current)
        }
        if var override = formatOverrides[deviceID], override.streamID == streamID {
            override.applied = chosen
            formatOverrides[deviceID] = override
        } else {
            formatOverrides[deviceID] = FormatOverride(
                streamID: streamID, original: current, applied: chosen
            )
        }
        // 物理格式在 HAL 里异步生效：回读到新值再去配图，最多等半秒。
        for _ in 0..<25 {
            if let now = Self.physicalFormat(streamID: streamID),
               Self.sameLayout(now, chosen, ignoringSampleRate: false) { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        let settled = Self.physicalFormat(streamID: streamID)
        let isIntegerMode = settled.map { $0.mFormatFlags & kAudioFormatFlagIsNonMixable != 0 } ?? false
        plog("🎧 Exclusive output bit depth device=\(deviceID) target=\(targetBitDepth) from=\(current.mBitsPerChannel) to=\(settled?.mBitsPerChannel ?? 0) integerMode=\(isIntegerMode)")
        return settled.flatMap(Self.integerBitDepth)
    }

    /// 把改过位深的设备改回原来的格式。设备已经被别人改成别的格式时不动。
    func restorePhysicalFormats() {
        let overrides = formatOverrides
        formatOverrides.removeAll()
        for (deviceID, override) in overrides {
            guard Self.deviceIsAlive(deviceID),
                  let now = Self.physicalFormat(streamID: override.streamID),
                  Self.sameLayout(now, override.applied, ignoringSampleRate: true) else { continue }
            // 采样率保持现状，只把位深这类排法换回去。
            var restored = override.original
            restored.mSampleRate = now.mSampleRate
            let isAvailable = Self.availablePhysicalFormats(streamID: override.streamID).contains { ranged in
                Self.sameLayout(ranged.mFormat, restored, ignoringSampleRate: true)
                    && ((ranged.mSampleRateRange.mMinimum == 0 && ranged.mSampleRateRange.mMaximum == 0)
                        || (restored.mSampleRate >= ranged.mSampleRateRange.mMinimum - 1
                            && restored.mSampleRate <= ranged.mSampleRateRange.mMaximum + 1))
            }
            guard isAvailable else { continue }
            var address = Self.physicalFormatAddress
            let status = AudioObjectSetPropertyData(
                override.streamID, &address, 0, nil,
                UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &restored
            )
            plog("🎧 Exclusive output restored bit depth device=\(deviceID) to=\(restored.mBitsPerChannel) status=\(status)")
        }
    }

    func physicalBitDepth(deviceID: AudioDeviceID) -> Int? {
        guard let streamID = Self.firstOutputStream(deviceID: deviceID),
              let format = Self.physicalFormat(streamID: streamID) else { return nil }
        return Self.integerBitDepth(format)
    }

    func supportsDoPCarrier(sampleRate: Double, channels: UInt32, deviceID: AudioDeviceID) -> Bool {
        guard let streamID = Self.firstOutputStream(deviceID: deviceID),
              let format = Self.physicalFormat(streamID: streamID),
              let bits = Self.integerBitDepth(format) else { return false }
        return bits >= 24 && format.mChannelsPerFrame == channels
            && DirectPCMOutputSampleRatePolicy.hardwareMatches(
                requestedSampleRate: sampleRate,
                actualHardwareSampleRate: format.mSampleRate,
                maximumSampleRate: CoreAudioDirectOutputPolicy.maximumDoPSampleRate
            )
    }

    nonisolated static func firstOutputStreamID(deviceID: AudioDeviceID) -> AudioStreamID? {
        firstOutputStream(deviceID: deviceID)
    }

    nonisolated static func streamVirtualFormat(streamID: AudioStreamID) -> AudioStreamBasicDescription? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyVirtualFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(streamID, &address, 0, nil, &size, &format)
        return status == noErr ? format : nil
    }

    // MARK: - Core Audio helpers

    private static var hogModeAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyHogMode,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static var physicalFormatAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyPhysicalFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func hogModeOwner(deviceID: AudioDeviceID) -> pid_t? {
        var address = hogModeAddress
        var owner = pid_t(-1)
        var size = UInt32(MemoryLayout<pid_t>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &owner)
        return status == noErr ? owner : nil
    }

    private static func hogModeIsSettable(deviceID: AudioDeviceID) -> Bool {
        var address = hogModeAddress
        var settable = DarwinBoolean(false)
        return AudioObjectIsPropertySettable(deviceID, &address, &settable) == noErr
            && settable.boolValue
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

    private nonisolated static func firstOutputStream(deviceID: AudioDeviceID) -> AudioStreamID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr,
              dataSize >= MemoryLayout<AudioStreamID>.size else { return nil }
        var streams = [AudioStreamID](
            repeating: 0,
            count: Int(dataSize) / MemoryLayout<AudioStreamID>.size
        )
        let status = streams.withUnsafeMutableBytes { bytes in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, bytes.baseAddress!)
        }
        return status == noErr ? streams.first : nil
    }

    private static func physicalFormat(streamID: AudioStreamID) -> AudioStreamBasicDescription? {
        var address = physicalFormatAddress
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(streamID, &address, 0, nil, &size, &format)
        return status == noErr ? format : nil
    }

    private static func physicalFormatIsSettable(streamID: AudioStreamID) -> Bool {
        var address = physicalFormatAddress
        var settable = DarwinBoolean(false)
        return AudioObjectIsPropertySettable(streamID, &address, &settable) == noErr
            && settable.boolValue
    }

    private static func availablePhysicalFormats(
        streamID: AudioStreamID
    ) -> [AudioStreamRangedDescription] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyAvailablePhysicalFormats,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(streamID, &address, 0, nil, &dataSize) == noErr,
              dataSize >= MemoryLayout<AudioStreamRangedDescription>.size else { return [] }
        var formats = [AudioStreamRangedDescription](
            repeating: AudioStreamRangedDescription(),
            count: Int(dataSize) / MemoryLayout<AudioStreamRangedDescription>.size
        )
        let status = formats.withUnsafeMutableBytes { bytes in
            AudioObjectGetPropertyData(streamID, &address, 0, nil, &dataSize, bytes.baseAddress!)
        }
        return status == noErr ? formats : []
    }

    private static func sameLayout(
        _ lhs: AudioStreamBasicDescription,
        _ rhs: AudioStreamBasicDescription,
        ignoringSampleRate: Bool
    ) -> Bool {
        lhs.mFormatID == rhs.mFormatID
            && lhs.mFormatFlags == rhs.mFormatFlags
            && lhs.mBitsPerChannel == rhs.mBitsPerChannel
            && lhs.mBytesPerFrame == rhs.mBytesPerFrame
            && lhs.mChannelsPerFrame == rhs.mChannelsPerFrame
            && (ignoringSampleRate || abs(lhs.mSampleRate - rhs.mSampleRate) < 1)
    }

    /// 浮点物理格式(内置扬声器常见)不报位深：32bit 浮点不是用户在意的那个数。
    private static func integerBitDepth(_ format: AudioStreamBasicDescription) -> Int? {
        guard format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat == 0,
              format.mBitsPerChannel > 0 else { return nil }
        return Int(format.mBitsPerChannel)
    }

    private static func deviceName(deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &name) { pointer in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, pointer)
        }
        guard status == noErr, let value = name?.takeRetainedValue() as String?,
              !value.isEmpty else { return nil }
        return value
    }

    private static func applicationName(pid: pid_t) -> String? {
        NSRunningApplication(processIdentifier: pid)?.localizedName
    }
}

// MARK: - Core Audio Direct HAL Output Backend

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
/// Bypasses `AVAudioEngine`'s `Float32`/384 kHz graph so High-Fidelity Direct
/// playback can drive non-mixable Integer Mode (`kAudioFormatFlagIsNonMixable`),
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
            guard playing.load(ordering: .acquiring) else {
                for i in 0..<buffers.count {
                    if let data = buffers[i].mData {
                        memset(data, 0, Int(buffers[i].mDataByteSize))
                    }
                }
                return
            }

            let bpf = hardwareFormat.bytesPerFrame
            guard bpf > 0, let firstData = buffers[0].mData else { return }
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
                let gain = isDSDCarrier ? 1.0 : Double(bitPattern: volumeBits.load(ordering: .acquiring))
                let rendered = ringBuffer.readAndPack(
                    frameCount: frameCount,
                    destinationBuffers: UnsafePointer(rawPtrs),
                    destinationBufferCount: dstCount,
                    format: hardwareFormat,
                    gain: gain,
                    isDSDCarrier: isDSDCarrier,
                    ditherState: &ditherState
                )
                if rendered > 0 {
                    renderedFrames.wrappingAdd(Int64(rendered), ordering: .releasing)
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

    init(
        deviceID: AudioDeviceID,
        sampleRate: Double,
        channelCount: AVAudioChannelCount,
        isDSDCarrier: Bool,
        onNeedsRecovery: @escaping @Sendable (String) -> Void
    ) throws {
        guard let streamID = ExclusiveOutputDeviceController.firstOutputStreamID(deviceID: deviceID),
              let virtualASBD = ExclusiveOutputDeviceController.streamVirtualFormat(streamID: streamID),
              let hwFormat = CoreAudioHardwareSampleFormat(asbd: virtualASBD) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
        }
        guard abs(virtualASBD.mSampleRate - sampleRate) < 1,
              hwFormat.channelCount >= Int(channelCount) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
        }
        if isDSDCarrier, hwFormat.encoding == .signedInt16 {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
        }

        self.deviceID = deviceID
        self.streamID = streamID
        self.sampleRate = virtualASBD.mSampleRate
        self.channelCount = AVAudioChannelCount(hwFormat.channelCount)
        self.hardwareFormat = hwFormat
        self.isDSDCarrier = isDSDCarrier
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

    /// Offline constructor for deterministic unit testing of ring-buffer and DMA packing.
    init(
        offlineFormat: CoreAudioHardwareSampleFormat,
        sampleRate: Double,
        isDSDCarrier: Bool
    ) {
        self.deviceID = AudioDeviceID(kAudioObjectUnknown)
        self.streamID = AudioStreamID(kAudioObjectUnknown)
        self.sampleRate = sampleRate
        self.channelCount = AVAudioChannelCount(offlineFormat.channelCount)
        self.hardwareFormat = offlineFormat
        self.isDSDCarrier = isDSDCarrier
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
        let tornDown = stateLock.withLock { isTornDown }
        guard !tornDown, let procID = ioProcID else { return false }
        // Drain any already-enqueued buffers into the ring before starting DMA.
        feederQueue.sync { [weak self] in self?.pumpFeederLockedOnQueue() }
        renderState.playing.store(true, ordering: .releasing)
        let alreadyStarted = stateLock.withLock { isStarted }
        if !alreadyStarted {
            let status = AudioDeviceStart(deviceID, procID)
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
    func renderOffline(into outputList: UnsafeMutablePointer<AudioBufferList>) -> Int64 {
        feederQueue.sync { [weak self] in self?.pumpFeederLockedOnQueue() }
        renderState.playing.store(true, ordering: .releasing)
        let before = renderState.renderedFrames.load(ordering: .relaxed)
        renderState.render(into: outputList)
        let after = renderState.renderedFrames.load(ordering: .acquiring)
        feederQueue.sync { [weak self] in self?.drainCompletionsOnQueue() }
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
