import XCTest

@MainActor
final class QueueRecordRackUITests: XCTestCase {
    private func launch(layout: String, sheet: Bool = false, landscape: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        XCUIDevice.shared.orientation = landscape ? .landscapeRight : .portrait
        app.launchEnvironment = [
            "PRIMUSE_VISUAL_EVIDENCE": "nowPlayingTransition", "PRIMUSE_EVIDENCE_ALBUM_TRACK": "0",
            "PRIMUSE_NO_NOTIFICATION_PROMPT": "1", "PRIMUSE_DIAGNOSTIC_LOGGING": "off"
        ]
        if sheet {
            app.launchEnvironment["PRIMUSE_DEBUG_PLAYER_MODE"] = "queueSheet"
        }
        app.launchArguments = [
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-primuse.hasSeenOnboarding", "YES",
            "-primuse.iCloudSyncEnabled", "NO", "-primuse.launch.safeModeLatched", "NO",
            "-primuse.launch.consecutiveAborts", "0", "-primuse.navigation.mode.v1", "standard",
            "-primuse.player.artworkStyle", "card", "-primuse.playback.autoplayOnLaunch", "NO",
            "-primuse.player.carousel.layout", "\"\(layout)\"", "-primuse.player.carousel.enabled", sheet ? "NO" : "YES",
            "-primuse.player.carousel.swipeHintShown", "YES", "-playerBarToolColumn", "YES"
        ]
        if sheet { app.launchArguments += ["-playerQueueRecordRack", "YES"] }
        if landscape {
            app.launchArguments += ["-primuse.interface.orientation", "automatic", "-primuse.player.entersFullscreenInLandscape", "NO"]
        }
        addTeardownBlock { @MainActor in
            app.terminate()
            XCUIDevice.shared.orientation = .portrait
            XCUIDevice.shared.press(.home)
        }
        app.launch()
        return app
    }

    private func slide(_ app: XCUIApplication, left: Bool) {
        let start = app.coordinate(withNormalizedOffset: .init(dx: left ? 0.59 : 0.18, dy: 0.42))
        let end = app.coordinate(withNormalizedOffset: .init(dx: left ? 0.18 : 0.59, dy: 0.42))
        start.press(forDuration: 0.06, thenDragTo: end, withVelocity: 450, thenHoldForDuration: 0.05)
    }

