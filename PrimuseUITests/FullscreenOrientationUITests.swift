import XCTest

@MainActor
final class FullscreenOrientationUITests: XCTestCase {
    func testMusicHoldSeeksInBothDirectionsWithoutChangingTracks() throws {
        let app = orientationApp()
        restoreHomeAfterTest(app)
        app.launchEnvironment.removeValue(forKey: "PRIMUSE_DEBUG_PLAYER_MODE")
        let arguments = orientationArguments(effect: "kineticLyrics", placesToggle: false)
        let slider = app.descendants(matching: .any).matching(NSPredicate(
            format: "label == %@ AND value CONTAINS %@", "Playback", " / "
        )).firstMatch
        func seconds() throws -> Int {
            let value = try XCTUnwrap(slider.value as? String)
            let elapsed = try XCTUnwrap(value.split(separator: " ").first)
            return try elapsed.split(separator: ":").reduce(0) { try $0 * 60 + XCTUnwrap(Int($1)) }
        }
        for accelerated in [false, true] {
            app.launchArguments = arguments + ["-playback.acceleratesMusicHoldSeek", accelerated ? "YES" : "NO"]
            app.launch()
            XCTAssertTrue(slider.waitForExistence(timeout: 20), app.debugDescription)
            let start = try seconds()
            app.buttons["Next track"].firstMatch.press(forDuration: 3)
            let forward = try seconds()
            XCTAssertEqual(forward - start, accelerated ? 15 : 8, accuracy: 3)
            app.buttons["Previous track"].firstMatch.press(forDuration: 3)
            XCTAssertEqual(try seconds(), start, accuracy: 3)
            XCTAssertTrue(app.staticTexts["Transition Evidence"].firstMatch.exists)
            app.terminate()
        }
    }

