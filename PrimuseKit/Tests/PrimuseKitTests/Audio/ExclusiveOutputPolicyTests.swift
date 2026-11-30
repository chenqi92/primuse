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

    @Test("Core Audio Direct HAL policy selects Integer Mode and >384 kHz rates safely")
    func directHALRoutingPolicy() {
        #expect(CoreAudioDirectOutputPolicy.isValidSampleRate(768_000, isDSDCarrier: false))
        #expect(!CoreAudioDirectOutputPolicy.isValidSampleRate(1_411_200, isDSDCarrier: false))
        #expect(CoreAudioDirectOutputPolicy.isValidSampleRate(705_600, isDSDCarrier: true))
        #expect(CoreAudioDirectOutputPolicy.isValidSampleRate(1_411_200, isDSDCarrier: true))
        #expect(!CoreAudioDirectOutputPolicy.isValidSampleRate(0, isDSDCarrier: false))

        // High-Fidelity + Exclusive held -> Direct HAL (Integer Mode).
        #expect(CoreAudioDirectOutputPolicy.shouldUseDirectHALBackend(
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: true,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: false,
            targetSampleRate: 96_000,
            isDSDCarrier: false
        ))
        // High-Fidelity > 384 kHz -> Direct HAL even without Exclusive Mode.
        #expect(CoreAudioDirectOutputPolicy.shouldUseDirectHALBackend(
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: false,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: false,
            targetSampleRate: 768_000,
            isDSDCarrier: false
        ))
        // DSD256 DoP (705.6 kHz) -> Direct HAL.
        #expect(CoreAudioDirectOutputPolicy.shouldUseDirectHALBackend(
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: false,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: false,
            targetSampleRate: 705_600,
            isDSDCarrier: true
        ))
        // Non-exclusive <= 384 kHz, Effects mode, AirPlay, or wireless stay off Direct HAL.
        #expect(!CoreAudioDirectOutputPolicy.shouldUseDirectHALBackend(
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: false,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: false,
            targetSampleRate: 192_000,
            isDSDCarrier: false
        ))
        #expect(!CoreAudioDirectOutputPolicy.shouldUseDirectHALBackend(
            outputModeIsHighFidelity: false,
            isExclusiveOutputHeld: true,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: false,
            targetSampleRate: 96_000,
            isDSDCarrier: false
        ))
        #expect(!CoreAudioDirectOutputPolicy.shouldUseDirectHALBackend(
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: true,
            usesAirPlaySampleBuffer: true,
            isSystemManagedWireless: false,
            targetSampleRate: 96_000,
            isDSDCarrier: false
        ))
        #expect(!CoreAudioDirectOutputPolicy.shouldUseDirectHALBackend(
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: true,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: true,
            targetSampleRate: 96_000,
            isDSDCarrier: false
        ))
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
                    ditherState: &prng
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
                ditherState: &prng
            )
        }
        #expect(drained == 30)
        #expect(ring.underrunCount == 1)
        for i in 30..<40 {
            #expect(tail[i * 2] == 0)
            #expect(tail[i * 2 + 1] == 0)
        }
    }
    #endif
}
