import CoreGraphics
import ImageIO
import MetalKit
import PrimuseKit
import UniformTypeIdentifiers
import XCTest
@testable import Primuse

@MainActor
final class WaveC2BackgroundGPUAlertsUIOOMTests: XCTestCase {
    override func tearDown() {
        BackgroundGPURenderGate.shared.setTestingOverride(nil)
        ImmersiveWatercolorCaches.purgeAll()
        CoverArtDecodedCache.removeAll()
        super.tearDown()
    }

    // MARK: - SU-01: ImmersiveKineticRenderer foreground/background & teardown guards

    func testKineticRendererBlocksMetalSubmissionWhenInactiveOrTornDown() {
        let renderer = ImmersiveKineticRenderer()
        let view = ImmersiveKineticMTKView(frame: CGRect(x: 0, y: 0, width: 120, height: 120), device: nil)
        renderer.view = view

        var appActive = true
        renderer.isApplicationActive = { appActive }
        XCTAssertTrue(renderer.canSubmitMetalWork())

        renderer.updateAnimationState(isAnimating: true, on: view)
        XCTAssertFalse(view.isPaused)

        renderer.handleApplicationBecameInactive()
        XCTAssertTrue(renderer.isBackgrounded)
        XCTAssertFalse(renderer.canSubmitMetalWork())
        XCTAssertTrue(view.isPaused)
        XCTAssertTrue(view.enableSetNeedsDisplay)

        // Async pipeline completion / static frame redraw while inactive defers rather than submitting.
        renderer.requestStaticFrameIfActive()
        XCTAssertTrue(renderer.needsRedrawOnActive)

        appActive = false
        renderer.handleApplicationBecameActive()
        XCTAssertFalse(renderer.canSubmitMetalWork())
        XCTAssertTrue(view.isPaused)

        appActive = true
        renderer.handleApplicationBecameActive()
        XCTAssertTrue(renderer.canSubmitMetalWork())
        XCTAssertFalse(view.isPaused)

        renderer.tearDown()
        XCTAssertTrue(renderer.isTornDown)
        XCTAssertFalse(renderer.canSubmitMetalWork())
        XCTAssertNil(renderer.view)
        XCTAssertTrue(view.isPaused)
    }

    // MARK: - SU-04: Background GPU CIContext prevention & non-poisoning failedKeys

    func testBackdropImagingRoutesToSoftwareRendererWhenBackgrounded() throws {
        BackgroundGPURenderGate.shared.setTestingOverride(false)
        XCTAssertTrue(PlayerBackdropImaging.usesSoftwareRenderer())

        let source = try makeSolidCGImage(width: 160, height: 120)
        let blurred = PlayerBackdropImaging.blurredBackdrop(from: source)
        let ext = PlayerBackdropImaging.fullBleedExtension(from: source, fraction: 0.3)
        let top = PlayerBackdropImaging.fullBleedTopSoftening(from: source)

        XCTAssertNotNil(blurred)
        XCTAssertNotNil(ext)
        XCTAssertNotNil(top)

        BackgroundGPURenderGate.shared.setTestingOverride(true)
        XCTAssertFalse(PlayerBackdropImaging.usesSoftwareRenderer())
    }

    func testAppBackgroundFlagForcesSoftwareRendererWithoutGateNotifications() {
        let previous = AppBackgroundFlag.state.isSet
        defer { AppBackgroundFlag.state.set(previous) }
        BackgroundGPURenderGate.shared.setTestingOverride(nil)

        AppBackgroundFlag.state.set(true)
        XCTAssertFalse(BackgroundGPURenderGate.shared.allowsGPURendering)
        XCTAssertTrue(PlayerBackdropImaging.usesSoftwareRenderer())

        AppBackgroundFlag.state.set(false)
        XCTAssertTrue(BackgroundGPURenderGate.shared.allowsGPURendering)
        XCTAssertFalse(PlayerBackdropImaging.usesSoftwareRenderer())
    }

