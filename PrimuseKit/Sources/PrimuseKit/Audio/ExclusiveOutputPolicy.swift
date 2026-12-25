import Foundation
#if os(macOS) || os(iOS)
import Synchronization
#endif

/// Mac「独占输出设备」(Core Audio hog mode)这一刻是谁占着。Core Audio 用 pid
/// 表示占用者，-1 表示没有进程独占。
public enum ExclusiveOutputOwner: Equatable, Sendable {
    case nobody
    case thisProcess
    case otherProcess(pid: Int32)

    public init(hogModePID: Int32, currentPID: Int32) {
        if hogModePID < 0 {
            self = .nobody
        } else if hogModePID == currentPID {
            self = .thisProcess
        } else {
            self = .otherProcess(pid: hogModePID)
        }
    }
}

/// 要不要去拿独占、拿不到时怎么报。
///
/// Core Audio 把 hog mode 当开关用：写入的值被忽略，没人独占时写一次是拿下，
/// 本进程独占时写一次是放掉，别的进程独占时写了也不变。所以只有「没人独占」
/// 时才写，放掉时也必须先确认占用者是自己，否则一次「放掉」会变成「拿下」。
public enum ExclusiveOutputClaimPolicy {
    public enum Decision: Equatable, Sendable {
        /// 已经是本进程独占，不用再写。
        case alreadyHeld
        /// 没人独占，去拿。
        case claim
        /// 别的 App 正独占这台设备，不抢，按共享方式继续播。
        case heldByOther(pid: Int32)
        /// AirPlay、蓝牙这类系统管理的无线输出，或这台设备的独占属性不可写。
        case unsupported
    }

    public static func decision(
        owner: ExclusiveOutputOwner,
        isSettable: Bool,
        isSystemManagedWireless: Bool
    ) -> Decision {
        if case .thisProcess = owner { return .alreadyHeld }
        guard !isSystemManagedWireless, isSettable else { return .unsupported }
        switch owner {
        case .nobody: return .claim
        case .otherProcess(let pid): return .heldByOther(pid: pid)
        case .thisProcess: return .alreadyHeld
        }
    }

    /// 放掉独占前的检查：只有占用者是本进程时才写。
    public static func shouldWriteToRelease(owner: ExclusiveOutputOwner) -> Bool {
        owner == .thisProcess
    }
}

/// 独占输出时让设备的物理位深跟随歌曲。
public enum PhysicalOutputBitDepthPolicy {
    /// 设备该工作在多少位。nil 表示不动设备(有损格式、读不到位深)。
    ///
    /// DoP 的标记在 24bit 采样的高 8 位，低于 24bit 会被截掉；DSD 转 PCM 也按
    /// 24bit 给。PCM 的位深向上取到 16/24/32 这三档，设备只认这几种。
    public static func targetBitDepth(
        sourceBitDepth: Int?,
        carriesDSD: Bool,
        preservesProcessingHeadroom: Bool = false
    ) -> Int? {
        if carriesDSD { return 24 }
        guard let bits = sourceBitDepth, bits > 0 else {
            return preservesProcessingHeadroom ? 24 : nil
        }
        let effectiveBits = preservesProcessingHeadroom ? max(24, bits) : bits
        switch effectiveBits {
        case ...16: return 16
        case ...24: return 24
        default: return 32
        }
    }

    /// 设备列出的一种物理格式。
    public struct Candidate: Equatable, Sendable {
        public let bitsPerChannel: Int
        public let channelCount: Int
        public let isLinearPCM: Bool
        public let isFloat: Bool
        /// 不可混音的格式(AC-3 直通这类)要整台设备配合，不在这里用。
        public let isMixable: Bool
        /// 支持的采样率范围；两端都是 0 表示任意采样率。
        public let minimumSampleRate: Double
        public let maximumSampleRate: Double

        public init(
            bitsPerChannel: Int,
            channelCount: Int,
            isLinearPCM: Bool,
            isFloat: Bool,
            isMixable: Bool,
            minimumSampleRate: Double,
            maximumSampleRate: Double
        ) {
            self.bitsPerChannel = bitsPerChannel
            self.channelCount = channelCount
            self.isLinearPCM = isLinearPCM
            self.isFloat = isFloat
            self.isMixable = isMixable
            self.minimumSampleRate = minimumSampleRate
            self.maximumSampleRate = maximumSampleRate
        }

        func supports(sampleRate: Double) -> Bool {
            if minimumSampleRate == 0, maximumSampleRate == 0 { return true }
            return sampleRate >= minimumSampleRate - 1 && sampleRate <= maximumSampleRate + 1
        }
    }

