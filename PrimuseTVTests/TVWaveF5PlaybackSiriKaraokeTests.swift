#if os(tvOS)
import AVFoundation
import Foundation
import Intents
import os.lock
import PrimuseKit
import XCTest
@testable import PrimuseTV

final class TVWaveF5PlaybackSiriKaraokeTests: XCTestCase {
    // MARK: - TV-09: SessionDelegateProxy task-level challenge

    func testSessionDelegateProxyImplementsTaskLevelChallenge() {
        let loader = TVStreamResourceLoader(
            realURL: URL(string: "https://example.invalid/track.flac")!,
            headers: [:]
        )
        let delegate = loader.makeSessionDelegateForTesting() as! NSObject
        let selector = #selector(
            URLSessionTaskDelegate.urlSession(_:task:didReceive:completionHandler:)
        )
        XCTAssertTrue(
            delegate.responds(to: selector),
            "SessionDelegateProxy must implement task-level didReceive challenge for HTTP->HTTPS redirects"
        )
    }

    // MARK: - TV-10: TVFFmpegPCMDecoder downmix

    func testFFmpegPCMDecoderEnablesDownmixForMultichannelToStereo() throws {
        let layout51 = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_5_1_A))
        let format51 = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            interleaved: false,
            channelLayout: layout51
        )
        let stereo = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))

        let downmixConverter = try TVFFmpegPCMDecoder.makeConverter(from: format51, to: stereo)
        XCTAssertTrue(downmixConverter.downmix, "5.1 -> 2.0 converter must enable downmix")

        let sameChannelConverter = try TVFFmpegPCMDecoder.makeConverter(from: stereo, to: stereo)
        XCTAssertFalse(sameChannelConverter.downmix, "2.0 -> 2.0 converter must not force downmix")

        // Verify center channel (index 2 in MPEG_5_1_A) actually folds into stereo output instead of being dropped.
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format51, frameCapacity: 256))
        input.frameLength = 256
        for ch in 0..<6 {
            let ptr = try XCTUnwrap(input.floatChannelData?[ch])
            for i in 0..<256 {
                ptr[i] = (ch == 2) ? 0.5 : 0.0
            }
        }
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: 256))
        var supplied = false
        var error: NSError?
        let status = downmixConverter.convert(to: output, error: &error) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return input
        }
        XCTAssertNil(error)
        XCTAssertEqual(status, .haveData)
        XCTAssertGreaterThan(output.frameLength, 0)
        let leftPeak = (0..<Int(output.frameLength)).map { abs(output.floatChannelData![0][$0]) }.max() ?? 0
        let rightPeak = (0..<Int(output.frameLength)).map { abs(output.floatChannelData![1][$0]) }.max() ?? 0
        XCTAssertGreaterThan(leftPeak, 0.1, "Downmixed left channel should receive center energy")
        XCTAssertGreaterThan(rightPeak, 0.1, "Downmixed right channel should receive center energy")
    }

    // MARK: - TV-11: TVReplayGainRenderer non-blocking lock & mDataByteSize bounds

    func testReplayGainRendererDoesNotBlockUnderContentionAndClampsDataByteSize() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let control = TVReplayGainControl()
        let renderer = TVReplayGainRenderer(control: control)
        renderer.setGain(2.0)
        renderer.configure(format.streamDescription.pointee)

        // Allocate 64 floats, advertise only 16 frames in mDataByteSize, and put sentinel 7.0 in frames 16..<64.
        let totalFloats = 64
        let validFrames = 16
        let storage = UnsafeMutablePointer<Float>.allocate(capacity: totalFloats)
        defer { storage.deallocate() }
        for i in 0..<validFrames { storage[i] = 0.25 }
        for i in validFrames..<totalFloats { storage[i] = 7.0 }

        var audioBufferList = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(
                mNumberChannels: 1,
                mDataByteSize: UInt32(validFrames * MemoryLayout<Float>.stride),
                mData: UnsafeMutableRawPointer(storage)
            )
        )

        // Calling process while the control lock is held on the same thread would deadlock if NSLock.lock() were used.
        control.withHeldLockForTesting {
            withUnsafeMutablePointer(to: &audioBufferList) { ptr in
                renderer.process(ptr, frames: totalFloats)
            }
        }

        // Frames within mDataByteSize were scaled using the cached 2.0 gain.
        XCTAssertEqual(storage[0], 0.5, accuracy: 0.001)
        XCTAssertEqual(storage[validFrames - 1], 0.5, accuracy: 0.001)
        // Sentinel frames past mDataByteSize MUST remain untouched (zero out-of-bounds write).
        for i in validFrames..<totalFloats {
            XCTAssertEqual(storage[i], 7.0, "Frame \(i) past mDataByteSize must not be modified")
        }
    }

    // MARK: - TV-12: TVAudioEngine.handleMediaServicesReset rebuilds pipeline

    @MainActor
    func testMediaServicesResetRecreatesAVPlayerSFBEngineAndNotifiesReload() throws {
        var createdPlayers = 0
        let engine = TVAudioEngine(managesSystemPlayback: false) {
            createdPlayers += 1
            return AVPlayer()
        }
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("TVMediaReset-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let wavURL = tempDir.appendingPathComponent("tone.wav")
        try Self.makeSilentWAV(durationSeconds: 2).write(to: wavURL)
        engine.load(url: wavURL, title: "Track", artist: "Artist", album: "Album", duration: 2)
        let oldPlayerID = ObjectIdentifier(engine.displayPlayer)
        let oldSFBID = ObjectIdentifier(engine.sfb)

        var resetCallbacks: [(shouldResume: Bool, position: Double)] = []
        engine.onMediaServicesReset = { shouldResume, position in
            resetCallbacks.append((shouldResume, position))
        }

        engine.handleMediaServicesReset()

        XCTAssertEqual(createdPlayers, 2, "handleMediaServicesReset must construct a fresh AVPlayer")
        XCTAssertNotEqual(ObjectIdentifier(engine.displayPlayer), oldPlayerID)
        XCTAssertNotEqual(ObjectIdentifier(engine.sfb), oldSFBID)
        XCTAssertFalse(engine.hasPreparedAudio)
        XCTAssertEqual(resetCallbacks.count, 1)
    }

    @MainActor
    func testMediaServicesResetNotifiesOwnedExternalPlaybackAndRebuildsPausedMedley() async throws {
        let engine = TVAudioEngine(managesSystemPlayback: false)
        var resetEvents: [(shouldResume: Bool, position: Double)] = []
        engine.onMediaServicesReset = { shouldResume, position in
            resetEvents.append((shouldResume, position))
        }
        let noopTransport = TVAudioEngine.ExternalTransport(pause: {}, resume: {}, seek: { _ in }, stop: {})

        // External playback that does NOT own the audio session (Apple Music / MusicKit) skips reload.
        engine.beginExternalPlayback(duration: 90, transport: noopTransport, ownsAudioSession: false)
        engine.updateExternalPlayback(currentTime: 20, duration: 90, isPlaying: true, status: .playing, spectrum: [])
        engine.handleMediaServicesReset()
        XCTAssertTrue(resetEvents.isEmpty, "MusicKit external playback must not trigger TVAudioEngine reload")

        // External playback that DOES own the audio session (TVMedleyPlayback) must trigger reload even when paused.
        engine.beginExternalPlayback(duration: 90, transport: noopTransport, ownsAudioSession: true)
        engine.updateExternalPlayback(currentTime: 18, duration: 90, isPlaying: false, status: .paused, spectrum: [])
        engine.handleMediaServicesReset()
        XCTAssertEqual(resetEvents.count, 1)
        XCTAssertEqual(resetEvents[0].shouldResume, false)
        XCTAssertEqual(resetEvents[0].position, 18, accuracy: 0.001)

        // End-to-end paused medley recovery through TVStore: handleMediaServicesReset rebuilds fresh decks.
        let env = try await Self.makeStoreFixture()
        defer { env.cleanup() }
        let store = env.store
        XCTAssertTrue(store.playMedley(songIDs: [env.song.id]))
        XCTAssertTrue(store.isMedleyActive)
        XCTAssertTrue(store.engine.isExternallyDriven)
        XCTAssertTrue(store.engine.externalOwnsAudioSession)
        store.engine.pause()
        let requestIDBefore = try XCTUnwrap(store.activePlaybackRequestID)

        store.engine.handleMediaServicesReset()

        XCTAssertTrue(store.isMedleyActive)
        XCTAssertNotEqual(store.activePlaybackRequestID, requestIDBefore, "Paused medley must rebuild fresh decks on reset")
        XCTAssertTrue(store.engine.isExternallyDriven)
        XCTAssertFalse(store.engine.isPlaying, "Paused medley must remain paused after rebuild")
    }

    // MARK: - TV-13: TVS3Lister.fetchPage uses StreamResolverHTTPTransport

    func testS3ListerRoutesThroughStreamResolverHTTPTransportAndEnforcesByteCap() async throws {
        final class OversizedS3Protocol: URLProtocol, @unchecked Sendable {
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                guard let url = request.url else { return }
                let oversizedLength = TVS3Lister.maximumListResponseBytes + 1_024
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "application/xml",
                        "Content-Length": String(oversizedLength),
                    ]
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(repeating: 0x20, count: 1_024))
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OversizedS3Protocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let source = MusicSource(
            id: "s3-test-\(UUID().uuidString)",
            name: "S3",
            type: .s3,
            host: "s3.example.invalid",
            useSsl: true,
            basePath: "bucket"
        )
        let credential = SourceCredential(username: "AKIAEXAMPLE", password: "SECRETKEY")
        let lister = try XCTUnwrap(TVS3Lister(source: source, credential: credential, session: session))

        do {
            _ = try await lister.list("/")
            XCTFail("Oversized S3 response must be rejected by StreamResolverHTTPTransport maximumBytes")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .dataLengthExceedsMaximum)
        }
    }

    // MARK: - TV-14: RadioLiveStreamSource cleartext HTTP consent on tvOS

    @MainActor
    func testRadioLiveStreamSourceRequiresCleartextConsentOnTVOSForSourceBackedOrAuthHeaders() async throws {
        let publicHTTP = URL(string: "http://[::ffff:127.0.0.1]:19999/live.flac")!
        let lanHTTP = URL(string: "http://192.168.1.25:8080/live.flac")!
        let publicHTTPS = URL(string: "https://example.invalid/live.flac")!

        XCTAssertTrue(RadioLiveStreamSource.requiresTVOSCleartextConsent(
            url: publicHTTP, requiresCleartextConsent: true, headers: [:]
        ))
        XCTAssertTrue(RadioLiveStreamSource.requiresTVOSCleartextConsent(
            url: publicHTTP, requiresCleartextConsent: false, headers: ["Authorization": "Bearer secret"]
        ))
        XCTAssertFalse(RadioLiveStreamSource.requiresTVOSCleartextConsent(
            url: publicHTTP, requiresCleartextConsent: false, headers: ["Icy-MetaData": "1"]
        ))
        XCTAssertFalse(RadioLiveStreamSource.requiresTVOSCleartextConsent(
            url: lanHTTP, requiresCleartextConsent: true, headers: ["Authorization": "Bearer secret"]
        ))
        XCTAssertFalse(RadioLiveStreamSource.requiresTVOSCleartextConsent(
            url: publicHTTPS, requiresCleartextConsent: true, headers: ["Authorization": "Bearer secret"]
        ))

        // URL userinfo and sensitive auth query parameters on public HTTP require consent; benign query params do not.
        XCTAssertTrue(RadioLiveStreamSource.requiresTVOSCleartextConsent(
            url: URL(string: "http://alice:secret@1.1.1.1:8000/live.flac")!,
            requiresCleartextConsent: false, headers: [:]
        ))
        XCTAssertTrue(RadioLiveStreamSource.requiresTVOSCleartextConsent(
            url: URL(string: "http://1.1.1.1:8000/live.flac?api_key=abc123")!,
            requiresCleartextConsent: false, headers: [:]
        ))
        XCTAssertTrue(RadioLiveStreamSource.requiresTVOSCleartextConsent(
            url: URL(string: "http://1.1.1.1:8000/live.flac?X-Plex-Token=xyz")!,
            requiresCleartextConsent: false, headers: [:]
        ))
        XCTAssertTrue(RadioLiveStreamSource.requiresTVOSCleartextConsent(
            url: URL(string: "http://1.1.1.1:8000/live.flac?u=alice&t=hash&s=salt")!,
            requiresCleartextConsent: false, headers: [:]
        ))
        XCTAssertFalse(RadioLiveStreamSource.requiresTVOSCleartextConsent(
            url: URL(string: "http://1.1.1.1:8000/live.flac?format=flac&t=1700000000&p=128")!,
            requiresCleartextConsent: false, headers: [:]
        ))

        let wrappedAuthError = NSError(
            domain: AVFoundationErrorDomain,
            code: -11800,
            userInfo: [NSUnderlyingErrorKey: URLError(.userAuthenticationRequired)]
        )
        XCTAssertTrue(TVRemoteFailureText.isUserAuthenticationRefusal(URLError(.userAuthenticationRequired)))
        XCTAssertTrue(TVRemoteFailureText.isUserAuthenticationRefusal(wrappedAuthError))
        XCTAssertFalse(TVRemoteFailureText.isUserAuthenticationRefusal(URLError(.timedOut)))

        let trustStore = TVServerCertificateTrustStore.shared
        let endpoint = try XCTUnwrap(NetworkEndpointIdentity(url: publicHTTP)?.key)
        let key = "primuse.tv.insecure-http-endpoints.v1"
        let previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }

        let source = RadioLiveStreamSource(
            url: publicHTTP,
            headers: ["Authorization": "Bearer secret"],
            allowsAnyFormat: true,
            requiresCleartextConsent: true
        )
        let prepareTask = Task { try await source.prepare() }

        let deadline = ContinuousClock.now + .seconds(2)
        while trustStore.pendingInsecureHTTPRequest?.endpoint != endpoint, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(trustStore.pendingInsecureHTTPRequest?.endpoint, endpoint)
        trustStore.resolvePendingInsecureHTTPRequest(approved: false)

        do {
            _ = try await prepareTask.value
            XCTFail("Denied cleartext HTTP radio stream must not connect")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .userAuthenticationRequired)
        }

        // Denied consent on live radio must NOT trigger decoded fallback or auto-reconnect loop.
        let radioDir = FileManager.default.temporaryDirectory.appendingPathComponent("TVRadioRefusal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: radioDir, withIntermediateDirectories: true)
        let radioDefaultsName = radioDir.lastPathComponent
        let radioDefaults = try XCTUnwrap(UserDefaults(suiteName: radioDefaultsName))
        let store = TVStore(
            sourcesStore: SourcesStore(storageDirectoryURL: radioDir),
            library: MusicLibrary(storageDirectory: radioDir),
            defaults: radioDefaults,
            sessionStore: PlaybackSessionStore(url: radioDir.appendingPathComponent("session.json"))
        )
        defer {
            store.cancelRadioReconnect()
            store.engine.stop()
            radioDefaults.removePersistentDomain(forName: radioDefaultsName)
        }
        let station = RadioStation(
            id: "radio-refusal-\(UUID().uuidString)",
            name: "Auth Radio",
            streamURL: "http://[::ffff:127.0.0.1]:19999/live.flac?token=secret",
            streamFormat: .flac
        )
        store.radioStations = [station]
        store.isLiveRadio = true
        store.currentRadioStationID = station.id
        store.activePlaybackRequestID = UUID()
        store.engine.loadLiveRadio(
            url: URL(string: station.streamURL)!,
            headers: [:],
            title: station.name,
            subtitle: "Live",
            format: "FLAC",
            streamFormat: .flac,
            isSourceBacked: true
        )
        let decodedPromptDeadline = ContinuousClock.now + .seconds(2)
        while trustStore.pendingInsecureHTTPRequest?.endpoint != endpoint, ContinuousClock.now < decodedPromptDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(trustStore.pendingInsecureHTTPRequest?.endpoint, endpoint)
        trustStore.resolvePendingInsecureHTTPRequest(approved: false)

        let failDeadline = ContinuousClock.now + .seconds(2)
        while !store.engine.lastFailureWasUserRefusal, ContinuousClock.now < failDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(store.engine.lastFailureWasUserRefusal)
        XCTAssertEqual(store.radioReconnectAttempt, 0)
        XCTAssertNil(store.radioReconnectTask, "Explicit cleartext refusal must not schedule auto-reconnect")

        // Native AVPlayer item failure with wrapped userAuthenticationRequired skips decoded fallback & reconnect.
        let nativeStation = RadioStation(
            id: "radio-native-refusal-\(UUID().uuidString)",
            name: "Native Auth Radio",
            streamURL: "http://example.invalid/live",
            streamFormat: .automatic
        )
        store.radioStations = [nativeStation]
        store.currentRadioStationID = nativeStation.id
        store.activePlaybackRequestID = UUID()
        store.engine.loadLiveRadio(
            url: URL(string: nativeStation.streamURL)!,
            headers: ["Authorization": "Bearer secret"],
            title: nativeStation.name,
            subtitle: "Live",
            format: "Auto",
            streamFormat: .automatic,
            isSourceBacked: true
        )
        store.engine.handleObservedItemFailure(error: wrappedAuthError)
        XCTAssertTrue(store.engine.lastFailureWasUserRefusal)
        if case .failed = store.engine.status {} else {
            XCTFail("Native user refusal must fail immediately without falling back to decoded transport")
        }
        XCTAssertEqual(store.radioReconnectAttempt, 0)
        XCTAssertNil(store.radioReconnectTask, "Native user refusal must not schedule auto-reconnect")

        // Positive control: a non-refusal failure still schedules radio reconnect as expected.
        store.engine.loadLiveRadio(
            url: URL(string: "https://example.invalid/live.aac")!,
            headers: [:],
            title: nativeStation.name,
            subtitle: "Live",
            format: "AAC",
            streamFormat: .aac,
            isSourceBacked: false
        )
        store.engine.handleObservedItemFailure(error: URLError(.timedOut))
        XCTAssertFalse(store.engine.lastFailureWasUserRefusal)
        XCTAssertNotNil(store.radioReconnectTask, "Transient network failure should still schedule radio reconnect")
        store.cancelRadioReconnect(resetAttempt: true)
    }

    // MARK: - TV-24: Metadata edit lyrics refresh preserves per-song track selection & romanization lines

    @MainActor
    func testRefreshNowPlayingAfterMetadataEditPreservesPerSongTrackSelectionAndRomanizationInput() async throws {
        let env = try await Self.makeStoreFixture()
        defer { env.cleanup() }
        let song = env.song
        let store = env.store
        XCTAssertTrue(store.playResolvedQueue(songIDs: [song.id], shuffled: false))
        store.engine.stop()
        store.nowPlaying.songID = song.id

        let lyrics = [
            LyricLine(
                timestamp: 1.0,
                text: "Original line",
                manualTranslation: LyricManualTranslation(
                    id: "alt-primary-en",
                    text: "Alternate primary line",
                    languageCode: "en",
                    source: .embeddedField,
                    kind: .replacement
                )
            ),
        ]

        let replacementTrackID = try XCTUnwrap(
            LyricTrackSelectionPolicy.catalog(for: lyrics).replacementTracks.first?.id
        )
        let defaultPresentation = TVLyricsTranslationController.presentation(lyrics, songID: nil)
        XCTAssertEqual(defaultPresentation.lines.map(\.text), ["Original line"])

        LyricsTrackSelectionStore.shared.selectReplacement(replacementTrackID, forSongID: song.id)
        defer { LyricsTrackSelectionStore.shared.selectReplacement(nil, forSongID: song.id) }

        let expected = TVLyricsTranslationController.presentation(lyrics, songID: song.id)
        XCTAssertEqual(expected.lines.map(\.text), ["Alternate primary line"])

        store.refreshNowPlayingAfterMetadataEdit(song, lyrics: lyrics)

        XCTAssertEqual(store.lyrics.map(\.text), ["Alternate primary line"])
        XCTAssertEqual(
            TVLyricsRomanizationController.shared.lastLoadedLinesForTesting?.map(\.text),
            ["Alternate primary line"]
        )
    }

    // MARK: - TV-25: TVSiriVocabularyRefresher indexes radio & RSS podcasts when catalog reader is nil

    @MainActor
    func testSiriVocabularyRefresherPublishesRadioAndRSSPodcastsWithoutCatalogReader() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TVSiriVocab-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaultsName = directory.lastPathComponent
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        let sources = SourcesStore(storageDirectoryURL: directory)
        let library = MusicLibrary(storageDirectory: directory)
        let store = TVStore(
            sourcesStore: sources,
            library: library,
            defaults: defaults,
            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json"))
        )
        defer {
            store.engine.stop()
            defaults.removePersistentDomain(forName: defaultsName)
        }

        let station = RadioStation(
            id: "radio-\(UUID().uuidString)",
            name: "Midnight Jazz FM",
            streamURL: "https://jazz.example.invalid/live"
        )
        store.radioStations = [station]
        let podcast = PodcastShow(
            id: "pod-\(UUID().uuidString)",
            feedURL: URL(string: "https://pod.example.invalid/rss.xml")!,
            title: "Design Matters",
            subscribedAt: Date()
        )

        var catalogAvailable = false
        let transientReadFailure = OSAllocatedUnfairLock(initialState: false)
        var publications: [(shows: [String], books: [String]?)] = []
        let refresher = TVSiriVocabularyRefresher(
            settleDelay: .zero,
            isAuthorized: { true },
            catalogReaderProvider: { store in catalogAvailable ? store.readableCatalogReader : nil },
            readCatalog: { _, _, subscriptions in
                if transientReadFailure.withLock({ $0 }) { return nil }
                return TVSiriVocabularyRefresher.Lists(
                    books: ["Book One"],
                    shows: subscriptions.map(\.title) + ["Local Library Show"]
                )
            },
            publish: { shows, books in
                publications.append((shows, books))
            }
        )

        refresher.refresh(store: store, subscriptions: [podcast])
        let deadline = ContinuousClock.now + .seconds(2)
        while publications.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(publications.count, 1)
        XCTAssertTrue(publications[0].shows.contains("Design Matters"))
        XCTAssertTrue(publications[0].shows.contains("Midnight Jazz FM"))
        XCTAssertNil(publications[0].books, "Standalone publish must not wipe audiobook vocabulary")

        // Once catalog becomes readable, a subsequent refresh runs full catalog publication.
        await library.whenReady()
        catalogAvailable = true
        refresher.refresh(store: store, subscriptions: [podcast])
        let fullDeadline = ContinuousClock.now + .seconds(2)
        while publications.count < 2, ContinuousClock.now < fullDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(publications.count, 2)
        XCTAssertEqual(publications[1].books, ["Book One"])
        XCTAssertTrue(publications[1].shows.contains("Local Library Show"))

        // A transient catalog read failure after full publication must NOT overwrite .mediaShowTitle with RSS-only titles.
        transientReadFailure.withLock { $0 = true }
        let extraStation = RadioStation(
            id: "radio-extra-\(UUID().uuidString)",
            name: "Ambient Night FM",
            streamURL: "https://ambient.example.invalid/live"
        )
        store.radioStations = [station, extraStation]
        refresher.refresh(store: store, subscriptions: [podcast])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(
            publications.count, 2,
            "Transient catalog read error when applied != nil must not overwrite local library podcast shows"
        )
    }

    // MARK: - TV-26: TVPlayMediaIntentHandler podcastshow namespace dispatch

    @MainActor
    func testPlayMediaIntentHandlerDispatchesUntypedPodcastShowIdentifier() async throws {
        XCTAssertTrue(TVPlayMediaIntentHandler.containsPodcastShowIdentifier(["podcastshow:abc"]))
        XCTAssertFalse(TVPlayMediaIntentHandler.containsPodcastShowIdentifier(["radio:abc", "audiobook:def"]))

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TVSiriPodcast-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaultsName = directory.lastPathComponent
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        let sources = SourcesStore(storageDirectoryURL: directory)
        let source = MusicSource(id: "pod-src-\(UUID().uuidString)", name: "Local", type: .local)
        try sources.addDurably(source)
        let episode = Song(
            id: "pod-ep-\(UUID().uuidString)",
            title: "Episode 1",
            albumTitle: "Science Weekly",
            artistName: "Host",
            duration: 600,
            fileFormat: .mp3,
            filePath: "/Podcasts/Science Weekly/ep1.mp3",
            sourceID: source.id
        )
        SpokenWordStore.shared.setKind(.podcast, forSongIDs: [episode.id])
        defer { SpokenWordStore.shared.setKind(nil, forSongIDs: [episode.id]) }
        let library = MusicLibrary(storageDirectory: directory)
        library.addSongs([episode])
        await library.waitForPendingIndex()
        let store = TVStore(
            sourcesStore: sources,
            library: library,
            defaults: defaults,
            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json"))
        )
        store.reload(reloadLibrary: false, migrateLegacyIDs: false)
        await library.waitForCatalogMirror()
        defer {
            store.engine.stop()
            defaults.removePersistentDomain(forName: defaultsName)
        }

        let showID = try XCTUnwrap(library.localPodcastShowID(forSongID: episode.id))
        let item = INMediaItem(
            identifier: "podcastshow:library-show:\(showID)",
            title: "Science Weekly",
            type: .unknown,
            artwork: nil
        )
        let intent = INPlayMediaIntent(
            mediaItems: [item],
            mediaContainer: nil,
            playShuffled: false,
            playbackRepeatMode: .unknown,
            resumePlayback: false,
            playbackQueueLocation: .now,
            playbackSpeed: nil,
            mediaSearch: nil
        )
        let handler = TVPlayMediaIntentHandler(store: store)
        let code: INPlayMediaIntentResponseCode = await withCheckedContinuation { continuation in
            handler.handle(intent: intent) { response in
                continuation.resume(returning: response.code)
            }
        }
        XCTAssertEqual(code, .success)
    }

    // MARK: - TV-27 + SU-13 (tvOS) + TV-28: Karaoke session restart, mic server recovery, pitchHistory prune

    @MainActor
    func testKaraokeSessionRestartMicServerRecoveryAndBackwardsSeekPitchPrune() async throws {
        let env = try await Self.makeStoreFixture()
        defer { env.cleanup() }
        let store = env.store
        let session = TVKaraokeSession(store: store, defaults: env.defaults)
        defer { session.stop() }

        // SU-13 (tvOS): session can restart cleanly after stop() (re-onAppear after onDisappear).
        session.start()
        XCTAssertTrue(session.isActive)
        session.stop()
        XCTAssertFalse(session.isActive)
        session.start()
        XCTAssertTrue(session.isActive)

        // TV-27: TVKaraokeMicServer restarts from .idle after stop().
        session.micServer.stop()
        XCTAssertEqual(session.micServer.state, .idle)
        session.micServer.restartIfNeeded()
        let deadline = ContinuousClock.now + .seconds(2)
        while session.micServer.state == .idle, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertNotEqual(session.micServer.state, .idle)

        // TV-28: receive(sung:) prunes future pitchHistory points after backwards seek.
        let wavURL = env.directory.appendingPathComponent("long.wav")
        try Self.makeSilentWAV(durationSeconds: 120).write(to: wavURL)
        store.engine.load(url: wavURL, title: "Song", artist: "Artist", album: "Album", duration: 120)
        _ = store.engine.play()
        store.engine.seek(to: 100)
        session.micServer.onReading?(60.0)
        XCTAssertFalse(session.pitchHistory.isEmpty)
        XCTAssertGreaterThan(session.pitchHistory.last?.time ?? 0, 90)

        store.engine.seek(to: 20)
        session.micServer.onReading?(64.0)
        XCTAssertEqual(session.pitchHistory.count, 1)
        XCTAssertLessThan(session.pitchHistory[0].time, 25)
    }

    // MARK: - Helpers

    @MainActor
    private struct StoreFixture {
        let directory: URL
        let defaultsName: String
        let defaults: UserDefaults
        let sources: SourcesStore
        let library: MusicLibrary
        let store: TVStore
        let song: Song

        func cleanup() {
            store.engine.stop()
            defaults.removePersistentDomain(forName: defaultsName)
        }
    }

    @MainActor
    private static func makeStoreFixture() async throws -> StoreFixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TVWaveF5-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaultsName = directory.lastPathComponent
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        let sources = SourcesStore(storageDirectoryURL: directory)
        let source = MusicSource(id: "src-\(UUID().uuidString)", name: "Fixture", type: .local)
        try sources.addDurably(source)
        let song = Song(
            id: "song-\(UUID().uuidString)",
            title: "Sample",
            albumTitle: "Album",
            artistName: "Artist",
            duration: 180,
            fileFormat: .wav,
            filePath: "/Sample.wav",
            sourceID: source.id
        )
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        library.addSongs([song])
        await library.waitForPendingIndex()
        let store = TVStore(
            sourcesStore: sources,
            library: library,
            defaults: defaults,
            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json"))
        )
        store.reload(reloadLibrary: false, migrateLegacyIDs: false)
        return StoreFixture(
            directory: directory,
            defaultsName: defaultsName,
            defaults: defaults,
            sources: sources,
            library: library,
            store: store,
            song: song
        )
    }

    private static func makeSilentWAV(durationSeconds: Int) -> Data {
        let sampleRate: UInt32 = 8_000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let dataSize = UInt32(durationSeconds) * sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        var data = Data()
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append("RIFF".data(using: .ascii)!)
        appendLE(UInt32(36) + dataSize)
        data.append("WAVEfmt ".data(using: .ascii)!)
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8))
        appendLE(channels * (bitsPerSample / 8))
        appendLE(bitsPerSample)
        data.append("data".data(using: .ascii)!)
        appendLE(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }
}
#endif
