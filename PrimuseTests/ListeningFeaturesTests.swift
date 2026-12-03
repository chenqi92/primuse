import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import MediaPlayer
import Network
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

/// App-side behaviour of the audiobook, medley, suggestion and batch-edit
/// features. The pure policies behind them are covered in PrimuseKitTests;
/// these check the wiring into the player, the stores and the library.
@MainActor
final class ListeningFeaturesTests: XCTestCase {
    func testBookCacheRemovalIncludesPartialChaptersAndPreservesOtherBooksAndOriginals() async throws {
        let source = MusicSource(id: UUID().uuidString, name: "Book cache fixture", type: .navidrome)
        let localSource = MusicSource(id: UUID().uuidString, name: "Local book fixture", type: .local)
        let original = makeDirectory().appendingPathComponent("chapter.flac")
        try Data(repeating: 3, count: 128).write(to: original)
        let chapters = ["downloaded", "partial", "uncached", "local"].map { name in
            Song(id: UUID().uuidString, title: name, albumTitle: "Cache removal book",
                 fileFormat: .flac, filePath: name == "local" ? original.path : "/book/\(name).flac",
                 sourceID: name == "local" ? localSource.id : source.id, fileSize: 128)
        }
        let other = Song(id: UUID().uuidString, title: "Other book", fileFormat: .flac,
                         filePath: "/other/chapter.flac", sourceID: source.id, fileSize: 128)
        let manager = SourceManager(sourcesProvider: { [source, localSource] })
        defer {
            manager.deleteSourceCaches(sourceID: source.id)
            manager.deleteSourceCaches(sourceID: localSource.id)
        }
        let deadline = Date().addingTimeInterval(3)
        while !(await manager.prepareAutomaticOfflineDownload(song: chapters[0], forceRedownload: false)) {
            guard Date() < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(20))
        }
        let completeURL = manager.cacheURL(for: chapters[0])
        let completePath = source.id + "/" + completeURL.lastPathComponent
        try Data(repeating: 7, count: 128).write(to: completeURL)
        let pinned = await AudioCacheManager.shared.pin(path: completePath, byteCount: 128)
        XCTAssertTrue(pinned)
        let downloadURL = try XCTUnwrap(AudioCacheManager.shared.downloadStore.fileURL(for: completePath, kind: .original))
        let partialURL = URL(fileURLWithPath: manager.cacheURL(for: chapters[1]).path + ".partial")
        try Data(repeating: 8, count: 64).write(to: partialURL)
        let otherURL = manager.cacheURL(for: other)
        try Data(repeating: 9, count: 128).write(to: otherURL)

        let defaults = try makeDefaults()
        let coordinator = AlwaysDownloadCoordinator(
            library: MusicLibrary(storageDirectory: makeDirectory()),
            sourcesStore: SourcesStore(storageDirectoryURL: makeDirectory()),
            sourceManager: manager, player: try makePlayer(), defaults: defaults
        )
        let book = try XCTUnwrap(SpokenWordBookGrouping.books(from: chapters.map { SpokenWordBookItem(song: $0) }).first)
        coordinator.setEnabled(true, forBook: book.id, title: book.title, songIDs: chapters.map(\.id))
        coordinator.setEnabled(true, forBook: "other-book", title: "Other book", songIDs: [other.id])

        SpokenWordBookSupport.removeAllCaches(book, songs: chapters, sourceManager: manager, coordinator: coordinator)