    /// 从设备列出的物理格式里挑一个，返回下标。只考虑整数线性 PCM、可混音、
    /// 声道数和采样率都不变的格式；位深正好相等的优先，没有就取比它大的里
    /// 最小的，再没有就取最大的。同一位深有多种排法时取设备列出的第一个。
    /// `preferNonMixable` 为真时优先选择不可混音的 Integer Mode 格式，
    /// 设备没有不可混音格式时自动回退到可混音整数格式。
    public static func select(
        from candidates: [Candidate],
        sampleRate: Double,
        channelCount: Int,
        targetBitDepth: Int,
        preferNonMixable: Bool = false
    ) -> Int? {
        func bestIndex(in pool: [Int]) -> Int? {
            if let exact = pool.first(where: { candidates[$0].bitsPerChannel == targetBitDepth }) {
                return exact
            }
            let deeper = pool.filter { candidates[$0].bitsPerChannel > targetBitDepth }
            if let smallestDeeper = deeper.min(by: { lhs, rhs in
                candidates[lhs].bitsPerChannel < candidates[rhs].bitsPerChannel
                    || (candidates[lhs].bitsPerChannel == candidates[rhs].bitsPerChannel && lhs < rhs)
            }) {
                return smallestDeeper
            }
            return pool.max { lhs, rhs in
                candidates[lhs].bitsPerChannel < candidates[rhs].bitsPerChannel
                    || (candidates[lhs].bitsPerChannel == candidates[rhs].bitsPerChannel && lhs > rhs)
            }
        }
        let matching = candidates.indices.filter { index in
            let candidate = candidates[index]
            return candidate.isLinearPCM
                && !candidate.isFloat
                && candidate.bitsPerChannel > 0
                && candidate.channelCount == channelCount
                && candidate.supports(sampleRate: sampleRate)
        }
        if preferNonMixable {
            let nonMixable = matching.filter { !candidates[$0].isMixable }
            if let chosen = bestIndex(in: nonMixable) { return chosen }
        }
        let mixable = matching.filter { candidates[$0].isMixable }
        return bestIndex(in: mixable)
    }
}

/// Decides when macOS playback should bypass `AVAudioEngine` and output
/// straight through Core Audio HAL (`AudioDeviceCreateIOProcID`) to enable
/// true non-mixable Integer Mode, 705.6/768 kHz PCM, and DSD256/DSD512 DoP.
public enum CoreAudioDirectOutputPolicy {
    public static let minimumSampleRate = 8_000.0
    public static let maximumPCMSampleRate = 768_000.0
    public static let maximumDoPSampleRate = 1_411_200.0

    public static func maximumSampleRate(isDSDCarrier: Bool) -> Double {
        isDSDCarrier ? maximumDoPSampleRate : maximumPCMSampleRate
    }

    public static func isValidSampleRate(_ sampleRate: Double, isDSDCarrier: Bool) -> Bool {
        sampleRate.isFinite
            && sampleRate >= minimumSampleRate
            && sampleRate <= maximumSampleRate(isDSDCarrier: isDSDCarrier)
    }

    public static func shouldUseDirectHALBackend(
        directHALEnabled: Bool,
        outputModeIsHighFidelity: Bool,
        isExclusiveOutputHeld: Bool,
        usesAirPlaySampleBuffer: Bool,
        isSystemManagedWireless: Bool,
        targetSampleRate: Double,
        isDSDCarrier: Bool,
        hasDirectDSPProcessing: Bool
    ) -> Bool {
        guard directHALEnabled,
              outputModeIsHighFidelity,
              !usesAirPlaySampleBuffer,
              !isSystemManagedWireless,
              (!hasDirectDSPProcessing || isDSDCarrier),
              isValidSampleRate(targetSampleRate, isDSDCarrier: isDSDCarrier) else {
            return false
        }
        return isExclusiveOutputHeld
            || targetSampleRate > DirectPCMOutputSampleRatePolicy.maximumSampleRate
    }

    /// Automatic negotiation of non-mixable Integer Mode (`kAudioFormatFlagIsNonMixable`,
    /// required for bit-exact Integer Mode and Direct HAL DoP) is only permitted when
    /// Exclusive Output (Hog Mode) is actively held on the target device.
    public static func canNegotiateNonMixableFormat(
        directHALEnabled: Bool,
        isExclusiveOutputHeld: Bool
    ) -> Bool {
        directHALEnabled && isExclusiveOutputHeld
    }

    /// A DoP carrier rejection or start failure falls back to PCM for the current
    /// DSD track only; it must not suppress Direct HAL for subsequent PCM tracks
    /// (or for the current track's DSD-to-PCM fallback).
    public static func shouldSuppressSessionOnFailure(isDSDCarrier: Bool) -> Bool {
        !isDSDCarrier
    }

    /// Whether Core Audio Direct HAL takes precedence over 64-bit EQ / ReplayGain
    /// on the active High-Fidelity route.
    ///
    /// Direct HAL bypasses `AVAudioEngine`, so EQ and ReplayGain are bypassed
    /// whenever Direct HAL is eligible for the wired route and target sample rate
    /// (Exclusive Mode or >384 kHz PCM / DoP), matching the documented UI contract.
    public static func bypassesDirectDSP(
        directHALEnabled: Bool,
        outputModeIsHighFidelity: Bool,
        isExclusiveOutputHeld: Bool,
        usesAirPlaySampleBuffer: Bool,
        isSystemManagedWireless: Bool,
        targetSampleRate: Double,
        isDSDCarrier: Bool
    ) -> Bool {
        shouldUseDirectHALBackend(
            directHALEnabled: directHALEnabled,
            outputModeIsHighFidelity: outputModeIsHighFidelity,
            isExclusiveOutputHeld: isExclusiveOutputHeld,
            usesAirPlaySampleBuffer: usesAirPlaySampleBuffer,
            isSystemManagedWireless: isSystemManagedWireless,
            targetSampleRate: targetSampleRate,
            isDSDCarrier: isDSDCarrier,
            hasDirectDSPProcessing: false
        )
    }
}

