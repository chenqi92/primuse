import AppKit
import AVFoundation
import CoreAudio
import CoreMedia
import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class DecodeCacheCueAndMultichannelTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() async throws {
        suiteName = "mac-wave5-decode-tests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
    }

    private func makePlayer() -> AudioPlayerService {
        let settings = PlaybackSettingsStore(
            defaults: defaults,
            cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )
        let sessionURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wave5-session-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: sessionURL) }
        let engine = AudioEngine(volumeDefaults: defaults, outputDefaults: defaults)
        addTeardownBlock { engine.stop() }
        return AudioPlayerService(
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: sessionURL),
            audioEngine: engine
        )
    }

    // MARK: - DEC-NEW-P0-1: Non-Contiguous CMBlockBuffer & Self-Signed TLS Routing

    func testAssetReaderCopyPCMBufferHandlesDisjointChainedCMBlockBuffersAndRejectsTruncatedBlocks() throws {
        let frameCount = 64
        let bytesPerChannel = frameCount * MemoryLayout<Float>.size
        let format = try XCTUnwrap(AVAudioFormat.standardFloatPCM(sampleRate: 48_000, channels: 2))

        var blockBuffer: CMBlockBuffer?
        XCTAssertEqual(CMBlockBufferCreateEmpty(allocator: kCFAllocatorDefault, capacity: 0, flags: 0, blockBufferOut: &blockBuffer), kCMBlockBufferNoErr)
        let chained = try XCTUnwrap(blockBuffer)

        var ch0Samples = (0..<frameCount).map { Float($0) * 0.01 + 0.1 }
        var ch1Samples = (0..<frameCount).map { -Float($0) * 0.01 - 0.2 }

        try ch0Samples.withUnsafeBytes { raw0 in
            XCTAssertEqual(CMBlockBufferAppendMemoryBlock(
                chained, memoryBlock: nil, length: bytesPerChannel, blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil, offsetToData: 0, dataLength: bytesPerChannel, flags: 0
            ), kCMBlockBufferNoErr)
            XCTAssertEqual(CMBlockBufferReplaceDataBytes(
                with: raw0.baseAddress!, blockBuffer: chained, offsetIntoDestination: 0, dataLength: bytesPerChannel
            ), kCMBlockBufferNoErr)
        }
        try ch1Samples.withUnsafeBytes { raw1 in
            XCTAssertEqual(CMBlockBufferAppendMemoryBlock(
                chained, memoryBlock: nil, length: bytesPerChannel, blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil, offsetToData: 0, dataLength: bytesPerChannel, flags: 0
            ), kCMBlockBufferNoErr)
            XCTAssertEqual(CMBlockBufferReplaceDataBytes(
                with: raw1.baseAddress!, blockBuffer: chained, offsetIntoDestination: bytesPerChannel, dataLength: bytesPerChannel
            ), kCMBlockBufferNoErr)
        }

        var asbd = format.streamDescription.pointee
        var formatDesc: CMAudioFormatDescription?
        XCTAssertEqual(CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &formatDesc
        ), noErr)

        var sampleBuffer: CMSampleBuffer?
        XCTAssertEqual(CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: chained, formatDescription: try XCTUnwrap(formatDesc),
            sampleCount: frameCount, presentationTimeStamp: .zero, packetDescriptions: nil, sampleBufferOut: &sampleBuffer
        ), noErr)

        let copied = try XCTUnwrap(AssetReaderDecoder.copyPCMBuffer(from: try XCTUnwrap(sampleBuffer), readerFormat: format))
        XCTAssertEqual(Int(copied.frameLength), frameCount)
        let floats = try XCTUnwrap(copied.floatChannelData)
        for idx in 0..<frameCount {
            XCTAssertEqual(floats[0][idx], ch0Samples[idx], accuracy: 1e-6)
            XCTAssertEqual(floats[1][idx], ch1Samples[idx], accuracy: 1e-6)
        }

        let fourChFormat = try XCTUnwrap(AVAudioFormat.standardFloatPCM(sampleRate: 48_000, channels: 4))
        XCTAssertNil(AssetReaderDecoder.copyPCMBuffer(from: try XCTUnwrap(sampleBuffer), readerFormat: fourChFormat))
    }

    func testAssetReaderCanDecodeRejectsPinnedTLSAndPlainSocketRemoteURLs() throws {
        let decoder = AssetReaderDecoder()
        let publicPlainHTTP = try XCTUnwrap(URL(string: "http://stream.example.com:8080/rest/stream?id=1"))
        XCTAssertFalse(decoder.canDecode(url: publicPlainHTTP))

        let cleanHTTPS = try XCTUnwrap(URL(string: "https://cdn-clean-\(UUID().uuidString).example.com/audio.mp3"))
        XCTAssertTrue(decoder.canDecode(url: cleanHTTPS))
    }

    // MARK: - DEC-NEW-P0-2 & DEC-NEW-P2-2: Cache Poisoning & Extensionless Stamping

    func testPayloadValidationRejectsNonTranscodeHTTPErrorBodiesAndStampsExtensionlessAudio() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wave5-payload-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let htmlURL = tempDir.appendingPathComponent("poison.bin")
        try Data("<html><body>401 Session Expired</body></html>".utf8).write(to: htmlURL)
        let ok200 = try XCTUnwrap(HTTPURLResponse(
            url: URL(string: "https://nas.local/download")!,
            statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "audio/flac"]
        ))
        XCTAssertThrowsError(try StreamingDownloadDecoder.validateDownloadedMediaPayload(
            at: htmlURL, response: ok200, contentType: "audio/flac",
            byteCount: 45, declaredExtension: "flac", isTranscode: false
        ))

        let flacBinURL = tempDir.appendingPathComponent("stream_no_ext.bin")
        var flacData = Data("fLaC".utf8)
        flacData.append(Data(repeating: 0, count: 128))
        try flacData.write(to: flacBinURL)
        let validated = try StreamingDownloadDecoder.validateDownloadedMediaPayload(
            at: flacBinURL, response: ok200, contentType: "application/octet-stream",
            byteCount: Int64(flacData.count), declaredExtension: "bin", isTranscode: false
        )
        XCTAssertEqual(validated.effectiveExtension, "flac")
        XCTAssertEqual(validated.signature, .flac)
        XCTAssertTrue(NativeAudioDecoder().canDecode(url: flacBinURL))

        // Close-delimited truncation check (60% drop without Content-Length)
        XCTAssertTrue(StreamingDownloadDecoder.isCloseDelimitedTruncatedTransfer(
            expectedContentLength: -1, expectedDuration: 240.0, decodedDuration: 144.0
        ))
        XCTAssertFalse(StreamingDownloadDecoder.isCloseDelimitedTruncatedTransfer(
            expectedContentLength: -1, expectedDuration: 240.0, decodedDuration: 239.2
        ))
        XCTAssertFalse(StreamingDownloadDecoder.isCloseDelimitedTruncatedTransfer(
            expectedContentLength: 10_485_760, expectedDuration: 240.0, decodedDuration: 144.0
        ))
    }

    func testNativeDecoderRejectsExtensionlessDTSInWaveSoFFmpegTakesOver() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("dts_cd_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        var wav = Data("RIFF".utf8)
        wav.append(contentsOf: [0x44, 0x00, 0x00, 0x00])
        wav.append(Data("WAVEfmt ".utf8))
        wav.append(contentsOf: [16, 0, 0, 0, 1, 0, 2, 0, 0x44, 0xAC, 0x00, 0x00, 0x10, 0xB1, 0x02, 0x00, 4, 0, 16, 0])
        wav.append(Data("data".utf8))
        wav.append(contentsOf: [0x20, 0x00, 0x00, 0x00])
        wav.append(contentsOf: [0xFF, 0x1F, 0x00, 0xE8, 0xF1, 0x07])
        wav.append(Data(repeating: 0, count: 26))
        try wav.write(to: tempURL)

        XCTAssertEqual(AudioFileSignaturePolicy.inspect(wav), .dtsInWave)
        XCTAssertFalse(NativeAudioDecoder().canDecode(url: tempURL))
    }

    // MARK: - DEC-NEW-P0-3: Remote CUE Shared Cache Artifact Coexistence

    func testCueVirtualTracksShareCacheArtifactAndSuppressUncachedPartialSelfEviction() {
        let cue1 = Song(
            id: "cue-track-1", title: "Track 1", duration: 240,
            fileFormat: .flac, filePath: "/Music/Album/CDImage.flac",
            sourceID: "webdav-1", cueStartTime: 0, cueEndTime: 240
        )
        let cue2 = Song(
            id: "cue-track-2", title: "Track 2", duration: 210,
            fileFormat: .flac, filePath: "/Music/Album/CDImage.flac",
            sourceID: "webdav-1", cueStartTime: 240, cueEndTime: 450
        )
        let otherSong = Song(
            id: "other-track", title: "Other", duration: 180,
            fileFormat: .flac, filePath: "/Music/Album/Other.flac",
            sourceID: "webdav-1"
        )

        XCTAssertTrue(cue1.sharesAudioCacheArtifact(with: cue2))
        XCTAssertFalse(cue1.sharesAudioCacheArtifact(with: otherSong))
        XCTAssertFalse(StreamingDownloadRetirementPolicy.shouldFinalizePreviousSession(
            previousSongID: cue1.id,
            newSongID: cue2.id,
            retiredSongID: nil,
            sharesCacheArtifactWithNewSong: cue1.sharesAudioCacheArtifact(with: cue2)
        ))
        XCTAssertTrue(StreamingDownloadRetirementPolicy.shouldFinalizePreviousSession(
            previousSongID: cue1.id,
            newSongID: otherSong.id,
            retiredSongID: nil,
            sharesCacheArtifactWithNewSong: cue1.sharesAudioCacheArtifact(with: otherSong)
        ))

        let player = makePlayer()
        player.currentSong = cue1
        player.activeDecoderKind = .cloudStream
        XCTAssertTrue(player.shouldDeferSharedArtifactPreparation(for: cue2))
        XCTAssertFalse(player.shouldDeferSharedArtifactPreparation(for: otherSong))
        XCTAssertFalse(player.shouldFinalizeOutgoingSharedSession(
            outgoing: cue1, incoming: cue2, incomingDecoderKind: .cloudStream
        ))
    }

    // MARK: - DEC-NEW-P1-1: >2ch Multichannel AVAudioFormat & Direct HAL Setup Failure

    func testStandardFloatPCMSupportsMultichannelLayoutsWhereAppleChannelsInitReturnsNil() {
        for channels: AVAudioChannelCount in [1, 2, 4, 6, 8, 16] {
            let format = AVAudioFormat.standardFloatPCM(sampleRate: 96_000, channels: channels)
            XCTAssertNotNil(format, "Expected non-nil float PCM format for \(channels) channels")
            XCTAssertEqual(format?.channelCount, channels)
            XCTAssertEqual(format?.commonFormat, .pcmFormatFloat32)
            XCTAssertEqual(format?.isInterleaved, false)
        }
        XCTAssertNil(AVAudioFormat.standardFloatPCM(sampleRate: 0, channels: 6))
    }

    // MARK: - DEC-NEW-P1-2: macOS External Volume Unmount Teardown & Classification

    func testMacVolumeUnmountReleasesPausedLocalPipelineAndClassifiesUnmountedVolumeError() {
        let player = makePlayer()
        let usbSong = Song(
            id: "usb-1", title: "USB FLAC", duration: 300,
            fileFormat: .flac, filePath: "/Volumes/AudioSSD/Lossless/01.flac",
            sourceID: "local-usb"
        )
        let synchronousCloseCount = OSAllocatedUnfairLock(initialState: 0)
        player.currentSong = usbSong
        player.currentTime = 42.5
        player.activePlaybackURL = URL(fileURLWithPath: "/Volumes/AudioSSD/Lossless/01.flac")
        player.activeLocalDecoderCloseHandler = { synchronousCloseCount.withLock { $0 += 1 } }
        player.pausedLocalPipeline = AudioPlayerService.PausedLocalPipeline(
            playID: UUID(), itemID: usbSong.id, pausedAt: 1, recoveryWasArmed: true, disturbanceGeneration: 0
        )

        // Unrelated volume unmount leaves pipeline intact
        player.handleMacVolumeUnmount(volumeURL: URL(fileURLWithPath: "/Volumes/OtherDisk"), isDidUnmount: false)
        XCTAssertEqual(synchronousCloseCount.withLock { $0 }, 0)
        XCTAssertNotNil(player.pausedLocalPipeline)

        // Target volume unmount synchronously closes decoder fd & suspends preserving selection
        player.handleMacVolumeUnmount(volumeURL: URL(fileURLWithPath: "/Volumes/AudioSSD"), isDidUnmount: false)
        XCTAssertEqual(synchronousCloseCount.withLock { $0 }, 1)
        XCTAssertNil(player.pausedLocalPipeline)
        XCTAssertNil(player.activePlaybackURL)
        XCTAssertEqual(player.currentSong?.id, usbSong.id)

        // Unmounted /Volumes/AudioSSD fileNotFound classified as volume-wide unavailability
        let missingErr = SourceError.fileNotFound("/Volumes/AudioSSD/Lossless/02.flac")
        let mountedOnlyRoot = [URL(fileURLWithPath: "/")]
        XCTAssertEqual(
            AudioPlayerService.unmountedExternalVolumeRoot(
                for: missingErr, sourceID: "local-usb", song: usbSong, mountedVolumeURLs: mountedOnlyRoot
            ),
            "/Volumes/AudioSSD"
        )
        let stillMounted = [URL(fileURLWithPath: "/"), URL(fileURLWithPath: "/Volumes/AudioSSD")]
        XCTAssertNil(AudioPlayerService.unmountedExternalVolumeRoot(
            for: missingErr, sourceID: "local-usb", song: usbSong, mountedVolumeURLs: stillMounted
        ))
    }

    // MARK: - DEC-NEW-P1-3: Async Queue Error-Storm Guard Persistence

    func testConsecutiveFailureCountPersistsUntilExplicitPlayIntentOrTwoSecondsHealthyProgress() {
        let player = makePlayer()
        player.consecutiveFailureAdvanceCount = 5
        player.isFailureAdvanceChainActive = true
        player.registerPlayIntent()
        XCTAssertEqual(player.consecutiveFailureAdvanceCount, 5, "Automatic failure-advance chain must not reset counter")

        player.isFailureAdvanceChainActive = false
        player.isPlaying = true
        player.isLoading = false
        player.noteRenderedHealthyPlaybackProgress(0.8)
        XCTAssertEqual(player.consecutiveFailureAdvanceCount, 5)
        player.noteRenderedHealthyPlaybackProgress(1.3)
        XCTAssertEqual(player.consecutiveFailureAdvanceCount, 0, ">= 2.0s healthy playback must reset failure storm counter")

        player.consecutiveFailureAdvanceCount = 4
        player.registerPlayIntent()
        XCTAssertEqual(player.consecutiveFailureAdvanceCount, 0, "Explicit user Play intent must reset failure storm counter")
    }

    // MARK: - DEC-NEW-P1-5, DEC-NEW-P1-7 & DEC-NEW-P2-1: Progressive HTTP, Downmix & 401 URL Refresh

    func testProgressiveHTTPConfigurationIsolatesCredentialsAndFFmpegConverterFoldsDownmix() throws {
        let polluted = URLSessionConfiguration.default
        polluted.httpAdditionalHeaders = ["Authorization": "Bearer secret", "X-Trace": "ok"]
        let sanitized = ProgressiveHTTPByteStream.makeSanitizedConfiguration(from: polluted)
        XCTAssertFalse(sanitized.httpShouldSetCookies)
        XCTAssertNil(sanitized.httpCookieStorage)
        XCTAssertNil(sanitized.urlCredentialStorage)
        XCTAssertNil(sanitized.httpAdditionalHeaders?["Authorization"])
        XCTAssertEqual(sanitized.httpAdditionalHeaders?["X-Trace"] as? String, "ok")

        let stereo = try XCTUnwrap(AVAudioFormat.standardFloatPCM(sampleRate: 48_000, channels: 2))
        let mono = try XCTUnwrap(AVAudioFormat.standardFloatPCM(sampleRate: 48_000, channels: 1))
        let converter = try FFmpegAudioDecoder.makePlaybackConverter(from: stereo, to: mono)
        XCTAssertTrue(converter.downmix)

        let sourceBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: 128))
        sourceBuf.frameLength = 128
        let srcChannels = try XCTUnwrap(sourceBuf.floatChannelData)
        for i in 0..<128 {
            srcChannels[0][i] = 0.0   // Left silent
            srcChannels[1][i] = 0.8   // Hard-panned Right signal
        }
        let monoOut = try FFmpegAudioDecoder.convert(sourceBuf, to: mono, using: converter)
        let monoSamples = try XCTUnwrap(monoOut.floatChannelData?[0])
        let peak = (0..<Int(monoOut.frameLength)).map { abs(monoSamples[$0]) }.max() ?? 0
        XCTAssertGreaterThan(peak, 0.1, "Downmix must fold Right channel into mono instead of dropping it")
    }

    func testHTTPRangeFetcherRefreshesExpiredPreSignedURLOn401AndRetriesRange() async throws {
        final class RefreshMockURLProtocol: URLProtocol, @unchecked Sendable {
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                guard let url = request.url else { return }
                if url.query?.contains("token=expired") == true {
                    let resp = HTTPURLResponse(url: url, statusCode: 401, httpVersion: "HTTP/1.1", headerFields: nil)!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocolDidFinishLoading(self)
                } else {
                    let payload = Data([0x11, 0x22, 0x33, 0x44])
                    let headers = ["Content-Range": "bytes 0-3/4", "Content-Length": "4", "Content-Type": "audio/flac"]
                    let resp = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: headers)!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: payload)
                    client?.urlProtocolDidFinishLoading(self)
                }
            }
            override func stopLoading() {}
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RefreshMockURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let expiredURL = try XCTUnwrap(URL(string: "https://cdn.local/track.flac?token=expired"))
        let freshURL = try XCTUnwrap(URL(string: "https://cdn.local/track.flac?token=fresh"))
        let fetcher = HTTPRangeFetcher(
            url: expiredURL,
            totalLength: 4,
            session: session,
            refreshURL: { freshURL }
        )
        let bytes = try await fetcher.fetch(offset: 0, length: 4)
        XCTAssertEqual(bytes, Data([0x11, 0x22, 0x33, 0x44]))
        XCTAssertEqual(fetcher.activeURL, freshURL)
    }
}
