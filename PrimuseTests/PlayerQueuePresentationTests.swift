import PrimuseKit
import XCTest
#if os(iOS)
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
        artwork.updatePose(rect: cover, cornerRadius: 12, shadow: .init(), renderSize: 512,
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

        // Halfway: the cover sits halfway between the thumbnail and its slot on screen, while the card has risen halfway.
        motion.setProgress(0.5)
        XCTAssertTrue(artwork.isInOverlayFlight)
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
    #endif
}
