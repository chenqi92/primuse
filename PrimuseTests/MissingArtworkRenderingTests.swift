import ImageIO
import Metal
import PrimuseKit
import SwiftUI
import XCTest
import os
#if os(tvOS)
@testable import PrimuseTV
#else
@testable import Primuse
#endif
#if os(macOS)
import AppKit
#else
import UIKit
#endif

#if os(iOS)
@MainActor @Observable
private final class ArtworkTestPlayback {
    var songID = ""
}
#endif

@MainActor
final class MissingArtworkRenderingTests: XCTestCase {
    func testOriginalPlaceholderRemainsDefaultAndIconRequiresOptIn() throws {
        try withDefaults { defaults in
            for scheme in [ColorScheme.light, .dark] {
                defaults.removeObject(forKey: MissingArtworkStyle.storageKey)
                let original = try render(missingCover, defaults: defaults, scheme: scheme)
                defaults.set("standard", forKey: MissingArtworkStyle.storageKey)
                XCTAssertEqual(original, try render(missingCover, defaults: defaults, scheme: scheme))
                defaults.set("appIcon", forKey: MissingArtworkStyle.storageKey)
                let icon = try render(missingCover, defaults: defaults, scheme: scheme)
                XCTAssertNotEqual(original, icon)
                XCTAssertGreaterThan(pinkPixels(icon), 1_000, "The opt-in must resolve the bundled P icon")
                XCTAssertLessThan(pinkPixels(original), 10, "The existing placeholder must remain neutral")
            }
        }
    }

    #if !os(tvOS)
    func testTurntableKeepsTheOutgoingImageOnlyForItsOriginalSongAndRevision() throws {
        var song = Song(id: "first", title: "Dawn", fileFormat: .flac, filePath: "one.flac",
                        sourceID: "local", coverArtFileName: "cover.jpg")
        func key(_ revision: Int = 0) -> String? {
            NowPlayingArtworkSwapSubject(song: song, coverRevision: revision).turntableCoverKey
        }
        let original = try XCTUnwrap(key())
        let image = try XCTUnwrap(ImageRenderer(content: Color.red.frame(width: 8, height: 8)).cgImage)
        let loaded = TurntableCover(key: original, image: image)

        XCTAssertNil(loaded.matching(key(1)))
        song.coverArtFileName = "replacement.jpg"
        XCTAssertNil(loaded.matching(key()))
        song.coverArtFileName = "cover.jpg"
        song.id = "second"
        XCTAssertNil(loaded.matching(key()), "The incoming disc must be empty while its own image is loading")
        song.id = "third"
        XCTAssertNil(loaded.matching(key()), "A skipped track must not carry the first image forward")
        XCTAssertNil(loaded.matching(nil))
        XCTAssertTrue(loaded.matching(original)?.image === image)
    }

    @MainActor private final class ReleaseCounter { var count = 0 }

    @MainActor
    private final class UploadReads {
        private let data: Data
        private var blocked: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false
        var requests = 0
        var finished = 0
        var opened: [String] = []
        var cancelled: [String] = []
        var displayed: [String: PlatformImage] = [:]

        init() throws {
            let image = try XCTUnwrap(ImageRenderer(content: Color.blue.frame(width: 512, height: 512)).cgImage)
            let output = NSMutableData()
            let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            data = output as Data
        }

        func request(_ id: String, pixels: Int = 96) -> Task<Void, Never> {
            Task {
                requests += 1
                await UploadedArtworkLoader.load(contentID: id, maximumPixels: pixels, readData: { id in
                    await self.read(id)
                }) { image in
                    self.displayed[id] = image
                }
                finished += 1
            }
        }

        private func read(_ id: String) async -> Data {
            opened.append(id)
            if !isOpen { await withCheckedContinuation { blocked.append($0) } }
            if Task.isCancelled { cancelled.append(id) }
            return data
        }

        func release() {
            isOpen = true
            for continuation in blocked { continuation.resume() }
            blocked.removeAll()
        }

        func wait(until condition: () -> Bool, line: UInt = #line) async {
            for _ in 0..<500 {
                if condition() { return }
                try? await Task.sleep(for: .milliseconds(2))
            }
            XCTFail("Upload reads did not reach the expected state", line: line)
        }
    }

