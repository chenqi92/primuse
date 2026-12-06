import Foundation
import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

@MainActor
final class TrackSwitchAndTabStartupTests: XCTestCase {
    func testCompactTabBarHoldsAccessorySlotUntilPlaybackSessionRestores() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tab-startup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let sessionURL = directory.appendingPathComponent("playback-session.json")
        let cache = LaunchPersistedSessionCache()

        // No saved session -> stays hidden so < 4 tabs keep compact layout with no jump.
        XCTAssertFalse(cache.hasPersistedSession(at: sessionURL))
        let noSessionState = TabBarStartupPolicy.systemBottomAccessoryState(
            hasLivePlayback: false,
            restorePhase: .pending,
            hasPersistedSession: cache.hasPersistedSession(at: sessionURL),
            isSafeModeActive: false,
            isSuppressedByOverlay: false
        )
        XCTAssertEqual(noSessionState, .hidden)

        // With fewer than 4 tabs and a persisted session, frame 1 holds the slot.
        let compactTabs = AppTabConfiguration(hiddenMask: (1 << AppNavigationTab.settings.rawValue))
        XCTAssertTrue(TabBarStartupPolicy.isCompactTabLayout(visibleTabCount: compactTabs.visibleTabs.count))

        let persistedURL = directory.appendingPathComponent("saved-session.json")
        try Data("{}".utf8).write(to: persistedURL)
        XCTAssertTrue(cache.hasPersistedSession(at: persistedURL))

        let pendingState = TabBarStartupPolicy.systemBottomAccessoryState(
            hasLivePlayback: false,
            restorePhase: .pending,
            hasPersistedSession: true,
            isSafeModeActive: false,
            isSuppressedByOverlay: false
        )
        XCTAssertEqual(pendingState, .restoringPlaceholder)
        XCTAssertTrue(pendingState.isEnabled)
        XCTAssertFalse(pendingState.isInteractive)
        XCTAssertTrue(TabBarStartupPolicy.minimizesTabBarOnScroll(
            accessoryState: pendingState,
            pinsMiniPlayer: false,
            carPlayEditorActive: false
        ))

        // After restoration succeeds, accessory transitions to live without changing enabled/minimize flags.
        let restoredState = TabBarStartupPolicy.systemBottomAccessoryState(
            hasLivePlayback: true,
            restorePhase: .completed,
            hasPersistedSession: true,
            isSafeModeActive: false,
            isSuppressedByOverlay: false
        )
        XCTAssertEqual(restoredState, .live)
        XCTAssertEqual(restoredState.isEnabled, pendingState.isEnabled)
    }

    func testCarouselTopBarHideRulesAndManualTrackTraversalFallback() {
        #if os(iOS)
        let state = NowPlayingCarouselState()
        state.pagesDidChange([.panel(.sound), .player, .panel(.upNext), .panel(.lyrics)])
        XCTAssertEqual(NowPlayingCarouselTopBarPolicy.hiddenPresentation(for: state.settledPage), .fadedOnPlayer)

        state.settle(on: .panel(.lyrics), animated: false)
        XCTAssertEqual(
            NowPlayingCarouselTopBarPolicy.hiddenPresentation(for: state.settledPage),
            .tuckedToEdge(edge: .leading)
        )
        #endif

        // Non-directional jump falls back to smooth crossfade.
        let fallbackMode = TrackSwitchTransitionPolicy.artworkTransition(
            outgoingSongID: "song-a",
            incomingSongID: "song-z",
            allowsDirectionalSwap: true,
            allowsCrossfadeSwap: true,
            reduceMotion: false,
            directionalStyle: ArtworkSwapPolicy.style(
                newSongID: "song-z",
                predictedNextID: "song-b",
                predictedPreviousID: "song-y",
                manualIntent: nil,
                intentAge: nil
            )
        )
        XCTAssertEqual(fallbackMode, .crossfade)
    }
}

/// 迷你条横滑切歌时每一帧的工作量(REQ-247)。在测试宿主里挂一条真的迷你条(极简停靠条的那一种:封面、滚动标题、
/// 副标题、进度线),按拖动的节奏逐帧喂位移,数迷你条本身的 body 求值次数、量主线程 CPU。
/// `MiniPlayerSwipeProbe.readsFeedbackInContentBody` 打开时还原反馈放在迷你条自己状态里的做法(每帧整条重算),
/// 同一个构建里对照。模拟器上的毫秒数只能横向比,真实帧率要在真机上看。
@MainActor
final class MiniPlayerSwipeFrameCostTests: XCTestCase {
    private struct Pass {
        var bodies = 0
        var menuBodies = 0
        var cpuMilliseconds = 0.0
        var frames = 0
        var perFrameMicroseconds: Double { frames == 0 ? 0 : cpuMilliseconds * 1_000 / Double(frames) }
    }