/// Pure description of a Core Audio HAL output stream's virtual sample format.
public struct CoreAudioHardwareSampleFormat: Equatable, Sendable {
    public enum Encoding: Equatable, Sendable {
        case float32
        case signedInt16
        case signedInt24Packed
        case signedInt24In32Low
        case signedInt24In32High
        case signedInt32
    }

    public let encoding: Encoding
    public let channelCount: Int
    public let isInterleaved: Bool
    public let isBigEndian: Bool
    public let isNonMixable: Bool
    public let bytesPerFrame: Int

    public init(
        encoding: Encoding,
        channelCount: Int,
        isInterleaved: Bool,
        isBigEndian: Bool,
        isNonMixable: Bool,
        bytesPerFrame: Int
    ) {
        self.encoding = encoding
        self.channelCount = channelCount
        self.isInterleaved = isInterleaved
        self.isBigEndian = isBigEndian
        self.isNonMixable = isNonMixable
        self.bytesPerFrame = bytesPerFrame
    }

    public var bytesPerSample: Int {
        switch encoding {
        case .signedInt16: 2
        case .signedInt24Packed: 3
        case .float32, .signedInt24In32Low, .signedInt24In32High, .signedInt32: 4
        }
    }

    /// DoP is only valid on a non-mixable integer hardware path of at least
    /// 24 bits with no floating-point conversion or system mixing.
    public var supportsDirectDoP: Bool {
        guard isNonMixable else { return false }
        switch encoding {
        case .signedInt24Packed, .signedInt24In32Low, .signedInt24In32High, .signedInt32:
            return true
        case .float32, .signedInt16:
            return false
        }
    }
}

/// Real-time-safe (zero-allocation, zero-lock) sample packer converting
/// non-interleaved `Float32` frames into any Core Audio HAL virtual format.
///
/// - DoP DSD carriers recover and pack exact 24-bit words with zero gain and zero dither,
///   maintaining continuous `0x05`/`0xFA` marker phase across idle/underrun boundaries and
///   filling any extra hardware channels (`ch >= sourceChannelCount`) with phase-matched DoP idle words.
/// - Unity PCM (`gain == 1.0`, no ramp) converts bit-exactly with zero dither.
/// - Scaled integer non-DoP PCM (`gain != 1.0` or active ramp) applies 1-LSB TPDF dither in 64-bit Double.
public enum CoreAudioSamplePacker {
    public static func pack(
        sourceChannels: UnsafePointer<UnsafePointer<Float>>,
        sourceChannelCount: Int,
        frameOffset: Int = 0,
        frameCount: Int,
        destinationBuffers: UnsafePointer<UnsafeMutableRawPointer>,
        destinationBufferCount: Int,
        destinationFrameOffset: Int = 0,
        format: CoreAudioHardwareSampleFormat,
        gain: Double,
        endGain: Double? = nil,
        isDSDCarrier: Bool,
        ditherState: inout UInt64,
        dopMarkerOdd: UnsafeMutablePointer<Bool>? = nil
    ) {
        withOptionalDestinationBuffers(destinationBuffers, count: destinationBufferCount) { optionalPtrs in
            pack(
                sourceChannels: sourceChannels,
                sourceChannelCount: sourceChannelCount,
                frameOffset: frameOffset,
                frameCount: frameCount,
                destinationBuffers: optionalPtrs,
                destinationBufferCount: destinationBufferCount,
                destinationFrameOffset: destinationFrameOffset,
                format: format,
                gain: gain,
                endGain: endGain,
                isDSDCarrier: isDSDCarrier,
                ditherState: &ditherState,
                dopMarkerOdd: dopMarkerOdd
            )
        }
    }