    func testUploadedThumbnailBurstSkipsRowsThatLeftTheScreenBeforeReading() async throws {
        let reads = try UploadReads()
        defer { reads.release() }
        let prefix = UUID().uuidString
        let visible = (0..<4).map { reads.request("\(prefix)-\($0)") }
        await reads.wait { reads.opened.count == 4 }
        let skipped = (4..<64).map { reads.request("\(prefix)-\($0)") }
        let last = reads.request(prefix + "-last")
        await reads.wait { reads.requests == 65 }
        for task in skipped { task.cancel() }
        await reads.wait { reads.finished == 60 }
        XCTAssertEqual(reads.opened.count, 4)
        reads.release()
        for task in visible { await task.value }
        await last.value
        XCTAssertEqual(reads.opened.count, 5)
        XCTAssertEqual(reads.displayed.count, 5)
        XCTAssertNotNil(reads.displayed[prefix + "-last"])
    }

    func testUploadedThumbnailSharesOneReadWhileAnyCardIsStillVisible() async throws {
        let reads = try UploadReads()
        defer { reads.release() }
        let id = UUID().uuidString
        let first = reads.request(id)
        await reads.wait { reads.opened.count == 1 }
        let second = reads.request(id)
        let larger = reads.request(id, pixels: 384)
        await reads.wait { reads.requests == 3 && reads.opened.count == 2 }
        first.cancel()
        await reads.wait { reads.finished == 1 }
        reads.release()
        await second.value
        await larger.value
        XCTAssertEqual(reads.opened.count, 2)
        XCTAssertTrue(reads.cancelled.isEmpty)
        for pixels in [96, 384] {
            let bitmap = UploadedArtworkLoader.cachedImage(contentID: id, maximumPixels: pixels)?.platformCGImage
            XCTAssertEqual(bitmap?.width, pixels)
        }
    }

    func testCancelledUploadCannotRemoveTheReplacementForTheSameID() async throws {
        let stale = try UploadReads()
        let current = try UploadReads()
        defer { stale.release(); current.release() }
        let id = UUID().uuidString
        let first = stale.request(id)
        await stale.wait { stale.opened.count == 1 }
        first.cancel()
        await stale.wait { stale.finished == 1 }
        let replacement = current.request(id)
        await current.wait { current.opened.count == 1 }
        stale.release()
        await stale.wait { stale.cancelled == [id] }
        XCTAssertNil(UploadedArtworkLoader.cachedImage(contentID: id, maximumPixels: 96))
        current.release()
        await replacement.value
        XCTAssertTrue(stale.displayed.isEmpty)
        XCTAssertNotNil(current.displayed[id])
    }

    /// 惰性列表的边缘行可能在一次布局里移出又移回：不在布局当中清封面（清掉会重新加载、再触发布局，收不住就是主线程
    /// 死循环），移回来的不清；布局过后仍在屏幕外的才清，连着移出几次也只清一次。
    func testScrolledOutCoverIsReleasedAfterTheLayoutAndOnlyWhileStillOffscreen() async {
        let state = CachedArtworkView.DecodedArtworkState()
        let releases = ReleaseCounter()
        func nextMainTurn() async {
            await withCheckedContinuation { turn in DispatchQueue.main.async { turn.resume() } }
        }
        state.releaseAfterLayout { releases.count += 1 }
        XCTAssertEqual(releases.count, 0, "not during the layout that moved the row out")
        state.cancelRelease()
        await nextMainTurn()
        XCTAssertEqual(releases.count, 0, "the row came back")

        state.releaseAfterLayout { releases.count += 1 }
        state.cancelRelease()
        state.releaseAfterLayout { releases.count += 1 }
        state.releaseAfterLayout { releases.count += 1 }
        await nextMainTurn()
        XCTAssertEqual(releases.count, 1)
    }
    #endif

    func testOptionalCoverFollowsTheSelectedAppIcon() throws {
        try withDefaults { defaults in
            defaults.set("appIcon", forKey: MissingArtworkStyle.storageKey)
            let current = try render(missingCover, defaults: defaults)
            #if os(macOS)
            defaults.set("AppIcon19", forKey: "pm.mac.appIcon")
            #else
            defaults.set("AppIcon19", forKey: "primuse.appIconChoice")
            #endif
            let alternative = try render(missingCover, defaults: defaults)
            XCTAssertNotEqual(current, alternative)
        }
    }