    func testDragFramesMoveTheStripWithoutRebuildingItsContent() async throws {
        let suite = "MiniPlayerSwipeFrameCostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = MusicLibrary(storageDirectory: directory, searchIndexDefaults: defaults, startsPreparing: true)
        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.lockScreenLyricsEnabled = false
        let player = AudioPlayerService(playbackSettings: settings, activateAudioSession: { _ in })
        let songs = (0..<2).map { index in
            Song(id: "\(suite)-\(index)", title: "A title long enough to scroll across the strip \(index)",
                 artistName: "Night Window Orchestra \(index)", duration: 200, fileFormat: .flac,
                 filePath: "", sourceID: "mini-swipe-frame-fixture")
        }
        player.currentSong = songs[0]
        player.currentTime = 30
        let feedback = MiniPlayerSwipeFeedback()

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 120)
        let host = UIHostingController(rootView: AnyView(
            HStack(spacing: 4) {
                MiniPlayerSwipeContent(
                    onTap: {}, artworkSize: 48, artworkCornerRadius: 10, artworkTrailingSpacing: 12,
                    titleFont: .callout, showsSubtitle: true, contentHeight: 50, showsProgress: true,
                    swipeFeedback: feedback
                )
                MiniPlayerTransportControls(showsNextButton: true)
            }
            .padding(.horizontal, 16)
            .frame(width: 390, height: 120)
            .environment(player)
            .environment(library)
            .environment(AppServices.shared.sourceManager)
            .defaultAppStorage(defaults)
        ))
        window.rootViewController = host
        window.isHidden = false
        defer {
            MiniPlayerSwipeProbe.readsFeedbackInContentBody = false
            window.isHidden = true
            window.rootViewController = nil
        }
        try await Task.sleep(for: .milliseconds(600))

        func sample(_ x: Double) -> MiniPlayerSwipeSample {
            MiniPlayerSwipeSample(translationX: x, translationY: 0, velocityX: 0, velocityY: 0,
                                  startX: 200, containerWidth: 300, isRightToLeft: false)
        }
        func threadCPU() -> UInt64 { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }
        /// 一次来回的拖动:每帧挪 1 点(慢拖,位移一直在变,不顶到上限),帧间让出 8 毫秒给 SwiftUI 刷新。
        func drag(moves: Bool) async throws -> Pass {
            let bodies = MiniPlayerSwipeProbe.contentBodyEvaluations
            let menuBodies = MiniPlayerSwipeProbe.menuBodyEvaluations
            let start = threadCPU()
            var pass = Pass()
            let path = Array(stride(from: -13.0, through: -70, by: -1)) + Array(stride(from: -70.0, through: -13, by: 1))
            for x in path {
                if moves { feedback.track(sample(x), reduceMotion: false, allowsSwipe: { true }) }
                try await Task.sleep(for: .milliseconds(8))
                pass.frames += 1
            }
            if moves { _ = feedback.finish(sample(-13), reduceMotion: true, allowsSwipe: { true }) }
            try await Task.sleep(for: .milliseconds(50))
            pass.cpuMilliseconds = Double(threadCPU() &- start) / 1_000_000
            pass.bodies = MiniPlayerSwipeProbe.contentBodyEvaluations - bodies
            pass.menuBodies = MiniPlayerSwipeProbe.menuBodyEvaluations - menuBodies
            return pass
        }

        var idle = [Pass](), current = [Pass](), legacy = [Pass]()
        for _ in 0..<3 {
            idle.append(try await drag(moves: false))
            MiniPlayerSwipeProbe.readsFeedbackInContentBody = false
            try await Task.sleep(for: .milliseconds(50))
            current.append(try await drag(moves: true))
            MiniPlayerSwipeProbe.readsFeedbackInContentBody = true
            // 打开开关后让 body 求值一次,登记上对反馈的依赖。同一首歌再赋一次值不会通知(值相等),
            // 换成另一首再换回来。
            player.currentSong = songs[1]
            try await Task.sleep(for: .milliseconds(100))
            player.currentSong = songs[0]
            try await Task.sleep(for: .milliseconds(100))
            legacy.append(try await drag(moves: true))
            MiniPlayerSwipeProbe.readsFeedbackInContentBody = false
            player.currentSong = songs[1]
            try await Task.sleep(for: .milliseconds(100))
            player.currentSong = songs[0]
            try await Task.sleep(for: .milliseconds(100))
        }

        // 换歌那一下迷你条自己的份:标题、封面、副标题换成另一首。
        let songBodies = MiniPlayerSwipeProbe.contentBodyEvaluations
        let songMenuBodies = MiniPlayerSwipeProbe.menuBodyEvaluations
        let songStart = threadCPU()
        for index in 0..<20 {
            player.currentSong = songs[(index + 1) % 2]
            try await Task.sleep(for: .milliseconds(60))
        }
        let songChange = Pass(
            bodies: MiniPlayerSwipeProbe.contentBodyEvaluations - songBodies,
            menuBodies: MiniPlayerSwipeProbe.menuBodyEvaluations - songMenuBodies,
            cpuMilliseconds: Double(threadCPU() &- songStart) / 1_000_000, frames: 20
        )

        func describe(_ name: String, _ passes: [Pass]) -> String {
            let bodies = passes.map(\.bodies).map(String.init).joined(separator: "/")
            let menus = passes.map(\.menuBodies).map(String.init).joined(separator: "/")
            let cpu = passes.map { String(format: "%.1f", $0.perFrameMicroseconds) }.joined(separator: "/")
            return "\(name)[frames=\(passes.first?.frames ?? 0) bodies=\(bodies) menuBodies=\(menus) cpuPerFrameUs=\(cpu)]"
        }
        print("MINISWIPE-MEASURE " + [describe("idle", idle), describe("current", current), describe("legacy", legacy),
                                      describe("songChange", [songChange])].joined(separator: " "))

        for pass in current { XCTAssertEqual(pass.bodies, 0, "drag frames must not rebuild the mini player") }
        for pass in legacy { XCTAssertGreaterThan(pass.bodies, pass.frames / 2, "legacy emulation must rebuild each frame") }
        XCTAssertGreaterThan(songChange.bodies, 0)
    }
}