        XCTAssertFalse(coordinator.isEnabled(forBook: book.id))
        XCTAssertTrue(coordinator.isEnabled(forBook: "other-book"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: completeURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloadURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: partialURL.path))
        XCTAssertEqual(try Data(contentsOf: otherURL), Data(repeating: 9, count: 128))
        XCTAssertEqual(try Data(contentsOf: original), Data(repeating: 3, count: 128))
        for chapter in chapters {
            XCTAssertEqual(manager.offlineAudioSnapshot(for: chapter).state, .notCached)
        }
        // The removal marker also prevents another automatic owner from restoring these chapters.
        let repinned = await AudioCacheManager.shared.pin(
            path: completePath, byteCount: 128, forPlaylistIDs: ["other-playlist"]
        )
        XCTAssertFalse(repinned)
        // Repeating the action with automatic download already off is harmless.
        SpokenWordBookSupport.removeAllCaches(book, songs: chapters, sourceManager: manager, coordinator: coordinator)
        for chapter in chapters {
            let url = manager.cacheURL(for: chapter)
            await AudioCacheManager.shared.removeEntry(path: chapter.sourceID + "/" + url.lastPathComponent)
        }
    }

    func testAlternatePodcastVideoUsesItsOwnURLAndSpokenWordPreference() throws {
        let audioURL = URL(string: "https://audio.example.com/episode.mp3")!
        let audioCDN = URL(string: "https://audio-cdn.example.com/resolved.mp3")!
        let videoURL = URL(string: "https://video.example.com/episode.m3u8")!
        let episode = PodcastEpisode(id: "podcast:" + UUID().uuidString, showID: "alternate-show",
            guid: "alternate", title: "Alternate video", enclosureURL: audioURL,
            enclosureType: "audio/mpeg", videoURL: videoURL, videoType: "application/vnd.apple.mpegurl",
            firstSeenAt: Date())
        let song = PodcastPlaybackSong.song(for: episode, show: nil)
        let player = AudioPlayerService(
            playbackSettings: PlaybackSettingsStore(defaults: try makeDefaults()),
            playbackSessionStore: PlaybackSessionStore(url: makeDirectory().appendingPathComponent("session.json"))
        )
        let previous = UserDefaults.standard.object(forKey: SpokenWordVideoPolicy.preferenceKey)
        defer {
            player.currentSong = nil
            player.stop()
            PodcastEnclosureProbeCache.shared.invalidate(episodeID: song.id)
            UserDefaults.standard.set(previous, forKey: SpokenWordVideoPolicy.preferenceKey)
        }
        PodcastEnclosureProbeCache.shared.store(.init(finalURL: audioCDN, totalLength: 1_000,
            supportsRange: true, probedAt: Date()), forEpisodeID: song.id)
        player.setShowsSpokenWordVideo(true)
        player.currentSong = song
        XCTAssertTrue(player.usesVideoPipeline(for: song))
        XCTAssertTrue(player.offersSpokenWordVideoToggle)
        XCTAssertTrue(player.spokenWordVideoSupportsAudioOnly(song))
        XCTAssertEqual(player.resolvedPodcastVideoURL(for: song), videoURL)
        XCTAssertEqual(player.resolvedPodcastURL(for: song), audioCDN)
        player.spokenWordVideoFailedSongID = song.id
        XCTAssertFalse(player.usesVideoPipeline(for: song), "A failed alternate video must fall back to its audio enclosure")
        player.currentSong = nil
        player.spokenWordVideoFailedSongID = nil
        player.setShowsSpokenWordVideo(false)
        player.currentSong = song
        XCTAssertFalse(player.usesVideoPipeline(for: song))
        XCTAssertTrue(player.offersSpokenWordVideoToggle)
    }

    func testLiveVideoPodcastPreviewPlaysFramesAndKeepsPositionAcrossAudioSwitches() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let feedAddress = environment["PRIMUSE_VIDEO_PODCAST_FEED_URL"], !feedAddress.isEmpty else {
            throw XCTSkip("Set PRIMUSE_VIDEO_PODCAST_FEED_URL to opt into real network playback")
        }
        let feedURL = try XCTUnwrap(URL(string: feedAddress))
        XCTAssertTrue(["https", "http"].contains(feedURL.scheme ?? ""))
        XCTAssertTrue(PodcastAvailabilityService.shared.allowsCustomFeeds,
                      "Use PRIMUSE_DEBUG_PODCAST_STOREFRONT=USA for a feed preview")
        let title = environment["PRIMUSE_VIDEO_PODCAST_EPISODE_TITLE"] ?? "Apple Event — September 9"
        let store = PodcastStore(defaults: try makeDefaults(), directory: makeDirectory())
        let show = try await store.preview(feedURL: feedURL)
        var episode = try XCTUnwrap(store.episodes(forShowID: show.id).first { $0.title == title },
                                    "The live feed must contain the requested episode: \(title)")
        XCTAssertTrue(episode.playsAsVideo)
        XCTAssertNotNil(episode.videoPlaybackURL)
        XCTAssertTrue(store.subscribedShows.isEmpty)
        XCTAssertFalse(store.isSubscribed(show.id))
        // Clearing progress keeps a sync tombstone; reuse one reserved ID instead of growing one per run.
        episode.id = "podcast:live-video-playback-validation"

        let player = AudioPlayerService(
            playbackSettings: PlaybackSettingsStore(defaults: try makeDefaults()),
            playbackSessionStore: PlaybackSessionStore(url: makeDirectory().appendingPathComponent("session.json"))
        )
        let defaults = UserDefaults.standard
        let savedPreferences = [SpokenWordVideoPolicy.preferenceKey, "primuse.spokenWord.selectedItem.v1"]
            .map { (key: $0, value: defaults.object(forKey: $0)) }
        let previousHistorySuspension = PlayHistoryStore.shared.isRecordingSuspended
        let previousScrobblingSuspension = ScrobbleService.shared.isSuspended
        let previousPositionSuppression = PodcastPlaybackState.shared.positionSaveSuppressedEpisodeID
        let previousOutroEpisode = PodcastPlaybackState.shared.outroHandledEpisodeID
        PlayHistoryStore.shared.isRecordingSuspended = true
        ScrobbleService.shared.isSuspended = true
        PodcastPlaybackState.shared.positionSaveSuppressedEpisodeID = episode.id
        defer {
            player.pause()
            player.stop()
            let progress = SpokenWordStore.shared
            progress.clearPosition(forSongID: episode.id)
            progress.markFinished(false, songIDs: [episode.id])
            progress.persistLocally()
            XCTAssertNil(progress.positions[episode.id], "Live playback must not leave resumable test progress")
            XCTAssertFalse(progress.isFinished(songID: episode.id))
            PodcastEnclosureProbeCache.shared.invalidate(episodeID: episode.id)
            PodcastPlaybackState.shared.positionSaveSuppressedEpisodeID = previousPositionSuppression
            PodcastPlaybackState.shared.outroHandledEpisodeID = previousOutroEpisode
            for preference in savedPreferences { defaults.set(preference.value, forKey: preference.key) }
            PlayHistoryStore.shared.isRecordingSuspended = previousHistorySuspension
            ScrobbleService.shared.isSuspended = previousScrobblingSuspension
        }

        func waitFor(_ stage: String, timeout: TimeInterval = 45, until condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(timeout)
            while !condition() {
                guard Date() < deadline else {
                    let details = "\(stage): playing=\(player.isPlaying), loading=\(player.isLoading), "
                        + "video=\(player.isSpokenWordVideoShown), time=\(player.currentTime), "
                        + "error=\(player.lastPlaybackError ?? String(describing: player.activeSystemMediaPlayer?.currentItem?.error))"
                    throw LivePodcastPlaybackFailure(description: details)
                }
                try await Task.sleep(for: .milliseconds(100))
            }
        }

        func assertPlayingVideoAndCaptureFrame(_ stage: String) async throws {
            try await waitFor("\(stage) ready and playing") {
                player.isSpokenWordVideoShown && !player.isLoading
                    && player.pendingSpokenWordResumeSongID == nil
                    && player.musicVideoPlayer?.currentItem?.status == .readyToPlay
                    && player.musicVideoPlayer?.timeControlStatus == .playing
            }
            let videoPlayer = try XCTUnwrap(player.musicVideoPlayer)
            let item = try XCTUnwrap(videoPlayer.currentItem)
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ])
            item.add(output)
            defer { item.remove(output) }
            var frame: CVPixelBuffer?
            try await waitFor("\(stage) decoded frame") {
                let time = videoPlayer.currentTime()
                guard output.hasNewPixelBuffer(forItemTime: time) else { return false }
                frame = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil)
                return frame != nil
            }
            let pixels = try XCTUnwrap(frame)
            XCTAssertGreaterThan(CVPixelBufferGetWidth(pixels), 100)
            XCTAssertGreaterThan(CVPixelBufferGetHeight(pixels), 100)
            let image = CIImage(cvPixelBuffer: pixels)
            let rendered = try XCTUnwrap(CIContext().createCGImage(image, from: image.extent))
            let attachment = XCTAttachment(image: UIImage(cgImage: rendered))
            attachment.name = "\(stage) at \(String(format: "%.2f", videoPlayer.currentTime().seconds))s"
            attachment.lifetime = .keepAlways
            add(attachment)
            let videoStart = videoPlayer.currentTime().seconds
            let reportedStart = player.currentTime
            try await waitFor("\(stage) video and player clocks advance", timeout: 15) {
                videoPlayer.currentTime().seconds >= videoStart + 1
                    && player.currentTime >= reportedStart + 1
            }
        }

        player.setShowsSpokenWordVideo(true)
        let playbackStart = Task { await player.playPodcast(episode, from: 30) }
        defer { playbackStart.cancel() }
        try await assertPlayingVideoAndCaptureFrame("Initial video")
        XCTAssertGreaterThanOrEqual(player.currentTime, 29)
        XCTAssertEqual(player.currentSong?.id, episode.id)
        XCTAssertTrue(player.offersSpokenWordVideoToggle)
        XCTAssertNil(player.spokenWordVideoFailedSongID)

        let videoPosition = player.currentTime
        player.setShowsSpokenWordVideo(false)
        try await waitFor("Audio transport starts at saved position") {
            !player.isSpokenWordVideoShown && player.isPlaying && !player.isLoading
                && player.pendingSpokenWordResumeSongID == nil
                && (player.audioEngine.isActuallyPlaying
                    || (player.isSystemAudioPlaybackActive && player.activeSystemMediaPlayer?.timeControlStatus == .playing))
        }
        XCTAssertGreaterThanOrEqual(player.currentTime, videoPosition - 1)
        XCTAssertLessThanOrEqual(player.currentTime, videoPosition + 6)
        if !PodcastPlaybackSong.hasSeparateVideo(player.currentSong) {
            XCTAssertTrue(player.isSystemAudioPlaybackActive)
            let audioAsset = try XCTUnwrap(player.activeSystemMediaPlayer?.currentItem?.asset as? AVURLAsset)
            XCTAssertEqual(audioAsset.url, player.resolvedPodcastURL(for: try XCTUnwrap(player.currentSong)))
        }
        let audioPosition = player.currentTime
        try await waitFor("Audio clock advances", timeout: 15) { player.currentTime >= audioPosition + 1 }

        let resumedPosition = player.currentTime
        player.setShowsSpokenWordVideo(true)
        try await waitFor("Video transport resumes at saved position") {
            player.isSpokenWordVideoShown && !player.isLoading
                && player.pendingSpokenWordResumeSongID == nil
                && player.musicVideoPlayer?.currentItem?.status == .readyToPlay
                && player.musicVideoPlayer?.timeControlStatus == .playing
        }
        XCTAssertGreaterThanOrEqual(player.currentTime, resumedPosition - 1)
        XCTAssertLessThanOrEqual(player.currentTime, resumedPosition + 6)
        try await assertPlayingVideoAndCaptureFrame("Video after audio switch")
        XCTAssertEqual(player.currentSong?.id, episode.id)
        XCTAssertNil(player.spokenWordVideoFailedSongID)
        XCTAssertTrue(store.subscribedShows.isEmpty)
    }

    func testLocalPodcastCanSwitchToVideoAtCurrentPosition() async throws {
        let directory = makeDirectory()
        let url = directory.appendingPathComponent("本地视频播客.mp4")
        try await makeSilentVideo(at: url)
        let source = MusicSource(name: "Local podcast", type: .local, basePath: directory.path)
        let manager = SourceManager(sourcesProvider: { [source] })
        defer { manager.deleteSourceCaches(sourceID: source.id) }
        let episode = videoPodcast(path: "/本地视频播客.mp4", sourceID: source.id)
        for playing in [true, false] {
            try await assertPodcastSwitchesToVideo(episode, manager: manager, playing: playing)
        }
    }

    func testPausedSystemAudioPodcastCanSwitchToVideo() async throws {
        let directory = makeDirectory()
        let url = directory.appendingPathComponent("episode.mp4")
        try await makeSilentVideo(at: url)
        let source = MusicSource(name: "Local podcast", type: .local, basePath: directory.path)
        let manager = SourceManager(sourcesProvider: { [source] })
        defer { manager.deleteSourceCaches(sourceID: source.id) }
        let episode = videoPodcast(path: "/episode.mp4", sourceID: source.id)
        try await assertPodcastSwitchesToVideo(episode,
            manager: manager, playing: false, systemAudio: true)
    }

    func testNASPodcastCanSwitchToVideoAtCurrentPosition() async throws {
        let url = makeDirectory().appendingPathComponent("episode.mp4")
        try await makeSilentVideo(at: url)
        let server = try PodcastVideoHTTPFixture(payload: Data(contentsOf: url))
        let port = try await server.start()
        defer { server.stop() }
        let source = MusicSource(name: "Video NAS", type: .webdav, host: "127.0.0.1", port: Int(port), useSsl: false)
        let manager = SourceManager(sourcesProvider: { [source] })
        defer { manager.deleteSourceCaches(sourceID: source.id) }
        let episode = videoPodcast(path: "/episode.mp4", sourceID: source.id)
        for playing in [true, false] {
            try await assertPodcastSwitchesToVideo(episode, manager: manager, playing: playing)
        }
    }

    func testDownloadedPodcastCanSwitchToVideoAtCurrentPosition() async throws {
        let url = makeDirectory().appendingPathComponent("episode.mp4")
        try await makeSilentVideo(at: url)
        let server = try PodcastVideoHTTPFixture(payload: Data(contentsOf: url))
        let port = try await server.start()
        defer { server.stop() }
        let episode = PodcastEpisode(id: "podcast:" + UUID().uuidString, showID: UUID().uuidString,
            guid: "video", title: "Downloaded video podcast", duration: 30,
            enclosureURL: URL(string: "http://127.0.0.1:\(port)/episode.mp4")!,
            enclosureType: "video/mp4", firstSeenAt: Date())
        let downloads = PodcastDownloadStore.shared
        defer { downloads.delete(episode.id) }
        downloads.download(episode)
        let deadline = Date().addingTimeInterval(10)
        while downloads.localURL(for: episode.id) == nil, Date() < deadline {
            if case .failed(let message) = downloads.states[episode.id] {
                XCTFail("Podcast download failed: \(message)")
                throw URLError(.cannotLoadFromNetwork)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        _ = try XCTUnwrap(downloads.localURL(for: episode.id))
        server.stop()
        let song = PodcastPlaybackSong.song(for: episode, show: nil)
        for playing in [true, false] {
            try await assertPodcastSwitchesToVideo(song, manager: nil, playing: playing)
        }
    }

    private func videoPodcast(path: String, sourceID: String) -> Song {
        Song(id: UUID().uuidString, title: "Video podcast", duration: 30,
            fileFormat: .mp4, filePath: path, sourceID: sourceID, genre: "Podcast", mvPath: path)
    }

    private func assertPodcastSwitchesToVideo(_ episode: Song, manager: SourceManager?,
                                            playing: Bool, systemAudio: Bool = false) async throws {
        let player = AudioPlayerService(
            sourceManager: manager,
            playbackSettings: PlaybackSettingsStore(defaults: try makeDefaults()),
            playbackSessionStore: PlaybackSessionStore(url: makeDirectory().appendingPathComponent("session.json"))
        )
        let previousVideoPreference = UserDefaults.standard.object(forKey: SpokenWordVideoPolicy.preferenceKey)
        defer {
            player.stop()
            SpokenWordStore.shared.clearPosition(forSongID: episode.id)
            manager?.cancelMusicVideoDownloads(keeping: nil)
            UserDefaults.standard.set(previousVideoPreference, forKey: SpokenWordVideoPolicy.preferenceKey)
        }
        PlayHistoryStore.shared.isRecordingSuspended = true
        ScrobbleService.shared.isSuspended = true
        player.setShowsSpokenWordVideo(false)
        player.currentSong = episode
        player.isSystemAudioPlaybackActive = systemAudio
        player.currentTime = 5
        player.isPlaying = playing
        XCTAssertTrue(player.offersSpokenWordVideoToggle)
        player.setShowsSpokenWordVideo(true)
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if player.musicVideoPlayer?.currentItem?.status == .readyToPlay { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertTrue(player.isSpokenWordVideoShown, "source=\(episode.sourceID), playing=\(playing), systemAudio=\(systemAudio)")
        XCTAssertEqual(player.musicVideoPlayer?.currentItem?.status, .readyToPlay)
        XCTAssertNil(player.spokenWordVideoFailedSongID)
        XCTAssertEqual(player.currentSong?.id, episode.id)
        XCTAssertEqual(player.currentTime, 5, accuracy: 2)
    }

    private func makeSilentVideo(at url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 32, AVVideoHeightKey: 32
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var pixelBuffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 32, 32,
            kCVPixelFormatType_32ARGB, nil, &pixelBuffer), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixelBuffer)
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), 0, CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        for second in [0, 29] {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(seconds: Double(second), preferredTimescale: 600)))
        }
        writer.endSession(atSourceTime: CMTime(seconds: 30, preferredTimescale: 600))
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    func testContinueListeningOrdersBooksAndPromotesCurrentWithoutDuplicates() throws {
        let items = (0..<4).map { index in
            SpokenWordBookItem(
                id: "continue-\(index)", title: "Chapter", albumTitle: "Book \(index)",
                duration: 600, sourceID: "continue-source",
                position: index == 0 ? nil : 60,
                positionUpdatedAt: index == 0 ? nil : Date(timeIntervalSince1970: Double(index))
            )
        }
        let books = SpokenWordBookGrouping.books(from: items)
        func book(_ index: Int) throws -> SpokenWordBook {
            try XCTUnwrap(books.first { $0.items.contains { $0.id == "continue-\(index)" } })
        }
        let archived = try book(3)
        let snapshot = SpokenWordLibrarySnapshot(books: books, archivedBookIDs: [archived.id])
        XCTAssertEqual(snapshot.listeningEntries.map(\.id), try [book(2).id, book(1).id])
        let playing = snapshot.listening(to: try book(0).id)
        XCTAssertEqual(playing.listeningEntries.map(\.id), try [book(0).id, book(2).id, book(1).id])
        let promoted = snapshot.listening(to: try book(1).id)
        XCTAssertEqual(promoted.listeningEntries.map(\.id), try [book(1).id, book(2).id])
        XCTAssertEqual(Set(promoted.allEntries.map(\.id)).count, promoted.allEntries.count)
        XCTAssertEqual(snapshot.listening(to: archived.id).listeningEntries.map(\.id), snapshot.listeningEntries.map(\.id))
    }

    func testContinueListeningLayoutsFollowSharedHomeSettings() async throws {
        let defaults = try makeDefaults()
        let library = MusicLibrary(storageDirectory: makeDirectory())
        let player = try makePlayer(library: library)
        let titles = ["非常疑犯", "侯海洋基层风云", "冯天奇闹通州", "三言二拍"]
        let songs = (0..<8).map { index in
            var item = song("continue-layout-\(index)", genre: "Audiobook")
            item.albumTitle = titles[index / 2]
            item.artistName = "作者"
            item.trackNumber = index % 2 + 1
            return item
        }
        let items = songs.enumerated().map { index, song in
            SpokenWordBookItem(song: song, knownDuration: 600, position: index % 2 == 0 ? 100 : nil,
                              positionUpdatedAt: Date(timeIntervalSince1970: Double(8 - index)))
        }
        let snapshot = SpokenWordLibrarySnapshot(
            books: SpokenWordBookGrouping.books(from: items),
            songsByID: Dictionary(uniqueKeysWithValues: songs.map { ($0.id, $0) })
        )
        func root() -> some View {
            NavigationStack {
                ScrollView {
                    SpokenWordShelfContent(snapshot: snapshot).padding(20)
                }
                .navigationTitle("有声书")
            }
            .environment(library).environment(player)
            .environment(AppServices.shared.sourceManager).environment(ThemeService())
            .environment(\.locale, Locale(identifier: "zh-Hans"))
            .defaultAppStorage(defaults)
        }
        let host = UIHostingController(rootView: root())
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        let variants: [(SpokenWordContinueStyle, HomeCoverSize)] = [
            (.carousel, .large), (.carousel, .small),
            (.featured, .large), (.featured, .small), (.list, .large)
        ]
        for (style, size) in variants {
            var configuration = HomeSectionLayoutConfiguration()
            configuration.booksInProgressStyle = style
            configuration.setCoverSize(size, for: .booksInProgress)
            defaults.set(configuration.encoded(), forKey: HomeSectionLayoutConfiguration.storageKey)
            try await Task.sleep(for: .milliseconds(500))
            host.view.layoutIfNeeded()
            XCTAssertEqual(host.view.bounds.width, 390, accuracy: 1)
            let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = "continue-listening-" + style.rawValue + "-" + size.rawValue
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    private var cleanups: [() -> Void] = []
    private struct LivePodcastPlaybackFailure: Error, LocalizedError, CustomStringConvertible {
        let description: String
        var errorDescription: String? { description }
    }
    private var initialHistorySuspension = false
    private var initialScrobblingSuspension = false

    override func setUp() {
        super.setUp()
        initialHistorySuspension = PlayHistoryStore.shared.isRecordingSuspended
        initialScrobblingSuspension = ScrobbleService.shared.isSuspended
    }

    override func tearDown() {
        cleanups.reversed().forEach { $0() }
        cleanups = []
        PlayHistoryStore.shared.isRecordingSuspended = initialHistorySuspension
        ScrobbleService.shared.isSuspended = initialScrobblingSuspension
        super.tearDown()
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "listening-features-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        cleanups.append { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func makeDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("listening-features-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cleanups.append { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func makePlayer(library: MusicLibrary? = nil) throws -> AudioPlayerService {
        let directory = makeDirectory()
        let player = AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: try makeDefaults()),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("These tests must not start audio") }
        )
        let persistence = player.playbackSessionPersistence
        cleanups.append { XCTAssertNil(persistence.drain().failureDescription) }
        return player
    }

    private func song(
        _ id: String,
        duration: TimeInterval = 240,
        genre: String? = nil,
        path: String? = nil
    ) -> Song {
        Song(
            id: id,
            title: "Song \(id)",
            albumTitle: "Album",
            artistName: "Artist",
            duration: duration,
            fileFormat: .flac,
            filePath: path ?? "/music/\(id).flac",
            sourceID: "local-source",
            genre: genre
        )
    }

    // MARK: - Play Next

    private func makeQueuedPlayer(_ songs: [Song], startAt index: Int = 0) throws -> AudioPlayerService {
        let modes = ListeningPlayModeStore.shared.ledger
        let player = try makePlayer()
        cleanups.append {
            player.persistPlaybackSession(flushImmediately: true)
            ListeningPlayModeStore.shared.update { $0 = modes }
        }
        player.setQueue(songs, startAt: index)
        player.isApplyingListeningPlayMode = true
        player.shuffleEnabled = false
        player.repeatMode = .off
        player.isApplyingListeningPlayMode = false
        player.currentSong = songs.indices.contains(index) ? songs[index] : nil
        return player
    }

    func testPlayNextMovesExistingSongAndRepeatedRequestsKeepOneOccurrence() throws {
        let selected = song("selected")
        let player = try makeQueuedPlayer(
            [song("heard"), song("current"), song("other"), selected, selected, song("tail")],
            startAt: 1
        )
        let currentID = player.queueEntries[1].id
        let selectedID = player.queueEntries[3].id
        let playID = UUID()
        player.playID = playID
        player.currentTime = 42
        _ = player.beginAutomaticAdvanceTransport(itemID: "current", reason: "test")
        let ticket = player.playbackAdvancePolicy.activeTicket

        XCTAssertEqual(player.insertNextInQueue([selected]), 2)
        XCTAssertEqual(player.queue.map(\.id), ["heard", "current", "selected", "other", "tail"])
        XCTAssertEqual(player.queueEntries[2].id, selectedID)
        XCTAssertEqual(player.queueEntries[player.currentIndex].id, currentID)
        XCTAssertEqual(player.currentSong?.id, "current")
        XCTAssertEqual(player.playID, playID)
        XCTAssertEqual(player.currentTime, 42)
        XCTAssertEqual(player.playbackAdvancePolicy.activeTicket, ticket)

        let entries = player.queueEntries.map(\.id)
        let generation = player.queueGeneration
        let preparation = UUID()
        player.crossfadeAttemptID = preparation
        XCTAssertEqual(player.insertNextInQueue([selected, selected]), 2)
        XCTAssertEqual(player.queueEntries.map(\.id), entries)
        XCTAssertEqual(player.queueGeneration, generation)
        XCTAssertEqual(player.crossfadeAttemptID, preparation)
    }

    func testPlayNextPreservesHistoryCurrentSongAndDistinctFiles() throws {
        let heard = song("heard")
        let current = song("current")
        var first = song("file-a")
        var second = song("file-b")
        first.title = "恋人"
        second.title = first.title
        let player = try makeQueuedPlayer([heard, current, first, second], startAt: 1)
        let entries = player.queueEntries

        XCTAssertEqual(player.insertNextInQueue([heard, current, second]), 2)

        XCTAssertEqual(player.queue.map(\.id), ["heard", "current", "heard", "current", "file-b", "file-a"])
        XCTAssertEqual(Array(player.queueEntries.prefix(2)).map(\.id), Array(entries.prefix(2)).map(\.id))
        XCTAssertNotEqual(player.queueEntries[2].id, entries[0].id)
        XCTAssertNotEqual(player.queueEntries[3].id, entries[1].id)
        XCTAssertEqual(player.queueEntries[4].id, entries[3].id)
        XCTAssertEqual(player.queueEntries[5].id, entries[2].id)
        XCTAssertEqual(player.currentIndex, 1)
    }

    func testPlayNextBatchKeepsRequestedOrderAndUnrelatedDuplicates() throws {
        let player = try makeQueuedPlayer([song("current"), song("a"), song("b"), song("b"), song("c")])
        let duplicateIDs = Array(player.queueEntries[2...3]).map(\.id)

        XCTAssertEqual(player.insertNextInQueue([song("c"), song("new"), song("a"), song("c")]), 1)

        XCTAssertEqual(player.queue.map(\.id), ["current", "c", "new", "a", "b", "b"])
        XCTAssertEqual(Array(player.queueEntries.suffix(2)).map(\.id), duplicateIDs)
        XCTAssertEqual(player.nextSongInQueue()?.id, "c")
    }

    func testPlayNextPreservesShuffleHistoryAndRemainingOrder() throws {
        let selected = song("selected")
        let player = try makeQueuedPlayer(
            [selected, song("heard"), song("current"), song("middle"), selected, song("tail")],
            startAt: 2
        )
        let oldEntries = player.queueEntries
        player.isApplyingListeningPlayMode = true
        player.shuffleEnabled = true
        player.repeatMode = .all
        player.isApplyingListeningPlayMode = false
        player.shuffledIndices = [1, 2, 3, 0, 4, 5]
        player.shufflePosition = 0 // A stale hint must not turn heard songs into Up Next.
        player.pendingNextShuffleIndices = [5, 4, 3, 2, 1, 0]

        XCTAssertEqual(player.insertNextInQueue([selected, song("new")]), 2)

        XCTAssertEqual(player.currentIndex, 1)
        XCTAssertEqual(player.queueEntries[player.currentIndex].id, oldEntries[2].id)
        XCTAssertEqual(player.shufflePosition, 1)
        XCTAssertEqual(player.shuffledIndices, [0, 1, 2, 3, 4, 5])
        XCTAssertEqual(player.playedQueueEntries.map(\.entry.id), [oldEntries[1].id])
        XCTAssertEqual(player.queueEntries[2].id, oldEntries[0].id)
        XCTAssertNil(player.pendingNextShuffleIndices)
        XCTAssertEqual(
            player.upcomingQueueEntries.filter { $0.id.roundOffset == 0 }.map(\.entry.song.id),
            ["selected", "new", "middle", "tail"]
        )
        XCTAssertEqual(player.nextSongInQueue()?.id, selected.id)
        player.persistPlaybackSession(flushImmediately: true)
        let saved = try XCTUnwrap(player.playbackSessionStore.load())
        XCTAssertEqual(saved.queueSongIDs, player.queue.map(\.id))
        XCTAssertEqual(saved.currentIndex, player.currentIndex)
        XCTAssertEqual(saved.shuffledIndices, player.shuffledIndices)
        XCTAssertEqual(saved.shufflePosition, player.shufflePosition)
    }

    func testPlayNextPromotesAutoplaySongWithoutKeepingItsDuplicate() throws {
        let player = try makeQueuedPlayer([song("current"), song("a"), song("b"), song("a")])
        let selectedID = player.queueEntries[1].id
        let remainingID = player.queueEntries[2].id
        player.autoContinuationEntryIDs = Set(player.queueEntries.dropFirst().map(\.id))

        XCTAssertEqual(player.insertNextInQueue([song("a")]), 1)

        XCTAssertEqual(player.queue.map(\.id), ["current", "a", "b"])
        XCTAssertEqual(player.queueEntries[1].id, selectedID)
        XCTAssertEqual(player.autoContinuationEntryIDs, [remainingID])
        let upcoming = QueueContinuationPolicy.splitUpcoming(player.upcomingQueueEntries) {
            player.isAutoContinuationEntry($0.entry)
        }
        XCTAssertEqual(upcoming.queued.map(\.entry.song.id), ["a"])
        XCTAssertEqual(upcoming.autoplay.map(\.entry.song.id), ["b"])
    }

    func testPlayNextFiltersRepeatedAndUnplayableInputForAnEmptyQueue() throws {
        let player = try makeQueuedPlayer([])
        let unavailable = song("b", duration: 0, path: "")
        XCTAssertEqual(player.insertNextInQueue([song("a"), song("a"), unavailable, song("b")]), 0)
        XCTAssertEqual(player.queue.map(\.id), ["a", "b"])

        let entries = player.queueEntries.map(\.id)
        XCTAssertNil(player.insertNextInQueue([unavailable]))
        XCTAssertNil(player.insertNextInQueue([]))
        XCTAssertEqual(player.queueEntries.map(\.id), entries)
    }

    func testPlayNextRemovesTheSelectedSongFromPendingWindowRefills() async throws {
        let player = try makeQueuedPlayer([song("current"), song("window")])
        player.queueContinuation = QueueContinuation(
            requestedIDs: ["current", "window", "later", "selected", "tail", "selected"],
            window: 0..<2
        )

        XCTAssertEqual(player.insertNextInQueue([song("selected")]), 1)
        await player.queueContinuationWriteTask?.value

        XCTAssertEqual(player.queue.map(\.id), ["current", "selected", "window"])
        var continuation = try XCTUnwrap(player.queueContinuation)
        XCTAssertEqual(continuation.takeNext(maxCount: 10, repeatsAll: true), ["later", "tail"])
        XCTAssertTrue(continuation.isExhausted)
        XCTAssertEqual(QueueContinuationStore(sessionStore: player.playbackSessionStore).load(), player.queueContinuation)
    }

    func testAppendPreservesShuffleHistoryAndUpcomingOrder() throws {
        let player = try makeQueuedPlayer(
            [song("later"), song("heard"), song("current"), song("next"), song("tail")],
            startAt: 2
        )
        player.isApplyingListeningPlayMode = true
        player.shuffleEnabled = true
        player.repeatMode = .all
        player.isApplyingListeningPlayMode = false
        player.shuffledIndices = [1, 2, 3, 0, 4]
        player.shufflePosition = 0
        player.pendingNextShuffleIndices = [4, 3, 2, 1, 0]
        let entries = player.queueEntries.map(\.id)
        let playID = UUID()
        player.playID = playID
        player.currentTime = 42

        player.appendToQueue([song("added-a"), song("added-b")])

        XCTAssertEqual(Array(player.queueEntries.prefix(entries.count)).map(\.id), entries)
        XCTAssertEqual(player.currentIndex, 2)
        XCTAssertEqual(player.currentSong?.id, "current")
        XCTAssertEqual(player.playID, playID)
        XCTAssertEqual(player.currentTime, 42)
        XCTAssertEqual(player.playedQueueEntries.map(\.entry.song.id), ["heard"])
        XCTAssertEqual(player.shufflePosition, 1)
        XCTAssertEqual(player.shuffledIndices, [1, 2, 3, 0, 4, 5, 6])
        XCTAssertNil(player.pendingNextShuffleIndices)
        XCTAssertEqual(
            player.upcomingQueueEntries.filter { $0.id.roundOffset == 0 }.map(\.entry.song.id),
            ["next", "later", "tail", "added-a", "added-b"]
        )
        XCTAssertEqual(player.nextSongInQueue()?.id, "next")
        player.persistPlaybackSession(flushImmediately: true)
        let saved = try XCTUnwrap(player.playbackSessionStore.load())
        XCTAssertEqual(saved.shuffledIndices, player.shuffledIndices)
        XCTAssertEqual(saved.shufflePosition, player.shufflePosition)
    }

    func testAppendKeepsExplicitPlayNextAheadOfTheShuffledQueue() throws {
        let selected = song("selected")
        let player = try makeQueuedPlayer([song("current"), song("later"), selected, song("tail")])
        player.isApplyingListeningPlayMode = true
        player.shuffleEnabled = true
        player.isApplyingListeningPlayMode = false
        player.shuffledIndices = [0, 3, 1, 2]
        player.shufflePosition = 0
        player.insertNextInQueue([selected])
        let scheduled = player.upcomingQueueEntries.map(\.entry.id)

        player.appendToQueue([song("added")])

        XCTAssertEqual(Array(player.upcomingQueueEntries.prefix(scheduled.count)).map(\.entry.id), scheduled)
        XCTAssertEqual(player.upcomingQueueEntries.map(\.entry.song.id), ["selected", "tail", "later", "added"])
        XCTAssertEqual(player.nextSongInQueue()?.id, selected.id)
        XCTAssertTrue(player.advanceToNextIndex(respectsRepeatOne: false))
        XCTAssertEqual(player.queueEntries[player.currentIndex].song.id, selected.id)
    }

    // MARK: - Crossfade

    private func makeCrossfadedPlayer(completingTransition: Bool = true) throws -> (AudioPlayerService, UUID) {
        let player = try makePlayer()
        let current = song("current")
        player.setQueue([current, song("next")], startAt: 0)
        try player.audioEngine.setUp()
        cleanups.append {
            player.playID = nil
            player.cancelCrossfadeAttempt()
            player.stopTimeUpdater()
            player.audioEngine.stop()
        }

        let id = UUID()
        let attemptID = UUID()
        player.currentSong = current
        player.playID = id
        player.crossfadeAttemptID = attemptID
        player.isCrossfading = true
        player.committedCrossfade = .init(
            attemptID: attemptID,
            playID: id,
            song: current,
            url: URL(fileURLWithPath: current.filePath),
            decoderKind: .native,
            outgoingPlayID: UUID(),
            programVolume: 1
        )
        if completingTransition {
            player.cancelCrossfadeAttempt(
                finishingCommittedTransition: true,
                completionMode: .preserveCachedProgress
            )
        }
        return (player, id)
    }

    private func silentBuffer(for player: AudioPlayerService) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(player.audioEngine.outputFormat)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 128))
        buffer.frameLength = 128
        for channel in 0..<Int(format.channelCount) {
            buffer.floatChannelData?[channel].update(repeating: 0, count: 128)
        }
        return buffer
    }

    func testInsertingNextAfterCrossfadeKeepsFinalAudioOnCurrentNode() throws {
        let (player, id) = try makeCrossfadedPlayer()
        let buffer = try silentBuffer(for: player)
        player.scheduleCrossfadeFinalBuffer(buffer, playID: id)
        XCTAssertEqual(player.audioEngine.primaryTrailingSilence().endFrame, 128)

        XCTAssertEqual(player.insertNextInQueue([song("inserted")]), 1)
        XCTAssertNotNil(player.scheduleCrossfadeDecodedBuffer(buffer, playID: id))
        XCTAssertEqual(player.audioEngine.primaryTrailingSilence().endFrame, 256)
        player.scheduleCrossfadeFinalBuffer(buffer, playID: id)

        XCTAssertEqual(player.currentSong?.id, "current")
        XCTAssertEqual(player.queue.map(\.id), ["current", "inserted", "next"])
        XCTAssertEqual(player.audioEngine.primaryTrailingSilence().endFrame, 384)
    }

    func testCrossfadedSongPreparesGaplessSuccessorOnItsOwnNode() throws {
        for alreadySwapped in [false, true] {
            let (player, id) = try makeCrossfadedPlayer(completingTransition: alreadySwapped)
            player.playbackSettings.outputMode = .effects
            player.playbackSettings.crossfadeEnabled = false
            player.playbackSettings.gaplessEnabled = true
            _ = player.beginAutomaticAdvanceTransport(itemID: "current", reason: "test")
            player.scheduleCrossfadeFinalBuffer(try silentBuffer(for: player), playID: id)
            if !alreadySwapped {
                XCTAssertNil(player.gaplessPreparationTransition)
                player.cancelCrossfadeAttempt(
                    finishingCommittedTransition: true,
                    completionMode: .preserveCachedProgress
                )
            }
            let boundary = try XCTUnwrap(player.gaplessPreparationTransition?.boundary)
            XCTAssertTrue(player.audioEngine.isPrimaryTimelineLive(boundary))
            XCTAssertEqual(boundary.frameCursor, 128)
            XCTAssertEqual(player.audioEngine.primaryTrailingSilence().endFrame, 128)
            player.cancelGaplessTasks()
        }
    }

    func testCancellingSuccessorKeepsCurrentDecodeFailureOnCurrentNode() throws {
        let (player, id) = try makeCrossfadedPlayer()
        let buffer = try silentBuffer(for: player)
        _ = player.beginAutomaticAdvanceTransport(itemID: "current", reason: "test")
        player.crossfadeAttemptID = UUID()
        player.crossfadeTriggered = true

        player.cancelCrossfadeAttempt()
        player.scheduleCrossfadeFinalBufferAsFailure(buffer, playID: id)

        XCTAssertEqual(player.audioEngine.primaryTrailingSilence().endFrame, 128)
    }

    func testInsertingNextDuringCrossfadeKeepsIncomingBuffersTogetherAcrossSwap() throws {
        let (player, id) = try makeCrossfadedPlayer(completingTransition: false)
        let buffer = try silentBuffer(for: player)
        _ = player.beginAutomaticAdvanceTransport(itemID: "current", reason: "test")
        XCTAssertNotNil(player.scheduleCrossfadeDecodedBuffer(buffer, playID: id))
        XCTAssertEqual(player.audioEngine.primaryTrailingSilence().endFrame, 0)

        _ = player.insertNextInQueue([song("inserted")])
        player.scheduleCrossfadeFinalBuffer(buffer, playID: id)
        XCTAssertTrue(player.isCrossfading)
        XCTAssertEqual(player.audioEngine.primaryTrailingSilence().endFrame, 0)

        player.cancelCrossfadeAttempt(
            finishingCommittedTransition: true,
            completionMode: .preserveCachedProgress
        )
        XCTAssertEqual(player.audioEngine.primaryTrailingSilence().endFrame, 256)
    }

    func testConsecutiveCrossfadesKeepOutgoingAudioOnPrimaryUntilSwap() throws {
        let (player, outgoingID) = try makeCrossfadedPlayer()
        let buffer = try silentBuffer(for: player)
        let attemptID = UUID()
        player.crossfadeAttemptID = attemptID
        player.crossfadeTriggered = true
        XCTAssertNotNil(player.scheduleCrossfadeDecodedBuffer(buffer, playID: outgoingID))
        XCTAssertEqual(player.audioEngine.primaryTrailingSilence().endFrame, 128)

        // Even repeat-one has a fresh play ID; the song ID cannot identify its node.
        let incomingID = UUID()
        let current = try XCTUnwrap(player.currentSong)
        player.isCrossfading = true
        player.committedCrossfade = .init(
            attemptID: attemptID,
            playID: incomingID,
            song: current,
            url: URL(fileURLWithPath: current.filePath),
            decoderKind: .native,
            outgoingPlayID: outgoingID,
            programVolume: 1
        )
        player.playID = incomingID
        XCTAssertNotNil(player.scheduleCrossfadeDecodedBuffer(buffer, playID: outgoingID))
        XCTAssertNotNil(player.scheduleCrossfadeDecodedBuffer(buffer, playID: incomingID))
        XCTAssertTrue(player.scheduleOutgoingCrossfadeTailBuffer(buffer, playID: outgoingID))
        XCTAssertEqual(player.audioEngine.primaryTrailingSilence().endFrame, 384)

        player.cancelCrossfadeAttempt(
            finishingCommittedTransition: true,
            completionMode: .preserveCachedProgress
        )
        XCTAssertEqual(player.audioEngine.primaryTrailingSilence().endFrame, 128)
        XCTAssertNil(player.scheduleCrossfadeDecodedBuffer(buffer, playID: outgoingID))
        XCTAssertFalse(player.scheduleOutgoingCrossfadeTailBuffer(buffer, playID: outgoingID))
        XCTAssertNotNil(player.scheduleCrossfadeDecodedBuffer(buffer, playID: incomingID))
        XCTAssertEqual(player.audioEngine.primaryTrailingSilence().endFrame, 256)
    }

    func testReplacedCrossfadeCannotScheduleBuffersOrFinishTheNewPlayback() throws {
        let (player, staleID) = try makeCrossfadedPlayer()
        let buffer = try silentBuffer(for: player)
        player.playID = UUID()
        _ = player.beginAutomaticAdvanceTransport(itemID: "current", reason: "test")

        XCTAssertNil(player.scheduleCrossfadeDecodedBuffer(buffer, playID: staleID))
        player.scheduleCrossfadeFinalBuffer(buffer, playID: staleID)
        player.scheduleCrossfadeFinalBufferAsFailure(buffer, playID: staleID)
        XCTAssertEqual(player.audioEngine.primaryTrailingSilence().endFrame, 0)
    }

    func testAppleMusicSuccessorIsNeitherPreparedNorCrossfadedInto() throws {
        let appleMusic = Song(
            id: "apple-music", title: "Apple Music Song", duration: 240, fileFormat: .m4a,
            filePath: "i.apple-music", sourceID: AppleMusicLibraryService.systemSourceID
        )
        var settings = try makePlayer().playbackSettings.snapshot()
        settings.gaplessEnabled = true
        settings.crossfadeEnabled = false

        let local = try makeQueuedPlayer([song("current"), song("next")])
        XCTAssertFalse(local.shouldBypassContinuousAudioTransition(for: local.nextSongInQueue()))
        XCTAssertNotEqual(local.continuousTransitionPlan(settings: settings), .restart)

        let player = try makeQueuedPlayer([song("current"), appleMusic])
        XCTAssertEqual(player.nextSongInQueue()?.id, appleMusic.id)
        XCTAssertTrue(player.shouldBypassContinuousAudioTransition(for: appleMusic))
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings), .restart)
    }

    func testRepeatOneUsesContinuousPlaybackWhenGaplessOrCrossfadeIsEnabled() throws {
        let player = try makeQueuedPlayer([song("current"), song("next")])
        player.repeatMode = .one
        let entryID = player.queueEntries[0].id
        var settings = player.playbackSettings.snapshot()
        settings.outputMode = .effects
        settings.gaplessEnabled = true
        settings.crossfadeEnabled = false

        XCTAssertEqual(player.nextQueueEntryInQueue()?.id, entryID)
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings), .seamless)
        settings.gaplessEnabled = false
        settings.crossfadeEnabled = true
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings), .seamless)

        settings.crossfadeEnabled = false
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings), .restart)
        player.repeatMode = .off
        settings.crossfadeEnabled = true
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings), .restart,
                       "Different songs still use the crossfade path.")
    }

    func testSingleEntryRepeatAllCanUseTheSameFileContinuously() throws {
        let player = try makeQueuedPlayer([song("current")])
        player.repeatMode = .all
        var settings = player.playbackSettings.snapshot()
        settings.gaplessEnabled = true
        settings.crossfadeEnabled = false

        XCTAssertEqual(player.nextQueueEntryInQueue()?.id, player.queueEntries[0].id)
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings), .seamless)
    }

    func testRepeatOneKeepsUnsupportedPipelinesOutOfContinuousPlayback() throws {
        let player = try makeQueuedPlayer([song("current")])
        player.repeatMode = .one
        var settings = player.playbackSettings.snapshot()
        settings.gaplessEnabled = true
        settings.crossfadeEnabled = false
        for decoder: AudioPlayerService.DecoderKind in [.streaming, .assetReader] {
            player.activeDecoderKind = decoder
            XCTAssertEqual(player.continuousTransitionPlan(settings: settings), .restart)
        }
        player.activeDecoderKind = .native
        var appleMusic = song("apple-music")
        appleMusic.sourceID = AppleMusicLibraryService.systemSourceID
        player.setQueue([appleMusic])
        player.currentSong = appleMusic
        player.repeatMode = .one
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings), .restart)
    }

    // MARK: - Medley

    func testMedleySlicesCarryTheirWindowAndSkipWhatCannotBeSliced() throws {
        let player = try makePlayer()
        player.playbackSettings.medleySegmentChoice = 45
        XCTAssertFalse(player.playbackSettings.medleyAutomaticLength)
        let slices = player.medleySlices(for: [
            song("a"),
            song("a"), // duplicate
            song("short", duration: 50),
            song("book", genre: "Audiobook"),
            song("b", duration: 300),
        ])
        XCTAssertEqual(slices.map(\.id), ["a", "short", "b"])
        let first = try XCTUnwrap(slices.first)
        XCTAssertEqual(first.cueStartTime, 79)
        XCTAssertEqual(first.cueEndTime, 124)
        XCTAssertEqual(first.duration, 45)
        // A song too short to cut plays whole.
        XCTAssertEqual(slices[1].cueStartTime, 0)
        XCTAssertEqual(slices[1].cueEndTime, 50)
    }

    func testDecoderOpensCueTracksSlicesAndRangesAtTheirStart() throws {
        let player = try makePlayer()
        XCTAssertEqual(player.decoderStartTime(for: song("plain")), 0)

        // A late track of a CUE image opens at its INDEX 01, not the image top.
        var cue = song("cue", duration: 265.5, path: "/music/image.wav")
        cue.cueSheetPath = "/music/image.cue"
        cue.cueStartTime = 1234.5
        cue.cueEndTime = 1500
        XCTAssertEqual(player.decoderStartTime(for: cue), 1234.5)

        var ranged = cue
        ranged.appliedPlaybackRange = AppliedSongPlaybackRange(start: 10, end: 60, songDuration: 265.5)
        XCTAssertEqual(player.decoderStartTime(for: ranged), 1244.5)

        player.playbackSettings.medleySegmentChoice = 45
        let slice = try XCTUnwrap(player.medleySlices(for: [song("a")]).first)
        XCTAssertEqual(player.decoderStartTime(for: slice), 79)
    }

    func testMedleyForcesCrossfadeSuspendsHistoryAndEndsWithTheNextQueue() throws {
        let player = try makePlayer()
        player.playbackSettings.outputMode = .effects
        player.playbackSettings.crossfadeEnabled = false
        player.repeatMode = .one
        let slices = player.medleySlices(for: [song("a"), song("b"), song("c")])

        player.installMedley(slices)
        XCTAssertTrue(player.isMedleyActive)
        XCTAssertEqual(player.medleySongIDs, ["a", "b", "c"])
        XCTAssertEqual(player.queue.map(\.id), ["a", "b", "c"])
        // Automatic length with no highlight known yet: thirty seconds.
        XCTAssertEqual(player.queue.first?.duration, 30)
        XCTAssertEqual(player.repeatMode, .off, "repeat-one would never crossfade")
        XCTAssertTrue(player.shouldUseCrossfade(player.playbackSettings.snapshot()))
        XCTAssertTrue(PlayHistoryStore.shared.isRecordingSuspended)
        XCTAssertTrue(ScrobbleService.shared.isSuspended)

        player.setQueue([song("x"), song("y")], startAt: 0)
        XCTAssertFalse(player.isMedleyActive)
        XCTAssertTrue(player.medleySongIDs.isEmpty)
        XCTAssertFalse(player.shouldUseCrossfade(player.playbackSettings.snapshot()))
        XCTAssertFalse(PlayHistoryStore.shared.isRecordingSuspended)
        XCTAssertFalse(ScrobbleService.shared.isSuspended)
    }

    func testMedleySliceSurvivesALibraryMetadataRefresh() throws {
        let player = try makePlayer()
        let slices = player.medleySlices(for: [song("a"), song("b")])
        player.installMedley(slices)

        // The library row changes (a tag edit, a backfill) and is pushed to
        // the player: the queue entry must keep its slice, not widen back to
        // the whole song.
        var refreshed = song("b")
        refreshed.title = "Renamed"
        player.syncSongMetadata(refreshed)
        let entry = try XCTUnwrap(player.queue.first { $0.id == "b" })
        XCTAssertEqual(entry.title, "Renamed")
        XCTAssertEqual(entry.cueStartTime, slices[1].cueStartTime)
        XCTAssertEqual(entry.cueEndTime, slices[1].cueEndTime)
        XCTAssertEqual(entry.duration, 30)

        // The hand-off refresh must not reintroduce the library's length.
        XCTAssertEqual(player.songRefreshingLatestDuration(entry).duration, 30)
    }

    func testMedleySlicesStartOnARecordedHighlight() throws {
        let player = try makePlayer()
        let first = song("medley-highlight-\(UUID().uuidString)")
        let second = song("medley-highlight-\(UUID().uuidString)")
        for song in [first, second] {
            MedleyHighlightStore.shared.store(
                MedleyHighlightRecord(
                    songDuration: 240,
                    highlight: MedleyHighlight(start: 60, end: 90, basis: .lyricsAndAudio),
                    includesAudio: true,
                    includesLyrics: true
                ),
                for: song.id
            )
        }
        let slices = player.medleySlices(for: [first, second])
        // The opening slice starts right on the chorus; the next one reaches
        // a crossfade's length either side of it.
        XCTAssertEqual(slices.map(\.cueStartTime), [60, 56])
        XCTAssertEqual(slices.map(\.cueEndTime), [94, 94])

        player.playbackSettings.medleySegmentChoice = 20
        let fixed = player.medleySlices(for: [first, second])
        XCTAssertEqual(fixed.map(\.cueStartTime), [60, 56])
        XCTAssertEqual(fixed.map(\.duration), [20, 20])
    }

    func testMedleyMenuTitleNamesTheLength() throws {
        let settings = PlaybackSettingsStore(defaults: try makeDefaults())
        XCTAssertTrue(settings.medleyAutomaticLength)
        XCTAssertEqual(settings.medleySegmentChoice, MedleySegmentPolicy.automaticSegmentChoice)
        XCTAssertEqual(settings.medleyPlayQueueTitle, String(localized: "medley_play_queue_automatic"))
        settings.medleySegmentChoice = 30
        XCTAssertEqual(settings.medleySegmentSeconds, 30)
        XCTAssertEqual(
            settings.medleyPlayQueueTitle,
            String(format: String(localized: "medley_play_queue_format"), 30)
        )
        settings.medleySegmentChoice = MedleySegmentPolicy.automaticSegmentChoice
        XCTAssertTrue(settings.medleyAutomaticLength)
        XCTAssertEqual(settings.medleySegmentSeconds, 30, "the fixed length is kept for later")
    }

    func testMedleyCandidatesComeFromTheCurrentRoundOfTheQueue() throws {
        let player = try makePlayer()
        player.setQueue([song("a"), song("book", genre: "Audiobook"), song("c")], startAt: 0)
        player.currentSong = player.queue.first
        XCTAssertEqual(player.medleyCandidatesFromQueue.map(\.id), ["a", "c"])
    }

    // MARK: - Spoken word store

    private func tingProgress(chapter: String, position: Double, at date: Date) throws -> TingReaderListeningProgress {
        try XCTUnwrap(TingReaderListeningProgress(json: [
            "book_id": "book", "chapter_id": chapter, "position": position, "duration": 3_600,
            "updated_at": ISO8601DateFormatter().string(from: date),
        ]))
    }

    func testTingReaderProgressRefreshMergesByTimestampAndKeepsLocalAndPlayingItems() async throws {
        let store = SpokenWordStore(storeURL: makeDirectory().appendingPathComponent("progress.json"))
        let source = MusicSource(id: "ting", name: "Ting", type: .tingReader)
        let songs = ["remote", "local", "playing", "missing"].map { id -> Song in
            var song = self.song(id, duration: 3_600, genre: "Audiobook",
                                 path: "/tingreader/books/book/chapters/\(id).mp3")
            song.sourceID = source.id
            return song
        }
        for song in songs { store.rememberPosition(100, duration: 3_600, forSongID: song.id) }
        let newer = Date().addingTimeInterval(60)
        let records = try [tingProgress(chapter: "remote", position: 500, at: newer),
                           tingProgress(chapter: "local", position: 700, at: .distantPast),
                           tingProgress(chapter: "playing", position: 900, at: newer),
                           tingProgress(chapter: "unscanned", position: 800, at: newer)]
        var adopted: [String] = []
        var finishedRounds = 0
        var requests = 0
        let sync = TingReaderProgressSyncCoordinator(
            defaults: try makeDefaults(), store: store, sources: { [source] }, songs: { _, _ in songs },
            fetch: { _ in requests += 1; return records }, protectedSongID: { "playing" },
            didAdopt: { adopted.append($0.id) },
            didFinishAdopting: { finishedRounds += 1 }
        )
        await sync.refresh()
        await sync.refresh()
        XCTAssertEqual(requests, 1, "foreground refreshes within the cooldown share the last attempt")
        XCTAssertEqual(adopted, ["remote"])
        XCTAssertEqual(finishedRounds, 1, "one round that changed something asks the player to follow once")
        XCTAssertEqual(store.position(forSongID: "remote")?.position, 500)
        for id in ["local", "playing", "missing"] { XCTAssertEqual(store.position(forSongID: id)?.position, 100) }
        XCTAssertNil(store.position(forSongID: "unscanned"))
        await sync.refresh(manual: true)
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(finishedRounds, 2, "an unchanged refresh must still reconsider the paused book after restoration")
    }

    func testServerAdoptedChangeNamesOnlyAServerDecisionThatIsStillTheLatest() throws {
        let store = SpokenWordStore(storeURL: makeDirectory().appendingPathComponent("progress.json"))
        let stamp = Date().addingTimeInterval(-60)
        XCTAssertTrue(store.adoptServerProgress(songID: "heard-elsewhere", position: 600, duration: 3_600,
                                                isFinished: false, updatedAt: stamp))
        XCTAssertEqual(store.remoteListeningChange(forSongID: "heard-elsewhere"), stamp)
        XCTAssertEqual(store.lastChange(forSongID: "heard-elsewhere"), stamp)
        store.markFinished(true, songIDs: ["heard-elsewhere"])
        XCTAssertNil(store.remoteListeningChange(forSongID: "heard-elsewhere"),
                     "marking it heard here is this device's decision")
        store.rememberPosition(300, duration: 3_600, forSongID: "local")
        XCTAssertNil(store.remoteListeningChange(forSongID: "local"))
    }

    private func introOutroChapter() -> Song {
        let id = UUID().uuidString
        var chapter = song(id, duration: 1_800, genre: "Audiobook", path: "/Books/\(id)/01.mp3")
        chapter.albumTitle = id
        cleanups.append {
            SpokenWordStore.shared.markFinished(false, songIDs: [id])
            SpokenWordStore.shared.clearPosition(forSongID: id)
        }
        return chapter
    }

    func testBookIntroAppliesAcrossChaptersAndPreservesExplicitBookmark() throws {
        let player = try makePlayer()
        let chapter = introOutroChapter()
        var second = chapter
        second.id = UUID().uuidString
        second.filePath = chapter.filePath.replacingOccurrences(of: "01.mp3", with: "02.mp3")
        let bookID = player.spokenWordBookID(for: chapter)
        let preferences = SpokenWordIntroOutroPreferences.shared
        cleanups.append { preferences.set(nil, forBookID: bookID) }
        preferences.set(SpokenWordIntroOutro(introSeconds: 30, outroSeconds: 20), forBookID: bookID)

        XCTAssertEqual(player.spokenWordResumeTarget(for: chapter), 30)
        XCTAssertEqual(player.spokenWordResumeTarget(for: second), 30)
        XCTAssertTrue(player.spokenWordRequiresOpeningSeek(for: second), "the next chapter cannot adopt audio prepared from zero")
        XCTAssertNil(player.pendingSpokenWordResumeSongID)
        player.currentSong = chapter
        XCTAssertEqual(player.spokenWordOpeningPosition(for: chapter), 30)
        player.pendingSpokenWordSeekOverride = (chapter.id, 8)
        XCTAssertEqual(player.spokenWordOpeningPosition(for: chapter), 8)
        player.pendingSpokenWordSeekOverride = (chapter.id, 0)
        XCTAssertFalse(player.spokenWordRequiresOpeningSeek(for: chapter), "an explicit start at zero takes priority")
        player.pendingSpokenWordSeekOverride = nil
        player.pendingSpokenWordResumeSongID = nil
        XCTAssertEqual(player.spokenWordOpeningPosition(for: chapter), 30, "restarting the same item still skips its intro")
        SpokenWordStore.shared.rememberPosition(600, duration: chapter.duration, forSongID: chapter.id)
        XCTAssertEqual(player.spokenWordResumeTarget(for: chapter, rewinding: false), 600)
        var short = second
        short.duration = 60
        XCTAssertNil(player.spokenWordResumeTarget(for: short))
        var music = second
        music.genre = "Rock"
        XCTAssertNil(player.spokenWordIntroOutro(for: music))
    }

    func testAudiobookChapterRepeatHoldsQueueFollowsSameBookAndIsolatesMusicRepeatMode() throws {
        let player = try makePlayer()
        let bookA1 = introOutroChapter()
        var bookA2 = bookA1
        bookA2.id = UUID().uuidString
        bookA2.title = "Chapter 2"
        bookA2.filePath = bookA1.filePath.replacingOccurrences(of: "01.mp3", with: "02.mp3")
        let bookB1 = introOutroChapter()
        let music = song(UUID().uuidString, duration: 240, genre: "Pop", path: "/Music/pop.mp3")
        cleanups.append {
            SpokenWordStore.shared.markFinished(false, songIDs: [bookA2.id])
            SpokenWordStore.shared.clearPosition(forSongID: bookA2.id)
        }

        player.repeatMode = .all
        player.currentSong = bookA1
        XCTAssertFalse(player.isRepeatingCurrentSpokenWordChapter)
        XCTAssertFalse(player.holdsQueueAtCurrentTrackEnd)

        player.toggleSpokenWordChapterRepeat()
        XCTAssertTrue(player.isRepeatingCurrentSpokenWordChapter)
        XCTAssertTrue(player.holdsQueueAtCurrentTrackEnd)
        XCTAssertTrue(player.isRepeatingSpokenWordItem(id: bookA1.id))
        // 有声书单章循环不改动音乐的 repeatMode。
        XCTAssertEqual(player.repeatMode, .all)

        // 同书内换章自动跟随，不解除循环。
        player.currentSong = bookA2
        XCTAssertTrue(player.isRepeatingCurrentSpokenWordChapter)
        XCTAssertTrue(player.isRepeatingSpokenWordItem(id: bookA2.id))
        XCTAssertFalse(player.isRepeatingSpokenWordItem(id: bookA1.id))

        // 切到另一本书自动关闭。
        player.currentSong = bookB1
        XCTAssertFalse(player.isRepeatingCurrentSpokenWordChapter)
        XCTAssertFalse(player.holdsQueueAtCurrentTrackEnd)

        // 切到音乐也自动关闭，且音乐原本的 repeatMode 完好。
        player.setSpokenWordChapterRepeat(true)
        XCTAssertTrue(player.isRepeatingCurrentSpokenWordChapter)
        player.currentSong = music
        XCTAssertFalse(player.isRepeatingCurrentSpokenWordChapter)
        XCTAssertEqual(player.repeatMode, .all)
    }

    func testAudiobookChapterRepeatTargetsChapterMarksAndRespectsIntro() throws {
        let player = try makePlayer()
        let m4b = introOutroChapter()
        let bookID = player.spokenWordBookID(for: m4b)
        let preferences = SpokenWordIntroOutroPreferences.shared
        cleanups.append { preferences.set(nil, forBookID: bookID) }
        preferences.set(SpokenWordIntroOutro(introSeconds: 20, outroSeconds: 10), forBookID: bookID)

        player.currentSong = m4b
        player.duration = m4b.duration
        player.spokenWordChapters = [
            MediaChapter(startTime: 0, title: "序章"),
            MediaChapter(startTime: 300, title: "第一章"),
            MediaChapter(startTime: 900, title: "第二章"),
        ]
        player.currentTime = 420
        player.refreshCurrentChapter()
        XCTAssertEqual(player.currentChapterIndex, 1)

        player.setSpokenWordChapterRepeat(true)
        XCTAssertEqual(player.spokenWordChapterRepeat?.chapterIndex, 1)
        XCTAssertEqual(player.spokenWordChapterRepeatBounds, SpokenWordChapterRepeatBounds(start: 300, end: 900))

        let chapter1Row = SpokenWordContentsRow(
            kind: .chapter(index: 1, startTime: 300), itemID: m4b.id, number: 2,
            title: "第一章", duration: 600, state: .current(fraction: 0.2), isNested: false
        )
        let chapter2Row = SpokenWordContentsRow(
            kind: .chapter(index: 2, startTime: 900), itemID: m4b.id, number: 3,
            title: "第二章", duration: 900, state: .unplayed, isNested: false
        )
        XCTAssertTrue(player.isRepeatingSpokenWordRow(chapter1Row))
        XCTAssertFalse(player.isRepeatingSpokenWordRow(chapter2Row))

        // 手动拖进度到最后一章：起点 900，终点交给文件尾。
        player.noteSpokenWordChapterRepeatSeek(to: 1_000)
        XCTAssertEqual(player.spokenWordChapterRepeat?.chapterIndex, 2)
        XCTAssertEqual(player.spokenWordChapterRepeatBounds, SpokenWordChapterRepeatBounds(start: 900, end: nil))

        // 切回序章：起点套用本书 20 秒片头跳过。
        player.noteSpokenWordChapterRepeatSeek(to: 50)
        XCTAssertEqual(player.spokenWordChapterRepeat?.chapterIndex, 0)
        XCTAssertEqual(player.spokenWordChapterRepeatBounds, SpokenWordChapterRepeatBounds(start: 20, end: 300))

        // 目录行上再次点「取消单章循环」关闭。
        let chapter0Row = SpokenWordContentsRow(
            kind: .chapter(index: 0, startTime: 0), itemID: m4b.id, number: 1,
            title: "序章", duration: 300, state: .current(fraction: 0.1), isNested: false
        )
        player.repeatSpokenWordContentsRow(chapter0Row)
        XCTAssertFalse(player.isRepeatingCurrentSpokenWordChapter)
    }

    func testLocalBookOverrideWinsOverServerAndCanBeDisabledOrReset() throws {
        let player = try makePlayer()
        var chapter = introOutroChapter()
        let serverBookID = UUID().uuidString
        chapter.filePath = "/tingreader/books/\(serverBookID)/chapters/chapter.mp3"
        let bookID = player.spokenWordBookID(for: chapter)
        let preferences = SpokenWordIntroOutroPreferences.shared
        cleanups.append {
            preferences.set(nil, forBookID: bookID)
            SpokenWordServerIntroOutroCache.update(.off, sourceID: chapter.sourceID, bookID: serverBookID)
        }
        SpokenWordServerIntroOutroCache.update(SpokenWordIntroOutro(introSeconds: 45, outroSeconds: 20),
                                              sourceID: chapter.sourceID, bookID: serverBookID)
        player.currentSong = chapter
        XCTAssertEqual(player.spokenWordResumeTarget(for: chapter), 45)
        preferences.set(.off, forBookID: bookID)
        XCTAssertNil(player.spokenWordResumeTarget(for: chapter))
        XCTAssertEqual(player.currentSpokenWordIntroOutro, .off)
        preferences.set(SpokenWordIntroOutro(introSeconds: 15, outroSeconds: 10), forBookID: bookID)
        XCTAssertEqual(player.spokenWordResumeTarget(for: chapter), 15)
        XCTAssertEqual(player.currentSpokenWordIntroOutro?.outroSeconds, 10)
        preferences.set(nil, forBookID: bookID)
        XCTAssertEqual(player.spokenWordResumeTarget(for: chapter), 45)
    }

    func testSmartRewindStopsAtBookIntroBoundary() throws {
        let player = try makePlayer()
        let chapter = introOutroChapter()
        let bookID = player.spokenWordBookID(for: chapter)
        cleanups.append { SpokenWordIntroOutroPreferences.shared.set(nil, forBookID: bookID) }
        SpokenWordIntroOutroPreferences.shared.set(SpokenWordIntroOutro(introSeconds: 30, outroSeconds: 20), forBookID: bookID)
        player.currentSong = chapter
        player.spokenWordStoppedAt = (chapter.id, Date().addingTimeInterval(-3_600))
        XCTAssertEqual(player.spokenWordSmartRewindTarget(for: chapter, from: 40, seeksInPlace: true), 30)
    }

    func testBookOutroHonorsSleepAndCannotAdvanceTwice() async throws {
        let chapter = introOutroChapter()
        let player = try makeQueuedPlayer([chapter, song(UUID().uuidString)])
        let bookID = player.spokenWordBookID(for: chapter)
        cleanups.append { SpokenWordIntroOutroPreferences.shared.set(nil, forBookID: bookID) }
        SpokenWordIntroOutroPreferences.shared.set(SpokenWordIntroOutro(introSeconds: 30, outroSeconds: 20), forBookID: bookID)
        player.pendingSpokenWordResumeSongID = nil
        player.playID = UUID()
        player.registerPlayIntent()
        let ticket = player.beginAutomaticAdvanceTransport(itemID: chapter.id, reason: "test")
        player.duration = chapter.duration
        player.currentTime = 1_780
        player.sleepStopAfterSongID = chapter.id
        player.isPlaying = true
        player.applySpokenWordOutroSkipIfNeeded()
        player.applySpokenWordOutroSkipIfNeeded()
        for _ in 0..<20 where player.isPlaying { await Task.yield() }
        XCTAssertFalse(player.isPlaying)
        XCTAssertTrue(SpokenWordStore.shared.isFinished(songID: chapter.id))
        XCTAssertNil(player.sleepStopAfterSongID)
        XCTAssertEqual(player.currentSong?.id, chapter.id)
        await player.handleTrackEnd(advanceTicket: ticket, trigger: "decoder-ended", transportIsActive: true)
        XCTAssertEqual(player.currentSong?.id, chapter.id)
        XCTAssertEqual(player.currentIndex, 0)
    }

    func testServerIntroMovesTheStartPastItButNotAnEarlierPosition() throws {
        let player = try makePlayer()
        let bookID = "book-\(UUID().uuidString)"
        var chapter = song(UUID().uuidString, duration: 1_800, genre: "Audiobook",
                           path: "/tingreader/books/\(bookID)/chapters/chapter.mp3")
        chapter.sourceID = "ting-\(UUID().uuidString)"
        XCTAssertNil(player.spokenWordResumeTarget(for: chapter))
        SpokenWordServerIntroOutroCache.update(SpokenWordIntroOutro(introSeconds: 30, outroSeconds: 20),
                                         sourceID: chapter.sourceID, bookID: bookID)
        cleanups.append {
            SpokenWordServerIntroOutroCache.update(.off, sourceID: chapter.sourceID, bookID: bookID)
            SpokenWordStore.shared.clearPosition(forSongID: chapter.id)
        }
        XCTAssertEqual(player.serverSpokenWordIntroOutro(for: chapter)?.outroSeconds, 20)
        XCTAssertEqual(player.spokenWordResumeTarget(for: chapter), 30)
        SpokenWordStore.shared.rememberPosition(600, duration: 1_800, forSongID: chapter.id)
        // 智能回退默认开着、上限 30 秒;刚存的位置不退。
        let resume = try XCTUnwrap(SpokenWordStore.shared.resumePosition(for: chapter, rewind: .smart(limit: 30)))
        XCTAssertGreaterThan(resume, 30)
        XCTAssertEqual(player.spokenWordResumeTarget(for: chapter), resume, "a position past the intro is kept")
    }

    func testTingReaderProgressSwitchPersistsAndManualRefreshBypassesItWithoutClearingOfflineProgress() async throws {
        let defaults = try makeDefaults()
        let store = SpokenWordStore(storeURL: makeDirectory().appendingPathComponent("progress.json"))
        let source = MusicSource(id: "ting", name: "Ting", type: .tingReader)
        store.rememberPosition(100, duration: 3_600, forSongID: "chapter")
        var requests = 0
        let fetch: @MainActor (MusicSource) async throws -> [TingReaderListeningProgress] = { _ in
            requests += 1
            throw URLError(.notConnectedToInternet)
        }
        let sync = TingReaderProgressSyncCoordinator(defaults: defaults, store: store,
            sources: { [source] }, songs: { _, _ in [] }, fetch: fetch, protectedSongID: { nil })
        XCTAssertTrue(sync.isEnabled(for: source.id))
        sync.setEnabled(false, for: source.id)
        let reloaded = TingReaderProgressSyncCoordinator(defaults: defaults, store: store,
            sources: { [source] }, songs: { _, _ in [] }, fetch: fetch, protectedSongID: { nil })
        XCTAssertFalse(reloaded.isEnabled(for: source.id))
        await reloaded.refresh()
        XCTAssertEqual(requests, 0)
        await reloaded.refresh(manual: true)
        XCTAssertEqual(requests, 1)
        XCTAssertTrue(reloaded.failedSourceIDs.contains(source.id))
        XCTAssertTrue(reloaded.refreshingSourceIDs.isEmpty)
        XCTAssertEqual(store.position(forSongID: "chapter")?.position, 100)
    }

    /// 曲库此刻答不了这个源有哪些章节(歌曲模型不在内存里,P3 步骤 6c):这一轮不对进度、不进冷却;
    /// 答得了之后的下一次照常对上。
    func testTingReaderProgressWaitsWithoutCooldownWhileTheLibraryCannotListChapters() async throws {
        let store = SpokenWordStore(storeURL: makeDirectory().appendingPathComponent("progress.json"))
        let source = MusicSource(id: "ting", name: "Ting", type: .tingReader, username: "reader")
        var chapter = song("chapter", duration: 3_600, path: "/tingreader/books/book/chapters/chapter.mp3")
        chapter.sourceID = source.id
        let records = try [tingProgress(chapter: "chapter", position: 500, at: Date())]
        var loaded = false
        var requests = 0
        let sync = TingReaderProgressSyncCoordinator(defaults: try makeDefaults(), store: store,
            sources: { [source] }, songs: { _, _ in loaded ? [chapter] : nil }, fetch: { _ in
                requests += 1
                return records
            }, protectedSongID: { nil })
        await sync.refresh()
        XCTAssertEqual(requests, 1)
        XCTAssertNil(store.position(forSongID: chapter.id), "nothing adopted while the chapters cannot be listed")
        loaded = true
        await sync.refresh()
        XCTAssertEqual(requests, 2, "the unanswered round did not start the cooldown")
        XCTAssertEqual(store.position(forSongID: chapter.id)?.position, 500)
    }

    func testTingReaderProgressRejectsResponseAfterSourceOrPreferenceChanges() async throws {
        let store = SpokenWordStore(storeURL: makeDirectory().appendingPathComponent("progress.json"))
        var source = MusicSource(id: "ting", name: "Ting", type: .tingReader, username: "reader")
        var chapter = song("chapter", duration: 3_600, path: "/tingreader/books/book/chapters/chapter.mp3")
        chapter.sourceID = source.id
        let records = try [tingProgress(chapter: "chapter", position: 500, at: Date())]
        var response: CheckedContinuation<[TingReaderListeningProgress], Error>?
        let sync = TingReaderProgressSyncCoordinator(defaults: try makeDefaults(), store: store,
            sources: { [source] }, songs: { _, _ in [chapter] }, fetch: { _ in
                try await withCheckedThrowingContinuation { response = $0 }
            }, protectedSongID: { nil })
        for changesAccount in [true, false] {
            let task = Task { await sync.refresh() }
            while response == nil { await Task.yield() }
            if changesAccount { source.username = "another-reader" }
            else { sync.setEnabled(false, for: source.id) }
            response?.resume(returning: records)
            response = nil
            await task.value
            XCTAssertNil(store.position(forSongID: chapter.id))
            sync.setEnabled(true, for: source.id)
        }
    }

    func testSyncedPausedSpokenWordPositionReplacesSessionResumeWithoutWritingBack() throws {
        let player = try makePlayer()
        let chapter = song(UUID().uuidString, duration: 3_600, genre: "Audiobook")
        cleanups.append { SpokenWordStore.shared.clearPosition(forSongID: chapter.id) }
        player.currentSong = chapter
        player.currentTime = 100
        player.duration = 3_600
        player.currentItemIsSpokenWord = true
        let serverDate = Date().addingTimeInterval(-60)
        XCTAssertTrue(SpokenWordStore.shared.adoptServerProgress(songID: chapter.id, position: 500,
            duration: 3_600, isFinished: false, updatedAt: serverDate))
        player.applySyncedSpokenWordPosition(for: chapter)
        // 智能回退开着时停在同步来的原位,往回退多少等按下播放再算。
        let target = try XCTUnwrap(SpokenWordStore.shared.resumePosition(for: chapter, rewind: .unchanged))
        XCTAssertEqual(target, 500)
        XCTAssertEqual(player.currentTime, target)
        XCTAssertEqual(player.pendingRecoveryTime, target)
        XCTAssertTrue(player.needsPlaybackRecovery)
        XCTAssertTrue(player.pendingRecoveryIsColdSessionRestore)
        XCTAssertFalse(player.isPlaying)
        player.rememberSpokenWordPosition(force: true)
        XCTAssertEqual(SpokenWordStore.shared.position(forSongID: chapter.id)?.updatedAt, serverDate)

        player.serverSpokenWordStateSongID = chapter.id
        player.currentTime = 700
        player.rememberSpokenWordPosition(force: true)
        XCTAssertEqual(SpokenWordStore.shared.position(forSongID: chapter.id)?.position, 700,
                       "an explicit seek while reading the server must retain the local decision")
    }

    func testSmartRewindGoesBackFurtherTheLongerPlaybackWasStopped() throws {
        let player = try makePlayer()
        let chapter = song(UUID().uuidString, duration: 3_600, genre: "Audiobook")
        cleanups.append { SpokenWordStore.shared.clearPosition(forSongID: chapter.id) }
        player.currentSong = chapter
        player.currentItemIsSpokenWord = true
        player.duration = 3_600
        player.currentTime = 600
        XCTAssertTrue(player.playbackSettings.spokenWordSmartRewindEnabled, "on by default")

        player.spokenWordStoppedAt = (chapter.id, Date().addingTimeInterval(-2))
        XCTAssertNil(player.spokenWordSmartRewindTarget(for: chapter, from: 600, seeksInPlace: false),
                     "a pause of a couple of seconds picks up where it stopped")
        player.spokenWordStoppedAt = (chapter.id, Date().addingTimeInterval(-60))
        XCTAssertEqual(player.spokenWordSmartRewindTarget(for: chapter, from: 600, seeksInPlace: false), 595)
        player.spokenWordStoppedAt = (chapter.id, Date().addingTimeInterval(-8 * 3_600))
        XCTAssertEqual(player.spokenWordSmartRewindTarget(for: chapter, from: 600, seeksInPlace: false), 570,
                       "a night away goes back as far as the limit")
        player.playbackSettings.spokenWordSmartRewindLimitSeconds = 300
        XCTAssertEqual(player.spokenWordSmartRewindTarget(for: chapter, from: 600, seeksInPlace: false), 480)

        player.noteSpokenWordSeekWhilePaused(to: 900, isRecovery: false)
        XCTAssertNil(player.spokenWordSmartRewindTarget(for: chapter, from: 900, seeksInPlace: false),
                     "a place picked while paused is where playback starts")
        player.isPlaying = true
        player.isPlaying = false
        XCTAssertFalse(player.spokenWordRepositionedWhilePaused)
        XCTAssertEqual(player.spokenWordStoppedAt?.songID, chapter.id, "stopping records the moment")

        player.playbackSettings.spokenWordSmartRewindEnabled = false
        player.spokenWordStoppedAt = (chapter.id, Date().addingTimeInterval(-8 * 3_600))
        XCTAssertNil(player.spokenWordSmartRewindTarget(for: chapter, from: 600, seeksInPlace: false))
    }

    func testSmartRewindAfterRelaunchCountsFromTheStoredPositionAndResumingAnItemFollowsTheSetting() throws {
        let player = try makePlayer()
        let chapter = song(UUID().uuidString, duration: 3_600, genre: "Audiobook")
        cleanups.append { SpokenWordStore.shared.clearPosition(forSongID: chapter.id) }
        XCTAssertTrue(SpokenWordStore.shared.adoptServerProgress(songID: chapter.id, position: 1_000,
            duration: 3_600, isFinished: false, updatedAt: Date().addingTimeInterval(-3_600)))
        player.currentSong = chapter
        player.currentItemIsSpokenWord = true
        player.duration = 3_600
        player.currentTime = 1_000
        XCTAssertNil(player.spokenWordStoppedAt)
        XCTAssertEqual(player.spokenWordSmartRewindTarget(for: chapter, from: 1_000, seeksInPlace: false), 970,
                       "nothing stopped in this run: the stored position's time says how long it has been")
        XCTAssertEqual(player.spokenWordResumeTarget(for: chapter), 970)
        XCTAssertEqual(player.spokenWordResumeTarget(for: chapter, rewinding: false), 1_000)
        player.playbackSettings.spokenWordSmartRewindEnabled = false
        XCTAssertEqual(player.spokenWordResumeTarget(for: chapter), 995, "off keeps the fixed five seconds")
    }

    func testListeningAgainKeepsAFinishedItemFinishedAndRemembersWhereTheReplayIs() throws {
        let url = makeDirectory().appendingPathComponent("spoken.json")
        let store = SpokenWordStore(storeURL: url)
        store.rememberPosition(600, duration: 3_600, forSongID: "ch1")
        XCTAssertNotNil(store.position(forSongID: "ch1"))
        XCTAssertFalse(store.isFinished(songID: "ch1"))

        store.rememberPosition(3_590, duration: 3_600, forSongID: "ch1")
        XCTAssertTrue(store.isFinished(songID: "ch1"))
        XCTAssertNil(store.position(forSongID: "ch1"), "a finished item starts over")

        store.rememberPosition(120, duration: 3_600, forSongID: "ch1")
        XCTAssertTrue(store.isFinished(songID: "ch1"), "hearing it again does not reopen it")
        XCTAssertEqual(store.position(forSongID: "ch1")?.position, 120)
        store.persistLocally()
        let reloaded = SpokenWordStore(storeURL: url)
        XCTAssertTrue(reloaded.isFinished(songID: "ch1"))
        XCTAssertEqual(reloaded.position(forSongID: "ch1")?.position, 120)

        // A server reporting it finished again leaves the replay alone.
        store.adoptServerProgress(
            songID: "ch1", position: 3_600, duration: 3_600, isFinished: true,
            updatedAt: Date().addingTimeInterval(60)
        )
        XCTAssertEqual(store.position(forSongID: "ch1")?.position, 120)

        store.rememberPosition(3_590, duration: 3_600, forSongID: "ch1")
        XCTAssertTrue(store.isFinished(songID: "ch1"))
        XCTAssertNil(store.position(forSongID: "ch1"))

        store.markFinished(false, songIDs: ["ch1"])
        XCTAssertFalse(store.isFinished(songID: "ch1"), "only marking it unheard reopens it")
    }

    func testPodcastCorrectionsPersistAsSpokenWordForOlderVersions() throws {
        let url = makeDirectory().appendingPathComponent("kinds.json")
        let store = SpokenWordStore(storeURL: url)
        let episode = song("episode")
        store.setKind(.podcast, forSongIDs: [episode.id])
        XCTAssertTrue(store.isPodcast(episode))
        XCTAssertTrue(store.isSpokenWord(episode), "a podcast plays the spoken-word way")
        store.persistLocally()

        XCTAssertTrue(SpokenWordStore(storeURL: url).isPodcast(episode))
        // A version without podcasts reads only the kind: spoken word, never music.
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let overrides = try XCTUnwrap(json["overrides"] as? [String: String])
        XCTAssertEqual(overrides[episode.id], "spokenWord")

        store.move([episode], to: .spokenWord)
        XCTAssertEqual(store.kind(for: episode), .spokenWord)
        store.move([song("tagged", genre: "Podcast")], to: .podcast)
        XCTAssertFalse(store.hasOverride(songID: "tagged"), "the genre already says podcast")
    }

    func testPodcastFolderTagPersistsAndClearsWithoutChangingSongOverrides() throws {
        let url = makeDirectory().appendingPathComponent("kinds.json")
        let source = MusicSource(id: "local-source", name: "NAS", type: .smb)
        let store = SpokenWordStore(storeURL: url)
        store.updateFolderTagSources([source])
        let episode = song("episode", path: "/Podcasts/Show/01.mp3")
        let corrected = song("corrected", path: "/Podcasts/Show/theme.mp3")
        store.setKind(.music, forSongIDs: [corrected.id])
        let tag = try XCTUnwrap(DirectoryFolderTag.forFolder(path: "/Podcasts", of: source, store: store))
        XCTAssertEqual(tag.kind, .music)
        tag.set(.podcast)
        XCTAssertEqual(DirectoryFolderTag.forFolder(path: "/Podcasts", of: source, store: store)?.space, .podcast)
        XCTAssertEqual(store.kind(for: episode), .podcast)
        XCTAssertEqual(store.kind(for: corrected), .music)
        XCTAssertEqual(store.kind(for: song("sibling", path: "/Podcasts2/01.mp3")), .music)
        store.persistLocally()

        let restored = SpokenWordStore(storeURL: url)
        restored.updateFolderTagSources([source])
        XCTAssertEqual(restored.folderKind(sourceID: source.id, path: "/Podcasts"), .podcast)
        XCTAssertEqual(restored.kind(for: episode), .podcast)
        let key = SpokenWordFolderTag.overrideKey(sourceID: source.id, path: "/Podcasts")
        let initialJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual((initialJSON["overrides"] as? [String: String])?[key], "spokenWord")
        XCTAssertTrue((initialJSON["podcastSongIDs"] as? [String])?.contains(key) == true)

        restored.setFolderKind(.spokenWord, sourceID: source.id, path: "/Podcasts")
        XCTAssertEqual(restored.kind(for: episode), .spokenWord)
        restored.persistLocally()
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let ledgerData = try JSONSerialization.data(withJSONObject: try XCTUnwrap(json["ledger"]))
        let ledger = try JSONDecoder().decode(SpokenWordSyncLedger.self, from: ledgerData)
        XCTAssertNotNil(ledger.podcastMarkChangedAt[key])
        XCTAssertEqual(ledger.podcastMarkChangedAt[key], ledger.overrideChangedAt[key])
        XCTAssertFalse((json["podcastSongIDs"] as? [String])?.contains(key) == true)

        restored.setFolderKind(.music, sourceID: source.id, path: "/Podcasts")
        XCTAssertEqual(restored.kind(for: episode), .music)
        XCTAssertEqual(restored.overrideSnapshot[key], .music)
        XCTAssertEqual(restored.kind(for: corrected), .music)
    }

    func testExplicitMusicFolderKeepsASMRInMusicAfterRestart() throws {
        let url = makeDirectory().appendingPathComponent("kinds.json")
        let source = MusicSource(id: "asmr-source", name: "ASMR", type: .smb)
        let item = Song(id: "asmr", title: "Evening rain", fileFormat: .m4a,
                        filePath: "/ASMR/Evening rain.m4b", sourceID: source.id, genre: "Audiobook ASMR")
        let store = SpokenWordStore(storeURL: url)
        store.updateFolderTagSources([source])
        XCTAssertEqual(store.kind(for: item), .spokenWord)
        let state = store.folderTagState(sourceID: source.id, sourceType: .smb, path: "/ASMR")
        store.setFolderKind(.music, sourceID: source.id, path: "/ASMR", following: state)
        XCTAssertEqual(store.kind(for: item), .music)
        store.persistLocally()
        let restored = SpokenWordStore(storeURL: url)
        restored.updateFolderTagSources([source])
        XCTAssertEqual(restored.kind(for: item), .music)
    }

    func testCloudPodcastFolderReclassifiesWhenTheScanTopologyArrivesOrChanges() {
        let store = SpokenWordStore(storeURL: makeDirectory().appendingPathComponent("kinds.json"))
        let source = MusicSource(id: "local-source", name: "Drive", type: .googleDrive)
        store.updateFolderTagSources([source])
        store.setFolderKind(.podcast, sourceID: source.id, path: "show")
        let episode = song("episode", path: "file-id")
        XCTAssertEqual(store.kind(for: episode), .music)
        store.updateFolderTopologies([source.id: SpokenWordFolderTopology(
            fileParents: ["file-id": "season"], directoryParents: ["season": "show"]
        )])
        XCTAssertEqual(store.kind(for: episode), .podcast)
        store.setFolderKind(.spokenWord, sourceID: source.id, path: "show")
        XCTAssertEqual(store.kind(for: episode), .spokenWord)
        store.updateFolderTopologies([source.id: SpokenWordFolderTopology(
            fileParents: ["file-id": "music"], directoryParents: [:]
        )])
        XCTAssertEqual(store.kind(for: episode), .music)
    }

    /// 给上级标了有声书,子目录在选目录页上显示跟着上级;子目录改回音乐存成显式的音乐、
    /// 只管它那一棵,再选回有声书就去掉自己的标签重新跟着上级。
    func testSubfolderFollowsTaggedParentAndCanBeTurnedBackToMusic() throws {
        let url = makeDirectory().appendingPathComponent("kinds.json")
        let source = MusicSource(id: "local-source", name: "NAS", type: .smb)
        let store = SpokenWordStore(storeURL: url)
        store.updateFolderTagSources([source])
        store.setFolderKind(.spokenWord, sourceID: source.id, path: "/Books")
        let chapter = song("chapter", path: "/Books/Three Body/01.mp3")
        let theme = song("theme", path: "/Books/OST/Disc 1/theme.mp3")

        let child = try XCTUnwrap(DirectoryFolderTag.forFolder(
            path: "/Books/OST", of: source, ancestors: ["/", "/Books"], parentTitle: { _ in "Books" }, store: store
        ))
        XCTAssertEqual(child.kind, .spokenWord)
        XCTAssertTrue(child.followsParent)
        XCTAssertNotNil(child.followCaption)
        XCTAssertEqual(store.kind(for: theme), .spokenWord)
        // 整棵都跟着:更深一级、浏览链里没有中间那级时按路径前缀也认得出。
        XCTAssertTrue(try XCTUnwrap(DirectoryFolderTag.forFolder(path: "/Books/OST/Disc 1", of: source, store: store)).followsParent)

        child.set(.music)
        let key = SpokenWordFolderTag.overrideKey(sourceID: source.id, path: "/Books/OST")
        XCTAssertEqual(store.overrideSnapshot[key], .music)
        XCTAssertEqual(store.kind(for: theme), .music)
        XCTAssertEqual(store.kind(for: chapter), .spokenWord)
        XCTAssertEqual(store.kind(for: song("audiobook-genre", genre: "Audiobook", path: "/Books/OST/x.mp3")), .music)
        let turnedBack = try XCTUnwrap(DirectoryFolderTag.forFolder(
            path: "/Books/OST", of: source, ancestors: ["/", "/Books"], store: store
        ))
        XCTAssertEqual(turnedBack.kind, .music)
        XCTAssertFalse(turnedBack.followsParent)
        let grandchild = try XCTUnwrap(DirectoryFolderTag.forFolder(path: "/Books/OST/Disc 1", of: source, store: store))
        XCTAssertEqual(grandchild.kind, .music)
        XCTAssertFalse(grandchild.followsParent)
        store.persistLocally()
        let restored = SpokenWordStore(storeURL: url)
        restored.updateFolderTagSources([source])
        XCTAssertEqual(restored.kind(for: theme), .music)
        XCTAssertEqual(restored.kind(for: chapter), .spokenWord)

        turnedBack.set(.spokenWord)
        XCTAssertNil(store.overrideSnapshot[key])
        XCTAssertEqual(store.kind(for: theme), .spokenWord)
    }

    /// 按文件 ID 寻址的网盘(光鸭等)只能靠浏览经过的各级认出上级。
    func testCloudSubfolderFollowsParentTagThroughTheBrowsedFolders() throws {
        let store = SpokenWordStore(storeURL: makeDirectory().appendingPathComponent("kinds.json"))
        let source = MusicSource(id: "local-source", name: "Drive", type: .guangya)
        store.updateFolderTagSources([source])
        store.setFolderKind(.spokenWord, sourceID: source.id, path: "books")
        store.updateFolderTopologies([source.id: SpokenWordFolderTopology(
            fileParents: ["ch1": "santi", "ost1": "disc", "loose": "root"],
            directoryParents: ["santi": "books", "ost": "books", "disc": "ost", "books": "root"]
        )])
        let chapter = song("chapter", path: "ch1")
        let theme = song("theme", path: "ost1")
        XCTAssertEqual(store.kind(for: chapter), .spokenWord)
        XCTAssertEqual(store.kind(for: theme), .spokenWord)
        XCTAssertEqual(store.kind(for: song("loose", path: "loose")), .music)

        let child = try XCTUnwrap(DirectoryFolderTag.forFolder(path: "ost", of: source, ancestors: ["/", "books"], store: store))
        XCTAssertTrue(child.followsParent)
        XCTAssertEqual(child.kind, .spokenWord)
        // 没有浏览链就看不出上级(ID 里没有目录),不冒充跟随。
        XCTAssertFalse(try XCTUnwrap(DirectoryFolderTag.forFolder(path: "ost", of: source, store: store)).followsParent)

        child.set(.music)
        XCTAssertEqual(store.kind(for: theme), .music)
        XCTAssertEqual(store.kind(for: chapter), .spokenWord)
    }

    func testCloudDriveFoldersReachTheBookGrouping() {
        let store = SpokenWordStore(storeURL: makeDirectory().appendingPathComponent("kinds.json"))
        let source = MusicSource(id: "book-folders-\(UUID().uuidString)", name: "Drive", type: .guangya)
        store.updateFolderTagSources([source])
        let chapter = Song(
            id: "chapter", title: "第4969集", fileFormat: .mp3, filePath: "file-id", sourceID: source.id
        )
        XCTAssertEqual(SpokenWordBookItem(song: chapter).fileName, "file-id")
        let before = store.classificationSnapshot.itemFoldersRevision
        store.updateFolderTopologies([source.id: SpokenWordFolderTopology(
            fileParents: ["file-id": "range"],
            directoryParents: ["range": "book", "book": "root"],
            names: ["range": "1-500", "book": "仙界篇", "file-id": "第1集.mp3"]
        )])
        XCTAssertEqual(SpokenWordBookItem(song: chapter).fileName, "仙界篇/1-500/第1集.mp3")
        XCTAssertNotEqual(store.classificationSnapshot.itemFoldersRevision, before)
        // A scan index not loaded yet keeps the folders last reported.
        store.updateFolderTopologies([:])
        XCTAssertEqual(SpokenWordBookItem(song: chapter).fileName, "仙界篇/1-500/第1集.mp3")
    }

    func testCloudPodcastFolderCacheSurvivesRestartWithoutScanIndex() async throws {
        let directory = makeDirectory()
        let url = directory.appendingPathComponent("kinds.json")
        let cacheURL = directory.appendingPathComponent("spoken_word_folder_files.json")
        let source = MusicSource(id: "local-source", name: "Drive", type: .googleDrive)
        let store = SpokenWordStore(storeURL: url)
        store.updateFolderTagSources([source])
        store.setFolderKind(.podcast, sourceID: source.id, path: "show")
        store.updateFolderTopologies([source.id: SpokenWordFolderTopology(
            fileParents: ["episode-id": "show"], directoryParents: [:]
        )])
        let episode = song("episode", path: "episode-id")
        XCTAssertEqual(store.kind(for: episode), .podcast)
        store.persistLocally()
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: cacheURL.path) {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path))
        let restored = SpokenWordStore(storeURL: url)
        restored.updateFolderTagSources([source])
        XCTAssertEqual(restored.kind(for: episode), .podcast)

        // A cache from before podcast folders still restores audiobook membership.
        let legacyCache: [String: Any] = [source.id: ["folders": ["show"], "files": ["episode-id"]]]
        try JSONSerialization.data(withJSONObject: legacyCache).write(to: cacheURL)
        restored.setFolderKind(.spokenWord, sourceID: source.id, path: "show")
        restored.persistLocally()
        let legacy = SpokenWordStore(storeURL: url)
        legacy.updateFolderTagSources([source])
        XCTAssertEqual(legacy.kind(for: episode), .spokenWord)
    }

    func testArchivingABookPersistsAndKeepsItOutOfTheShelfSections() throws {
        let url = makeDirectory().appendingPathComponent("archive.json")
        let store = SpokenWordStore(storeURL: url)
        store.setArchived(true, bookIDs: ["book:a"])
        store.persistLocally()
        XCTAssertTrue(SpokenWordStore(storeURL: url).isArchived(bookID: "book:a"))
        store.setArchived(false, bookIDs: ["book:a"])
        XCTAssertFalse(store.isArchived(bookID: "book:a"))

        let now = Date()
        let books = SpokenWordBookGrouping.books(from: [
            SpokenWordBookItem(
                id: "1", title: "01", albumTitle: "Dune", albumArtist: "Frank Herbert", duration: 600,
                fileName: "/dune/01.mp3", sourceID: "s", position: 60, positionUpdatedAt: now
            ),
            SpokenWordBookItem(
                id: "2", title: "01", albumTitle: "Emma", albumArtist: "Jane Austen", duration: 600,
                fileName: "/emma/01.mp3", sourceID: "s", position: 60, positionUpdatedAt: now
            ),
        ])
        let dune = try XCTUnwrap(books.first { $0.items.contains { $0.id == "1" } })
        let snapshot = SpokenWordLibrarySnapshot(books: books, archivedBookIDs: [dune.id])
        XCTAssertEqual(snapshot.archived.map(\.id), [dune.id])
        XCTAssertFalse(snapshot.allEntries.contains { $0.id == dune.id })
        XCTAssertFalse(snapshot.inProgress.contains { $0.0.id == dune.id })
        XCTAssertNotEqual(snapshot.nowListening?.id, dune.id)
        XCTAssertNotNil(snapshot.entriesByID[dune.id])
    }

    func testBookmarksAndFinishedMarksPersistAndOldFilesStillLoad() throws {
        let url = makeDirectory().appendingPathComponent("spoken.json")
        let store = SpokenWordStore(storeURL: url)
        XCTAssertTrue(store.addBookmark(SpokenWordBookmark(songID: "ch1", position: 300, title: "A")))
        XCTAssertFalse(store.addBookmark(SpokenWordBookmark(songID: "ch1", position: 301, title: "dup")))
        XCTAssertTrue(store.addBookmark(SpokenWordBookmark(songID: "ch1", position: 90, title: "B")))
        store.markFinished(true, songIDs: ["ch0"])
        store.flush()

        let reloaded = SpokenWordStore(storeURL: url)
        XCTAssertEqual(reloaded.bookmarks(forSongID: "ch1").map(\.title), ["B", "A"])
        XCTAssertTrue(reloaded.isFinished(songID: "ch0"))

        let removed = try XCTUnwrap(reloaded.bookmarks(forSongID: "ch1").first)
        reloaded.removeBookmark(id: removed.id, songID: "ch1")
        XCTAssertEqual(reloaded.bookmarks(forSongID: "ch1").map(\.title), ["A"])

        // A file written before bookmarks existed has neither key.
        let legacy = makeDirectory().appendingPathComponent("legacy.json")
        try Data(#"{"overrides":{},"positions":{"x":{"position":100,"duration":1000,"updatedAt":0}}}"#.utf8)
            .write(to: legacy)
        let legacyStore = SpokenWordStore(storeURL: legacy)
        XCTAssertEqual(legacyStore.position(forSongID: "x")?.position, 100)
        XCTAssertTrue(legacyStore.bookmarks(forSongID: "x").isEmpty)
    }

    func testReclassifyingAsMusicAndBackKeepsListeningProgress() throws {
        let store = SpokenWordStore(storeURL: makeDirectory().appendingPathComponent("s.json"))
        store.markFinished(true, songIDs: ["x"])
        store.rememberPosition(600, duration: 3_600, forSongID: "y")
        store.setKind(.music, forSongIDs: ["x", "y"])
        store.setKind(.spokenWord, forSongIDs: ["x", "y"])
        XCTAssertTrue(store.isFinished(songID: "x"))
        XCTAssertEqual(store.position(forSongID: "y")?.position, 600)
    }

    func testMovingSongsStoresCorrectionsOnlyWhereTheTagsDisagree() throws {
        let store = SpokenWordStore(storeURL: makeDirectory().appendingPathComponent("s.json"))
        let tagged = song("tagged", genre: "Audiobook")
        let plain = song("plain")

        store.move([tagged, plain], to: .spokenWord)
        XCTAssertFalse(store.hasOverride(songID: tagged.id))
        XCTAssertTrue(store.hasOverride(songID: plain.id))
        XCTAssertTrue(store.isSpokenWord(tagged))
        XCTAssertTrue(store.isSpokenWord(plain))

        store.move([tagged, plain], to: .music)
        XCTAssertTrue(store.hasOverride(songID: tagged.id))
        XCTAssertFalse(store.hasOverride(songID: plain.id))
        XCTAssertFalse(store.isSpokenWord(tagged))
        XCTAssertFalse(store.isSpokenWord(plain))
    }

    func testMarkingThePlayingItemChangesItsKindWithoutWaitingForTheNextItem() throws {
        let player = try makePlayer()
        let track = song(UUID().uuidString, duration: 3_600)
        let store = SpokenWordStore.shared
        defer {
            store.setKind(nil, forSongIDs: [track.id])
            store.clearPosition(forSongID: track.id)
        }
        player.currentSong = track
        XCTAssertFalse(player.currentItemIsSpokenWord)

        player.currentTime = 600
        store.setKind(.spokenWord, forSongIDs: [track.id])
        XCTAssertTrue(player.currentItemIsSpokenWord)
        XCTAssertEqual(store.position(forSongID: track.id)?.position, 600)

        store.setKind(.music, forSongIDs: [track.id])
        XCTAssertFalse(player.currentItemIsSpokenWord)
        player.currentTime = 900
        player.rememberSpokenWordPosition(force: true)
        // 标成音乐后进度留着备用, 但音乐播放不再写它。
        XCTAssertEqual(store.position(forSongID: track.id)?.position, 600)
    }

    func testAudiobookLockScreenShowsBookAndPartDuringLyricsRefresh() throws {
        let library = MusicLibrary(storageDirectory: makeDirectory())
        var first = song(UUID().uuidString, genre: "Audiobook", path: "/books/灯塔来信/1035.flac")
        first.title = "1035"
        first.albumTitle = "灯塔来信"
        var chapter = song(UUID().uuidString, genre: "Audiobook", path: "/books/灯塔来信/1036.flac")
        chapter.title = "1036"
        chapter.albumTitle = nil
        library.addSongs([first, chapter])
        let player = try makePlayer(library: library)
        defer { player.currentSong = nil; player.stop() }
        player.currentSong = chapter
        player.playbackSettings.lockScreenLyricsEnabled = true
        player.updateNowPlayingInfo()
        let center = MPNowPlayingInfoCenter.default()
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "灯塔来信")
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyArtist] as? String, "1036")
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyAlbumTitle] as? String, "灯塔来信")
        player.updateNowPlayingInfo(lyricsLineOnly: true)
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "灯塔来信")
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyArtist] as? String, "1036")
    }

    func testAudiobookLockScreenFallsBackToFolderWithoutAlbumTags() throws {
        let player = try makePlayer()
        defer { player.currentSong = nil; player.stop() }
        var chapter = song(UUID().uuidString, genre: "Audiobook", path: "/books/山谷邮局/012.flac")
        chapter.albumTitle = nil
        chapter.title = "012"
        player.currentSong = chapter
        player.updateNowPlayingInfo()
        XCTAssertEqual(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "山谷邮局")
        XCTAssertEqual(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtist] as? String, "012")
    }

    func testAudiobookLockScreenUpdatesEmbeddedChapterAndRoutesRemoteCommands() throws {
        let player = try makePlayer()
        let chapter = song(UUID().uuidString, duration: 600, genre: "Audiobook")
        defer {
            player.seekTask?.cancel()
            player.currentSong = nil
            player.stop()
            SpokenWordStore.shared.clearPosition(forSongID: chapter.id)
        }
        player.currentSong = chapter
        player.duration = 600
        player.spokenWordChapters = [
            MediaChapter(startTime: 0, title: "第一章 来信"),
            MediaChapter(startTime: 300, title: "第二章 灯塔")
        ]
        player.currentTime = 10
        player.refreshCurrentChapter()
        let center = MPRemoteCommandCenter.shared()
        XCTAssertTrue(center.nextTrackCommand.isEnabled)
        XCTAssertFalse(center.skipForwardCommand.isEnabled)
        XCTAssertEqual(player.handleRemoteNextTrackCommand(), .success)
        player.seekTask?.cancel()
        XCTAssertEqual(player.currentTime, 300)
        XCTAssertEqual(player.currentChapterIndex, 1)
        XCTAssertEqual(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtist] as? String, "第二章 灯塔")
        XCTAssertFalse(center.nextTrackCommand.isEnabled)
        XCTAssertEqual(player.handleRemoteNextTrackCommand(), .noSuchContent)
        XCTAssertEqual(player.handleRemotePreviousTrackCommand(), .success)
        player.seekTask?.cancel()
        XCTAssertEqual(player.currentTime, 0)
        XCTAssertEqual(player.currentChapterIndex, 0)
        player.currentTime = 350
        player.refreshCurrentChapter()
        XCTAssertEqual(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtist] as? String, "第二章 灯塔")
        XCTAssertFalse(center.nextTrackCommand.isEnabled)
    }

    func testAudiobookLockScreenChapterControlsStopAtBookBoundary() throws {
        let first = song(UUID().uuidString, genre: "Audiobook")
        let second = song(UUID().uuidString, genre: "Audiobook")
        var other = song(UUID().uuidString, genre: "Audiobook")
        other.albumTitle = "Another Book"
        let player = try makeQueuedPlayer([first, second, other])
        defer { player.currentSong = nil; player.stop() }
        player.updateNowPlayingInfo()
        let center = MPRemoteCommandCenter.shared()
        XCTAssertTrue(center.nextTrackCommand.isEnabled)
        XCTAssertTrue(center.previousTrackCommand.isEnabled)
        XCTAssertFalse(center.skipForwardCommand.isEnabled)
        XCTAssertFalse(center.skipBackwardCommand.isEnabled)
        player.currentIndex = 1
        player.currentSong = second
        player.updateNowPlayingInfo()
        XCTAssertFalse(center.nextTrackCommand.isEnabled)
        XCTAssertEqual(player.handleRemoteNextTrackCommand(), .noSuchContent)
        XCTAssertEqual(player.currentSong?.id, second.id)
    }

    func testAudiobookLockScreenModeAndSkipIntervalsUpdateWhilePaused() async throws {
        let first = song(UUID().uuidString, genre: "Audiobook")
        let second = song(UUID().uuidString, genre: "Audiobook")
        let player = try makeQueuedPlayer([first, second])
        defer { player.currentSong = nil; player.stop() }
        // Allow the player's deferred system-command registration to finish.
        try await Task.sleep(for: .milliseconds(50))
        let center = MPRemoteCommandCenter.shared()
        XCTAssertTrue(center.nextTrackCommand.isEnabled)
        player.playbackSettings.spokenWordLockScreenUsesChapters = false
        player.playbackSettings.spokenWordSkipBackwardSeconds = 10
        player.playbackSettings.spokenWordSkipForwardSeconds = 45
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(player.isPlaying)
        XCTAssertTrue(center.skipForwardCommand.isEnabled)
        XCTAssertTrue(center.skipBackwardCommand.isEnabled)
        XCTAssertFalse(center.nextTrackCommand.isEnabled)
        XCTAssertFalse(center.previousTrackCommand.isEnabled)
        XCTAssertEqual(center.skipBackwardCommand.preferredIntervals, [10])
        XCTAssertEqual(center.skipForwardCommand.preferredIntervals, [45])
        player.playbackSettings.spokenWordLockScreenUsesChapters = true
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(center.nextTrackCommand.isEnabled)
        XCTAssertTrue(center.previousTrackCommand.isEnabled)
        XCTAssertFalse(center.skipForwardCommand.isEnabled)
        XCTAssertFalse(center.skipBackwardCommand.isEnabled)
    }

    func testAudiobookLockScreenModePersistsAndDecodesOlderSettings() throws {
        let old = try JSONDecoder().decode(PlaybackSettings.self, from: Data("{}".utf8))
        XCTAssertTrue(old.spokenWordLockScreenUsesChapters)
        let defaults = try makeDefaults()
        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.spokenWordLockScreenUsesChapters = false
        XCTAssertFalse(PlaybackSettingsStore(defaults: defaults).spokenWordLockScreenUsesChapters)
        XCTAssertFalse(settings.snapshot().spokenWordLockScreenUsesChapters)
        settings.spokenWordLockScreenUsesChapters = true
        XCTAssertTrue(PlaybackSettingsStore(defaults: defaults).spokenWordLockScreenUsesChapters)
    }

    func testAudiobookLockScreenLeavesPodcastAndMusicControlsUnchanged() throws {
        let player = try makePlayer()
        defer { player.currentSong = nil; player.stop() }
        let center = MPRemoteCommandCenter.shared()
        player.currentSong = song(UUID().uuidString, genre: "Podcast")
        player.updateNowPlayingInfo()
        XCTAssertTrue(center.skipForwardCommand.isEnabled)
        XCTAssertTrue(center.skipBackwardCommand.isEnabled)
        XCTAssertFalse(center.nextTrackCommand.isEnabled)
        XCTAssertNil(player.audiobookNowPlayingPresentation)
        let music = song(UUID().uuidString)
        player.currentSong = music
        player.updateNowPlayingInfo()
        XCTAssertTrue(center.nextTrackCommand.isEnabled)
        XCTAssertTrue(center.previousTrackCommand.isEnabled)
        XCTAssertFalse(center.skipForwardCommand.isEnabled)
        XCTAssertFalse(center.skipBackwardCommand.isEnabled)
        XCTAssertEqual(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, music.title)
        player.currentSong = nil
        player.updateNowPlayingInfo()
        XCTAssertFalse(center.nextTrackCommand.isEnabled)
        XCTAssertFalse(center.previousTrackCommand.isEnabled)
    }

    // MARK: - Playback rate and chapter sleep

    func testSpokenWordAndMusicKeepSeparateRates() throws {
        let player = try makePlayer()
        player.playbackSettings.outputMode = .effects
        player.playbackSettings.playbackRate = 1.25
        player.playbackSettings.spokenWordPlaybackRate = 1.5
        XCTAssertEqual(player.requestedPlaybackRate(for: song("m")), 1.25)
        XCTAssertEqual(player.requestedPlaybackRate(for: song("b", genre: "Audiobook")), 1.5)
        player.playbackSettings.outputMode = .highFidelity
        XCTAssertEqual(player.requestedPlaybackRate(for: song("b", genre: "Audiobook")), 1.5)
        XCTAssertEqual(player.outputMode(for: song("b", genre: "Audiobook")), .effects)
        XCTAssertEqual(player.requestedPlaybackRate(for: song("m")), 1)
        XCTAssertEqual(player.outputMode(for: song("m")), .highFidelity)
        XCTAssertEqual(player.playbackSettings.playbackRate, 1.25)
        XCTAssertEqual(player.playbackSettings.outputMode, .highFidelity)
    }

    func testSkipIntervalsFollowTheSettingAndSnapToAGlyph() throws {
        let player = try makePlayer()
        player.playbackSettings.spokenWordSkipBackwardSeconds = 10
        player.playbackSettings.spokenWordSkipForwardSeconds = 44
        XCTAssertEqual(player.spokenWordSkipBackwardSymbol, "gobackward.10")
        XCTAssertEqual(player.playbackSettings.spokenWordSkipForwardSeconds, 45)
        XCTAssertEqual(player.spokenWordSkipForwardSymbol, "goforward.45")
    }

    func testChapterSleepOnTheLastChapterBecomesTrackEndAndCancelClearsIt() throws {
        let player = try makePlayer()
        let book = song("book", duration: 3_600, genre: "Audiobook")
        player.currentSong = book
        player.spokenWordChapters = [
            MediaChapter(startTime: 0, title: "One"),
            MediaChapter(startTime: 1_800, title: "Two"),
        ]

        player.currentChapterIndex = 0
        player.scheduleSleepAtChapterEnd()
        XCTAssertEqual(player.sleepStopAfterChapter, SpokenWordChapterSleepLock(songID: "book", chapterIndex: 0))
        XCTAssertTrue(player.isSleepTimerActive)

        player.currentChapterIndex = 1
        player.scheduleSleepAtChapterEnd()
        XCTAssertNil(player.sleepStopAfterChapter)
        XCTAssertEqual(player.sleepStopAfterSongID, "book")

        player.cancelSleep()
        XCTAssertFalse(player.isSleepTimerActive)
    }

    func testChapterSleepLockIsDroppedWhenAnotherItemPlays() throws {
        let player = try makePlayer()
        player.currentSong = song("book", duration: 3_600, genre: "Audiobook")
        player.spokenWordChapters = [
            MediaChapter(startTime: 0, title: "One"),
            MediaChapter(startTime: 1_800, title: "Two"),
            MediaChapter(startTime: 2_700, title: "Three"),
        ]
        player.currentChapterIndex = 0
        player.scheduleSleepAtChapterEnd()
        player.currentSong = song("other")
        player.enforceChapterSleepLockIfNeeded()
        XCTAssertNil(player.sleepStopAfterChapter)
    }

    // MARK: - Suggestions

    func testEarlySkipsAreCountedOnlyForEarlyManualSkips() throws {
        let track = song("s")
        // Reconstructed through a second center on the same defaults: the
        // skips were persisted.
        let defaults = try makeDefaults()
        let first = SmartNudgeCenter(defaults: defaults)
        first.noteManualSkip(of: track, listened: 2, duration: 240)
        first.noteManualSkip(of: track, listened: 120, duration: 240) // not early
        let second = SmartNudgeCenter(defaults: defaults)
        second.noteManualSkip(of: track, listened: 2, duration: 240)
        let data = try XCTUnwrap(defaults.data(forKey: "primuse.smartNudge.skips.v1"))
        let skips = try JSONDecoder().decode([String: [Date]].self, from: data)
        XCTAssertEqual(skips["s"]?.count, 2)
    }

    func testAcceptingASuggestionRunsItsActionAndClearsIt() async throws {
        let directory = makeDirectory()
        let library = MusicLibrary(
            storageDirectory: directory.appendingPathComponent("library"),
            deferredMaintenanceAllowed: { false },
            searchIndexDefaults: try makeDefaults(),
            lyricsSearchIndexRefresh: { _, _, _ in }
        )
        let track = song("liked")
        library.addSongs([track], affectedSourceIDs: ["local-source"])
        for _ in 0..<200 where library.song(id: "liked") == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let player = try makePlayer(library: library)
        let center = SmartNudgeCenter(defaults: try makeDefaults())

        center.debugPresent(.addToFavorites, song: track)
        let nudge = try XCTUnwrap(center.activeNudge)
        center.accept(nudge, player: player, library: library)
        XCTAssertNil(center.activeNudge)
        for _ in 0..<200 where !library.isLiked(songID: "liked") {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(library.isLiked(songID: "liked"))

        // The sleep prompt only appears while something plays; "stop after
        // this song" locks onto that song.
        player.currentSong = track
        center.debugPresent(.sleepTimer, song: nil)
        let sleep = try XCTUnwrap(center.activeNudge)
        center.accept(sleep, player: player, library: library, variant: 1)
        XCTAssertEqual(player.sleepStopAfterSongID, "liked")
        player.cancelSleep()
    }

    func testTurningSuggestionsOffHidesTheActiveOne() throws {
        let center = SmartNudgeCenter(defaults: try makeDefaults())
        center.debugPresent(.sleepTimer, song: nil)
        XCTAssertNotNil(center.activeNudge)
        center.isEnabled = false
        XCTAssertNil(center.activeNudge)
        center.setKind(.playSimilar, enabled: false)
        XCTAssertFalse(center.isKindEnabled(.playSimilar))
    }

    // MARK: - Batch edit

    func testChangingOnlyTheSongNamePreservesTheCurrentPathAndOtherTags() {
        var initial = song("title-edit")
        initial.filePath = "/Music/Old: name?.m4a"
        initial.artistName = " Artist "
        initial.albumArtistName = nil
        let edits = TagEditorView.metadataEdits(for: initial, fileName: "Old: name?.m4a", fields: [
            (.title, "  New title  "), (.artist, " Artist "), (.album, initial.albumTitle ?? ""),
            (.year, initial.year.map(String.init) ?? "")
        ])
        XCTAssertEqual(edits.map(\.field), [.title])
        var latest = initial
        latest.albumTitle = "Album corrected during editing"
        latest.filePath = "/Music/Moved: name?.m4a"
        let updated = BatchTagEditService.song(latest, applying: edits)
        XCTAssertEqual(updated.title, "New title")
        XCTAssertEqual(updated.filePath, latest.filePath)
        XCTAssertEqual(updated.albumTitle, latest.albumTitle)
        XCTAssertEqual(TagMetadataWritebackField.changedFields(from: latest, to: updated, includesCover: false), [.title])
    }

    func testClearingServerTrackTitleUsesReportedFilenameOnly() {
        var track = song("catalog-track")
        track.title = "Original"
        track.filePath = "/songs/internal-id.flac"
        let fields: [(TagCleanupField, String)] = [(.title, "")]
        let edits = TagEditorView.metadataEdits(for: track, fileName: "01 - Track.flac", fields: fields)
        XCTAssertEqual(edits.map(\.newValue), ["01 - Track.flac"])
        XCTAssertTrue(TagEditorView.metadataEdits(for: track, fileName: "", fields: fields).isEmpty)
    }

    func testProposalsBecomeTheUpdatedRow() {
        var original = song("t")
        original.albumArtistName = nil
        let proposals = [
            TagCleanupProposal(songID: "t", field: .title, oldValue: original.title, newValue: "Clean", reason: .whitespace),
            TagCleanupProposal(songID: "t", field: .artist, oldValue: "Artist", newValue: "New Artist", reason: .assistant),
            TagCleanupProposal(songID: "t", field: .genre, oldValue: nil, newValue: "Pop", reason: .assistant),
            TagCleanupProposal(songID: "t", field: .year, oldValue: nil, newValue: "1999", reason: .assistant),
            TagCleanupProposal(songID: "t", field: .trackNumber, oldValue: nil, newValue: "7", reason: .trackPrefix),
            TagCleanupProposal(songID: "other", field: .title, oldValue: nil, newValue: "Not me", reason: .assistant),
        ]
        let updated = BatchTagEditService.song(original, applying: proposals)
        XCTAssertEqual(updated.title, "Clean")
        XCTAssertEqual(updated.artistName, "New Artist")
        XCTAssertNil(updated.sourceArtistNames)
        XCTAssertEqual(updated.genre, "Pop")
        XCTAssertEqual(updated.year, 1999)
        XCTAssertEqual(updated.trackNumber, 7)
        XCTAssertEqual(updated.albumTitle, "Album")

        // Clearing a title is refused: a song always keeps one.
        let cleared = BatchTagEditService.song(original, applying: [
            TagCleanupProposal(songID: "t", field: .title, oldValue: original.title, newValue: nil, reason: .assistant),
            TagCleanupProposal(songID: "t", field: .album, oldValue: "Album", newValue: nil, reason: .placeholder),
        ])
        XCTAssertEqual(cleared.title, original.title)
        XCTAssertNil(cleared.albumTitle)
    }

    func testUndoRestoresTheFileNotALaggingLibraryRow() {
        // The library row had not read the file's tags yet: no album, a
        // file-name title, no track number.
        var lagging = song("u")
        lagging.title = "01 Song u"
        lagging.albumTitle = nil
        lagging.trackNumber = nil
        var edited = lagging
        edited.albumTitle = "Batch Album"
        let fileBefore = EmbeddedMetadataVerification(
            title: "Real Title", artist: "Real Artist", albumTitle: "Real Album",
            genre: "Pop", year: 2019, trackNumber: 4, discNumber: 1, coverData: nil
        )
        let target = BatchTagEditService.undoTarget(original: lagging, updated: edited, fileBefore: fileBefore)
        XCTAssertEqual(target.albumTitle, "Real Album", "undo puts back the file's album")
        XCTAssertEqual(target.title, "01 Song u", "fields the edit did not touch are left as they were")
        XCTAssertNil(target.trackNumber)

        // Without a file reading (server writes) undo falls back to the row.
        XCTAssertEqual(
            BatchTagEditService.undoTarget(original: lagging, updated: edited, fileBefore: nil).albumTitle,
            nil
        )
    }

    func testCleanupViewOfASongMatchesItsTags() {
        var track = song("t")
        track.trackNumber = 3
        track.discNumber = 1
        track.year = 2001
        let view = BatchTagEditService.cleanupSong(track)
        XCTAssertEqual(view.value(of: .title), "Song t")
        XCTAssertEqual(view.value(of: .artist), "Artist")
        XCTAssertEqual(view.value(of: .album), "Album")
        XCTAssertEqual(view.value(of: .trackNumber), "3")
        XCTAssertEqual(view.value(of: .discNumber), "1")
        XCTAssertEqual(view.value(of: .year), "2001")
        XCTAssertEqual(view.fileName, "/music/t.flac")
    }

    func testCoverScalingProducesAJPEGWithinTheLimit() throws {
        // A 2048×1024 PNG made with ImageIO itself.
        let width = 2048, height = 1024
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let png = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        let scaled = try XCTUnwrap(BatchCoverImage.scaled(png as Data))
        XCTAssertEqual(Array(scaled.prefix(2)), [0xFF, 0xD8], "JPEG")
        let source = try XCTUnwrap(CGImageSourceCreateWithData(scaled as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, 1024)
        XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int, 512)
    }
}