    /// 在唱片架上竖着拨一下:往下是下一首,往上是上一首。横屏的弹出页里唱片架铺到标题栏底下(顶上约 80 点被盖住),
    /// 从标题栏往下拉是收起弹出页,起点要落在标题栏以下。
    private func turn(_ rack: XCUIElement, down: Bool) {
        let high = rack.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.26))
        let low = rack.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.72))
        (down ? high : low).press(forDuration: 0.06, thenDragTo: down ? low : high, withVelocity: 500, thenHoldForDuration: 0.1)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.9))
    }

    /// 往下翻到队尾,回来说翻动了几次。
    private func turnToLastRecord(_ rack: XCUIElement) -> Int {
        for turns in 0..<20 {
            let before = rack.value as? String
            turn(rack, down: true)
            if rack.value as? String == before { return turns }
        }
        return 0
    }

    func testSheetStaysUpPastTheLastRecord() {
        for landscape in [false, true] {
            let app = launch(layout: "|", sheet: true, landscape: landscape)
            let rack = app.descendants(matching: .any)["queue.rack"].firstMatch
            let style = app.buttons["queue.style"].firstMatch
            XCTAssertTrue(rack.waitForExistence(timeout: 35))
            XCTAssertTrue(style.wait(for: \.isHittable, toEqual: true, timeout: 5))
            XCTAssertGreaterThan(turnToLastRecord(rack), 0)
            let last = rack.value as? String
            let resting = rack.frame
            for _ in 0..<2 {
                turn(rack, down: true)
                XCTAssertTrue(style.exists && style.isHittable, "landscape \(landscape)")
                XCTAssertEqual(rack.value as? String, last)
                XCTAssertEqual(rack.frame.minY, resting.minY, accuracy: 1)
            }
            turn(rack, down: false)
            XCTAssertNotEqual(rack.value as? String, last)
            XCTAssertEqual(rack.frame.minY, resting.minY, accuracy: 1)
            app.terminate()
        }
    }

    /// 展开的 Duo 横握:在右栏唱片架上竖着拨只翻唱片,整页不跟着下来,翻到队尾再拉也一样;从左半边往下拉照旧收起。
    func testDuoLandscapePaneTurnsRecordsWithoutClosingThePlayer() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] == "iPhone19,4",
                          "Requires an unfolded iPhone Duo")
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchEnvironment = [
            "PRIMUSE_VISUAL_EVIDENCE": "nowPlayingTransition", "PRIMUSE_EVIDENCE_ALBUM_TRACK": "0",
            "PRIMUSE_EVIDENCE_LONG_QUEUE": "1", "PRIMUSE_EVIDENCE_MINI_PLAYER": "1", "PRIMUSE_OPEN_PAGE": "home",
            "PRIMUSE_DEBUG_PLAYER_MODE": "queue", "PRIMUSE_NO_NOTIFICATION_PROMPT": "1", "PRIMUSE_DIAGNOSTIC_LOGGING": "off"
        ]
        app.launchArguments = [
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-primuse.hasSeenOnboarding", "YES",
            "-primuse.iCloudSyncEnabled", "NO", "-primuse.launch.safeModeLatched", "NO",
            "-primuse.launch.consecutiveAborts", "0", "-primuse.navigation.mode.v1", "standard",
            "-primuse.interface.orientation", "automatic", "-primuse.player.entersFullscreenInLandscape", "NO",
            "-primuse.player.artworkStyle", "card", "-primuse.playback.autoplayOnLaunch", "NO",
            "-playerBarToolColumn", "YES", "-playerSecondaryPaneHidden", "NO", "-playerQueueRecordRack", "YES"
        ]
        addTeardownBlock { @MainActor in
            app.terminate()
            XCUIDevice.shared.orientation = .portrait
            XCUIDevice.shared.press(.home)
        }
        XCUIDevice.shared.orientation = .landscapeRight
        app.launch()
        try XCTSkipUnless(min(app.frame.width, app.frame.height) > 500, "Unfold the Duo")
        let mini = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '正在播放:'")).firstMatch
        let launchAlert = app.alerts["上次启动没有完成"]
        if launchAlert.waitForExistence(timeout: 3) { launchAlert.buttons["关闭"].tap() }
        XCTAssertTrue(mini.wait(for: \.isHittable, toEqual: true, timeout: 30))
        mini.coordinate(withNormalizedOffset: .init(dx: 0.2, dy: 0.5)).tap()
        let rack = app.descendants(matching: .any)["queue.rack"].firstMatch
        let style = app.buttons["queue.style"].firstMatch
        XCTAssertTrue(rack.waitForExistence(timeout: 10))
        XCTAssertTrue(style.wait(for: \.isHittable, toEqual: true, timeout: 5))
        let canvas = app.windows.firstMatch
        XCTAssertGreaterThan(rack.frame.midX, canvas.frame.midX)
        let resting = rack.frame
        XCTAssertGreaterThan(turnToLastRecord(rack), 0)
        let last = rack.value as? String
        for _ in 0..<2 {
            turn(rack, down: true)
            XCTAssertTrue(style.exists && style.isHittable)
            XCTAssertEqual(rack.value as? String, last)
            XCTAssertEqual(rack.frame.minY, resting.minY, accuracy: 1)
        }
        turn(rack, down: false)
        XCTAssertNotEqual(rack.value as? String, last)
        let start = canvas.coordinate(withNormalizedOffset: .init(dx: 0.25, dy: 0.3))
        let end = canvas.coordinate(withNormalizedOffset: .init(dx: 0.25, dy: 0.92))
        start.press(forDuration: 0.06, thenDragTo: end, withVelocity: 600, thenHoldForDuration: 0.05)
        XCTAssertTrue(mini.wait(for: \.isHittable, toEqual: true, timeout: 8))
    }

    func testTwoPagesKeepMovingInEitherDirection() {
        let app = launch(layout: "|upNext")
        let more = app.buttons["nowPlaying.more"].firstMatch
        let style = app.buttons["queue.style"].firstMatch
        XCTAssertTrue(more.wait(for: \.isHittable, toEqual: true, timeout: 35))
        for left in [false, true] {
            slide(app, left: left)
            XCTAssertTrue(style.wait(for: \.isHittable, toEqual: true, timeout: 8))
            slide(app, left: left)
            XCTAssertTrue(more.wait(for: \.isHittable, toEqual: true, timeout: 8))
        }
    }

    func testSheetRestoresRackWithoutCarousel() {
        let app = launch(layout: "|", sheet: true)
        let playing = app.buttons["queue.rack.current"].firstMatch
        let style = app.buttons["queue.style"].firstMatch
        let rack = app.descendants(matching: .any)["queue.rack"].firstMatch
        XCTAssertTrue(rack.waitForExistence(timeout: 35))
        XCTAssertTrue(style.wait(for: \.isHittable, toEqual: true, timeout: 5))
        let first = rack.value as? String ?? ""
        XCTAssertFalse(first.isEmpty)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Queue sheet"
        shot.lifetime = .keepAlways
        add(shot)
        if ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] == "iPhone19,4", app.frame.width < 500 {
            let play = app.buttons["queue.rack.play"].firstMatch
            XCTAssertTrue(play.wait(for: \.isHittable, toEqual: true, timeout: 5))
            XCTAssertFalse(rack.frame.intersects(play.frame))
            XCTAssertEqual(play.value as? String, first)
            XCTAssertFalse(playing.exists)
            let start = rack.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.24))
            let end = rack.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.57))
            start.press(forDuration: 0.06, thenDragTo: end, withVelocity: 180, thenHoldForDuration: 0.18)
            let changed = expectation(for: NSPredicate(format: "value != %@", first), evaluatedWith: rack)
            wait(for: [changed], timeout: 5)
            XCTAssertEqual(play.value as? String, rack.value as? String)
            XCTAssertTrue(playing.wait(for: \.isHittable, toEqual: true, timeout: 5))
            XCTAssertEqual(playing.label, "定位当前歌曲")
            XCTAssertFalse(playing.frame.intersects(play.frame))
            XCTAssertFalse(playing.frame.intersects(style.frame))
            let title = playing.value as? String ?? ""
            XCTAssertFalse(title.isEmpty)
            XCTAssertTrue(first.hasPrefix(title))
            let browsing = XCTAttachment(screenshot: app.screenshot())
            browsing.name = "Duo sheet browsing"
            browsing.lifetime = .keepAlways
            add(browsing)
            playing.tap()
            let located = expectation(for: NSPredicate(format: "value == %@", first), evaluatedWith: rack)
            wait(for: [located], timeout: 5)
            XCTAssertTrue(playing.waitForNonExistence(timeout: 5))
            XCTAssertEqual(play.value as? String, first)
        } else {
            XCTAssertTrue(playing.waitForExistence(timeout: 5))
            let title = playing.value as? String ?? ""
            XCTAssertFalse(title.isEmpty)
            XCTAssertTrue(first.hasPrefix(title))
        }
    }

    func testBrowseWithoutPlaybackAndWrapOnBothSides() throws {
        let app = launch(layout: "lyrics|upNext")
        let style = app.buttons["queue.style"].firstMatch
        let rack = app.descendants(matching: .any)["queue.rack"].firstMatch
        let playing = app.buttons["queue.rack.current"].firstMatch
        let more = app.buttons["nowPlaying.more"].firstMatch
        XCTAssertTrue(more.wait(for: \.isHittable, toEqual: true, timeout: 35))
        slide(app, left: true)
        XCTAssertTrue(style.wait(for: \.isHittable, toEqual: true, timeout: 8))
        let startedInRack = rack.exists
        defer {
            if style.exists && style.isHittable && (rack.exists != startedInRack) { style.tap() }
        }
        if !startedInRack { style.tap() }
        XCTAssertTrue(rack.waitForExistence(timeout: 5))
        if ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] == "iPhone19,4", app.frame.width < 500 {
            XCTAssertTrue(style.frame.minX >= rack.frame.maxX || style.frame.maxX <= rack.frame.minX,
                          "The outer display should put the style button in the side column")
        }
        let original = try XCTUnwrap(playing.value as? String)
        let first = try XCTUnwrap(rack.value as? String)
        let start = rack.coordinate(withNormalizedOffset: .init(dx: 0.50, dy: 0.32))
        let end = rack.coordinate(withNormalizedOffset: .init(dx: 0.50, dy: 0.65))
        start.press(forDuration: 0.06, thenDragTo: end, withVelocity: 230, thenHoldForDuration: 0.18)
        let different = expectation(for: NSPredicate(format: "value != %@", first), evaluatedWith: rack)
        wait(for: [different], timeout: 5)
        XCTAssertEqual(playing.value as? String, original)
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = "Record rack"
        image.lifetime = .keepAlways
        add(image)
        playing.tap()
        let reset = expectation(for: NSPredicate(format: "value == %@", first), evaluatedWith: rack)
        wait(for: [reset], timeout: 5)
        rack.coordinate(withNormalizedOffset: .init(dx: 0.24, dy: 0.22)).tap()
        let preview = expectation(for: NSPredicate(format: "value != %@", first), evaluatedWith: rack)
        wait(for: [preview], timeout: 5)
        XCTAssertEqual(playing.value as? String, original)
        slide(app, left: true)
        let lyrics = app.buttons.matching(NSPredicate(format: "label == %@ AND isSelected == true", "歌词")).firstMatch
        XCTAssertTrue(lyrics.waitForExistence(timeout: 5))
        slide(app, left: false)
        XCTAssertTrue(playing.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(rack.value as? String, first)
        XCTAssertEqual(playing.value as? String, original)
        if !startedInRack {
            style.tap()
            XCTAssertTrue(rack.waitForNonExistence(timeout: 5))
        }
    }
}
