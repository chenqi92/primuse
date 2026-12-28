import AppKit
import AVFoundation
import CoreAudio
import os
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class CoreAudioDirectHALTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() async throws {
        suite = "mac-direct-hal-tests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        defaults = nil
    }

    private func makeEngine() -> AudioEngine {
        AudioEngine(volumeDefaults: defaults, outputDefaults: defaults)
    }

    private func makeEngine(
        connectDirectOutput: @escaping @MainActor (AVAudioEngine, AVAudioNode, AVAudioFormat) throws -> Void
    ) -> AudioEngine {
        AudioEngine(
            volumeDefaults: defaults,
            outputDefaults: defaults,
            connectDirectOutput: connectDirectOutput
        )
    }

    func testCoreAudioDirectHALDefaultsOffAndRequiresOptIn() {
        let settings = PlaybackSettingsStore(
            defaults: defaults,
            cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )
        XCTAssertFalse(settings.coreAudioDirectHALEnabled)
        XCTAssertFalse(PlaybackSettings().coreAudioDirectHALEnabled)

        let engine = makeEngine()
        XCTAssertFalse(engine.coreAudioDirectHALRequested)
        XCTAssertEqual(engine.activeMaximumPCMSampleRate, DirectPCMOutputSampleRatePolicy.maximumSampleRate)
        XCTAssertEqual(engine.activeMaximumSampleRate, DirectPCMOutputSampleRatePolicy.maximumSampleRate)
        let format768 = AVAudioFormat(standardFormatWithSampleRate: 768_000, channels: 2)
        XCTAssertFalse(engine.shouldUseCoreAudioDirectBackend(
            outputMode: .highFidelity,
            isDSDCarrier: false,
            directSourceFormat: format768,
            wantsAirPlaySampleBuffer: false,
            hasDirectDSPProcessing: false
        ))

        engine.coreAudioDirectHALRequested = true
        XCTAssertEqual(engine.activeMaximumPCMSampleRate, CoreAudioDirectOutputPolicy.maximumPCMSampleRate)
        XCTAssertEqual(engine.activeMaximumPCMSampleRate(hasDirectDSPProcessing: true), DirectPCMOutputSampleRatePolicy.maximumSampleRate)
        XCTAssertEqual(engine.activeMaximumSampleRate, CoreAudioDirectOutputPolicy.maximumDoPSampleRate)
    }

    func testCoreAudioDirectBackendPacksDoPWordsUnchangedToInt24AndInt32() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).dsf")
        let blockSize = 4096
        let blockCount = 2
        let bytesPerChannel = blockSize * blockCount
        let payloadSize = bytesPerChannel * 2
        var dsf = Data("DSD ".utf8)
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { dsf.append(contentsOf: $0) }
        }
        appendLE(UInt64(28))
        appendLE(UInt64(92 + payloadSize))
        appendLE(UInt64(0))
        dsf.append(contentsOf: "fmt ".utf8)
        appendLE(UInt64(52))
        for field: UInt32 in [1, 0, 2, 2, 2_822_400, 8] { appendLE(field) }
        appendLE(UInt64(bytesPerChannel * 8))
        appendLE(UInt32(blockSize))
        appendLE(UInt32(0))
        dsf.append(contentsOf: "data".utf8)
        appendLE(UInt64(12 + payloadSize))
        func payloadByte(_ index: Int, channel: Int) -> UInt8 {
            UInt8(truncatingIfNeeded: index * 19 + (index >> 7) + channel * 67)
        }
        for block in 0..<blockCount {
            for channel in 0..<2 {
                for offset in 0..<blockSize {
                    dsf.append(payloadByte(block * blockSize + offset, channel: channel))
                }
            }
        }
        try dsf.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let decoder = NativeAudioDecoder()
        let format = try XCTUnwrap(decoder.dsdOutputFormat(for: file, mode: .dop))
        var decodedBuffers: [AVAudioPCMBuffer] = []
        for try await buffer in decoder.decode(from: file, outputFormat: format, dsdMode: .dop, onResolveSourceLength: nil) {
            decodedBuffers.append(buffer)
        }
        let totalWords = bytesPerChannel / 2

        let int24Fmt = CoreAudioHardwareSampleFormat(
            encoding: .signedInt24Packed, channelCount: 2,
            isInterleaved: true, isBigEndian: false, isNonMixable: true, bytesPerFrame: 6
        )
        let backend24 = try CoreAudioDirectOutputBackend(offlineFormat: int24Fmt, sampleRate: format.sampleRate, isDSDCarrier: true)
        defer { backend24.tearDown() }
        backend24.setVolume(0.2)
        XCTAssertTrue(backend24.isIntegerMode)
        var cursor: Int64 = 0
        for buffer in decodedBuffers {
            let end = cursor + Int64(buffer.frameLength)
            backend24.enqueue(buffer: buffer, startFrame: cursor, endFrame: end, completionHandler: nil)
            cursor = end
        }
        var bytes24 = [UInt8](repeating: 0, count: 1024 * 6)
        for start in stride(from: 0, to: totalWords, by: 1024) {
            let rendered: Int64 = bytes24.withUnsafeMutableBytes { raw in
                var list = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
                )
                return backend24.renderOffline(into: &list)
            }
            XCTAssertEqual(rendered, 1024)
            for frame in 0..<1024 {
                let index = start + frame
                let marker = index.isMultiple(of: 2) ? 0x05 : 0xfa
                for channel in 0..<2 {
                    let expected = marker << 16 | Int(payloadByte(2 * index, channel: channel)) << 8
                        | Int(payloadByte(2 * index + 1, channel: channel))
                    let off = frame * 6 + channel * 3
                    let actual = Int(bytes24[off]) | (Int(bytes24[off + 1]) << 8) | (Int(bytes24[off + 2]) << 16)
                    guard actual == expected else {
                        return XCTFail("Int24 DoP frame \(index) ch \(channel): expected \(expected), got \(actual)")
                    }
                }
            }
        }

        let int32Fmt = CoreAudioHardwareSampleFormat(
            encoding: .signedInt32, channelCount: 2,
            isInterleaved: true, isBigEndian: false, isNonMixable: true, bytesPerFrame: 8
        )
        let backend32 = try CoreAudioDirectOutputBackend(offlineFormat: int32Fmt, sampleRate: format.sampleRate, isDSDCarrier: true)
        defer { backend32.tearDown() }
        backend32.setVolume(0.2)
        cursor = 0
        for buffer in decodedBuffers {
            let end = cursor + Int64(buffer.frameLength)
            backend32.enqueue(buffer: buffer, startFrame: cursor, endFrame: end, completionHandler: nil)
            cursor = end
        }
        var bytes32 = [UInt8](repeating: 0, count: 1024 * 8)
        let rendered32: Int64 = bytes32.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return backend32.renderOffline(into: &list)
        }
        XCTAssertEqual(rendered32, 1024)
        for frame in 0..<1024 {
            let marker = frame.isMultiple(of: 2) ? 0x05 : 0xfa
            for channel in 0..<2 {
                let expected = marker << 16 | Int(payloadByte(2 * frame, channel: channel)) << 8
                    | Int(payloadByte(2 * frame + 1, channel: channel))
                let off = frame * 8 + channel * 4
                let u32 = UInt32(bytes32[off]) | (UInt32(bytes32[off + 1]) << 8)
                    | (UInt32(bytes32[off + 2]) << 16) | (UInt32(bytes32[off + 3]) << 24)
                XCTAssertEqual(u32 & 0xFF, 0)
                XCTAssertEqual(Int((u32 >> 8) & 0x00FF_FFFF), expected)
            }
        }
    }

    func testCoreAudioDirectBackendRefusesDoPOnFloatAndMixableFormats() {
        let rejectedFormats = [
            CoreAudioHardwareSampleFormat(
                encoding: .float32, channelCount: 2, isInterleaved: true,
                isBigEndian: false, isNonMixable: false, bytesPerFrame: 8
            ),
            CoreAudioHardwareSampleFormat(
                encoding: .float32, channelCount: 2, isInterleaved: true,
                isBigEndian: false, isNonMixable: true, bytesPerFrame: 8
            ),
            CoreAudioHardwareSampleFormat(
                encoding: .signedInt24Packed, channelCount: 2, isInterleaved: true,
                isBigEndian: false, isNonMixable: false, bytesPerFrame: 6
            ),
            CoreAudioHardwareSampleFormat(
                encoding: .signedInt32, channelCount: 2, isInterleaved: true,
                isBigEndian: false, isNonMixable: false, bytesPerFrame: 8
            ),
            CoreAudioHardwareSampleFormat(
                encoding: .signedInt16, channelCount: 2, isInterleaved: true,
                isBigEndian: false, isNonMixable: true, bytesPerFrame: 4
            ),
        ]
        for rejected in rejectedFormats {
            XCTAssertThrowsError(
                try CoreAudioDirectOutputBackend(offlineFormat: rejected, sampleRate: 176_400, isDSDCarrier: true)
            )
        }
    }

    func testDoPPauseKeepsIOProcRunningWithContinuousMarkersAndMultichannelIdleUntilIdleRelease() throws {
        let int24FourChannel = CoreAudioHardwareSampleFormat(
            encoding: .signedInt24Packed, channelCount: 4,
            isInterleaved: true, isBigEndian: false, isNonMixable: true, bytesPerFrame: 12
        )
        let backend = try CoreAudioDirectOutputBackend(
            offlineFormat: int24FourChannel,
            sampleRate: 176_400,
            isDSDCarrier: true
        )
        defer { backend.tearDown() }

        func encodeWord(_ word24: Int32) -> Float {
            let signed = (word24 & 0x80_0000) != 0 ? (word24 | ~0x00FF_FFFF) : word24
            return Float(signed) / 8_388_608.0
        }

        let stereoFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 176_400, channels: 2))
        let firstBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: stereoFormat, frameCapacity: 2))
        firstBuf.frameLength = 2
        firstBuf.floatChannelData![0][0] = encodeWord(0x05_1122)
        firstBuf.floatChannelData![1][0] = encodeWord(0x05_1122)
        firstBuf.floatChannelData![0][1] = encodeWord(0xFA_3344)
        firstBuf.floatChannelData![1][1] = encodeWord(0xFA_3344)
        backend.enqueue(buffer: firstBuf, startFrame: 0, endFrame: 2, completionHandler: nil)

        XCTAssertTrue(backend.play())
        XCTAssertTrue(backend.isPlaying)
        XCTAssertTrue(backend.isIOProcStarted)

        var realBytes = [UInt8](repeating: 0, count: 2 * 12)
        let renderedReal: Int64 = realBytes.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 4, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return backend.renderOffline(into: &list, playing: true)
        }
        XCTAssertEqual(renderedReal, 2)
        let expectedRealPrimary = [0x05_1122, 0xFA_3344]
        let expectedRealExtra = [0x05_6969, 0xFA_6969]
        for f in 0..<2 {
            for ch in 0..<4 {
                let off = f * 12 + ch * 3
                let word = Int(realBytes[off]) | (Int(realBytes[off + 1]) << 8) | (Int(realBytes[off + 2]) << 16)
                XCTAssertEqual(word, ch < 2 ? expectedRealPrimary[f] : expectedRealExtra[f])
            }
        }

        // Pausing DoP must keep the IOProc started so idle frames keep the DAC locked in DSD mode.
        backend.pause()
        XCTAssertFalse(backend.isPlaying)
        XCTAssertTrue(backend.isIOProcStarted)

        // Render an ODD number (3) of paused DoP idle frames: 0x05_6969, 0xFA_6969, 0x05_6969.
        var pausedBytes = [UInt8](repeating: 0, count: 3 * 12)
        let pausedFrames: Int64 = pausedBytes.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 4, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return backend.renderOffline(into: &list, playing: false)
        }
        XCTAssertEqual(pausedFrames, 0)
        let expectedPaused = [0x05_6969, 0xFA_6969, 0x05_6969]
        for f in 0..<3 {
            for ch in 0..<4 {
                let off = f * 12 + ch * 3
                let word = Int(pausedBytes[off]) | (Int(pausedBytes[off + 1]) << 8) | (Int(pausedBytes[off + 2]) << 16)
                XCTAssertEqual(word, expectedPaused[f])
            }
        }

        // Resuming with pre-packed real DoP frames starting at 0x05 must restamp markers to
        // 0xFA then 0x05 (no repeated 0x05!) while preserving every 16-bit DSD payload intact.
        let resumedBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: stereoFormat, frameCapacity: 2))
        resumedBuf.frameLength = 2
        resumedBuf.floatChannelData![0][0] = encodeWord(0x05_ABCD)
        resumedBuf.floatChannelData![1][0] = encodeWord(0x05_ABCD)
        resumedBuf.floatChannelData![0][1] = encodeWord(0xFA_EF01)
        resumedBuf.floatChannelData![1][1] = encodeWord(0xFA_EF01)
        backend.enqueue(buffer: resumedBuf, startFrame: 2, endFrame: 4, completionHandler: nil)
        XCTAssertTrue(backend.resume())

        var resumedBytes = [UInt8](repeating: 0, count: 2 * 12)
        let renderedResumed: Int64 = resumedBytes.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 4, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return backend.renderOffline(into: &list, playing: true)
        }
        XCTAssertEqual(renderedResumed, 2)
        let expectedResumedPrimary = [0xFA_ABCD, 0x05_EF01]
        let expectedResumedExtra = [0xFA_6969, 0x05_6969]
        for f in 0..<2 {
            for ch in 0..<4 {
                let off = f * 12 + ch * 3
                let word = Int(resumedBytes[off]) | (Int(resumedBytes[off + 1]) << 8) | (Int(resumedBytes[off + 2]) << 16)
                XCTAssertEqual(word, ch < 2 ? expectedResumedPrimary[f] : expectedResumedExtra[f])
            }
        }

        // When the idle-release timer later stops the idle device, the IOProc stops cleanly.
        backend.pause()
        XCTAssertTrue(backend.isIOProcStarted)
        backend.stopDeviceIfIdle()
        XCTAssertFalse(backend.isIOProcStarted)
    }

    func testCoreAudioDirectBackendStartFailureSynchronouslyRebuildsAVAudioEngineAndPlaysQueuedAudio() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let engine = makeEngine { graph, source, fmt in
            try graph.enableManualRenderingMode(.offline, format: fmt, maximumFrameCount: 256)
            try AudioEngine.connect(source, to: graph.outputNode, format: fmt, in: graph)
        }
        defer { engine.stop() }
        engine.coreAudioDirectHALRequested = true

        let failingBackend = try CoreAudioDirectOutputBackend(
            offlineFormat: CoreAudioHardwareSampleFormat(
                encoding: .signedInt24Packed, channelCount: 2,
                isInterleaved: true, isBigEndian: false, isNonMixable: true, bytesPerFrame: 6
            ),
            sampleRate: 48_000,
            isDSDCarrier: false,
            simulatesStartFailure: true
        )
        // Enter High-Fidelity mode through real `configure`, then bind the failing Direct HAL backend.
        try engine.configure(outputMode: .highFidelity, directSourceFormat: format, isDSDCarrier: false)
        engine.tearDownGraph()
        engine.coreAudioDirectHALRequested = true
        engine.coreAudioDirectBackend = failingBackend
        engine.usesCoreAudioDirectBackend = true
        engine.nodeRegistry.attachDirectBackend(failingBackend)
        engine.directSourceFormat = format
        engine.outputFormat = format
        engine.isSetUp = true

        let queued = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256))
        queued.frameLength = 256
        for i in 0..<256 {
            queued.floatChannelData![0][i] = 0.25
            queued.floatChannelData![1][i] = -0.5
        }
        let completionFired = expectation(description: "Transferred PCM completion fires on rebuilt AVAudioEngine")
        let completionCount = OSAllocatedUnfairLock(initialState: 0)
        engine.scheduleBuffer(queued, completionCallbackType: .dataRendered) { _ in
            let count = completionCount.withLock { state -> Int in
                state += 1
                return state
            }
            if count == 1 { completionFired.fulfill() }
        }

        XCTAssertTrue(engine.isDirectHALActive)
        XCTAssertNil(engine.visualizerTapNode)

        // Start failure on <= 384 kHz PCM synchronously rebuilds AVAudioEngine and returns `true`
        // (one unified outcome — no error alert or competing recovery seek).
        XCTAssertTrue(engine.play())
        XCTAssertFalse(engine.usesCoreAudioDirectBackend)
        XCTAssertFalse(engine.isDirectHALActive)
        XCTAssertTrue(engine.coreAudioDirectSessionSuppressed)
        XCTAssertFalse(engine.consumePendingCoreAudioDirectReconfigure())
        XCTAssertEqual(
            engine.coreAudioDirectFallbackReason,
            String(localized: "coreaudio_direct_hal_fallback_runtime")
        )
        XCTAssertEqual(
            engine.coreAudioDirectHALHint(outputMode: .highFidelity, enabled: true),
            String(localized: "coreaudio_direct_hal_fallback_runtime")
        )
        XCTAssertNotNil(engine.visualizerTapNode)
        // Teardown of the failing HAL backend must NOT have prematurely fired the transferred completion.
        XCTAssertEqual(completionCount.withLock { $0 }, 0)

        // Verify the exact queued PCM samples render out of the rebuilt AVAudioEngine
        // and deliver the transferred `.dataRendered` completion callback.
        let graph = try XCTUnwrap(engine.engineForVisualizer)
        let rendered = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256))
        XCTAssertEqual(try graph.renderOffline(256, to: rendered), .success)
        XCTAssertEqual(rendered.floatChannelData![0][0], 0.25, accuracy: 1e-5)
        XCTAssertEqual(rendered.floatChannelData![1][0], -0.5, accuracy: 1e-5)
        wait(for: [completionFired], timeout: 2.0)
        XCTAssertEqual(completionCount.withLock { $0 }, 1)
    }

    func testCoreAudioDirectBackendStartFailureAbove384kHzRequestsSingleReconfigure() throws {
        let format768 = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 768_000, channels: 2))
        let engine = makeEngine()
        defer { engine.stop() }
        engine.coreAudioDirectHALRequested = true

        let failingBackend = try CoreAudioDirectOutputBackend(
            offlineFormat: CoreAudioHardwareSampleFormat(
                encoding: .signedInt24Packed, channelCount: 2,
                isInterleaved: true, isBigEndian: false, isNonMixable: true, bytesPerFrame: 6
            ),
            sampleRate: 768_000,
            isDSDCarrier: false,
            simulatesStartFailure: true
        )
        engine.coreAudioDirectBackend = failingBackend
        engine.usesCoreAudioDirectBackend = true
        engine.directSourceFormat = format768
        engine.outputFormat = format768
        engine.isSetUp = true

        XCTAssertFalse(engine.play())
        XCTAssertFalse(engine.usesCoreAudioDirectBackend)
        XCTAssertTrue(engine.coreAudioDirectSessionSuppressed)
        XCTAssertEqual(engine.activeMaximumPCMSampleRate, DirectPCMOutputSampleRatePolicy.maximumSampleRate)
        XCTAssertTrue(engine.consumePendingCoreAudioDirectReconfigure())
        XCTAssertFalse(engine.consumePendingCoreAudioDirectReconfigure())
    }

    func testCoreAudioDirectSetupFailureSuppressesHALForSubsequentTracksOnSameRoute() throws {
        let format48 = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let format768 = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 768_000, channels: 2))
        let engine = makeEngine { graph, source, _ in
            try graph.enableManualRenderingMode(.offline, format: format48, maximumFrameCount: 256)
            try AudioEngine.connect(source, to: graph.outputNode, format: format48, in: graph)
        }
        defer { engine.stop() }
        engine.coreAudioDirectHALRequested = true

        var setupAttempts = 0
        engine.makeCoreAudioDirectBackendOverride = { _, _ in
            setupAttempts += 1
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
        }

        // First track hits setup failure -> suppresses HAL and falls back to AVAudioEngine.
        try engine.configure(outputMode: .highFidelity, directSourceFormat: format768, isDSDCarrier: false)
        XCTAssertEqual(setupAttempts, 1)
        XCTAssertTrue(engine.coreAudioDirectSessionSuppressed)
        XCTAssertFalse(engine.usesCoreAudioDirectBackend)
        XCTAssertEqual(
            engine.coreAudioDirectFallbackReason,
            String(localized: "coreaudio_direct_hal_fallback_setup")
        )

        // Second track on the same route must NOT attempt HAL setup again (no format thrashing).
        engine.markHardwareConfigurationChanged()
        try engine.configure(outputMode: .highFidelity, directSourceFormat: format768, isDSDCarrier: false)
        XCTAssertEqual(setupAttempts, 1)
        XCTAssertFalse(engine.usesCoreAudioDirectBackend)
    }

    func testDirectHALPauseResumeFadesAndSmoothVolumeRamp() async throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let backend = try CoreAudioDirectOutputBackend(
            offlineFormat: CoreAudioHardwareSampleFormat(
                encoding: .signedInt24Packed, channelCount: 2,
                isInterleaved: true, isBigEndian: false, isNonMixable: true, bytesPerFrame: 6
            ),
            sampleRate: 48_000,
            isDSDCarrier: false
        )
        defer { backend.tearDown() }

        let engine = makeEngine()
        defer { engine.stop() }
        engine.coreAudioDirectBackend = backend
        engine.usesCoreAudioDirectBackend = true
        engine.nodeRegistry.attachDirectBackend(backend)
        engine.outputFormat = format
        engine.isSetUp = true

        // 1) Initial unity playback is bit-exact; mid-stream volume change (slider / sleep fade)
        // ramps smoothly across samples with 24-bit TPDF dither.
        let dc = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
        dc.frameLength = 512
        for i in 0..<512 {
            dc.floatChannelData![0][i] = 0.5
            dc.floatChannelData![1][i] = 0.5
        }
        engine.scheduleBuffer(dc)
        XCTAssertTrue(engine.play())

        var unity24 = [UInt8](repeating: 0, count: 128 * 6)
        let renderedUnity: Int64 = unity24.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return backend.renderOffline(into: &list, playing: true)
        }
        XCTAssertEqual(renderedUnity, 128)
        func sample24(_ bytes: [UInt8], at frame: Int) -> Int32 {
            let off = frame * 6
            let raw = UInt32(bytes[off]) | (UInt32(bytes[off + 1]) << 8) | (UInt32(bytes[off + 2]) << 16)
            return Int32(bitPattern: (raw & 0x0080_0000) != 0 ? (raw | 0xFF00_0000) : raw)
        }
        XCTAssertEqual(sample24(unity24, at: 0), 4_194_304)

        engine.setVolume(0.25)
        var out24 = [UInt8](repeating: 0, count: 256 * 6)
        let rendered: Int64 = out24.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return backend.renderOffline(into: &list, playing: true)
        }
        XCTAssertEqual(rendered, 256)
        // First sample starts near unity (0.5 * 2^23 = 4_194_304) and ramps smoothly down toward 0.125 * 2^23 (1_048_576).
        XCTAssertGreaterThan(sample24(out24, at: 0), 3_500_000)
        XCTAssertLessThan(sample24(out24, at: 255), 1_500_000)

        // 2) pauseWithFade ramps transportFadeGain down, pauses cleanly, and restores fade gain to 1.0.
        engine.pauseWithFade()
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while engine.isPlaying, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(engine.isPlaying)
        XCTAssertFalse(backend.isIOProcStarted)
        XCTAssertEqual(backend.currentTransportFadeGain, 1.0, accuracy: 1e-4)

        // 3) resumeWithFade starts from 0 and ramps cleanly back up to 1.0.
        XCTAssertTrue(engine.resumeWithFade())
        XCTAssertTrue(engine.isPlaying)
        XCTAssertLessThan(backend.currentTransportFadeGain, 0.5)
        let resumeDeadline = ContinuousClock.now.advanced(by: .seconds(1))
        while backend.currentTransportFadeGain < 0.99, ContinuousClock.now < resumeDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(backend.currentTransportFadeGain, 1.0, accuracy: 1e-4)
    }

    func testIdleExclusiveReleaseRestoresNonMixableAndSampleRateOverrides() {
        let engine = makeEngine()
        defer { engine.stop() }

        var restoreCalls: [Bool] = []
        engine.exclusiveOutputController.onRestorePhysicalFormatsForTesting = { restoringSampleRate in
            restoreCalls.append(restoringSampleRate)
        }

        // Mixable-only override without sample-rate override keeps main's idle-release behavior.
        engine.exclusiveOutputController.registerOverridesForTesting(
            deviceID: 100,
            nonMixable: false,
            originalSampleRate: 48_000,
            appliedSampleRate: 48_000
        )
        engine.releaseExclusiveOutput(restoringFormats: false)
        XCTAssertEqual(restoreCalls, [])

        // Non-mixable Integer Mode + high sample rate MUST be restored even on idle release (`restoringFormats: false`).
        engine.exclusiveOutputController.registerOverridesForTesting(
            deviceID: 100,
            nonMixable: true,
            originalSampleRate: 48_000,
            appliedSampleRate: 768_000
        )
        XCTAssertTrue(engine.exclusiveOutputController.hasNonMixableOverride)
        XCTAssertTrue(engine.exclusiveOutputController.hasSampleRateOverride)
        engine.releaseExclusiveOutput(restoringFormats: false)
        XCTAssertEqual(restoreCalls, [true])
        XCTAssertFalse(engine.exclusiveOutputController.hasNonMixableOverride)
        XCTAssertFalse(engine.exclusiveOutputController.hasSampleRateOverride)
        XCTAssertTrue(engine.hardwareConfigurationRequiresGraphRebuild)
    }

    func testDirectHALRecoveryRespondsToUnexpectedStopOverloadAndSleepWake() throws {
        let backend = try CoreAudioDirectOutputBackend(
            offlineFormat: CoreAudioHardwareSampleFormat(
                encoding: .signedInt24Packed, channelCount: 2,
                isInterleaved: true, isBigEndian: false, isNonMixable: true, bytesPerFrame: 6
            ),
            sampleRate: 96_000,
            isDSDCarrier: false
        )
        defer { backend.tearDown() }

        let engine = makeEngine()
        defer { engine.stop() }
        engine.coreAudioDirectBackend = backend
        engine.usesCoreAudioDirectBackend = true
        engine.isSetUp = true

        var notifications = 0
        let token = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: nil
        ) { _ in
            notifications += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        engine.handleCoreAudioDirectRecovery(reason: "deviceStoppedUnexpectedly")
        XCTAssertEqual(notifications, 1)

        engine.handleCoreAudioDirectRecovery(reason: "processorOverload")
        XCTAssertEqual(notifications, 2)

        var restoreCalls: [Bool] = []
        engine.exclusiveOutputController.onRestorePhysicalFormatsForTesting = { restoreCalls.append($0) }
        engine.exclusiveOutputController.registerOverridesForTesting(
            deviceID: 200, nonMixable: true, originalSampleRate: 48_000, appliedSampleRate: 96_000
        )
        engine.handleCoreAudioDirectRecovery(reason: "systemWillSleep")
        XCTAssertEqual(restoreCalls, [true])
        XCTAssertEqual(notifications, 2)

        engine.handleCoreAudioDirectRecovery(reason: "systemDidWake")
        XCTAssertEqual(notifications, 3)
    }

    func testDirectDSPProcessingDisablesDirectHALForPCMWhileAllowingDoPAndRebuildingWhenToggled() throws {
        let format48 = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let format768 = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 768_000, channels: 2))
        let formatDoP = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 705_600, channels: 2))
        let engine = makeEngine { graph, source, fmt in
            let sinkFormat = fmt.sampleRate > DirectPCMOutputSampleRatePolicy.maximumSampleRate ? format48 : fmt
            try graph.enableManualRenderingMode(.offline, format: sinkFormat, maximumFrameCount: 256)
            try AudioEngine.connect(source, to: graph.outputNode, format: sinkFormat, in: graph)
        }
        defer { engine.stop() }
        engine.coreAudioDirectHALRequested = true

        var createdBackends: [(Double, Bool)] = []
        engine.makeCoreAudioDirectBackendOverride = { fmt, isDSD in
            let rate = fmt?.sampleRate ?? 48_000
            createdBackends.append((rate, isDSD))
            let hw = CoreAudioHardwareSampleFormat(
                encoding: .signedInt24Packed, channelCount: 2,
                isInterleaved: true, isBigEndian: false, isNonMixable: true, bytesPerFrame: 6
            )
            let backend = try CoreAudioDirectOutputBackend(offlineFormat: hw, sampleRate: rate, isDSDCarrier: isDSD)
            let outFmt = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
            return (backend, outFmt)
        }

        // With 64-bit direct DSP enabled, PCM stays on AVAudioEngine so EQ/ReplayGain are never dropped.
        try engine.configure(
            outputMode: .highFidelity,
            directSourceFormat: format48,
            isDSDCarrier: false,
            includeDirectProcessor: true
        )
        XCTAssertFalse(engine.usesCoreAudioDirectBackend)
        XCTAssertNotNil(engine.eqNode)
        XCTAssertTrue(createdBackends.isEmpty)

        // Turning direct DSP off switches cleanly onto Direct HAL when eligible (>384 kHz PCM).
        try engine.configure(
            outputMode: .highFidelity,
            directSourceFormat: format768,
            isDSDCarrier: false,
            includeDirectProcessor: false
        )
        XCTAssertTrue(engine.usesCoreAudioDirectBackend)
        XCTAssertNil(engine.eqNode)
        XCTAssertEqual(createdBackends.count, 1)
        XCTAssertEqual(createdBackends[0].0, 768_000)
        XCTAssertFalse(createdBackends[0].1)

        // Turning direct DSP back on tears down Direct HAL and attaches the 64-bit direct processor.
        try engine.configure(
            outputMode: .highFidelity,
            directSourceFormat: format48,
            isDSDCarrier: false,
            includeDirectProcessor: true
        )
        XCTAssertFalse(engine.usesCoreAudioDirectBackend)
        XCTAssertNotNil(engine.eqNode)

        // DoP carriers bypass DSP and remain eligible for Direct HAL even when includeDirectProcessor is true.
        try engine.configure(
            outputMode: .highFidelity,
            directSourceFormat: formatDoP,
            isDSDCarrier: true,
            includeDirectProcessor: true
        )
        XCTAssertTrue(engine.usesCoreAudioDirectBackend)
        XCTAssertNil(engine.eqNode)
        XCTAssertEqual(createdBackends.count, 2)
        XCTAssertEqual(createdBackends[1].0, 705_600)
        XCTAssertTrue(createdBackends[1].1)
    }

    func testMergedExclusiveBitDepthAndSettingsActionAndVisualizerFeedRespectDirectHALAndEffects() async throws {
        let settings = PlaybackSettingsStore(
            defaults: defaults,
            cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )
        let sessionURL = FileManager.default.temporaryDirectory.appendingPathComponent("direct-hal-merge-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: sessionURL) }
        let engine = makeEngine()
        defer { engine.stop() }
        let player = AudioPlayerService(
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: sessionURL),
            audioEngine: engine
        )

        // SettingsActionService: Exclusive Output works in Effects mode (#520), while Direct HAL requires High Fidelity.
        let actionService = SettingsActionService(playback: settings, defaults: defaults)
        settings.outputMode = .effects
        XCTAssertNil(actionService.unavailableReason(for: "playback.exclusiveOutput"))
        XCTAssertNotNil(actionService.unavailableReason(for: "playback.coreAudioDirectHAL"))
        settings.outputMode = .highFidelity
        XCTAssertNil(actionService.unavailableReason(for: "playback.coreAudioDirectHAL"))

        // matchExclusiveOutputBitDepth must restore leftover non-mixable overrides whenever DSP or Effects
        // disqualifies Direct HAL, even if coreAudioDirectHALEnabled is on.
        let playID = UUID()
        player.playID = playID
        engine.coreAudioDirectHALRequested = true
        let format768 = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 768_000, channels: 2))
        var restoreCalls: [Bool] = []
        engine.exclusiveOutputController.onRestorePhysicalFormatsForTesting = { restoreCalls.append($0) }

        engine.exclusiveOutputController.registerOverridesForTesting(
            deviceID: 300, nonMixable: true, originalSampleRate: 48_000, appliedSampleRate: 768_000
        )
        try await player.matchExclusiveOutputBitDepth(
            sourceBitDepth: 16, carriesDSD: false, isDSDCarrier: false,
            preservesProcessingHeadroom: true, graphMode: .highFidelity,
            directSourceFormat: format768, wantsAirPlaySampleBuffer: false,
            hasDirectDSPProcessing: true, expectedPlayID: playID
        )
        XCTAssertEqual(restoreCalls, [false], "Direct DSP on PCM must restore non-mixable override before AVAudioEngine opens")

        engine.exclusiveOutputController.registerOverridesForTesting(
            deviceID: 301, nonMixable: true, originalSampleRate: 48_000, appliedSampleRate: 96_000
        )
        try await player.matchExclusiveOutputBitDepth(
            sourceBitDepth: 16, carriesDSD: false, isDSDCarrier: false,
            preservesProcessingHeadroom: true, graphMode: .effects,
            directSourceFormat: nil, wantsAirPlaySampleBuffer: false,
            hasDirectDSPProcessing: false, expectedPlayID: playID
        )
        XCTAssertEqual(restoreCalls, [false, false], "Effects graph must never keep a non-mixable physical format")

        // Unified realtime visualizer feed predicate reports no feed while Direct HAL is active.
        let song = Song(id: "hal-vis-\(UUID())", title: "HAL Track", duration: 10, fileFormat: .flac, filePath: "t.flac", sourceID: "test")
        player.currentSong = song
        XCTAssertTrue(player.hasRealtimeVisualizerFeed(unavailableSongID: nil))
        engine.usesCoreAudioDirectBackend = true
        XCTAssertTrue(player.lacksRealtimeVisualizerFeed(missingSongID: nil))
        XCTAssertFalse(player.hasRealtimeVisualizerFeed(unavailableSongID: nil))
        engine.usesCoreAudioDirectBackend = false
    }

    func testCoreAudioDirectBackendLiveHALRenderAndCompletion() async throws {
        guard ProcessInfo.processInfo.environment["PRIMUSE_TEST_EXCLUSIVE_OUTPUT"] == "1" else {
            throw XCTSkip("Live Core Audio HAL hardware validation is opt-in")
        }
        let manager = AudioOutputDeviceManager()
        guard let deviceID = manager.systemDefaultID,
              let device = manager.devices.first(where: { $0.id == deviceID }),
              !device.isAirPlay, !device.isBluetooth,
              let streamID = ExclusiveOutputDeviceController.firstOutputStreamID(deviceID: deviceID),
              let virtualASBD = ExclusiveOutputDeviceController.streamVirtualFormat(streamID: streamID) else {
            throw XCTSkip("A live wired Core Audio default output device is required")
        }
        let backend = try CoreAudioDirectOutputBackend(
            deviceID: deviceID,
            sampleRate: virtualASBD.mSampleRate,
            channelCount: virtualASBD.mChannelsPerFrame,
            isDSDCarrier: false,
            onNeedsRecovery: { _ in }
        )
        defer { backend.tearDown() }

        let format = try XCTUnwrap(AVAudioFormat(
            standardFormatWithSampleRate: backend.sampleRate,
            channels: backend.channelCount
        ))
        let frameCount = AVAudioFrameCount(max(1024, Int(backend.sampleRate * 0.05)))
        let silence = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        silence.frameLength = frameCount
        if let ch = silence.floatChannelData {
            for c in 0..<Int(format.channelCount) {
                memset(ch[c], 0, Int(frameCount) * MemoryLayout<Float>.stride)
            }
        }
        let completed = expectation(description: "Direct HAL fires .dataPlayedBack completion")
        backend.enqueue(buffer: silence, startFrame: 0, endFrame: Int64(frameCount)) { _ in
            completed.fulfill()
        }
        XCTAssertTrue(backend.play())
        await fulfillment(of: [completed], timeout: 2.0)
        let clock = try XCTUnwrap(backend.renderedClockSample())
        XCTAssertGreaterThanOrEqual(clock.sampleTime, Int64(frameCount))
        backend.pause()
        XCTAssertFalse(backend.isPlaying)
    }

    func testExclusiveIntegerModeBitDepthSwitchRebuildsDirectHAL() async throws {
        guard ProcessInfo.processInfo.environment["PRIMUSE_TEST_EXCLUSIVE_OUTPUT"] == "1" else {
            throw XCTSkip("Exclusive hardware validation is opt-in")
        }
        let manager = AudioOutputDeviceManager()
        let originalDefault = try XCTUnwrap(manager.systemDefaultID)
        let output = try XCTUnwrap(manager.devices.first { $0.id == originalDefault })
        guard !output.isAirPlay, !output.isBluetooth, hogOwner(originalDefault) == -1 else {
            throw XCTSkip("A free wired output is required")
        }
        let engine = makeEngine()
        defer {
            engine.stop()
            engine.releaseExclusiveOutput(restoringFormats: true)
            restoreSystemDefault(originalDefault)
        }
        engine.coreAudioDirectHALRequested = true
        engine.prepareExclusiveOutput(requested: true, graphMode: .highFidelity)
        XCTAssertEqual(hogOwner(originalDefault), getpid())

        await engine.matchExclusiveOutputBitDepth(24, preferNonMixable: true)
        try engine.configure(outputMode: .highFidelity, isDSDCarrier: false)
        XCTAssertTrue(engine.usesCoreAudioDirectBackend)
        let backend24 = try XCTUnwrap(engine.coreAudioDirectBackend)
        try Self.startSilence(engine)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(engine.isActuallyPlaying)
        XCTAssertGreaterThan(try XCTUnwrap(engine.currentTime), 0)

        await engine.matchExclusiveOutputBitDepth(16, preferNonMixable: true)
        try engine.configure(outputMode: .highFidelity, isDSDCarrier: false)
        XCTAssertTrue(engine.usesCoreAudioDirectBackend)
        let backend16 = try XCTUnwrap(engine.coreAudioDirectBackend)
        if backend24.hardwareFormat != backend16.hardwareFormat {
            XCTAssertFalse(backend24 === backend16, "Bit-depth change must rebuild CoreAudioDirectOutputBackend")
        }
        try Self.startSilence(engine)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(engine.isActuallyPlaying)
        XCTAssertGreaterThan(try XCTUnwrap(engine.currentTime), 0)
    }

    private func makePlayingDirectHALSetup(deviceID: AudioDeviceID, withOverrides: Bool) throws -> (AudioEngine, CoreAudioDirectOutputBackend) {
        let format96 = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 96_000, channels: 2))
        let hw = CoreAudioHardwareSampleFormat(
            encoding: .signedInt24Packed, channelCount: 2,
            isInterleaved: true, isBigEndian: false, isNonMixable: true, bytesPerFrame: 6
        )
        let engine = makeEngine()
        engine.coreAudioDirectHALRequested = true
        let backend = try CoreAudioDirectOutputBackend(offlineFormat: hw, sampleRate: 96_000, isDSDCarrier: false) { [weak engine] reason in
            MainActor.assumeIsolated { engine?.handleCoreAudioDirectRecovery(reason: reason) }
        }
        engine.coreAudioDirectBackend = backend
        engine.usesCoreAudioDirectBackend = true
        engine.nodeRegistry.attachDirectBackend(backend)
        engine.outputFormat = format96
        engine.isSetUp = true
        XCTAssertTrue(engine.play() && engine.isPlaying && backend.isPlaying && backend.isIOProcStarted && backend.hasActiveHardwarePropertyListeners)
        if withOverrides {
            engine.exclusiveOutputController.registerOverridesForTesting(
                deviceID: deviceID, nonMixable: true, originalSampleRate: 48_000, appliedSampleRate: 96_000
            )
        }
        return (engine, backend)
    }

    func testDisablingDirectHALOrReleasingExclusiveWhilePlayingStopsIOProcBeforeFormatRestore() throws {
        // 1) ⌘Q / releaseExclusiveOutput(restoringFormats: true), 2) exclusive toggle off, 3) Direct HAL toggle off
        let actions: [(AudioDeviceID, (AudioEngine) -> Void)] = [
            (310, { $0.releaseExclusiveOutput(restoringFormats: true) }),
            (311, { $0.exclusiveOutputRequested = true; $0.exclusiveOutputRequested = false }),
            (312, { $0.coreAudioDirectHALRequested = false }),
        ]
        for (deviceID, trigger) in actions {
            let (engine, backend) = try makePlayingDirectHALSetup(deviceID: deviceID, withOverrides: true)
            defer { engine.stop() }
            var activeAtRestore: [Bool]?
            engine.exclusiveOutputController.onRestorePhysicalFormatsForTesting = { _ in
                activeAtRestore = [
                    backend.isPlaying, backend.isIOProcStarted, backend.hasActiveHardwarePropertyListeners,
                    engine.usesCoreAudioDirectBackend, engine.isPlaying
                ]
            }
            trigger(engine)
            XCTAssertEqual(activeAtRestore, [false, false, false, false, false], "deviceID=\(deviceID)")
            XCTAssertTrue(engine.hardwareConfigurationRequiresGraphRebuild)
        }
        // 4) ⌘Q releaseExclusiveOutput(restoringFormats: true) while playing without overrides still stops IOProc
        let (engine, backend) = try makePlayingDirectHALSetup(deviceID: 313, withOverrides: false)
        defer { engine.stop() }
        engine.releaseExclusiveOutput(restoringFormats: true)
        XCTAssertFalse(backend.isPlaying || backend.isIOProcStarted || engine.usesCoreAudioDirectBackend || engine.isPlaying)
    }

    func testRestorePhysicalFormatsRetainsOverrideOnHardwareWriteFailureAndClearsOnSuccess() {
        let controller = ExclusiveOutputDeviceController()
        let (deviceID, streamID): (AudioDeviceID, AudioStreamID) = (401, 501)
        controller.registerOverridesForTesting(
            deviceID: deviceID, streamID: streamID,
            nonMixable: true, originalSampleRate: 48_000, appliedSampleRate: 96_000
        )
        var mixable = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 6, mFramesPerPacket: 1, mBytesPerFrame: 6,
            mChannelsPerFrame: 2, mBitsPerChannel: 24, mReserved: 0
        )
        var liveFormat = mixable
        liveFormat.mSampleRate = 96_000
        liveFormat.mFormatFlags |= kAudioFormatFlagIsNonMixable
        var (liveRate, shouldSucceed) = (96_000.0, false)
        controller.hardwareBridge = .init(
            deviceIsAlive: { $0 == deviceID },
            physicalFormat: { $0 == streamID ? liveFormat : nil },
            availablePhysicalFormats: { _ in [AudioStreamRangedDescription(mFormat: mixable, mSampleRateRange: AudioValueRange(mMinimum: 44_100, mMaximum: 192_000))] },
            setPhysicalFormat: { fmt, _ in guard shouldSucceed else { return OSStatus(kAudioDeviceUnsupportedFormatError) }; liveFormat = fmt; return noErr },
            nominalSampleRate: { _ in liveRate },
            setNominalSampleRate: { rate, _ in guard shouldSucceed else { return OSStatus(kAudioDeviceUnsupportedFormatError) }; liveRate = rate; return noErr }
        )
        XCTAssertFalse(controller.restorePhysicalFormats(restoringSampleRate: true))
        XCTAssertTrue(controller.hasNonMixableOverride && controller.hasFormatOverride && controller.hasSampleRateOverride)
        shouldSucceed = true
        XCTAssertTrue(controller.restorePhysicalFormats(restoringSampleRate: true))
        XCTAssertFalse(controller.hasNonMixableOverride || controller.hasFormatOverride || controller.hasSampleRateOverride)
    }

    func testSystemWillSleepTearsDownAndDetachesListenersWithoutSelfTriggeringAndRecoversOnWake() throws {
        let (engine, backend) = try makePlayingDirectHALSetup(deviceID: 402, withOverrides: true)
        defer { engine.stop() }
        var (notifications, restoreCalls) = (0, 0)
        let token = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { _ in notifications += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        engine.exclusiveOutputController.onRestorePhysicalFormatsForTesting = { _ in
            restoreCalls += 1
            XCTAssertFalse(backend.isPlaying || backend.isIOProcStarted || backend.hasActiveHardwarePropertyListeners || engine.isPlaying)
            backend.simulateHardwarePropertyEventForTesting(reason: "virtualFormatChanged")
            backend.simulateHardwarePropertyEventForTesting(reason: "nominalSampleRateChanged")
        }
        engine.handleCoreAudioDirectRecovery(reason: "systemWillSleep")
        XCTAssertEqual(restoreCalls, 1)
        XCTAssertEqual(notifications, 0)
        XCTAssertFalse(engine.isPlaying || engine.usesCoreAudioDirectBackend || engine.ownsConfigurationChange(from: nil))
        engine.handleCoreAudioDirectRecovery(reason: "virtualFormatChanged")
        XCTAssertEqual(notifications, 0)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(notifications, 1)
        XCTAssertTrue(engine.ownsConfigurationChange(from: nil) && engine.hardwareConfigurationRequiresGraphRebuild)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(notifications, 1)
    }

    private static func startSilence(_ engine: AudioEngine) throws {
        let format = try XCTUnwrap(engine.outputFormat)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format,
                                                    frameCapacity: AVAudioFrameCount(format.sampleRate * 4)))
        buffer.frameLength = buffer.frameCapacity
        for audioBuffer in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
            if let data = audioBuffer.mData { memset(data, 0, Int(audioBuffer.mDataByteSize)) }
        }
        engine.scheduleBuffer(buffer)
        XCTAssertTrue(engine.play())
    }

    private func hogOwner(_ deviceID: AudioDeviceID) -> pid_t? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyHogMode,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var owner: pid_t = -1
        var size = UInt32(MemoryLayout<pid_t>.size)
        return AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &owner) == noErr ? owner : nil
    }

    private func restoreSystemDefault(_ deviceID: AudioDeviceID?) {
        guard var id = deviceID, AudioOutputDeviceManager().systemDefaultID != id else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        XCTAssertEqual(AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address,
            0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &id
        ), noErr)
    }
}
