import Testing
@testable import PrimuseKit

@Suite("Exclusive output device")
struct ExclusiveOutputPolicyTests {
    @Test("Hog mode pid maps to nobody, this process or another process")
    func ownerFromPID() {
        #expect(ExclusiveOutputOwner(hogModePID: -1, currentPID: 42) == .nobody)
        #expect(ExclusiveOutputOwner(hogModePID: 42, currentPID: 42) == .thisProcess)
        #expect(ExclusiveOutputOwner(hogModePID: 77, currentPID: 42) == .otherProcess(pid: 77))
    }

    @Test("Only a free, settable wired device is claimed")
    func claimDecision() {
        #expect(ExclusiveOutputClaimPolicy.decision(
            owner: .nobody, isSettable: true, isSystemManagedWireless: false
        ) == .claim)
        #expect(ExclusiveOutputClaimPolicy.decision(
            owner: .otherProcess(pid: 77), isSettable: true, isSystemManagedWireless: false
        ) == .heldByOther(pid: 77))
        #expect(ExclusiveOutputClaimPolicy.decision(
            owner: .nobody, isSettable: false, isSystemManagedWireless: false
        ) == .unsupported)
        #expect(ExclusiveOutputClaimPolicy.decision(
            owner: .nobody, isSettable: true, isSystemManagedWireless: true
        ) == .unsupported)
    }

    @Test("A device this process already holds is never written again")
    func alreadyHeldIsKept() {
        #expect(ExclusiveOutputClaimPolicy.decision(
            owner: .thisProcess, isSettable: true, isSystemManagedWireless: false
        ) == .alreadyHeld)
    }

    @Test("Releasing writes only when this process is the owner")
    func releaseNeverClaims() {
        #expect(ExclusiveOutputClaimPolicy.shouldWriteToRelease(owner: .thisProcess))
        #expect(!ExclusiveOutputClaimPolicy.shouldWriteToRelease(owner: .nobody))
        #expect(!ExclusiveOutputClaimPolicy.shouldWriteToRelease(owner: .otherProcess(pid: 77)))
    }

    @Test("Target bit depth follows the song and is rounded up to a device tier")
    func targetBitDepth() {
        #expect(PhysicalOutputBitDepthPolicy.targetBitDepth(sourceBitDepth: 16, carriesDSD: false) == 16)
        #expect(PhysicalOutputBitDepthPolicy.targetBitDepth(sourceBitDepth: 24, carriesDSD: false) == 24)
        #expect(PhysicalOutputBitDepthPolicy.targetBitDepth(sourceBitDepth: 20, carriesDSD: false) == 24)
        #expect(PhysicalOutputBitDepthPolicy.targetBitDepth(sourceBitDepth: 8, carriesDSD: false) == 16)
        #expect(PhysicalOutputBitDepthPolicy.targetBitDepth(sourceBitDepth: 32, carriesDSD: false) == 32)
        #expect(PhysicalOutputBitDepthPolicy.targetBitDepth(sourceBitDepth: 64, carriesDSD: false) == 32)
    }

    @Test("Lossy or unknown depth leaves the device alone; DSD always asks for 24 bit")
    func unknownAndDSD() {
        #expect(PhysicalOutputBitDepthPolicy.targetBitDepth(sourceBitDepth: nil, carriesDSD: false) == nil)
        #expect(PhysicalOutputBitDepthPolicy.targetBitDepth(sourceBitDepth: 0, carriesDSD: false) == nil)
        #expect(PhysicalOutputBitDepthPolicy.targetBitDepth(sourceBitDepth: 1, carriesDSD: true) == 24)
        #expect(PhysicalOutputBitDepthPolicy.targetBitDepth(sourceBitDepth: nil, carriesDSD: true) == 24)
    }

    @Test("Processing headroom keeps 16-bit and lossy sources at 24-bit without truncating 32-bit sources")
    func processingHeadroomBitDepth() {
        #expect(PhysicalOutputBitDepthPolicy.targetBitDepth(
            sourceBitDepth: 16, carriesDSD: false, preservesProcessingHeadroom: true
        ) == 24)
        #expect(PhysicalOutputBitDepthPolicy.targetBitDepth(
            sourceBitDepth: nil, carriesDSD: false, preservesProcessingHeadroom: true
        ) == 24)
        #expect(PhysicalOutputBitDepthPolicy.targetBitDepth(
            sourceBitDepth: 24, carriesDSD: false, preservesProcessingHeadroom: true
        ) == 24)
        #expect(PhysicalOutputBitDepthPolicy.targetBitDepth(
            sourceBitDepth: 32, carriesDSD: false, preservesProcessingHeadroom: true
        ) == 32)
    }

    private static func pcm(
        _ bits: Int,
        channels: Int = 2,
        float: Bool = false,
        mixable: Bool = true,
        linear: Bool = true,
        rates: ClosedRange<Double> = 44_100...192_000
    ) -> PhysicalOutputBitDepthPolicy.Candidate {
        .init(
            bitsPerChannel: bits,
            channelCount: channels,
            isLinearPCM: linear,
            isFloat: float,
            isMixable: mixable,
            minimumSampleRate: rates.lowerBound,
            maximumSampleRate: rates.upperBound
        )
    }

    @Test("An exact integer match wins over deeper formats")
    func exactMatch() {
        let formats = [Self.pcm(24), Self.pcm(16), Self.pcm(32)]
        let index = PhysicalOutputBitDepthPolicy.select(
            from: formats, sampleRate: 44_100, channelCount: 2, targetBitDepth: 16
        )
        #expect(index == 1)
    }

    @Test("Without an exact match the smallest deeper format is used, then the deepest shallower one")
    func nearestFallback() {
        let deeper = [Self.pcm(32), Self.pcm(24), Self.pcm(16)]
        let deeperIndex = PhysicalOutputBitDepthPolicy.select(
            from: deeper, sampleRate: 96_000, channelCount: 2, targetBitDepth: 20
        )
        #expect(deeperIndex == 1)

        let shallower = [Self.pcm(16), Self.pcm(24)]
        let shallowerIndex = PhysicalOutputBitDepthPolicy.select(
            from: shallower, sampleRate: 96_000, channelCount: 2, targetBitDepth: 32
        )
        #expect(shallowerIndex == 1)
    }

    @Test("Float, non-mixable, wrong-channel and out-of-range formats are skipped")
    func unusableFormatsAreSkipped() {
        let formats = [
            Self.pcm(24, float: true),
            Self.pcm(24, mixable: false),
            Self.pcm(24, channels: 8),
            Self.pcm(24, rates: 44_100...48_000),
            Self.pcm(24, linear: false),
            Self.pcm(16),
        ]
        let index = PhysicalOutputBitDepthPolicy.select(
            from: formats, sampleRate: 96_000, channelCount: 2, targetBitDepth: 24
        )
        #expect(index == 5)
    }

    @Test("A device that lists only float formats is left unchanged")
    func floatOnlyDevice() {
        let formats = [Self.pcm(32, float: true)]
        let index = PhysicalOutputBitDepthPolicy.select(
            from: formats, sampleRate: 48_000, channelCount: 2, targetBitDepth: 24
        )
        #expect(index == nil)
    }

    @Test("A zero sample-rate range means any rate, and the first equal layout is kept")
    func anyRateAndTies() {
        let formats = [Self.pcm(24, rates: 0...0), Self.pcm(24, rates: 0...0)]
        let index = PhysicalOutputBitDepthPolicy.select(
            from: formats, sampleRate: 352_800, channelCount: 2, targetBitDepth: 24
        )
        #expect(index == 0)

        let deeperTies = [Self.pcm(16), Self.pcm(32), Self.pcm(32)]
        let tieIndex = PhysicalOutputBitDepthPolicy.select(
            from: deeperTies, sampleRate: 44_100, channelCount: 2, targetBitDepth: 24
        )
        #expect(tieIndex == 1)
    }

    @Test("Preferring non-mixable selects Integer Mode formats first and falls back to mixable")
    func preferNonMixableIntegerMode() {
        let formats = [
            Self.pcm(24, mixable: true),
            Self.pcm(24, mixable: false),
            Self.pcm(16, mixable: false),
        ]
        #expect(PhysicalOutputBitDepthPolicy.select(
            from: formats, sampleRate: 96_000, channelCount: 2, targetBitDepth: 24, preferNonMixable: true
        ) == 1)
        #expect(PhysicalOutputBitDepthPolicy.select(
            from: formats, sampleRate: 44_100, channelCount: 2, targetBitDepth: 16, preferNonMixable: true
        ) == 2)
        // Fallback when only mixable integer formats exist.
        let mixableOnly = [Self.pcm(16, mixable: true), Self.pcm(24, mixable: true)]
        #expect(PhysicalOutputBitDepthPolicy.select(
            from: mixableOnly, sampleRate: 96_000, channelCount: 2, targetBitDepth: 24, preferNonMixable: true
        ) == 1)
    }

    @Test("Core Audio Direct HAL policy requires explicit opt-in and selects Integer Mode and >384 kHz rates safely")
    func directHALRoutingPolicy() {
        #expect(CoreAudioDirectOutputPolicy.isValidSampleRate(768_000, isDSDCarrier: false))
        #expect(!CoreAudioDirectOutputPolicy.isValidSampleRate(1_411_200, isDSDCarrier: false))
        #expect(CoreAudioDirectOutputPolicy.isValidSampleRate(705_600, isDSDCarrier: true))
        #expect(CoreAudioDirectOutputPolicy.isValidSampleRate(1_411_200, isDSDCarrier: true))
        #expect(!CoreAudioDirectOutputPolicy.isValidSampleRate(0, isDSDCarrier: false))

        // Opt-in switch OFF -> never activates Direct HAL, even with Exclusive Mode or >384 kHz.
        #expect(!CoreAudioDirectOutputPolicy.shouldUseDirectHALBackend(
            directHALEnabled: false,
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: true,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: false,
            targetSampleRate: 96_000,
            isDSDCarrier: false,
            hasDirectDSPProcessing: false
        ))
        #expect(!CoreAudioDirectOutputPolicy.shouldUseDirectHALBackend(
            directHALEnabled: false,
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: false,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: false,
            targetSampleRate: 768_000,
            isDSDCarrier: false,
            hasDirectDSPProcessing: false
        ))
        #expect(!CoreAudioDirectOutputPolicy.shouldUseDirectHALBackend(
            directHALEnabled: false,
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: true,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: false,
            targetSampleRate: 705_600,
            isDSDCarrier: true,
            hasDirectDSPProcessing: false
        ))

        // Opt-in ON + High-Fidelity + Exclusive held -> Direct HAL (Integer Mode).
        #expect(CoreAudioDirectOutputPolicy.shouldUseDirectHALBackend(
            directHALEnabled: true,
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: true,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: false,
            targetSampleRate: 96_000,
            isDSDCarrier: false,
            hasDirectDSPProcessing: false
        ))
        // Opt-in ON + High-Fidelity > 384 kHz -> Direct HAL even without Exclusive Mode.
        #expect(CoreAudioDirectOutputPolicy.shouldUseDirectHALBackend(
            directHALEnabled: true,
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: false,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: false,
            targetSampleRate: 768_000,
            isDSDCarrier: false,
            hasDirectDSPProcessing: false
        ))
        // Opt-in ON + DSD256 DoP (705.6 kHz) -> Direct HAL.
        #expect(CoreAudioDirectOutputPolicy.shouldUseDirectHALBackend(
            directHALEnabled: true,
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: false,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: false,
            targetSampleRate: 705_600,
            isDSDCarrier: true,
            hasDirectDSPProcessing: false
        ))
        // Non-exclusive <= 384 kHz, Effects mode, AirPlay, or wireless stay off Direct HAL.
        #expect(!CoreAudioDirectOutputPolicy.shouldUseDirectHALBackend(
            directHALEnabled: true,
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: false,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: false,
            targetSampleRate: 192_000,
            isDSDCarrier: false,
            hasDirectDSPProcessing: false
        ))
        #expect(!CoreAudioDirectOutputPolicy.shouldUseDirectHALBackend(
            directHALEnabled: true,
            outputModeIsHighFidelity: false,
            isExclusiveOutputHeld: true,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: false,
            targetSampleRate: 96_000,
            isDSDCarrier: false,
            hasDirectDSPProcessing: false
        ))
        #expect(!CoreAudioDirectOutputPolicy.shouldUseDirectHALBackend(
            directHALEnabled: true,
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: true,
            usesAirPlaySampleBuffer: true,
            isSystemManagedWireless: false,
            targetSampleRate: 96_000,
            isDSDCarrier: false,
            hasDirectDSPProcessing: false
        ))
        #expect(!CoreAudioDirectOutputPolicy.shouldUseDirectHALBackend(
            directHALEnabled: true,
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: true,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: true,
            targetSampleRate: 96_000,
            isDSDCarrier: false,
            hasDirectDSPProcessing: false
        ))
        // Direct DSP processing (EQ/ReplayGain in High-Fidelity) keeps PCM off Direct HAL
        // (even at >384 kHz) so DSP is never silently dropped, while DoP remains eligible.
        #expect(!CoreAudioDirectOutputPolicy.shouldUseDirectHALBackend(
            directHALEnabled: true,
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: true,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: false,
            targetSampleRate: 96_000,
            isDSDCarrier: false,
            hasDirectDSPProcessing: true
        ))
        #expect(!CoreAudioDirectOutputPolicy.shouldUseDirectHALBackend(
            directHALEnabled: true,
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: false,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: false,
            targetSampleRate: 768_000,
            isDSDCarrier: false,
            hasDirectDSPProcessing: true
        ))
        #expect(CoreAudioDirectOutputPolicy.shouldUseDirectHALBackend(
            directHALEnabled: true,
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: true,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: false,
            targetSampleRate: 176_400,
            isDSDCarrier: true,
            hasDirectDSPProcessing: true
        ))
    }

    @Test("Direct HAL DoP requires a non-mixable integer format of at least 24 bits")
    func directDoPFormatRequirements() {
        func makeFormat(
            _ encoding: CoreAudioHardwareSampleFormat.Encoding,
            nonMixable: Bool
        ) -> CoreAudioHardwareSampleFormat {
            let bps: Int = switch encoding {
            case .signedInt16: 2
            case .signedInt24Packed: 3
            case .float32, .signedInt24In32Low, .signedInt24In32High, .signedInt32: 4
            }
            return CoreAudioHardwareSampleFormat(
                encoding: encoding,
                channelCount: 2,
                isInterleaved: true,
                isBigEndian: false,
                isNonMixable: nonMixable,
                bytesPerFrame: bps * 2
            )
        }

        // Float32 and 16-bit integer are always rejected for DoP, even if non-mixable.
        #expect(!makeFormat(.float32, nonMixable: false).supportsDirectDoP)
        #expect(!makeFormat(.float32, nonMixable: true).supportsDirectDoP)
        #expect(!makeFormat(.signedInt16, nonMixable: false).supportsDirectDoP)
        #expect(!makeFormat(.signedInt16, nonMixable: true).supportsDirectDoP)

        // Mixable 24-bit and 32-bit integer formats are also rejected for Direct HAL DoP.
        #expect(!makeFormat(.signedInt24Packed, nonMixable: false).supportsDirectDoP)
        #expect(!makeFormat(.signedInt24In32Low, nonMixable: false).supportsDirectDoP)
        #expect(!makeFormat(.signedInt24In32High, nonMixable: false).supportsDirectDoP)
        #expect(!makeFormat(.signedInt32, nonMixable: false).supportsDirectDoP)

        // Non-mixable >= 24-bit integer formats are accepted.
        #expect(makeFormat(.signedInt24Packed, nonMixable: true).supportsDirectDoP)
        #expect(makeFormat(.signedInt24In32Low, nonMixable: true).supportsDirectDoP)
        #expect(makeFormat(.signedInt24In32High, nonMixable: true).supportsDirectDoP)
        #expect(makeFormat(.signedInt32, nonMixable: true).supportsDirectDoP)
    }

    @Test("Sample packer preserves Int16 unity bits exactly and dithers only when scaled")
    func samplePackerInt16BitExactAndDither() {
        let format = CoreAudioHardwareSampleFormat(
            encoding: .signedInt16,
            channelCount: 2,
            isInterleaved: true,
            isBigEndian: false,
            isNonMixable: true,
            bytesPerFrame: 4
        )
        let exactSamples: [Int16] = [.min, -12345, -1, 0, 1, 12345, .max]
        let left = exactSamples.map { Float($0) / 32_768.0 }
        let right = exactSamples.reversed().map { Float($0) / 32_768.0 }
        var outBytes = [UInt8](repeating: 0, count: exactSamples.count * 4)
        var prng: UInt64 = 0x1234_5678_9abc_def0

        left.withUnsafeBufferPointer { lBuf in
            right.withUnsafeBufferPointer { rBuf in
                let channels = [lBuf.baseAddress!, rBuf.baseAddress!]
                channels.withUnsafeBufferPointer { chPtr in
                    outBytes.withUnsafeMutableBytes { dst in
                        var dstPtr = dst.baseAddress!
                        CoreAudioSamplePacker.pack(
                            sourceChannels: chPtr.baseAddress!,
                            sourceChannelCount: 2,
                            frameCount: exactSamples.count,
                            destinationBuffers: &dstPtr,
                            destinationBufferCount: 1,
                            format: format,
                            gain: 1.0,
                            isDSDCarrier: false,
                            ditherState: &prng
                        )
                    }
                }
            }
        }
        // Unity PCM never mutates PRNG state and recovers every Int16 sample bit-for-bit.
        #expect(prng == 0x1234_5678_9abc_def0)
        for i in 0..<exactSamples.count {
            let lActual = Int16(bitPattern: UInt16(outBytes[i * 4]) | (UInt16(outBytes[i * 4 + 1]) << 8))
            let rActual = Int16(bitPattern: UInt16(outBytes[i * 4 + 2]) | (UInt16(outBytes[i * 4 + 3]) << 8))
            #expect(lActual == exactSamples[i])
            #expect(rActual == exactSamples[exactSamples.count - 1 - i])
        }

        // Attenuated 16-bit PCM applies 1-LSB TPDF dither bounded around the scaled target.
        let dc = [Float](repeating: 0.5, count: 64)
        var ditherOut = [UInt8](repeating: 0, count: 64 * 4)
        dc.withUnsafeBufferPointer { buf in
            let channels = [buf.baseAddress!, buf.baseAddress!]
            channels.withUnsafeBufferPointer { chPtr in
                ditherOut.withUnsafeMutableBytes { dst in
                    var dstPtr = dst.baseAddress!
                    CoreAudioSamplePacker.pack(
                        sourceChannels: chPtr.baseAddress!,
                        sourceChannelCount: 2,
                        frameCount: 64,
                        destinationBuffers: &dstPtr,
                        destinationBufferCount: 1,
                        format: format,
                        gain: 0.5,
                        isDSDCarrier: false,
                        ditherState: &prng
                    )
                }
            }
        }
        #expect(prng != 0x1234_5678_9abc_def0)
        for i in 0..<64 {
            let sample = Int16(bitPattern: UInt16(ditherOut[i * 4]) | (UInt16(ditherOut[i * 4 + 1]) << 8))
            #expect(abs(Int(sample) - 8192) <= 2)
        }
    }

    @Test("Sample packer preserves every 24-bit DoP carrier word in 3-byte packed and 32-bit layouts")
    func samplePackerDoPBitExact() {
        let words: [Int32] = [0x05_1234, 0xFA_9ABC, 0x05_00FF, 0xFA_FF00]
        let signedWords = words.map { ($0 & 0x80_0000) != 0 ? ($0 | ~0x00FF_FFFF) : $0 }
        let floats = signedWords.map { Float($0) / 8_388_608.0 }

        // 24-bit 3-byte packed little-endian (USB Audio Class 2.0 Integer Mode flags=0x4c bpf=6).
        let packed24 = CoreAudioHardwareSampleFormat(
            encoding: .signedInt24Packed,
            channelCount: 2,
            isInterleaved: true,
            isBigEndian: false,
            isNonMixable: true,
            bytesPerFrame: 6
        )
        var out24 = [UInt8](repeating: 0, count: words.count * 6)
        var prng: UInt64 = 1
        floats.withUnsafeBufferPointer { buf in
            let channels = [buf.baseAddress!, buf.baseAddress!]
            channels.withUnsafeBufferPointer { chPtr in
                out24.withUnsafeMutableBytes { dst in
                    var dstPtr = dst.baseAddress!
                    CoreAudioSamplePacker.pack(
                        sourceChannels: chPtr.baseAddress!,
                        sourceChannelCount: 2,
                        frameCount: words.count,
                        destinationBuffers: &dstPtr,
                        destinationBufferCount: 1,
                        format: packed24,
                        gain: 0.25, // Must be ignored for DoP!
                        isDSDCarrier: true,
                        ditherState: &prng
                    )
                }
            }
        }
        for i in 0..<words.count {
            let base = i * 6
            let actualL = Int32(out24[base]) | (Int32(out24[base + 1]) << 8) | (Int32(out24[base + 2]) << 16)
            let actualR = Int32(out24[base + 3]) | (Int32(out24[base + 4]) << 8) | (Int32(out24[base + 5]) << 16)
            #expect(actualL == words[i])
            #expect(actualR == words[i])
        }

        // 32-bit high-aligned DoP layout (top 24 bits hold exact marker + 16 DSD bits).
        let packed32 = CoreAudioHardwareSampleFormat(
            encoding: .signedInt32,
            channelCount: 2,
            isInterleaved: true,
            isBigEndian: false,
            isNonMixable: true,
            bytesPerFrame: 8
        )
        var out32 = [UInt8](repeating: 0, count: words.count * 8)
        floats.withUnsafeBufferPointer { buf in
            let channels = [buf.baseAddress!, buf.baseAddress!]
            channels.withUnsafeBufferPointer { chPtr in
                out32.withUnsafeMutableBytes { dst in
                    var dstPtr = dst.baseAddress!
                    CoreAudioSamplePacker.pack(
                        sourceChannels: chPtr.baseAddress!,
                        sourceChannelCount: 2,
                        frameCount: words.count,
                        destinationBuffers: &dstPtr,
                        destinationBufferCount: 1,
                        format: packed32,
                        gain: 0.1,
                        isDSDCarrier: true,
                        ditherState: &prng
                    )
                }
            }
        }
        for i in 0..<words.count {
            let base = i * 8
            let u32 = UInt32(out32[base])
                | (UInt32(out32[base + 1]) << 8)
                | (UInt32(out32[base + 2]) << 16)
                | (UInt32(out32[base + 3]) << 24)
            #expect(u32 & 0xFF == 0)
            #expect(Int32((u32 >> 8) & 0x00FF_FFFF) == words[i])
        }
    }

    #if os(macOS) || os(iOS)
    @Test("Lock-free PCM ring buffer preserves sample order across wrap-around and zero-fills underruns")
    func ringBufferWrapAroundAndUnderrun() {
        let ring = CoreAudioPCMRingBuffer(channelCount: 2, minimumFrameCapacity: 64)
        #expect(ring.capacityFrames == 64)

        var writtenTotal = 0
        var readTotal = 0
        let format = CoreAudioHardwareSampleFormat(
            encoding: .float32,
            channelCount: 2,
            isInterleaved: true,
            isBigEndian: false,
            isNonMixable: false,
            bytesPerFrame: 8
        )
        var prng: UInt64 = 42
        var dopOdd = false

        for _ in 0..<6 {
            let chunk = 25
            let l = (0..<chunk).map { Float(writtenTotal + $0) * 0.001 }
            let r = (0..<chunk).map { -Float(writtenTotal + $0) * 0.001 }
            let accepted = l.withUnsafeBufferPointer { lb in
                r.withUnsafeBufferPointer { rb in
                    let channels = [lb.baseAddress!, rb.baseAddress!]
                    return channels.withUnsafeBufferPointer { chPtr in
                        ring.write(sourceChannels: chPtr.baseAddress!, sourceChannelCount: 2, frameCount: chunk)
                    }
                }
            }
            #expect(accepted == chunk)
            writtenTotal += accepted

            var out = [Float](repeating: -99, count: 20 * 2)
            let rendered = out.withUnsafeMutableBytes { dst in
                var ptr = dst.baseAddress!
                return ring.readAndPack(
                    frameCount: 20,
                    destinationBuffers: &ptr,
                    destinationBufferCount: 1,
                    format: format,
                    gain: 1.0,
                    isDSDCarrier: false,
                    ditherState: &prng,
                    dopMarkerOdd: &dopOdd
                )
            }
            #expect(rendered == 20)
            for i in 0..<20 {
                let expected = Float(readTotal + i) * 0.001
                #expect(abs(out[i * 2] - expected) < 1e-6)
                #expect(abs(out[i * 2 + 1] + expected) < 1e-6)
            }
            readTotal += 20
        }

        // Drain remaining 30 frames + 10 underrun frames (must zero-fill trailing 10).
        var tail = [Float](repeating: 1, count: 40 * 2)
        let drained = tail.withUnsafeMutableBytes { dst in
            var ptr = dst.baseAddress!
            return ring.readAndPack(
                frameCount: 40,
                destinationBuffers: &ptr,
                destinationBufferCount: 1,
                format: format,
                gain: 1.0,
                isDSDCarrier: false,
                ditherState: &prng,
                dopMarkerOdd: &dopOdd
            )
        }
        #expect(drained == 30)
        #expect(ring.underrunCount == 1)
        for i in 30..<40 {
            #expect(tail[i * 2] == 0)
            #expect(tail[i * 2 + 1] == 0)
        }
    }

    @Test("DoP underrun fills valid alternating-marker DSD idle frames without marker discontinuity")
    func ringBufferDoPUnderrunFillsValidIdleFrames() {
        let ring = CoreAudioPCMRingBuffer(channelCount: 2, minimumFrameCapacity: 32)
        // Write 3 real DoP frames: 0x05_1122, 0xFA_3344, 0x05_5566 (ends on 0x05!).
        let realWords: [Int32] = [0x05_1122, 0xFA_3344, 0x05_5566]
        let signedWords = realWords.map { ($0 & 0x80_0000) != 0 ? ($0 | ~0x00FF_FFFF) : $0 }
        let samples = signedWords.map { Float($0) / 8_388_608.0 }
        let written = samples.withUnsafeBufferPointer { buf in
            let channels = [buf.baseAddress!, buf.baseAddress!]
            return channels.withUnsafeBufferPointer { chPtr in
                ring.write(sourceChannels: chPtr.baseAddress!, sourceChannelCount: 2, frameCount: 3)
            }
        }
        #expect(written == 3)

        let int24 = CoreAudioHardwareSampleFormat(
            encoding: .signedInt24Packed,
            channelCount: 2,
            isInterleaved: true,
            isBigEndian: false,
            isNonMixable: true,
            bytesPerFrame: 6
        )
        var out24 = [UInt8](repeating: 0, count: 7 * 6)
        var prng: UInt64 = 1
        var dopOdd = false
        let rendered = out24.withUnsafeMutableBytes { dst in
            var ptr = dst.baseAddress!
            return ring.readAndPack(
                frameCount: 7,
                destinationBuffers: &ptr,
                destinationBufferCount: 1,
                format: int24,
                gain: 1.0,
                isDSDCarrier: true,
                ditherState: &prng,
                dopMarkerOdd: &dopOdd
            )
        }
        #expect(rendered == 3)
        #expect(ring.underrunCount == 1)
        // Expected sequence: 3 real words, then 4 idle frames continuing 0xFA, 0x05, 0xFA, 0x05 with 0x6969 payload.
        let expected: [Int32] = [
            0x05_1122, 0xFA_3344, 0x05_5566,
            0xFA_6969, 0x05_6969, 0xFA_6969, 0x05_6969,
        ]
        for i in 0..<expected.count {
            let base = i * 6
            let l = Int32(out24[base]) | (Int32(out24[base + 1]) << 8) | (Int32(out24[base + 2]) << 16)
            let r = Int32(out24[base + 3]) | (Int32(out24[base + 4]) << 8) | (Int32(out24[base + 5]) << 16)
            #expect(l == expected[i])
            #expect(r == expected[i])
        }
        // Next idle fill must continue on odd phase (0xFA) with zero marker gap.
        let int32 = CoreAudioHardwareSampleFormat(
            encoding: .signedInt32,
            channelCount: 2,
            isInterleaved: true,
            isBigEndian: false,
            isNonMixable: true,
            bytesPerFrame: 8
        )
        var out32 = [UInt8](repeating: 0, count: 2 * 8)
        out32.withUnsafeMutableBytes { dst in
            var ptr = dst.baseAddress!
            CoreAudioSamplePacker.fillDoPIdle(
                destinationBuffers: &ptr,
                destinationBufferCount: 1,
                frameCount: 2,
                format: int32,
                dopMarkerOdd: &dopOdd
            )
        }
        let expected32: [UInt32] = [0xFA69_6900, 0x0569_6900]
        for i in 0..<2 {
            let base = i * 8
            let l = UInt32(out32[base])
                | (UInt32(out32[base + 1]) << 8)
                | (UInt32(out32[base + 2]) << 16)
                | (UInt32(out32[base + 3]) << 24)
            let r = UInt32(out32[base + 4])
                | (UInt32(out32[base + 5]) << 8)
                | (UInt32(out32[base + 6]) << 16)
                | (UInt32(out32[base + 7]) << 24)
            #expect(l == expected32[i])
            #expect(r == expected32[i])
        }
    }

    @Test("DoP marker phase stays alternating after odd idle runs and fills extra hardware channels with DoP idle")
    func ringBufferDoPMarkerPhaseContinuousAcrossOddIdleAndMultichannel() {
        // 4-channel non-mixable 24-bit hardware fed by a 2-channel DoP stream.
        let ring = CoreAudioPCMRingBuffer(channelCount: 4, minimumFrameCapacity: 32)
        let format4ch = CoreAudioHardwareSampleFormat(
            encoding: .signedInt24Packed,
            channelCount: 4,
            isInterleaved: true,
            isBigEndian: false,
            isNonMixable: true,
            bytesPerFrame: 12
        )

        func encodeWord(_ word24: Int32) -> Float {
            let signed = (word24 & 0x80_0000) != 0 ? (word24 | ~0x00FF_FFFF) : word24
            return Float(signed) / 8_388_608.0
        }

        // Write 2 real DoP frames (0x05_1122, 0xFA_3344), read 5 frames -> 3 (ODD!) idle frames:
        // expected: 0x05_1122, 0xFA_3344, 0x05_6969, 0xFA_6969, 0x05_6969.
        let firstBatch = [encodeWord(0x05_1122), encodeWord(0xFA_3344)]
        firstBatch.withUnsafeBufferPointer { buf in
            let channels = [buf.baseAddress!, buf.baseAddress!]
            channels.withUnsafeBufferPointer { chPtr in
                _ = ring.write(sourceChannels: chPtr.baseAddress!, sourceChannelCount: 2, frameCount: 2)
            }
        }

        var out1 = [UInt8](repeating: 0, count: 5 * 12)
        var prng: UInt64 = 1
        var dopOdd = false
        let rendered1 = out1.withUnsafeMutableBytes { dst in
            var ptr = dst.baseAddress!
            return ring.readAndPack(
                frameCount: 5,
                destinationBuffers: &ptr,
                destinationBufferCount: 1,
                format: format4ch,
                gain: 1.0,
                isDSDCarrier: true,
                ditherState: &prng,
                dopMarkerOdd: &dopOdd
            )
        }
        #expect(rendered1 == 2)
        // Channels 0-1 carry real frames then idle; channels 2-3 ALWAYS carry phase-aligned DoP idle (never zeros!).
        let expectedFirstPrimary: [Int32] = [0x05_1122, 0xFA_3344, 0x05_6969, 0xFA_6969, 0x05_6969]
        let expectedFirstExtra: [Int32] = [0x05_6969, 0xFA_6969, 0x05_6969, 0xFA_6969, 0x05_6969]
        for f in 0..<5 {
            for ch in 0..<4 {
                let off = f * 12 + ch * 3
                let word = Int32(out1[off]) | (Int32(out1[off + 1]) << 8) | (Int32(out1[off + 2]) << 16)
                #expect(word == (ch < 2 ? expectedFirstPrimary[f] : expectedFirstExtra[f]))
            }
        }

        // Now resume with real DoP frames whose pre-packed markers start at 0x05 (which would
        // duplicate 0x05 right after 0x05_6969!). The packer must restamp 0xFA / 0x05 while
        // preserving all 16 DSD payload bits (0xABCD, 0xEF01) bit-for-bit.
        let resumedBatch = [encodeWord(0x05_ABCD), encodeWord(0xFA_EF01)]
        resumedBatch.withUnsafeBufferPointer { buf in
            let channels = [buf.baseAddress!, buf.baseAddress!]
            channels.withUnsafeBufferPointer { chPtr in
                _ = ring.write(sourceChannels: chPtr.baseAddress!, sourceChannelCount: 2, frameCount: 2)
            }
        }
        var out2 = [UInt8](repeating: 0, count: 2 * 12)
        let rendered2 = out2.withUnsafeMutableBytes { dst in
            var ptr = dst.baseAddress!
            return ring.readAndPack(
                frameCount: 2,
                destinationBuffers: &ptr,
                destinationBufferCount: 1,
                format: format4ch,
                gain: 1.0,
                isDSDCarrier: true,
                ditherState: &prng,
                dopMarkerOdd: &dopOdd
            )
        }
        #expect(rendered2 == 2)
        let expectedResumedPrimary: [Int32] = [0xFA_ABCD, 0x05_EF01]
        let expectedResumedExtra: [Int32] = [0xFA_6969, 0x05_6969]
        for f in 0..<2 {
            for ch in 0..<4 {
                let off = f * 12 + ch * 3
                let word = Int32(out2[off]) | (Int32(out2[off + 1]) << 8) | (Int32(out2[off + 2]) << 16)
                #expect(word == (ch < 2 ? expectedResumedPrimary[f] : expectedResumedExtra[f]))
            }
        }
    }

    @Test("Sample packer dithers scaled 24-bit and 32-bit PCM, ramps gain smoothly, and stays bit-exact at unity")
    func samplePackerInt24AndInt32DitherAndGainRamp() {
        let count = 64
        let dc = [Float](repeating: 0.5, count: count)

        // 1) Unity 24-bit packed must not consume dither PRNG and must be bit-exact.
        let int24Fmt = CoreAudioHardwareSampleFormat(
            encoding: .signedInt24Packed, channelCount: 1, isInterleaved: true,
            isBigEndian: false, isNonMixable: true, bytesPerFrame: 3
        )
        var unity24 = [UInt8](repeating: 0, count: count * 3)
        var prng: UInt64 = 0xCAFE_BABE_1234_5678
        dc.withUnsafeBufferPointer { buf in
            var srcPtr = buf.baseAddress!
            unity24.withUnsafeMutableBytes { dst in
                var dstPtr = dst.baseAddress!
                CoreAudioSamplePacker.pack(
                    sourceChannels: &srcPtr, sourceChannelCount: 1, frameCount: count,
                    destinationBuffers: &dstPtr, destinationBufferCount: 1,
                    format: int24Fmt, gain: 1.0, isDSDCarrier: false, ditherState: &prng
                )
            }
        }
        #expect(prng == 0xCAFE_BABE_1234_5678)
        for i in 0..<count {
            let off = i * 3
            let word = Int32(unity24[off]) | (Int32(unity24[off + 1]) << 8) | (Int32(unity24[off + 2]) << 16)
            #expect(word == 4_194_304) // 0.5 * 2^23
        }

        // 2) Attenuated 24-bit packed applies 1-LSB TPDF dither around 0.25 * 2^23 = 2_097_152.
        var dither24 = [UInt8](repeating: 0, count: count * 3)
        dc.withUnsafeBufferPointer { buf in
            var srcPtr = buf.baseAddress!
            dither24.withUnsafeMutableBytes { dst in
                var dstPtr = dst.baseAddress!
                CoreAudioSamplePacker.pack(
                    sourceChannels: &srcPtr, sourceChannelCount: 1, frameCount: count,
                    destinationBuffers: &dstPtr, destinationBufferCount: 1,
                    format: int24Fmt, gain: 0.5, isDSDCarrier: false, ditherState: &prng
                )
            }
        }
        #expect(prng != 0xCAFE_BABE_1234_5678)
        var sawNonZeroDither24 = false
        for i in 0..<count {
            let off = i * 3
            let word = Int32(dither24[off]) | (Int32(dither24[off + 1]) << 8) | (Int32(dither24[off + 2]) << 16)
            let diff = abs(Int(word) - 2_097_152)
            #expect(diff <= 2)
            if diff != 0 { sawNonZeroDither24 = true }
        }
        #expect(sawNonZeroDither24)

        // 3) Unity 32-bit stays bit-exact; scaled 32-bit applies 1-LSB TPDF dither; ramp moves monotonically.
        let int32Fmt = CoreAudioHardwareSampleFormat(
            encoding: .signedInt32, channelCount: 1, isInterleaved: true,
            isBigEndian: false, isNonMixable: true, bytesPerFrame: 4
        )
        let prngBeforeUnity32 = prng
        var unity32 = [Int32](repeating: 0, count: count)
        dc.withUnsafeBufferPointer { buf in
            var srcPtr = buf.baseAddress!
            unity32.withUnsafeMutableBytes { dst in
                var dstPtr = dst.baseAddress!
                CoreAudioSamplePacker.pack(
                    sourceChannels: &srcPtr, sourceChannelCount: 1, frameCount: count,
                    destinationBuffers: &dstPtr, destinationBufferCount: 1,
                    format: int32Fmt, gain: 1.0, isDSDCarrier: false, ditherState: &prng
                )
            }
        }
        #expect(prng == prngBeforeUnity32)
        #expect(unity32.allSatisfy { $0 == 1_073_741_824 })

        var dither32 = [Int32](repeating: 0, count: count)
        dc.withUnsafeBufferPointer { buf in
            var srcPtr = buf.baseAddress!
            dither32.withUnsafeMutableBytes { dst in
                var dstPtr = dst.baseAddress!
                CoreAudioSamplePacker.pack(
                    sourceChannels: &srcPtr, sourceChannelCount: 1, frameCount: count,
                    destinationBuffers: &dstPtr, destinationBufferCount: 1,
                    format: int32Fmt, gain: 0.5, isDSDCarrier: false, ditherState: &prng
                )
            }
        }
        #expect(prng != prngBeforeUnity32)
        var sawNonZeroDither32 = false
        for s in dither32 {
            let diff = abs(Int64(s) - 536_870_912)
            #expect(diff <= 2)
            if diff != 0 { sawNonZeroDither32 = true }
        }
        #expect(sawNonZeroDither32)

        // 4) Smooth gain ramp from 1.0 -> 0.0 decreases linearly across frames.
        var ramped32 = [Int32](repeating: 0, count: count)
        dc.withUnsafeBufferPointer { buf in
            var srcPtr = buf.baseAddress!
            ramped32.withUnsafeMutableBytes { dst in
                var dstPtr = dst.baseAddress!
                CoreAudioSamplePacker.pack(
                    sourceChannels: &srcPtr, sourceChannelCount: 1, frameCount: count,
                    destinationBuffers: &dstPtr, destinationBufferCount: 1,
                    format: int32Fmt, gain: 1.0, endGain: 0.0, isDSDCarrier: false, ditherState: &prng
                )
            }
        }
        #expect(ramped32.first! > 1_000_000_000)
        #expect(ramped32.last! < 20_000_000)
        for i in 1..<count {
            #expect(ramped32[i] < ramped32[i - 1])
        }
    }

    @Test("Ring buffer readRawFloat drains unread frames in order across wrap-around")
    func ringBufferReadRawFloatPreservesOrderAcrossWrapAround() {
        let ring = CoreAudioPCMRingBuffer(channelCount: 2, minimumFrameCapacity: 16)
        let dummy = [Float](repeating: 0, count: 12)
        dummy.withUnsafeBufferPointer { buf in
            let ch = [buf.baseAddress!, buf.baseAddress!]
            ch.withUnsafeBufferPointer { ptr in
                _ = ring.write(sourceChannels: ptr.baseAddress!, sourceChannelCount: 2, frameCount: 12)
            }
        }
        // Advance readCursor by 12 so the next 10-frame write wraps around capacity 16.
        var discardL = [Float](repeating: 0, count: 12)
        var discardR = [Float](repeating: 0, count: 12)
        let drained0 = discardL.withUnsafeMutableBufferPointer { lb in
            discardR.withUnsafeMutableBufferPointer { rb in
                let dst = [lb.baseAddress!, rb.baseAddress!]
                return dst.withUnsafeBufferPointer { ptr in
                    ring.readRawFloat(into: ptr.baseAddress!, channelCount: 2, maxFrames: 12)
                }
            }
        }
        #expect(drained0 == 12)

        let lIn = (0..<10).map { Float($0 + 1) * 0.1 }
        let rIn = (0..<10).map { -Float($0 + 1) * 0.1 }
        lIn.withUnsafeBufferPointer { lb in
            rIn.withUnsafeBufferPointer { rb in
                let ch = [lb.baseAddress!, rb.baseAddress!]
                ch.withUnsafeBufferPointer { ptr in
                    #expect(ring.write(sourceChannels: ptr.baseAddress!, sourceChannelCount: 2, frameCount: 10) == 10)
                }
            }
        }

        var lOut = [Float](repeating: 0, count: 10)
        var rOut = [Float](repeating: 0, count: 10)
        let drained1 = lOut.withUnsafeMutableBufferPointer { lb in
            rOut.withUnsafeMutableBufferPointer { rb in
                let dst = [lb.baseAddress!, rb.baseAddress!]
                return dst.withUnsafeBufferPointer { ptr in
                    ring.readRawFloat(into: ptr.baseAddress!, channelCount: 2, maxFrames: 10)
                }
            }
        }
        #expect(drained1 == 10)
        #expect(ring.availableToRead == 0)
        for i in 0..<10 {
            #expect(abs(lOut[i] - lIn[i]) < 1e-6)
            #expect(abs(rOut[i] - rIn[i]) < 1e-6)
        }
    }
    #endif
}