    func testBackdropResolverDoesNotPoisonFailedKeysWhenBackgrounded() async throws {
        let resolver = PlayerBackdropResolver()
        let key = "wave-c2-bg-key-\(UUID().uuidString)"
        let image = try makeSolidCGImage(width: 64, height: 64)

        BackgroundGPURenderGate.shared.setTestingOverride(false)
        await resolver.resolveForTesting(key: key, source: .coverBlur, allowsLoading: true) {
            nil
        }
        XCTAssertFalse(resolver.hasFailedKey(key), "Background failure must not poison failedKeys for 60s")
        XCTAssertNil(resolver.frame)

        // Immediately succeeds once foregrounded without hitting a 60s cooldown.
        BackgroundGPURenderGate.shared.setTestingOverride(true)
        await resolver.resolveForTesting(key: key, source: .coverBlur, allowsLoading: true) {
            image
        }
        XCTAssertEqual(resolver.frame?.id, key)

        // Foreground failure still records cooldown normally.
        let fgFailKey = "wave-c2-fg-fail-\(UUID().uuidString)"
        await resolver.resolveForTesting(key: fgFailKey, source: .coverBlur, allowsLoading: true) {
            nil
        }
        XCTAssertTrue(resolver.hasFailedKey(fgFailKey))
    }

    func testWidgetBookCoverRendererAndLockScreenComposerUseSoftwareRenderer() throws {
        XCTAssertTrue(WidgetBookCoverRenderer.usesSoftwareRenderer)
        XCTAssertTrue(LockScreenWallpaperComposer.usesSoftwareRenderer)

        let portrait = try makeSolidCGImage(width: 180, height: 320)
        let square = WidgetBookCoverRenderer.squareImage(portrait, pixelSize: 200, keepsWholeCover: true)
        XCTAssertEqual(square?.width, 200)
        XCTAssertEqual(square?.height, 200)

        let layout = try XCTUnwrap(LockScreenWallpaperLayout(
            sourceWidth: 180,
            sourceHeight: 320,
            visibleWidthRatio: 0.46
        ))
        let preview = LockScreenWallpaperComposer.previewImage(from: portrait, layout: layout)
        XCTAssertEqual(preview?.width, layout.width)
        XCTAssertEqual(preview?.height, layout.height)
    }

    // MARK: - SU-05: SourcesAlertVisibilityPolicy prevents AppAlertCoordinator deadlock

    func testSourcesAlertVisibilityCancelsLockWhenCoveredAndUnblocksTransportAlerts() {
        let coordinator = AppAlertCoordinator.shared
        let sourceAlertID = "test-source-\(UUID().uuidString)"
        let transportID = UUID()
        defer {
            coordinator.cancel(.sourceOperation(sourceAlertID))
            coordinator.cancel(.transport(transportID))
        }

        // Covered by SourceDetailPage -> must NOT enqueue into global coordinator.
        XCTAssertFalse(SourcesAlertVisibilityPolicy.canPresentAlert(
            isPageVisible: true,
            hasNavigationDestination: true,
            hasPresentedSheet: false
        ))
        SourcesAlertVisibilityPolicy.handleAlertIDChange(
            previousID: nil,
            currentID: sourceAlertID,
            canPresent: false,
            coordinator: coordinator
        )
        XCTAssertNotEqual(coordinator.activeRequest, .sourceOperation(sourceAlertID))

        // Uncovered -> enqueues cleanly.
        SourcesAlertVisibilityPolicy.handleVisibilityChange(
            canPresent: true,
            alertID: sourceAlertID,
            coordinator: coordinator
        )
        XCTAssertEqual(coordinator.activeRequest, .sourceOperation(sourceAlertID))

        // Navigating away or opening a sheet immediately releases activeRequest so transport alerts aren't deadlocked.
        SourcesAlertVisibilityPolicy.handleVisibilityChange(
            canPresent: false,
            alertID: sourceAlertID,
            coordinator: coordinator
        )
        XCTAssertNil(coordinator.activeRequest)
    }

    // MARK: - SU-09: Watercolor static bitmap caches purge on memory pressure & purgeAll

