#if os(macOS)
import AppKit
import CoreAudio
import Foundation
import PrimuseKit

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

    private struct SampleRateOverride {
        let original: Double
        var applied: Double
    }

    private var formatOverrides: [AudioDeviceID: FormatOverride] = [:]
    private var sampleRateOverrides: [AudioDeviceID: SampleRateOverride] = [:]
    var onRestorePhysicalFormatsForTesting: ((_ restoringSampleRate: Bool) -> Void)?

    struct HardwareBridge {
        var deviceIsAlive: @MainActor (AudioDeviceID) -> Bool = ExclusiveOutputDeviceController.deviceIsAlive
        var physicalFormat: @MainActor (AudioStreamID) -> AudioStreamBasicDescription? = ExclusiveOutputDeviceController.physicalFormat
        var availablePhysicalFormats: @MainActor (AudioStreamID) -> [AudioStreamRangedDescription] = ExclusiveOutputDeviceController.availablePhysicalFormats
        var setPhysicalFormat: @MainActor (AudioStreamBasicDescription, AudioStreamID) -> OSStatus = ExclusiveOutputDeviceController.setPhysicalFormat
        var nominalSampleRate: @MainActor (AudioDeviceID) -> Double = ExclusiveOutputDeviceController.nominalSampleRate
        var setNominalSampleRate: @MainActor (Double, AudioDeviceID) -> OSStatus = ExclusiveOutputDeviceController.setNominalSampleRate
    }

    var hardwareBridge = HardwareBridge()

    var hasFormatOverride: Bool {
        !formatOverrides.isEmpty
    }

    var hasNonMixableOverride: Bool {
        formatOverrides.values.contains {
            $0.applied.mFormatFlags & kAudioFormatFlagIsNonMixable != 0
        }
    }

    var hasSampleRateOverride: Bool {
        !sampleRateOverrides.isEmpty
    }

    func recordNominalSampleRateOverride(
        deviceID: AudioDeviceID,
        original: Double,
        applied: Double
    ) {
        guard original.isFinite, original > 0, applied.isFinite, applied > 0 else { return }
        if var existing = sampleRateOverrides[deviceID] {
            if abs(applied - existing.original) < 1 {
                sampleRateOverrides.removeValue(forKey: deviceID)
            } else {
                existing.applied = applied
                sampleRateOverrides[deviceID] = existing
            }
        } else if abs(applied - original) >= 1 {
            sampleRateOverrides[deviceID] = SampleRateOverride(original: original, applied: applied)
        }
    }

    func registerOverridesForTesting(
        deviceID: AudioDeviceID,
        streamID: AudioStreamID = AudioStreamID(kAudioObjectUnknown),
        nonMixable: Bool,
        originalSampleRate: Double,
        appliedSampleRate: Double
    ) {
        var original = AudioStreamBasicDescription()
        original.mSampleRate = originalSampleRate
        original.mFormatID = kAudioFormatLinearPCM
        original.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
        original.mBitsPerChannel = 24
        original.mChannelsPerFrame = 2
        original.mBytesPerFrame = 6
        var applied = original
        applied.mSampleRate = appliedSampleRate
        if nonMixable {
            applied.mFormatFlags |= kAudioFormatFlagIsNonMixable
        }
        formatOverrides[deviceID] = FormatOverride(
            streamID: streamID,
            original: original,
            applied: applied
        )
        recordNominalSampleRateOverride(
            deviceID: deviceID,
            original: originalSampleRate,
            applied: appliedSampleRate
        )
    }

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

    /// 把改过位深（及 Direct HAL 改过的高采样率）的设备改回原来的格式。设备已经被别人改成别的格式时不动。
    @discardableResult
    func restorePhysicalFormats(restoringSampleRate: Bool = false) -> Bool {
        onRestorePhysicalFormatsForTesting?(restoringSampleRate)
        let overrides = formatOverrides
        let rateOverrides = sampleRateOverrides
        var didRestore = false

        for (deviceID, override) in overrides {
            guard hardwareBridge.deviceIsAlive(deviceID),
                  let now = hardwareBridge.physicalFormat(override.streamID),
                  Self.sameLayout(now, override.applied, ignoringSampleRate: true) else {
                formatOverrides.removeValue(forKey: deviceID)
                continue
            }
            let available = hardwareBridge.availablePhysicalFormats(override.streamID)
            var candidateRates: [Double] = []
            if restoringSampleRate {
                if let rateOverride = rateOverrides[deviceID],
                   abs(now.mSampleRate - rateOverride.applied) < 1 {
                    candidateRates.append(rateOverride.original)
                }
                candidateRates.append(override.original.mSampleRate)
                candidateRates.append(now.mSampleRate)
            } else {
                // 采样率保持现状，只把位深这类排法换回去；若原格式不支持当前采样率则回退到原采样率。
                candidateRates.append(now.mSampleRate)
                candidateRates.append(override.original.mSampleRate)
            }
            guard let targetRate = candidateRates.first(where: { rate in
                rate.isFinite && rate > 0 && available.contains { ranged in
                    Self.sameLayout(ranged.mFormat, override.original, ignoringSampleRate: true)
                        && ((ranged.mSampleRateRange.mMinimum == 0 && ranged.mSampleRateRange.mMaximum == 0)
                            || (rate >= ranged.mSampleRateRange.mMinimum - 1
                                && rate <= ranged.mSampleRateRange.mMaximum + 1))
                }
            }) else {
                plog("⚠️ Exclusive output kept format override device=\(deviceID): no matching restore rate")
                continue
            }

            var restored = override.original
            restored.mSampleRate = targetRate
            var status = hardwareBridge.setPhysicalFormat(restored, override.streamID)
            if status != noErr, abs(now.mSampleRate - targetRate) >= 1 {
                _ = hardwareBridge.setNominalSampleRate(targetRate, deviceID)
                status = hardwareBridge.setPhysicalFormat(restored, override.streamID)
            }
            if status == noErr {
                formatOverrides.removeValue(forKey: deviceID)
                didRestore = true
                if abs(now.mSampleRate - targetRate) >= 1,
                   abs(hardwareBridge.nominalSampleRate(deviceID) - targetRate) >= 1 {
                    _ = hardwareBridge.setNominalSampleRate(targetRate, deviceID)
                }
            } else {
                plog("⚠️ Exclusive output failed to restore bit depth device=\(deviceID) to=\(restored.mBitsPerChannel) sr=\(Int(targetRate)) status=\(status); retaining override")
                continue
            }
            plog("🎧 Exclusive output restored bit depth device=\(deviceID) to=\(restored.mBitsPerChannel) sr=\(Int(targetRate)) status=\(status)")
        }

        if restoringSampleRate {
            for (deviceID, rateOverride) in rateOverrides {
                guard hardwareBridge.deviceIsAlive(deviceID) else {
                    sampleRateOverrides.removeValue(forKey: deviceID)
                    continue
                }
                let liveRate = hardwareBridge.nominalSampleRate(deviceID)
                guard liveRate > 0, abs(liveRate - rateOverride.applied) < 1 else {
                    sampleRateOverrides.removeValue(forKey: deviceID)
                    continue
                }
                let status = hardwareBridge.setNominalSampleRate(rateOverride.original, deviceID)
                if status == noErr {
                    sampleRateOverrides.removeValue(forKey: deviceID)
                    didRestore = true
                } else {
                    plog("⚠️ Exclusive output failed to restore sample rate device=\(deviceID) from=\(Int(liveRate)) to=\(Int(rateOverride.original)) status=\(status); retaining override")
                    continue
                }
                plog("🎧 Exclusive output restored sample rate device=\(deviceID) from=\(Int(liveRate)) to=\(Int(rateOverride.original)) status=\(status)")
            }
        }
        return didRestore
    }

    func physicalBitDepth(deviceID: AudioDeviceID) -> Int? {
        guard let streamID = Self.firstOutputStream(deviceID: deviceID),
              let format = Self.physicalFormat(streamID: streamID) else { return nil }
        return Self.integerBitDepth(format)
    }

    func supportsDoPCarrier(
        sampleRate: Double,
        channels: UInt32,
        deviceID: AudioDeviceID,
        requireNonMixable: Bool = false
    ) -> Bool {
        guard let streamID = Self.firstOutputStream(deviceID: deviceID),
              let format = Self.physicalFormat(streamID: streamID),
              let bits = Self.integerBitDepth(format) else { return false }
        if requireNonMixable {
            guard format.mFormatFlags & kAudioFormatFlagIsNonMixable != 0,
                  let virtualASBD = Self.streamVirtualFormat(streamID: streamID),
                  let hwFormat = CoreAudioHardwareSampleFormat(asbd: virtualASBD),
                  hwFormat.supportsDirectDoP else {
                return false
            }
        }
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

    private static func nominalSampleRate(deviceID: AudioDeviceID) -> Double {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Double = 0
        var size = UInt32(MemoryLayout<Double>.size)
        return AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate) == noErr ? rate : 0
    }

    @discardableResult
    private static func setNominalSampleRate(_ rate: Double, deviceID: AudioDeviceID) -> OSStatus {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var mutableRate = rate
        return AudioObjectSetPropertyData(
            deviceID, &address, 0, nil,
            UInt32(MemoryLayout<Double>.size), &mutableRate
        )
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

    @discardableResult
    private static func setPhysicalFormat(_ format: AudioStreamBasicDescription, streamID: AudioStreamID) -> OSStatus {
        var address = physicalFormatAddress
        var mutableFormat = format
        return AudioObjectSetPropertyData(
            streamID, &address, 0, nil,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &mutableFormat
        )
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
#endif
