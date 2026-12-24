import XCTest

@MainActor
final class QueueRecordRackUITests: XCTestCase {
    /// 量手感时带上 `TEST_RUNNER_PRIMUSE_RACK_DIAGNOSTICS=1` 跑：App 的诊断日志里每拨一次有一行 `queue rack turned`，
    /// 写着从第几张停到第几张、松手以后多久看着停住（still）和完全停稳（at rest）、最长一帧、主线程用了多少、途中新建了几张。
    private var diagnosticLogging: String {
        ProcessInfo.processInfo.environment["PRIMUSE_RACK_DIAGNOSTICS"] == nil ? "off" : "1"
    }

    private func launch(layout: String, sheet: Bool = false, landscape: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        XCUIDevice.shared.orientation = landscape ? .landscapeRight : .portrait
        app.launchEnvironment = [
            "PRIMUSE_VISUAL_EVIDENCE": "nowPlayingTransition", "PRIMUSE_EVIDENCE_ALBUM_TRACK": "0",
            "PRIMUSE_NO_NOTIFICATION_PROMPT": "1", "PRIMUSE_DIAGNOSTIC_LOGGING": diagnosticLogging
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

    /// 面前是第几张。取证用的队列里歌名是「Track 1」「Track 2」……
    private func record(_ rack: XCUIElement) -> Int? {
        let title = (rack.value as? String)?.split(separator: ",").first ?? ""
        return title.split(separator: " ").last.flatMap { Int($0) }
    }

    /// 从 `start` 慢慢往下拖 `distance` 点（负的往上），停住再放开，不带惯性。
    private func pull(from start: XCUICoordinate, by distance: CGFloat) {
        start.press(forDuration: 0.06, thenDragTo: start.withOffset(CGVector(dx: 0, dy: distance)),
                    withVelocity: 140, thenHoldForDuration: 0.25)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.8))
    }