extension ListeningFeaturesTests {
    func testShelfOrderMovesBothWaysAndSurvivesNewAndTemporarilyMissingBooks() throws {
        let defaults = try makeDefaults()
        let first = try XCTUnwrap(SpokenWordShelfOrder.moving("c", onto: "a", visible: ["a", "b", "c"],
                                                            preferred: [], allIDs: ["a", "b", "c"]))
        XCTAssertEqual(first, ["c", "a", "b"])
        defaults.set(SpokenWordShelfOrder.encode(first), forKey: "spokenWord.shelf.order")
        let restored = SpokenWordShelfOrder.decode(try XCTUnwrap(defaults.string(forKey: "spokenWord.shelf.order")))
        XCTAssertEqual(SpokenWordShelfOrder.orderedIDs(["a", "b", "c", "new"], preferred: restored), ["c", "a", "b", "new"])
        XCTAssertEqual(SpokenWordShelfOrder.orderedIDs(["a", "b"], preferred: restored), ["a", "b"])
        XCTAssertEqual(SpokenWordShelfOrder.orderedIDs(["a", "b", "c"], preferred: restored), first)
        XCTAssertEqual(SpokenWordShelfOrder.moving("c", onto: "b", visible: first, preferred: restored,
                                                  allIDs: ["a", "b", "c"]), ["a", "b", "c"])
    }