    /// Real-time-safe overload supporting optional destination buffer slots so
    /// non-interleaved Core Audio outputs with disabled/empty `mData == nil`
    /// channels are skipped safely instead of aliasing channel 0.
    public static func pack(
        sourceChannels: UnsafePointer<UnsafePointer<Float>>,
        sourceChannelCount: Int,
        frameOffset: Int = 0,
        frameCount: Int,
        destinationBuffers: UnsafePointer<UnsafeMutableRawPointer?>,
        destinationBufferCount: Int,
        destinationFrameOffset: Int = 0,
        format: CoreAudioHardwareSampleFormat,
        gain: Double,
        endGain: Double? = nil,
        isDSDCarrier: Bool,
        ditherState: inout UInt64,
        dopMarkerOdd: UnsafeMutablePointer<Bool>? = nil
    ) {
        guard frameCount > 0, format.channelCount > 0, sourceChannelCount > 0, destinationBufferCount > 0 else { return }
        let startGain: Double = isDSDCarrier ? 1.0 : (gain.isFinite ? max(0, gain) : 1.0)
        let resolvedEndGain: Double = isDSDCarrier ? 1.0 : ((endGain?.isFinite == true ? max(0, endGain!) : startGain))
        let isRamping = !isDSDCarrier && abs(resolvedEndGain - startGain) > 1e-9
        let constantUnity = !isRamping && abs(startGain - 1.0) < 1e-9
        let channels = format.channelCount
        let bytesPerSample = format.bytesPerSample
        let denom = Double(max(1, frameCount))

        for frame in 0..<frameCount {
            let srcIndex = frameOffset + frame
            let dstFrame = destinationFrameOffset + frame
            let frameGain = isRamping
                ? (startGain + (resolvedEndGain - startGain) * (Double(frame) / denom))
                : startGain
            let isUnity = constantUnity || (!isRamping && abs(frameGain - 1.0) < 1e-9)
            let shouldDither = !isDSDCarrier && !isUnity

            let frameDoPOdd: Bool?
            if isDSDCarrier {
                if let phasePtr = dopMarkerOdd {
                    let currentOdd = phasePtr.pointee
                    phasePtr.pointee = !currentOdd
                    frameDoPOdd = currentOdd
                } else {
                    frameDoPOdd = nil
                }
            } else {
                frameDoPOdd = nil
            }

            let inferredFallbackOdd: Bool = {
                guard isDSDCarrier, frameDoPOdd == nil, channels > sourceChannelCount else { return false }
                let refWord = Int32((Double(sourceChannels[0][srcIndex]) * 8_388_608.0).rounded())
                let marker = UInt8(truncatingIfNeeded: refWord >> 16)
                return marker == 0xFA
            }()

            for ch in 0..<channels {
                let dstPtr: UnsafeMutableRawPointer
                if format.isInterleaved {
                    guard let base = destinationBuffers[0] else { continue }
                    dstPtr = base.advanced(by: dstFrame * format.bytesPerFrame + ch * bytesPerSample)
                } else {
                    guard ch < destinationBufferCount, let base = destinationBuffers[ch] else { continue }
                    dstPtr = base.advanced(by: dstFrame * bytesPerSample)
                }

                if isDSDCarrier {
                    let word: Int32
                    if ch < sourceChannelCount {
                        let sample = sourceChannels[ch][srcIndex]
                        let finite = sample.isFinite ? sample : 0
                        let rawWord = Int32((Double(finite) * 8_388_608.0).rounded())
                        if let odd = frameDoPOdd {
                            word = stampDoPMarker(word: rawWord, oddPhase: odd)
                        } else {
                            word = rawWord
                        }
                    } else {
                        word = dopIdleWord(oddPhase: frameDoPOdd ?? inferredFallbackOdd)
                    }
                    write24BitWord(word, to: dstPtr, encoding: format.encoding, isBigEndian: format.isBigEndian)
                    continue
                }

                let sample: Float = ch < sourceChannelCount ? sourceChannels[ch][srcIndex] : 0
                writeSample(
                    sample,
                    to: dstPtr,
                    encoding: format.encoding,
                    isBigEndian: format.isBigEndian,
                    gain: frameGain,
                    isUnity: isUnity,
                    shouldDither: shouldDither,
                    ditherState: &ditherState
                )
            }
        }
    }

    @inline(__always)
    private static func writeSample(
        _ sample: Float,
        to dst: UnsafeMutableRawPointer,
        encoding: CoreAudioHardwareSampleFormat.Encoding,
        isBigEndian: Bool,
        gain: Double,
        isUnity: Bool,
        shouldDither: Bool,
        ditherState: inout UInt64
    ) {
        let finite = sample.isFinite ? sample : 0
        switch encoding {
        case .float32:
            let out: Float = isUnity ? finite : Float(Double(finite) * gain)
            let bits = isBigEndian ? out.bitPattern.bigEndian : out.bitPattern.littleEndian
            dst.storeBytes(of: bits, as: UInt32.self)

        case .signedInt16:
            let scaled = isUnity ? Double(finite) : Double(finite) * gain
            let clamped = min(max(scaled, -1.0), 1.0)
            let raw: Double
            if shouldDither {
                let dither = nextUniform(&ditherState) - nextUniform(&ditherState)
                raw = (clamped * 32_768.0 + dither).rounded(.toNearestOrEven)
            } else {
                raw = (clamped * 32_768.0).rounded(.toNearestOrEven)
            }
            let value = Int16(min(max(raw, -32_768.0), 32_767.0))
            let bits = isBigEndian ? value.bigEndian : value.littleEndian
            dst.storeBytes(of: bits, as: Int16.self)

        case .signedInt24Packed:
            let word = quantize24(finite, gain: gain, isUnity: isUnity, shouldDither: shouldDither, ditherState: &ditherState)
            let b0 = UInt8(truncatingIfNeeded: word)
            let b1 = UInt8(truncatingIfNeeded: word >> 8)
            let b2 = UInt8(truncatingIfNeeded: word >> 16)
            let bytes = dst.assumingMemoryBound(to: UInt8.self)
            if isBigEndian {
                bytes[0] = b2; bytes[1] = b1; bytes[2] = b0
            } else {
                bytes[0] = b0; bytes[1] = b1; bytes[2] = b2
            }

        case .signedInt24In32Low:
            let word = quantize24(finite, gain: gain, isUnity: isUnity, shouldDither: shouldDither, ditherState: &ditherState)
            let bits = isBigEndian ? word.bigEndian : word.littleEndian
            dst.storeBytes(of: bits, as: Int32.self)

        case .signedInt24In32High:
            let word = quantize24(finite, gain: gain, isUnity: isUnity, shouldDither: shouldDither, ditherState: &ditherState)
            let shifted = UInt32(bitPattern: word) << 8
            let bits = isBigEndian ? shifted.bigEndian : shifted.littleEndian
            dst.storeBytes(of: bits, as: UInt32.self)

        case .signedInt32:
            let scaled = isUnity ? Double(finite) : Double(finite) * gain
            let clamped = min(max(scaled, -1.0), 1.0)
            let raw: Double
            if shouldDither {
                let dither = nextUniform(&ditherState) - nextUniform(&ditherState)
                raw = (clamped * 2_147_483_648.0 + dither).rounded(.toNearestOrEven)
            } else {
                raw = (clamped * 2_147_483_648.0).rounded(.toNearestOrEven)
            }
            let value = Int32(min(max(raw, -2_147_483_648.0), 2_147_483_647.0))
            let bits = isBigEndian ? value.bigEndian : value.littleEndian
            dst.storeBytes(of: bits, as: Int32.self)
        }
    }