    func testWatercolorCachesPurgeOnMemoryPressure() async throws {
        let mask = ImmersiveWatercolorMask(image: try makeSolidCGImage(width: 32, height: 32))
        ImmersiveWatercolorWashCache.store(ImmersiveWatercolorWashMasks(key: "song-a", masks: [mask]))
        XCTAssertEqual(ImmersiveWatercolorWashCache.cachedCount, 1)

        NotificationCenter.default.post(name: .primuseMemoryPressure, object: nil)
        await Task.yield()

        XCTAssertEqual(ImmersiveWatercolorWashCache.cachedCount, 0)
        XCTAssertEqual(ImmersiveTheaterBackdropCache.cachedCount, 0)
        XCTAssertEqual(ImmersiveTheaterPuppetLibrary.cachedCount, 0)
    }

    // MARK: - SU-12: AnimatedArtworkSourceDecoder reuses single CGImageSource with autoreleasepool

    func testAnimatedArtworkSourceDecoderCachesFramesAndReusesSingleSource() async throws {
        let gifData = try makeTwoFrameGIFData()
        let decoder = try XCTUnwrap(AnimatedArtworkSourceDecoder(data: gifData))
        XCTAssertEqual(decoder.frameCount, 2)

        let cacheKey = "wave-c2-gif-\(UUID().uuidString)"
        let frame0First = await decoder.decodedFrame(at: 0, cacheKey: cacheKey, maximumPixelSize: 64)
        let frame1First = await decoder.decodedFrame(at: 1, cacheKey: cacheKey, maximumPixelSize: 64)
        XCTAssertNotNil(frame0First)
        XCTAssertNotNil(frame1First)
        let decodeCountAfterFirstPass = await decoder.decodedFrameCallCount
        XCTAssertEqual(decodeCountAfterFirstPass, 2)

        // Second pass hits animatedArtworkFrameCache without invoking ImageIO again.
        let frame0Second = await decoder.decodedFrame(at: 0, cacheKey: cacheKey, maximumPixelSize: 64)
        XCTAssertNotNil(frame0Second)
        let decodeCountAfterCacheHit = await decoder.decodedFrameCallCount
        XCTAssertEqual(decodeCountAfterCacheHit, 2)
    }

    // MARK: - SU-26: SongSelectionModel bounded membership retention & deactivate cleanup

    func testSongSelectionModelBoundsRetainedMembershipsAndClearsOnDeactivate() {
        let model = SongSelectionModel(maxRetainedMemberships: 16, maxRetainedGroupMemberships: 4)
        model.activate()

        // Retain one membership externally as a mounted row would.
        let mountedRow = model.membership(for: "song-0")
        XCTAssertFalse(mountedRow.isSelected)

        // Scroll through 200 rows; strong retention stays bounded to 16.
        for index in 1...200 {
            _ = model.membership(for: "song-\(index)")
        }
        XCTAssertLessThanOrEqual(model.retainedMembershipCount, 16)

        // Mounted row outside recent ring is still updated via weak table.
        model.toggle("song-0")
        XCTAssertTrue(mountedRow.isSelected)

        // Folder groups stay bounded too.
        let version = LibraryFolderSelectionVersion(folderRevision: 1, rowOrderRevision: 1)
        for index in 0..<20 {
            let node = LibraryFolderNodeID(sourceID: "src", kind: .folder, normalizedRelativePath: "dir-\(index)")
            _ = model.groupMembership(for: node, version: version, songIDs: ["song-\(index)"])
        }
        XCTAssertLessThanOrEqual(model.retainedGroupMembershipCount, 4)
        XCTAssertLessThanOrEqual(model.registeredFolderGroupCount, 4)

        model.deactivate()
        XCTAssertEqual(model.retainedMembershipCount, 0)
        XCTAssertEqual(model.retainedGroupMembershipCount, 0)
        XCTAssertEqual(model.registeredFolderGroupCount, 0)
        XCTAssertFalse(mountedRow.isSelected)
    }

    // MARK: - SU-27: Bounded file import & off-main CoverArtDecodedCache downsampling

