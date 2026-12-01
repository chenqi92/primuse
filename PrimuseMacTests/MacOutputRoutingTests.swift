import AVFoundation
import CoreAudio
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class MacOutputRoutingTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() async throws {
        suite = "mac-output-tests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        defaults = nil
    }

    private func makeEngine() -> AudioEngine {
        AudioEngine(volumeDefaults: defaults, outputDefaults: defaults)
    }

    func testDoPPlaybackRendersEveryCarrierWordUnchanged() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).dsf")
        let blockSize = 4096
        let blockCount = 5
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
        // Version, format ID, stereo layout, channels, DSD64 rate, MSB-first.
        for field: UInt32 in [1, 0, 2, 2, 2_822_400, 8] { appendLE(field) }
        appendLE(UInt64(bytesPerChannel * 8))
        appendLE(UInt32(blockSize))
        appendLE(UInt32(0))
        dsf.append(contentsOf: "data".utf8)
        appendLE(UInt64(12 + payloadSize))
        func payloadByte(_ index: Int, channel: Int) -> UInt8 {
            UInt8(truncatingIfNeeded: index * 17 + (index >> 8) + channel * 83)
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
        XCTAssertEqual(format.sampleRate, 176_400)
        XCTAssertEqual(format.channelCount, 2)
        let engine = AudioEngine(volumeDefaults: defaults, outputDefaults: defaults, connectDirectOutput: {
            graph, player, format in
            try graph.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1024)
            try AudioEngine.connect(player, to: graph.outputNode, format: format, in: graph)
        })
        defer { engine.stop() }
        XCTAssertTrue(try engine.prepareDSDCarrier(format))
        let stream = decoder.decode(from: file, outputFormat: format, dsdMode: .dop, onResolveSourceLength: nil)
        for try await buffer in stream { engine.scheduleBuffer(buffer) }
        XCTAssertTrue(engine.play())
        let graph = try XCTUnwrap(engine.engineForVisualizer)
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
        for start in stride(from: 0, to: bytesPerChannel / 2, by: 1024) {
            XCTAssertEqual(try graph.renderOffline(1024, to: output), .success)
            XCTAssertEqual(output.frameLength, 1024)
            let samples = try XCTUnwrap(output.floatChannelData)
            for channel in 0..<2 {
                for frame in 0..<1024 {
                    let index = start + frame
                    let marker = index.isMultiple(of: 2) ? 0x05 : 0xfa
                    let word = marker << 16 | Int(payloadByte(2 * index, channel: channel)) << 8
                        | Int(payloadByte(2 * index + 1, channel: channel))
                    let actual = Int(samples[channel][frame] * 8_388_608) & 0xffffff
                    guard actual == word else {
                        return XCTFail("Frame \(index), channel \(channel): expected \(word), got \(actual)")
                    }
                }
            }
        }
        XCTAssertFalse(engine.applicationGainIsAvailable)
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

        // 1) 24-bit 3-byte packed Integer Mode (flags=0x4c, bpf=6).
        let int24Fmt = CoreAudioHardwareSampleFormat(
            encoding: .signedInt24Packed, channelCount: 2,
            isInterleaved: true, isBigEndian: false, isNonMixable: true, bytesPerFrame: 6
        )
        let backend24 = try CoreAudioDirectOutputBackend(offlineFormat: int24Fmt, sampleRate: format.sampleRate, isDSDCarrier: true)
        defer { backend24.tearDown() }
        backend24.setVolume(0.2) // Must be ignored for DoP!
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

        // 2) 32-bit Integer Mode (top 24 bits hold DoP word, bottom 8 bits zero).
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
            wantsAirPlaySampleBuffer: false
        ))

        engine.coreAudioDirectHALRequested = true
        XCTAssertEqual(engine.activeMaximumPCMSampleRate, CoreAudioDirectOutputPolicy.maximumPCMSampleRate)
        XCTAssertEqual(engine.activeMaximumSampleRate, CoreAudioDirectOutputPolicy.maximumDoPSampleRate)
    }

    func testCoreAudioDirectBackendRefusesDoPOnFloatAndMixableFormats() {
        let floatMixable = CoreAudioHardwareSampleFormat(
            encoding: .float32, channelCount: 2, isInterleaved: true,
            isBigEndian: false, isNonMixable: false, bytesPerFrame: 8
        )
        let floatNonMixable = CoreAudioHardwareSampleFormat(
            encoding: .float32, channelCount: 2, isInterleaved: true,
            isBigEndian: false, isNonMixable: true, bytesPerFrame: 8
        )
        let int24Mixable = CoreAudioHardwareSampleFormat(
            encoding: .signedInt24Packed, channelCount: 2, isInterleaved: true,
            isBigEndian: false, isNonMixable: false, bytesPerFrame: 6
        )
        let int32Mixable = CoreAudioHardwareSampleFormat(
            encoding: .signedInt32, channelCount: 2, isInterleaved: true,
            isBigEndian: false, isNonMixable: false, bytesPerFrame: 8
        )
        let int16NonMixable = CoreAudioHardwareSampleFormat(
            encoding: .signedInt16, channelCount: 2, isInterleaved: true,
            isBigEndian: false, isNonMixable: true, bytesPerFrame: 4
        )
        for rejected in [floatMixable, floatNonMixable, int24Mixable, int32Mixable, int16NonMixable] {
            XCTAssertThrowsError(
                try CoreAudioDirectOutputBackend(offlineFormat: rejected, sampleRate: 176_400, isDSDCarrier: true)
            )
        }
    }

    func testCoreAudioDirectBackendFillsValidDoPIdleFramesOnPauseAndUnderrun() throws {
        let int24Fmt = CoreAudioHardwareSampleFormat(
            encoding: .signedInt24Packed, channelCount: 2,
            isInterleaved: true, isBigEndian: false, isNonMixable: true, bytesPerFrame: 6
        )
        let backend = try CoreAudioDirectOutputBackend(
            offlineFormat: int24Fmt,
            sampleRate: 176_400,
            isDSDCarrier: true
        )
        defer { backend.tearDown() }

        // 1) Paused render callback must emit alternating 0x056969 / 0xFA6969 idle words, never zeros.
        var pausedBytes = [UInt8](repeating: 0, count: 4 * 6)
        let pausedFrames: Int64 = pausedBytes.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return backend.renderOffline(into: &list, playing: false)
        }
        XCTAssertEqual(pausedFrames, 0)
        let expectedPaused: [Int] = [0x05_6969, 0xFA_6969, 0x05_6969, 0xFA_6969]
        for f in 0..<4 {
            for ch in 0..<2 {
                let off = f * 6 + ch * 3
                let word = Int(pausedBytes[off]) | (Int(pausedBytes[off + 1]) << 8) | (Int(pausedBytes[off + 2]) << 16)
                XCTAssertEqual(word, expectedPaused[f])
            }
        }

        // 2) Playing with 1 real DoP frame (0x05_1234) + 3 underrun frames continues 0xFA6969, 0x056969, 0xFA6969.
        let pcmFmt = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 176_400, channels: 2))
        let oneFrame = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: pcmFmt, frameCapacity: 1))
        oneFrame.frameLength = 1
        let sample = Float(Double(0x05_1234) / 8_388_608.0)
        oneFrame.floatChannelData![0][0] = sample
        oneFrame.floatChannelData![1][0] = sample
        backend.enqueue(buffer: oneFrame, startFrame: 0, endFrame: 1, completionHandler: nil)

        var underrunBytes = [UInt8](repeating: 0, count: 4 * 6)
        let rendered: Int64 = underrunBytes.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return backend.renderOffline(into: &list, playing: true)
        }
        XCTAssertEqual(rendered, 1)
        let expectedUnderrun: [Int] = [0x05_1234, 0xFA_6969, 0x05_6969, 0xFA_6969]
        for f in 0..<4 {
            for ch in 0..<2 {
                let off = f * 6 + ch * 3
                let word = Int(underrunBytes[off]) | (Int(underrunBytes[off + 1]) << 8) | (Int(underrunBytes[off + 2]) << 16)
                XCTAssertEqual(word, expectedUnderrun[f])
            }
        }
    }

    func testCoreAudioDirectBackendStartFailureFallsBackToAVAudioEngineAndReportsReason() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let engine = AudioEngine(volumeDefaults: defaults, outputDefaults: defaults, connectDirectOutput: {
            graph, source, fmt in
            try graph.enableManualRenderingMode(.offline, format: fmt, maximumFrameCount: 256)
            try AudioEngine.connect(source, to: graph.outputNode, format: fmt, in: graph)
        })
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
        engine.coreAudioDirectBackend = failingBackend
        engine.usesCoreAudioDirectBackend = true
        engine.outputFormat = format
        engine.isSetUp = true
        var fallbackReasons: [String] = []
        engine.onCoreAudioDirectFallback = { fallbackReasons.append($0) }

        XCTAssertTrue(engine.isDirectHALActive)
        XCTAssertFalse(engine.play())
        XCTAssertFalse(engine.usesCoreAudioDirectBackend)
        XCTAssertFalse(engine.isDirectHALActive)
        XCTAssertTrue(engine.coreAudioDirectSessionSuppressed)
        XCTAssertEqual(fallbackReasons.count, 1)
        XCTAssertEqual(
            engine.coreAudioDirectFallbackReason,
            String(localized: "coreaudio_direct_hal_fallback_runtime")
        )
        XCTAssertEqual(
            engine.coreAudioDirectHALHint(outputMode: .highFidelity, enabled: true),
            String(localized: "coreaudio_direct_hal_fallback_runtime")
        )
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

    func testDisconnectedDoPPlayerRejectsCarrierAndAllowsPCMPlayback() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 176_400, channels: 2))
        var firstConnection = true
        let engine = AudioEngine(volumeDefaults: defaults, outputDefaults: defaults, connectDirectOutput: { graph, player, format in
            try graph.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 256)
            if firstConnection {
                // The engine runs, but the carrier's player has no output connection.
                firstConnection = false
                let otherPlayer = AVAudioPlayerNode()
                graph.attach(otherPlayer)
                try AudioEngine.connect(otherPlayer, to: graph.outputNode, format: format, in: graph)
            } else {
                try AudioEngine.connect(player, to: graph.outputNode, format: format, in: graph)
            }
        })
        defer { engine.stop() }
        XCTAssertFalse(try engine.prepareDSDCarrier(format))
        XCTAssertFalse(engine.usesDSDCarrier)
        try engine.configure(outputMode: .highFidelity, directSourceFormat: format)
        try engine.start()
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256))
        pcm.frameLength = pcm.frameCapacity
        engine.scheduleBuffer(pcm)
        XCTAssertTrue(engine.play())
    }

    private func devices() throws -> [AudioOutputDeviceManager.Device] {
        let devices = AudioOutputDeviceManager().devices
        guard !devices.isEmpty else { throw XCTSkip("No Core Audio output is connected") }
        return devices
    }

    func testPrivateAggregateCannotBeSelectedOrRestored() throws {
        let output = try XCTUnwrap(try devices().first)
        let outputUID = try XCTUnwrap(AudioOutputDeviceManager.deviceUID(for: output.id))
        let uid = "primuse-private-output-test-\(UUID().uuidString)"
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Primuse private output test",
            kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceIsPrivateKey: 1
        ]
        var aggregateID = AudioDeviceID(kAudioObjectUnknown)
        let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID)
        XCTAssertEqual(status, noErr)
        guard status == noErr else { return }
        defer { XCTAssertEqual(AudioHardwareDestroyAggregateDevice(aggregateID), noErr) }
        XCTAssertFalse(AudioOutputDeviceManager().devices.contains { $0.id == aggregateID })
        XCTAssertNil(AudioOutputDeviceManager.deviceID(forUID: uid))
        let engine = makeEngine()
        defer { engine.stop() }
        XCTAssertThrowsError(try engine.setOutputDevice(deviceID: aggregateID))
        XCTAssertTrue(engine.followsSystemOutput)
    }

    func testEveryConnectedOutputRestoresBeforePlaybackAndAcrossGraphRebuilds() async throws {
        let initialDefault = AudioOutputDeviceManager().systemDefaultID
        for device in try devices() {
            let previous = try autoreleasepool {
                let engine = makeEngine()
                defer { engine.stop() }
                try engine.setOutputDevice(deviceID: device.id)
                let uid = try XCTUnwrap(AudioOutputDeviceManager.deviceUID(for: device.id))
                XCTAssertEqual(defaults.string(forKey: "primuse_output_device_uid"), uid)
                return RetiringGraph(engine.engineForVisualizer)
            }
            try await waitForGraphRelease(previous)
            try autoreleasepool {
                let restored = makeEngine()
                defer { restored.stop() }
                XCTAssertNil(restored.outputFormat)
                XCTAssertFalse(restored.followsSystemOutput)
                XCTAssertEqual(restored.selectedOutputDeviceID, device.id)
                XCTAssertEqual(restored.effectiveOutputDeviceID, device.id)
                restored.setVolume(0.23)
                for mode in [AudioOutputMode.effects, .highFidelity, .effects] {
                    print("Restore graph: \(device.name), mode=\(mode)")
                    try restored.configure(outputMode: mode)
                    XCTAssertEqual(restored.currentOutputDeviceID, device.id, device.name)
                    restored.markHardwareConfigurationChanged()
                    try restored.configure(outputMode: mode)
                    XCTAssertEqual(restored.currentOutputDeviceID, device.id, device.name)
                    XCTAssertEqual(restored.userVolume, 0.23, accuracy: 0.0001)
                }
            }
        }
        XCTAssertEqual(AudioOutputDeviceManager().systemDefaultID, initialDefault)
    }

    func testSwitchingOutputsDoesNotRebuildOnThePreviousDevice() async throws {
        let outputs = try devices()
        guard outputs.count >= 2 else { throw XCTSkip("Two outputs required for switching") }
        let engine = makeEngine()
        defer { engine.stop() }
        for mode in [AudioOutputMode.effects, .highFidelity] {
            for device in outputs + outputs.reversed() {
                try engine.setOutputDevice(deviceID: device.id)
                try engine.configure(outputMode: mode)
                try Self.startSilence(engine)
                try await Task.sleep(for: .milliseconds(150))
                XCTAssertEqual(engine.selectedOutputDeviceID, device.id)
                XCTAssertEqual(engine.currentOutputDeviceID, device.id, device.name)
                XCTAssertTrue(engine.isActuallyPlaying, device.name)
                engine.setVolume(0.31, persist: false)
                XCTAssertTrue(engine.applicationGainIsAvailable, device.name)
                XCTAssertEqual(engine.volume, 0.31, accuracy: 0.0001)
                if mode == .effects {
                    XCTAssertEqual(try XCTUnwrap(engine.effectsMainMixer).outputVolume, 0.31, accuracy: 0.0001)
                } else {
                    XCTAssertEqual(try readGain(engine), 0.31, accuracy: 0.0001)
                }
                print("Output switch: \(device.name), mode=\(mode), actual=\(String(describing: engine.currentOutputDeviceID))")
            }
        }
    }

    func testUnavailableDeviceFallsBackWithoutOverwritingSavedUID() throws {
        defaults.set(false, forKey: "primuse_output_follows_system")
        defaults.set("disconnected-\(UUID().uuidString)", forKey: "primuse_output_device_uid")
        let engine = makeEngine()
        defer { engine.stop() }
        let saved = engine.selectedOutputDeviceUID
        XCTAssertFalse(engine.followsSystemOutput)
        XCTAssertNil(engine.selectedOutputDeviceID)
        let system = try XCTUnwrap(AudioOutputDeviceManager().systemDefaultID)
        XCTAssertEqual(engine.effectiveOutputDeviceID, system)
        try engine.configure(outputMode: .effects)
        XCTAssertEqual(engine.currentOutputDeviceID, system)
        XCTAssertEqual(engine.selectedOutputDeviceUID, saved)
        XCTAssertEqual(makeEngine().selectedOutputDeviceUID, saved)
    }

    func testConfigurationRecoverySettlesOnEveryPinnedOutput() async throws {
        let engine = makeEngine()
        defer { engine.stop() }
        let recovery = ConfigurationRecoveryObservation()
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil
        ) { [weak engine] notification in
            let graph = AudioEngineGraphRegistry.shared.token(forNotificationObject: notification.object)
            Task { @MainActor in
                guard let engine, recovery.isActive,
                      engine.ownsConfigurationChange(from: graph) else { return }
                recovery.count += 1
                guard recovery.count <= 4 else { return }
                engine.stopPlayback()
                engine.markHardwareConfigurationChanged()
                do {
                    try engine.configure(outputMode: recovery.mode)
                    try Self.startSilence(engine)
                } catch {
                    XCTFail("Configuration recovery failed: \(error)")
                }
            }
        }
        defer {
            recovery.isActive = false
            NotificationCenter.default.removeObserver(observer)
        }
        for mode in [AudioOutputMode.effects, .highFidelity] {
            recovery.mode = mode
            for device in try devices() {
                recovery.count = 0
                try engine.setOutputDevice(deviceID: device.id)
                try engine.configure(outputMode: mode)
                try Self.startSilence(engine)
                let configuredGraph = try XCTUnwrap(engine.engineForVisualizer)
                NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange,
                                                object: configuredGraph)
                try await Task.sleep(for: .seconds(2))
                let settledCount = recovery.count
                try await Task.sleep(for: .milliseconds(500))
                XCTAssertEqual(recovery.count, settledCount, "Configuration notifications must settle")
                XCTAssertLessThanOrEqual(recovery.count, 4, "Recovery loop on \(device.name), \(mode)")
                XCTAssertTrue(engine.engineForVisualizer === configuredGraph,
                              "An unchanged hardware format should keep the configured graph")
                XCTAssertTrue(engine.isActuallyPlaying, device.name)
                XCTAssertEqual(engine.currentOutputDeviceID, device.id)
                print("Configuration recovery settled: \(device.name), mode=\(mode), notifications=\(recovery.count)")
            }
        }
    }

    @MainActor
    private final class ConfigurationRecoveryObservation {
        var count = 0
        var isActive = true
        var mode = AudioOutputMode.effects
    }

    func testOutputChangeRequestsRecoveryOnTheNewGraphEvenWhenPaused() async throws {
        let outputs = try devices()
        guard outputs.count >= 2 else { throw XCTSkip("Two outputs required for switching") }
        let engine = makeEngine()
        defer { engine.stop() }
        try engine.setOutputDevice(deviceID: outputs[0].id)
        try engine.configure(outputMode: .highFidelity)
        try Self.startSilence(engine)
        let previousGraph = try XCTUnwrap(engine.engineForVisualizer)
        let previousID = ObjectIdentifier(previousGraph)
        let recovery = expectation(forNotification: .AVAudioEngineConfigurationChange,
                                   object: nil) { notification in
            guard let graph = notification.object as? AVAudioEngine else { return false }
            return ObjectIdentifier(graph) != previousID
        }

        try engine.setOutputDevice(deviceID: outputs[1].id)

        XCTAssertFalse(previousGraph.isRunning)
        XCTAssertEqual(engine.currentOutputDeviceID, outputs[1].id)
        XCTAssertEqual(engine.selectedOutputDeviceID, outputs[1].id)
        await fulfillment(of: [recovery], timeout: 2)
        try engine.configure(outputMode: .highFidelity)
        try Self.startSilence(engine)
        XCTAssertTrue(engine.isActuallyPlaying)
        XCTAssertEqual(engine.currentOutputDeviceID, outputs[1].id)

        engine.stopPlayback()
        let pausedGraphID = ObjectIdentifier(try XCTUnwrap(engine.engineForVisualizer))
        let pausedRecovery = expectation(forNotification: .AVAudioEngineConfigurationChange,
                                         object: nil) { notification in
            guard let graph = notification.object as? AVAudioEngine else { return false }
            return ObjectIdentifier(graph) != pausedGraphID
        }
        try engine.setOutputDevice(deviceID: outputs[0].id)
        XCTAssertFalse(engine.isActuallyPlaying)
        XCTAssertEqual(engine.currentOutputDeviceID, outputs[0].id)
        await fulfillment(of: [pausedRecovery], timeout: 2)
    }

    func testDeviceRefreshRestoresPinnedRouteAfterHALFallback() throws {
        let outputs = try devices()
        guard outputs.count >= 2 else { throw XCTSkip("Two outputs required for fallback") }
        let engine = makeEngine()
        defer { engine.stop() }
        try engine.setOutputDevice(deviceID: outputs[0].id)
        try engine.configure(outputMode: .highFidelity)
        let savedUID = engine.selectedOutputDeviceUID
        let unit = try XCTUnwrap(engine.engineForVisualizer?.outputNode.audioUnit)
        var fallbackID = outputs[1].id
        XCTAssertEqual(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global, 0, &fallbackID, UInt32(MemoryLayout<AudioDeviceID>.size)), noErr)
        XCTAssertEqual(engine.currentOutputDeviceID, fallbackID)

        engine.refreshOutputRouting()
        try engine.configure(outputMode: .highFidelity)

        XCTAssertEqual(engine.currentOutputDeviceID, outputs[0].id)
        XCTAssertEqual(engine.selectedOutputDeviceUID, savedUID)
        XCTAssertEqual(makeEngine().selectedOutputDeviceID, outputs[0].id)
    }

    func testFailedSelectionKeepsTheExistingPreference() throws {
        let device = try XCTUnwrap(try devices().first)
        let engine = makeEngine()
        defer { engine.stop() }
        try engine.setOutputDevice(deviceID: device.id)
        XCTAssertThrowsError(try engine.setOutputDevice(deviceID: AudioDeviceID.max))
        XCTAssertFalse(engine.followsSystemOutput)
        XCTAssertEqual(engine.selectedOutputDeviceID, device.id)
        XCTAssertEqual(makeEngine().selectedOutputDeviceID, device.id)
    }

    func testFollowSystemClearsPinnedSelectionAndSurvivesRestart() async throws {
        let device = try XCTUnwrap(try devices().first)
        let previous = try autoreleasepool {
            let engine = makeEngine()
            defer { engine.stop() }
            try engine.setOutputDevice(deviceID: device.id)
            try engine.followSystemOutput()
            XCTAssertTrue(engine.followsSystemOutput)
            XCTAssertNil(engine.selectedOutputDeviceID)
            XCTAssertNil(defaults.string(forKey: "primuse_output_device_uid"))
            return RetiringGraph(engine.engineForVisualizer)
        }
        try await waitForGraphRelease(previous)
        let restored = makeEngine()
        defer { restored.stop() }
        XCTAssertTrue(restored.followsSystemOutput)
        try restored.configure(outputMode: .highFidelity)
        XCTAssertEqual(restored.currentOutputDeviceID, AudioOutputDeviceManager().systemDefaultID)
    }

    func testLegacyFlagWithoutDeviceDoesNotPretendADeviceWasRestored() {
        defaults.set(false, forKey: "primuse_output_follows_system")
        let engine = makeEngine()
        XCTAssertTrue(engine.followsSystemOutput)
        XCTAssertNil(engine.selectedOutputDeviceID)
    }

    func testExclusiveColdStartFollowingSystemOutput() async throws {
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
        XCTAssertNil(engine.engineForVisualizer)
        XCTAssertTrue(engine.followsSystemOutput)
        engine.prepareExclusiveOutput(requested: true, graphMode: .highFidelity)
        XCTAssertEqual(hogOwner(originalDefault), getpid())
        if manager.devices.count == 1 {
            let deadline = ContinuousClock.now.advanced(by: .seconds(1))
            manager.refresh()
            while manager.systemDefaultID != nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
                manager.refresh()
            }
            XCTAssertNil(manager.systemDefaultID)
        }
        try engine.configure(outputMode: .highFidelity)
        try Self.startSilence(engine)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(engine.isActuallyPlaying)
        XCTAssertEqual(engine.currentOutputDeviceID, originalDefault)
        XCTAssertGreaterThan(try XCTUnwrap(engine.currentTime), 0)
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

        await engine.matchExclusiveOutputBitDepth(24)
        try engine.configure(outputMode: .highFidelity)
        XCTAssertTrue(engine.usesCoreAudioDirectBackend)
        let backend24 = try XCTUnwrap(engine.coreAudioDirectBackend)
        try Self.startSilence(engine)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(engine.isActuallyPlaying)
        XCTAssertGreaterThan(try XCTUnwrap(engine.currentTime), 0)

        await engine.matchExclusiveOutputBitDepth(16)
        try engine.configure(outputMode: .highFidelity)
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

    func testExclusivePlaybackSwitchRestartAndIdleReleaseOnConnectedOutputs() async throws {
        guard ProcessInfo.processInfo.environment["PRIMUSE_TEST_EXCLUSIVE_OUTPUT"] == "1" else {
            throw XCTSkip("Exclusive hardware validation is opt-in")
        }
        let originalDefault = AudioOutputDeviceManager().systemDefaultID
        defer { restoreSystemDefault(originalDefault) }
        let outputs = try devices().filter { !$0.isAirPlay && !$0.isBluetooth }
        var engine = makeEngine()
        defer {
            engine.stop()
            engine.releaseExclusiveOutput(restoringFormats: true)
        }
        var exclusiveCount = 0
        for device in outputs + outputs.reversed() {
            try engine.setOutputDevice(deviceID: device.id)
            engine.prepareExclusiveOutput(requested: true, graphMode: .highFidelity)
            try engine.configure(outputMode: .highFidelity)
            try Self.startSilence(engine)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(engine.currentOutputDeviceID, device.id, device.name)
            XCTAssertEqual(engine.effectiveOutputDeviceID, device.id, device.name)
            XCTAssertTrue(engine.isActuallyPlaying, device.name)
            if case .exclusive = engine.exclusiveOutputStatus {
                exclusiveCount += 1
                XCTAssertEqual(hogOwner(device.id), getpid())
            }
            for gain: Float in [0.21, 0.68, 0] {
                engine.setVolume(gain)
                XCTAssertTrue(engine.applicationGainIsAvailable, device.name)
                XCTAssertEqual(try readGain(engine), gain, accuracy: 0.0001, device.name)
            }
            engine.stop()
            engine.releaseExclusiveOutput(restoringFormats: true)
            XCTAssertNotEqual(hogOwner(device.id), getpid())

            // A relaunch has no surviving output unit from the old process.
            let previous = RetiringGraph(engine.engineForVisualizer)
            autoreleasepool { engine = makeEngine() }
            try await waitForGraphRelease(previous)
            XCTAssertEqual(engine.selectedOutputDeviceID, device.id)
            print("Exclusive restore: \(device.name)")
            engine.prepareExclusiveOutput(requested: true, graphMode: .highFidelity)
            try engine.configure(outputMode: .highFidelity)
            try Self.startSilence(engine)
            XCTAssertEqual(engine.currentOutputDeviceID, device.id)
            engine.stopPlayback()
            // The release task and test continuation share the main actor with
            // the host app's startup work; wait for completion within a bound.
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while engine.exclusiveOutputStatus != .inactive, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertNotEqual(hogOwner(device.id), getpid())
            XCTAssertEqual(engine.exclusiveOutputStatus, .inactive)
        }
        for device in outputs + outputs.reversed() {
            try engine.setOutputDevice(deviceID: device.id)
            engine.prepareExclusiveOutput(requested: true, graphMode: .highFidelity)
            try engine.configure(outputMode: .highFidelity)
            try Self.startSilence(engine)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertTrue(engine.isActuallyPlaying, device.name)
            XCTAssertEqual(engine.currentOutputDeviceID, device.id, device.name)
            XCTAssertEqual(engine.selectedOutputDeviceID, device.id)
            print("Exclusive live switch: \(device.name), actual=\(String(describing: engine.currentOutputDeviceID)), owner=\(String(describing: hogOwner(device.id)))")
        }
        engine.stop()
        engine.releaseExclusiveOutput(restoringFormats: true)
        defaults.set(false, forKey: "primuse_output_follows_system")
        defaults.set("disconnected-\(UUID().uuidString)", forKey: "primuse_output_device_uid")
        let previous = RetiringGraph(engine.engineForVisualizer)
        autoreleasepool { engine = makeEngine() }
        try await waitForGraphRelease(previous)
        let fallback = engine
        defer {
            fallback.stop()
            fallback.releaseExclusiveOutput(restoringFormats: true)
        }
        let fallbackDevice = try XCTUnwrap(fallback.effectiveOutputDeviceID)
        let savedUID = fallback.selectedOutputDeviceUID
        fallback.prepareExclusiveOutput(requested: true, graphMode: .highFidelity)
        for _ in 0..<2 {
            fallback.markHardwareConfigurationChanged()
            try fallback.configure(outputMode: .highFidelity)
            XCTAssertEqual(fallback.currentOutputDeviceID, fallbackDevice)
            try Self.startSilence(fallback)
            XCTAssertEqual(fallback.currentOutputDeviceID, fallbackDevice)
            XCTAssertEqual(fallback.selectedOutputDeviceUID, savedUID)
        }
        XCTAssertGreaterThan(exclusiveCount, 0, "At least one real device must accept hog mode")
    }

    private final class RetiringGraph {
        weak var engine: AVAudioEngine?
        init(_ engine: AVAudioEngine?) { self.engine = engine }
    }

    private func waitForGraphRelease(_ previous: RetiringGraph,
                                     file: StaticString = #filePath, line: UInt = #line) async throws {
        // 配置通知会暂时持有发送者；重启模拟必须等它们处理完、旧输出单元释放。
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while previous.engine != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        _ = try XCTUnwrap(previous.engine == nil ? true : nil,
                         "The previous output graph must be released before simulating a relaunch",
                         file: file, line: line)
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

    private func readGain(_ engine: AudioEngine) throws -> Float {
        if engine.usesCoreAudioDirectBackend {
            return try XCTUnwrap(engine.coreAudioDirectBackend?.currentVolume)
        }
        let unit = try XCTUnwrap(engine.engineForVisualizer?.outputNode.audioUnit)
        var gain: Float = -1
        XCTAssertEqual(AudioUnitGetParameter(unit, 14, kAudioUnitScope_Global, 0, &gain), noErr)
        return gain
    }

    private func hogOwner(_ deviceID: AudioDeviceID) -> pid_t? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyHogMode,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var owner: pid_t = -1
        var size = UInt32(MemoryLayout<pid_t>.size)
        return AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &owner) == noErr ? owner : nil
    }

    private func restoreSystemDefault(_ deviceID: AudioDeviceID?) {
        guard var id = deviceID, AudioOutputDeviceManager().systemDefaultID != id else { return }
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        XCTAssertEqual(AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
            0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &id), noErr)
    }
}

