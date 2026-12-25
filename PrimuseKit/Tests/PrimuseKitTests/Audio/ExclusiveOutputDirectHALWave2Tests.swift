import Foundation
import Testing
@testable import PrimuseKit

@Suite("Exclusive output device — Wave 2 Direct HAL policy and render safety")
struct ExclusiveOutputDirectHALWave2Tests {
    @Test("Direct HAL bypasses 64-bit EQ/ReplayGain whenever Direct HAL is eligible on a wired High-Fidelity route")
    func directHALBypassesDirectDSPWhenEligible() {
        // Exclusive + High-Fidelity + wired DAC -> Direct HAL takes precedence over EQ/ReplayGain at any valid PCM rate.
        #expect(CoreAudioDirectOutputPolicy.bypassesDirectDSP(
            directHALEnabled: true,
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: true,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: false,
            targetSampleRate: 44_100,
            isDSDCarrier: false
        ))
        #expect(CoreAudioDirectOutputPolicy.bypassesDirectDSP(
            directHALEnabled: true,
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: true,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: false,
            targetSampleRate: 96_000,
            isDSDCarrier: false
        ))
        // Non-exclusive >384 kHz PCM on wired DAC -> Direct HAL takes precedence so 705.6/768 kHz isn't capped to 384 kHz.
        #expect(CoreAudioDirectOutputPolicy.bypassesDirectDSP(
            directHALEnabled: true,
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: false,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: false,
            targetSampleRate: 705_600,
            isDSDCarrier: false
        ))
        #expect(CoreAudioDirectOutputPolicy.bypassesDirectDSP(
            directHALEnabled: true,
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: false,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: false,
            targetSampleRate: 768_000,
            isDSDCarrier: false
        ))
        // Non-exclusive <=384 kHz PCM stays on AVAudioEngine so 64-bit EQ/ReplayGain remain active.
        #expect(!CoreAudioDirectOutputPolicy.bypassesDirectDSP(
            directHALEnabled: true,
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: false,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: false,
            targetSampleRate: 192_000,
            isDSDCarrier: false
        ))
        #expect(!CoreAudioDirectOutputPolicy.bypassesDirectDSP(
            directHALEnabled: true,
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: false,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: false,
            targetSampleRate: 384_000,
            isDSDCarrier: false
        ))
        // Direct HAL disabled, Effects mode, AirPlay, or wireless keep 64-bit EQ/ReplayGain available.
        #expect(!CoreAudioDirectOutputPolicy.bypassesDirectDSP(
            directHALEnabled: false,
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: true,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: false,
            targetSampleRate: 96_000,
            isDSDCarrier: false
        ))
        #expect(!CoreAudioDirectOutputPolicy.bypassesDirectDSP(
            directHALEnabled: true,
            outputModeIsHighFidelity: false,
            isExclusiveOutputHeld: true,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: false,
            targetSampleRate: 96_000,
            isDSDCarrier: false
        ))
        #expect(!CoreAudioDirectOutputPolicy.bypassesDirectDSP(
            directHALEnabled: true,
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: true,
            usesAirPlaySampleBuffer: true,
            isSystemManagedWireless: false,
            targetSampleRate: 96_000,
            isDSDCarrier: false
        ))
        #expect(!CoreAudioDirectOutputPolicy.bypassesDirectDSP(
            directHALEnabled: true,
            outputModeIsHighFidelity: true,
            isExclusiveOutputHeld: true,
            usesAirPlaySampleBuffer: false,
            isSystemManagedWireless: true,
            targetSampleRate: 96_000,
            isDSDCarrier: false
        ))
    }

    @Test("Non-interleaved optional destination buffers skip nil channel slots without overwriting channel 0")
    func optionalDestinationBuffersSkipNilNonInterleavedSlots() {
        let format = CoreAudioHardwareSampleFormat(
            encoding: .float32,
            channelCount: 2,
            isInterleaved: false,
            isBigEndian: false,
            isNonMixable: false,
            bytesPerFrame: 4
        )
        let left: [Float] = [0.25, 0.5, -0.25, -0.5]
        let right: [Float] = [0.9, -0.9, 0.8, -0.8]
        var outLeft = [Float](repeating: -99, count: 4)
        var prng: UInt64 = 1

        left.withUnsafeBufferPointer { lBuf in
            right.withUnsafeBufferPointer { rBuf in
                let src = [lBuf.baseAddress!, rBuf.baseAddress!]
                src.withUnsafeBufferPointer { srcPtr in
                    outLeft.withUnsafeMutableBytes { dst0 in
                        var dstPtrs: [UnsafeMutableRawPointer?] = [dst0.baseAddress, nil]
                        dstPtrs.withUnsafeBufferPointer { ptrBuf in
                            CoreAudioSamplePacker.pack(
                                sourceChannels: srcPtr.baseAddress!,
                                sourceChannelCount: 2,
                                frameCount: 4,
                                destinationBuffers: ptrBuf.baseAddress!,
                                destinationBufferCount: 2,
                                format: format,
                                gain: 1.0,
                                isDSDCarrier: false,
                                ditherState: &prng
                            )
                        }
                    }
                }
            }
        }
        // Channel 0 must retain left-channel samples and never be overwritten by channel 1.
        for i in 0..<4 {
            #expect(abs(outLeft[i] - left[i]) < 1e-6)
        }

        // Channel 0 nil, channel 1 valid -> channel 1 receives right-channel samples cleanly.
        var outRight = [Float](repeating: -99, count: 4)
        left.withUnsafeBufferPointer { lBuf in
            right.withUnsafeBufferPointer { rBuf in
                let src = [lBuf.baseAddress!, rBuf.baseAddress!]
                src.withUnsafeBufferPointer { srcPtr in
                    outRight.withUnsafeMutableBytes { dst1 in
                        var dstPtrs: [UnsafeMutableRawPointer?] = [nil, dst1.baseAddress]
                        dstPtrs.withUnsafeBufferPointer { ptrBuf in
                            CoreAudioSamplePacker.pack(
                                sourceChannels: srcPtr.baseAddress!,
                                sourceChannelCount: 2,
                                frameCount: 4,
                                destinationBuffers: ptrBuf.baseAddress!,
                                destinationBufferCount: 2,
                                format: format,
                                gain: 1.0,
                                isDSDCarrier: false,
                                ditherState: &prng
                            )
                        }
                    }
                }
            }
        }
        for i in 0..<4 {
            #expect(abs(outRight[i] - right[i]) < 1e-6)
        }
    }

    #if os(macOS) || os(iOS)
    @Test("Ring buffer readAndPack and fillDoPIdle handle nil non-interleaved slots during underrun")
    func ringBufferSkipsNilSlotsOnUnderrunAndDoPIdle() {
        let ring = CoreAudioPCMRingBuffer(channelCount: 2, minimumFrameCapacity: 32)
        let left: [Float] = [0.25, 0.5]
        let right: [Float] = [-0.75, -0.25]
        left.withUnsafeBufferPointer { lBuf in
            right.withUnsafeBufferPointer { rBuf in
                let src = [lBuf.baseAddress!, rBuf.baseAddress!]
                src.withUnsafeBufferPointer { srcPtr in
                    _ = ring.write(sourceChannels: srcPtr.baseAddress!, sourceChannelCount: 2, frameCount: 2)
                }
            }
        }

        let format = CoreAudioHardwareSampleFormat(
            encoding: .float32,
            channelCount: 2,
            isInterleaved: false,
            isBigEndian: false,
            isNonMixable: false,
            bytesPerFrame: 4
        )
        var outLeft = [Float](repeating: 7.0, count: 4)
        var prng: UInt64 = 1
        var dopOdd = false
        let rendered = outLeft.withUnsafeMutableBytes { dst0 in
            let dstPtrs: [UnsafeMutableRawPointer?] = [dst0.baseAddress, nil]
            return dstPtrs.withUnsafeBufferPointer { ptrBuf in
                ring.readAndPack(
                    frameCount: 4,
                    destinationBuffers: ptrBuf.baseAddress!,
                    destinationBufferCount: 2,
                    format: format,
                    gain: 1.0,
                    isDSDCarrier: false,
                    ditherState: &prng,
                    dopMarkerOdd: &dopOdd
                )
            }
        }
        #expect(rendered == 2)
        #expect(abs(outLeft[0] - 0.25) < 1e-6)
        #expect(abs(outLeft[1] - 0.5) < 1e-6)
        #expect(outLeft[2] == 0)
        #expect(outLeft[3] == 0)

        let dopFormat = CoreAudioHardwareSampleFormat(
            encoding: .signedInt32,
            channelCount: 2,
            isInterleaved: false,
            isBigEndian: false,
            isNonMixable: true,
            bytesPerFrame: 4
        )
        var outDoPRight = [UInt32](repeating: 0, count: 2)
        dopOdd = false
        outDoPRight.withUnsafeMutableBytes { dst1 in
            let dstPtrs: [UnsafeMutableRawPointer?] = [nil, dst1.baseAddress]
            dstPtrs.withUnsafeBufferPointer { ptrBuf in
                CoreAudioSamplePacker.fillDoPIdle(
                    destinationBuffers: ptrBuf.baseAddress!,
                    destinationBufferCount: 2,
                    frameCount: 2,
                    format: dopFormat,
                    dopMarkerOdd: &dopOdd
                )
            }
        }
        #expect(outDoPRight[0] == 0x0569_6900)
        #expect(outDoPRight[1] == 0xFA69_6900)
    }
    #endif

    @Test("Non-mixable negotiation requires Exclusive Output and DoP failures do not suppress session PCM")
    func nonMixableExclusiveDependencyAndPerTrackDoPFailurePolicy() {
        #expect(CoreAudioDirectOutputPolicy.canNegotiateNonMixableFormat(
            directHALEnabled: true,
            isExclusiveOutputHeld: true
        ))
        #expect(!CoreAudioDirectOutputPolicy.canNegotiateNonMixableFormat(
            directHALEnabled: true,
            isExclusiveOutputHeld: false
        ))
        #expect(!CoreAudioDirectOutputPolicy.canNegotiateNonMixableFormat(
            directHALEnabled: false,
            isExclusiveOutputHeld: true
        ))
        #expect(!CoreAudioDirectOutputPolicy.shouldSuppressSessionOnFailure(isDSDCarrier: true))
        #expect(CoreAudioDirectOutputPolicy.shouldSuppressSessionOnFailure(isDSDCarrier: false))
    }
}