    func testBoundedFileImportRejectsOversizedFilesAndDownsamplesPreview() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WaveC2Import-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let oversizedURL = dir.appendingPathComponent("oversized.bin")
        try Data(repeating: 0xAA, count: 2_048).write(to: oversizedURL)
        XCTAssertNil(LibraryArtworkFileImportHelper.readBoundedImageData(from: oversizedURL, maxBytes: 1_024))

        let validPNG = try makePNGData(width: 600, height: 400)
        let validURL = dir.appendingPathComponent("valid.png")
        try validPNG.write(to: validURL)
        let read = try XCTUnwrap(LibraryArtworkFileImportHelper.readBoundedImageData(from: validURL, maxBytes: 1_024 * 1_024))
        XCTAssertEqual(read, validPNG)

        let preview = try XCTUnwrap(LibraryArtworkFileImportHelper.decodePreviewImage(from: validPNG, maximumPixels: 128))
        let previewCG = try XCTUnwrap(preview.platformCGImage)
        XCTAssertLessThanOrEqual(max(previewCG.width, previewCG.height), 128)

        let decodedImage = await CoverArtDecodedCache.decode(data: validPNG, maximumPixels: 96)
        let decoded = try XCTUnwrap(decodedImage)
        let decodedCG = try XCTUnwrap(decoded.platformCGImage)
        XCTAssertLessThanOrEqual(max(decodedCG.width, decodedCG.height), 96)
        XCTAssertNotNil(CoverArtDecodedCache.cachedImage(for: validPNG, maximumPixels: 96))

        CoverArtDecodedCache.removeAll()
        XCTAssertNil(CoverArtDecodedCache.cachedImage(for: validPNG, maximumPixels: 96))
    }

    func testCoverArtDecodedStateInvalidatesOnDataSwapAndNil() throws {
        let dataA = try makePNGData(width: 64, height: 64)
        let dataB = try makePNGData(width: 96, height: 48)
        let imageA = try XCTUnwrap(CoverArtDecodedCache.decodeSync(data: dataA, maximumPixels: 64))
        let imageB = try XCTUnwrap(CoverArtDecodedCache.decodeSync(data: dataB, maximumPixels: 64))

        let keyA = CoverArtDecodeKey(data: dataA, maximumPixels: 64)
        let keyB = CoverArtDecodeKey(data: dataB, maximumPixels: 64)
        let keyNil = CoverArtDecodeKey(data: nil, maximumPixels: 64)
        let keyLarger = CoverArtDecodeKey(data: dataA, maximumPixels: 128)

        var state = CoverArtDecodedState()
        state.update(key: keyA, image: imageA)
        XCTAssertNotNil(state.image(for: keyA))

        // Switching to track B, nil, or a different pixel target must never display stale track A.
        XCTAssertNil(state.image(for: keyB))
        XCTAssertNil(state.image(for: keyNil))
        XCTAssertNil(state.image(for: keyLarger))

        // Decoding track B updates state cleanly; nil clears retained image.
        state.update(key: keyB, image: imageB)
        XCTAssertNotNil(state.image(for: keyB))
        XCTAssertNil(state.image(for: keyA))

        state.update(key: keyNil, image: nil)
        XCTAssertNil(state.image)
        XCTAssertNil(state.key)
    }

    // MARK: - Helpers

    private func makeSolidCGImage(width: Int, height: Int) throws -> CGImage {
        let space = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 0.25, green: 0.55, blue: 0.85, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func makePNGData(width: Int, height: Int) throws -> Data {
        let image = try makeSolidCGImage(width: width, height: height)
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    private func makeTwoFrameGIFData() throws -> Data {
        let frame0 = try makeSolidCGImage(width: 32, height: 32)
        let frame1 = try makeSolidCGImage(width: 32, height: 32)
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, UTType.gif.identifier as CFString, 2, nil))
        let frameProps = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]] as CFDictionary
        CGImageDestinationAddImage(dest, frame0, frameProps)
        CGImageDestinationAddImage(dest, frame1, frameProps)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }
}