    /// Stamps the required DoP 1.1 marker (`0x05` even / `0xFA` odd) onto bits 23..16
    /// while preserving all 16 DSD payload bits (`0x0000_FFFF`) intact, guaranteeing
    /// unbroken marker alternation when real DoP data resumes after any idle/underrun length.
    @inline(__always)
    public static func stampDoPMarker(word: Int32, oddPhase: Bool) -> Int32 {
        let payload = UInt32(bitPattern: word) & 0x0000_FFFF
        let marker: UInt32 = oddPhase ? 0x00FA_0000 : 0x0005_0000
        let combined = marker | payload
        return Int32(bitPattern: (combined & 0x0080_0000) != 0 ? (combined | 0xFF00_0000) : combined)
    }

    /// Returns the 24-bit signed DoP 1.1 idle word (`0x056969` for even phase,
    /// `0xFA6969` for odd phase), sign-extended to `Int32`.
    public static func dopIdleWord(oddPhase: Bool) -> Int32 {
        let raw: UInt32 = oddPhase ? 0x00FA_6969 : 0x0005_6969
        return Int32(bitPattern: (raw & 0x0080_0000) != 0 ? (raw | 0xFF00_0000) : raw)
    }

    /// Writes valid alternating-marker DoP 1.1 idle frames (`0x05`/`0xFA` + `0x6969`
    /// DSD silence) into `destinationBuffers` so paused or underrun DoP streams never
    /// emit all-zero frames that break DAC DSD lock. Advances `dopMarkerOdd` across frames.
    public static func fillDoPIdle(
        destinationBuffers: UnsafePointer<UnsafeMutableRawPointer>,
        destinationBufferCount: Int,
        destinationFrameOffset: Int = 0,
        frameCount: Int,
        format: CoreAudioHardwareSampleFormat,
        dopMarkerOdd: inout Bool
    ) {
        withOptionalDestinationBuffers(destinationBuffers, count: destinationBufferCount) { optionalPtrs in
            fillDoPIdle(
                destinationBuffers: optionalPtrs,
                destinationBufferCount: destinationBufferCount,
                destinationFrameOffset: destinationFrameOffset,
                frameCount: frameCount,
                format: format,
                dopMarkerOdd: &dopMarkerOdd
            )
        }
    }

    public static func fillDoPIdle(
        destinationBuffers: UnsafePointer<UnsafeMutableRawPointer?>,
        destinationBufferCount: Int,
        destinationFrameOffset: Int = 0,
        frameCount: Int,
        format: CoreAudioHardwareSampleFormat,
        dopMarkerOdd: inout Bool
    ) {
        guard frameCount > 0, format.channelCount > 0, destinationBufferCount > 0 else { return }
        let channels = format.channelCount
        let bytesPerSample = format.bytesPerSample
        for frame in 0..<frameCount {
            let word = dopIdleWord(oddPhase: dopMarkerOdd)
            dopMarkerOdd.toggle()
            let dstFrame = destinationFrameOffset + frame
            for ch in 0..<channels {
                let dstPtr: UnsafeMutableRawPointer
                if format.isInterleaved {
                    guard let base = destinationBuffers[0] else { continue }
                    dstPtr = base.advanced(by: dstFrame * format.bytesPerFrame + ch * bytesPerSample)
                } else {
                    guard ch < destinationBufferCount, let base = destinationBuffers[ch] else { continue }
                    dstPtr = base.advanced(by: dstFrame * bytesPerSample)
                }
                write24BitWord(word, to: dstPtr, encoding: format.encoding, isBigEndian: format.isBigEndian)
            }
        }
    }