    func testRetiredIconSelectionsRenderThePrimaryArtwork() throws {
        try withDefaults { defaults in
            defaults.set("appIcon", forKey: MissingArtworkStyle.storageKey)
            let primary = try render(missingCover, defaults: defaults)
            for retired in ["AppIcon21", "AppIcon14"] {
                #if os(macOS)
                defaults.set(retired, forKey: "pm.mac.appIcon")
                #else
                defaults.set(retired, forKey: "primuse.appIconChoice")
                #endif
                XCTAssertEqual(primary, try render(missingCover, defaults: defaults))
            }
        }
    }

    #if !os(tvOS)
    func testExistingArtworkIsUnchangedByThePreference() throws {
        let cover = ImageRenderer(content: Color.blue.frame(width: 128, height: 128))
        let cg = try XCTUnwrap(cover.cgImage)
        #if os(macOS)
        let image = PlatformImage(cgImage: cg, size: NSSize(width: 128, height: 128))
        #else
        let image = PlatformImage(cgImage: cg)
        #endif
        try withDefaults { defaults in
            let view = CoverArtView(image: image, size: 128, showsMissingArtworkIcon: true)
            let original = try render(view, defaults: defaults)
            defaults.set("appIcon", forKey: MissingArtworkStyle.storageKey)
            XCTAssertEqual(original, try render(view, defaults: defaults))
        }
    }
    #else
    func testBookAndPodcastPlaceholdersKeepTheirOriginalAppearance() throws {
        try withDefaults { defaults in
            for kind in [TVArtworkPlaceholderKind.book, .podcast] {
                defaults.set("standard", forKey: MissingArtworkStyle.storageKey)
                let view = TVMusicPlaceholder(tint: .pink, tint2: .purple, kind: kind, size: 128)
                let original = try render(view, defaults: defaults)
                defaults.set("appIcon", forKey: MissingArtworkStyle.storageKey)
                XCTAssertEqual(original, try render(view, defaults: defaults))
            }
        }
    }
    #endif