    /// 手指拖过半张就是下一张，拖几张翻几张：系统滚动起步前不报的那十点也算在里面。翻一张的距离和
    /// `QueueRecordRackLayout.stride` 一样，是架子高度的 14.5%，在 44 到 108 点之间。
    func testRecordsFollowTheFingerFromTheFirstPoint() throws {
        let app = launch(layout: "|", sheet: true)
        let rack = app.descendants(matching: .any)["queue.rack"].firstMatch
        XCTAssertTrue(rack.waitForExistence(timeout: 35))
        XCTAssertTrue(app.buttons["queue.style"].firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 5))
        let stride = min(108, max(44, rack.frame.height * 0.145))
        let resting = rack.frame
        let middle = rack.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.35))
        let first = try XCTUnwrap(record(rack))
        for (records, turned) in [(0.62, 1), (0.62, 1), (0.38, 0), (2, 2), (-0.62, -1), (-2, -2)] as [(CGFloat, Int)] {
            let before = try XCTUnwrap(record(rack))
            let start = records > 0 ? middle : middle.withOffset(CGVector(dx: 0, dy: stride * 2))
            pull(from: start, by: stride * records)
            XCTAssertEqual(record(rack), before + turned, "\(records) records, stride \(stride)")
            XCTAssertEqual(rack.frame.minY, resting.minY, accuracy: 1)
        }
        XCTAssertEqual(record(rack), first + 1)
    }

    /// Duo 外屏弹出的队列：歌名、按钮那一栏空着的地方也能拨唱片，弹出页不跟着动。
    func testDuoSheetTurnsRecordsFromTheDetailsColumn() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] == "iPhone19,4",
                          "Requires a folded iPhone Duo")
        let app = launch(layout: "|", sheet: true)
        try XCTSkipUnless(app.frame.width < 500, "Fold the Duo")
        let rack = app.descendants(matching: .any)["queue.rack"].firstMatch
        let play = app.buttons["queue.rack.play"].firstMatch
        XCTAssertTrue(rack.waitForExistence(timeout: 35))
        XCTAssertTrue(play.wait(for: \.isHittable, toEqual: true, timeout: 5))
        let resting = rack.frame
        let first = try XCTUnwrap(record(rack))
        let stride = min(108, max(44, resting.height * 0.145))
        let title = app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: play.frame.midX, dy: play.frame.minY - 36))
        pull(from: title, by: stride * 1.1)
        XCTAssertEqual(record(rack), first + 1)
        XCTAssertEqual(rack.frame.minY, resting.minY, accuracy: 1)
        XCTAssertEqual(rack.frame.height, resting.height, accuracy: 1)
        pull(from: title, by: -stride * 1.1)
        XCTAssertEqual(record(rack), first)
        XCTAssertTrue(play.isHittable)
        XCTAssertEqual(play.value as? String, rack.value as? String)
    }

    /// 从按钮上起手也能拨：唱片跟着翻，弹出页不动，松手也不算点中按钮。Duo 外屏上是旁边那一栏的播放和定位，
    /// 别的地方是架子角上的定位。
    func testDraggingFromTheButtonsTurnsRecords() throws {
        let app = launch(layout: "|", sheet: true)
        let rack = app.descendants(matching: .any)["queue.rack"].firstMatch
        let play = app.buttons["queue.rack.play"].firstMatch, locate = app.buttons["queue.rack.current"].firstMatch
        XCTAssertTrue(rack.waitForExistence(timeout: 35))
        XCTAssertTrue(app.buttons["queue.style"].firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 5))
        let stride = min(108, max(44, rack.frame.height * 0.145))
        let resting = rack.frame
        let first = try XCTUnwrap(record(rack))
        // 先往后翻两张，往回拨才有地方；Duo 那一栏的定位键这时也才出来。
        pull(from: rack.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.35)), by: stride * 2)
        XCTAssertEqual(record(rack), first + 2)
        XCTAssertTrue(locate.wait(for: \.isHittable, toEqual: true, timeout: 5))
        let playing = locate.value as? String
        // 从定位键上拨回正在播放的那张时，它自己半路就消失了，这一拨也不断。
        for (turns, button) in (play.exists ? [play, locate] : [locate]).enumerated() {
            let middle = button.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5))
            pull(from: middle, by: -stride * 1.1)
            XCTAssertEqual(record(rack), first + 1 - turns)
            XCTAssertEqual(rack.frame.minY, resting.minY, accuracy: 1)
            XCTAssertEqual(rack.frame.height, resting.height, accuracy: 1)
            if locate.exists { XCTAssertEqual(locate.value as? String, playing) }
        }
        // 没拖的那一下照常是点。
        pull(from: rack.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.35)), by: stride * 2)
        XCTAssertTrue(locate.wait(for: \.isHittable, toEqual: true, timeout: 5))
        locate.tap()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.8))
        XCTAssertEqual(record(rack), first)
    }

    /// 甩一下顺着惯性翻过好几张，停在整张上；松手以后马上又拨，接着从那里翻。
    func testFlicksCarryOnAndStack() throws {
        let app = launch(layout: "|", sheet: true)
        let rack = app.descendants(matching: .any)["queue.rack"].firstMatch
        XCTAssertTrue(rack.waitForExistence(timeout: 35))
        XCTAssertTrue(app.buttons["queue.style"].firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 5))
        let first = try XCTUnwrap(record(rack))
        let high = rack.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.4))
        high.press(forDuration: 0.02, thenDragTo: high.withOffset(CGVector(dx: 0, dy: 90)), withVelocity: 900, thenHoldForDuration: 0)
        high.press(forDuration: 0.02, thenDragTo: high.withOffset(CGVector(dx: 0, dy: 90)), withVelocity: 900, thenHoldForDuration: 0)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 2.5))
        let landed = try XCTUnwrap(record(rack))
        XCTAssertGreaterThan(landed, first + 2)
        // 停稳了，过一会儿还是这一张。
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.5))
        XCTAssertEqual(record(rack), landed)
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
            // 狠狠甩两下，紧接着再往下拉：还停在最后一张，弹出页也不跟着收起。
            let high = rack.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.26))
            let low = rack.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.72))
            for _ in 0..<2 { high.press(forDuration: 0.01, thenDragTo: low, withVelocity: 6_000, thenHoldForDuration: 0) }
            turn(rack, down: true)
            XCTAssertTrue(style.exists && style.isHittable, "landscape \(landscape)")
            XCTAssertEqual(rack.value as? String, last)
            XCTAssertEqual(rack.frame.minY, resting.minY, accuracy: 1)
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
            "PRIMUSE_DEBUG_PLAYER_MODE": "queue", "PRIMUSE_NO_NOTIFICATION_PROMPT": "1", "PRIMUSE_DIAGNOSTIC_LOGGING": diagnosticLogging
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
