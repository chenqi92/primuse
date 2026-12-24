import PrimuseKit
import XCTest
#if os(iOS)
import SwiftUI
import UIKit
#endif
@testable import Primuse

#if os(iOS)
@MainActor @Observable
private final class StripEnvironmentPhase {
    var locale = "ja"
}
#endif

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
        XCTAssertEqual(artwork.moverView.frame, cover)
        XCTAssertEqual(held.width, cover.width, accuracy: 0.5)
        XCTAssertEqual(held.midX, cover.midX, accuracy: 0.5)
        XCTAssertEqual(held.midY, cover.midY + pull.height, accuracy: 0.5)
        XCTAssertEqual(artwork.shadowContainerView.alpha, 0.6, accuracy: 0.001)
        XCTAssertEqual(grabber.alpha, 1, accuracy: 0.001)
        XCTAssertFalse(artwork.moverView.superview === stage)
        motion.setProgress(0.9999)
        XCTAssertEqual(visibleCover().midY, held.midY, accuracy: 0.1)
        XCTAssertEqual(visibleCover().width, held.width, accuracy: 0.1)
        // Only after release does it leave the fading card and shrink toward the thumbnail riding the card's top edge.
        motion.setProgress(0.5)
        XCTAssertTrue(artwork.moverView.superview === stage)
        XCTAssertLessThan(visibleCover().width, cover.width)
        XCTAssertGreaterThan(visibleCover().width, thumbnail.width)
        XCTAssertLessThan(visibleCover().midX, cover.midX)
        XCTAssertGreaterThan(visibleCover().midX, thumbnail.midX)
        motion.setProgress(0.02)
        let ride = (pull.height - fullBar.minY) * 0.02
        XCTAssertEqual(visibleCover().midX, thumbnail.midX, accuracy: 0.1)
        XCTAssertEqual(visibleCover().midY, thumbnail.midY + ride, accuracy: 0.1)
        XCTAssertEqual(visibleCover().width, thumbnail.width, accuracy: 0.1)
        motion.setProgress(1)
        motion.setOffset(CGSize(width: 0, height: 670))
        XCTAssertEqual(grabber.alpha, 1, accuracy: 0.001)
        XCTAssertEqual(visibleCover().midY, cover.midY + 670, accuracy: 0.5)
        XCTAssertEqual(visibleCover().width, cover.width, accuracy: 0.5)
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

        // Halfway up, the cover is about halfway between the thumbnail and its slot, above the still translucent card.
        motion.setProgress(0.3)
        XCTAssertEqual(grabber.alpha, 0)
        motion.setProgress(0.5)
        XCTAssertTrue(artwork.isInOverlayFlight)
        XCTAssertTrue(artwork.moverView.superview === stage)
        let halfway = visibleCover()
        XCTAssertEqual(halfway.midX, (thumbnail.midX + cover.midX) / 2, accuracy: 4)
        XCTAssertEqual(halfway.midY, (thumbnail.midY + cover.midY) / 2, accuracy: 8)
        XCTAssertEqual(halfway.width, (thumbnail.width + cover.width) / 2, accuracy: 8)

        // A pose change during the flight is only recorded; landing puts the cover exactly on the latest pose.
        let paused = cover.insetBy(dx: 20, dy: 20)
        artwork.updatePose(rect: paused, cornerRadius: 12, shadow: .init(), renderSize: 512,
                           placement: .cover, artworkAppearsPlaying: false,
                           containerSize: container, reduceMotion: false)
        XCTAssertEqual(visibleCover().width, halfway.width, accuracy: 0.5)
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
        let marker = UIView(frame: bar.bounds)
        bar.addSubview(marker)
        func shownBar() -> CGRect { marker.convert(marker.bounds, to: window) }
        motion.capsule = CGRect(x: 0, y: rest.minY - 56, width: stage.bounds.width, height: 56)
        motion.setProgress(1)
        motion.setOffset(CGSize(width: 0, height: 140))
        // Below the card the tab bar is out of sight, and it stays as wide as the screen while its page shrinks.
        XCTAssertLessThan(host.layer.sublayerTransform.m11, 0.95)
        XCTAssertEqual(shownBar().minY, window.bounds.maxY, accuracy: 0.5)
        XCTAssertEqual(shownBar().width, rest.width, accuracy: 0.5)
        XCTAssertEqual(shownBar().midX, rest.midX, accuracy: 0.5)
        motion.setOffset(.zero)
        XCTAssertTrue(CATransform3DIsIdentity(bar.layer.sublayerTransform))
        // On the way up it leaves gradually, starting exactly where it rests.
        motion.setProgress(0.04)
        XCTAssertEqual(shownBar().minY, rest.minY, accuracy: 0.5)
        XCTAssertEqual(shownBar().width, rest.width, accuracy: 0.5)
        motion.setProgress(0.4)
        XCTAssertGreaterThan(shownBar().minY, rest.minY + 10)
        XCTAssertLessThan(shownBar().minY, window.bounds.maxY)
        XCTAssertEqual(shownBar().width, rest.width, accuracy: 0.5)
        motion.setProgress(0)
        XCTAssertEqual(bar.convert(bar.bounds, to: window), rest)
        XCTAssertEqual(tabs.view.safeAreaInsets.top, top)
        motion.setProgress(0.5)
        motion.stop()
        XCTAssertTrue(CATransform3DIsIdentity(bar.layer.sublayerTransform))
        XCTAssertTrue(CATransform3DIsIdentity(host.layer.sublayerTransform))
    }

    private let fullWidthBar = CGRect(x: 0, y: 705, width: 390, height: 56)

    private func fullWidthMotion() -> PlayerOverlayMotion {
        let motion = PlayerOverlayMotion()
        motion.containerSize = CGSize(width: 390, height: 844)
        motion.capsule = fullWidthBar
        motion.setProgress(1)
        return motion
    }

    /// Steps the animation at 120 Hz without waiting for the display, one sample per frame, until `isDone`.
    private func frames(of motion: PlayerOverlayMotion, until isDone: () -> Bool) -> [(top: CGFloat, blend: CGFloat)] {
        var samples: [(top: CGFloat, blend: CGFloat)] = []
        var now: CFTimeInterval = 100
        while !isDone(), samples.count < 240 {
            motion.advance(from: now, to: now + 1.0 / 120)
            now += 1.0 / 120
            samples.append((motion.offset.height, motion.blend))
        }
        return samples
    }

    func testFullWidthCollapseCarriesTheFingerSpeedPastTheBarAndSettles() throws {
        let thumbnail = NowPlayingCollapseSignal.shared.revision
        /// Lets go of a card pulled down to `pull` while the finger moves at `speed`.
        func release(from pull: CGFloat, speed: CGFloat) -> [(top: CGFloat, blend: CGFloat)] {
            let motion = fullWidthMotion()
            motion.setOffset(CGSize(width: 0, height: pull - speed * 0.04), timestamp: 10)
            motion.setOffset(CGSize(width: 0, height: pull), timestamp: 10.04)
            XCTAssertEqual(motion.blend, 0)
            var landed = false
            motion.animateDownwardDismissal(
                spring: .init(duration: PlayerSheetMotionPolicy.collapseDuration, bounce: 0), now: 10.05
            ) { landed = true }
            let samples = frames(of: motion) { landed }
            XCTAssertTrue(landed)
            XCTAssertEqual(motion.progress, 0)
            XCTAssertEqual(motion.offset, .zero)
            XCTAssertEqual(motion.blend, 1)
            return Array(samples.dropLast())
        }
        let bar = fullWidthBar.minY
        let slow = release(from: 420, speed: 0)
        XCTAssertLessThanOrEqual(try XCTUnwrap(slow.map(\.top).max()), bar + 0.5)
        XCTAssertTrue(zip(slow, slow.dropFirst()).allSatisfy { $0.top <= $1.top })
        XCTAssertEqual(try XCTUnwrap(slow.last).top, bar, accuracy: 1)

        // The first frames keep the finger's pace instead of jumping ahead or holding back.
        let brisk = release(from: 420, speed: 1_400)
        XCTAssertEqual((brisk[0].top - 420) * 120, 1_400, accuracy: 250)
        // Near the bar a faster release runs further past it, and never off the screen.
        let soft = try XCTUnwrap(release(from: 680, speed: 900).map(\.top).max())
        let hard = try XCTUnwrap(release(from: 680, speed: 2_600).map(\.top).max())
        XCTAssertGreaterThan(hard, soft + 5)
        XCTAssertLessThanOrEqual(hard, bar + PlayerSheetMotionPolicy.maximumOvershoot + 0.5)

        // Turning into the bar takes the same time however fast the card was thrown.
        for (gentle, thrown) in zip(slow, release(from: 420, speed: 3_000)) {
            XCTAssertEqual(gentle.blend, thrown.blend, accuracy: 0.001)
        }
        XCTAssertEqual(NowPlayingCollapseSignal.shared.revision, thumbnail)
    }

    func testReopeningDuringTheCollapseContinuesFromWhereTheCardIs() {
        let motion = fullWidthMotion()
        motion.setOffset(CGSize(width: 0, height: 300))
        motion.animateDownwardDismissal(spring: .init(duration: PlayerSheetMotionPolicy.collapseDuration, bounce: 0)) {
            XCTFail("an interrupted collapse must not finish")
        }
        _ = frames(of: motion) { motion.blend >= 0.3 }
        XCTAssertFalse(motion.hasLanded)
        let (top, blend) = (motion.offset.height, motion.blend)
        var reopened = false
        motion.animateExpansion(spring: .init(duration: PlayerSheetMotionPolicy.expansionDuration, bounce: 0)) { reopened = true }
        XCTAssertEqual(motion.offset.height, top)
        XCTAssertEqual(motion.blend, blend)
        let samples = frames(of: motion) { reopened }
        XCTAssertTrue(reopened)
        XCTAssertEqual(samples[0].blend, blend, accuracy: 0.08)
        XCTAssertEqual(motion.offset, .zero)
        XCTAssertEqual(motion.progress, 1)
        motion.stop()
    }

    func testMiniPlayerStripRidesTheCardAndComesBack() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.overrideUserInterfaceStyle = .light
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        window.layoutIfNeeded()
        let size = root.view.bounds.size
        let bar = CGRect(x: 0, y: size.height - 139, width: size.width, height: 56)
        let content = UIHostingConfiguration { Button("Play") {}.frame(maxWidth: .infinity, maxHeight: .infinity) }
        let surface = LegacyStripSurface(content: content.margins(.all, 0).makeContentView(), tint: LegacyStripTint())
        surface.frame = bar
        root.view.addSubview(surface)
        let stage = PlayerOverlayMorphStageView(frame: root.view.bounds)
        stage.overrideUserInterfaceStyle = .dark
        root.view.addSubview(stage)
        stage.installHostedView(UIView())
        window.layoutIfNeeded()
        func assertAtRest(line: UInt = #line) {
            XCTAssertNil(surface.borrower, line: line)
            XCTAssertTrue(surface.material.superview === surface && surface.foreground.superview === surface, line: line)
            XCTAssertEqual(surface.material.frame, surface.bounds, line: line)
            XCTAssertEqual(surface.foreground.frame, surface.bounds, line: line)
            XCTAssertEqual(surface.foreground.alpha, 1, line: line)
            XCTAssertFalse(surface.material.isHidden || surface.foreground.isHidden, line: line)
        }
        let motion = PlayerOverlayMotion()
        motion.containerSize = size
        motion.capsule = bar
        motion.attach(stageView: stage)
        motion.setProgress(1)
        assertAtRest()

        // While the finger is down the card is opaque: neither layer shows, and the bar's place is empty.
        motion.setOffset(CGSize(width: 0, height: bar.minY + 20))
        XCTAssertTrue(surface.borrower === stage)
        XCTAssertTrue(surface.material.isHidden && surface.foreground.isHidden)
        XCTAssertNil(surface.hitTest(CGPoint(x: size.width / 2, y: 28), with: nil))

        // Once it turns into the bar, the content rides the card's top edge and the material sits exactly under the card.
        motion.setOffset(.zero)
        motion.setProgress(0.3)
        let top = bar.minY * 0.7
        XCTAssertEqual(surface.foreground.frame.minY, top, accuracy: 0.5)
        XCTAssertEqual(surface.foreground.frame.size, bar.size)
        XCTAssertGreaterThan(surface.foreground.alpha, 0.9)
        XCTAssertFalse(surface.material.isHidden)
        XCTAssertEqual(surface.material.frame.minY, top, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(surface.material.frame.maxY, bar.maxY - 0.5)
        let order = stage.subviews
        XCTAssertLessThan(try XCTUnwrap(order.firstIndex(of: surface.material)),
                          try XCTUnwrap(order.firstIndex(of: surface.foreground)))
        // A player that is always dark does not darken the bar it carries.
        XCTAssertEqual(surface.foreground.traitCollection.userInterfaceStyle, .light)
        XCTAssertEqual(surface.material.traitCollection.userInterfaceStyle, .light)
        XCTAssertNotNil(surface.hitTest(CGPoint(x: size.width / 2, y: 28), with: nil))

        motion.setProgress(0)
        assertAtRest()
        motion.setProgress(0.3)
        XCTAssertNotNil(surface.borrower)
        motion.stop()
        assertAtRest()
        motion.setProgress(0.3)
        stage.removeFromSuperview()
        assertAtRest()
        // A sideways dismissal uncovers the resting bar instead of carrying it along.
        root.view.addSubview(stage)
        motion.setProgress(1)
        motion.setOffset(CGSize(width: 120, height: 0))
        assertAtRest()
        motion.stop()
    }

    func testMiniPlayerStripFollowsTheEnvironmentAroundIt() async throws {
        @MainActor final class Seen { var locales: [String] = [] }
        struct Probe: View {
            let seen: Seen
            @Environment(\.locale) private var locale
            var body: some View {
                Color.clear.onChange(of: locale.identifier, initial: true) { _, value in seen.locales.append(value) }
            }
        }
        /// Changes only the environment: the strip itself is never handed a new value.
        struct Surroundings: ViewModifier {
            let phase: StripEnvironmentPhase
            func body(content: Content) -> some View { content.environment(\.locale, Locale(identifier: phase.locale)) }
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let phase = StripEnvironmentPhase(), seen = Seen()
        window.rootViewController = UIHostingController(
            rootView: LegacyMiniPlayerStrip(content: Probe(seen: seen)).frame(height: 56).modifier(Surroundings(phase: phase))
        )
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        try await Task.sleep(for: .milliseconds(150))
        phase.locale = "fr"
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(seen.locales, ["ja", "fr"])
    }

    /// A new song recolours the app from its cover, which SwiftUI hands to the strip only as a UIKit tint.
    /// The strip sits at the very bottom here, where a hard flick takes it: the home indicator must not squeeze it.
    func testMiniPlayerStripTakesOverANewThemeColorEvenAtTheScreenEdge() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(
            rootView: LegacyMiniPlayerStrip(content: Rectangle().fill(.tint)).frame(height: 56)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .ignoresSafeArea()
        )
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        try await Task.sleep(for: .milliseconds(150))
        let bar = CGRect(x: 0, y: window.bounds.maxY - 56, width: window.bounds.width, height: 56)
        let surface = try XCTUnwrap(LegacyStripSurface.resting(in: window, at: bar))
        func shown(_ point: CGPoint) throws -> [UInt8] {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.preferredRange = .standard
            let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let drawn = try XCTUnwrap(image.cgImage), data = try XCTUnwrap(drawn.dataProvider?.data)
            let bytes = try XCTUnwrap(CFDataGetBytePtr(data))
            let pixel = Int(point.y) * drawn.bytesPerRow + Int(point.x) * drawn.bitsPerPixel / 8
            return [bytes[pixel], bytes[pixel + 1], bytes[pixel + 2]]
        }
        surface.tintColor = UIColor(red: 0, green: 1, blue: 0, alpha: 1)
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(try shown(CGPoint(x: bar.midX, y: bar.minY + 4)), [0, 255, 0])
        XCTAssertEqual(try shown(CGPoint(x: bar.midX, y: bar.maxY - 4)), [0, 255, 0])
    }

    func testPreparedPlayerTurnsOnAccessibilityWhenTheSystemStartsReadingIt() async throws {
        final class Observations { var values: [Bool] = []; var mounts = 0 }
        struct Surface: View, @MainActor Equatable {
            let observations: Observations
            static func == (lhs: Self, rhs: Self) -> Bool { lhs.observations === rhs.observations }
            @Environment(\.accessibilityEnabled) private var enabled
            var body: some View {
                Color.clear.onAppear { observations.mounts += 1 }
                    .onChange(of: enabled, initial: true) { _, value in observations.values.append(value) }
            }
        }
        struct Harness: View {
            let enabled: Bool
            let motion: PlayerOverlayMotion
            let observations: Observations
            var body: some View {
                PlayerRenderHost(content: Surface(observations: observations), motion: motion, capsule: .zero, containerSize: .zero)
                    .environment(\.accessibilityEnabled, enabled)
            }
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let motion = PlayerOverlayMotion(), observations = Observations()
        let host = UIHostingController(rootView: Harness(enabled: false, motion: motion, observations: observations))
        window.rootViewController = host
        window.isHidden = false
        defer { motion.stop(); window.isHidden = true; window.rootViewController = nil }
        motion.setProgress(1)
        for _ in 0..<50 where observations.mounts == 0 {
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(observations.mounts, 1)
        // The page is prepared before accessibility is on; the value captured then must not stick.
        host.rootView = Harness(enabled: true, motion: motion, observations: observations)
        for _ in 0..<50 where observations.values.last != true {
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(observations.values.last, true)
        XCTAssertEqual(observations.mounts, 1)
    }

    /// The first frame of the spring that opens or closes the player must not rewrite the environment of the whole
    /// page, with or without an assistive client reading it.
    func testOpeningAndClosingLeaveThePlayerEnvironmentAloneUntilTheyLand() async throws {
        final class Observations { var values: [Bool] = [] }
        struct Surface: View, @MainActor Equatable {
            let observations: Observations
            static func == (lhs: Self, rhs: Self) -> Bool { lhs.observations === rhs.observations }
            @Environment(\.accessibilityEnabled) private var enabled
            var body: some View {
                Color.clear.onChange(of: enabled, initial: true) { _, value in observations.values.append(value) }
            }
        }
        struct Stage { var isShowing = false, isInteractive = false, covers = false, exposes = false }
        struct Harness: View {
            let stage: Stage
            let assistive: Bool
            let motion: PlayerOverlayMotion
            let observations: Observations
            var body: some View {
                PlayerRenderHost(
                    content: Surface(observations: observations), motion: motion, capsule: .zero, containerSize: .zero,
                    isShowing: stage.isShowing, isInteractive: stage.isInteractive,
                    coversUnderlyingContent: stage.covers, exposesControls: stage.exposes
                )
                .environment(\.accessibilityEnabled, assistive)
            }
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for assistive in [true, false] {
            let window = UIWindow(windowScene: scene)
            let motion = PlayerOverlayMotion(), observations = Observations()
            let host = UIHostingController(rootView: Harness(
                stage: Stage(), assistive: assistive, motion: motion, observations: observations
            ))
            window.rootViewController = host
            window.isHidden = false
            defer { motion.stop(); window.isHidden = true; window.rootViewController = nil }
            motion.setProgress(1)
            func show(_ stage: Stage) async throws -> [Bool] {
                host.rootView = Harness(stage: stage, assistive: assistive, motion: motion, observations: observations)
                for _ in 0..<6 {
                    host.view.layoutIfNeeded()
                    try await Task.sleep(for: .milliseconds(20))
                }
                return observations.values
            }
            for _ in 0..<50 where observations.values.isEmpty {
                host.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            _ = try await show(Stage())
            #if DEBUG
            let rewrites = DebugLyricRowBuildCounter.hostRoots
            #endif
            let opening = try await show(Stage(isShowing: true, isInteractive: true))
            XCTAssertEqual(opening, [false], "assistive=\(assistive)")
            let settled = try await show(Stage(isShowing: true, isInteractive: true, covers: true, exposes: true))
            let closing = try await show(Stage(isShowing: true, exposes: true))
            XCTAssertEqual(closing, settled, "assistive=\(assistive)")
            let landed = try await show(Stage(exposes: true))
            XCTAssertEqual(landed, settled, "assistive=\(assistive)")
            let asleep = try await show(Stage())
            if assistive {
                XCTAssertEqual(settled, [false, true])
                XCTAssertEqual(asleep, [false, true, false])
            } else if !settled.contains(true) {
                // The simulator may keep accessibility on for the whole process; only a quiet one can prove this part.
                #if DEBUG
                XCTAssertEqual(DebugLyricRowBuildCounter.hostRoots, rewrites, "Nobody is reading the elements")
                #endif
            }
        }
    }

    /// Pulling the player down by hand is a transition too: a wait that runs out its hold stays back while the finger moves.
    func testBoundedWaitsStayBackWhileThePlayerIsBeingPulled() async throws {
        let motion = PlayerOverlayMotion()
        motion.containerSize = CGSize(width: 393, height: 852)
        motion.capsule = CGRect(x: 16, y: 748, width: 361, height: 56)
        motion.setProgress(1)
        defer { motion.stop() }
        motion.setOffset(CGSize(width: 0, height: 40))
        try await Task.sleep(for: .milliseconds(400))
        motion.setOffset(CGSize(width: 0, height: 90))
        let now = Date()
        XCTAssertFalse(LibraryPublishTimingPolicy.shouldStopWaiting(
            UserScrollActivityMonitor.shared.activity(now: now), heldFor: 1.6, maximumHold: 1.6, now: now
        ))
    }

    func testAssistiveClientsHearAboutThePlayerOnceItHasLanded() throws {
        @MainActor final class Announcements { var count = 0 }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let controller = PlayerRenderHostController(rootView: Color.clear)
        let announcements = Announcements()
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        func apply(isShowing: Bool, isInteractive: Bool, covers: Bool) {
            controller.applySurfaceState(isShowing: isShowing, prefersLightStatusBar: false,
                                         isInteractive: isInteractive, coversUnderlyingContent: covers)
        }
        apply(isShowing: false, isInteractive: false, covers: false)
        controller.announceAccessibilityUpdate = { announcements.count += 1 }

        apply(isShowing: true, isInteractive: false, covers: false)
        apply(isShowing: true, isInteractive: true, covers: false)
        XCTAssertFalse(controller.view.accessibilityElementsHidden)
        XCTAssertEqual(announcements.count, 0, "The opening spring is still running")
        apply(isShowing: true, isInteractive: true, covers: true)
        XCTAssertTrue(controller.view.accessibilityViewIsModal)
        XCTAssertEqual(announcements.count, 1)

        apply(isShowing: true, isInteractive: false, covers: false)
        XCTAssertTrue(controller.view.accessibilityElementsHidden)
        XCTAssertEqual(announcements.count, 1, "The closing spring is still running")
        apply(isShowing: false, isInteractive: false, covers: false)
        XCTAssertEqual(announcements.count, 2)
        apply(isShowing: false, isInteractive: false, covers: false)
        XCTAssertEqual(announcements.count, 2)
    }

    func testReplacingPlayerHostsCannotDelegateStatusBarBackToEachOther() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        let content = UIViewController()
        let outgoing = PlayerRenderHostController(rootView: Text("Outgoing"))
        let incoming = PlayerRenderHostController(rootView: Color.clear)
        for child: UIViewController in [content, outgoing, incoming] {
            root.addChild(child)
            root.view.addSubview(child.view)
            child.didMove(toParent: root)
        }
        for host: UIViewController in [outgoing, incoming] {
            XCTAssertTrue(host.childForStatusBarHidden === content)
            XCTAssertTrue(host.childForStatusBarStyle === content)
        }
        content.view.isHidden = true
        XCTAssertFalse(incoming.childForStatusBarHidden === outgoing)
        XCTAssertFalse(outgoing.childForStatusBarHidden === incoming)
        XCTAssertFalse(incoming.childForStatusBarStyle === outgoing)
        XCTAssertFalse(outgoing.childForStatusBarStyle === incoming)
    }

    func testMiniPlayerStripStaysOutOfTheStatusBarChain() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: ZStack(alignment: .bottom) {
            TabView { NavigationStack { Text("Library").navigationTitle("Library") } }
            LegacyMiniPlayerStrip(content: Text("Now Playing")).frame(height: 56).padding(.bottom, 49)
        }.ignoresSafeArea())
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        try await Task.sleep(for: .milliseconds(200))
        host.view.layoutIfNeeded()
        // The strip is on screen, yet the root still has the tab page as its only child: the system keeps asking
        // the pages below (and the player, once mounted) about the status bar.
        let bar = CGRect(x: 0, y: window.bounds.maxY - 49 - 56, width: window.bounds.width, height: 56)
        let strip = try XCTUnwrap(LegacyStripSurface.resting(in: window, at: window.convert(bar, to: nil)))
        XCTAssertTrue(PlayerUnderlyingLayoutProbe.isHierarchyShown(strip))
        XCTAssertEqual(host.children.count, 1)
        XCTAssertFalse(host.childForStatusBarStyle.map { String(describing: type(of: $0)).contains("Strip") } ?? false)
    }

    /// 唱片架往下拉是「下一首」:从它上面起手的上下拖动不带着整页收起,旁边照旧能收,左边沿侧滑也照旧。
    func testPullOnTheRecordRackLeavesThePlayerOpen() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        // Duo 内屏横握,右栏的唱片架。
        let page = UIView(frame: CGRect(x: 0, y: 0, width: 890, height: 626))
        let rack = UIView(frame: CGRect(x: 445, y: 80, width: 380, height: 510))
        window.addSubview(page)
        page.addSubview(rack)
        let drag = NowPlayingMinimizeDragActivity()
        drag.recordRacks.add(rack)
        func axis(from start: CGPoint, _ translations: [CGSize]) -> NowPlayingDismissGesturePolicy.Axis? {
            drag.startLocation = nil
            drag.axis = nil
            for translation in translations {
                _ = drag.update(start: start, translation: translation, width: 890, height: 626, isRTL: false,
                                isAwayFromPlayer: false, showsLyrics: false)
            }
            return drag.axis
        }
        let pull = [CGSize(width: 0, height: 14), CGSize(width: 2, height: 90), CGSize(width: 2, height: 240)]
        XCTAssertNil(axis(from: CGPoint(x: 640, y: 200), pull))
        XCTAssertNil(axis(from: CGPoint(x: 640, y: 100), pull))
        XCTAssertNil(axis(from: CGPoint(x: 640, y: 200), [CGSize(width: 0, height: -60), CGSize(width: 0, height: 120)]))
        XCTAssertEqual(axis(from: CGPoint(x: 220, y: 200), pull), .vertical)
        XCTAssertEqual(axis(from: CGPoint(x: 640, y: 60), pull), .vertical)
        // 播放页展开、收起是直接挪图层:挪开时认挪到的地方,回来以后认原处。
        page.layer.position.y += 300
        XCTAssertEqual(axis(from: CGPoint(x: 640, y: 200), pull), .vertical)
        page.layer.position.y -= 300
        XCTAssertNil(axis(from: CGPoint(x: 640, y: 200), pull))
        rack.removeFromSuperview()
        XCTAssertEqual(axis(from: CGPoint(x: 640, y: 200), pull), .vertical)
    }

    /// 真的唱片架:嵌在播放页里时往下拉归它(转轮没停在这一面、只有一首时照旧收起播放页);弹出来时停在最后一首
    /// 也不在滚动区最顶上,再往下拉不会被弹出页当成收起,只有一首时照旧能收。
    func testRecordRackKeepsVerticalDragsInThePlayerAndInASheet() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QueueRack-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let suite = "QueueRack-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let rackWasOn = UserDefaults.standard.object(forKey: QueueView.recordRackKey)
        UserDefaults.standard.set(true, forKey: QueueView.recordRackKey)
        defer { UserDefaults.standard.set(rackWasOn, forKey: QueueView.recordRackKey) }

        let library = closingAtTeardown(MusicLibrary(storageDirectory: directory.appendingPathComponent("library")))
        let sources = SourceManager(sourcesProvider: { [] })
        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.lockScreenLyricsEnabled = false
        let player = AudioPlayerService(
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )
        let songs = (1...3).map {
            Song(id: "rack-\($0)", title: "Track \($0)", artistName: "Artist", duration: 180, fileFormat: .flac, filePath: "", sourceID: "s")
        }
        player.queueEntries = songs.map { QueueEntry(song: $0) }
        player.currentIndex = 2
        player.currentSong = songs[2]

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        var window = UIWindow(windowScene: scene)
        func takeDown() {
            window.rootViewController?.presentedViewController?.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        defer { takeDown() }
        final class Root: UIViewController {
            var appeared = false
            override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); appeared = true }
        }
        func settles(_ condition: () -> Bool) async throws -> Bool {
            for _ in 0..<150 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
            return condition()
        }
        // 每次一个新窗口;弹出的队列和 App 里一样真的弹出来,不当窗口的根页面:底下那页露面以后才弹,弹完了才量。
        func show(isEmbedded: Bool, parks: Bool = false) async throws -> NowPlayingMinimizeDragActivity {
            takeDown()
            window = UIWindow(windowScene: scene)
            let drag = NowPlayingMinimizeDragActivity()
            let host = UIHostingController(
                rootView: QueueView(player: player, isEmbedded: isEmbedded)
                    .queueSheetPresentation()
                    .environment(\.queueParksAtCurrent, parks)
                    .environment(\.nowPlayingEdgeSwipeZone, NowPlayingEdgeSwipeZone(
                        containerWidth: window.bounds.width, isRightToLeft: false, minimizeDrag: drag
                    ))
                    .environment(library)
                    .environment(sources)
            )
            let page: UIViewController = isEmbedded ? host : Root()
            window.rootViewController = page
            window.isHidden = false
            window.layoutIfNeeded()
            guard let root = page as? Root else { return drag }
            let appeared = try await settles { root.appeared }
            root.present(host, animated: false)
            let opened = try await settles { !host.isBeingPresented && host.transitionCoordinator == nil && host.view.window != nil }
            XCTAssertTrue(appeared && opened, "page appeared \(appeared), sheet opened \(opened)")
            return drag
        }
        func rackOffset() -> CGFloat? {
            func scrollView(in view: UIView) -> UIScrollView? {
                if let scroll = view as? UIScrollView, scroll.contentSize.height > scroll.bounds.height + 1 { return scroll }
                return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
            }
            return scrollView(in: window).map { $0.contentOffset.y + $0.adjustedContentInset.top }
        }
        // 从正中往下拉,整页跟不跟着下来。
        func closes(_ drag: NowPlayingMinimizeDragActivity) -> Bool {
            drag.startLocation = nil
            return drag.update(
                start: CGPoint(x: window.bounds.midX, y: window.bounds.midY), translation: CGSize(width: 0, height: 60),
                width: window.bounds.width, height: window.bounds.height, isRTL: false,
                isAwayFromPlayer: false, showsLyrics: false
            ) == .vertical
        }

        let pane = try await show(isEmbedded: true)
        let claimed = try await settles { !closes(pane) && rackOffset().map { abs(Double($0)) < 1 } == true }
        XCTAssertTrue(claimed, "offset \(String(describing: rackOffset()))")
        let parked = try await show(isEmbedded: true, parks: true)
        let laidOut = try await settles { rackOffset() != nil }
        XCTAssertTrue(laidOut)
        XCTAssertTrue(closes(parked))
        _ = try await show(isEmbedded: false)
        let clear = try await settles { rackOffset().map { abs(Double($0) - QueueRecordRackLayout.sheetLead) < 1 } == true }
        XCTAssertTrue(clear, "offset \(String(describing: rackOffset()))")

        // 只剩一首:没有可翻的,播放页和弹出页都照旧往下拉收起;再加一首又归唱片架。
        player.currentIndex = 0
        player.currentSong = songs[0]
        player.queueEntries = [QueueEntry(song: songs[0])]
        let still = try await settles { rackOffset() == nil }
        XCTAssertTrue(still, "offset \(String(describing: rackOffset()))")
        player.queueEntries.append(QueueEntry(song: songs[1]))
        let padded = try await settles { rackOffset().map { Double($0) > QueueRecordRackLayout.sheetLead + 1 } == true }
        XCTAssertTrue(padded, "offset \(String(describing: rackOffset()))")
        player.queueEntries.removeLast()
        let single = try await show(isEmbedded: true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(closes(single))
        player.queueEntries.append(QueueEntry(song: songs[1]))
        let turns = try await settles { !closes(single) && rackOffset().map { $0 > 1 } == true }
        XCTAssertTrue(turns, "offset \(String(describing: rackOffset()))")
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