    @inline(__always)
    static func withOptionalDestinationBuffers<R>(
        _ buffers: UnsafePointer<UnsafeMutableRawPointer>,
        count: Int,
        _ body: (UnsafePointer<UnsafeMutableRawPointer?>) -> R
    ) -> R {
        if count <= 8 {
            var tuple: (
                UnsafeMutableRawPointer?, UnsafeMutableRawPointer?,
                UnsafeMutableRawPointer?, UnsafeMutableRawPointer?,
                UnsafeMutableRawPointer?, UnsafeMutableRawPointer?,
                UnsafeMutableRawPointer?, UnsafeMutableRawPointer?
            ) = (nil, nil, nil, nil, nil, nil, nil, nil)
            return withUnsafeMutablePointer(to: &tuple) { tuplePtr in
                let ptrs = UnsafeMutableRawPointer(tuplePtr)
                    .assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
                for i in 0..<max(0, count) {
                    ptrs[i] = buffers[i]
                }
                return body(UnsafePointer(ptrs))
            }
        }
        return withUnsafeTemporaryAllocation(of: UnsafeMutableRawPointer?.self, capacity: count) { storage in
            for i in 0..<count {
                storage[i] = buffers[i]
            }
            return body(UnsafePointer(storage.baseAddress!))
        }
    }

    @inline(__always)
    private static func write24BitWord(
        _ word: Int32,
        to dst: UnsafeMutableRawPointer,
        encoding: CoreAudioHardwareSampleFormat.Encoding,
        isBigEndian: Bool
    ) {
        switch encoding {
        case .signedInt24Packed:
            let b0 = UInt8(truncatingIfNeeded: word)
            let b1 = UInt8(truncatingIfNeeded: word >> 8)
            let b2 = UInt8(truncatingIfNeeded: word >> 16)
            let bytes = dst.assumingMemoryBound(to: UInt8.self)
            if isBigEndian {
                bytes[0] = b2; bytes[1] = b1; bytes[2] = b0
            } else {
                bytes[0] = b0; bytes[1] = b1; bytes[2] = b2
            }
        case .signedInt24In32Low:
            let bits = isBigEndian ? word.bigEndian : word.littleEndian
            dst.storeBytes(of: bits, as: Int32.self)
        case .signedInt24In32High, .signedInt32:
            let shifted = UInt32(bitPattern: word) << 8
            let bits = isBigEndian ? shifted.bigEndian : shifted.littleEndian
            dst.storeBytes(of: bits, as: UInt32.self)
        case .float32:
            let out = Float(Double(word) / 8_388_608.0)
            let bits = isBigEndian ? out.bitPattern.bigEndian : out.bitPattern.littleEndian
            dst.storeBytes(of: bits, as: UInt32.self)
        case .signedInt16:
            dst.storeBytes(of: Int16(0), as: Int16.self)
        }
    }

    /// Infers the next DoP marker phase (`true` = `0xFA`, `false` = `0x05`)
    /// from the final packed DoP Float32 carrier sample, preserving continuity
    /// across an underrun or pause boundary.
    public static func nextDoPMarkerPhase(afterSample sample: Float, fallbackOdd: Bool) -> Bool {
        guard sample.isFinite else { return fallbackOdd }
        let word = Int32((Double(sample) * 8_388_608.0).rounded())
        let marker = UInt8(truncatingIfNeeded: word >> 16)
        if marker == 0x05 { return true }
        if marker == 0xFA { return false }
        return fallbackOdd
    }

    @inline(__always)
    private static func quantize24(
        _ sample: Float,
        gain: Double,
        isUnity: Bool,
        shouldDither: Bool,
        ditherState: inout UInt64
    ) -> Int32 {
        let scaled = isUnity ? Double(sample) : Double(sample) * gain
        let clamped = min(max(scaled, -1.0), 1.0)
        let raw: Double
        if shouldDither {
            let dither = nextUniform(&ditherState) - nextUniform(&ditherState)
            raw = (clamped * 8_388_608.0 + dither).rounded(.toNearestOrEven)
        } else {
            raw = (clamped * 8_388_608.0).rounded(.toNearestOrEven)
        }
        return Int32(min(max(raw, -8_388_608.0), 8_388_607.0))
    }

    @inline(__always)
    private static func nextUniform(_ state: inout UInt64) -> Double {
        var x = state == 0 ? 0x9e37_79b9_7f4a_7c15 : state
        x ^= x >> 12
        x ^= x << 25
        x ^= x >> 27
        state = x
        let product = x &* 0x2545_f491_4f6c_dd1d
        // 53-bit uniform in [0, 1).
        return Double(product >> 11) * (1.0 / 9_007_199_254_740_992.0)
    }
}