    func testPlayerCarouselHeaderFollowsSwipedPages() {
        let app = orientationApp()
        app.launchEnvironment.removeValue(forKey: "PRIMUSE_DEBUG_PLAYER_MODE")
        let arguments = orientationArguments(effect: "kineticLyrics", placesToggle: false) + [
            "-primuse.player.carousel.layout", quotedArgument("explore|lyrics"),
            "-primuse.player.carousel.swipeHintShown", "YES"
        ]
        addTeardownBlock { @MainActor in app.terminate() }
        let player = app.buttons["nowPlaying.more"].firstMatch
        let back = app.buttons["Back to Player"].firstMatch
        func swipe(left: Bool) {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: left ? 0.76 : 0.24, dy: 0.32))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: left ? 0.24 : 0.76, dy: 0.32))
            start.press(forDuration: 0.06, thenDragTo: end, withVelocity: 450, thenHoldForDuration: 0.06)
        }
        func checkPanel(_ name: String) {
            XCTAssertTrue(back.waitForExistence(timeout: 5))
            let title = app.buttons.matching(NSPredicate(format: "label == %@ AND isSelected == true", name)).firstMatch
            XCTAssertTrue(title.waitForExistence(timeout: 3))
            let expand = app.buttons["Full Screen"].firstMatch
            XCTAssertLessThan(title.frame.maxX, expand.frame.minX)
            XCTAssertEqual(title.frame.midY, expand.frame.midY, accuracy: 2)
        }
        app.launchArguments = arguments + ["-primuse.player.carousel.enabled", "YES"]
        app.launch()
        XCTAssertTrue(player.waitForExistence(timeout: 20))
        swipe(left: false)
        checkPanel("Explore")
        swipe(left: true)
        XCTAssertTrue(player.waitForExistence(timeout: 5))
        swipe(left: true)
        checkPanel("Lyrics")
        back.tap()
        XCTAssertTrue(player.waitForExistence(timeout: 5))
        app.terminate()

        app.launchArguments = arguments + ["-primuse.player.carousel.enabled", "NO"]
        app.launch()
        XCTAssertTrue(player.waitForExistence(timeout: 20))
        let originalFrame = player.frame
        swipe(left: true)
        XCTAssertFalse(back.exists)
        XCTAssertEqual(player.frame, originalFrame)
    }

    func testEveryNonNativeEffectCanRotateInBothDirections() {
        let app = orientationApp()
        restoreHomeAfterTest(app)
        for effect in ["coverGallery", "flowingLines", "radialPulse", "vinylDeck", "auroraVeil",
                       "spectrumHorizon", "particleBloom", "albumFlow", "chladniPlate",
                       "fireflySync", "flyBrain", "kineticLyrics", "watercolorStorybook",
                       "watercolorTheater"] {
            app.launchArguments = orientationArguments(effect: effect)
            app.launch()
            XCTAssertTrue(app.buttons["Exit full-screen effect"].waitForExistence(timeout: 20), effect)
            rotate(app, toLandscape: true)
            XCTAssertTrue(app.buttons["Exit full-screen effect"].exists, effect)
            rotate(app, toLandscape: false)
            XCTAssertTrue(app.buttons["Exit full-screen effect"].exists,
                          "Manually opened effects must remain selected after rotating: \(effect)")
            if ["coverGallery", "vinylDeck", "kineticLyrics", "watercolorStorybook"].contains(effect) {
                let attachment = XCTAttachment(screenshot: app.screenshot())
                attachment.name = "\(effect)-returned-to-portrait"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            app.terminate()
        }
    }

    func testLandscapeTriggeredEffectReturnsToThePortraitPlayer() {
        let app = orientationApp()
        restoreHomeAfterTest(app)
        app.launchEnvironment["PRIMUSE_DEBUG_PLAYER_MODE"] = "lyrics"
        app.launchArguments = orientationArguments(effect: "kineticLyrics", entersInLandscape: true)
        app.launch()
        rotate(app, toLandscape: true)
        XCTAssertTrue(app.buttons["Exit full-screen effect"].waitForExistence(timeout: 10))
        rotate(app, toLandscape: false)
        XCTAssertTrue(app.buttons["Exit full-screen effect"].waitForNonExistence(timeout: 5))
    }

    func testWordTimedLyricsRemainInteractiveAcrossSceneChanges() {
        let app = orientationApp()
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        restoreHomeAfterTest(app)
        app.launchArguments = orientationArguments(effect: "kineticLyrics", placesToggle: false)
        app.launchEnvironment["PRIMUSE_DEBUG_PLAYER_MODE"] = "lyrics"
        app.launchEnvironment["PRIMUSE_EVIDENCE_PLAYING"] = "1"
        app.launchEnvironment["PRIMUSE_EVIDENCE_WORD_LYRICS"] = "1"
        func lyricsButton(_ label: String) -> XCUIElement {
            // 歌词页的整行标题也叫「Hide lyrics」。选工具栏按钮，避开系统顶部滚回首行的手势区。
            let matches = app.buttons.matching(identifier: label)
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                matches.allElementsBoundByIndex.contains { $0.isHittable }
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed, label)
            return matches.allElementsBoundByIndex.filter(\.isHittable).min { $0.frame.width < $1.frame.width }
                ?? matches.firstMatch
        }
        for count in [17, 47] {
            app.launchEnvironment["PRIMUSE_EVIDENCE_LYRIC_LINES"] = String(count)
            app.launch()
            XCTAssertTrue(app.buttons["Hide lyrics"].firstMatch.waitForExistence(timeout: 20))
            for cycle in 0..<4 {
                let visible = cycle.isMultiple(of: 2)
                settings.activate()
                let background = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    let state = app.state
                    return state == .runningBackground || state == .runningBackgroundSuspended
                }, object: nil)
                XCTAssertEqual(XCTWaiter.wait(for: [background], timeout: 5), .completed,
                               "lines=\(count) cycle=\(cycle) state=\(app.state.rawValue)")
                app.activate()
                lyricsButton(visible ? "Hide lyrics" : "Show lyrics").tap()
                _ = lyricsButton(visible ? "Show lyrics" : "Hide lyrics")
            }
            app.terminate()
        }
    }

    /// 横竖屏切换是「播放页按钮」里的一颗,默认哪儿都没摆:全屏效果页上没有,摆上才出现。
    func testFullscreenShowsTheOrientationToggleOnlyWhenPlaced() {
        let app = orientationApp()
        restoreHomeAfterTest(app)
        app.launchArguments = orientationArguments(effect: "vinylDeck", placesToggle: false)
        app.launch()
        XCTAssertTrue(app.buttons["Exit full-screen effect"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.buttons["player.orientation.toggle"].exists)
    }

    func testLegacyPlayerPullAndReopen() {
        exercisePlayerPullAndReopen(legacy: true)
    }

    func testGlassPlayerPullAndReopen() throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("Requires a glass mini player") }
        exercisePlayerPullAndReopen(legacy: false)
    }

    private func exercisePlayerPullAndReopen(legacy: Bool) {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        restoreHomeAfterTest(app)
        if legacy { app.launchEnvironment["PRIMUSE_DEBUG_LEGACY_CHROME"] = "1" }
        app.launchEnvironment["PRIMUSE_VISUAL_EVIDENCE"] = "nowPlayingTransition"
        app.launchEnvironment["PRIMUSE_EVIDENCE_MINI_PLAYER"] = "1"
        app.launchEnvironment["PRIMUSE_NO_NOTIFICATION_PROMPT"] = "1"
        app.launchEnvironment["PRIMUSE_OPEN_PAGE"] = "home"
        app.launchArguments = [
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-primuse.hasSeenOnboarding", "YES", "-primuse.iCloudSyncEnabled", "NO",
            "-primuse.launch.consecutiveAborts", "0", "-primuse.launch.safeModeLatched", "NO",
            "-primuse.launch.backgroundLaunchRepairDone", "NO",
            "-primuse.navigation.mode.v1", "standard", "-primuse.player.artworkStyle", "card",
            "-primuse.playback.autoplayOnLaunch", "NO", "-primuse.player.pinsMiniPlayer", "NO"
        ]
        app.launch()
        let mini = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '正在播放:'")).firstMatch
        // 开场期间辅助功能树已包含迷你条，等它能响应点击再记下初始位置。
        let readyToOpen = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            mini.exists && mini.isHittable
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [readyToOpen], timeout: 20), .completed)
        let frame = mini.frame
        let originalTap = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.midX, dy: frame.midY))
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.10))
        func pull(_ points: CGFloat, velocity: XCUIGestureVelocity, hold: TimeInterval) {
            start.press(forDuration: 0.08, thenDragTo: start.withOffset(CGVector(dx: 0, dy: points)),
                        withVelocity: velocity, thenHoldForDuration: hold)
        }
        // 播放页收起后仍会常驻，底栏恢复可点才能确认手势已经完成。
        func checkBar(covered: Bool) {
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let tappable = mini.exists && mini.isHittable
                if covered { return !tappable && app.buttons["nowPlaying.more"].firstMatch.exists }
                return tappable && abs(mini.frame.midY - frame.midY) <= 1
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 6), .completed)
        }
        func open() {
            originalTap.tap()
            checkBar(covered: true)
        }
        open()
        pull(64, velocity: .slow, hold: 0.3)
        checkBar(covered: true)

        let gestures: [(CGFloat, XCUIGestureVelocity, TimeInterval)] = [
            (180, .slow, 0.25), (140, .fast, 0), (app.frame.height * 0.85, .fast, 0.12)
        ]
        for (distance, velocity, hold) in gestures {
            pull(distance, velocity: velocity, hold: hold)
            checkBar(covered: false)
            open()
        }
        pull(200, velocity: .fast, hold: 0)
        checkBar(covered: false)

        if #available(iOS 26.1, *), !legacy {
            app.tabBars.buttons["设置"].tap()
            app.swipeUp()
            let collapsed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                mini.exists && mini.isHittable && mini.frame.midY > frame.midY + 20
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [collapsed], timeout: 6), .completed)
            let inline = mini.frame
            mini.tap()
            checkBar(covered: true)
            pull(200, velocity: .fast, hold: 0)
            let landed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                mini.exists && mini.isHittable && abs(mini.frame.midY - inline.midY) <= 1
                    && abs(mini.frame.midX - inline.midX) <= 1
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [landed], timeout: 6), .completed)
            app.swipeDown()
            app.tabBars.buttons["首页"].tap()
        }
    }

    func testDuoReopensLastPaneEvenWithoutLyricsOrQueueShortcuts() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] == "iPhone19,4",
                          "Requires an unfolded iPhone Duo")
        let app = orientationApp()
        restoreHomeAfterTest(app)
        app.launchEnvironment["PRIMUSE_DEBUG_PLAYER_MODE"] = "queue"
        XCUIDevice.shared.orientation = .landscapeRight
        let toggle = app.buttons["player.pane.toggle"].firstMatch
        for column in ["YES", "NO"] {
            app.launchArguments = [
                "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                "-primuse.hasSeenOnboarding", "YES", "-primuse.iCloudSyncEnabled", "NO",
                "-primuse.interface.orientation", "automatic",
                "-primuse.player.entersFullscreenInLandscape", "NO", "-playerBarToolColumn", column,
                "-primuse.player.controls.music.v1", quotedArgument(#"{"bar":["airPlay"]}"#)
            ]
            app.launch()
            XCTAssertTrue(toggle.waitForExistence(timeout: 20))
            for title in ["Up Next", "Lyrics"] {
                let tab = app.buttons[title].firstMatch
                XCTAssertTrue(tab.waitForExistence(timeout: 6))
                if !tab.isSelected { tab.tap() }
                XCTAssertTrue(tab.wait(for: \.isSelected, toEqual: true, timeout: 5))
                let anchor = toggle.frame
                toggle.tap()
                XCTAssertTrue(tab.waitForNonExistence(timeout: 6))
                XCTAssertTrue(toggle.wait(for: \.isHittable, toEqual: true, timeout: 6))
                if column == "YES" {
                    XCTAssertTrue(toggle.frame.contains(CGPoint(x: anchor.midX, y: anchor.midY)))
                }
                toggle.tap()
                XCTAssertTrue(tab.waitForExistence(timeout: 6))
                XCTAssertTrue(tab.isSelected)
            }
            app.terminate()
        }
    }

    private func orientationApp() -> XCUIApplication {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchEnvironment["PRIMUSE_VISUAL_EVIDENCE"] = "nowPlayingTransition"
        app.launchEnvironment["PRIMUSE_DEBUG_PLAYER_MODE"] = "fullscreen"
        app.launchEnvironment["PRIMUSE_DIAGNOSTIC_LOGGING"] = "off"
        app.launchEnvironment["PRIMUSE_NO_NOTIFICATION_PROMPT"] = "1"
        return app
    }

    /// `placesToggle`:把横竖屏切换摆到播放页歌名旁和全屏效果页右上角(默认哪儿都没摆)。
    private func orientationArguments(effect: String, entersInLandscape: Bool = false,
                                      placesToggle: Bool = true) -> [String] {
        ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
         "-primuse.hasSeenOnboarding", "YES", "-primuse.iCloudSyncEnabled", "NO",
         "-primuse.launch.consecutiveAborts", "0", "-primuse.launch.safeModeLatched", "NO",
         "-primuse.interface.orientation", "automatic", "-primuse.fullscreenPlayerEffect", effect,
         "-primuse.player.followsDeviceOrientation", "NO",
         "-primuse.player.controls.music.v1",
         placesToggle ? quotedArgument(#"{"slots":{"header":"orientation"}}"#) : "{}",
         "-primuse.player.controls.music.fullscreenEffect.v1",
         placesToggle ? quotedArgument(#"{"slots":{"topTrailing":"orientation"}}"#) : "{}",
         "-primuse.player.entersFullscreenInLandscape", entersInLandscape ? "YES" : "NO"]
    }

    /// 启动参数按旧式属性表解析:JSON 外面包一层引号才会当成字符串读进去,不被当成字典。
    private func quotedArgument(_ json: String) -> String {
        "\"" + json.replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private func rotate(_ app: XCUIApplication, toLandscape: Bool) {
        let button = app.buttons["player.orientation.toggle"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        XCTAssertTrue(button.isHittable)
        XCTAssertEqual(button.label, toLandscape ? "Show in Landscape" : "Show in Portrait")
        button.tap()
        let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let frame = app.windows.firstMatch.frame
            return (frame.width > frame.height) == toLandscape && button.exists
                && button.label == (toLandscape ? "Show in Portrait" : "Show in Landscape")
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 8), .completed)
        XCTAssertTrue(button.isHittable)
    }

    private func restoreHomeAfterTest(_ app: XCUIApplication) {
        addTeardownBlock { @MainActor in
            app.terminate()
            app.launchEnvironment = [:]
            app.launchArguments = []
            XCUIDevice.shared.orientation = .portrait
            app.launch()
            let home = app.tabBars.buttons.matching(NSPredicate(format: "label IN %@", ["首页", "Home"])).firstMatch
            if home.waitForExistence(timeout: 10), !home.isSelected { home.tap() }
            XCTAssertTrue(app.buttons["home.spaceFilter.music"].waitForExistence(timeout: 30))
        }
    }
}