@MainActor
final class MacMaterialPreferenceTests: XCTestCase {
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "mac-material-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    func testDisabledAutomaticDetectionSurvivesReopeningAndRelaunch() throws {
        try withDefaults { defaults in
            let preferences = MacUIPreferences(defaults: defaults, operatingSystemMajorVersion: 26)
            XCTAssertTrue(preferences.autoDetectMaterial)
            preferences.autoDetectMaterial = false
            for _ in 0..<3 {
                let reopened = MacUIPreferences(defaults: defaults, operatingSystemMajorVersion: 15)
                XCTAssertFalse(reopened.autoDetectMaterial)
                XCTAssertEqual(reopened.appearance, .glass)
            }
        }
    }

    func testAutomaticMaterialUsesTheCurrentOSAtLaunch() throws {
        try withDefaults { defaults in
            let old = MacUIPreferences(defaults: defaults, operatingSystemMajorVersion: 15)
            XCTAssertEqual(old.appearance, .classic)
            old.autoDetectMaterial = true
            let upgraded = MacUIPreferences(defaults: defaults, operatingSystemMajorVersion: 26)
            XCTAssertTrue(upgraded.autoDetectMaterial)
            XCTAssertEqual(upgraded.appearance, .glass)
        }
    }

    func testManualChoiceTurnsOffDetectionAndSurvivesOSUpgrade() throws {
        try withDefaults { defaults in
            let preferences = MacUIPreferences(defaults: defaults, operatingSystemMajorVersion: 26)
            preferences.selectAppearance(.classic)
            let reopened = MacUIPreferences(defaults: defaults, operatingSystemMajorVersion: 27)
            XCTAssertFalse(reopened.autoDetectMaterial)
            XCTAssertEqual(reopened.appearance, .classic)
            reopened.autoDetectMaterial = true
            XCTAssertEqual(reopened.appearance, .glass)
            XCTAssertTrue(MacUIPreferences(defaults: defaults).autoDetectMaterial)
        }
    }

    func testLegacyManualMaterialIsPreserved() throws {
        try withDefaults { defaults in
            defaults.set("classic", forKey: "pm.mac.appearance")
            let preferences = MacUIPreferences(defaults: defaults, operatingSystemMajorVersion: 26)
            XCTAssertFalse(preferences.autoDetectMaterial)
            XCTAssertEqual(preferences.appearance, .classic)
        }
    }
}