    func testBookGivenANewIDKeepsItsShelfPlaceHomePickSpeedArchiveAndShowSettings() throws {
        // A folder of untagged files is a book named after the folder until its first tags are read.
        let defaults = try makeDefaults()
        defaults.set(SpokenWordShelfOrder.encode(["a", "folder", "b"]), forKey: SpokenWordShelfOrder.storageKey)
        defaults.set(
            HomeSpotlightSelection(order: .custom, pinnedIDs: ["folder", "c"]).encoded(),
            forKey: HomeSpotlightSelection.booksStorageKey
        )
        SpokenWordShelfOrder.carryStoredBookIDs(renames: ["folder": "album"], defaults: defaults)
        XCTAssertEqual(SpokenWordShelfOrder.decode(try XCTUnwrap(defaults.string(forKey: SpokenWordShelfOrder.storageKey))),
                       ["a", "album", "b"])
        let picks = HomeSpotlightSelection.decode(try XCTUnwrap(defaults.string(forKey: HomeSpotlightSelection.booksStorageKey)))
        XCTAssertEqual(picks.pinnedIDs, ["album", "c"])
        XCTAssertEqual(picks.order, .custom)

        let store = SpokenWordStore(storeURL: makeDirectory().appendingPathComponent("progress.json"))
        store.setPlaybackRate(1.5, forBookID: "folder")
        store.setArchived(true, bookIDs: ["folder"])
        store.carryBookState(renames: ["folder": "album", "unrelated": "other"])
        XCTAssertEqual(store.playbackRate(forBookID: "album"), 1.5)
        XCTAssertTrue(store.isArchived(bookID: "album"))
        // The old id keeps them for a device still grouping the book the old way.
        XCTAssertEqual(store.playbackRate(forBookID: "folder"), 1.5)
        XCTAssertTrue(store.isArchived(bookID: "folder"))
        XCTAssertNil(store.playbackRate(forBookID: "other"))
        // A speed picked for the new book afterwards is not overwritten by carrying again.
        store.setPlaybackRate(2, forBookID: "album")
        store.carryBookState(renames: ["folder": "album"])
        XCTAssertEqual(store.playbackRate(forBookID: "album"), 2)

        let shows = LocalPodcastShowSettingsStore(defaults: defaults)
        shows.update("show-folder") { $0.order = .custom }
        shows.carryShows(renames: ["show-folder": "show-album"])
        XCTAssertEqual(shows.settings(for: "show-album").order, .custom)
        XCTAssertEqual(shows.settings(for: "show-folder"), .default)
    }