#if os(macOS) || os(iOS)
/// Lock-free single-producer / single-consumer Float32 PCM ring buffer for
/// real-time Core Audio HAL I/O callbacks. Zero locks and zero allocations
/// occur during `readAndPack`.
public final class CoreAudioPCMRingBuffer: @unchecked Sendable {
    public let channelCount: Int
    public let capacityFrames: Int
    private let mask: Int
    private let storage: UnsafeMutablePointer<Float>
    private let channelBases: UnsafeMutablePointer<UnsafePointer<Float>>
    private let readCursor = Atomic<Int64>(0)
    private let writeCursor = Atomic<Int64>(0)
    private let underrunCounter = Atomic<Int64>(0)
    private let activeSourceChannelCount: Atomic<Int>

    public init(channelCount: Int, minimumFrameCapacity: Int) {
        let safeChannels = max(1, channelCount)
        var cap = 16
        let requested = max(16, minimumFrameCapacity)
        while cap < requested { cap <<= 1 }
        self.channelCount = safeChannels
        self.capacityFrames = cap
        self.mask = cap - 1
        self.activeSourceChannelCount = Atomic<Int>(safeChannels)
        self.storage = .allocate(capacity: safeChannels * cap)
        self.storage.initialize(repeating: 0, count: safeChannels * cap)
        self.channelBases = .allocate(capacity: safeChannels)
        for ch in 0..<safeChannels {
            self.channelBases.advanced(by: ch).initialize(to: UnsafePointer(storage.advanced(by: ch * cap)))
        }
    }

    deinit {
        channelBases.deinitialize(count: channelCount)
        channelBases.deallocate()
        storage.deinitialize(count: channelCount * capacityFrames)
        storage.deallocate()
    }

    public var availableToRead: Int {
        let w = writeCursor.load(ordering: .acquiring)
        let r = readCursor.load(ordering: .relaxed)
        return max(0, Int(w - r))
    }

    public var availableToWrite: Int {
        max(0, capacityFrames - availableToRead)
    }

    public var underrunCount: Int64 {
        underrunCounter.load(ordering: .relaxed)
    }

    /// Resets read/write cursors. Call only when neither producer nor HAL IOProc is running.
    public func reset() {
        readCursor.store(0, ordering: .releasing)
        writeCursor.store(0, ordering: .releasing)
    }

    /// Drains up to `maxFrames` unread Float32 frames into non-interleaved channel buffers.
    /// Used off the audio thread when transferring buffered audio to a fallback backend.
    public func readRawFloat(
        into destinationChannels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount destinationChannelCount: Int,
        maxFrames: Int
    ) -> Int {
        guard maxFrames > 0, destinationChannelCount > 0 else { return 0 }
        let r = readCursor.load(ordering: .relaxed)
        let w = writeCursor.load(ordering: .acquiring)
        let available = max(0, Int(w - r))
        let toRead = min(maxFrames, available)
        guard toRead > 0 else { return 0 }

        let startIndex = Int(r) & mask
        let firstPart = min(toRead, capacityFrames - startIndex)
        let secondPart = toRead - firstPart
        let srcChannels = activeSourceChannelCount.load(ordering: .acquiring)

        for ch in 0..<destinationChannelCount {
            let dst = destinationChannels[ch]
            if ch < min(srcChannels, channelCount) {
                let srcBase = storage.advanced(by: ch * capacityFrames)
                dst.update(from: srcBase.advanced(by: startIndex), count: firstPart)
                if secondPart > 0 {
                    dst.advanced(by: firstPart).update(from: srcBase, count: secondPart)
                }
            } else {
                dst.update(repeating: 0, count: toRead)
            }
        }
        readCursor.store(r + Int64(toRead), ordering: .releasing)
        return toRead
    }

    @discardableResult
    public func write(
        sourceChannels: UnsafePointer<UnsafePointer<Float>>,
        sourceChannelCount: Int,
        frameOffset: Int = 0,
        frameCount: Int
    ) -> Int {
        guard frameCount > 0, sourceChannelCount > 0 else { return 0 }
        let w = writeCursor.load(ordering: .relaxed)
        let r = readCursor.load(ordering: .acquiring)
        let free = max(0, capacityFrames - Int(w - r))
        let toWrite = min(frameCount, free)
        guard toWrite > 0 else { return 0 }

        let startIndex = Int(w) & mask
        let firstPart = min(toWrite, capacityFrames - startIndex)
        let secondPart = toWrite - firstPart

        let clampedSourceChannels = min(max(1, sourceChannelCount), channelCount)
        activeSourceChannelCount.store(clampedSourceChannels, ordering: .releasing)
        for ch in 0..<channelCount {
            let dstBase = storage.advanced(by: ch * capacityFrames)
            if ch < sourceChannelCount {
                let src = sourceChannels[ch].advanced(by: frameOffset)
                dstBase.advanced(by: startIndex).update(from: src, count: firstPart)
                if secondPart > 0 {
                    dstBase.update(from: src.advanced(by: firstPart), count: secondPart)
                }
            } else {
                dstBase.advanced(by: startIndex).update(repeating: 0, count: firstPart)
                if secondPart > 0 {
                    dstBase.update(repeating: 0, count: secondPart)
                }
            }
        }
        writeCursor.store(w + Int64(toWrite), ordering: .releasing)
        return toWrite
    }