    private var missingCover: some View {
        #if os(tvOS)
        TVMusicPlaceholder(tint: .pink, tint2: .purple, size: 128)
        #else
        CoverArtView(data: nil, size: 128, showsMissingArtworkIcon: true)
        #endif
    }

    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "MissingArtworkRenderingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    private func render<V: View>(_ view: V, defaults: UserDefaults, scheme: ColorScheme = .light) throws -> [UInt8] {
        let renderer = ImageRenderer(content: view
            .frame(width: 128, height: 128)
            .background(scheme == .light ? Color.white : Color.black)
            .defaultAppStorage(defaults)
            .environment(\.colorScheme, scheme))
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.cgImage)
        var pixels = [UInt8](repeating: 0, count: 128 * 128 * 4)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: 128, height: 128,
                bitsPerComponent: 8, bytesPerRow: 128 * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: 128, height: 128))
        }
        return pixels
    }

    private func pinkPixels(_ pixels: [UInt8]) -> Int {
        stride(from: 0, to: pixels.count, by: 4).filter { offset in
            Int(pixels[offset]) > Int(pixels[offset + 1]) + 40
                && Int(pixels[offset + 2]) > Int(pixels[offset + 1]) + 20
        }.count
    }

    #if os(iOS)
    func testTurntableMetalCacheFollowsTrackChangesAndLyricsRoundTrip() async throws {
        try XCTSkipIf(VinylMetalSharedAssets.device == nil, "Metal is unavailable")
        let shared = await VinylMetalSharedAssets.shared()
        let assets = try XCTUnwrap(shared)
        let services = AppServices.shared
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive && $0.session.role == .windowApplication })
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        func subject(_ color: UIColor?, revision: Int = 0, id: String = UUID().uuidString) -> NowPlayingArtworkSwapSubject {
            let song = Song(id: id, title: "Test", fileFormat: .mp3, filePath: "\(id).mp3", sourceID: "missing-source")
            if let color {
                let image = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32)).image { ctx in
                    color.setFill()
                    ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
                }
                CachedArtworkView.cacheMemorySongArtwork(image, coverRef: nil, songID: id, size: 512,
                    sourceID: song.sourceID, filePath: song.filePath, fileFormat: song.fileFormat,
                    cacheDiscriminator: String(revision))
            }
            return NowPlayingArtworkSwapSubject(song: song, coverRevision: revision)
        }
        func deck(_ value: NowPlayingArtworkSwapSubject, lyrics: Bool = false) -> some View {
            NowPlayingTurntableDeckView(subject: value, renderSize: 180, isCoverPlacement: !lyrics,
                isPlaying: false, isSurfaceAwake: true, loadsHighResolution: true, isLightAppearance: true)
                .environment(services.sourceManager).environment(services.themeService)
                .environment(services.playerService).environment(services.musicLibrary)
        }
        func pixel(_ value: NowPlayingArtworkSwapSubject) async throws -> [UInt8] {
            let key = try XCTUnwrap(value.turntableCoverKey)
            for _ in 0..<100 where assets.cachedCover(forKey: key) == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            let texture = try XCTUnwrap(assets.cachedCover(forKey: key)?.texture)
            var rgba = [UInt8](repeating: 0, count: 4)
            rgba.withUnsafeMutableBytes { bytes in
                texture.getBytes(bytes.baseAddress!, bytesPerRow: 4, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
            }
            return rgba
        }

        let red = subject(.red), missing = subject(nil), blue = subject(.blue)
        let host = UIHostingController(rootView: deck(red))
        window.rootViewController = host
        window.isHidden = false
        let first = try await pixel(red)
        XCTAssertGreaterThan(first[0], 220)
        host.rootView = deck(missing)
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        host.rootView = deck(blue)
        let next = try await pixel(blue)
        XCTAssertGreaterThan(next[2], 220)
        XCTAssertNil(assets.cachedCover(forKey: try XCTUnwrap(missing.turntableCoverKey)))

        host.rootView = deck(blue, lyrics: true)
        host.view.layoutIfNeeded()
        host.rootView = deck(blue)
        host.view.layoutIfNeeded()
        let restored = try await pixel(blue)
        XCTAssertEqual(restored, next)
        let replaced = subject(.green, revision: 1, id: try XCTUnwrap(blue.song?.id))
        host.rootView = deck(replaced)
        let updated = try await pixel(replaced)
        XCTAssertGreaterThan(updated[1], 220)
    }

    func testTrackChangeCancelsThePendingCoverWithoutRecordingAMiss() async throws {
        let id = UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ArtworkAnimationDiskCache(directory: root)
        let store = PlaybackMotionArtworkStore()
        let request = PlaybackMotionArtworkStore.Request(diskKey: id, songID: id, albumID: nil, allowExpensiveNetwork: false)
        let track = ArtworkTestPlayback()
        track.songID = id
        let (started, signal) = AsyncStream<Void>.makeStream()
        let view = Task {
            try await store.download(request, cache: cache, whileCurrent: { track.songID == id }) {
                signal.finish()
                do {
                    try await Task.sleep(for: .seconds(3))
                    XCTFail("Switching songs should cancel the transfer")
                } catch is CancellationError {}
                return .notFound
            }
        }
        for await _ in started {}
        track.songID = "next"
        do {
            _ = try await view.value
            XCTFail("An old request must not publish its result")
        } catch is CancellationError {}
        let record = try await cache.lookup(forKey: id)
        XCTAssertNil(record)
    }

    func testInterruptedSourceDoesNotBlockFallbackOrOverwriteAConcurrentHit() async throws {
        let id = UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ArtworkAnimationDiskCache(directory: root)
        let store = PlaybackMotionArtworkStore()
        let request = PlaybackMotionArtworkStore.Request(diskKey: id, songID: id, albumID: nil, allowExpensiveNetwork: false)
        for error in [CancellationError() as any Error, URLError(.cancelled)] {
            let result = try await store.download(request, cache: cache, whileCurrent: nil) { throw error }
            XCTAssertNil(result)
            let record = try await cache.lookup(forKey: id)
            XCTAssertNil(record)
        }
        let replacement = Data("new cover".utf8)
        _ = try await store.download(request, cache: cache, whileCurrent: nil) {
            try await cache.storeAsset(replacement, forKey: id)
            return .notFound
        }
        let record = try await cache.lookup(forKey: id)
        XCTAssertEqual(record, .asset(replacement))
    }

    func testFirstHeroMountReadsAnimationEvenWhenTheThumbnailIsInMemory() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive && $0.session.role == .windowApplication })
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let id = "animated-hero-\(UUID().uuidString)"
        let store = MetadataAssetStore.shared
        let side: CGFloat = 96
        let size = CGSize(width: side, height: side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        func solid(_ color: UIColor) -> UIImage {
            renderer.image { context in
                color.setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }
        }
        let png = try XCTUnwrap(solid(.green).pngData())
        let stored = await store.cacheCover(png, forSongID: id)
        XCTAssertTrue(stored)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
            store.invalidateCoverCacheSync(forSongID: id)
        }
        var warmed = false
        func cover(_ role: ArtworkPresentationRole) -> some View {
            CachedArtworkView(coverRef: nil, songID: id, size: side, cornerRadius: 0,
                              presentationRole: role, animationRequiresPlayback: true, isPlaying: false,
                              onResolutionChange: { if $0 { warmed = true } })
                .tracksScrollVisibility(false)
                .environment(AppServices.shared.sourceManager)
                .environment(AppServices.shared.musicLibrary)
                .environment(\.scenePhase, .active)
                .id(role)
        }
        let host = UIHostingController(rootView: cover(.staticFirstFrame))
        host.safeAreaRegions = []
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = host
        window.makeKeyAndVisible()
        for _ in 0..<100 where !warmed { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(warmed)

        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "com.compuserve.gif" as CFString, 2, nil))
        for color in [UIColor.red, .blue] {
            CGImageDestinationAddImage(destination, try XCTUnwrap(solid(color).cgImage),
                                       [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.5]] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let replaced = await store.cacheCover(data as Data, forSongID: id)
        XCTAssertTrue(replaced)
        host.rootView = cover(.animatedHero)
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(25))
            let snapshot = renderer.image { _ in host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true) }
            var rgba = [UInt8](repeating: 0, count: 4)
            try rgba.withUnsafeMutableBytes { buffer in
                let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(try XCTUnwrap(snapshot.cgImage), in: CGRect(x: 0, y: 0, width: 1, height: 1))
            }
            if rgba[0] > 200 && rgba[1] < 50 && rgba[2] < 50 { return }
        }
        XCTFail("The first hero must show the red animation frame instead of keeping the green thumbnail")
    }

    func testSceneRoundTripRetriesOnlyUnresolvedRowsAndDoesNotReloadTheGrid() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive && $0.session.role == .windowApplication })
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let songID = "scene-artwork-\(UUID().uuidString)"
        var rowAttempts = 0
        var gridAttempts = 0
        let content = HStack {
            CachedArtworkView(coverRef: nil, songID: songID, size: 48,
                              onResolutionChange: { _ in rowAttempts += 1 })
                .tracksScrollVisibility(false)
            CachedArtworkView(coverRef: nil, songID: songID + "-grid", size: 48,
                              onResolutionChange: { _ in gridAttempts += 1 })
        }
        .environment(AppServices.shared.sourceManager)
        .environment(AppServices.shared.musicLibrary)
        let host = UIHostingController(rootView: content.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        for _ in 0..<100 where rowAttempts == 0 || gridAttempts == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(rowAttempts, 1)
        XCTAssertEqual(gridAttempts, 1)
        for phase in [ScenePhase.inactive, .background, .inactive] {
            host.rootView = content.environment(\.scenePhase, phase)
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
            XCTAssertEqual(rowAttempts, 1)
        }
        host.rootView = content.environment(\.scenePhase, .active)
        for _ in 0..<100 where rowAttempts == 1 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(rowAttempts, 2)
        XCTAssertEqual(gridAttempts, 1)
    }

    func testCancelledThumbnailDoesNotDecodeOrPoisonALaterCacheRead() async throws {
        let id = "cancelled-thumbnail-\(UUID())"
        let data = UIGraphicsImageRenderer(size: CGSize(width: 96, height: 96)).pngData { context in
            UIColor.green.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 96, height: 96))
        }
        let stored = await MetadataAssetStore.shared.cacheCover(data, forSongID: id)
        XCTAssertTrue(stored)
        defer { MetadataAssetStore.shared.invalidateCoverCacheSync(forSongID: id) }
        func resolve() async -> UIImage? {
            await CachedArtworkView.resolveImage(coverRef: nil, songID: id, size: 44, sourceID: nil,
                filePath: nil, fileFormat: .mp3, sourceManager: AppServices.shared.sourceManager)
        }
        let request = Task { @MainActor in await resolve() }
        request.cancel()
        let cancelled = await request.value
        XCTAssertNil(cancelled)
        XCTAssertNil(CachedArtworkView.memoryCachedSongArtwork(coverRef: nil, songID: id, size: 44,
            sourceID: nil, filePath: nil, fileFormat: .mp3))
        let visible = await resolve()
        XCTAssertNotNil(visible)
    }

    /// 同一张图再存一次不发「封面已缓存」;换了图、或内容被清掉后重新存下才发。
    func testStoringTheSameCoverAgainDoesNotAnnounceIt() async throws {
        let store = MetadataAssetStore.shared
        let id = "same-cover-\(UUID())"
        defer { store.invalidateCoverCacheSync(forSongID: id) }
        let notices = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(forName: .primuseArtworkDidCache, object: nil, queue: nil) {
            if $0.object as? String == id { notices.withLock { $0 += 1 } }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        func png(_ color: UIColor) -> Data {
            UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32)).pngData { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
            }
        }
        let red = png(.red)
        for (data, expected) in [(red, 1), (red, 1), (png(.blue), 2), (red, 3)] {
            let stored = await store.cacheCover(data, forSongID: id)
            XCTAssertTrue(stored)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(notices.withLock { $0 }, expected)
        }
        store.invalidateCoverCacheSync(forSongID: id)
        let restored = await store.cacheCover(red, forSongID: id)
        XCTAssertTrue(restored)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(notices.withLock { $0 }, 4)
    }

    /// 后台放导入「音乐」App 的歌:封面解码后比那时的内存上限大,存盘发出的通知曾让封面位作废重来,
    /// 每一趟又重新存盘、发通知,一直到处理器超限被系统结束(PM-GB4MYV)。
    func testImportedCoverOverTheMemoryBudgetSettlesInsteadOfReloadingForever() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive && $0.session.role == .windowApplication })
        let store = MetadataAssetStore.shared
        let itemID = "imported-\(UUID().uuidString)"
        let songID = AppleMusicLibraryService.primuseSongID(forItemID: itemID)
        let importedKey = AppleMusicLibraryService.importedArtworkCacheKey(songID: songID)
        let cover = UIGraphicsImageRenderer(size: CGSize(width: 96, height: 96)).pngData { context in
            UIColor.green.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 96, height: 96))
        }
        await store.cacheCover(cover, forSongID: importedKey)
        CachedArtworkView.applyDecodedImageBudget(1, purge: true)
        let notices = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(forName: .primuseArtworkDidCache, object: nil, queue: nil) {
            if $0.object as? String == songID { notices.withLock { $0 += 1 } }
        }
        var resolved = false
        let view = CachedArtworkView(coverRef: nil, songID: songID, size: 60, cornerRadius: 0,
                                     sourceID: AppleMusicLibraryIdentity.sourceID, filePath: itemID, fileFormat: .aac,
                                     onResolutionChange: { resolved = $0 })
            .environment(AppServices.shared.sourceManager)
            .environment(AppServices.shared.musicLibrary)
            .frame(width: 60, height: 60)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
            NotificationCenter.default.removeObserver(observer)
            for key in [songID, importedKey] { store.invalidateCoverCacheSync(forSongID: key) }
            CachedArtworkView.applyDecodedImageBudget(DecodedImageCacheBudget.foregroundLimit(for: .artworkViews), purge: false)
        }
        for _ in 0..<100 where !resolved { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(resolved, "the imported cover never appeared")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertLessThanOrEqual(notices.withLock { $0 }, 1)
    }

    func testPlaceholderAndResolvedCoverRemainStableAcrossNetworkAndCacheSignals() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive && $0.session.role == .windowApplication })
        let previousWindow = scene.keyWindow
        let side: CGFloat = 120
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: side, height: side)
        let root = UIViewController()
        root.view.backgroundColor = .magenta
        window.rootViewController = root
        window.makeKeyAndVisible()

        let songID = "flicker-regression-\(UUID().uuidString)"
        let artworkView = CachedArtworkView(
            coverRef: nil,
            songID: songID,
            size: side,
            cornerRadius: 0,
            sourceID: "missing-source",
            filePath: "/missing/\(songID).mp3",
            fileFormat: .mp3
        )
        .environment(AppServices.shared.sourceManager)
        .environment(AppServices.shared.musicLibrary)
        .frame(width: side, height: side)

        let host = UIHostingController(rootView: artworkView)
        host.view.backgroundColor = .clear
        host.safeAreaRegions = []
        root.addChild(host)
        root.view.addSubview(host.view)
        host.view.frame = CGRect(x: 0, y: 0, width: side, height: side)
        host.didMove(toParent: root)

        defer {
            MetadataAssetStore.shared.invalidateCoverCacheSync(forSongID: songID)
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKeyAndVisible()
        }

        func centerRGB() throws -> (Int, Int, Int) {
            root.view.layoutIfNeeded()
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let snapshot = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
                root.view.drawHierarchy(in: CGRect(x: 0, y: 0, width: side, height: side), afterScreenUpdates: true)
            }
            let cg = try XCTUnwrap(snapshot.cgImage)
            var bytes = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
            let ctx = try XCTUnwrap(CGContext(
                data: &bytes, width: cg.width, height: cg.height,
                bitsPerComponent: 8, bytesPerRow: cg.width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
            let mid = ((cg.height / 2) * cg.width + (cg.width / 2)) * 4
            return (Int(bytes[mid]), Int(bytes[mid + 1]), Int(bytes[mid + 2]))
        }

        func isPureMagenta(_ rgb: (Int, Int, Int)) -> Bool {
            rgb.0 > 235 && rgb.1 < 20 && rgb.2 > 235
        }

        func solidPNG(_ color: UIColor) throws -> Data {
            let img = UIGraphicsImageRenderer(size: CGSize(width: 96, height: 96)).image { ctx in
                color.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 96, height: 96))
            }
            return try XCTUnwrap(img.pngData())
        }

        // 1. Wait for missing cover attempt to finish and reveal placeholder.
        var settledPlaceholder = false
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(50))
            if !isPureMagenta(try centerRGB()) {
                settledPlaceholder = true
                break
            }
        }
        XCTAssertTrue(settledPlaceholder, "Placeholder did not appear after missing cover load")

        // 2. Network path changes and retry signals must NOT drop placeholder to Color.clear (.magenta).
        NetworkMonitor.shared.simulatePathGenerationBumpForTesting()
        NotificationCenter.default.post(name: .primuseArtworkDidCache, object: songID)
        for delayMs in [0, 20, 60, 140] {
            if delayMs > 0 { try await Task.sleep(for: .milliseconds(delayMs)) }
            let rgb = try centerRGB()
            XCTAssertFalse(isPureMagenta(rgb), "Placeholder blinked to blank at +\(delayMs)ms: \(rgb)")
        }

        // 3. Caching real artwork promotes placeholder to the green cover.
        let greenData = try solidPNG(UIColor(red: 0, green: 0.85, blue: 0, alpha: 1))
        let cachedGreen = await MetadataAssetStore.shared.cacheCover(greenData, forSongID: songID)
        XCTAssertTrue(cachedGreen)
        var resolvedGreen = false
        for _ in 0..<25 {
            try await Task.sleep(for: .milliseconds(50))
            let rgb = try centerRGB()
            if rgb.1 > 160 && rgb.0 < 80 && rgb.2 < 80 {
                resolvedGreen = true
                break
            }
        }
        XCTAssertTrue(resolvedGreen, "Placeholder did not upgrade to newly cached green cover")

        // 4. Resolved cover must stay rock-solid across repeated pathGeneration and DidCache bursts.
        for _ in 0..<5 {
            NetworkMonitor.shared.simulatePathGenerationBumpForTesting()
            NotificationCenter.default.post(name: .primuseArtworkDidCache, object: songID)
            let rgb = try centerRGB()
            XCTAssertTrue(rgb.1 > 160 && rgb.0 < 80 && rgb.2 < 80, "Resolved cover flickered: \(rgb)")
            try await Task.sleep(for: .milliseconds(25))
        }

        // 5. Explicit invalidation still replaces the cover immediately.
        let blueData = try solidPNG(UIColor(red: 0, green: 0, blue: 0.9, alpha: 1))
        _ = await MetadataAssetStore.shared.storeCover(blueData, for: songID)
        NotificationCenter.default.post(name: .primuseArtworkDidInvalidate, object: songID)
        var replacedWithBlue = false
        for _ in 0..<25 {
            try await Task.sleep(for: .milliseconds(50))
            let rgb = try centerRGB()
            if rgb.2 > 160 && rgb.0 < 80 && rgb.1 < 80 {
                replacedWithBlue = true
                break
            }
        }
        XCTAssertTrue(replacedWithBlue, "Explicit invalidation did not replace cover with blue image")
    }
    #endif

    func testArtworkFetchServiceBlocksLiteralPlaceholderMetadataQueries() async throws {
        XCTAssertNil(ArtworkFetchService.searchableAlbumMetadata(albumTitle: "title", artistName: "artist"))
        XCTAssertNil(ArtworkFetchService.searchableAlbumMetadata(albumTitle: "  Title ", artistName: "ARTIST"))
        XCTAssertNil(ArtworkFetchService.searchableAlbumMetadata(albumTitle: "album", artistName: "Jay Chou"))
        XCTAssertNil(ArtworkFetchService.searchableAlbumMetadata(albumTitle: "Greatest Hits", artistName: "artist"))
        XCTAssertNil(ArtworkFetchService.searchableAlbumMetadata(albumTitle: "Album Title", artistName: "Unknown Artist"))
        let valid = ArtworkFetchService.searchableAlbumMetadata(albumTitle: "曾经最美", artistName: "孙露")
        XCTAssertEqual(valid?.albumTitle, "曾经最美")
        XCTAssertEqual(valid?.artistName, "孙露")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArtworkFetchPlaceholderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        actor LookupCounter {
            var count = 0
            func increment() { count += 1 }
        }
        let counter = LookupCounter()
        let service = ArtworkFetchService(
            assetStore: MetadataAssetStore(storageDirectory: root),
            isArtistLookupAuthorized: { true },
            artistPhotoLookup: { _ in
                await counter.increment()
                return nil
            }
        )
        let searched = await service.searchAlbumCover(albumTitle: "title", artistName: "artist")
        XCTAssertNil(searched)
        let fetched = await service.fetchAlbumCover(albumTitle: "title", artistName: "artist", albumID: "placeholder-album")
        XCTAssertNil(fetched)
        let artistPhoto = await service.fetchArtistImage(
            artistName: "artist",
            artistID: "placeholder-artist",
            isAppleMusicArtist: true
        )
        XCTAssertNil(artistPhoto)
        let calls = await counter.count
        XCTAssertEqual(calls, 0)
    }

    func testBundledWatercolorTheaterSpritesAndCompressedAssetsDecodeCleanly() throws {
        let manifest = try XCTUnwrap(ImmersiveTheaterManifest.bundled, "WatercolorTheater/manifest.json must bundle")
        XCTAssertFalse(manifest.characters.isEmpty)
        for character in ImmersiveTheaterCharacter.allCases {
            let entry = try XCTUnwrap(manifest.characters[character.rawValue], "Missing manifest for \(character.rawValue)")
            let puppet = try XCTUnwrap(ImmersiveTheaterPuppet(character: character, manifest: entry), "Failed to load \(character.rawValue)")
            XCTAssertEqual(puppet.sprites.count, entry.parts.count, "Every HEIC sprite part must decode for \(character.rawValue)")
            for (partID, sprite) in puppet.sprites {
                XCTAssertGreaterThan(sprite.image.width, 0, "\(character.rawValue)/\(partID)")
                XCTAssertGreaterThan(sprite.image.height, 0, "\(character.rawValue)/\(partID)")
                let alpha = sprite.image.alphaInfo
                XCTAssertTrue(
                    alpha == .premultipliedFirst || alpha == .premultipliedLast || alpha == .first || alpha == .last,
                    "WatercolorTheater sprite \(character.rawValue)/\(partID) must preserve alpha channel"
                )
            }
        }
        #if !os(tvOS)
        for name in ["HomeFilterPaper", "MascotJump", "MascotListen"] {
            #if os(macOS)
            XCTAssertNotNil(NSImage(named: name), "Missing macOS image asset \(name)")
            #else
            XCTAssertNotNil(UIImage(named: name), "Missing iOS image asset \(name)")
            #endif
        }
        #endif
        let iconPreviews = [
            "AppIconPreview",
            "AppIconMascotPreview",
            "AppIcon12Preview",
            "AppIcon15Preview",
            "AppIcon19Preview",
            "AppIcon20Preview",
            "AppIcon22Preview",
            "AppIcon23Preview",
            "AppIconGroovePreview",
        ]
        for name in iconPreviews {
            #if os(macOS)
            let image = try XCTUnwrap(NSImage(named: name), "Missing macOS image asset \(name)")
            let cg = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil), "Failed to decode \(name)")
            #else
            let image = try XCTUnwrap(UIImage(named: name), "Missing image asset \(name)")
            let cg = try XCTUnwrap(image.cgImage, "Failed to decode \(name)")
            #endif
            XCTAssertEqual(cg.width, 512, "\(name) must stay 512px wide for full-screen default covers")
            XCTAssertEqual(cg.height, 512, "\(name) must stay 512px tall for full-screen default covers")
        }
    }
}