    func testShelfOrderPreservesOtherSectionsAndRejectsForeignDrops() {
        let order = ["a", "current", "finished", "b", "unavailable", "c"]
        XCTAssertEqual(SpokenWordShelfOrder.moving("c", onto: "a", visible: ["a", "b", "c"],
                                                  preferred: order, allIDs: ["a", "b", "c", "finished", "current"]),
                       ["c", "current", "finished", "a", "unavailable", "b"])
        XCTAssertNil(SpokenWordShelfOrder.moving("foreign", onto: "a", visible: ["a", "b"], preferred: [], allIDs: ["a", "b"]))
        XCTAssertNil(SpokenWordShelfOrder.moving("a", onto: "a", visible: ["a", "b"], preferred: [], allIDs: ["a", "b"]))
        XCTAssertEqual(SpokenWordShelfOrder.decode("invalid"), [])
        XCTAssertEqual(SpokenWordShelfOrder.decode("[\"a\",\"a\",\"b\"]"), ["a", "b"])
    }

    func testConvertedPodcastUsesEpisodeProgressAndOpensItsLocalShow() async throws {
        let library = MusicLibrary(storageDirectory: makeDirectory())
        var episode = song(UUID().uuidString, path: "/Shows/Night walks/01.flac")
        episode.albumTitle = nil
        let player = try makePlayer(library: library)
        let store = SpokenWordStore.shared
        defer {
            player.currentSong = nil
            store.setKind(nil, forSongIDs: [episode.id])
            store.clearPosition(forSongID: episode.id)
        }
        library.addSongs([episode])
        await library.waitForPendingIndex()
        player.currentSong = episode
        store.move([episode], to: .podcast)
        library.refreshContentClassification()
        await library.waitForPendingIndex()
        try await library.persistNowAndWait().get()
        player.refreshCurrentItemContentKind()

        let show = try XCTUnwrap(SpokenWordBookGrouping.books(from: [SpokenWordBookItem(song: episode)]).first)
        XCTAssertEqual(SpokenWordPlayerText.bookTitle(player), episode.title)
        XCTAssertEqual(SpokenWordPlayerText.author(player), show.title)
        XCTAssertNil(SpokenWordPlayerText.partTitle(player))
        XCTAssertNil(SpokenWordPlayerText.headingPosition(player))
        XCTAssertEqual(PodcastPlayerSheetTarget.show(for: player), .localShow(show.id))
        XCTAssertEqual(PodcastPlayerSheetTarget.details(for: player), .localShow(show.id))
        XCTAssertNil(SpokenWordPlayerText.openablePodcastEpisodeID(player))
        XCTAssertFalse(player.currentItemIsAudiobook)
        XCTAssertEqual(SpokenWordPlayerText.partButtonLabelKey(player, forward: true), "spoken_word_next_item")

        player.spokenWordChapters = [MediaChapter(startTime: 0, title: "River"), MediaChapter(startTime: 90, title: "Bridge")]
        player.currentChapterIndex = 1
        XCTAssertEqual(SpokenWordPlayerText.partButtonLabelKey(player, forward: false), "spoken_word_previous_chapter")
        let position = try XCTUnwrap(SpokenWordPlayerText.headingPosition(player))
        XCTAssertEqual(SpokenWordPlayerText.partTitle(player), "Bridge")
        XCTAssertEqual(position.title, String(format: String(localized: "spoken_word_part_position_format"), 2, 2))
        XCTAssertNil(position.bookFraction)
        XCTAssertNil(position.detail)
        XCTAssertEqual(position.accessibilityValue, position.title)
    }

