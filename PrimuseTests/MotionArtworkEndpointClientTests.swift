#if os(iOS)
import Foundation
import AVFoundation
import ImageIO
import MediaPlayer
import UniformTypeIdentifiers
import UIKit
import SwiftUI
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class LockScreenArtworkFallbackTests: XCTestCase {
    private func playerForWallpaper() throws -> AudioPlayerService {
        guard LockScreenMotionArtworkPublisher.supportsFullScreenArtwork else {
            throw XCTSkip("Device has no 3:4 Now Playing artwork slot")
        }
        let keys = [PlayerAppearancePreferences.animatedArtworkEnabledKey,
                    PlayerAppearancePreferences.lockScreenAnimatedArtworkKey,
                    PlayerAppearancePreferences.lockScreenFullScreenArtworkKey]
        let previous = keys.map { UserDefaults.standard.object(forKey: $0) }
        for key in keys { UserDefaults.standard.set(true, forKey: key) }
        let suite = "LockScreenArtworkTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let player = AudioPlayerService(
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            musicSessionMemoryStore: MusicSessionMemoryStore(defaults: defaults, url: directory.appendingPathComponent("music.json")),
            activateAudioSession: { _ in }
        )
        addTeardownBlock { @MainActor in
            player.clearNowPlayingInfo()
            for (key, value) in zip(keys, previous) { UserDefaults.standard.set(value, forKey: key) }
            defaults.removePersistentDomain(forName: suite)
            try FileManager.default.removeItem(at: directory)
        }
        return player
    }

    private func image(_ color: UIColor) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 128, height: 128)).image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
        }
    }

    private func song(reference: String) -> Song {
        Song(id: UUID().uuidString, title: "Wallpaper test", fileFormat: .flac,
             filePath: "/album/track.flac", sourceID: "wallpaper-test", coverArtFileName: reference)
    }

    private func installSelected(_ data: Data) throws -> String {
        let store = MetadataAssetStore.shared
        let filename = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let directory = store.customArtworkDirectoryURL
        let url = directory.appendingPathComponent(filename + ".jpg")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: url, options: .withoutOverwriting)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return "selected-" + filename + ".jpg"
    }

    @available(iOS 26.0, *)
    private func expectArtwork(_ player: AudioPlayerService, squareMotion: Bool) async throws {
        for _ in 0..<150 {
            if let info = player.cachedNowPlayingInfo, info[MPNowPlayingInfoProperty3x4AnimatedArtwork] != nil {
                let supportsSquare = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys.contains(MPNowPlayingInfoProperty1x1AnimatedArtwork)
                XCTAssertEqual(info[MPNowPlayingInfoProperty1x1AnimatedArtwork] != nil, squareMotion && supportsSquare)
                return
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTFail("The current song never published a 3:4 rendition")
    }

    #if targetEnvironment(simulator)
    func testSimulatorPublishesPlaybackStateEvenWhenTheAudioSessionCannotInferIt() throws {
        guard #available(iOS 27, *) else { throw XCTSkip() }
        let player = try playerForWallpaper()
        let center = MPNowPlayingInfoCenter.default()
        player.currentSong = song(reference: "")
        player.playbackKind = .liveRadio

        player.isPlaying = true
        player.updateNowPlayingInfo()
        XCTAssertEqual(center.playbackState, .playing)
        player.isPlaying = false
        player.updateNowPlayingInfo(lyricsLineOnly: true)
        XCTAssertEqual(center.playbackState, .paused)
        player.currentSong = nil
        player.updateNowPlayingInfo()
        XCTAssertEqual(center.playbackState, .stopped)
    }
    #endif

    func testSelectedJPEGFallsBackAfterAnimationInspection() async throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip() }
        let player = try playerForWallpaper()
        let previousPlayer = try playerForWallpaper()
        let picture = image(.orange)
        player.currentSong = song(reference: try installSelected(XCTUnwrap(picture.jpegData(compressionQuality: 0.9))))
        player.updateNowPlayingArtwork(picture)
        previousPlayer.clearNowPlayingInfo()
        try await expectArtwork(player, squareMotion: false)
    }

    func testServerCoverAvailableOnlyInPublishedImage() async throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip() }
        let player = try playerForWallpaper()
        let track = song(reference: "https://art.example.invalid/" + UUID().uuidString)
        player.currentSong = track
        XCTAssertNil(CachedArtworkView.largestLocalCoverData(
            songID: track.id, coverRef: track.coverArtFileName, sourceID: track.sourceID, filePath: track.filePath
        ))
        player.updateNowPlayingArtwork(image(.blue))
        try await expectArtwork(player, squareMotion: false)
        let first = try XCTUnwrap(player.cachedNowPlayingInfo?[MPNowPlayingInfoProperty3x4AnimatedArtwork] as? MPMediaItemAnimatedArtwork)
        player.updateNowPlayingArtwork(image(.red))
        try await expectArtwork(player, squareMotion: false)
        let second = try XCTUnwrap(player.cachedNowPlayingInfo?[MPNowPlayingInfoProperty3x4AnimatedArtwork] as? MPMediaItemAnimatedArtwork)
        XCTAssertFalse(first === second)
    }

    func testValidSelectedGIFKeepsMotionAheadOfStillWallpaper() async throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip() }
        let player = try playerForWallpaper()
        let gif = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(gif, UTType.gif.identifier as CFString, 2, nil))
        for color in [UIColor.orange, .blue] {
            let frame = try XCTUnwrap(image(color).cgImage)
            CGImageDestinationAddImage(destination, frame, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.5]] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        XCTAssertTrue(try XCTUnwrap(ArtworkImageCompatibility.inspect(gif as Data)).isAnimated)
        player.currentSong = song(reference: try installSelected(gif as Data))
        player.updateNowPlayingArtwork(image(.gray))
        try await expectArtwork(player, squareMotion: true)
        let motion = try XCTUnwrap(player.cachedNowPlayingInfo?[MPNowPlayingInfoProperty3x4AnimatedArtwork] as? MPMediaItemAnimatedArtwork)
        player.updateNowPlayingArtwork(image(.red))
        // 可用动图继续沿用同一份系统素材，替换静态小封面不会触发壁纸重做。
        let afterReplacement = player.cachedNowPlayingInfo?[MPNowPlayingInfoProperty3x4AnimatedArtwork] as? MPMediaItemAnimatedArtwork
        XCTAssertTrue(motion === afterReplacement)
    }
}

final class MotionArtworkEndpointClientTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 2_000_000_000)

    func testScriptAssetDomainsCannotAuthorizeCredentialsOrLocalCrossHostRequests() throws {
        let endpoint = try XCTUnwrap(URL(string: "https://motion.example.test/lookup"))
        let hosts = ["*.cdn.example.test", "192.168.0.1"]
        XCTAssertTrue(MotionArtworkEndpointClient.isAuthorizedScriptAssetURL(
            URL(string: "https://a.cdn.example.test/cover.mp4")!, configuredEndpoint: endpoint, allowedHosts: hosts))
        for value in [
            "https://cdn.example.test.evil.test/cover.mp4", "https://user:secret@a.cdn.example.test/cover.mp4",
            "http://a.cdn.example.test/cover.mp4", "https://192.168.0.1/cover.mp4", "file:///tmp/cover.mp4",
        ] {
            XCTAssertFalse(MotionArtworkEndpointClient.isAuthorizedScriptAssetURL(
                URL(string: value)!, configuredEndpoint: endpoint, allowedHosts: hosts))
        }
    }

    @MainActor
    func testScriptedLookupDownloadsAndDecodesVideoThroughTheSharedClient() async throws {
        let file = try await makeArtworkVideo()
        defer { try? FileManager.default.removeItem(at: file) }
        let host = UUID().uuidString + ".example.test"
        let endpoint = try XCTUnwrap(URL(string: "https://\(host)/lookup"))
        let media = try XCTUnwrap(URL(string: "https://\(host)/cover.mp4"))
        MotionArtworkEndpointURLProtocol.configure(url: endpoint, body: Data("{\"url\":\"\(media.absoluteString)\"}".utf8))
        MotionArtworkEndpointURLProtocol.configure(url: media, body: try Data(contentsOf: file))
        let configuration = MotionArtworkEndpointClient.ephemeralConfiguration()
        configuration.protocolClasses = [MotionArtworkEndpointURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var config = ScraperConfig(id: host, name: "Fixture", version: 1, rateLimit: 0, capabilities: ["dynamicCover"])
        config.dynamicCover = .init(url: endpoint.absoluteString, method: "GET",
            rule: .init(fields: ["coverUrl": .init(path: "url"), "kind": .init(value: "video")], array: true))
        let scraper = ConfigurableScraper(config: config, session: session, requestPool: .init())
        let (waitForReopen, reopen) = AsyncStream<Void>.makeStream()
        defer { reopen.finish() }
        let client = makeClient(beforeResolveReturn: { for await _ in waitForReopen {} })
        let input = lookupInput()
        let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let cache = ArtworkAnimationDiskCache(directory: cacheRoot)
        let store = PlaybackMotionArtworkStore()
        let request = PlaybackMotionArtworkStore.Request(diskKey: host, songID: host, albumID: nil, allowExpensiveNetwork: false)
        let first = Task {
            try await store.download(request, cache: cache, whileCurrent: { true }) {
                try await client.resolve(endpoint: endpoint, input: input, requestKey: host,
                                         allowExpensiveNetwork: false, scraper: scraper)
            }
        }
        for _ in 0..<200 where MotionArtworkEndpointURLProtocol.requests(url: media).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(MotionArtworkEndpointURLProtocol.requests(url: media).count, 1)
        first.cancel()
        Task { @MainActor in reopen.finish() }
        let result = try await store.download(request, cache: cache, whileCurrent: { true }) {
            XCTFail("Reopening the player must join the ongoing transfer")
            return .notFound
        }
        do { _ = try await first.value; XCTFail("A dismissed view must not install its result") }
        catch is CancellationError {}
        guard case .video(let url) = result?.content else { return XCTFail("Expected video") }
        XCTAssertEqual(try Data(contentsOf: url), try Data(contentsOf: file))
        let registry = MotionCoverServiceMaterialRegistry.shared
        for _ in 0..<100 where registry.material(songID: host, albumID: nil) == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let material = try XCTUnwrap(registry.material(songID: host, albumID: nil))
        XCTAssertTrue(material.isVideo)
        XCTAssertEqual(try Data(contentsOf: material.fileURL), try Data(contentsOf: file))
        XCTAssertEqual(MotionArtworkEndpointURLProtocol.requests(url: endpoint).count, 1)
        XCTAssertEqual(MotionArtworkEndpointURLProtocol.requests(url: media).count, 1)
    }

    @MainActor
    func testBuiltInMotionScriptResolvesPlaylistsAndDecodesVideo() async throws {
        let file = try await makeArtworkVideo()
        defer { try? FileManager.default.removeItem(at: file) }
        var config = try XCTUnwrap(ScraperConfigStore.shared.config(for: "m8tec"))
        config.rateLimit = 0
        let endpoint = try XCTUnwrap(URL(string: try XCTUnwrap(config.dynamicCover?.url)))
        var query = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        query.queryItems = [URLQueryItem(name: "album", value: "Example Album"),
                           URLQueryItem(name: "artist", value: "Example Artist")]
        let lookup = try XCTUnwrap(query.url)
        let master = URL(string: "https://fixture.mzstatic.com/artwork/master.m3u8")!
        let rendition = URL(string: "https://fixture.mzstatic.com/artwork/square.m3u8")!
        let media = URL(string: "https://fixture.mzstatic.com/artwork/cover.mp4")!
        let response = try JSONSerialization.data(withJSONObject: [
            "url": master.absoluteString, "artist": "Example Artist", "album": "Example Album"
        ])
        MotionArtworkEndpointURLProtocol.configure(url: lookup, body: response)
        query.queryItems?.reverse()
        MotionArtworkEndpointURLProtocol.configure(url: try XCTUnwrap(query.url), body: response)
        MotionArtworkEndpointURLProtocol.configure(url: master, body: Data("""
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=9000000,RESOLUTION=2160x2160,CODECS="avc1.640028"
        too-large.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=500000,RESOLUTION=960x960,CODECS="avc1.640028"
        square.m3u8
        """.utf8))
        MotionArtworkEndpointURLProtocol.configure(url: rendition, body: Data("""
        #EXTM3U
        #EXT-X-MAP:URI="cover.mp4"
        #EXTINF:2.0,
        cover.mp4
        #EXT-X-ENDLIST
        """.utf8))
        let bytes = try Data(contentsOf: file)
        MotionArtworkEndpointURLProtocol.configure(url: media, body: bytes)
        let configuration = MotionArtworkEndpointClient.ephemeralConfiguration()
        configuration.protocolClasses = [MotionArtworkEndpointURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let scraper = ConfigurableScraper(config: config, session: session, requestPool: .init())
        let result = try await makeClient().resolve(endpoint: endpoint, input: lookupInput(),
            requestKey: UUID().uuidString, allowExpensiveNetwork: false, scraper: scraper)
        guard case .video(let received) = result else { return XCTFail("Expected decoded video") }
        XCTAssertEqual(received, bytes)
        XCTAssertEqual(MotionArtworkEndpointURLProtocol.requests(url: rendition).count, 1)
    }

    @MainActor
    func testVideoArtworkNormalizesTimestampsAcrossRepeatedLoops() async throws {
        let url = try await makeArtworkVideo()
        defer { try? FileManager.default.removeItem(at: url) }
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let sourceRange = try await track.load(.timeRange)
        let shiftedAsset = AVMutableComposition()
        let shiftedTrack = try XCTUnwrap(shiftedAsset.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid))
        try shiftedTrack.insertTimeRange(sourceRange, of: track, at: CMTime(seconds: 10, preferredTimescale: 600))
        let range = try await shiftedTrack.load(.timeRange)
        XCTAssertGreaterThan(range.duration.seconds, sourceRange.duration.seconds, "The fixture includes a leading empty edit")
        let frames = MotionArtworkVideoFrames(asset: shiftedAsset, track: shiftedTrack, range: range)
        defer { frames.cancel() }
        for index in 0..<36 {
            let sample = try frames.next()
            XCTAssertEqual(CMFormatDescriptionGetMediaType(try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))), kCMMediaType_Video)
            XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(sample).seconds, Double(index) / 10, accuracy: 0.001)
        }
    }

    @MainActor
    func testVideoArtworkRendersPastLoopBoundaryAndStopsItsClock() async throws {
        let url = try await makeArtworkVideo()
        defer { try? FileManager.default.removeItem(at: url) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 64, height: 64)
        let host = UIHostingController(rootView: MotionArtworkVideoView(url: url, shouldAnimate: true) { Color.clear })
        window.rootViewController = host
        window.isHidden = false
        defer {
            host.rootView = MotionArtworkVideoView(url: url, shouldAnimate: false) { Color.clear }
            window.isHidden = true
            window.rootViewController = nil
        }
        let deadline = Date().addingTimeInterval(8)
        var videoLayer: AVSampleBufferDisplayLayer?
        while Date() < deadline {
            videoLayer = findArtworkVideoLayer(in: host.view.layer)
            if let videoLayer, videoLayer.isReadyForDisplay, !videoLayer.isHidden,
               CMTimebaseGetTime(videoLayer.sampleBufferRenderer.timebase).seconds > 2.5 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let layer = try XCTUnwrap(videoLayer)
        let renderer = layer.sampleBufferRenderer
        XCTAssertEqual(renderer.status, .rendering)
        XCTAssertTrue(layer.isReadyForDisplay)
        XCTAssertFalse(layer.isHidden, "The decoded cover must become visible through the native view")
        XCTAssertGreaterThan(CMTimebaseGetTime(renderer.timebase).seconds, 2.4)
        host.rootView = MotionArtworkVideoView(url: url, shouldAnimate: false) { Color.clear }
        let stopDeadline = Date().addingTimeInterval(2)
        while Date() < stopDeadline,
              CMTimebaseGetRate(renderer.timebase) != 0 || layer.superlayer != nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(CMTimebaseGetRate(renderer.timebase), 0)
        XCTAssertNil(layer.superlayer)
    }

    @MainActor
    func testVideoArtworkFreezesCurrentFrameOnPauseAndResumesFromSameTime() async throws {
        let url = try await makeArtworkVideo(allowReordering: true, frameCount: 45, timescale: 30)
        defer { try? FileManager.default.removeItem(at: url) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 80, height: 80)
        let host = UIHostingController(rootView: MotionArtworkVideoView(url: url, displayMode: .playing) { Color.blue })
        host.safeAreaRegions = [] // 窗口贴着屏幕顶,不然中心那点落在状态栏的安全区里,读到的是宿主的白底
        window.rootViewController = host
        window.isHidden = false
        defer {
            host.rootView = MotionArtworkVideoView(url: url, displayMode: .stopped) { Color.blue }
            window.isHidden = true; window.rootViewController = nil
        }

        let startDeadline = Date().addingTimeInterval(8)
        var videoLayer: AVSampleBufferDisplayLayer?
        while Date() < startDeadline {
            videoLayer = findArtworkVideoLayer(in: host.view.layer)
            if let videoLayer, videoLayer.isReadyForDisplay, !videoLayer.isHidden,
               CMTimebaseGetTime(videoLayer.sampleBufferRenderer.timebase).seconds > 0.7 { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        let layer = try XCTUnwrap(videoLayer)
        XCTAssertTrue(layer.isReadyForDisplay && !layer.isHidden)

        // 暂停时捕获当前帧为静态图并撤掉 AVSampleBufferDisplayLayer，不能黑屏也不能退回首帧。
        host.rootView = MotionArtworkVideoView(url: url, displayMode: .pausedOnCurrentFrame) { Color.blue }
        let pauseDeadline = Date().addingTimeInterval(3)
        while Date() < pauseDeadline, findArtworkVideoLayer(in: host.view.layer) != nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(findArtworkVideoLayer(in: host.view.layer))
        let pausedPixel = try centerRGB(of: host.view)
        XCTAssertGreaterThan(pausedPixel.r, 150, "Paused motion cover must not turn black: \(pausedPixel)")
        XCTAssertGreaterThan(Int(pausedPixel.r) - Int(pausedPixel.b), 80, "Must keep video frame, not fallback")
        XCTAssertGreaterThan(pausedPixel.g, 85, "Must freeze mid-video frame instead of frame 0: \(pausedPixel)")
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(Int(try centerRGB(of: host.view).g), Int(pausedPixel.g), accuracy: 8)
        XCTAssertNil(findArtworkVideoLayer(in: host.view.layer))

        // 继续播放后重建视频层并跨过循环边界平滑播放。
        host.rootView = MotionArtworkVideoView(url: url, displayMode: .playing) { Color.blue }
        let resumeDeadline = Date().addingTimeInterval(6)
        var resumedLayer: AVSampleBufferDisplayLayer?
        while Date() < resumeDeadline {
            resumedLayer = findArtworkVideoLayer(in: host.view.layer)
            if let resumedLayer, resumedLayer.isReadyForDisplay, !resumedLayer.isHidden,
               CMTimebaseGetTime(resumedLayer.sampleBufferRenderer.timebase).seconds > 0.9 { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        let activeLayer = try XCTUnwrap(resumedLayer)
        XCTAssertEqual(CMTimebaseGetRate(activeLayer.sampleBufferRenderer.timebase), 1, accuracy: 0.01)
        XCTAssertEqual(activeLayer.sampleBufferRenderer.status, .rendering)

        // 停止（.stopped）后撤掉视频层并清空定格帧，退回静态封面 fallback。
        host.rootView = MotionArtworkVideoView(url: url, displayMode: .stopped) { Color.blue }
        let stopDeadline = Date().addingTimeInterval(2)
        while Date() < stopDeadline, findArtworkVideoLayer(in: host.view.layer) != nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(findArtworkVideoLayer(in: host.view.layer))
        let stoppedPixel = try centerRGB(of: host.view)
        XCTAssertGreaterThan(Int(stoppedPixel.b) - Int(stoppedPixel.r), 80)
    }

    @MainActor
    private func centerRGB(of view: UIView) throws -> (r: UInt8, g: UInt8, b: UInt8) {
        let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in view.drawHierarchy(in: view.bounds, afterScreenUpdates: true) }
        let cg = try XCTUnwrap(image.cgImage)
        var data = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        let ctx = try XCTUnwrap(CGContext(data: &data, width: cg.width, height: cg.height, bitsPerComponent: 8, bytesPerRow: cg.width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        let i = ((cg.height / 2) * cg.width + (cg.width / 2)) * 4
        return (data[i], data[i + 1], data[i + 2])
    }

    @MainActor
    private func findArtworkVideoLayer(in layer: CALayer) -> AVSampleBufferDisplayLayer? {
        if let video = layer as? AVSampleBufferDisplayLayer { return video }
        return (layer.sublayers ?? []).lazy.compactMap { self.findArtworkVideoLayer(in: $0) }.first
    }

    @MainActor
    private func makeArtworkVideo(allowReordering: Bool = false, frameCount: Int = 12, timescale: Int32 = 10) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64,
            AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: allowReordering]
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        writer.add(input); XCTAssertTrue(writer.startWriting()); writer.startSession(atSourceTime: .zero)
        var pixelBuffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, nil, &pixelBuffer), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixelBuffer)
        for index in 0..<frameCount {
            CVPixelBufferLockBaseAddress(buffer, [])
            let ptr = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let bpr = CVPixelBufferGetBytesPerRow(buffer)
            let green = UInt8(min(240, 20 + index * max(1, 220 / max(1, frameCount))))
            for y in 0..<64 { for x in 0..<64 {
                let off = y * bpr + x * 4; ptr[off] = 30; ptr[off + 1] = green; ptr[off + 2] = 240; ptr[off + 3] = 255
            } }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            let deadline = Date().addingTimeInterval(5)
            while !input.isReadyForMoreMediaData, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(input.isReadyForMoreMediaData)
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(index), timescale: timescale)))
        }
        writer.endSession(atSourceTime: CMTime(value: Int64(frameCount), timescale: timescale))
        input.markAsFinished(); await writer.finishWriting(); XCTAssertEqual(writer.status, .completed)
        return url
    }

    func testBlockedPageIsRejectedBeforeAnyRequest() async throws {
        let client = makeClient()
        for value in ["https://music.apple.com/cn/album/123"] {
            let url = try XCTUnwrap(URL(string: value))
            await assertClientError(.invalidEndpoint) {
                try await client.resolve(endpoint: url, input: self.lookupInput(), requestKey: value, allowExpensiveNetwork: false)
            }
            XCTAssertTrue(MotionArtworkEndpointURLProtocol.requests(host: try XCTUnwrap(url.host)).isEmpty)
        }
    }

    /// 旧版的单个服务地址搬成第一条动态封面源，只搬一次：列表删空以后不会被旧地址补回来。
    @MainActor
    func testLegacyEndpointMigratesOnceIntoTheSourceList() throws {
        let suite = "MotionArtworkEndpointMigrationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let listKey = PlayerAppearancePreferences.motionArtworkEndpointsKey
        defaults.set(" https://motion.example.test/v1/lookup ", forKey: PlayerAppearancePreferences.motionArtworkServiceEndpointKey)

        AnimatedArtworkPreferences.migrateLegacyMotionArtworkEndpoint(in: defaults)
        let migrated = MotionArtworkEndpointList(data: defaults.data(forKey: listKey))
        XCTAssertEqual(migrated.endpoints.map(\.id), [MotionArtworkEndpointList.legacyEndpointID])
        XCTAssertEqual(migrated.endpoints.map(\.url), ["https://motion.example.test/v1/lookup"])
        XCTAssertEqual(migrated.usableEndpoints.count, 1)

        defaults.set(MotionArtworkEndpointList().encodedData(), forKey: listKey)
        AnimatedArtworkPreferences.migrateLegacyMotionArtworkEndpoint(in: defaults)
        XCTAssertTrue(MotionArtworkEndpointList(data: defaults.data(forKey: listKey)).isEmpty)

        // 用户配置的服务地址可正常迁移。
        defaults.removeObject(forKey: listKey)
        defaults.set("https://artwork.m8tec.top/api/v1/artwork/search", forKey: PlayerAppearancePreferences.motionArtworkServiceEndpointKey)
        AnimatedArtworkPreferences.migrateLegacyMotionArtworkEndpoint(in: defaults)
        XCTAssertEqual(MotionArtworkEndpointList(data: defaults.data(forKey: listKey)).usableEndpoints.count, 1)
    }

    func testValidatesUserConfiguredEndpointAndUsesEphemeralDefaults() async {
        XCTAssertTrue(MotionArtworkEndpointClient.isValidEndpoint(
            URL(string: "https://motion.example.test/v1/lookup?tenant=user")!
        ))
        XCTAssertTrue(MotionArtworkEndpointClient.isValidEndpoint(
            URL(string: "http://localhost:8080/lookup")!
        ))
        XCTAssertFalse(MotionArtworkEndpointClient.isValidEndpoint(
            URL(string: "ftp://motion.example.test/lookup")!
        ))
        XCTAssertFalse(MotionArtworkEndpointClient.isValidEndpoint(
            URL(string: "https:/lookup")!
        ))
        XCTAssertFalse(MotionArtworkEndpointClient.isValidEndpoint(
            URL(string: "https://user:secret@motion.example.test/lookup")!
        ))
        XCTAssertFalse(MotionArtworkEndpointClient.isValidEndpoint(
            URL(string: "https://motion.example.test/lookup#private")!
        ))

        let configuration = MotionArtworkEndpointClient.ephemeralConfiguration()
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertNil(configuration.urlCredentialStorage)
        XCTAssertNil(configuration.urlCache)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertFalse(configuration.waitsForConnectivity)
        XCTAssertGreaterThan(configuration.timeoutIntervalForRequest, 0)
        XCTAssertGreaterThan(configuration.timeoutIntervalForResource, 0)

        let client = makeClient()
        await assertClientError(.invalidEndpoint) {
            try await client.lookup(
                endpoint: URL(string: "https://user@motion.example.test/lookup")!,
                input: self.lookupInput(),
                allowExpensiveNetwork: false
            )
        }
    }

    func testLookupPostsVersionedJSONAndAppliesRestrictedNetworkPolicy() async throws {
        let endpoint = URL(string: "https://motion-lookup-success.invalid/custom/motion")!
        let asset = makeAsset(url: URL(string: "https://assets.invalid/cover.webp")!)
        MotionArtworkEndpointURLProtocol.configure(
            url: endpoint,
            body: try serviceResponseData(asset: asset)
        )
        let client = makeClient()

        let result = try await client.lookup(
            endpoint: endpoint,
            input: lookupInput(),
            allowExpensiveNetwork: false
        )

        XCTAssertEqual(result, .asset(asset))
        let request = try XCTUnwrap(
            MotionArtworkEndpointURLProtocol.requests(host: endpoint.host!).first
        )
        XCTAssertEqual(request.url, endpoint)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Content-Type"),
            "application/json; charset=utf-8"
        )
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        XCTAssertFalse(request.allowsExpensiveNetworkAccess)
        XCTAssertFalse(request.allowsConstrainedNetworkAccess)

        let requestBody = try XCTUnwrap(request.httpBody)
        let decoded = try JSONDecoder().decode(MotionArtworkServiceRequest.self, from: requestBody)
        XCTAssertEqual(decoded.schemaVersion, MotionArtworkServiceRequest.currentSchemaVersion)
        XCTAssertEqual(decoded.input, lookupInput())
        XCTAssertEqual(decoded.acceptedKinds, [.animatedImage])
        XCTAssertEqual(
            Set(decoded.acceptedMIMETypes),
            MotionArtworkServiceResolver.supportedAnimatedImageMIMETypes
        )
    }

    func testV1DateDecodesHandwrittenFractionalISO8601AndEncodesISO8601() async throws {
        let endpoint = URL(string: "https://motion-iso-date.invalid/lookup")!
        let assetURL = URL(string: "https://motion-iso-assets.invalid/cover.webp")!
        let handwrittenJSON = Data(
            """
            {
              "schemaVersion": 1,
              "candidates": [{
                "album": {
                  "id": "album-1",
                  "identity": {
                    "upc": "012345678905",
                    "isrcs": ["US-AAA-26-00001"],
                    "albumArtist": "Example Artist",
                    "albumTitle": "Example Album",
                    "releaseYear": 2026,
                    "trackCount": 10,
                    "storefront": "us"
                  }
                },
                "assets": [{
                  "providerIdentifier": "configured-service",
                  "assetIdentifier": "motion-1",
                  "kind": "animatedImage",
                  "assetURL": "https://motion-iso-assets.invalid/cover.webp",
                  "mimeType": "image/webp",
                  "pixelWidth": 1200,
                  "pixelHeight": 1200,
                  "expiresAt": "2033-05-18T03:33:20.125Z"
                }]
              }]
            }
            """.utf8
        )
        MotionArtworkEndpointURLProtocol.configure(url: endpoint, body: handwrittenJSON)
        let client = makeClient()

        let result = try await client.lookup(
            endpoint: endpoint,
            input: lookupInput(),
            allowExpensiveNetwork: true
        )
        guard case .asset(let decodedAsset) = result else {
            return XCTFail("Expected a decoded asset")
        }
        XCTAssertEqual(decodedAsset.assetURL, assetURL)
        XCTAssertEqual(
            try XCTUnwrap(decodedAsset.expiresAt).timeIntervalSince1970,
            fixedNow.addingTimeInterval(0.125).timeIntervalSince1970,
            accuracy: 0.000_1
        )

        let encodedAsset = makeAsset(
            url: assetURL,
            expiresAt: fixedNow.addingTimeInterval(0.125)
        )
        let encoded = try MotionArtworkEndpointClient.makeJSONEncoder().encode(encodedAsset)
        let encodedText = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertTrue(encodedText.contains(
            "\"expiresAt\":\"2033-05-18T03:33:20.125Z\""
        ))
    }

    func testLookupMapsAvailabilityAndRejectsMalformedOrOversizedResponses() async throws {
        let notFound = URL(string: "https://motion-not-found.invalid/lookup")!
        MotionArtworkEndpointURLProtocol.configure(url: notFound, statusCode: 404)
        let notFoundResult = try await makeClient().lookup(
            endpoint: notFound,
            input: lookupInput(),
            allowExpensiveNetwork: true
        )
        XCTAssertEqual(notFoundResult, .notFound)

        let unavailable = URL(string: "https://motion-unavailable.invalid/lookup")!
        MotionArtworkEndpointURLProtocol.configure(
            url: unavailable,
            statusCode: 503,
            headers: ["Retry-After": "120"]
        )
        let unavailableResult = try await makeClient().lookup(
            endpoint: unavailable,
            input: lookupInput(),
            allowExpensiveNetwork: true
        )
        XCTAssertEqual(
            unavailableResult,
            .temporarilyUnavailable(retryAfter: fixedNow.addingTimeInterval(120))
        )

        let malformed = URL(string: "https://motion-malformed.invalid/lookup")!
        MotionArtworkEndpointURLProtocol.configure(
            url: malformed,
            body: Data("not-json".utf8)
        )
        let malformedClient = makeClient()
        await assertClientError(.malformedServiceResponse) {
            try await malformedClient.lookup(
                endpoint: malformed,
                input: self.lookupInput(),
                allowExpensiveNetwork: true
            )
        }

        let oversized = URL(string: "https://motion-oversized.invalid/lookup")!
        MotionArtworkEndpointURLProtocol.configure(
            url: oversized,
            body: Data(repeating: 0x20, count: 65)
        )
        let oversizedClient = makeClient(serviceResponseLimit: 64)
        await assertClientError(.responseTooLarge(maximumBytes: 64)) {
            try await oversizedClient.lookup(
                endpoint: oversized,
                input: self.lookupInput(),
                allowExpensiveNetwork: true
            )
        }
    }

    func testAssetAuthorizationAllowsOnlyConfiguredEndpointOrSafeUpgrade() {
        let localEndpoint = URL(string: "http://127.0.0.1/lookup")!
        XCTAssertTrue(MotionArtworkEndpointClient.isAuthorizedAssetURL(
            URL(string: "http://127.0.0.1/art.gif")!,
            configuredEndpoint: localEndpoint
        ))
        XCTAssertTrue(MotionArtworkEndpointClient.isAuthorizedAssetURL(
            URL(string: "https://127.0.0.1/art.gif")!,
            configuredEndpoint: localEndpoint
        ))
        for forbidden in [
            "https://cdn.example.test/art.gif",
            "https://10.0.0.8/art.gif",
            "https://172.16.0.8/art.gif",
            "https://192.168.0.8/art.gif",
            "https://169.254.2.3/art.gif",
            "https://127.0.0.2/art.gif",
            "https://[::1]/art.gif",
            "https://[fd00::8]/art.gif",
            "https://[fe80::8]/art.gif",
            "https://[fec0::8]/art.gif",
            "https://[::127.0.0.1]/art.gif",
            "https://artwork.local/art.gif",
            "https://sub.localhost/art.gif",
            "http://cdn.example.test/art.gif",
            "https://2130706433/art.gif",
            "https://127.1/art.gif",
            "https://0x7f000001/art.gif",
            "https://999.1.1.1/art.gif",
        ] {
            XCTAssertFalse(MotionArtworkEndpointClient.isAuthorizedAssetURL(
                URL(string: forbidden)!,
                configuredEndpoint: localEndpoint
            ), forbidden)
        }
    }

    func testRedirectPoliciesConstrainDestinationAndStripSensitiveHeaders() throws {
        let endpoint = URL(string: "https://motion-redirect-policy.invalid/lookup")!
        var lookup = URLRequest(url: endpoint)
        lookup.httpMethod = "POST"
        lookup.httpBody = Data("body".utf8)
        lookup.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        lookup.setValue("session=secret", forHTTPHeaderField: "Cookie")
        let lookupResponse = try XCTUnwrap(HTTPURLResponse(
            url: endpoint,
            statusCode: 307,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "/v1/lookup"]
        ))
        let safeLookup = try XCTUnwrap(
            MotionArtworkEndpointClient.redirectedLookupRequest(
                from: lookup,
                response: lookupResponse,
                configuredEndpoint: endpoint
            )
        )
        XCTAssertEqual(safeLookup.url?.absoluteString,
                       "https://motion-redirect-policy.invalid/v1/lookup")
        XCTAssertEqual(safeLookup.httpMethod, "POST")
        XCTAssertEqual(safeLookup.httpBody, lookup.httpBody)
        XCTAssertNil(safeLookup.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(safeLookup.value(forHTTPHeaderField: "Cookie"))

        let crossHostLookup = try XCTUnwrap(HTTPURLResponse(
            url: endpoint,
            statusCode: 307,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://other.example.test/lookup"]
        ))
        XCTAssertNil(MotionArtworkEndpointClient.redirectedLookupRequest(
            from: lookup,
            response: crossHostLookup,
            configuredEndpoint: endpoint
        ))
        let downgradeLookup = try XCTUnwrap(HTTPURLResponse(
            url: endpoint,
            statusCode: 307,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "http://motion-redirect-policy.invalid/lookup"]
        ))
        XCTAssertNil(MotionArtworkEndpointClient.redirectedLookupRequest(
            from: lookup,
            response: downgradeLookup,
            configuredEndpoint: endpoint
        ))

        let assetURL = URL(string: "https://motion-redirect-policy.invalid/art.webp")!
        var asset = URLRequest(url: assetURL)
        asset.httpMethod = "GET"
        asset.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        asset.setValue("session=secret", forHTTPHeaderField: "Cookie")
        let assetResponse = try XCTUnwrap(HTTPURLResponse(
            url: assetURL,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "/next.webp"]
        ))
        let safeAsset = try XCTUnwrap(
            MotionArtworkEndpointClient.redirectedAssetRequest(
                from: asset,
                response: assetResponse,
                configuredEndpoint: endpoint
            )
        )
        XCTAssertNil(safeAsset.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(safeAsset.value(forHTTPHeaderField: "Cookie"))

        let crossHostAssetResponse = try XCTUnwrap(HTTPURLResponse(
            url: assetURL,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://cdn.example.test/art.webp"]
        ))
        XCTAssertNil(MotionArtworkEndpointClient.redirectedAssetRequest(
            from: asset,
            response: crossHostAssetResponse,
            configuredEndpoint: endpoint
        ))

        let privateAssetResponse = try XCTUnwrap(HTTPURLResponse(
            url: assetURL,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://192.168.0.8/art.webp"]
        ))
        XCTAssertNil(MotionArtworkEndpointClient.redirectedAssetRequest(
            from: asset,
            response: privateAssetResponse,
            configuredEndpoint: endpoint
        ))
    }

    func testLookupFollowsOnlySameEndpointRedirectAndLimitsHops() async throws {
        let host = "motion-lookup-redirect.invalid"
        let start = URL(string: "https://\(host)/start")!
        let final = URL(string: "https://\(host)/final")!
        let asset = makeAsset(url: URL(string: "https://assets.example.test/art.webp")!)
        MotionArtworkEndpointURLProtocol.configure(
            url: start,
            statusCode: 307,
            headers: ["Location": final.absoluteString]
        )
        MotionArtworkEndpointURLProtocol.configure(
            url: final,
            body: try serviceResponseData(asset: asset)
        )
        let result = try await makeClient().lookup(
            endpoint: start,
            input: lookupInput(),
            allowExpensiveNetwork: true
        )
        XCTAssertEqual(result, .asset(asset))
        let requests = MotionArtworkEndpointURLProtocol.requests(host: host)
        XCTAssertEqual(requests.map(\.url), [start, final])
        XCTAssertEqual(requests.map(\.httpMethod), ["POST", "POST"])

        let blockedHost = "motion-lookup-blocked.invalid"
        let blocked = URL(string: "https://\(blockedHost)/start")!
        let other = URL(string: "https://other-lookup.invalid/final")!
        MotionArtworkEndpointURLProtocol.configure(
            url: blocked,
            statusCode: 307,
            headers: ["Location": other.absoluteString]
        )
        let blockedClient = makeClient()
        await assertClientError(.rejectedRedirect) {
            try await blockedClient.lookup(
                endpoint: blocked,
                input: self.lookupInput(),
                allowExpensiveNetwork: true
            )
        }
        XCTAssertTrue(MotionArtworkEndpointURLProtocol.requests(host: other.host!).isEmpty)

        let loopHost = "motion-lookup-loop.invalid"
        let loopURLs = (0...6).map { URL(string: "https://\(loopHost)/\($0)")! }
        for index in 0..<6 {
            MotionArtworkEndpointURLProtocol.configure(
                url: loopURLs[index],
                statusCode: 307,
                headers: ["Location": loopURLs[index + 1].absoluteString]
            )
        }
        do {
            _ = try await makeClient().lookup(
                endpoint: loopURLs[0],
                input: lookupInput(),
                allowExpensiveNetwork: true
            )
            XCTFail("Expected redirect limit")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .httpTooManyRedirects)
        }
        XCTAssertEqual(
            MotionArtworkEndpointURLProtocol.requests(host: loopHost).count,
            HTTPRedirectRequestPolicy.maximumRedirects + 1
        )
    }

    func testDownloadFollowsSameEndpointRedirectAndRejectsCrossHostHop() async throws {
        let endpoint = URL(string: "https://motion-service.invalid/lookup")!
        let first = URL(string: "https://motion-service.invalid/art.webp")!
        let second = URL(string: "https://motion-service.invalid/redirected.webp")!
        MotionArtworkEndpointURLProtocol.configure(
            url: first,
            statusCode: 302,
            headers: ["Location": second.absoluteString]
        )
        MotionArtworkEndpointURLProtocol.configure(
            url: second,
            headers: ["Content-Type": "image/webp"],
            body: animatedWebP()
        )
        let client = makeClient()
        let result = try await client.download(
            asset: makeAsset(url: first),
            configuredEndpoint: endpoint,
            allowExpensiveNetwork: true
        )
        guard case .downloaded(let payload) = result else {
            return XCTFail("Expected downloaded artwork")
        }
        XCTAssertTrue(payload.descriptor.isAnimated)
        XCTAssertEqual(MotionArtworkEndpointURLProtocol.requests(url: first).count, 1)
        XCTAssertEqual(MotionArtworkEndpointURLProtocol.requests(url: second).count, 1)

        let blocked = URL(string: "https://motion-service.invalid/blocked.webp")!
        MotionArtworkEndpointURLProtocol.configure(
            url: blocked,
            statusCode: 302,
            headers: ["Location": "https://cdn.example.test/private.webp"]
        )
        let blockedClient = makeClient()
        await assertClientError(.rejectedRedirect) {
            try await blockedClient.download(
                asset: self.makeAsset(url: blocked),
                configuredEndpoint: endpoint,
                allowExpensiveNetwork: true
            )
        }
        XCTAssertTrue(MotionArtworkEndpointURLProtocol.requests(host: "cdn.example.test").isEmpty)
    }

    func testDownloadEnforcesKindAnimationAndHardByteCap() async throws {
        let endpoint = URL(string: "https://motion-download-service.invalid/lookup")!
        let client = makeClient()
        await assertClientError(.unsupportedAssetKind(.video)) {
            try await client.download(
                asset: self.makeAsset(
                    url: URL(string: "https://video.example.test/art.mp4")!,
                    kind: .video
                ),
                configuredEndpoint: endpoint,
                allowExpensiveNetwork: true
            )
        }
        await assertClientError(.invalidAssetURL) {
            try await client.download(
                asset: self.makeAsset(url: URL(fileURLWithPath: "/tmp/private.gif")),
                configuredEndpoint: endpoint,
                allowExpensiveNetwork: true
            )
        }

        let staticURL = URL(string: "https://motion-download-service.invalid/still.gif")!
        MotionArtworkEndpointURLProtocol.configure(url: staticURL, body: staticGIF())
        await assertClientError(.notAnimatedImage) {
            try await client.download(
                asset: self.makeAsset(url: staticURL),
                configuredEndpoint: endpoint,
                allowExpensiveNetwork: true
            )
        }

        let oversizedURL = URL(string: "https://motion-download-service.invalid/oversized.webp")!
        MotionArtworkEndpointURLProtocol.configure(
            url: oversizedURL,
            body: Data(repeating: 0, count: 65)
        )
        let oversizedClient = makeClient(animatedImageLimit: 64)
        await assertClientError(.responseTooLarge(maximumBytes: 64)) {
            try await oversizedClient.download(
                asset: self.makeAsset(url: oversizedURL),
                configuredEndpoint: endpoint,
                allowExpensiveNetwork: false
            )
        }
    }

    func testResolveCoalescesLookupAndDownloadAcrossWaiters() async throws {
        let endpoint = URL(string: "https://motion-resolve-shared.invalid/lookup")!
        let assetURL = URL(string: "https://motion-resolve-shared.invalid/art.webp")!
        let asset = makeAsset(url: assetURL)
        MotionArtworkEndpointURLProtocol.configure(
            url: endpoint,
            body: try serviceResponseData(asset: asset),
            delay: 0.05
        )
        MotionArtworkEndpointURLProtocol.configure(
            url: assetURL,
            body: animatedWebP(),
            delay: 0.05
        )
        let client = makeClient()
        let input = lookupInput()

        async let first = client.resolve(endpoint: endpoint, input: input, requestKey: "disk-key", allowExpensiveNetwork: true)
        async let second = client.resolve(endpoint: endpoint, input: input, requestKey: "disk-key", allowExpensiveNetwork: true)
        let values = try await [first, second]
        XCTAssertEqual(values.count, 2)
        for value in values {
            guard case .downloaded(let payload) = value else {
                return XCTFail("Expected a shared download")
            }
            XCTAssertEqual(payload.data, animatedWebP())
        }
        XCTAssertEqual(MotionArtworkEndpointURLProtocol.requests(url: endpoint).count, 1)
        XCTAssertEqual(MotionArtworkEndpointURLProtocol.requests(url: assetURL).count, 1)
    }

    func testCancellingOneResolveWaiterKeepsSharedProducerAlive() async throws {
        let endpoint = URL(string: "https://motion-resolve-cancel-one.invalid/lookup")!
        let assetURL = URL(string: "https://motion-resolve-cancel-one.invalid/art.webp")!
        MotionArtworkEndpointURLProtocol.configure(
            url: endpoint,
            body: try serviceResponseData(asset: makeAsset(url: assetURL)),
            delay: 0.15
        )
        MotionArtworkEndpointURLProtocol.configure(url: assetURL, body: animatedWebP())
        let client = makeClient()
        let input = lookupInput()
        let first = Task {
            try await client.resolve(endpoint: endpoint, input: input, requestKey: "shared-cancel-key", allowExpensiveNetwork: true)
        }
        try await waitForRequests(host: endpoint.host!, count: 1)
        let second = Task {
            try await client.resolve(endpoint: endpoint, input: input, requestKey: "shared-cancel-key", allowExpensiveNetwork: true)
        }
        try await Task.sleep(for: .milliseconds(10))
        first.cancel()
        await assertCancelled(first)

        guard case .downloaded = try await second.value else {
            return XCTFail("The remaining waiter should succeed")
        }
        XCTAssertEqual(MotionArtworkEndpointURLProtocol.requests(url: endpoint).count, 1)
        XCTAssertEqual(MotionArtworkEndpointURLProtocol.requests(url: assetURL).count, 1)
    }

    func testLastWaiterCancellationRemovesFlightAndLateCompletionCannotReplaceNewSuccess() async throws {
        let endpoint = URL(string: "https://motion-resolve-restart.invalid/lookup")!
        let assetURL = URL(string: "https://motion-resolve-restart.invalid/art.webp")!
        let body = try serviceResponseData(asset: makeAsset(url: assetURL))
        MotionArtworkEndpointURLProtocol.configure(
            url: endpoint,
            responses: [
                .init(body: body, delay: 1),
                .init(body: body),
            ]
        )
        MotionArtworkEndpointURLProtocol.configure(url: assetURL, body: animatedWebP())
        let client = makeClient()
        let input = lookupInput()
        let first = Task {
            try await client.resolve(endpoint: endpoint, input: input, requestKey: "restart-key", allowExpensiveNetwork: true)
        }
        try await waitForRequests(host: endpoint.host!, count: 1)
        first.cancel()
        await assertCancelled(first)

        let restarted = try await client.resolve(endpoint: endpoint, input: input, requestKey: "restart-key", allowExpensiveNetwork: true)
        guard case .downloaded = restarted else {
            return XCTFail("A replacement flight should succeed")
        }
        XCTAssertEqual(MotionArtworkEndpointURLProtocol.requests(url: endpoint).count, 2)
        XCTAssertEqual(MotionArtworkEndpointURLProtocol.requests(url: assetURL).count, 1)
    }

    func testCancellationHandlerCanRunBeforeResolveWaiterEnqueues() async {
        let endpoint = URL(string: "https://motion-resolve-early-cancel.invalid/lookup")!
        MotionArtworkEndpointURLProtocol.configure(
            url: endpoint,
            body: Data("{}".utf8),
            delay: 1
        )
        let gate = MotionArtworkAsyncGate()
        let client = makeClient(beforeResolveWaiterEnqueue: {
            await gate.suspend()
        })
        let input = lookupInput()
        let task = Task {
            return try await client.resolve(
                endpoint: endpoint,
                input: input,
                requestKey: "early-cancel-key",
                allowExpensiveNetwork: true
            )
        }
        await gate.waitUntilSuspended()
        task.cancel()
        for _ in 0..<20 {
            await Task.yield()
        }
        await gate.release()
        await assertCancelled(task)
        XCTAssertTrue(MotionArtworkEndpointURLProtocol.requests(host: endpoint.host!).isEmpty)
    }

    func testCancellationAfterSharedCompletionStillWinsBeforeResolveReturns() async throws {
        let endpoint = URL(string: "https://motion-resolve-late-cancel.invalid/lookup")!
        let assetURL = URL(string: "https://motion-resolve-late-cancel.invalid/art.webp")!
        MotionArtworkEndpointURLProtocol.configure(
            url: endpoint,
            body: try serviceResponseData(asset: makeAsset(url: assetURL))
        )
        MotionArtworkEndpointURLProtocol.configure(url: assetURL, body: animatedWebP())
        let gate = MotionArtworkAsyncGate()
        let client = makeClient(beforeResolveReturn: {
            await gate.suspend()
        })
        let input = lookupInput()
        let task = Task {
            try await client.resolve(
                endpoint: endpoint,
                input: input,
                requestKey: "late-cancel-key",
                allowExpensiveNetwork: true
            )
        }

        await gate.waitUntilSuspended()
        task.cancel()
        await gate.release()
        await assertCancelled(task)
        XCTAssertEqual(MotionArtworkEndpointURLProtocol.requests(url: endpoint).count, 1)
        XCTAssertEqual(MotionArtworkEndpointURLProtocol.requests(url: assetURL).count, 1)
    }

    func testTransportFailureRemainsDistinctFromCancellation() async {
        let endpoint = URL(string: "https://motion-transport-failure.invalid/lookup")!
        for code in [URLError.Code.timedOut, .cancelled] {
            MotionArtworkEndpointURLProtocol.configure(url: endpoint, failure: code)
            do {
                _ = try await makeClient().lookup(endpoint: endpoint, input: lookupInput(), allowExpensiveNetwork: true)
                XCTFail("Expected a transport failure")
            } catch let error as URLError {
                XCTAssertEqual(error.code, code)
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
    }

    private func makeClient(
        serviceResponseLimit: Int = MotionArtworkEndpointClient.maximumServiceResponseBytes,
        animatedImageLimit: Int = MotionArtworkEndpointClient.maximumAnimatedImageBytes,
        beforeResolveWaiterEnqueue: (@Sendable () async -> Void)? = nil,
        beforeResolveReturn: (@Sendable () async -> Void)? = nil
    ) -> MotionArtworkEndpointClient {
        let configuration = MotionArtworkEndpointClient.ephemeralConfiguration()
        configuration.protocolClasses = [MotionArtworkEndpointURLProtocol.self]
        return MotionArtworkEndpointClient(
            sessionConfiguration: configuration,
            now: { [fixedNow] in fixedNow },
            serviceResponseLimit: serviceResponseLimit,
            animatedImageLimit: animatedImageLimit,
            beforeResolveWaiterEnqueue: beforeResolveWaiterEnqueue,
            beforeResolveReturn: beforeResolveReturn
        )
    }

    private func lookupInput() -> MotionArtworkLookupInput {
        MotionArtworkLookupInput(
            upc: "012345678905",
            isrcs: ["US-AAA-26-00001"],
            albumArtist: "Example Artist",
            albumTitle: "Example Album",
            releaseYear: 2026,
            trackCount: 10,
            storefront: "us"
        )
    }

    private func makeAsset(
        url: URL,
        kind: MotionArtworkAssetKind = .animatedImage,
        expiresAt: Date? = nil
    ) -> MotionArtworkAsset {
        MotionArtworkAsset(
            providerIdentifier: "configured-service",
            assetIdentifier: "motion-1",
            kind: kind,
            assetURL: url,
            mimeType: kind == .animatedImage ? "image/webp" : "video/mp4",
            pixelWidth: 1_200,
            pixelHeight: 1_200,
            expiresAt: expiresAt
        )
    }

    private func serviceResponseData(asset: MotionArtworkAsset) throws -> Data {
        try MotionArtworkEndpointClient.makeJSONEncoder().encode(
            MotionArtworkServiceResponse(candidates: [
                MotionArtworkServiceCandidate(
                    album: MotionArtworkAlbumCandidate(
                        id: "album-1",
                        identity: lookupInput()
                    ),
                    assets: [asset]
                ),
            ])
        )
    }

    private func animatedWebP() -> Data {
        Data(base64Encoded:
            "UklGRoQAAABXRUJQVlA4WAoAAAACAAAAAQAAAQAAQU5JTQYAAAD/////AABBTk1GKAAAAAAAAAAAAAEAAAEAAGQAAAJWUDhMDwAAAC8BQAAABxDlj/4HIqL/AQBBTk1GKAAAAAAAAAAAAAEAAAEAAGQAAABWUDhMDwAAAC8BQAAABxDR/v4HIqL/AQA="
        )!
    }

    private func staticGIF() -> Data {
        Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==")!
    }

    private func waitForRequests(host: String, count: Int) async throws {
        for _ in 0..<200 {
            if MotionArtworkEndpointURLProtocol.requests(host: host).count >= count {
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for \(count) request(s) to \(host)")
    }

    private func assertClientError<T>(
        _ expected: MotionArtworkEndpointClientError,
        operation: () async throws -> T
    ) async {
        do {
            _ = try await operation()
            XCTFail("Expected client error \(expected)")
        } catch let error as MotionArtworkEndpointClientError {
            XCTAssertEqual(error, expected)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    private func assertCancelled<T>(_ task: Task<T, any Error>) async {
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Unexpected cancellation error: \(error)")
        }
    }
}

private actor MotionArtworkAsyncGate {
    private var isSuspended = false
    private var isReleased = false
    private var suspendedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func suspend() async {
        isSuspended = true
        let waiters = suspendedWaiters
        suspendedWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        guard !isReleased else { return }
        await withCheckedContinuation { continuation in
            releaseWaiter = continuation
        }
    }

    func waitUntilSuspended() async {
        guard !isSuspended else { return }
        await withCheckedContinuation { continuation in
            suspendedWaiters.append(continuation)
        }
    }

    func release() {
        isReleased = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private final class MotionArtworkEndpointURLProtocol: URLProtocol, @unchecked Sendable {
    struct Response: Sendable {
        var statusCode = 200
        var headers: [String: String] = [:]
        var body = Data()
        var delay: TimeInterval = 0
        var failure: URLError.Code?
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var responses: [String: [Response]] = [:]
    nonisolated(unsafe) private static var requestLog: [String: [URLRequest]] = [:]

    private let loadingLock = NSLock()
    private var stopped = false
    private var workItem: DispatchWorkItem?

    static func configure(
        url: URL,
        statusCode: Int = 200,
        headers: [String: String] = [:],
        body: Data = Data(),
        delay: TimeInterval = 0,
        failure: URLError.Code? = nil
    ) {
        configure(
            url: url,
            responses: [Response(
                statusCode: statusCode,
                headers: headers,
                body: body,
                delay: delay,
                failure: failure
            )]
        )
    }

    static func configure(url: URL, responses values: [Response]) {
        lock.lock()
        responses[url.absoluteString] = values
        lock.unlock()
    }

    static func requests(host: String) -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requestLog[host] ?? []
    }

    static func requests(url: URL) -> [URLRequest] {
        guard let host = url.host else { return [] }
        lock.lock()
        defer { lock.unlock() }
        return (requestLog[host] ?? []).filter { $0.url == url }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        var captured = request
        if captured.httpBody == nil, let stream = request.httpBodyStream {
            captured.httpBody = Self.readBody(from: stream)
        }

        Self.lock.lock()
        Self.requestLog[host, default: []].append(captured)
        let key = url.absoluteString
        guard var queued = Self.responses[key], !queued.isEmpty else {
            Self.lock.unlock()
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let response = queued.removeFirst()
        Self.responses[key] = queued
        Self.lock.unlock()

        let item = DispatchWorkItem { [weak self] in
            self?.send(response: response, url: url)
        }
        loadingLock.lock()
        workItem = item
        loadingLock.unlock()
        if response.delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + response.delay, execute: item)
        } else {
            item.perform()
        }
    }

    override func stopLoading() {
        loadingLock.lock()
        stopped = true
        workItem?.cancel()
        loadingLock.unlock()
    }

    private func send(response stub: Response, url: URL) {
        loadingLock.lock()
        let isStopped = stopped
        loadingLock.unlock()
        guard !isStopped else { return }

        if let failure = stub.failure {
            client?.urlProtocol(self, didFailWithError: URLError(failure))
            return
        }
        var headers = stub.headers
        headers["Content-Length"] = String(stub.body.count)
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: stub.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !stub.body.isEmpty {
            client?.urlProtocol(self, didLoad: stub.body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func readBody(from stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
#endif
