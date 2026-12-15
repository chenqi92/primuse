import PrimuseKit
import XCTest
#if os(iOS)
import Observation
import UIKit
#endif
@testable import Primuse

/// 「播放队列跟随播放页深色」(#553):默认关(保持 #423 的样子),随 iCloud、设置备份、扫码直传、
/// 一起听的设置包一起走,在设置搜索里搜得到。
@MainActor
final class PlayerQueuePresentationTests: XCTestCase {
    func testQueueFollowsDarkPlayerIsOffByDefault() {
        XCTAssertFalse(PlayerAppearancePreferences.queueFollowsDarkPlayerByDefault)
        XCTAssertFalse(PlayerAppearancePreferences.queueFollowsDarkPlayerKey.contains("."))
    }

    func testQueueFollowsDarkPlayerIsSyncedBackedUpSharedAndSearchable() {
        for key in PlayerAppearancePreferences.queuePresentationPreferenceKeys {
            XCTAssertTrue(InterfaceLayoutSync.keys.contains(key), key)
            XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(key), key)
            XCTAssertTrue(ListeningShareSettingsPolicy.allowedKeys.contains(key), key)
        }
        XCTAssertTrue(SettingsCatalog.search("队列").map(\.id).contains("appearance.playerQueueFollowsDark"))
        #if os(iOS)
        XCTAssertEqual(SettingsCatalog.byID["appearance.playerQueueFollowsDark"]?.anchorID, "appearance.playerQueueFollowsDark")
        #endif
    }

    #if os(iOS)
    func testMiniPlayerClearanceIgnoresPageRecessionDuringRelayout() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        let tabs = UITabBarController()
        let tab = UIViewController()
        tabs.viewControllers = [tab]
        window.rootViewController = root
        root.addChild(tabs)
        tabs.view.frame = root.view.bounds
        root.view.addSubview(tabs.view)
        tabs.didMove(toParent: root)
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        window.layoutIfNeeded()
        let bar = tabs.tabBar
        let atRest = bar.convert(bar.bounds, to: window).minY
        let expected = window.bounds.maxY - window.safeAreaInsets.bottom - atRest
        XCTAssertGreaterThan(expected, 0)
        root.view.layer.sublayerTransform = CATransform3DMakeScale(0.925, 0.925, 1)
        XCTAssertLessThan(bar.convert(bar.bounds, to: window).minY, atRest - 10)

        let reserve = BottomSafeAreaReserve.ReserveController(container: .tabChild)
        let measured = expectation(description: "tab bar measured during a pull")
        measured.assertForOverFulfill = false
        reserve.onTabBarClearanceChange = { value in
            XCTAssertEqual(value, expected, accuracy: 0.5)
            measured.fulfill()
        }
        tab.addChild(reserve)
        tab.view.addSubview(reserve.view)
        reserve.didMove(toParent: tab)
        await fulfillment(of: [measured], timeout: 1)
    }

    func testFullWidthSheetStageKeepsHostedViewFullSizeAndTracksFlickVelocity() {
        let container = CGSize(width: 390, height: 844)
        let fullBar = CGRect(x: 0, y: 705, width: 390, height: 56)
        let stage = PlayerOverlayMorphStageView(frame: CGRect(origin: .zero, size: container))
        let hosted = UIView()
        stage.installHostedView(hosted)
        stage.layoutIfNeeded()

        let motion = PlayerOverlayMotion()
        motion.containerSize = container
        motion.capsule = fullBar
        motion.attach(stageView: stage)
        motion.setProgress(0.5)

        XCTAssertEqual(hosted.transform, .identity)
        XCTAssertEqual(hosted.alpha, 1, accuracy: 0.001)
        XCTAssertEqual(stage.alpha, 1, accuracy: 0.001)

        motion.setProgress(1)
        motion.setOffset(CGSize(width: 0, height: 40), timestamp: 10.00)
        motion.setOffset(CGSize(width: 0, height: 100), timestamp: 10.03)
        motion.setOffset(CGSize(width: 0, height: 160), timestamp: 10.06)

        let flickVelocity = motion.interactiveOffsetVelocity(at: 10.07)
        XCTAssertEqual(flickVelocity.height, 2000, accuracy: 1)

        // Holding finger stationary for >90ms before release zeroes out inertia.
        let pausedVelocity = motion.interactiveOffsetVelocity(at: 10.20)
        XCTAssertEqual(pausedVelocity.height, 0, accuracy: 0.001)
        motion.stop()
    }

    func testFullWidthSheetFliesTheCoverBetweenMiniPlayerAndArtworkSlot() {
        let container = CGSize(width: 390, height: 844)
        let fullBar = CGRect(x: 0, y: 705, width: 390, height: 56)
        let cover = CGRect(x: 31, y: 120, width: 328, height: 328)
        let stage = PlayerOverlayMorphStageView(frame: CGRect(origin: .zero, size: container))
        let page = UIView(frame: CGRect(origin: .zero, size: container))
        let artwork = NowPlayingCardArtworkStageView(frame: CGRect(origin: .zero, size: container))
        page.addSubview(artwork)
        artwork.installContentView(UIView(), renderSize: 512)
        artwork.updatePose(rect: cover, cornerRadius: 12, shadow: .init(opacity: 0.6), renderSize: 512,
                           placement: .cover, artworkAppearsPlaying: true,
                           containerSize: container, reduceMotion: false)
        stage.installHostedView(page)
        stage.layoutIfNeeded()

        let motion = PlayerOverlayMotion()
        motion.containerSize = container
        motion.capsule = fullBar
        let thumbnail = MiniPlayerView.artworkFrame(inBar: fullBar, isRightToLeft: false)
        motion.miniArtworkFrame = thumbnail
        motion.attach(stageView: stage)
        motion.setProgress(1)
        XCTAssertFalse(artwork.isInOverlayFlight)

        let grabber = UIView()
        stage.registerGrabber(grabber)
        func visibleCover() -> CGRect { artwork.moverView.convert(artwork.moverView.bounds, to: stage) }
        motion.setOffset(CGSize(width: 0, height: 100))
        XCTAssertEqual(visibleCover().midY, cover.midY + 100, accuracy: 0.5)
        XCTAssertEqual(visibleCover().midX, cover.midX, accuracy: 0.5)
        XCTAssertEqual(visibleCover().width, cover.width, accuracy: 0.5)
        XCTAssertEqual(artwork.moverView.frame, cover)

        // However deep the pull, the cover rides the card at full size, and the grabber and shadow stay.
        let pull = CGSize(width: 0, height: 480)
        motion.setOffset(pull)
        XCTAssertTrue(artwork.isInOverlayFlight)
        let held = visibleCover()
        let offset = PlayerOverlayMorphGeometry.sheetPull(pull.height, barTop: fullBar.minY).offset
        XCTAssertEqual(artwork.moverView.frame, cover)
        XCTAssertEqual(held.width, cover.width, accuracy: 0.5)
        XCTAssertEqual(held.midX, cover.midX, accuracy: 0.5)
        XCTAssertEqual(held.midY, cover.midY + offset, accuracy: 0.5)
        XCTAssertLessThan(held.maxY, container.height)
        XCTAssertGreaterThan(held.midY, cover.midY + 300)
        XCTAssertEqual(artwork.shadowContainerView.alpha, 0.6, accuracy: 0.001)
        XCTAssertEqual(grabber.alpha, 1, accuracy: 0.001)
        XCTAssertFalse(artwork.moverView.superview === stage)
        motion.setProgress(0.9999)
        XCTAssertEqual(visibleCover().midY, held.midY, accuracy: 0.1)
        XCTAssertEqual(visibleCover().width, held.width, accuracy: 0.1)
        // Only after release does it leave the fading card and shrink toward the thumbnail.
        motion.setProgress(0.5)
        XCTAssertTrue(artwork.moverView.superview === stage)
        XCTAssertLessThan(visibleCover().width, cover.width)
        XCTAssertGreaterThan(visibleCover().width, thumbnail.width)
        XCTAssertLessThan(visibleCover().midX, cover.midX)
        XCTAssertGreaterThan(visibleCover().midX, thumbnail.midX)
        motion.setProgress(0.02)
        XCTAssertEqual(visibleCover().midX, thumbnail.midX, accuracy: 0.1)
        XCTAssertEqual(visibleCover().midY, thumbnail.midY, accuracy: 0.1)
        XCTAssertEqual(visibleCover().width, thumbnail.width, accuracy: 0.1)
        motion.setProgress(1)
        motion.setOffset(CGSize(width: 0, height: 670))
        XCTAssertEqual(grabber.alpha, 1, accuracy: 0.001)
        let deepOffset = PlayerOverlayMorphGeometry.sheetPull(670, barTop: fullBar.minY).offset
        XCTAssertEqual(visibleCover().midY, cover.midY + deepOffset, accuracy: 0.5)
        XCTAssertEqual(visibleCover().width, cover.width, accuracy: 0.5)
        XCTAssertLessThan(visibleCover().maxY, container.height)
        XCTAssertEqual(artwork.shadowContainerView.alpha, 0.6, accuracy: 0.001)
        motion.setOffset(pull)
        XCTAssertEqual(visibleCover().midY, held.midY, accuracy: 0.1)
        XCTAssertEqual(visibleCover().width, held.width, accuracy: 0.1)
        motion.setOffset(.zero)
        XCTAssertTrue(artwork.moverView.superview === artwork)
        XCTAssertFalse(artwork.isInOverlayFlight)
        XCTAssertEqual(grabber.alpha, 1)
        XCTAssertEqual(artwork.shadowContainerView.alpha, 0.6, accuracy: 0.001)
        XCTAssertEqual(artwork.moverView.frame, cover)
        motion.setOffset(CGSize(width: 115, height: 0))
        XCTAssertFalse(artwork.isInOverlayFlight)
        XCTAssertEqual(artwork.moverView.frame, cover)
        motion.setOffset(.zero)

        // Halfway: the cover sits halfway between the thumbnail and its slot on screen, while the card has risen halfway.
        motion.setProgress(0.5)
        XCTAssertTrue(artwork.isInOverlayFlight)
        XCTAssertEqual(grabber.alpha, 0)
        let cardTop = fullBar.minY * 0.5
        XCTAssertEqual(artwork.moverView.center.y, (thumbnail.midY + cover.midY) / 2 - cardTop, accuracy: 0.5)
        XCTAssertEqual(artwork.moverView.center.x, (thumbnail.midX + cover.midX) / 2, accuracy: 0.5)
        XCTAssertEqual(artwork.moverView.frame.width, (thumbnail.width + cover.width) / 2, accuracy: 0.5)

        // A pose change during the flight is only recorded; landing puts the cover exactly on the latest pose.
        let paused = cover.insetBy(dx: 20, dy: 20)
        artwork.updatePose(rect: paused, cornerRadius: 12, shadow: .init(), renderSize: 512,
                           placement: .cover, artworkAppearsPlaying: false,
                           containerSize: container, reduceMotion: false)
        XCTAssertEqual(artwork.moverView.frame.width, (thumbnail.width + cover.width) / 2, accuracy: 0.5)
        motion.setProgress(1)
        XCTAssertFalse(artwork.isInOverlayFlight)
        XCTAssertEqual(artwork.moverView.frame.minX, paused.minX, accuracy: 0.5)
        XCTAssertEqual(artwork.moverView.frame.minY, paused.minY, accuracy: 0.5)
        XCTAssertEqual(artwork.moverView.frame.width, paused.width, accuracy: 0.5)
        motion.stop()
    }

    func testGlassCapsuleUsesLiveThumbnailAndRestoresArtworkAfterCancellation() throws {
        let size = CGSize(width: 390, height: 844)
        let stage = PlayerOverlayMorphStageView(frame: CGRect(origin: .zero, size: size))
        let page = UIView(frame: stage.bounds)
        let artwork = NowPlayingCardArtworkStageView(frame: page.bounds)
        let cover = CGRect(x: 31, y: 120, width: 328, height: 328)
        page.addSubview(artwork)
        artwork.installContentView(UIView(), renderSize: 512)
        artwork.updatePose(rect: cover, cornerRadius: 12, shadow: .init(opacity: 0.6), renderSize: 512,
                           placement: .cover, artworkAppearsPlaying: true, containerSize: size, reduceMotion: false)
        stage.installHostedView(page)
        stage.layoutIfNeeded()
        let motion = PlayerOverlayMotion()
        let bar = CGRect(x: 78, y: 754, width: 234, height: 48)
        let thumbnail = CGRect(x: 268, y: 762, width: 32, height: 32)
        motion.containerSize = size
        motion.capsule = bar
        motion.miniArtworkFrame = thumbnail
        motion.attach(stageView: stage)
        defer { motion.stop() }

        func visibleCover() -> CGRect { artwork.moverView.convert(artwork.moverView.bounds, to: stage) }
        motion.setProgress(0.05)
        XCTAssertTrue(artwork.isInOverlayFlight)
        XCTAssertEqual(page.alpha, 0)
        XCTAssertFalse(artwork.moverView.isDescendant(of: page))
        XCTAssertEqual(visibleCover().midX, thumbnail.midX, accuracy: 0.1)
        XCTAssertEqual(visibleCover().midY, thumbnail.midY, accuracy: 0.1)
        XCTAssertEqual(visibleCover().width, thumbnail.width, accuracy: 0.1)
        motion.setProgress(0.5)
        let midway = visibleCover()
        XCTAssertGreaterThan(midway.width, thumbnail.width)
        XCTAssertLessThan(midway.width, cover.width)
        motion.setProgress(1)
        XCTAssertTrue(artwork.moverView.superview === artwork)
        XCTAssertEqual(visibleCover(), cover)
        motion.setOffset(CGSize(width: 0, height: 120))
        XCTAssertEqual(visibleCover().midY, cover.midY + 120, accuracy: 0.1)
        XCTAssertLessThan(visibleCover().width, cover.width)
        motion.setOffset(.zero)
        XCTAssertFalse(artwork.isInOverlayFlight)
        XCTAssertEqual(visibleCover(), cover)
        motion.setProgress(0.35)
        motion.stop()
        XCTAssertTrue(artwork.moverView.superview === artwork)
        XCTAssertFalse(artwork.isInOverlayFlight)
        XCTAssertEqual(artwork.moverView.frame, cover)
    }

    func testGlassAnchorFollowsInlineSwitchAndRejectsHiddenThumbnails() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        let geometry = NowPlayingCapsuleGeometry.shared
        let bar = UIView(frame: CGRect(x: 16, y: 694, width: 358, height: 56))
        let original = UIView(frame: CGRect(x: 32, y: 707, width: 30, height: 30))
        let inline = UIView(frame: CGRect(x: 268, y: 762, width: 32, height: 32))
        for view in [bar, original, inline] { root.view.addSubview(view) }
        geometry.register(bar)
        geometry.register(original, artworkCornerRadius: 6)
        geometry.register(inline, artworkCornerRadius: 6)
        XCTAssertEqual(geometry.placement(in: window)?.artwork, original.frame)
        bar.frame = CGRect(x: 78, y: 754, width: 234, height: 48)
        XCTAssertEqual(geometry.placement(in: window)?.artwork, inline.frame)
        inline.isHidden = true
        XCTAssertEqual(geometry.placement(in: window)?.artwork, .zero)
        inline.isHidden = false
        let motion = PlayerOverlayMotion()
        let stage = PlayerOverlayMorphStageView(frame: root.view.bounds)
        root.view.addSubview(stage)
        motion.containerSize = stage.bounds.size
        motion.attach(stageView: stage)
        XCTAssertEqual(motion.updateMiniPlayerPlacement(isRightToLeft: true, reduceMotion: true), bar.frame)
        XCTAssertEqual(motion.miniArtworkFrame, .zero)
        if UIDevice.current.userInterfaceIdiom == .phone {
            let restingBar = bar.frame
            let restingArtwork: CGRect
            if #available(iOS 26.0, *) {
                restingArtwork = inline.frame
            } else {
                // 旧版系统没有内嵌胶囊，只有全宽条可提供飞行动画的起点。
                restingArtwork = .zero
            }
            XCTAssertEqual(motion.updateMiniPlayerPlacement(isRightToLeft: true, reduceMotion: false), restingBar)
            XCTAssertEqual(motion.miniArtworkFrame, restingArtwork)
            motion.setProgress(0.6)
            root.view.layer.sublayerTransform = CATransform3DMakeScale(0.97, 0.97, 1)
            XCTAssertNotEqual(geometry.placement(in: window)?.bar, restingBar)
            XCTAssertEqual(motion.updateMiniPlayerPlacement(isRightToLeft: true, reduceMotion: false), restingBar)
            XCTAssertEqual(motion.miniArtworkFrame, restingArtwork)
            root.view.layer.sublayerTransform = CATransform3DIdentity
            motion.setProgress(1)
        }
    }

    func testCapsulePopsOnlyAfterLanding() async {
        let signal = NowPlayingCollapseSignal.shared
        let strip = signal.stripRevision
        let thumbnail = signal.revision
        let motion = PlayerOverlayMotion()
        motion.containerSize = CGSize(width: 390, height: 844)
        motion.capsule = CGRect(x: 16, y: 694, width: 358, height: 56)
        motion.setProgress(1)
        motion.setOffset(CGSize(width: 0, height: 40), timestamp: 10)
        motion.setOffset(CGSize(width: 0, height: 160), timestamp: 10.03)
        motion.animateDownwardDismissal(spring: .init(duration: 0.42, bounce: 0.12), now: 10.04)
        motion.stop()
        XCTAssertEqual(signal.revision, thumbnail)

        let landed = expectation(description: "glass capsule receives its thumbnail")
        motion.animateDownwardDismissal(spring: .init(duration: 0.42, bounce: 0.12)) {
            XCTAssertEqual(motion.progress, 0)
            landed.fulfill()
        }
        await fulfillment(of: [landed], timeout: 2)
        XCTAssertEqual(signal.revision, thumbnail + 1)
        XCTAssertEqual(signal.stripRevision, strip)
    }

    func testPlayerPullReleasesTabTransformsOnInterruptionAndLanding() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        window.layoutIfNeeded()
        let host = UIView(frame: root.view.bounds)
        root.view.addSubview(host)
        let tabs = UITabBarController()
        tabs.viewControllers = [UIViewController()]
        root.addChild(tabs)
        tabs.view.frame = host.bounds
        host.addSubview(tabs.view)
        tabs.didMove(toParent: root)
        tabs.view.layoutIfNeeded()
        let stage = PlayerOverlayMorphStageView(frame: root.view.bounds)
        root.view.addSubview(stage)
        let motion = PlayerOverlayMotion()
        motion.containerSize = stage.bounds.size
        motion.capsule = CGRect(x: 16, y: stage.bounds.height - 150, width: stage.bounds.width - 32, height: 56)
        motion.miniArtworkFrame = CGRect(x: 32, y: motion.capsule.midY - 15, width: 30, height: 30)
        motion.attach(stageView: stage)
        motion.setProgress(1)
        motion.setOffset(CGSize(width: 0, height: 120))
        XCTAssertLessThan(host.layer.sublayerTransform.m11, 1)
        motion.setOffset(.zero)
        XCTAssertTrue(CATransform3DIsIdentity(host.layer.sublayerTransform))
        motion.setProgress(0.5)
        XCTAssertLessThan(host.layer.sublayerTransform.m11, 1)
        motion.stop()
        XCTAssertTrue(CATransform3DIsIdentity(host.layer.sublayerTransform))
        let bar = tabs.tabBar
        let rest = bar.convert(bar.bounds, to: window)
        let top = tabs.view.safeAreaInsets.top
        motion.capsule = CGRect(x: 0, y: rest.minY - 56, width: stage.bounds.width, height: 56)
        motion.setProgress(1)
        motion.setOffset(CGSize(width: 0, height: 140))
        XCTAssertGreaterThan(bar.layer.sublayerTransform.m42, 0)
        motion.setOffset(.zero)
        XCTAssertTrue(CATransform3DIsIdentity(bar.layer.sublayerTransform))
        motion.setProgress(0.12)
        XCTAssertGreaterThan(bar.layer.sublayerTransform.m42, 0)
        motion.setProgress(0.04)
        XCTAssertTrue(CATransform3DIsIdentity(bar.layer.sublayerTransform))
        XCTAssertTrue(CATransform3DIsIdentity(host.layer.sublayerTransform))
        motion.setProgress(0)
        XCTAssertEqual(bar.convert(bar.bounds, to: window), rest)
        XCTAssertEqual(tabs.view.safeAreaInsets.top, top)
        motion.setProgress(0.5)
        motion.stop()
        XCTAssertTrue(CATransform3DIsIdentity(bar.layer.sublayerTransform))
        XCTAssertTrue(CATransform3DIsIdentity(host.layer.sublayerTransform))
    }

    func testFullWidthBarReturnsDuringDismissalAndRespondsToFlickSpeed() async {
        let signal = NowPlayingCollapseSignal.shared
        let strip = signal.stripRevision
        let thumbnail = signal.revision
        let motion = PlayerOverlayMotion()
        motion.containerSize = CGSize(width: 390, height: 844)
        motion.capsule = CGRect(x: 0, y: 705, width: 390, height: 56)
        motion.setProgress(1)
        motion.setOffset(CGSize(width: 0, height: 150))
        motion.animateDownwardDismissal(spring: .init(duration: 0.36, bounce: 0))
        motion.stop()
        XCTAssertEqual(signal.stripRevision, strip)

        let landed = expectation(description: "full-width bar receives the cover")
        motion.animateDownwardDismissal(spring: .init(duration: 0.36, bounce: 0)) {
            XCTAssertEqual(signal.stripRevision, strip + 1)
            landed.fulfill()
        }
        await fulfillment(of: [landed], timeout: 3)
        motion.stop()
        XCTAssertEqual(signal.stripRevision, strip + 1)
        XCTAssertEqual(signal.revision, thumbnail)
        let slowLift = signal.stripLift
        motion.setProgress(1)
        motion.setOffset(CGSize(width: 0, height: 50), timestamp: 10)
        motion.setOffset(CGSize(width: 0, height: 150), timestamp: 10.04)
        let returned = expectation(description: "the strip starts returning while the card is still moving")
        withObservationTracking {
            _ = signal.stripRevision
        } onChange: {
            MainActor.assumeIsolated {
                XCTAssertGreaterThan(motion.progress, 0)
                XCTAssertLessThan(motion.progress, 0.3)
                returned.fulfill()
            }
        }
        motion.animateDownwardDismissal(spring: .init(duration: 0.36, bounce: 0), now: 10.05)
        await fulfillment(of: [returned], timeout: 2)
        XCTAssertGreaterThan(signal.stripLift, slowLift)
        XCTAssertLessThanOrEqual(signal.stripLift, 4)
        motion.stop()
    }

    func testCardShadowStaysClearBehindTheCoverAndFallsDownwards() async throws {
        let spec = LyricsArtworkShadow(opacity: 1, radius: 8, y: 5)
        let result = await LyricsCoverShadowSpriteCache.cardShadow(side: 96, cornerRadius: 6, shadow: spec, scale: 2)
        let image = try XCTUnwrap(result)
        let padding = Int(LyricsCoverShadowSpriteCache.padding(for: spec) * 2)
        let side = 96 * 2 + padding * 2
        XCTAssertEqual(image.width, side)
        XCTAssertEqual(image.height, side)
        let pixels = try XCTUnwrap(image.dataProvider?.data)
        let bytes = try XCTUnwrap(CFDataGetBytePtr(pixels))
        func alpha(_ row: Int) -> UInt8 { bytes[row * image.bytesPerRow + side / 2 * 4 + 3] }
        XCTAssertEqual(alpha(side / 2), 0)
        XCTAssertGreaterThan(alpha(side - padding + 2), alpha(padding - 3))
        XCTAssertTrue(LyricsCoverShadowSpriteCache.cachedImage(
            side: 96, cornerRadius: 6, shadow: spec, scale: 2
        ) === image)
    }
    #endif
}