    func testPausedBookRetainsProgressAndLosesItsPlayingBadge() throws {
        let player = try makePlayer()
        let chapter = song(UUID().uuidString, genre: "Audiobook")
        defer {
            player.currentSong = nil
            SpokenWordStore.shared.clearPosition(forSongID: chapter.id)
        }
        player.currentSong = chapter
        let book = try XCTUnwrap(player.currentBookID)
        XCTAssertTrue(player.currentItemIsAudiobook)
        XCTAssertEqual(SpokenWordPlayerText.partButtonLabelKey(player, forward: true), "spoken_word_next_chapter")
        player.isPlaying = true
        XCTAssertEqual(player.playingBookID, book)
        player.isPlaying = false
        XCTAssertNil(player.playingBookID)
        XCTAssertEqual(player.currentBookID, book)
        XCTAssertNotNil(SpokenWordPlayerText.headingPosition(player)?.bookFraction)
        XCTAssertNil(PodcastPlayerSheetTarget.details(for: player))
        player.isPlaying = true
        XCTAssertEqual(player.playingBookID, book)
        player.isPlaying = false
    }

    func testUnsubscribedFeedEpisodeKeepsItsHeadingWithoutALocalShowRoute() throws {
        let player = try makePlayer()
        var episode = song(UUID().uuidString, genre: "Podcast")
        episode.sourceID = PodcastPlaybackSong.sourceID
        defer { player.currentSong = nil }
        player.currentSong = episode
        XCTAssertEqual(SpokenWordPlayerText.bookTitle(player), episode.title)
        XCTAssertEqual(SpokenWordPlayerText.author(player), episode.albumTitle)
        XCTAssertNil(SpokenWordPlayerText.headingPosition(player))
        XCTAssertNil(PodcastPlayerSheetTarget.show(for: player))
        XCTAssertNil(PodcastPlayerSheetTarget.details(for: player))
    }

