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

    func testLyricsMenuPlacesAudioEffectsBeforeShortcutsAndOpensItsPanel() throws {
        let app = orientationApp()
        restoreHomeAfterTest(app)
        app.launchEnvironment["PRIMUSE_DEBUG_PLAYER_MODE"] = "lyrics"
        var arguments = orientationArguments(effect: "kineticLyrics", placesToggle: false)
        let key = try XCTUnwrap(arguments.firstIndex(of: "-primuse.player.controls.music.v1"))
        arguments[key + 1] = quotedArgument(#"{"menuGroupOrder":["playback","modes","song","go"],"menuItemOrder":{"playback":["audioEffects","equalizer","miniPlayerLyrics","musicHaptics"]}}"#)
        app.launchArguments = arguments + [
            "-primuse.player.controls.music.lyrics.v1", quotedArgument("{}"),
            "-primuse_playback_settings_v1", quotedArgument("{}"),
        ]
        app.launch()
        let more = app.buttons["nowPlaying.more"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 20))
        more.tap()
        let effects = app.buttons["Audio Effects"].firstMatch
        let eq = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Equalizer")).firstMatch
        let mini = app.buttons.matching(identifier: "Mini Lyrics")
        XCTAssertTrue(effects.waitForExistence(timeout: 5))
        XCTAssertTrue(eq.exists)
        XCTAssertEqual(mini.count, 1)
        XCTAssertLessThan(effects.frame.midY, eq.frame.midY)
        XCTAssertLessThan(eq.frame.midY, mini.firstMatch.frame.midY)
        effects.tap()
        XCTAssertTrue(app.navigationBars["Audio Effects"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["effects.reverbPreset.0"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.switches["Compressor"].exists)
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(more.waitForExistence(timeout: 5))
    }

    func testMusicMenuMixingToggleWorksWithAudioEffectsHidden() throws {
        let app = orientationApp()
        restoreHomeAfterTest(app)
        app.launchEnvironment["PRIMUSE_DEBUG_PLAYER_MODE"] = "lyrics"
        var arguments = orientationArguments(effect: "kineticLyrics", placesToggle: false)
        let key = try XCTUnwrap(arguments.firstIndex(of: "-primuse.player.controls.music.v1"))
        arguments[key + 1] = quotedArgument(#"{"hiddenMenu":["audioEffects"],"menuGroupOrder":["playback","modes","song","go"],"menuItemOrder":{"playback":["mixWithOthers","audioEffects","miniPlayerLyrics"]}}"#)
        app.launchArguments = arguments + ["-primuse.player.controls.music.lyrics.v1", quotedArgument("{}")]
        app.launch()

        let more = app.buttons["nowPlaying.more"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 20))
        more.tap()
        let items = app.buttons.matching(identifier: "Play Alongside Other Apps")
        let toggle = items.firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(items.count, 1)
        XCTAssertFalse(app.buttons["Audio Effects"].exists)
        let initial = toggle.isSelected
        toggle.tap()
        let changed = toggle.wait(for: \.isSelected, toEqual: !initial, timeout: 5)
        if !toggle.exists { more.tap() }
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.tap()
        XCTAssertTrue(toggle.wait(for: \.isSelected, toEqual: initial, timeout: 5))
        XCTAssertTrue(changed)
    }

    func testLyricsMoreMenuKeepsScrolledLibraryActionReachable() throws {
        let app = orientationApp()
        restoreHomeAfterTest(app)
        app.launchEnvironment["PRIMUSE_EVIDENCE_MINI_PLAYER"] = "1"
        app.launchEnvironment["PRIMUSE_DEBUG_PLAYER_MODE"] = "lyrics"
        app.launchEnvironment["PRIMUSE_EVIDENCE_LYRIC_LINES"] = "60"
        app.launchEnvironment["PRIMUSE_EVIDENCE_PLAYING"] = "1"
        var arguments = orientationArguments(effect: "kineticLyrics", placesToggle: false)
        let key = try XCTUnwrap(arguments.firstIndex(of: "-primuse.player.controls.music.v1"))
        arguments[key + 1] = quotedArgument(#"{"menuGroupOrder":["playback","modes","song","go"]}"#)
        app.launchArguments = arguments + [
            "-primuse.player.controls.music.lyrics.v1", quotedArgument("{}"),
            "-primuse.navigation.mode.v1", "standard", "-primuse.playback.autoplayOnLaunch", "NO",
            "-primuse.launch.backgroundLaunchRepairDone", "NO"
        ]
        app.launch()
        try XCTSkipUnless(app.frame.width < 500, "Requires the compact portrait lyrics header")
        let mini = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Now Playing: Transition Evidence")).firstMatch
        XCTAssertTrue(mini.wait(for: \.isHittable, toEqual: true, timeout: 25))
        mini.tap()
        guard let more = app.buttons.matching(identifier: "nowPlaying.more").soleHittableButton(timeout: 10) else { return }
        more.tap()

        let top = app.buttons["Mini Lyrics"].firstMatch
        let reveal = app.buttons["Show in Library"].firstMatch
        XCTAssertTrue(top.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertFalse(reveal.exists && reveal.isHittable)
        // 以首屏菜单行为基准固定手指落点，避免跟着已滚出的行拖到下层歌词。
        let end = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: top.frame.midX, dy: top.frame.midY))
        let start = end.withOffset(CGVector(dx: 0, dy: app.frame.height * 0.32))
        for _ in 0..<8 {
            if reveal.exists && reveal.isHittable { break }
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: 550, thenHoldForDuration: 0.1)
        }
        XCTAssertTrue(reveal.exists && reveal.isHittable)
        let reset = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (top.exists && top.isHittable) || !reveal.exists || !reveal.isHittable
        }, object: nil)
        reset.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [reset], timeout: 5), .completed)
        reveal.tap()
        XCTAssertTrue(more.waitForNonExistence(timeout: 5))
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
            guard let expand = app.buttons.matching(NSPredicate(format: "label == %@", "Full Screen"))
                .soleHittableButton(timeout: 3) else { return }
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

    func testImmersiveTopButtonsOpenEffectsAndExit() {
        let app = orientationApp()
        restoreHomeAfterTest(app)
        app.launchEnvironment["PRIMUSE_EVIDENCE_LYRIC_LINES"] = "40"
        for effect in ["vinylDeck", "coverGallery"] {
            let gallery = effect == "coverGallery"
            app.launchEnvironment["PRIMUSE_DEBUG_FPS_HUD"] = gallery ? "0" : "1"
            app.launchEnvironment["PRIMUSE_EVIDENCE_PLAYING"] = gallery ? "1" : "0"
            app.launchArguments = orientationArguments(effect: effect, placesToggle: false)
            app.launch()
            let hud = app.descendants(matching: .any)["diagnostics.frameRateHUD"].firstMatch
            let center = CGVector(dx: 0.5, dy: 0.5)
            let exit = app.buttons["Exit full-screen effect"].firstMatch
            XCTAssertTrue(exit.wait(for: \.isHittable, toEqual: true, timeout: 20), effect)
            if gallery {
                XCTAssertTrue(exit.waitForNonExistence(timeout: 10))
                app.coordinate(withNormalizedOffset: center).tap()
                XCTAssertTrue(exit.wait(for: \.isHittable, toEqual: true, timeout: 3))
            } else {
                let disc = app.buttons["Disc Settings"].firstMatch
                let start = hud.frame
                hud.press(forDuration: 0.2, thenDragTo: disc)
                XCTAssertLessThan(hud.frame.minY, start.minY)
                XCTAssertGreaterThan(hud.frame.minY, disc.frame.maxY)
                disc.tap()
                XCTAssertTrue(app.buttons["Vinyl"].firstMatch.waitForExistence(timeout: 4))
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.75)).tap()
                XCTAssertTrue(app.buttons["Vinyl"].firstMatch.waitForNonExistence(timeout: 4))
                app.buttons["Queue"].firstMatch.tap()
                XCTAssertTrue(app.navigationBars["Queue"].firstMatch.waitForExistence(timeout: 5))
                app.buttons["Close"].firstMatch.tap()
                XCTAssertTrue(app.navigationBars["Queue"].firstMatch.waitForNonExistence(timeout: 5))
                let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.72, dy: 0.90))
                hud.coordinate(withNormalizedOffset: center).press(forDuration: 0.2, thenDragTo: bottom)
            }
            let preferredFrame = gallery ? CGRect.zero : hud.frame
            app.buttons["Full-screen effects"].firstMatch.tap()
            let drawer = app.buttons["immersive.screenIdleMenu"].firstMatch
            XCTAssertTrue(drawer.waitForExistence(timeout: 5), effect)
            let close = app.buttons["Close"].firstMatch.frame
            if !gallery {
                XCTAssertGreaterThan(preferredFrame.maxY, close.minY)
                XCTAssertLessThan(hud.frame.maxY, close.minY)
                if app.buttons["player.orientation.toggle"].firstMatch.exists {
                    rotate(app, toLandscape: true)
                    XCTAssertLessThan(hud.frame.maxX, drawer.frame.minX)
                    rotate(app, toLandscape: false)
                }
            }
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: close.midX, dy: close.midY)).tap()
            XCTAssertTrue(drawer.waitForNonExistence(timeout: 5), effect)
            if !gallery { XCTAssertTrue(hud.wait(for: \.frame, toEqual: preferredFrame, timeout: 5)) }
            exit.tap()
            XCTAssertTrue(exit.waitForNonExistence(timeout: 5), effect)
            XCTAssertTrue(app.buttons["nowPlaying.more"].firstMatch.waitForExistence(timeout: 5), effect)
            app.terminate()
        }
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
        app.launchEnvironment["PRIMUSE_DIAGNOSTIC_LOGGING"] = "off"
        app.launchArguments = [
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-primuse.hasSeenOnboarding", "YES", "-primuse.iCloudSyncEnabled", "NO",
            "-primuse.launch.consecutiveAborts", "0", "-primuse.launch.safeModeLatched", "NO",
            "-primuse.launch.backgroundLaunchRepairDone", "NO",
            "-primuse.navigation.mode.v1", "standard", "-primuse.player.artworkStyle", "card",
            "-primuse.playback.autoplayOnLaunch", "NO", "-primuse.player.pinsMiniPlayer", "NO",
            // 本机存过的按钮摆法、转轮、精简歌词与横竖屏设置会换掉播放页顶部，固定成默认。
            "-primuse.player.controls.music.v1", quotedArgument("{}"),
            "-primuse.player.controls.music.lyrics.v1", quotedArgument("{}"),
            "-primuse.player.carousel.enabled", "NO", "-primuse.interface.orientation", "automatic",
            "-primuse.player.followsDeviceOrientation", "NO", "-primuse.player.entersFullscreenInLandscape", "NO"
        ]
        app.launch()
        dismissStoredSourceAuthenticationAlerts(in: app)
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
                // 常驻的歌词面也有同名按钮，第一个可能是屏外那份。
                if covered {
                    return !tappable && app.buttons.matching(identifier: "nowPlaying.more")
                        .allElementsBoundByIndex.contains { $0.exists && $0.isHittable }
                }
                return tappable && abs(mini.frame.midY - frame.midY) <= 1
            }, object: nil)
            let result = XCTWaiter.wait(for: [ready], timeout: 6)
            guard result != .completed else { return }
            add(XCTAttachment(string: app.debugDescription))
            // 分清是迷你条没让开、播放页没交出辅助功能元素，还是只有「更多」这一颗不对。
            let mores = app.buttons.matching(identifier: "nowPlaying.more").allElementsBoundByIndex
                .filter(\.exists).map { "\($0.frame) hittable=\($0.isHittable)" }.joined(separator: "; ")
            let bar = mini.exists ? "\(mini.frame) hittable=\(mini.isHittable)" : "missing"
            XCTFail("covered=\(covered) expected=\(frame) mini=\(bar) more=[\(mores)]")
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
            // 设置列表较长时，一次下滑可能还没让系统展开底栏。
            let home = app.tabBars.buttons["首页"].firstMatch
            for _ in 0..<4 {
                app.swipeDown()
                if home.waitForExistence(timeout: 1), home.isHittable { break }
            }
            XCTAssertTrue(home.exists && home.isHittable, app.tabBars.debugDescription)
            home.tap()
            XCTAssertTrue(home.wait(for: \.isSelected, toEqual: true, timeout: 5))
        }
    }

    private func duoLyricsApp() throws -> XCUIApplication {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] == "iPhone19,4",
                          "Requires an unfolded iPhone Duo")
        let app = orientationApp()
        restoreHomeAfterTest(app)
        app.launchEnvironment.removeValue(forKey: "PRIMUSE_DEBUG_PLAYER_MODE")
        app.launchEnvironment["PRIMUSE_EVIDENCE_LYRIC_LINES"] = "40"
        app.launchArguments = orientationArguments(effect: "kineticLyrics", placesToggle: false) + [
            "-primuse.player.controls.music.lyrics.v1", quotedArgument(#"{"minimal":true}"#),
            "-primuse.player.carousel.enabled", "NO", "-primuse.player.carousel.swipeHintShown", "YES",
            "-playerTapArtworkOpensLyrics", "YES"
        ]
        return app
    }

    private func checkCollapsedLyrics(_ app: XCUIApplication) {
        XCTAssertTrue(app.buttons["player.pane.toggle"].firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertTrue(app.buttons["Hide lyrics"].firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertTrue(app.buttons["nowPlaying.lyrics.display"].firstMatch.waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons["Next track"].firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Up Next"].firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Play"].firstMatch.isHittable)
        // 模拟逐字时每个词单独暴露给辅助功能，逐行时则是整句。
        let sampleWord = NSPredicate(format: "label CONTAINS %@", "lantern")
        let lyrics = app.scrollViews.containing(sampleWord).firstMatch
        XCTAssertTrue(lyrics.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(lyrics.descendants(matching: .any).matching(sampleWord).count, 1)
        // Duo 横握时 application 的边界可能仍是竖屏，控件坐标以实际窗口为准。
        let canvas = app.windows.firstMatch.frame
        XCTAssertGreaterThan(canvas.width, canvas.height)
        XCTAssertGreaterThan(lyrics.frame.height, canvas.height * 0.65)
        XCTAssertGreaterThan(lyrics.frame.midX, canvas.midX)
        XCTAssertLessThan(lyrics.frame.width, canvas.width * 0.65)
    }

    func testDuoCollapsedMinimalLyricsReplaceTransportAndReopenPane() throws {
        let app = try duoLyricsApp()
        let arguments = app.launchArguments
        XCUIDevice.shared.orientation = .landscapeRight
        let toggle = app.buttons["player.pane.toggle"].firstMatch
        let show = app.buttons["Show lyrics"].firstMatch
        let next = app.buttons["Next track"].firstMatch
        let queueTab = app.buttons["Up Next"].firstMatch
        let lyricsTab = app.buttons["Lyrics"].firstMatch
        for column in [true, false] {
            app.launchArguments = arguments + [
                "-primuse.player.duo.musicStyle", column ? "cinema" : "standard",
                "-primuse.player.artworkStyle", column ? "fullBleed" : "card",
                "-playerBarToolColumn", column ? "YES" : "NO"
            ]
            app.launch()
            try XCTSkipUnless(min(app.frame.width, app.frame.height) > 500, "Unfold the Duo")
            XCTAssertTrue(toggle.wait(for: \.isHittable, toEqual: true, timeout: 20))
            let wasOpen = queueTab.exists
            if wasOpen {
                toggle.tap()
                XCTAssertTrue(queueTab.waitForNonExistence(timeout: 6))
            }
            XCTAssertTrue(show.wait(for: \.isHittable, toEqual: true, timeout: 8))
            XCTAssertTrue(next.exists)
            show.tap()
            checkCollapsedLyrics(app)
            toggle.tap()
            XCTAssertTrue(lyricsTab.wait(for: \.isHittable, toEqual: true, timeout: 6))
            if !lyricsTab.isSelected { lyricsTab.tap() }
            XCTAssertTrue(lyricsTab.wait(for: \.isSelected, toEqual: true, timeout: 6))
            XCTAssertTrue(next.waitForExistence(timeout: 6))
            toggle.tap()
            checkCollapsedLyrics(app)
            app.buttons["Hide lyrics"].firstMatch.tap()
            XCTAssertTrue(next.waitForExistence(timeout: 6))
            XCTAssertTrue(show.wait(for: \.isHittable, toEqual: true, timeout: 6))
            let artwork = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.47))
            artwork.tap()
            checkCollapsedLyrics(app)
            artwork.tap()
            XCTAssertTrue(next.waitForExistence(timeout: 6))
            XCTAssertTrue(app.buttons["nowPlaying.lyrics.display"].firstMatch.waitForNonExistence(timeout: 5))
            if wasOpen {
                toggle.tap()
                XCTAssertTrue(queueTab.wait(for: \.isHittable, toEqual: true, timeout: 6))
                queueTab.tap()
                XCTAssertTrue(queueTab.wait(for: \.isSelected, toEqual: true, timeout: 6))
            }
            app.terminate()
        }
    }

    func testDuoMinimalLyricsTransferOnRotationAndStayClosedAfterReturningToCover() throws {
        let app = try duoLyricsApp()
        app.launchArguments += ["-playerBarToolColumn", "YES", "-playerSecondaryPaneHidden", "YES"]
        app.launch()
        try XCTSkipUnless(min(app.frame.width, app.frame.height) > 500, "Unfold the Duo")
        func waitForCanvas(landscape: Bool) {
            // Duo 的设备方向通知可能先于窗口，也可能只有模拟器窗口的旋转操作改变内屏尺寸。
            XCTContext.runActivity(named: landscape ? "Duo landscape" : "Duo portrait") { _ in
                let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    let size = app.windows.firstMatch.frame.size
                    return min(size.width, size.height) > 500 && (size.width > size.height) == landscape
                }, object: nil)
                XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 12), .completed)
            }
        }
        waitForCanvas(landscape: false)
        let show = app.buttons["Show lyrics"].firstMatch
        // 竖屏工具键继承整页的标识；离屏预热的另一面也可能在辅助功能树里。
        let display = app.buttons.matching(NSPredicate(format: "label == %@", "Lyrics Settings")).firstMatch
        let toggle = app.buttons["player.pane.toggle"].firstMatch
        XCTAssertTrue(show.wait(for: \.isHittable, toEqual: true, timeout: 20))
        show.tap()
        XCTAssertTrue(display.wait(for: \.isHittable, toEqual: true, timeout: 8))
        for exitLyrics in [false, true] {
            XCUIDevice.shared.orientation = .landscapeRight
            waitForCanvas(landscape: true)
            checkCollapsedLyrics(app)
            if exitLyrics {
                app.buttons["Hide lyrics"].firstMatch.tap()
                XCTAssertTrue(show.wait(for: \.isHittable, toEqual: true, timeout: 8))
            }
            XCUIDevice.shared.orientation = .portrait
            waitForCanvas(landscape: false)
            XCTAssertTrue(toggle.waitForNonExistence(timeout: 8))
            XCTAssertTrue((exitLyrics ? show : display).wait(for: \.isHittable, toEqual: true, timeout: 8))
            let inactive = exitLyrics ? display : show
            XCTAssertFalse(inactive.exists && inactive.isHittable)
        }
    }

    func testDuoClosesAndReopensPopulatedQueueFromBothSidebarButtons() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] == "iPhone19,4",
                          "Requires an unfolded iPhone Duo")
        let app = orientationApp()
        addTeardownBlock { @MainActor in
            app.terminate()
            XCUIDevice.shared.orientation = .portrait
            XCUIDevice.shared.press(.home)
        }
        app.launchEnvironment["PRIMUSE_EVIDENCE_ALBUM_TRACK"] = "0"
        app.launchEnvironment["PRIMUSE_EVIDENCE_LONG_QUEUE"] = "1"
        XCUIDevice.shared.orientation = .landscapeRight
        app.launchEnvironment["PRIMUSE_OPEN_PAGE"] = "home"
        app.launchEnvironment["PRIMUSE_EVIDENCE_MINI_PLAYER"] = "1"
        app.launchEnvironment["PRIMUSE_DEBUG_PLAYER_MODE"] = "collapsed"
        app.launchArguments = [
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-primuse.hasSeenOnboarding", "YES", "-primuse.iCloudSyncEnabled", "NO",
            "-primuse.launch.consecutiveAborts", "0", "-primuse.launch.safeModeLatched", "NO",
            "-primuse.interface.orientation", "automatic", "-primuse.player.entersFullscreenInLandscape", "NO",
            "-primuse.navigation.mode.v1", "standard", "-primuse.playback.autoplayOnLaunch", "NO",
            "-primuse.player.artworkStyle", "fullBleed", "-playerBarToolColumn", "YES",
            "-playerQueueRecordRack", "NO"
        ]
        app.launch()
        try XCTSkipUnless(min(app.frame.width, app.frame.height) > 500, "Unfold the Duo to test its landscape split view")
        let mini = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '正在播放:'")).firstMatch
        let launchAlert = app.alerts["上次启动没有完成"]
        if launchAlert.waitForExistence(timeout: 3) { launchAlert.buttons["关闭"].tap() }
        let queue = app.buttons["播放队列"].firstMatch
        let toggle = app.buttons["player.pane.toggle"].firstMatch
        let row = app.buttons["2, Track 2, Fixture"].firstMatch
        func openPlayer() {
            XCTAssertTrue(mini.wait(for: \.isHittable, toEqual: true, timeout: 30))
            mini.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).tap()
            XCTAssertTrue(queue.wait(for: \.isHittable, toEqual: true, timeout: 10))
        }
        openPlayer()
        XCTAssertFalse(queue.isSelected)
        queue.tap()
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        // 两栏停稳后分别盯住左下传输键和右侧工具列，覆盖底部安全区更新时整页上下跳动的情况。
        let next = app.buttons["下一首"].firstMatch
        XCTAssertTrue(next.waitForExistence(timeout: 5))
        let nextY = next.frame.midY, queueY = queue.frame.midY
        for _ in 0..<10 {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
            XCTAssertEqual(next.frame.midY, nextY, accuracy: 1)
            XCTAssertEqual(queue.frame.midY, queueY, accuracy: 1)
        }
        for button in [queue, toggle] {
            XCTAssertTrue(queue.isSelected)
            button.tap()
            XCTAssertTrue(row.waitForNonExistence(timeout: 5))
            XCTAssertTrue(toggle.wait(for: \.isHittable, toEqual: true, timeout: 5))
            XCTAssertFalse(queue.isSelected)
            button.tap()
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            XCTAssertTrue(queue.isSelected)
        }
        let minimize = app.buttons["迷你播放程序"].firstMatch
        for _ in 0..<2 {
            minimize.tap()
            openPlayer()
            XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 10))
            XCTAssertTrue(queue.isSelected)
            let canvas = app.windows.firstMatch.frame
            XCTAssertGreaterThan(canvas.width, canvas.height)
            XCTAssertLessThan(next.frame.midX, canvas.midX)
            XCTAssertGreaterThan(row.frame.midX, canvas.midX)
        }
        queue.tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        minimize.tap()
        XCTAssertTrue(mini.wait(for: \.isHittable, toEqual: true, timeout: 8))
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

    func testDuoMinimalLyricsRoundTripsAndCustomSlots() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] == "iPhone19,4",
                          "Requires an unfolded iPhone Duo")
        let app = orientationApp()
        restoreHomeAfterTest(app)

        // 1. 设置 › 播放器 › 播放页样式与按钮 › 音乐 › 歌词：开启精简控件并验证四格动态换键、两格对调与仅重置槽位。
        // 注意：不在 launchArguments 中传 lyrics.v1，否则 NSArgumentDomain 会压过 @AppStorage 写入。
        XCUIDevice.shared.orientation = .portrait
        app.launchEnvironment.removeValue(forKey: "PRIMUSE_VISUAL_EVIDENCE")
        app.launchEnvironment.removeValue(forKey: "PRIMUSE_DEBUG_PLAYER_MODE")
        app.launchEnvironment.removeValue(forKey: "PRIMUSE_EVIDENCE_VIEWPORT")
        app.launchEnvironment.removeValue(forKey: "PRIMUSE_ORIENTATION")
        app.launchEnvironment["PRIMUSE_OPEN_SETTINGS"] = "player.lyrics.minimalControls"
        app.launchArguments = [
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-primuse.hasSeenOnboarding", "YES", "-primuse.iCloudSyncEnabled", "NO",
            "-primuse.launch.consecutiveAborts", "0", "-primuse.launch.safeModeLatched", "NO",
            "-primuse.navigation.mode.v1", "standard",
        ]
        app.launch()
        let launchAlert = app.alerts["上次启动没有完成"]
        if launchAlert.waitForExistence(timeout: 2) { launchAlert.buttons["关闭"].tap() }

        let minimalToggle = app.switches["player.lyrics.minimalControls"].firstMatch
        XCTAssertTrue(minimalToggle.waitForExistence(timeout: 20))
        func tapFormSwitch(_ toggle: XCUIElement) {
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: toggle.frame.maxX - 25, dy: toggle.frame.midY))
                .tap()
        }
        if (minimalToggle.value as? String) != "1" {
            tapFormSwitch(minimalToggle)
        }
        let toggledOn = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in (minimalToggle.value as? String) == "1" },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [toggledOn], timeout: 5), .completed)

        let resetButton = app.buttons["恢复默认按钮"].firstMatch
        if resetButton.exists && resetButton.isEnabled {
            if !resetButton.isHittable { app.swipeUp() }
            resetButton.tap()
        }

        let topPrimaryRow = app.buttons.matching(NSPredicate(format: "label CONTAINS '顶部第一格'")).firstMatch
        let topSecondaryRow = app.buttons.matching(NSPredicate(format: "label CONTAINS '顶部第二格'")).firstMatch
        let bottomPrimaryRow = app.buttons.matching(NSPredicate(format: "label CONTAINS '最下面那一排第 1 个'")).firstMatch
        let bottomSecondaryRow = app.buttons.matching(NSPredicate(format: "label CONTAINS '最下面那一排第 2 个'")).firstMatch
        XCTAssertTrue(topPrimaryRow.waitForExistence(timeout: 5))
        XCTAssertTrue(topSecondaryRow.exists)
        XCTAssertTrue(bottomPrimaryRow.exists)
        XCTAssertTrue(bottomSecondaryRow.exists)

        func pickSheetOption(_ title: String) {
            let grabber = app.buttons["表单控制柄"].firstMatch
            XCTAssertTrue(grabber.waitForExistence(timeout: 5))
            let option = app.buttons.matching(
                NSPredicate(format: "label == %@ OR label BEGINSWITH %@", title, title + "、")
            ).firstMatch
            XCTAssertTrue(option.wait(for: \.isHittable, toEqual: true, timeout: 5))
            option.tap()
            XCTAssertTrue(grabber.waitForNonExistence(timeout: 5))
        }

        // 给空着的第四格选「不喜欢」，再在第三格选已占第四格的「不喜欢」验证两格自动对调（第三格→不喜欢，第四格→伴唱）。
        if !bottomSecondaryRow.isHittable { app.swipeUp() }
        bottomSecondaryRow.tap()
        pickSheetOption("不喜欢")
        XCTAssertTrue(app.buttons.matching(NSPredicate(
            format: "label CONTAINS '最下面那一排第 2 个' AND label CONTAINS '不喜欢'"
        )).firstMatch.waitForExistence(timeout: 5))

        bottomPrimaryRow.tap()
        pickSheetOption("不喜欢")
        XCTAssertTrue(app.buttons.matching(NSPredicate(
            format: "label CONTAINS '最下面那一排第 1 个' AND label CONTAINS '不喜欢'"
        )).firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons.matching(NSPredicate(
            format: "label CONTAINS '最下面那一排第 2 个' AND label CONTAINS '伴唱'"
        )).firstMatch.exists)

        let postureMenu = app.buttons["当前形态"].firstMatch
        if postureMenu.exists && postureMenu.isHittable {
            postureMenu.tap()
            let innerPostureChip = app.buttons["内屏横握"].firstMatch
            if innerPostureChip.waitForExistence(timeout: 3) { innerPostureChip.tap() }
        }

        let editorAttachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        editorAttachment.name = "duo-settings-minimal-lyrics-slots"
        editorAttachment.lifetime = .keepAlways
        add(editorAttachment)

        if !resetButton.isHittable { app.swipeUp() }
        XCTAssertTrue(resetButton.waitForExistence(timeout: 5))
        resetButton.tap()
        // 重置只还原槽位，不把「精简播放控件」开关本身关掉。
        XCTAssertEqual(minimalToggle.value as? String, "1")
        XCTAssertTrue(app.buttons.matching(NSPredicate(
            format: "label CONTAINS '最下面那一排第 1 个' AND label CONTAINS '伴唱'"
        )).firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons.matching(NSPredicate(
            format: "label CONTAINS '最下面那一排第 2 个' AND label CONTAINS '空着'"
        )).firstMatch.exists)
        if !minimalToggle.isHittable { app.swipeDown() }
        if (minimalToggle.value as? String) == "1" {
            tapFormSwitch(minimalToggle)
        }
        app.terminate()

        // 2. 展开横屏播放页：故意从底栏移除歌词键，验证 A(单栏大控件) ⇄ B(双栏分屏) ⇄ C(精简歌词沉浸页) 全路径可逆及四格自定义按钮生效。
        app.launchEnvironment.removeValue(forKey: "PRIMUSE_OPEN_SETTINGS")
        app.launchEnvironment["PRIMUSE_VISUAL_EVIDENCE"] = "nowPlayingTransition"
        app.launchEnvironment["PRIMUSE_EVIDENCE_VIEWPORT"] = "duoInner"
        app.launchEnvironment["PRIMUSE_ORIENTATION"] = "landscape"
        app.launchEnvironment["PRIMUSE_DEBUG_PLAYER_MODE"] = "collapsed"
        app.launchEnvironment["PRIMUSE_EVIDENCE_LYRIC_LINES"] = "24"
        app.launchArguments = [
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-primuse.hasSeenOnboarding", "YES", "-primuse.iCloudSyncEnabled", "NO",
            "-primuse.launch.consecutiveAborts", "0", "-primuse.launch.safeModeLatched", "NO",
            "-primuse.interface.orientation", "automatic",
            "-primuse.player.followsDeviceOrientation", "YES",
            "-primuse.player.entersFullscreenInLandscape", "NO",
            "-primuse.player.artworkStyle", "fullBleed",
            "-playerBarToolColumn", "YES",
            "-primuse.player.controls.music.v1", quotedArgument(#"{"bar":["airPlay"]}"#),
            "-primuse.player.controls.music.lyrics.v1",
            quotedArgument(#"{"minimal":true,"minimalSlots":{"bottomSecondary":"equalizer","topSecondary":"sleepTimer"}}"#),
        ]
        XCUIDevice.shared.orientation = .landscapeRight
        app.launch()

        let paneToggle = app.buttons["player.pane.toggle"].firstMatch
        let openLyrics = app.buttons["显示歌词"].firstMatch
        let closeLyrics = app.buttons["隐藏歌词"].firstMatch
        let lyricsDisplayMenu = app.buttons["nowPlaying.lyrics.display"].firstMatch
        let lyricsTab = app.buttons["歌词"].firstMatch
        let upNextTab = app.buttons["接下来播放"].firstMatch

        XCTAssertTrue(paneToggle.waitForExistence(timeout: 20))
        // 底栏虽未配置歌词键，单栏大控件(A)竖栏仍兜底保留「显示歌词」入口。
        XCTAssertTrue(openLyrics.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertFalse(lyricsDisplayMenu.exists)

        // A → B → A：从单栏大控件展开右栏（默认落在歌词页签），再点收起右栏必须原路退回 A，不能误跳进 C。
        paneToggle.tap()
        XCTAssertTrue(lyricsTab.waitForExistence(timeout: 6))
        XCTAssertTrue(lyricsTab.isSelected)
        paneToggle.tap()
        XCTAssertTrue(lyricsTab.waitForNonExistence(timeout: 6))
        XCTAssertFalse(lyricsDisplayMenu.exists)
        XCTAssertTrue(openLyrics.wait(for: \.isHittable, toEqual: true, timeout: 6))

        // A → C：点歌词气泡进入精简歌词沉浸页，验证四格动态按钮与高亮歌词开关均到位。
        openLyrics.tap()
        XCTAssertNotNil(app.buttons.matching(identifier: "nowPlaying.lyrics.display").soleHittableButton(timeout: 6))
        XCTAssertTrue(closeLyrics.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertTrue(closeLyrics.isSelected)
        XCTAssertNotNil(app.buttons.matching(NSPredicate(format: "label == '添加到我喜欢'")).soleHittableButton(timeout: 5))
        XCTAssertNotNil(app.buttons.matching(NSPredicate(format: "label == '睡眠定时器'")).soleHittableButton(timeout: 5))
        XCTAssertNotNil(app.buttons.matching(NSPredicate(format: "label == '伴唱'")).soleHittableButton(timeout: 5))
        XCTAssertNotNil(app.buttons.matching(NSPredicate(format: "label == '均衡器'")).soleHittableButton(timeout: 5))

        let minimalLandscapeAttachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        minimalLandscapeAttachment.name = "duo-landscape-minimal-lyrics-custom-slots"
        minimalLandscapeAttachment.lifetime = .keepAlways
        add(minimalLandscapeAttachment)

        // C → A → C：点高亮歌词气泡退回单栏大控件 A，再点原气泡重新回到 C。
        closeLyrics.tap()
        XCTAssertTrue(lyricsDisplayMenu.waitForNonExistence(timeout: 6))
        XCTAssertTrue(openLyrics.wait(for: \.isHittable, toEqual: true, timeout: 6))
        openLyrics.tap()
        XCTAssertTrue(lyricsDisplayMenu.wait(for: \.isHittable, toEqual: true, timeout: 6))

        // C → B(切去接下来播放页签) → C：从精简歌词展开右栏看队列，再点收起右栏必须原路退回 C。
        paneToggle.tap()
        XCTAssertTrue(upNextTab.waitForExistence(timeout: 6))
        upNextTab.tap()
        XCTAssertTrue(upNextTab.wait(for: \.isSelected, toEqual: true, timeout: 5))
        paneToggle.tap()
        XCTAssertTrue(upNextTab.waitForNonExistence(timeout: 6))
        XCTAssertTrue(lyricsDisplayMenu.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertTrue(closeLyrics.isSelected)

        // 3. 转回竖屏：精简歌词轮播页承接歌词可见态，并渲染自定义槽位。
        let viewportRotate = app.buttons["debug.viewport.rotate"].firstMatch
        XCTAssertTrue(viewportRotate.waitForExistence(timeout: 5))
        viewportRotate.tap()
        let minimalPage = app.descendants(matching: .any)["nowPlaying.minimalLyrics"].firstMatch
        XCTAssertTrue(minimalPage.waitForExistence(timeout: 8))
        let portraitRotated = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                let frame = app.windows.firstMatch.frame
                return frame.height > frame.width
            },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [portraitRotated], timeout: 8), .completed)
        XCTAssertNotNil(app.buttons.matching(NSPredicate(format: "label == '添加到我喜欢'")).soleHittableButton(timeout: 5))
        XCTAssertNotNil(app.buttons.matching(NSPredicate(format: "label == '睡眠定时器'")).soleHittableButton(timeout: 5))
        XCTAssertNotNil(app.buttons.matching(NSPredicate(format: "label == '伴唱'")).soleHittableButton(timeout: 5))
        XCTAssertNotNil(app.buttons.matching(NSPredicate(format: "label == '均衡器'")).soleHittableButton(timeout: 5))

        let minimalPortraitAttachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        minimalPortraitAttachment.name = "duo-portrait-minimal-lyrics-custom-slots"
        minimalPortraitAttachment.lifetime = .keepAlways
        add(minimalPortraitAttachment)

        // 4. 再从竖屏精简歌词页转回展开横屏：歌词可见态平稳交回单栏精简歌词 C，不误退回单栏封面 A。
        viewportRotate.tap()
        let landscapeRotated = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                let frame = app.windows.firstMatch.frame
                return frame.width > frame.height
            },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [landscapeRotated], timeout: 8), .completed)
        XCTAssertNotNil(app.buttons.matching(identifier: "nowPlaying.lyrics.display").soleHittableButton(timeout: 8))
        XCTAssertTrue(closeLyrics.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertTrue(closeLyrics.isSelected)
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
            app.launchArguments = [
                "-primuse.launch.consecutiveAborts", "0",
                "-primuse.launch.safeModeLatched", "NO",
            ]
            XCUIDevice.shared.orientation = .portrait
            app.launch()
            let launchAlert = app.alerts.firstMatch
            if launchAlert.waitForExistence(timeout: 2), launchAlert.buttons["关闭"].exists {
                launchAlert.buttons["关闭"].tap()
            }
            let home = app.buttons.matching(NSPredicate(format: "label IN %@", ["首页", "Home"])).firstMatch
            if home.waitForExistence(timeout: 10), !home.isSelected { home.tap() }
            XCTAssertTrue(app.buttons["home.spaceFilter.music"].waitForExistence(timeout: 30))
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 9))
        }
    }
}

@MainActor
extension XCUIElementQuery {
    /// 常驻的封面、歌词与待切换面板共享按钮名称，快照还包括不可点的屏外副本。
    func soleHittableButton(timeout: TimeInterval, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement? {
        let available = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.allElementsBoundByIndex.filter { $0.exists && $0.isHittable }.count == 1
        }, object: nil)
        guard XCTWaiter.wait(for: [available], timeout: timeout) == .completed else {
            XCTFail("Expected one interactive button: \(self.debugDescription)", file: file, line: line)
            return nil
        }
        let buttons = allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
        guard buttons.count == 1 else {
            XCTFail("Interactive button count changed to \(buttons.count)", file: file, line: line)
            return nil
        }
        return buttons.first
    }
}
