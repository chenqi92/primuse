import AppKit
import AVFoundation
import CoreAudio
import MediaPlayer
import os
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class AudioRoutingWidgetAndUpdateTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() async throws {
        suite = "mac-audio-routing-widget-update-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        UpdateLookupMockURLProtocol.handler = nil
        defaults.removePersistentDomain(forName: suite)
        defaults = nil
    }

    private func makeEngine(
        startGraph: @escaping (AVAudioEngine) throws -> Void = { try $0.start() },
        connectDirectOutput: (@MainActor (AVAudioEngine, AVAudioNode, AVAudioFormat) throws -> Void)? = nil
    ) -> AudioEngine {
        if let connectDirectOutput {
            return AudioEngine(
                volumeDefaults: defaults,
                outputDefaults: defaults,
                startGraph: startGraph,
                connectDirectOutput: connectDirectOutput
            )
        }
        return AudioEngine(volumeDefaults: defaults, outputDefaults: defaults, startGraph: startGraph)
    }

    // MARK: - AUD-P2-1: Per-track DoP fallback without session-wide PCM suppression

    func testDoPFailureFallsBackPerTrackWithoutSuppressingSubsequentPCMTracks() throws {
        let format48 = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let formatDoP = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 705_600, channels: 2))
        let format768 = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 768_000, channels: 2))
        let int24HW = CoreAudioHardwareSampleFormat(
            encoding: .signedInt24Packed, channelCount: 2,
            isInterleaved: true, isBigEndian: false, isNonMixable: true, bytesPerFrame: 6
        )

        let engine = makeEngine(connectDirectOutput: { graph, source, _ in
            try graph.enableManualRenderingMode(.offline, format: format48, maximumFrameCount: 256)
            try AudioEngine.connect(source, to: graph.outputNode, format: format48, in: graph)
        })
        defer { engine.stop() }
        engine.coreAudioDirectHALRequested = true

        var attempts: [(rate: Double, isDSD: Bool)] = []
        engine.makeCoreAudioDirectBackendOverride = { fmt, isDSD in
            let rate = fmt?.sampleRate ?? 48_000
            attempts.append((rate, isDSD))
            if isDSD {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
            }
            let backend = try CoreAudioDirectOutputBackend(offlineFormat: int24HW, sampleRate: rate, isDSDCarrier: false)
            let outFmt = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
            return (backend, outFmt)
        }

        // 1) DoP setup rejection falls back to PCM for the current DSD track ONLY
        //    and MUST NOT set `coreAudioDirectSessionSuppressed = true`.
        XCTAssertFalse(try engine.prepareDSDCarrier(formatDoP))
        XCTAssertEqual(attempts.count, 1)
        XCTAssertTrue(attempts[0].isDSD)
        XCTAssertFalse(engine.coreAudioDirectSessionSuppressed)
        XCTAssertEqual(
            engine.coreAudioDirectFallbackReason,
            String(localized: "coreaudio_direct_hal_fallback_dop")
        )
        XCTAssertEqual(engine.activeMaximumPCMSampleRate, CoreAudioDirectOutputPolicy.maximumPCMSampleRate)

        // 2) Subsequent 768 kHz PCM track (or DSD-to-PCM fallback) still uses Direct HAL!
        try engine.configure(outputMode: .highFidelity, directSourceFormat: format768, isDSDCarrier: false)
        XCTAssertEqual(attempts.count, 2)
        XCTAssertTrue(engine.usesCoreAudioDirectBackend)
        XCTAssertNil(engine.coreAudioDirectFallbackReason)

        // 3) DoP runtime start failure also avoids suppressing session-wide PCM Direct HAL
        //    while firing pending completion callbacks immediately.
        engine.tearDownGraph()
        let failingDoPBackend = try CoreAudioDirectOutputBackend(
            offlineFormat: int24HW,
            sampleRate: 705_600,
            isDSDCarrier: true,
            simulatesStartFailure: true
        )
        engine.coreAudioDirectBackend = failingDoPBackend
        engine.usesCoreAudioDirectBackend = true
        engine.nodeRegistry.attachDirectBackend(failingDoPBackend)
        engine.setUsesDSDCarrier(true)
        engine.directSourceFormat = formatDoP
        engine.outputFormat = formatDoP
        engine.isSetUp = true

        let dopBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: formatDoP, frameCapacity: 64))
        dopBuf.frameLength = 64
        let receivedType = OSAllocatedUnfairLock<AVAudioPlayerNodeCompletionCallbackType?>(initialState: nil)
        engine.scheduleBuffer(dopBuf, completionCallbackType: .dataRendered) { type in
            receivedType.withLock { $0 = type }
        }

        XCTAssertFalse(engine.play())
        XCTAssertFalse(engine.coreAudioDirectSessionSuppressed)
        XCTAssertTrue(engine.consumePendingCoreAudioDirectReconfigure())
        XCTAssertEqual(receivedType.withLock { $0 }, .dataRendered)
    }

    // MARK: - AUD-P2-2: Synchronous tearDown callback drain, callback types & timelineOrigin offset

    func testTearDownSynchronouslyDrainsPendingCompletionsWithOriginalCallbackTypes() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let int24HW = CoreAudioHardwareSampleFormat(
            encoding: .signedInt24Packed, channelCount: 2,
            isInterleaved: true, isBigEndian: false, isNonMixable: true, bytesPerFrame: 6
        )

        func makeBuffer(frames: AVAudioFrameCount = 32) throws -> AVAudioPCMBuffer {
            let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buf.frameLength = frames
            return buf
        }

        // 1) Immediate deallocation / tearDown MUST drain completions synchronously (never lost to async `[weak self]`)
        //    and preserve each buffer's exact `AVAudioPlayerNodeCompletionCallbackType`.
        let teardownTypes = OSAllocatedUnfairLock(initialState: [AVAudioPlayerNodeCompletionCallbackType]())
        do {
            let backend = try CoreAudioDirectOutputBackend(offlineFormat: int24HW, sampleRate: 48_000, isDSDCarrier: false)
            backend.enqueue(buffer: try makeBuffer(), startFrame: 0, endFrame: 32, completionCallbackType: .dataRendered) { type in
                teardownTypes.withLock { $0.append(type) }
            }
            backend.enqueue(buffer: try makeBuffer(), startFrame: 32, endFrame: 64, completionCallbackType: .dataConsumed) { type in
                teardownTypes.withLock { $0.append(type) }
            }
            backend.enqueue(buffer: try makeBuffer(), startFrame: 64, endFrame: 96, completionCallbackType: .dataPlayedBack) { type in
                teardownTypes.withLock { $0.append(type) }
            }
            backend.tearDown()
        }
        XCTAssertEqual(teardownTypes.withLock { $0 }, [.dataRendered, .dataConsumed, .dataPlayedBack])

        // 2) Normal render completion and `stopAndFlush()` also preserve original callback types.
        let renderedTypes = OSAllocatedUnfairLock(initialState: [AVAudioPlayerNodeCompletionCallbackType]())
        let backend = try CoreAudioDirectOutputBackend(offlineFormat: int24HW, sampleRate: 48_000, isDSDCarrier: false)
        defer { backend.tearDown() }
        backend.enqueue(buffer: try makeBuffer(frames: 16), startFrame: 0, endFrame: 16, completionCallbackType: .dataRendered) { type in
            renderedTypes.withLock { $0.append(type) }
        }
        backend.enqueue(buffer: try makeBuffer(frames: 64), startFrame: 16, endFrame: 80, completionCallbackType: .dataConsumed) { type in
            renderedTypes.withLock { $0.append(type) }
        }
        var outBytes = [UInt8](repeating: 0, count: 16 * 6)
        _ = outBytes.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return backend.renderOffline(into: &list, playing: true)
        }
        XCTAssertEqual(renderedTypes.withLock { $0 }, [.dataRendered])
        backend.stopAndFlush()
        XCTAssertEqual(renderedTypes.withLock { $0 }, [.dataRendered, .dataConsumed])
    }

    func testFallbackFailureFiresPendingCallbacksAndSubtractsSampleTimeOffsetFromTimelineOrigin() throws {
        let format48 = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let int24HW = CoreAudioHardwareSampleFormat(
            encoding: .signedInt24Packed, channelCount: 2,
            isInterleaved: true, isBigEndian: false, isNonMixable: true, bytesPerFrame: 6
        )

        // 1) When AVAudioEngine fallback `start()` itself throws, drained pending callbacks MUST still fire once.
        let throwingFallbackEngine = makeEngine(
            startGraph: { _ in
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioHardwareNotRunningError))
            },
            connectDirectOutput: { graph, source, fmt in
                try graph.enableManualRenderingMode(.offline, format: fmt, maximumFrameCount: 256)
                try AudioEngine.connect(source, to: graph.outputNode, format: fmt, in: graph)
            }
        )
        defer { throwingFallbackEngine.stop() }
        throwingFallbackEngine.coreAudioDirectHALRequested = true
        let failingBackend = try CoreAudioDirectOutputBackend(
            offlineFormat: int24HW, sampleRate: 48_000, isDSDCarrier: false, simulatesStartFailure: true
        )
        throwingFallbackEngine.coreAudioDirectBackend = failingBackend
        throwingFallbackEngine.usesCoreAudioDirectBackend = true
        throwingFallbackEngine.nodeRegistry.attachDirectBackend(failingBackend)
        throwingFallbackEngine.directSourceFormat = format48
        throwingFallbackEngine.outputFormat = format48
        throwingFallbackEngine.isSetUp = true

        let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format48, frameCapacity: 64))
        buf.frameLength = 64
        let callbackCount = OSAllocatedUnfairLock(initialState: 0)
        let callbackType = OSAllocatedUnfairLock<AVAudioPlayerNodeCompletionCallbackType?>(initialState: nil)
        throwingFallbackEngine.scheduleBuffer(buf, completionCallbackType: .dataRendered) { type in
            callbackCount.withLock { $0 += 1 }
            callbackType.withLock { $0 = type }
        }
        XCTAssertFalse(throwingFallbackEngine.play())
        XCTAssertEqual(callbackCount.withLock { $0 }, 1)
        XCTAssertEqual(callbackType.withLock { $0 }, .dataRendered)

        // 2) After a gapless transition (`sampleTimeOffset = 48_000 * 100`), a resume/start fallback
        //    at `renderedFrameCount = 48_000 * 102` MUST subtract `savedSampleTimeOffset` so
        //    `timelineOrigin` becomes `10.0 + 2.0 = 12.0s` instead of `112.0s`.
        let engine = makeEngine(connectDirectOutput: { graph, source, fmt in
            try graph.enableManualRenderingMode(.offline, format: fmt, maximumFrameCount: 256)
            try AudioEngine.connect(source, to: graph.outputNode, format: fmt, in: graph)
        })
        defer { engine.stop() }
        engine.coreAudioDirectHALRequested = true

        let midStreamFailingBackend = try CoreAudioDirectOutputBackend(
            offlineFormat: int24HW, sampleRate: 48_000, isDSDCarrier: false, simulatesStartFailure: true
        )
        // Advance renderedFrames by 3 * 16 = 48 frames offline, with sampleTimeOffset = 24 frames (0.5 ms).
        let preBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format48, frameCapacity: 48))
        preBuf.frameLength = 48
        midStreamFailingBackend.enqueue(buffer: preBuf, startFrame: 0, endFrame: 48, completionHandler: nil)
        var scratch = [UInt8](repeating: 0, count: 48 * 6)
        _ = scratch.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return midStreamFailingBackend.renderOffline(into: &list, playing: true)
        }
        XCTAssertEqual(midStreamFailingBackend.renderedFrameCount, 48)

        try engine.configure(outputMode: .highFidelity, directSourceFormat: format48, isDSDCarrier: false)
        engine.tearDownGraph()
        engine.coreAudioDirectHALRequested = true
        engine.coreAudioDirectBackend = midStreamFailingBackend
        engine.usesCoreAudioDirectBackend = true
        engine.nodeRegistry.attachDirectBackend(midStreamFailingBackend)
        engine.directSourceFormat = format48
        engine.outputFormat = format48
        engine.timelineOrigin = 10.0
        engine.sampleTimeOffset = 24
        engine.isSetUp = true

        XCTAssertTrue(engine.play())
        XCTAssertEqual(engine.sampleTimeOffset, 0)
        XCTAssertEqual(engine.timelineOrigin, 10.0 + Double(48 - 24) / 48_000.0, accuracy: 1e-7)
    }

    // MARK: - AUD-P2-3: Handle lock concurrency, deinit listener cleanup & deviceDisconnected release

    func testDirectHALBackendHandleLockConcurrencyAndEngineDisconnectAndDeinitCleanup() async throws {
        let int24HW = CoreAudioHardwareSampleFormat(
            encoding: .signedInt24Packed, channelCount: 2,
            isInterleaved: true, isBigEndian: false, isNonMixable: true, bytesPerFrame: 6
        )
        let recoveryEvents = OSAllocatedUnfairLock(initialState: 0)
        let backend = try CoreAudioDirectOutputBackend(
            offlineFormat: int24HW, sampleRate: 96_000, isDSDCarrier: false
        ) { _ in
            recoveryEvents.withLock { $0 += 1 }
        }
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<24 {
                group.addTask {
                    switch i % 4 {
                    case 0: _ = backend.play()
                    case 1: backend.pause()
                    case 2: backend.stopDeviceIfIdle()
                    default: backend.simulateHardwarePropertyEventForTesting(reason: "virtualFormatChanged")
                    }
                }
            }
        }
        backend.tearDown()
        XCTAssertFalse(backend.isPlaying)
        XCTAssertFalse(backend.isIOProcStarted)
        XCTAssertFalse(backend.hasActiveHardwarePropertyListeners)

        // `AudioEngine.deinit` unregisters any active `systemDefaultOutputListener` cleanly.
        do {
            let transientEngine = makeEngine()
            transientEngine.prepareExclusiveOutput(requested: true, graphMode: .highFidelity)
        }

        // `deviceDisconnected` and `refreshOutputRouting` on unplugged device MUST release exclusive output
        // and clear `exclusiveSessionDeviceID`.
        let dacID: AudioDeviceID = 955
        let aliveState = OSAllocatedUnfairLock(initialState: true)
        let engine = makeEngine()
        defer { engine.stop() }
        engine.macOutputRoutingOverride = MacOutputRoutingOverride(
            deviceUID: { $0 == dacID ? "uid-dac-955" : nil },
            deviceIDForUID: { $0 == "uid-dac-955" ? dacID : nil },
            deviceIsAlive: { id in id == dacID ? aliveState.withLock { $0 } : false },
            systemDefaultDeviceID: { aliveState.withLock { $0 } ? dacID : nil }
        )

        var restoreCalls: [Bool] = []
        engine.exclusiveOutputController.onRestorePhysicalFormatsForTesting = { restoreCalls.append($0) }
        engine.exclusiveOutputRequested = true
        engine.exclusiveSessionDeviceID = dacID
        engine.exclusiveOutputController.registerOverridesForTesting(
            deviceID: dacID, nonMixable: true, originalSampleRate: 48_000, appliedSampleRate: 96_000
        )
        engine.handleCoreAudioDirectRecovery(reason: "deviceDisconnected")
        XCTAssertNil(engine.exclusiveSessionDeviceID)
        XCTAssertEqual(engine.exclusiveOutputStatus, .inactive)
        XCTAssertEqual(restoreCalls, [true])

        // Also verify `refreshOutputRouting()` cleans up dead `exclusiveSessionDeviceID` while paused/idle.
        engine.exclusiveSessionDeviceID = dacID
        engine.exclusiveOutputController.registerOverridesForTesting(
            deviceID: dacID, nonMixable: true, originalSampleRate: 48_000, appliedSampleRate: 192_000
        )
        aliveState.withLock { $0 = false }
        engine.refreshOutputRouting()
        XCTAssertNil(engine.exclusiveSessionDeviceID)
        XCTAssertEqual(restoreCalls, [true, true])
    }

    // MARK: - AUD-P2-4 & AUD-P3-3: SemVer comparison, concurrent storefront lookup & mac-software kind

    func testSemanticVersionComparisonAndConcurrentMacStorefrontLookup() async throws {
        // 1) Segmented SemVer 2.0.0 comparison edge cases.
        XCTAssertFalse(AppUpdateChecker.isVersion("1.15.0", newerThan: "1.15"))
        XCTAssertFalse(AppUpdateChecker.isVersion("1.15", newerThan: "1.15.0"))
        XCTAssertTrue(AppUpdateChecker.isVersion("1.15.1", newerThan: "1.15"))
        XCTAssertTrue(AppUpdateChecker.isVersion("1.10.0", newerThan: "1.2.0"))
        XCTAssertFalse(AppUpdateChecker.isVersion("2.0.0-beta.1", newerThan: "2.0.0"))
        XCTAssertTrue(AppUpdateChecker.isVersion("2.0.0", newerThan: "2.0.0-beta.1"))
        XCTAssertFalse(AppUpdateChecker.isVersion("2.0-rc.1", newerThan: "2.0.0"))
        XCTAssertTrue(AppUpdateChecker.isVersion("2.0.0-alpha.10", newerThan: "2.0.0-alpha.2"))
        XCTAssertTrue(AppUpdateChecker.isVersion("2.0.0-beta.1", newerThan: "2.0.0-alpha.9"))
        XCTAssertFalse(AppUpdateChecker.isVersion("1.15.0+20261225", newerThan: "1.15"))
        XCTAssertFalse(AppUpdateChecker.isVersion("v1.15.0", newerThan: "1.15"))

        // 2) Concurrent storefront lookup + macOS `kind == "mac-software"` vs iOS `kind == "software"`.
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UpdateLookupMockURLProtocol.self]
        let session = URLSession(configuration: config)
        let quotaRegistry = RequestQuotaRegistry(timing: .init(sleep: { seconds in
            if seconds >= 9 { try await Task.sleep(for: .seconds(seconds)) }
        }))

        let requestedCountries = OSAllocatedUnfairLock(initialState: [String]())
        UpdateLookupMockURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let country = components?.queryItems?.first(where: { $0.name == "country" })?.value ?? "DEFAULT"
            requestedCountries.withLock { $0.append(country) }

            let payload: String
            if country == "CN" {
                // Regional storefront still cached at 1.15.0, preceded by an iOS Universal Purchase record 9.9.9 (`kind: software`).
                payload = """
                {"results":[
                  {"version":"9.9.9","trackViewUrl":"https://apps.apple.com/cn/app/id1","kind":"software","bundleId":"com.welape.yuanyin"},
                  {"version":"1.15.0","trackViewUrl":"https://apps.apple.com/cn/app/primuse/id123","kind":"mac-software","bundleId":"com.welape.yuanyin","trackName":"猿音"}
                ]}
                """
            } else {
                // Default storefront already rolled forward to 1.16.0.
                payload = """
                {"results":[
                  {"version":"9.9.9","trackViewUrl":"https://apps.apple.com/app/id1","kind":"software","bundleId":"com.welape.yuanyin"},
                  {"version":"1.16.0","trackViewUrl":"https://apps.apple.com/us/app/primuse/id123","kind":"mac-software","bundleId":"com.welape.yuanyin","releaseNotes":"Direct HAL polish"}
                ]}
                """
            }
            let response = try XCTUnwrap(HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"]
            ))
            return (response, Data(payload.utf8))
        }

        let checker = AppUpdateChecker(
            defaults: defaults,
            session: session,
            quotaRegistry: quotaRegistry,
            bundleInfo: [
                "CFBundleIdentifier": "com.welape.yuanyin",
                "CFBundleShortVersionString": "1.15",
                "CFBundleVersion": "200",
            ],
            regionIdentifier: "CN",
            automaticCheckIsAllowed: { true }
        )

        // Direct platform filter assertions (`AUD-P3-3`):
        XCTAssertTrue(checker.acceptsLookupResult(kind: "mac-software", bundleId: "com.welape.yuanyin"))
        XCTAssertFalse(checker.acceptsLookupResult(kind: "software", bundleId: "com.welape.yuanyin"))
        XCTAssertFalse(checker.acceptsLookupResult(kind: nil, bundleId: "com.welape.yuanyin"))
        XCTAssertFalse(checker.acceptsLookupResult(kind: "mac-software", bundleId: "com.other.app"))

        await checker.checkForUpdate(force: true, userInitiated: true)
        XCTAssertEqual(Set(requestedCountries.withLock { $0 }), ["CN", "DEFAULT"])
        // Must pick newer 1.16.0 from default storefront (ignoring iOS 9.9.9 `software`), while keeping CN `storeURL`!
        let update = try XCTUnwrap(checker.newerVersion)
        XCTAssertEqual(update.version, "1.16.0")
        XCTAssertEqual(update.storeURL.absoluteString, "https://apps.apple.com/cn/app/primuse/id123")
        XCTAssertEqual(update.trackName, "猿音")

        // When both storefronts return "1.15.0" and installed is "1.15", `newerVersion` MUST be nil!
        UpdateLookupMockURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let payload = """
            {"results":[{"version":"1.15.0","trackViewUrl":"https://apps.apple.com/cn/app/primuse/id123","kind":"mac-software","bundleId":"com.welape.yuanyin"}]}
            """
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (response, Data(payload.utf8))
        }
        await checker.checkForUpdate(force: true, userInitiated: true)
        XCTAssertEqual(checker.latestStoreVersion, "1.15.0")
        XCTAssertNil(checker.newerVersion)
    }

    // MARK: - AUD-P2-6 + WIN-P3-1/2: MacWidgetPlaybackPublisher & MacWidgetLyricsPublisher

    func testWidgetLyricsPublisherReconcilesCoverNameAfterPlaybackPublisherCompletes() async {
        let song = Song(id: "race-song", title: "潮汐", fileFormat: .flac, filePath: "/race.flac", sourceID: "local")
        let state = MacWidgetLyricsPublisher.State(song: song, artist: "海风", position: 4, isPlaying: true)
        var publishedLyrics: [LyricsSnapshot?] = []
        let lyricsPublisher = MacWidgetLyricsPublisher(
            state: { state },
            load: { _ in [LyricLine(id: "l1", timestamp: 0, text: "潮汐慢慢退去")] },
            enabled: { true },
            publish: { publishedLyrics.append($0) },
            notificationCenter: NotificationCenter()
        )
        defer { lyricsPublisher.stop() }

        // Lyrics finish BEFORE playback cover is written -> initial clear (`nil`) + loaded snapshot (`count == 2`).
        lyricsPublisher.refresh()
        await lyricsPublisher.waitForPendingPublication()
        XCTAssertEqual(publishedLyrics.count, 2)
        XCTAssertNil(publishedLyrics.first ?? nil)
        XCTAssertEqual(publishedLyrics.last??.songID, song.id)

        // Force initial snapshot's coverImageName to nil to simulate the race deterministically regardless of shared defaults.
        lyricsPublisher.synchronizeCoverImageName(nil, forSongID: song.id)
        let baselineCount = publishedLyrics.count
        XCTAssertNil(publishedLyrics.last??.coverImageName)

        let playbackPublisher = MacWidgetPlaybackPublisher(
            publication: { _, _ in
                .init(
                    lastCoverKey: "race-song",
                    lastTimelineSignature: "sig-1",
                    albumCoverContents: [:],
                    publishedCoverImageName: "widget_cover.png"
                )
            }
        )
        let request = MacWidgetPlaybackPublishRequest(
            currentSong: song,
            artistDisplayName: "海风",
            isPlaying: true,
            sampledAt: Date(),
            currentTime: 4,
            duration: 200,
            queueSongIDs: [song.id],
            playbackKind: .track,
            radioStationID: nil,
            repeatMode: .off,
            isLiked: false,
            spokenWord: nil,
            listeningSpace: .music,
            sequence: 1
        )
        await playbackPublisher.enqueue(request, lyricsPublisher: lyricsPublisher)
        await playbackPublisher.waitForPendingPublication()
        XCTAssertEqual(publishedLyrics.count, baselineCount + 1)
        XCTAssertEqual(publishedLyrics.last??.coverImageName, "widget_cover.png")

        // Subsequent progress tick with identical coverImageName MUST NOT republish LyricsSnapshot.
        var tick2 = request
        tick2.sequence = 2
        await playbackPublisher.enqueue(tick2, lyricsPublisher: lyricsPublisher)
        await playbackPublisher.waitForPendingPublication()
        XCTAssertEqual(publishedLyrics.count, baselineCount + 1)
    }

    func testWidgetPublisherGatesZeroWidgetsUsesCompressedJPEGAndHonorsFullBleedPixelSize() async throws {
        // 1) Compressed JPEG vs ~1.44 MB uncompressed TIFF (`WIN-P3-1`).
        let image = NSImage(size: NSSize(width: 600, height: 600), flipped: false) { rect in
            NSColor.systemTeal.setFill()
            rect.fill()
            return true
        }
        let tiffBytes = try XCTUnwrap(image.tiffRepresentation).count
        let jpegData = try XCTUnwrap(MacWidgetPlaybackPublisher.compressedJPEGData(from: image))
        XCTAssertGreaterThan(tiffBytes, 1_000_000)
        XCTAssertLessThan(jpegData.count, 120_000)
        XCTAssertEqual(Array(jpegData.prefix(3)), [0xFF, 0xD8, 0xFF])

        // `squareJPEG` routes through `WidgetPlaybackCoverCache`.
        let cached1 = try XCTUnwrap(MacWidgetPlaybackPublisher.squareJPEG(from: jpegData, size: 300, keepsWholeCover: false))
        let cached2 = try XCTUnwrap(MacWidgetPlaybackPublisher.squareJPEG(from: jpegData, size: 300, keepsWholeCover: false))
        XCTAssertEqual(cached1, cached2)

        // 2) Zero-widgets gate + Full-bleed 600px vs 300px (`WIN-P3-1` & `WIN-P3-2`).
        let writtenSizes = OSAllocatedUnfairLock(initialState: [Int]())
        let reloadCount = OSAllocatedUnfairLock(initialState: 0)
        let fullBleedFlag = OSAllocatedUnfairLock(initialState: false)
        let publishedFullBleed = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let widgetsInstalled = OSAllocatedUnfairLock(initialState: false)
        let artworkLoads = OSAllocatedUnfairLock(initialState: 0)

        let deps = MacWidgetPlaybackPublisher.PublicationDependencies(
            syncEnabled: { true },
            widgetEnabled: { _ in true },
            sharedDataScope: { .titleArtistCoverProgressLyrics },
            hasStoredPlaybackState: { true },
            clearPlaybackState: {},
            savePlaybackState: { _ in true },
            recordRecentAlbum: { _ in false },
            clearRecentAlbums: { false },
            sharedCoverExists: { _ in true },
            writeCover: { _, fileName, size, _, _ in
                if fileName == "widget_cover.png" {
                    writtenSizes.withLock { $0.append(size) }
                }
                return true
            },
            removeSharedCover: { _ in false },
            clearSharedAlbumCovers: { false },
            clearSharedCovers: { false },
            reloadAllTimelines: { reloadCount.withLock { $0 += 1 } },
            logReceipts: {},
            prefersFullBleedArtwork: { fullBleedFlag.withLock { $0 } },
            publishFullBleedArtworkStyle: { newValue in
                publishedFullBleed.withLock { current in
                    defer { current = newValue }
                    return current != newValue
                }
            }
        )

        let song = Song(
            id: "am-song",
            title: "星野",
            fileFormat: .aac,
            filePath: "i.123",
            sourceID: AppleMusicLibraryService.systemSourceID
        )
        func makeReq(seq: UInt64) -> MacWidgetPlaybackPublishRequest {
            MacWidgetPlaybackPublishRequest(
                currentSong: song,
                artistDisplayName: "旅人",
                isPlaying: true,
                sampledAt: Date(),
                currentTime: 10,
                duration: 180,
                queueSongIDs: [song.id],
                playbackKind: .track,
                radioStationID: nil,
                repeatMode: .off,
                isLiked: false,
                spokenWord: nil,
                listeningSpace: .music,
                sequence: seq
            )
        }

        let publisher = MacWidgetPlaybackPublisher(
            publication: { req, ctx in
                MacWidgetPlaybackPublisher.publish(req, context: ctx, dependencies: deps)
            },
            loadArtwork: { _ in
                artworkLoads.withLock { $0 += 1 }
                return jpegData
            },
            hasInstalledWidgets: { widgetsInstalled.withLock { $0 } }
        )

        // Zero widgets installed -> 0 cover writes, 0 artwork fetches, 0 reloads.
        await publisher.enqueue(makeReq(seq: 1))
        await publisher.waitForPendingPublication()
        XCTAssertTrue(writtenSizes.withLock { $0 }.isEmpty)
        XCTAssertEqual(artworkLoads.withLock { $0 }, 0)
        XCTAssertEqual(reloadCount.withLock { $0 }, 0)

        // Direct `publish` with widgets installed writes 300px in card style and 600px in full-bleed style.
        let cardResult = MacWidgetPlaybackPublisher.publish(
            makeReq(seq: 2),
            context: .init(lastCoverKey: nil, lastTimelineSignature: nil, albumCoverContents: [:], hasInstalledWidgets: true),
            dependencies: deps
        )
        XCTAssertEqual(writtenSizes.withLock { $0 }, [300])
        XCTAssertEqual(reloadCount.withLock { $0 }, 1)

        fullBleedFlag.withLock { $0 = true }
        _ = MacWidgetPlaybackPublisher.publish(
            makeReq(seq: 3),
            context: .init(
                lastCoverKey: cardResult.lastCoverKey,
                lastTimelineSignature: cardResult.lastTimelineSignature,
                albumCoverContents: cardResult.albumCoverContents,
                hasInstalledWidgets: true
            ),
            dependencies: deps
        )
        XCTAssertEqual(writtenSizes.withLock { $0 }, [300, 600])
        XCTAssertEqual(reloadCount.withLock { $0 }, 2)
    }

    // MARK: - AUD-P2-7: macOS Apple Music local playlist fallback & non-aborting song commit

    func testMacAppleMusicPlaylistFallbackAndNonAbortingSongCommit() async throws {
        // 1) Cloud succeeds -> authoritative cloud playlists used without touching local request.
        var localCalled = false
        let cloudResult = try await AppleMusicLibraryService.resolveMacLibraryPlaylists(
            prefersDeviceLibraryOnly: false,
            fetchCloud: { AppleMusicLibraryService.CloudLibraryItems(items: ["cloud-pl-1"], unreadableIDs: ["bad-id"]) },
            fetchLocal: { localCalled = true; return ["local-pl-1"] }
        )
        XCTAssertFalse(localCalled)
        XCTAssertTrue(cloudResult.isAuthoritative)
        XCTAssertEqual(cloudResult.playlists, ["cloud-pl-1"])
        XCTAssertEqual(cloudResult.unreadableIDs, ["bad-id"])

        // 2) Cloud fails (e.g. local-only Music.app without Apple Music subscription) -> falls back to local playlists!
        let fallbackResult = try await AppleMusicLibraryService.resolveMacLibraryPlaylists(
            prefersDeviceLibraryOnly: false,
            fetchCloud: { () async throws -> AppleMusicLibraryService.CloudLibraryItems<String> in
                throw URLError(.userAuthenticationRequired)
            },
            fetchLocal: { ["local-pl-1", "local-pl-2"] }
        )
        XCTAssertFalse(fallbackResult.isAuthoritative)
        XCTAssertEqual(fallbackResult.playlists, ["local-pl-1", "local-pl-2"])

        // 3) Song phase already fell back to device library -> directly reads local playlists as non-authoritative.
        var cloudCalled = false
        let deviceOnlyResult = try await AppleMusicLibraryService.resolveMacLibraryPlaylists(
            prefersDeviceLibraryOnly: true,
            fetchCloud: { cloudCalled = true; return .init(items: ["cloud"], unreadableIDs: []) },
            fetchLocal: { ["local-only"] }
        )
        XCTAssertFalse(cloudCalled)
        XCTAssertFalse(deviceOnlyResult.isAuthoritative)
        XCTAssertEqual(deviceOnlyResult.playlists, ["local-only"])

        // 4) Non-cancellation playlist failure is deferred so fetched songs still commit,
        //    whereas CancellationError aborts immediately.
        let captured = try await AppleMusicLibraryService.capturePlaylistSyncOutcome { () async throws -> Int in
            throw URLError(.badServerResponse)
        }
        XCTAssertNil(captured.snapshot)
        XCTAssertNotNil(captured.deferredError)

        do {
            _ = try await AppleMusicLibraryService.capturePlaylistSyncOutcome { () async throws -> Int in
                throw CancellationError()
            }
            XCTFail("CancellationError must propagate immediately")
        } catch is CancellationError {
            // Expected.
        }
    }

    // MARK: - AUD-P3-1: macOS NowPlaying XPC deduplication & remote command log fields

    func testMacNowPlayingPlaybackStateDeduplicationAndRemoteCommandLogFields() throws {
        let spyRemote = SpyMacMediaRemoteClient()
        let settings = PlaybackSettingsStore(
            defaults: defaults,
            cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )
        let sessionURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("aud-p3-1-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: sessionURL) }

        let dacID: AudioDeviceID = 777
        let engine = makeEngine()
        defer { engine.stop() }
        engine.macOutputRoutingOverride = MacOutputRoutingOverride(
            deviceUID: { $0 == dacID ? "usb-dac" : nil },
            deviceIDForUID: { $0 == "usb-dac" ? dacID : nil },
            deviceIsAlive: { $0 == dacID },
            systemDefaultDeviceID: { dacID }
        )

        let player = AudioPlayerService(
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: sessionURL),
            mediaRemote: spyRemote,
            audioEngine: engine
        )
        let track = Song(id: "track-77778888", title: "山风", duration: 180, fileFormat: .flac, filePath: "/t.flac", sourceID: "local")
        player.setQueue([track], startAt: 0)
        player.currentSong = track

        // Repeated updates while paused MUST write `.paused` to `playbackState` only once.
        player.updateNowPlayingInfo()
        player.updateNowPlayingInfo()
        player.updateNowPlayingInfo()
        XCTAssertEqual(spyRemote.playbackState, .paused)
        XCTAssertEqual(spyRemote.playbackStateWriteCount, 1)

        // Repeated `clearNowPlayingInfo()` calls deduplicate both `.stopped` and `nowPlayingInfo = nil` writes.
        player.currentSong = nil
        player.clearNowPlayingInfo()
        player.clearNowPlayingInfo()
        XCTAssertEqual(spyRemote.playbackState, .stopped)
        XCTAssertEqual(spyRemote.playbackStateWriteCount, 2)
        XCTAssertEqual(spyRemote.nilNowPlayingInfoWriteCount, 1)

        // Remote command log fields include active macOS output device + `directHAL=`.
        player.currentSong = track
        let inactiveHALFields = player.remoteCommandLogFields(detail: "origin=mediaKey")
        XCTAssertTrue(inactiveHALFields.contains("output=usb-dac#777"))
        XCTAssertTrue(inactiveHALFields.contains("directHAL=false"))
        XCTAssertTrue(inactiveHALFields.contains("origin=mediaKey"))

        engine.usesCoreAudioDirectBackend = true
        let activeHALFields = player.remoteCommandLogFields()
        XCTAssertTrue(activeHALFields.contains("directHAL=true"))
        engine.usesCoreAudioDirectBackend = false
    }

    // MARK: - AUD-P3-2: Detached background stale diagnostic work-directory cleanup

    func testDetachedStaleDiagnosticWorkDirectoryCleanupRunsOffMainActor() async throws {
        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory.appendingPathComponent("diag-cleanup-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: sandbox) }

        let staleDir = sandbox.appendingPathComponent("primuse-diagnostics-work-stale", isDirectory: true)
        let freshDir = sandbox.appendingPathComponent("primuse-diagnostics-work-fresh", isDirectory: true)
        let unrelatedDir = sandbox.appendingPathComponent("other-temp-folder", isDirectory: true)
        for dir in [staleDir, freshDir, unrelatedDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let twoHoursAgo = Date().addingTimeInterval(-7_200)
        try fm.setAttributes([.modificationDate: twoHoursAgo], ofItemAtPath: staleDir.path)
        try fm.setAttributes([.modificationDate: twoHoursAgo], ofItemAtPath: unrelatedDir.path)

        let outcome = await DiagnosticReportPackager.scheduleStaleWorkDirectoryCleanup(
            in: sandbox,
            olderThan: 3_600
        ).value
        XCTAssertFalse(outcome.ranOnMainThread, "Stale work directory cleanup must run off @MainActor")
        XCTAssertEqual(outcome.removedCount, 1)
        XCTAssertFalse(fm.fileExists(atPath: staleDir.path))
        XCTAssertTrue(fm.fileExists(atPath: freshDir.path))
        XCTAssertTrue(fm.fileExists(atPath: unrelatedDir.path))
    }
}

// MARK: - Test Doubles

private final class UpdateLookupMockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@MainActor
private final class SpyMacMediaRemoteClient: MediaRemoteControlling {
    private var storedNowPlayingInfo: [String: Any]?
    var nowPlayingInfo: [String: Any]? {
        get { storedNowPlayingInfo }
        set {
            if newValue == nil { nilNowPlayingInfoWriteCount += 1 }
            storedNowPlayingInfo = newValue
        }
    }

    private var storedPlaybackState: MPNowPlayingPlaybackState = .unknown
    var playbackState: MPNowPlayingPlaybackState {
        get { storedPlaybackState }
        set {
            playbackStateWriteCount += 1
            storedPlaybackState = newValue
        }
    }

    private(set) var playbackStateWriteCount = 0
    private(set) var nilNowPlayingInfoWriteCount = 0

    func setSupportedPlaybackRates(_ rates: [Float]) {}
    func setSkipIntervals(forward: Int, backward: Int) {}
    func applyCommandAvailability(_ availability: AudioPlayerService.RemoteCommandAvailability) {}
    func registerPlayTarget(_ handler: @escaping @MainActor () -> MPRemoteCommandHandlerStatus) {}
    func registerPauseTarget(_ handler: @escaping @MainActor () -> MPRemoteCommandHandlerStatus) {}
    func registerTogglePlayPauseTarget(_ handler: @escaping @MainActor () -> MPRemoteCommandHandlerStatus) {}
    func registerNextTrackTarget(_ handler: @escaping @MainActor () -> MPRemoteCommandHandlerStatus) {}
    func registerPreviousTrackTarget(_ handler: @escaping @MainActor () -> MPRemoteCommandHandlerStatus) {}
    func registerChangePlaybackPositionTarget(_ handler: @escaping @MainActor (TimeInterval) -> MPRemoteCommandHandlerStatus) {}
    func registerLikeTarget(_ handler: @escaping @MainActor (Bool) -> MPRemoteCommandHandlerStatus) {}
    func registerChangeShuffleModeTarget(_ handler: @escaping @MainActor (MPShuffleType) -> MPRemoteCommandHandlerStatus) {}
    func registerChangeRepeatModeTarget(_ handler: @escaping @MainActor (MPRepeatType) -> MPRemoteCommandHandlerStatus) {}
    func registerChangePlaybackRateTarget(_ handler: @escaping @MainActor (Float) -> MPRemoteCommandHandlerStatus) {}
    func registerSkipForwardTarget(_ handler: @escaping @MainActor (TimeInterval?) -> MPRemoteCommandHandlerStatus) {}
    func registerSkipBackwardTarget(_ handler: @escaping @MainActor (TimeInterval?) -> MPRemoteCommandHandlerStatus) {}
    func removeAllTargets() {}
}