    func testSpokenWordSnapshotKeepsShelfSectionsAndChapterQueuesConsistent() async throws {
        let model = SpokenWordBooksModel()
        XCTAssertFalse(model.snapshot.isPrepared)
        var a = song("a", genre: "Audiobook")
        a.albumTitle = "Book A"
        var b = song("b", genre: "Audiobook")
        b.albumTitle = "Book B"
        var c = song("c", genre: "Audiobook")
        c.albumTitle = "Book C"
        var untouched = song("untouched", genre: "Audiobook")
        untouched.albumTitle = "Book D"
        let earlier = Date(timeIntervalSince1970: 1_000)
        let later = earlier.addingTimeInterval(100)
        await model.refresh(
            songs: [untouched, c, b, a],
            positions: [a.id: .init(position: 60, duration: 240, updatedAt: later),
                        b.id: .init(position: 30, duration: 240, updatedAt: earlier)],
            finishedAt: [c.id: later]
        )
        let snapshot = model.snapshot
        XCTAssertTrue(snapshot.isPrepared)
        XCTAssertEqual(snapshot.entriesByID.count, 4)
        XCTAssertEqual(snapshot.nowListening?.songs.map(\.id), [a.id])
        XCTAssertEqual(snapshot.shelf.flatMap(\.songs).map(\.id), [b.id, untouched.id])
        XCTAssertEqual(snapshot.finished.flatMap(\.songs).map(\.id), [c.id])
        XCTAssertEqual(snapshot.inProgress.flatMap { $0.1 }.map(\.id), [a.id, b.id])
        let current = try XCTUnwrap(snapshot.nowListening)
        XCTAssertEqual(snapshot.entriesByID[current.id]?.songs, current.songs)

        await model.refresh(songs: [untouched, c, b, a], positions: [b.id: .init(position: 30, duration: 240, updatedAt: earlier)], finishedAt: [c.id: later])
        XCTAssertEqual(model.snapshot.nowListening?.songs.map(\.id), [b.id])
        XCTAssertEqual(model.snapshot.shelf.flatMap(\.songs).map(\.id), [a.id, untouched.id])
    }

    func testSpokenWordSnapshotUpdatesDetailMetadataAndDropsRemovedBooks() async throws {
        let model = SpokenWordBooksModel()
        var chapter = song("chapter", genre: "Audiobook")
        await model.refresh(songs: [chapter], positions: [:], finishedAt: [:])
        let original = try XCTUnwrap(model.snapshot.shelf.first)
        chapter.title = "Updated chapter"
        chapter.duration = 480
        await model.refresh(songs: [chapter], positions: [:], finishedAt: [:])
        let updated = try XCTUnwrap(model.snapshot.entriesByID[original.id])
        XCTAssertEqual(updated.songs.first?.title, chapter.title)
        XCTAssertEqual(updated.book.items.first?.title, chapter.title)
        XCTAssertEqual(updated.book.totalDuration, 480)
        await model.refresh(songs: [], positions: [:], finishedAt: [:])
        XCTAssertTrue(model.snapshot.isPrepared)
        XCTAssertTrue(model.snapshot.entriesByID.isEmpty)
        XCTAssertTrue(model.snapshot.shelf.isEmpty)
        XCTAssertTrue(model.snapshot.finished.isEmpty)
        XCTAssertNil(model.snapshot.nowListening)
    }

    func testPodcastResumeMixesVisibleLibraryAndSubscribedEpisodesByListeningDate() async throws {
        let library = MusicLibrary(storageDirectory: makeDirectory())
        let source = MusicSource(id: UUID().uuidString, name: "Shelf", type: .audiobookshelf)
        func libraryEpisode(_ id: String) -> Song {
            Song(id: id, title: id, albumID: "show", albumTitle: "Field Notes", duration: 240, fileFormat: .flac,
                 filePath: "/audiobookshelf/items/show/episodes/\(id).flac", sourceID: source.id, genre: "Podcast")
        }
        let first = libraryEpisode("first")
        let next = libraryEpisode("next")
        library.addSongs([first, next])
        await library.waitForPendingIndex()
        XCTAssertEqual(library.localPodcastShowCount, 1)
        XCTAssertEqual(library.localPodcastPreviewSongs.count, 1)
        let showID = try XCTUnwrap(library.localPodcastShowID(forSongID: first.id))

        let progress = SpokenWordStore(storeURL: makeDirectory().appendingPathComponent("resume.json"))
        let date = Date(timeIntervalSince1970: 1_000)
        let url = try XCTUnwrap(URL(string: "https://example.invalid/rss"))
        let show = PodcastShow(id: "subscription", feedURL: url, title: "Subscribed", subscribedAt: date)
        let episode = PodcastEpisode(id: PodcastIdentity.episodeID(showID: show.id, guid: "one"),
                                     showID: show.id, guid: "one", title: "One", enclosureURL: url, firstSeenAt: date)
        func record(_ id: String, after seconds: TimeInterval) {
            progress.adoptServerProgress(songID: id, position: 45, duration: 240, isFinished: false,
                                         updatedAt: date.addingTimeInterval(seconds))
        }
        func recent(_ limit: Int) -> [PodcastResumeItem] {
            PodcastResumeItem.recent(in: library, limit: limit, progress: progress) {
                $0 == episode.id ? (episode, show) : nil
            }
        }

        record(first.id, after: 20)
        record(episode.id, after: 20)
        record(next.id, after: 30)
        XCTAssertEqual(recent(3).map(\.id), [next.id, episode.id, first.id])
        XCTAssertEqual(recent(1).first?.position.position, 45)
        progress.markFinished(true, songIDs: [next.id])
        XCTAssertEqual(recent(1).map(\.id), [episode.id])
        progress.setArchived(true, bookIDs: [showID])
        XCTAssertEqual(recent(3).map(\.id), [episode.id])
        progress.setArchived(false, bookIDs: [showID])
        library.updateDisabledSourceIDs([source.id])
        await library.waitForPendingIndex()
        XCTAssertEqual(recent(3).map(\.id), [episode.id])
    }

    #if os(iOS)
    func testLocalPodcastShelfLoadsFromInitiallyEmptyContent() async throws {
        let library = MusicLibrary(storageDirectory: makeDirectory())
        var episode = song("local-podcast-shelf", genre: "Podcast", path: "/podcast/episode.mp3")
        episode.albumTitle = "Local podcast"
        library.addSongs([episode])
        await library.waitForPendingIndex()
        XCTAssertEqual(library.localPodcastSongs.map(\.id), [episode.id])

        let loaded = expectation(description: "File podcast appears after the empty initial snapshot")
        loaded.assertForOverFulfill = false
        let host = UIHostingController(rootView: ScrollView {
            LazyVStack {
                SpokenWordLibraryContent(collection: .localPodcasts) { snapshot in
                    if let show = snapshot.allEntries.first {
                        Text(show.book.title).onAppear { loaded.fulfill() }
                    }
                }
            }
        }.environment(library))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        host.view.layoutIfNeeded()
        await fulfillment(of: [loaded], timeout: 5)
    }

    func testLargeSpokenWordShelfOnlyBuildsVisibleCells() async throws {
        let defaults = try makeDefaults()
        let library = MusicLibrary(storageDirectory: makeDirectory())
        let player = try makePlayer(library: library)
        let started = ContinuousClock.now
        let snapshot = await Task.detached {
            let items = (0..<2_000).flatMap { book in
                (0..<10).map { chapter in
                    SpokenWordBookItem(id: "shelf-\(book)-\(chapter)", title: "Chapter \(chapter)",
                                      albumTitle: String(format: "Book %04d Novel", book), trackNumber: chapter,
                                      duration: 300)
                }
            }
            return SpokenWordLibrarySnapshot(books: SpokenWordBookGrouping.books(from: items))
        }.value
        print("Shelf preparation (2000 books / 20000 chapters): \(started.duration(to: .now))")
        XCTAssertEqual(snapshot.shelf.count, 2_000)
        var built = Set<String>()
        SpokenWordShelfDiagnostics.didBuildCell = { built.insert($0) }
        defer { SpokenWordShelfDiagnostics.didBuildCell = nil }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let host = UIHostingController(rootView: NavigationStack {
            ScrollView {
                SpokenWordShelfContent(snapshot: snapshot).padding(.horizontal, 16)
            }
        }
            .environment(library)
            .environment(player)
            .environment(AppServices.shared.sourceManager)
            .environment(ThemeService())
            .defaultAppStorage(defaults))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        let mounted = ContinuousClock.now
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(400))
        print("Shelf mounted: \(mounted.duration(to: .now)); built cells: \(built.count)")
        XCTAssertGreaterThan(built.count, 0)
        XCTAssertLessThan(built.count, 100, "Offscreen books must not render artwork or initialize cells")
        built = []
        defaults.set(SpokenWordShelfOrder.encode(Array(snapshot.shelf.map(\.id).reversed())), forKey: "spokenWord.shelf.order")
        try await Task.sleep(for: .milliseconds(200))
        print("Shelf reordered built cells: \(built.count)")
        XCTAssertGreaterThan(built.count, 0)
        XCTAssertLessThan(built.count, 100, "A saved order must not defeat lazy artwork loading")
        func descendants(_ view: UIView) -> [UIScrollView] {
            (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(descendants)
        }
        let scroll = try XCTUnwrap(descendants(host.view).first { $0.contentSize.height > $0.bounds.height })
        let initial = built
        scroll.setContentOffset(CGPoint(x: 0, y: 2_000), animated: false)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(built.subtracting(initial).isEmpty)
        XCTAssertLessThan(built.count, 200)
        defaults.set("list", forKey: "spokenWord.shelf.layout")
        built = []
        try await Task.sleep(for: .milliseconds(300))
        print("Shelf list built cells: \(built.count)")
        XCTAssertGreaterThan(built.count, 0)
        XCTAssertLessThan(built.count, 100)
    }

    func testChapterBackfillWaitsForAnEvictedBookEvenOnWiFi() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let book = root.appendingPathComponent("book.m4b")
        let placeholder = root.appendingPathComponent(".book.m4b.icloud")
        try Data().write(to: placeholder)

        let parked = await MetadataBackfillService.shouldDeferAutomaticLocalRead(
            networkRestricted: false, chapterCountOnly: true
        ) { book }
        XCTAssertTrue(parked)
        let otherMetadata = await MetadataBackfillService.shouldDeferAutomaticLocalRead(
            networkRestricted: false, chapterCountOnly: false
        ) {
            XCTFail("Ordinary Wi-Fi backfill should not probe local availability")
            return book
        }
        XCTAssertFalse(otherMetadata)