    /// Real-time audio thread consumer: reads up to `frameCount` frames, packs
    /// them directly into `destinationBuffers`, and fills any underrun tail with
    /// silence (PCM) or valid alternating-marker DoP idle frames (DSD carrier).
    /// Returns the number of actual audio frames rendered (excluding underrun tail).
    @discardableResult
    public func readAndPack(
        frameCount: Int,
        destinationBuffers: UnsafePointer<UnsafeMutableRawPointer>,
        destinationBufferCount: Int,
        format: CoreAudioHardwareSampleFormat,
        gain: Double,
        endGain: Double? = nil,
        isDSDCarrier: Bool,
        ditherState: inout UInt64,
        dopMarkerOdd: inout Bool
    ) -> Int {
        CoreAudioSamplePacker.withOptionalDestinationBuffers(destinationBuffers, count: destinationBufferCount) { optionalPtrs in
            readAndPack(
                frameCount: frameCount,
                destinationBuffers: optionalPtrs,
                destinationBufferCount: destinationBufferCount,
                format: format,
                gain: gain,
                endGain: endGain,
                isDSDCarrier: isDSDCarrier,
                ditherState: &ditherState,
                dopMarkerOdd: &dopMarkerOdd
            )
        }
    }

    @discardableResult
    public func readAndPack(
        frameCount: Int,
        destinationBuffers: UnsafePointer<UnsafeMutableRawPointer?>,
        destinationBufferCount: Int,
        format: CoreAudioHardwareSampleFormat,
        gain: Double,
        endGain: Double? = nil,
        isDSDCarrier: Bool,
        ditherState: inout UInt64,
        dopMarkerOdd: inout Bool
    ) -> Int {
        guard frameCount > 0, destinationBufferCount > 0 else { return 0 }
        let r = readCursor.load(ordering: .relaxed)
        let w = writeCursor.load(ordering: .acquiring)
        let available = max(0, Int(w - r))
        let toRead = min(frameCount, available)
        let srcChannels = activeSourceChannelCount.load(ordering: .acquiring)

        if toRead > 0 {
            let startIndex = Int(r) & mask
            let firstPart = min(toRead, capacityFrames - startIndex)
            let secondPart = toRead - firstPart
            let finalGain = endGain ?? gain
            let splitGain = secondPart > 0
                ? (gain + (finalGain - gain) * (Double(firstPart) / Double(toRead)))
                : finalGain

            withUnsafeMutablePointer(to: &dopMarkerOdd) { phasePtr in
                CoreAudioSamplePacker.pack(
                    sourceChannels: UnsafePointer(channelBases),
                    sourceChannelCount: srcChannels,
                    frameOffset: startIndex,
                    frameCount: firstPart,
                    destinationBuffers: destinationBuffers,
                    destinationBufferCount: destinationBufferCount,
                    destinationFrameOffset: 0,
                    format: format,
                    gain: gain,
                    endGain: splitGain,
                    isDSDCarrier: isDSDCarrier,
                    ditherState: &ditherState,
                    dopMarkerOdd: isDSDCarrier ? phasePtr : nil
                )
                if secondPart > 0 {
                    CoreAudioSamplePacker.pack(
                        sourceChannels: UnsafePointer(channelBases),
                        sourceChannelCount: srcChannels,
                        frameOffset: 0,
                        frameCount: secondPart,
                        destinationBuffers: destinationBuffers,
                        destinationBufferCount: destinationBufferCount,
                        destinationFrameOffset: firstPart,
                        format: format,
                        gain: splitGain,
                        endGain: finalGain,
                        isDSDCarrier: isDSDCarrier,
                        ditherState: &ditherState,
                        dopMarkerOdd: isDSDCarrier ? phasePtr : nil
                    )
                }
            }
            readCursor.store(r + Int64(toRead), ordering: .releasing)
        }

        if toRead < frameCount {
            underrunCounter.wrappingAdd(1, ordering: .relaxed)
            let remainingFrames = frameCount - toRead
            if isDSDCarrier {
                CoreAudioSamplePacker.fillDoPIdle(
                    destinationBuffers: destinationBuffers,
                    destinationBufferCount: destinationBufferCount,
                    destinationFrameOffset: toRead,
                    frameCount: remainingFrames,
                    format: format,
                    dopMarkerOdd: &dopMarkerOdd
                )
            } else if format.isInterleaved {
                if let base = destinationBuffers[0] {
                    let offsetBytes = toRead * format.bytesPerFrame
                    let byteCount = remainingFrames * format.bytesPerFrame
                    memset(base.advanced(by: offsetBytes), 0, byteCount)
                }
            } else {
                let bytesPerSample = format.bytesPerSample
                let offsetBytes = toRead * bytesPerSample
                let byteCount = remainingFrames * bytesPerSample
                for ch in 0..<min(format.channelCount, destinationBufferCount) {
                    if let base = destinationBuffers[ch] {
                        memset(base.advanced(by: offsetBytes), 0, byteCount)
                    }
                }
            }
        }
        return toRead
    }
}
#endif