        // A downloaded file wins even if an old hidden sibling is still present.
        try Data().write(to: book)
        let available = await MetadataBackfillService.shouldDeferAutomaticLocalRead(
            networkRestricted: false, chapterCountOnly: true
        ) { book }
        XCTAssertFalse(available)
    }

    func testSpokenWordChapterCountUsesEmbeddedChapters() async throws {
        let library = MusicLibrary(storageDirectory: makeDirectory())
        var m4b = song("chapters-m4b", duration: 6 * 3600, genre: "Audiobook", path: "/books/Long.m4b")
        m4b.albumTitle = "带章节的书"
        m4b.contentMetadata = SongContentMetadata(isFileInspectionComplete: true, embeddedChapterCount: 28)
        let parts = (1...3).map { index in
            var item = song("chapters-part-\(index)", genre: "Audiobook")
            item.albumTitle = "分集的书"
            item.trackNumber = index
            return item
        }
        let music = song("chapters-music")
        library.addSongs([m4b] + parts + [music])
        for _ in 0..<200 where library.spokenWordSongs.count != 4 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(library.spokenWordSongs.count, 4)
        XCTAssertEqual(library.spokenWordBookCount, 2)
        XCTAssertEqual(library.spokenWordChapterCount, 28 + 3)
    }

    func testSpokenWordShelfRendersScrollableListAndRemembersLayout() async throws {
        let defaults = try makeDefaults()
        let library = MusicLibrary(storageDirectory: makeDirectory())
        let player = try makePlayer(library: library)
        let songs = (0..<24).map { index in
            var item = song("shelf-layout-\(index)", genre: "Audiobook")
            item.albumTitle = String(format: "长篇有声书 %02d：远方的故事", index / 2 + 1)
            item.artistName = "测试作者"
            item.trackNumber = index % 2 + 1
            return item
        }
        library.addSongs(songs)
        for _ in 0..<200 where library.spokenWordSongs.count != songs.count {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(library.spokenWordSongs.count, songs.count)
        XCTAssertEqual(library.spokenWordBookCount, 12)
        func root(_ identity: Int) -> some View {
            NavigationStack { SpokenWordLibraryView() }
                .environment(library)
                .environment(player)
                .environment(AppServices.shared.sourceManager)
                .environment(ThemeService())
                .environment(\.locale, Locale(identifier: "zh-Hans"))
                .defaultAppStorage(defaults)
                .id(identity)
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let host = UIHostingController(rootView: root(0))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        func descendants<T: UIView>(_ view: UIView, _: T.Type) -> [T] {
            (view as? T).map { [$0] } ?? view.subviews.flatMap { descendants($0, T.self) }
        }
        func capture(_ name: String) {
            host.view.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        try await Task.sleep(for: .milliseconds(450))
        host.view.layoutIfNeeded()
        XCTAssertTrue(descendants(host.view, UISegmentedControl.self).isEmpty)
        capture("spoken-word-bookshelf")
        defaults.set("list", forKey: "spokenWord.shelf.layout")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(defaults.string(forKey: "spokenWord.shelf.layout"), "list")
        host.view.layoutIfNeeded()
        let scroll = try XCTUnwrap(descendants(host.view, UIScrollView.self).first { $0.contentSize.height > $0.bounds.height })
        XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height)
        let listHeight = scroll.contentSize.height
        capture("spoken-word-list")
        scroll.setContentOffset(CGPoint(x: 0, y: scroll.contentSize.height - scroll.bounds.height), animated: false)
        try await Task.sleep(for: .milliseconds(150))
        capture("spoken-word-list-scrolled")
        host.rootView = root(1)
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(defaults.string(forKey: "spokenWord.shelf.layout"), "list")
        host.view.layoutIfNeeded()
        let restoredScroll = try XCTUnwrap(descendants(host.view, UIScrollView.self).first { $0.contentSize.height > $0.bounds.height })
        XCTAssertEqual(restoredScroll.contentSize.height, listHeight, accuracy: 1)
        capture("spoken-word-list-restored")
        defaults.set("bookshelf", forKey: "spokenWord.shelf.layout")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(defaults.string(forKey: "spokenWord.shelf.layout"), "bookshelf")
        capture("spoken-word-bookshelf-restored")
    }
    #endif

    func testHomeBookRevisionFollowsPublishedClassificationChanges() async throws {
        let library = MusicLibrary(storageDirectory: makeDirectory())
        let before = library.spokenWordContentRevision
        var book = song("book", genre: "Audiobook")
        library.addSongs([book])
        for _ in 0..<200 where library.spokenWordSongs.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(library.spokenWordSongs.map(\.id), [book.id])
        XCTAssertGreaterThan(library.spokenWordContentRevision, before)
        let classified = library.spokenWordContentRevision
        book.genre = "Rock"
        library.replaceSongs([book], maintenance: .immediate)
        for _ in 0..<200 where !library.spokenWordSongs.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(library.spokenWordSongs.isEmpty)
        XCTAssertGreaterThan(library.spokenWordContentRevision, classified)
    }

    func testHomeRankingRefreshesAfterReclassificationWithoutNewPlays() async throws {
        let history = PlayHistoryStore.shared
        let originalSpokenWordIDs = history.spokenWordSongIDs
        let library = MusicLibrary(storageDirectory: makeDirectory())
        let model = HomeDiscoveryModel()
        let item = song("ranking-classification-\(UUID().uuidString)")
        let store = SpokenWordStore.shared
        defer {
            store.setKind(nil, forSongIDs: [item.id])
            history.spokenWordSongIDs = originalSpokenWordIDs
        }
        library.addSongs([item])
        for _ in 0..<200 where library.visibleSongs.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(library.visibleSongs.map(\.id), [item.id])
        model.refreshHistory()
        let calendar = ListeningCalendar.current
        func requests() -> [HomeListeningRankingSection.Request] {
            HomeListeningPeriod.allCases.flatMap { period in
                HomeListeningCategory.allCases.map { category in
                    HomeListeningRankingSection.Request(
                        model: model, library: library, period: period, category: category, calendar: calendar
                    )
                }
            }
        }
        let entries = [PlayHistoryStore.Entry(
            songID: item.id, songTitle: item.title, artistName: "Artist", albumTitle: "Album",
            playedAt: Date().addingTimeInterval(-60), listenedSec: 180, sourceID: item.sourceID
        )]
        let collection = library.visibleSongCollectionRevision
        let historyRevision = model.historyRevision
        var cachedRequests = requests()
        for kind: ListeningContentKind in [.spokenWord, .music, .podcast, .music] {
            store.setKind(kind, forSongIDs: [item.id])
            library.refreshContentClassification()
            model.refreshHistory()
            XCTAssertEqual(library.visibleSongCollectionRevision, collection)
            XCTAssertEqual(model.historyRevision, historyRevision)
            let nextRequests = requests()
            for (cached, next) in zip(cachedRequests, nextRequests) {
                XCTAssertNotEqual(cached, next, "\(kind): \(next.period)/\(next.category) must discard its cached ranking")
            }
            let music = PlayHistoryStore.musicEntries(entries, excluding: library.spokenWordSongIDs)
            XCTAssertEqual(music.map(\.songID), kind == .music ? [item.id] : [])
            XCTAssertEqual(nextRequests, requests(), "Unchanged classification must reuse the ranking")
            cachedRequests = nextRequests
        }
    }

    func testRankingArtworkObservesCoverBackfillWithoutReaggregatingHistory() async throws {
        let library = MusicLibrary(storageDirectory: makeDirectory())
        let model = HomeDiscoveryModel()
        var item = song("ranking-backfill-\(UUID().uuidString)")
        item.coverArtFileName = nil
        library.addSongs([item])
        for _ in 0..<200 where library.visibleSongs.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        let request = HomeListeningRankingSection.Request(
            model: model, library: library, period: .week, category: .songs
        )
        let changed = expectation(description: "Ranking artwork observes in-place metadata replacement")
        let before = withObservationTracking {
            ListeningRankArtwork.candidates(preferredSongID: item.id, songIDs: [item.id], library: library)
        } onChange: {
            changed.fulfill()
        }
        XCTAssertEqual(before.count, 1)
        XCTAssertNil(before.first?.coverArtFileName)
        item.coverArtFileName = "ranking-backfilled-cover.jpg"
        library.replaceSongs([item], maintenance: .immediate)
        await fulfillment(of: [changed], timeout: 3)
        let after = ListeningRankArtwork.candidates(preferredSongID: item.id, songIDs: [item.id], library: library)
        XCTAssertEqual(after.first?.coverArtFileName, item.coverArtFileName)
        XCTAssertEqual(request, HomeListeningRankingSection.Request(
            model: model, library: library, period: .week, category: .songs
        ))
    }

    func testHomeRankingExcludesNonMusicAcrossCategoriesAndPeriods() throws {
        let calendar = ListeningCalendar.make(
            locale: Locale(identifier: "zh_CN"), timeZone: try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        )
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 10, day: 29, hour: 12)))
        let music = song("ranking-music", path: "/music/album/music.flac")
        let book = song("ranking-book", path: "/music/album/book.flac")
        let localPodcast = song("ranking-local-podcast", path: "/music/album/podcast.flac")
        let songs = [music, book, localPodcast]
        let folders = LibraryFolderIndexBuilder.build(
            sources: [.init(sourceID: music.sourceID, displayName: "Local", scanRoots: ["/music"], pathSemantics: .hierarchical)],
            songs: songs
        )
        let identities = songs.map { (id: $0.id, source: $0.sourceID) } + [
            (id: "podcast:ranking-episode", source: "old-source"),
            (id: "legacy-episode", source: PodcastPlaybackSong.sourceID),
            (id: "radio:ranking-station", source: "server-source"),
            (id: "legacy-station", source: RadioStation.playbackSourceID),
        ]
        let dates = [
            now.addingTimeInterval(-60),
            try XCTUnwrap(HomeListeningPeriod.week.previousInterval(now: now, calendar: calendar)).start.addingTimeInterval(60),
            try XCTUnwrap(HomeListeningPeriod.month.previousInterval(now: now, calendar: calendar)).start.addingTimeInterval(60),
        ]
        let entries = dates.flatMap { date in
            identities.map { identity in
                PlayHistoryStore.Entry(
                    songID: identity.id, songTitle: identity.id, artistName: "Artist", albumTitle: "Album",
                    playedAt: date, listenedSec: 180, sourceID: identity.source
                )
            }
        }
        let musicEntries = PlayHistoryStore.musicEntries(entries, excluding: [book.id, localPodcast.id])
        XCTAssertEqual(musicEntries.count, dates.count)
        XCTAssertEqual(Set(musicEntries.map(\.songID)), [music.id])
        let songsByID = Dictionary(uniqueKeysWithValues: songs.map { ($0.id, $0) })
        for period in HomeListeningPeriod.allCases {
            let interval = period.interval(now: now, calendar: calendar)
            let expectedCount = dates.filter { $0 >= interval.start && $0 <= interval.end }.count
            for category in HomeListeningCategory.allCases {
                let ranks = HomeListeningRanking.ranks(
                    events: musicEntries.map(\.listeningEvent), songs: songsByID, folders: folders,
                    period: period, category: category, now: now, calendar: calendar
                )
                XCTAssertEqual(ranks.count, 1, "\(period)/\(category)")
                let rank = try XCTUnwrap(ranks.first)
                XCTAssertEqual(rank.songIDs, [music.id])
                XCTAssertEqual(rank.playCount, expectedCount)
                XCTAssertEqual(rank.listenedSeconds, Double(expectedCount) * 180)
                XCTAssertFalse(rank.isNewEntry)
                XCTAssertEqual(rank.positionsGained, period == .all ? nil : 0)
            }
        }
    }

    func testHomeBookProjectionKeepsChapterOrderAndTracksProgressAndRemoval() async {
        let model = SpokenWordBooksModel()
        var first = song("chapter-1", genre: "Audiobook")
        first.trackNumber = 1
        var second = song("chapter-2", genre: "Audiobook")
        second.trackNumber = 2
        let position = SpokenWordStore.StoredPosition(position: 60, duration: 240, updatedAt: Date())
        await model.refresh(songs: [second, first], positions: [first.id: position], finishedAt: [:])
        XCTAssertEqual(model.inProgress.count, 1)
        XCTAssertEqual(model.inProgress.first?.1.map(\.id), [first.id, second.id])
        let before = model.inProgress.first?.0.fractionComplete ?? 0

        await model.refresh(songs: [second, first], positions: [second.id: position], finishedAt: [first.id: Date()])
        XCTAssertGreaterThan(model.inProgress.first?.0.fractionComplete ?? 0, before)
        await model.refresh(songs: [second, first], positions: [:], finishedAt: [first.id: Date(), second.id: Date()])
        XCTAssertTrue(model.inProgress.isEmpty)
        await model.refresh(songs: [first], positions: [first.id: position], finishedAt: [:])
        XCTAssertEqual(model.inProgress.count, 1)
        await model.refresh(songs: [], positions: [first.id: position], finishedAt: [:])
        XCTAssertTrue(model.inProgress.isEmpty)
    }

    func testHomeBookProjectionRejectsOlderComputationAfterLibraryClears() async {
        let model = SpokenWordBooksModel()
        let songs = (0..<10_000).map { song("chapter-\($0)", genre: "Audiobook") }
        let position = SpokenWordStore.StoredPosition(position: 60, duration: 240, updatedAt: Date())
        let older = Task {
            await model.refresh(songs: songs, positions: [songs[0].id: position], finishedAt: [:])
        }
        while model.requestRevision == 0 { await Task.yield() }
        await model.refresh(songs: [], positions: [:], finishedAt: [:])
        await older.value
        XCTAssertTrue(model.inProgress.isEmpty)
    }

    func testCancelledHomeBookRefreshPreservesCurrentProjection() async {
        let model = SpokenWordBooksModel()
        let book = song("chapter", genre: "Audiobook")
        await model.refresh(songs: [book], positions: [book.id: .init(position: 60, duration: 240, updatedAt: Date())], finishedAt: [:])
        let cancelled = Task { await model.refresh(songs: [], positions: [:], finishedAt: [:]) }
        cancelled.cancel()
        await cancelled.value
        XCTAssertEqual(model.inProgress.first?.1.map(\.id), [book.id])
    }

    func testLyricsPreparationKeepsManualTranslationsWhenDisabledAndAfterEdits() async throws {
        let service = LyricsTranslationPreparer()
        var line = LyricLine(id: "line", timestamp: 1, text: "I am walking home tonight.", manualTranslation: .init(text: "今晚我走路回家", languageCode: "zh-Hans", source: .localEditor))
        let disabled = try await service.prepare(lyrics: [line], targetLanguageCode: "zh-Hans", enabled: false)
        XCTAssertEqual(disabled.manualTranslations[line.id], "今晚我走路回家")
        XCTAssertTrue(disabled.groups.isEmpty)
        let enabled = try await service.prepare(lyrics: [line], targetLanguageCode: "zh-Hans", enabled: true)
        XCTAssertEqual(enabled, disabled)
        line.manualTranslation?.text = "更新后的译文"
        let edited = try await service.prepare(lyrics: [line], targetLanguageCode: "zh-Hans", enabled: false)
        XCTAssertEqual(edited.manualTranslations[line.id], "更新后的译文")
    }

    func testLyricsPreparationCacheSeparatesTargetsAndContentWithSameLineIDs() async throws {
        let service = LyricsTranslationPreparer()
        let english = LyricLine(id: "line", timestamp: 1, text: "The sun is shining brightly in the beautiful blue sky.", metadataLines: ["[language:en]"])
        let toChinese = try await service.prepare(lyrics: [english], targetLanguageCode: "zh-Hans", enabled: true)
        XCTAssertEqual(toChinese.groups.flatMap(\.candidates).map(\.text), [english.text])
        let toEnglish = try await service.prepare(lyrics: [english], targetLanguageCode: "en", enabled: true)
        XCTAssertTrue(toEnglish.groups.isEmpty)
        var edited = english
        edited.text = "The moon is rising over the quiet mountains tonight."
        let changed = try await service.prepare(lyrics: [edited], targetLanguageCode: "zh-Hans", enabled: true)
        XCTAssertEqual(changed.groups.flatMap(\.candidates).map(\.text), [edited.text])
        let reused = try await service.prepare(lyrics: [english], targetLanguageCode: "zh-Hans", enabled: true)
        XCTAssertEqual(reused, toChinese)
    }

    func testLyricsPreparationLeavesSkippedSourceLanguagesUntranslated() async throws {
        let service = LyricsTranslationPreparer()
        let english = LyricLine(id: "line", timestamp: 1, text: "The sun is shining brightly in the beautiful blue sky.", metadataLines: ["[language:en]"])
        let translated = try await service.prepare(lyrics: [english], targetLanguageCode: "zh-Hans", enabled: true)
        XCTAssertEqual(translated.groups.flatMap(\.candidates).map(\.text), [english.text])
        let skipped = try await service.prepare(
            lyrics: [english], targetLanguageCode: "zh-Hans",
            skippedSourceLanguageCodes: ["en"], enabled: true
        )
        XCTAssertTrue(skipped.groups.isEmpty)
        XCTAssertFalse(skipped.requiresPreparation)
    }

    func testSkippedLanguageSummaryLeavesOutTheTargetLanguage() {
        let names = ["en": "English", "ja": "Japanese", "zh-Hans": "Chinese, Simplified"]
        let summary = LyricsTranslationSettingsStore.skippedLanguagesSummary(
            ["ja", "zh-Hans", "en"],
            targetLanguageCode: "zh-Hans",
            displayName: { names[$0] ?? $0 }
        )
        XCTAssertTrue(summary.contains("English"))
        XCTAssertTrue(summary.contains("Japanese"))
        XCTAssertFalse(summary.contains("Chinese"))
        XCTAssertEqual(
            LyricsTranslationSettingsStore.normalizedSkippedLanguageCodes(["en-US", "ja", "en", "zh-TW"]),
            ["en", "ja", "zh-Hant"]
        )
    }

    func testCancelledLyricsPreparationDoesNotReturnCachedResult() async throws {
        let service = LyricsTranslationPreparer()
        _ = try await service.prepare(lyrics: [], targetLanguageCode: "en", enabled: false)
        let cancelled = Task { try await service.prepare(lyrics: [], targetLanguageCode: "en", enabled: false) }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled preparation must not publish even a cached result")
        } catch is CancellationError {
        }
    }

    func testLyricsPreparationExcludesHeadersAndCreditsButPreservesAuthoredTranslations() async throws {
        let service = LyricsTranslationPreparer()
        let header = LyricLine(id: "title", timestamp: 0, text: "English Nights (Live) - The Travelers",
                              manualTranslation: .init(text: "用户写下的标题译文", languageCode: "zh-Hans", source: .localEditor))
        let lyrics = [header,
                      LyricLine(id: "credit1", timestamp: 1, text: "Lyrics by: Christopher Alexander"),
                      LyricLine(id: "credit2", timestamp: 2, text: "Produced by William Anderson"),
                      LyricLine(id: "credit3", timestamp: 3, text: "Guitar solo: Michael Thompson"),
                      LyricLine(id: "body", timestamp: 20, text: "今天我们一起走在回家的路上")]
        let result = try await service.prepare(
            lyrics: lyrics, targetLanguageCode: "zh-Hans", enabled: true,
            songContext: .init(title: "English Nights", artist: "The Travelers")
        )
        XCTAssertTrue(result.groups.isEmpty)
        XCTAssertFalse(result.requiresPreparation)
        XCTAssertEqual(result.manualTranslations, [header.id: "用户写下的标题译文"])
        XCTAssertEqual(lyrics[0], header)
    }

    func testLyricsPreparationKeepsForeignSungLinesAfterExcludingMetadata() async throws {
        let service = LyricsTranslationPreparer()
        let lyrics = [LyricLine(id: "title", timestamp: 0, text: "全世界谁倾听你(Live)-林宥嘉(Yoga Lin)"),
                      LyricLine(id: "credit", timestamp: 1, text: "作曲：ASKA"),
                      LyricLine(id: "chinese", timestamp: 10, text: "今天我们一起走在回家的路上"),
                      LyricLine(id: "english", timestamp: 20, text: "Small boats cross blue bays")]
        let result = try await service.prepare(
            lyrics: lyrics, targetLanguageCode: "zh-Hans", enabled: true,
            songContext: .init(title: "全世界谁倾听你", artist: "林宥嘉")
        )
        XCTAssertEqual(result.groups.map(\.sourceLanguageCode), ["en"])
        XCTAssertEqual(result.groups.flatMap(\.candidates).map(\.id), ["english"])
    }

    func testJapaneseLyricsTaggedPersianAreTranslatedAsJapanese() async throws {
        let service = LyricsTranslationPreparer()
        let texts = ["君の名前を呼んだ夜", "夢の中でまた会えるかな", "桜吹雪", "ずっとそばにいてほしい"]
        let lyrics = texts.enumerated().map {
            LyricLine(
                id: "line\($0.offset)", timestamp: 10 + Double($0.offset) * 5, text: $0.element,
                metadataLines: $0.offset == 0 ? ["[la:fa]"] : nil
            )
        }
        let result = try await service.prepare(lyrics: lyrics, targetLanguageCode: "zh-Hans", enabled: true)
        XCTAssertEqual(result.groups.map(\.sourceLanguageCode), ["ja"])
        XCTAssertEqual(Set(result.groups.flatMap(\.candidates).map(\.id)), Set(lyrics.map(\.id)))
    }

    func testLyricsPreparationExcludesProductionRolesWithEnglishNames() async throws {
        let service = LyricsTranslationPreparer()
        let credits = ["配唱制作人：kent王健", "录音室：1803 Studio", "混音室：Hot Music Studio",
                       "制作团队：KingStar音乐社团", "企划营销：梦童娱乐"]
        let lyrics = credits.enumerated().map {
            LyricLine(id: "credit\($0.offset)", timestamp: 10 + Double($0.offset), text: $0.element)
        } + [LyricLine(id: "body", timestamp: 20, text: "今天我们一起走在回家的路上")]
        let chinese = try await service.prepare(lyrics: lyrics, targetLanguageCode: "zh-Hans", enabled: true)
        XCTAssertTrue(chinese.groups.isEmpty)
        XCTAssertFalse(chinese.requiresPreparation)
        let english = try await service.prepare(lyrics: lyrics, targetLanguageCode: "en", enabled: true)
        XCTAssertEqual(english.groups.flatMap(\.candidates).map(\.id), ["body"])
    }

    func testLyricsPreparationCacheIncludesSongMetadata() async throws {
        let service = LyricsTranslationPreparer()
        let lyrics = [LyricLine(id: "title", timestamp: 0, text: "English Nights - The Travelers"),
                      LyricLine(id: "body", timestamp: 20, text: "今天我们一起走在回家的路上")]
        let unknown = try await service.prepare(lyrics: lyrics, targetLanguageCode: "fr", enabled: true)
        XCTAssertTrue(unknown.groups.flatMap(\.candidates).contains { $0.id == "title" })
        let known = try await service.prepare(
            lyrics: lyrics, targetLanguageCode: "fr", enabled: true,
            songContext: .init(title: "English Nights", artist: "The Travelers")
        )
        XCTAssertEqual(known.groups.flatMap(\.candidates).map(\.id), ["body"])
        let reused = try await service.prepare(lyrics: lyrics, targetLanguageCode: "fr", enabled: true)
        XCTAssertEqual(reused, unknown)
    }
}

final class PodcastVideoHTTPFixture: @unchecked Sendable {
    private let listener: NWListener
    private let payload: Data
    private let contentType: String
    private let queue = DispatchQueue(label: "podcast-video-fixture")
    private let lock = NSLock()
    private var started = false
    private var connections: [NWConnection] = []

    init(payload: Data, contentType: String = "video/mp4") throws {
        self.payload = payload
        self.contentType = contentType
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [self] state in
                let result: Result<UInt16, Error>
                switch state {
                case .ready: result = .success(listener.port!.rawValue)
                case .failed(let error): result = .failure(error)
                default: return
                }
                let first = lock.withLock {
                    if started { return false }
                    started = true
                    return true
                }
                if first { continuation.resume(with: result) }
            }
            listener.newConnectionHandler = { [self] connection in
                lock.withLock { connections.append(connection) }
                connection.start(queue: queue)
                receive(connection, accumulated: Data())
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.stateUpdateHandler = nil
        listener.newConnectionHandler = nil
        listener.cancel()
        lock.withLock { connections }.forEach { $0.cancel() }
    }

    private func receive(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, complete, error in
            var bytes = accumulated
            bytes.append(data ?? Data())
            guard let end = bytes.range(of: Data("\r\n\r\n".utf8)),
                  let header = String(data: bytes[..<end.lowerBound], encoding: .utf8) else {
                if !complete, error == nil { receive(connection, accumulated: bytes) }
                else { connection.cancel() }
                return
            }
            let lines = header.components(separatedBy: "\r\n")
            let method = lines[0].split(separator: " ").first ?? ""
            var status = "200 OK"
            var contentType = self.contentType
            var extra = "Accept-Ranges: bytes\r\n"
            var body = payload
            if method == "PROPFIND" {
                status = "207 Multi-Status"
                contentType = "application/xml"
                body = Data("""
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:">
                <D:response><D:href>/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                <D:response><D:href>/episode.mp4</D:href><D:propstat><D:prop><D:displayname>episode.mp4</D:displayname><D:resourcetype/><D:getcontentlength>\(payload.count)</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                </D:multistatus>
                """.utf8)
            } else if let range = lines.first(where: { $0.lowercased().hasPrefix("range: bytes=") }) {
                let parts = range.dropFirst("Range: bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
                let start = Int(parts.first ?? "") ?? 0
                let end = min(Int(parts.last ?? "") ?? (payload.count - 1), payload.count - 1)
                if start >= 0, start <= end {
                    status = "206 Partial Content"
                    extra += "Content-Range: bytes \(start)-\(end)/\(payload.count)\r\n"
                    body = payload.subdata(in: start..<(end + 1))
                } else {
                    status = "416 Range Not Satisfiable"
                    body = Data()
                }
            }
            var response = Data("HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\n\(extra)Connection: close\r\n\r\n".utf8)
            if method != "HEAD" { response.append(body) }
            connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
