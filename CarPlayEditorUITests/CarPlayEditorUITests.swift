import XCTest

@MainActor
final class FullscreenOrientationUITests: XCTestCase {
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

    /// 横竖屏切换是「播放页按钮」里的一颗,默认哪儿都没摆:全屏效果页上没有,摆上才出现。
    func testFullscreenShowsTheOrientationToggleOnlyWhenPlaced() {
        let app = orientationApp()
        restoreHomeAfterTest(app)
        app.launchArguments = orientationArguments(effect: "vinylDeck", placesToggle: false)
        app.launch()
        XCTAssertTrue(app.buttons["Exit full-screen effect"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.buttons["player.orientation.toggle"].exists)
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
            XCTAssertTrue(app.buttons["home.spaceFilter.music"].waitForExistence(timeout: 30))
        }
    }
}

@MainActor
final class SleepTimerUITests: XCTestCase {
    func testCustomDurationModesAndRunningActionsKeepFooterVisible() throws {
        continueAfterFailure = false
        let app = timerApp()
        app.launch()
        try openTimer(app)
        guard !app.buttons["sleepTimer.cancel"].exists else {
            app.buttons["sleepTimer.close"].tap()
            throw XCTSkip("An existing sleep timer must be left undisturbed")
        }
        let hours = app.pickerWheels.element(boundBy: 0)
        let minutes = app.pickerWheels.element(boundBy: 1)
        XCTAssertTrue(hours.waitForExistence(timeout: 5))
        let originalHours = try XCTUnwrap(hours.value as? String)
        let originalMinutes = try XCTUnwrap(minutes.value as? String)
        addTeardownBlock { @MainActor in self.restore(app, hours: originalHours, minutes: originalMinutes) }

        let start = app.buttons["sleepTimer.start"]
        assertVisible(start, in: app)
        let originalY = start.frame.midY
        app.buttons["sleepTimer.preset.30"].tap()
        XCTAssertTrue(app.buttons["sleepTimer.preset.30"].isSelected)
        XCTAssertTrue(start.exists, "A shortcut should select the duration without starting it")
        hours.adjust(toPickerWheelValue: "1 小时")
        minutes.adjust(toPickerWheelValue: "20 分钟")
        XCTAssertFalse(app.buttons["sleepTimer.preset.30"].isSelected)
        XCTAssertEqual(hours.value as? String, "1 小时")
        XCTAssertEqual(minutes.value as? String, "20 分钟")
        assertVisible(start, in: app)
        XCTAssertEqual(start.frame.midY, originalY, accuracy: 1)
        attach(app, "sleep-custom-80-minutes")

        let modes = app.segmentedControls["sleepTimer.mode"]
        modes.buttons["到点停止"].tap()
        XCTAssertTrue(modes.buttons["到点停止"].isSelected)
        assertVisible(start, in: app)
        XCTAssertEqual(start.frame.midY, originalY, accuracy: 1)
        attach(app, "sleep-clock")
        modes.buttons["倒计时"].tap()
        XCTAssertTrue(modes.buttons["倒计时"].isSelected, "The clock picker must not intercept the mode control")
        XCTAssertEqual(hours.value as? String, "1 小时")
        XCTAssertEqual(minutes.value as? String, "20 分钟")

        modes.buttons["播完再停"].tap()
        let trackEnd = app.buttons["sleepTimer.end.play.circle"]
        XCTAssertTrue(trackEnd.isEnabled)
        trackEnd.tap()
        assertVisible(start, in: app)
        XCTAssertEqual(start.frame.midY, originalY, accuracy: 1)
        attach(app, "sleep-track-end")
        start.tap()
        XCTAssertTrue(start.waitForNonExistence(timeout: 5))
        try openTimer(app)
        assertVisible(app.buttons["sleepTimer.cancel"], in: app)
        XCTAssertTrue(app.staticTexts["当前曲目结束后停止"].exists)
        app.buttons["sleepTimer.cancel"].tap()
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        modes.buttons["倒计时"].tap()

        app.buttons["sleepTimer.preset.30"].tap()
        hours.adjust(toPickerWheelValue: "1 小时")
        minutes.adjust(toPickerWheelValue: "20 分钟")
        start.tap()
        XCTAssertTrue(start.waitForNonExistence(timeout: 5))
        try openTimer(app)
        let remaining = app.descendants(matching: .any)["sleepTimer.remaining"].firstMatch
        XCTAssertTrue(remaining.waitForExistence(timeout: 5))
        let before = remaining.label
        assertVisible(app.buttons["sleepTimer.cancel"], in: app)
        app.buttons["sleepTimer.extend.5"].tap()
        let extended = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            remaining.label != before
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [extended], timeout: 3), .completed)
        app.buttons["sleepTimer.edit"].tap()
        XCTAssertEqual(hours.value as? String, "1 小时")
        XCTAssertEqual(minutes.value as? String, "25 分钟")
        assertVisible(start, in: app)
        attach(app, "sleep-extended-edit")
        hours.adjust(toPickerWheelValue: "12 小时")
        XCTAssertEqual(minutes.value as? String, "0 分钟")
        assertVisible(start, in: app)
    }

    func testAccessibilityTextKeepsPrimaryActionReachable() throws {
        continueAfterFailure = false
        let app = timerApp()
        app.launchArguments += [
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
            "-primuse.appearance", "dark"
        ]
        app.launch()
        try openTimer(app)
        guard !app.buttons["sleepTimer.cancel"].exists else {
            app.buttons["sleepTimer.close"].tap()
            throw XCTSkip("An existing sleep timer must be left undisturbed")
        }
        addTeardownBlock { @MainActor in self.restoreNormalLaunch(app) }
        let start = app.buttons["sleepTimer.start"]
        assertVisible(start, in: app)
        attach(app, "sleep-accessibility-first-open")
        app.scrollViews["sleepTimer.content"].swipeUp()
        assertVisible(start, in: app)
        app.segmentedControls["sleepTimer.mode"].buttons["到点停止"].tap()
        assertVisible(start, in: app)
        app.segmentedControls["sleepTimer.mode"].buttons["倒计时"].tap()
        assertVisible(start, in: app)
    }

    func testEditingNextDayClockPreservesStopTime() throws {
        continueAfterFailure = false
        let app = timerApp()
        app.launch()
        try openTimer(app)
        guard !app.buttons["sleepTimer.cancel"].exists else {
            app.buttons["sleepTimer.close"].tap()
            throw XCTSkip("An existing sleep timer must be left undisturbed")
        }
        let modes = app.segmentedControls["sleepTimer.mode"]
        modes.buttons["到点停止"].tap()
        let hours = app.pickerWheels.element(boundBy: 0)
        let minutes = app.pickerWheels.element(boundBy: 1)
        let originalHours = try XCTUnwrap(hours.value as? String)
        let originalMinutes = try XCTUnwrap(minutes.value as? String)
        addTeardownBlock { @MainActor in
            self.continueAfterFailure = true
            if !app.buttons["sleepTimer.close"].exists {
                app.terminate()
                app.launch()
                do { try self.openTimer(app) } catch { self.restoreNormalLaunch(app); return }
            }
            if app.buttons["sleepTimer.cancel"].exists { app.buttons["sleepTimer.cancel"].tap() }
            modes.buttons["到点停止"].tap()
            hours.adjust(toPickerWheelValue: String(originalHours.prefix { $0.isNumber }))
            minutes.adjust(toPickerWheelValue: String(originalMinutes.prefix { $0.isNumber }))
            self.restoreNormalLaunch(app)
        }
        let targetHour = (Calendar.current.component(.hour, from: Date()) + 23) % 24
        hours.adjust(toPickerWheelValue: String(format: "%02d", targetHour))
        minutes.adjust(toPickerWheelValue: "00")
        let selectedHour = hours.value as? String
        let selectedMinute = minutes.value as? String
        app.buttons["sleepTimer.start"].tap()
        try openTimer(app)
        app.buttons["sleepTimer.edit"].tap()
        XCTAssertTrue(modes.buttons["到点停止"].isSelected)
        XCTAssertEqual(hours.value as? String, selectedHour)
        XCTAssertEqual(minutes.value as? String, selectedMinute)
        assertVisible(app.buttons["sleepTimer.start"], in: app)
        attach(app, "sleep-next-day-edit")
    }

    private func timerApp() -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["PRIMUSE_OPEN_PAGE"] = "home"
        return app
    }

    private func openTimer(_ app: XCUIApplication) throws {
        let mini = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '正在播放' AND label != '正在播放'" )).firstMatch
        guard mini.waitForExistence(timeout: 30) else {
            throw XCTSkip("Requires an existing paused music item in the library")
        }
        mini.press(forDuration: 1)
        let timer = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '睡眠定时器'" )).firstMatch
        XCTAssertTrue(timer.waitForExistence(timeout: 5))
        timer.tap()
        let custom = app.buttons["自定义…"]
        XCTAssertTrue(custom.waitForExistence(timeout: 5))
        custom.tap()
        XCTAssertTrue(app.buttons["sleepTimer.close"].waitForExistence(timeout: 5))
    }

    private func restore(_ app: XCUIApplication, hours: String, minutes: String) {
        continueAfterFailure = true
        if app.buttons["sleepTimer.close"].exists { app.buttons["sleepTimer.close"].tap() }
        do { try openTimer(app) } catch { restoreNormalLaunch(app); return }
        if app.buttons["sleepTimer.cancel"].exists { app.buttons["sleepTimer.cancel"].tap() }
        let modes = app.segmentedControls["sleepTimer.mode"]
        modes.buttons["倒计时"].tap()
        app.pickerWheels.element(boundBy: 0).adjust(toPickerWheelValue: hours)
        if hours != "12 小时" { app.pickerWheels.element(boundBy: 1).adjust(toPickerWheelValue: minutes) }
        restoreNormalLaunch(app)
    }

    private func restoreNormalLaunch(_ app: XCUIApplication) {
        if app.buttons["sleepTimer.close"].exists { app.buttons["sleepTimer.close"].tap() }
        app.terminate()
        app.launchArguments = []
        app.launchEnvironment = [:]
        app.launch()
    }

    private func assertVisible(_ element: XCUIElement, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.isHittable, file: file, line: line)
        XCTAssertGreaterThanOrEqual(element.frame.minY, app.frame.minY, file: file, line: line)
        XCTAssertLessThan(element.frame.maxY, app.frame.maxY - 8, file: file, line: line)
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

@MainActor
final class CarPlayEditorUITests: XCTestCase {
    func testPlaybackDisplayChoicesPersistAndPreviewSpecs() throws {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchEnvironment = ["PRIMUSE_CARPLAY_UI_TESTS": "1", "PRIMUSE_CARPLAY_RESET": "1",
                                 "PRIMUSE_DIAGNOSTIC_LOGGING": "off", "PRIMUSE_NO_NOTIFICATION_PROMPT": "1"]
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        defer { app.terminate() }
        func openPlaybackOptions() {
            XCTAssertTrue(app.buttons["carplay.actions"].waitForExistence(timeout: 20))
            app.buttons["carplay.actions"].tap()
            app.buttons["carplay.playbackSettings"].tap()
            XCTAssertTrue(app.descendants(matching: .any)["carplay.playbackOptions"].firstMatch.waitForExistence(timeout: 5))
        }
        func choose(_ identifier: String, _ title: String) {
            let picker = app.descendants(matching: .any)[identifier].firstMatch
            XCTAssertTrue(picker.waitForExistence(timeout: 5))
            picker.tap()
            app.buttons[title].firstMatch.tap()
        }
        openPlaybackOptions()
        choose("carplay.lyricsPosition", "主标题")
        XCTAssertTrue(app.staticTexts["晨光铺满了前方的路"].firstMatch.exists)
        choose("carplay.topAction", "音频信息")
        XCTAssertTrue(app.staticTexts["carplay.previewTopAction"].label.contains("24/96"))
        attach(app, "CarPlay-lyrics-title-and-live-specs")
        choose("carplay.lyricsPosition", "副标题")
        choose("carplay.topAction", "隐藏")
        XCTAssertFalse(app.staticTexts["carplay.previewTopAction"].exists)
        choose("carplay.topAction", "更多")
        app.buttons["完成"].firstMatch.tap()
        app.terminate()
        app.launchEnvironment["PRIMUSE_CARPLAY_RESET"] = nil
        app.launch()
        openPlaybackOptions()
        XCTAssertTrue(app.descendants(matching: .any)["carplay.lyricsPosition"].firstMatch.label.contains("副标题"))
        XCTAssertEqual(app.staticTexts["carplay.previewTopAction"].label, "更多")
        attach(app, "CarPlay-playback-options-restored")
        app.buttons["完成"].firstMatch.tap()
        XCTAssertTrue(app.buttons["carplay.actions"].waitForExistence(timeout: 5))
    }

    func testRemoveModuleAndRestoreDefaultsSupportUndo() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchEnvironment = ["PRIMUSE_CARPLAY_UI_TESTS": "1", "PRIMUSE_CARPLAY_RESET": "1",
                                 "PRIMUSE_DIAGNOSTIC_LOGGING": "off", "PRIMUSE_NO_NOTIFICATION_PROMPT": "1"]
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["carplay.previewTab.tab.home"].waitForExistence(timeout: 20))
        app.buttons["carplay.previewTab.tab.home"].tap()
        let shortcuts = app.buttons["carplay.module.legacy.shortcuts"]
        XCTAssertTrue(shortcuts.waitForExistence(timeout: 5))
        shortcuts.swipeLeft()
        let remove = app.buttons["carplay.removeModule.legacy.shortcuts"]
        XCTAssertTrue(remove.waitForExistence(timeout: 3))
        remove.tap()
        XCTAssertFalse(shortcuts.exists)
        app.buttons["carplay.undoButton"].tap()
        XCTAssertTrue(shortcuts.waitForExistence(timeout: 3))
        app.buttons["carplay.actions"].tap()
        let restore = app.buttons["恢复默认"]
        XCTAssertTrue(restore.waitForExistence(timeout: 3))
        restore.tap()
        XCTAssertTrue(app.buttons["carplay.module.recommended.shortcuts"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["carplay.module.recommended.forYou"].exists)
        attach(app, "CarPlay-recommended-defaults")
        app.buttons["carplay.undoButton"].tap()
        XCTAssertTrue(shortcuts.waitForExistence(timeout: 3))
        app.buttons["carplay.back"].tap()
        let radio = app.buttons["carplay.editTab.tab.radio"]
        radio.swipeLeft()
        app.buttons["移除"].tap()
        XCTAssertFalse(radio.exists)
        app.buttons["carplay.undoButton"].tap()
        XCTAssertTrue(radio.waitForExistence(timeout: 3))
    }

    func testBookshelfGridKeepsLastRowVisibleAtBottom() {
        checkShelfBottom(layout: "bookshelf")
    }

    func testBookshelfCoversKeepLastRowVisibleAtBottom() {
        checkShelfBottom(layout: "covers")
    }

    private func checkShelfBottom(layout: String) {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchEnvironment = [
            "PRIMUSE_VISUAL_EVIDENCE": "spokenWordShelf", "PRIMUSE_SHELF_RESET": "1",
            "PRIMUSE_SHELF_COUNT": "50", "PRIMUSE_SHELF_FINISHED_COUNT": "2",
            "PRIMUSE_SHELF_LISTENING_COUNT": "3",
            "PRIMUSE_SHELF_LAYOUT": layout, "PRIMUSE_DIAGNOSTIC_LOGGING": "off",
            "PRIMUSE_NO_NOTIFICATION_PROMPT": "1"
        ]
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        defer { app.terminate() }
        let books = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'spokenWord.book.'"))
        XCTAssertTrue(books.firstMatch.waitForExistence(timeout: 20))
        let finished = app.buttons["spokenWord.finished.heading"]
        let scroll = app.scrollViews.firstMatch
        for _ in 0..<18 {
            if finished.exists && finished.isHittable { break }
            scroll.swipeUp(velocity: .fast)
        }
        scroll.swipeUp(velocity: .fast)
        let last = books.matching(NSPredicate(format: "label CONTAINS %@", "书籍 0047")).firstMatch
        attach(app, "bookshelf-bottom-" + layout)
        XCTAssertTrue(finished.exists && finished.isHittable)
        XCTAssertTrue(last.exists && last.isHittable, "The last row must remain visible above the finished section")
        XCTAssertLessThan(last.frame.maxY, finished.frame.minY + 1)
        XCTAssertLessThan(finished.frame.minY - last.frame.maxY, 80, "The shelf must not leave a blank screen before the finished section")
        scroll.swipeDown(velocity: .fast)
        scroll.swipeUp(velocity: .fast)
        XCTAssertTrue(last.isHittable, "Returning to the bottom must not discard visible grid cells")
    }

    func testContinueListeningViewAllOpensCompleteListAndReturns() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchEnvironment = [
            "PRIMUSE_VISUAL_EVIDENCE": "spokenWordShelf",
            "PRIMUSE_SHELF_RESET": "1",
            "PRIMUSE_SHELF_COUNT": "16",
            "PRIMUSE_SHELF_LISTENING_COUNT": "15",
            "PRIMUSE_DIAGNOSTIC_LOGGING": "off",
            "PRIMUSE_NO_NOTIFICATION_PROMPT": "1"
        ]
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        addTeardownBlock { @MainActor in
            app.terminate()
            app.launchEnvironment = ["PRIMUSE_NO_NOTIFICATION_PROMPT": "1"]
            app.launchArguments += [
                "-primuse.hasSeenOnboarding", "YES", "-primuse.navigation.mode.v1", "standard",
                "-primuse.navigation.selectedTab.v1", "0"
            ]
            app.launch()
            XCTAssertTrue(app.buttons["home.spaceFilter.music"].waitForExistence(timeout: 20))
            app.terminate()
        }

        for style in ["carousel", "featured", "list"] {
            app.launchEnvironment["PRIMUSE_SHELF_CONTINUE_STYLE"] = style
            app.launch()
            let viewAll = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "全部")).firstMatch
            XCTAssertTrue(viewAll.waitForExistence(timeout: 20), app.debugDescription)
            viewAll.tap()
            let list = app.scrollViews["spokenWord.continue.all"]
            XCTAssertTrue(list.waitForExistence(timeout: 5))
            XCTAssertTrue(app.navigationBars["在听"].exists)
            func book(_ title: String) -> XCUIElement {
                list.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
            }
            XCTAssertTrue(book("书籍 0000 · 故事").exists)
            if style == "carousel" { attach(app, "continue-list-top") }
            let last = book("书籍 0014 · 故事")
            for _ in 0..<10 {
                if last.exists && last.isHittable { break }
                list.swipeUp()
            }
            XCTAssertTrue(last.isHittable, "All in-progress books must be reachable, including those beyond the preview limit")
            XCTAssertFalse(book("书籍 0015 · 故事").exists)
            attach(app, "continue-list-all-\(style)")
            app.navigationBars.buttons.element(boundBy: 0).tap()
            XCTAssertTrue(viewAll.waitForExistence(timeout: 5))
            XCTAssertFalse(list.exists)
            app.terminate()
        }
    }

    func testBookshelfLongPressDragPersistsAcrossLayoutsAndRelaunch() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchEnvironment["PRIMUSE_VISUAL_EVIDENCE"] = "spokenWordShelf"
        app.launchEnvironment["PRIMUSE_SHELF_RESET"] = "1"
        app.launchEnvironment["PRIMUSE_DIAGNOSTIC_LOGGING"] = "off"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        func book(_ title: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'spokenWord.book.' AND label CONTAINS %@", title)).firstMatch
        }
        let first = book("书籍 0000")
        let second = book("书籍 0001")
        let third = book("书籍 0002")
        XCTAssertTrue(third.waitForExistence(timeout: 20))
        // 平时长按是这本书的菜单, 拖动排序要先点「排序」。
        app.buttons["spokenWord.shelf.arrange"].tap()
        third.press(forDuration: 0.8, thenDragTo: first)
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in third.frame.minX < first.frame.minX }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 5), .completed)
        attach(app, "bookshelf-reordered-grid")
        app.buttons["spokenWord.shelf.layout.list"].tap()
        XCTAssertLessThan(third.frame.minY, first.frame.minY)
        first.press(forDuration: 0.8, thenDragTo: second)
        let movedDown = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in first.frame.minY > second.frame.minY }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [movedDown], timeout: 5), .completed)
        attach(app, "bookshelf-reordered-list")
        app.terminate()
        app.launchEnvironment["PRIMUSE_SHELF_RESET"] = nil
        app.launch()
        XCTAssertTrue(third.waitForExistence(timeout: 20))
        XCTAssertLessThan(third.frame.minY, second.frame.minY)
        XCTAssertLessThan(second.frame.minY, first.frame.minY)
        let menuID = "spokenWord.bookMenu." + String(first.identifier.dropFirst("spokenWord.book.".count))
        app.buttons[menuID].tap()
        XCTAssertTrue(app.buttons["上移"].waitForExistence(timeout: 3))
        app.buttons["上移"].tap()
        XCTAssertLessThan(first.frame.minY, second.frame.minY)
        let scroll = app.scrollViews.firstMatch
        for _ in 0..<4 { scroll.swipeUp(velocity: .fast) }
        XCTAssertFalse(first.isHittable)
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'spokenWord.book.'")).allElementsBoundByIndex.contains(where: \.isHittable))
        attach(app, "bookshelf-large-list-scrolled")
    }

    func testBookshelfLongPressOpensBookMenu() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchEnvironment["PRIMUSE_VISUAL_EVIDENCE"] = "spokenWordShelf"
        app.launchEnvironment["PRIMUSE_SHELF_RESET"] = "1"
        app.launchEnvironment["PRIMUSE_DIAGNOSTIC_LOGGING"] = "off"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let book = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'spokenWord.book.' AND label CONTAINS %@", "书籍 0001")).firstMatch
        XCTAssertTrue(book.waitForExistence(timeout: 20))
        // 平时按住是这本书的菜单; 拖动排序在书架「排序」里(上面那条用例)。
        book.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["上移"].waitForExistence(timeout: 3))
        attach(app, "bookshelf-long-press-menu")
    }

    func testSpokenWordChapterThumbDragsToMiddleEndAndBack() {
        continueAfterFailure = false
        let app = chapterApp()
        app.launch()
        let thumb = app.descendants(matching: .any)["spokenWord.chapterScrubber"].firstMatch
        XCTAssertTrue(thumb.waitForExistence(timeout: 20))
        let list = app.scrollViews["spokenWord.chapters"].firstMatch
        XCTAssertTrue(list.exists)
        XCTAssertGreaterThanOrEqual(thumb.frame.width, 44)
        XCTAssertGreaterThanOrEqual(thumb.frame.height, 56)
        let initialThumbCenter = thumb.frame.midY
        attach(app, "chapters-compact-top")

        func drag(to fraction: CGFloat) {
            let target = app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: thumb.frame.midX, dy: initialThumbCenter + (list.frame.maxY - 40 - initialThumbCenter) * fraction))
            thumb.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .press(forDuration: 0.05, thenDragTo: target, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        func visibleChapters() -> [XCUIElement] {
            app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'spokenWord.chapter.'"))
                .allElementsBoundByIndex.filter { $0.isHittable && $0.frame.intersects(list.frame) }
        }

        drag(to: 0.5)
        let middle = visibleChapters()
        XCTAssertTrue(middle.contains { Int($0.identifier.split(separator: ".").last ?? "0").map { (450...550).contains($0) } ?? false })
        XCTAssertGreaterThan(thumb.frame.midY, list.frame.minY + list.frame.height * 0.4)
        XCTAssertLessThan(thumb.frame.midY, list.frame.minY + list.frame.height * 0.6)
        attach(app, "chapters-drag-middle")

        drag(to: 1)
        XCTAssertTrue(app.buttons["spokenWord.chapter.1000"].isHittable)
        attach(app, "chapters-drag-end")
        drag(to: 0)
        XCTAssertTrue(app.buttons["spokenWord.chapter.1"].isHittable)
        XCTAssertEqual(thumb.frame.midY, initialThumbCenter, accuracy: 1)

        // A tap on the handle must not unexpectedly jump away from the current rows.
        thumb.tap()
        XCTAssertTrue(app.buttons["spokenWord.chapter.1"].isHittable)
        let chapter = app.buttons["spokenWord.chapter.3"]
        XCTAssertLessThanOrEqual(chapter.frame.height, 49)
        chapter.tap()
        XCTAssertEqual(app.staticTexts["spokenWord.selectedChapter"].label, "chapter-3")
        let before = thumb.frame.minY
        list.swipeUp(velocity: .slow)
        XCTAssertGreaterThan(thumb.frame.minY, before)
        XCTAssertFalse(app.buttons["spokenWord.chapter.1"].isHittable)
        attach(app, "chapters-native-scroll")
    }

    func testSpokenWordShortChaptersAndLargeTypeRemainUsable() {
        continueAfterFailure = false
        let app = chapterApp()
        app.launchEnvironment["PRIMUSE_CHAPTER_COUNT"] = "8"
        app.launchEnvironment["PRIMUSE_CHAPTER_LARGE_TEXT"] = "1"
        app.launch()
        let chapter = app.buttons["spokenWord.chapter.3"]
        XCTAssertTrue(chapter.waitForExistence(timeout: 20))
        XCTAssertFalse(app.descendants(matching: .any)["spokenWord.chapterScrubber"].firstMatch.exists)
        XCTAssertTrue(chapter.label.contains("远方的故事"))
        XCTAssertTrue(chapter.label.contains("22:05"))
        attach(app, "chapters-large-type")
        chapter.tap()
        XCTAssertEqual(app.staticTexts["spokenWord.selectedChapter"].label, "chapter-3")
    }

    private func chapterApp() -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchEnvironment["PRIMUSE_VISUAL_EVIDENCE"] = "spokenWordChapters"
        app.launchEnvironment["PRIMUSE_DIAGNOSTIC_LOGGING"] = "off"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        return app
    }

    func testMainMenuAndCompactActionsPreview() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchEnvironment["PRIMUSE_CARPLAY_UI_TESTS"] = "1"
        app.launchEnvironment["PRIMUSE_CARPLAY_RESET"] = "1"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.buttons["carplay.addTab"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["carplay.previewMode"].exists)
        XCTAssertFalse(app.segmentedControls.buttons["主菜单"].exists)
        XCTAssertFalse(app.segmentedControls.buttons["正在播放"].exists)
        XCTAssertFalse(app.segmentedControls["carplay.presets"].exists)
        app.buttons["carplay.actions"].tap()
        XCTAssertTrue(app.buttons["carplay.style.list"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["carplay.style.wall"].exists)
        XCTAssertTrue(app.buttons["carplay.style.capsules"].exists)
        XCTAssertTrue(app.buttons["carplay.styles"].exists)
        XCTAssertFalse(app.buttons["carplay.undo"].exists)
        XCTAssertFalse(app.buttons["carplay.redo"].exists)
        app.buttons["carplay.style.list"].tap()
        XCTAssertFalse(app.buttons["carplay.previousStyle"].exists)
        XCTAssertFalse(app.buttons["carplay.nextStyle"].exists)
        XCTAssertFalse(app.buttons["分栏式"].exists)
        let radio = app.buttons["carplay.editTab.tab.radio"]
        let library = app.buttons["carplay.editTab.tab.library"]
        dragBefore(app.descendants(matching: .any)["carplay.dragTab.tab.radio"].firstMatch, library)
        let tabMoved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            radio.frame.minY < library.frame.minY
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [tabMoved], timeout: 4), .completed)
        app.buttons["carplay.previewTab.tab.home"].tap()
        app.buttons["carplay.addModule"].tap()
        let moduleSearch = app.searchFields["搜索模块"]
        XCTAssertTrue(moduleSearch.waitForExistence(timeout: 3))
        moduleSearch.tap()
        moduleSearch.typeText("Siri")
        XCTAssertTrue(app.buttons["carplay.add.siri"].waitForExistence(timeout: 3))
        app.buttons["carplay.add.siri"].tap()
        app.navigationBars["添加模块"].buttons["关闭"].tap()
        app.buttons["完成"].firstMatch.tap()
        app.buttons["carplay.back"].tap()
        app.buttons["carplay.tabVisibility.tab.radio"].tap()
        app.buttons["carplay.addTab"].tap()
        app.buttons["歌曲"].firstMatch.tap()
        let songRow = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'carplay.menuRow.' AND label CONTAINS '歌曲'")).firstMatch
        if !songRow.exists { app.swipeUp() }
        let songButtons = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'carplay.editTab.' AND label == %@", "歌曲"))
        let songID = String(songButtons.firstMatch.identifier.dropFirst("carplay.editTab.".count))
        app.buttons["carplay.renameTab." + songID].tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 3))
        let field = alert.textFields.firstMatch
        field.tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 2) + "全部音乐")
        alert.buttons["保存"].tap()
        attach(app, "CarPlay-main-menu-device")
        XCTAssertFalse(app.buttons["carplay.previewSearch"].exists)
        app.buttons["carplay.previewSiri"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["carplay.previewAssistantRow"].firstMatch.waitForExistence(timeout: 3))
        attach(app, "CarPlay-siri-entry-device")
        app.terminate()
        app.launchEnvironment["PRIMUSE_CARPLAY_RESET"] = nil
        app.launch()
        XCTAssertTrue(app.buttons["全部音乐"].firstMatch.waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["carplay.previewTab.tab.radio"].exists)
        app.buttons["carplay.previewTab.tab.playlists"].tap()
        app.buttons["carplay.actions"].tap()
        app.buttons["carplay.style.capsules"].tap()
        XCTAssertTrue(app.buttons["carplay.previewTab.tab.playlists"].isHittable)
        XCTAssertFalse(app.buttons["carplay.previewSearch"].exists)
        XCTAssertTrue(app.buttons["carplay.previewSiri"].isHittable)
        attach(app, "CarPlay-capsules-menu-device")
        let expand = app.buttons["carplay.expand"]
        let canvas = app.otherElements["carplay.canvas"].firstMatch
        XCTAssertLessThan(abs(expand.frame.midY - canvas.frame.minY), 24)
        expand.tap()
        XCTAssertTrue(app.buttons["carplay.closePreview"].waitForExistence(timeout: 3))
        assertHidden(expand)
        attach(app, "CarPlay-fullscreen-preview-device")
        let visibleHome = app.buttons.matching(identifier: "carplay.previewTab.tab.home").allElementsBoundByIndex.filter(\.isHittable)
        XCTAssertEqual(visibleHome.count, 1)
        visibleHome.first?.tap()
        app.buttons["carplay.closePreview"].tap()
        XCTAssertTrue(app.buttons["carplay.addModule"].waitForExistence(timeout: 3))
        app.buttons["carplay.actions"].tap()
        app.buttons["carplay.playbackSettings"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["carplay.playbackOptions"].firstMatch.waitForExistence(timeout: 3))
        assertHidden(app.buttons["carplay.previewSiri"])
        attach(app, "CarPlay-playback-settings-device")
        app.buttons["完成"].firstMatch.tap()
    }

    func testEditingDraggingPresetComparisonAndSavedLayout() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchEnvironment["PRIMUSE_CARPLAY_UI_TESTS"] = "1"
        app.launchEnvironment["PRIMUSE_CARPLAY_RESET"] = "1"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.buttons["carplay.previewTab.tab.home"].waitForExistence(timeout: 15))
        app.buttons["carplay.previewTab.tab.home"].tap()
        let shortcut = app.buttons["carplay.module.legacy.shortcuts"]
        XCTAssertTrue(shortcut.waitForExistence(timeout: 15))
        attach(app, "CarPlay-editor-device")
        shortcut.tap()
        let grid = app.buttons["carplay.layout.3"]
        XCTAssertTrue(grid.waitForExistence(timeout: 3))
        grid.tap()
        let slider = app.sliders["carplay.itemLimit"]
        XCTAssertTrue(slider.exists)
        slider.adjust(toNormalizedSliderPosition: 0.75)
        attach(app, "CarPlay-inspector-device")
        app.buttons["完成"].firstMatch.tap()
        XCTAssertTrue(shortcut.label.contains("3 列"), shortcut.label)
        app.buttons["carplay.undoButton"].tap()
        XCTAssertTrue(shortcut.label.contains("24"), shortcut.label)
        app.buttons["carplay.redoButton"].tap()
        app.buttons["carplay.visibility.legacy.shortcuts"].tap()
        XCTAssertTrue(shortcut.label.contains("已隐藏"), shortcut.label)
        app.buttons["carplay.visibility.legacy.shortcuts"].tap()

        let drag = app.descendants(matching: .any)["carplay.drag.legacy.recentlyAdded"].firstMatch
        let recent = app.buttons["carplay.module.legacy.recentlyAdded"]
        XCTAssertTrue(drag.exists)
        dragBefore(drag, shortcut)
        let moved = NSPredicate { _, _ in recent.frame.minY < shortcut.frame.minY }
        expectation(for: moved, evaluatedWith: nil)
        waitForExpectations(timeout: 4)
        attach(app, "CarPlay-modules-reordered-device")

        app.buttons["carplay.actions"].tap()
        app.buttons["carplay.styles"].tap()
        let wall = app.buttons["carplay.preset.wall"]
        XCTAssertTrue(wall.waitForExistence(timeout: 3))
        wall.tap()
        attach(app, "CarPlay-style-library-device")
        wall.tap()
        app.buttons["carplay.actions"].tap()
        XCTAssertTrue(app.buttons["carplay.style.wall"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["carplay.style.wall"].label.contains("卡墙式"), app.buttons["carplay.style.wall"].label)
        app.buttons["carplay.style.wall"].tap()
        app.buttons["carplay.addModule"].tap()
        XCTAssertTrue(app.buttons["carplay.add.custom"].waitForExistence(timeout: 3))
        app.buttons["carplay.add.custom"].tap()
        app.buttons["完成"].firstMatch.tap()
        let custom = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'carplay.module.' AND label BEGINSWITH '封面墙'")).firstMatch
        XCTAssertTrue(custom.waitForExistence(timeout: 3))
        custom.tap()
        let addContent = app.buttons["carplay.addContent"]
        reveal(addContent, in: app.collectionViews["carplay.inspector"])
        addContent.tap()
        let kinds = app.scrollViews["carplay.contentKinds"]
        XCTAssertTrue(kinds.waitForExistence(timeout: 3))
        kinds.swipeLeft()
        kinds.buttons["正在播放"].tap()
        let search = app.textFields["carplay.contentSearch"]
        search.tap()
        search.typeText("正在播放")
        XCTAssertTrue(app.buttons["添加内容"].firstMatch.waitForExistence(timeout: 3))
        app.buttons["添加内容"].firstMatch.tap()
        app.buttons["完成"].firstMatch.tap()
        attach(app, "CarPlay-custom-content-device")
        app.buttons["完成"].firstMatch.tap()
        app.buttons["carplay.actions"].tap()
        app.buttons["存为预设"].tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 3))
        alert.textFields.firstMatch.tap()
        alert.textFields.firstMatch.typeText("通勤布局")
        alert.buttons["保存"].tap()
        app.terminate()
        app.launchEnvironment["PRIMUSE_CARPLAY_RESET"] = nil
        app.launch()
        XCTAssertTrue(app.buttons["carplay.actions"].waitForExistence(timeout: 10))
        app.buttons["carplay.actions"].tap()
        app.buttons["carplay.styles"].tap()
        app.swipeUp()
        XCTAssertTrue(app.staticTexts["通勤布局"].waitForExistence(timeout: 3))
    }

    func testRecentlyAddedGroupingCanSwitchAndPersistsAfterRelaunch() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchEnvironment["PRIMUSE_CARPLAY_UI_TESTS"] = "1"
        app.launchEnvironment["PRIMUSE_CARPLAY_RESET"] = "1"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        addTeardownBlock { @MainActor in
            if app.buttons["完成"].firstMatch.isHittable { app.buttons["完成"].firstMatch.tap() }
            app.terminate()
        }
        let module = app.buttons["carplay.module.legacy.recentlyAdded"]
        XCTAssertTrue(app.buttons["carplay.previewTab.tab.home"].waitForExistence(timeout: 15))
        app.buttons["carplay.previewTab.tab.home"].tap()
        XCTAssertTrue(module.waitForExistence(timeout: 15))
        reveal(module, in: app)
        module.tap()
        let grouping = app.segmentedControls["carplay.recentlyAddedGrouping"]
        XCTAssertTrue(grouping.waitForExistence(timeout: 5))
        XCTAssertTrue(grouping.buttons["专辑"].isSelected)
        grouping.buttons["歌曲"].tap()
        XCTAssertTrue(grouping.buttons["歌曲"].isSelected)
        attach(app, "CarPlay-recently-added-songs")
        app.buttons["完成"].firstMatch.tap()
        app.terminate()
        app.launchEnvironment["PRIMUSE_CARPLAY_RESET"] = nil
        app.launch()
        XCTAssertTrue(app.buttons["carplay.previewTab.tab.home"].waitForExistence(timeout: 15))
        app.buttons["carplay.previewTab.tab.home"].tap()
        XCTAssertTrue(module.waitForExistence(timeout: 15))
        reveal(module, in: app)
        module.tap()
        XCTAssertTrue(grouping.waitForExistence(timeout: 5))
        XCTAssertTrue(grouping.buttons["歌曲"].isSelected)
        grouping.buttons["专辑"].tap()
        XCTAssertTrue(grouping.buttons["专辑"].isSelected)
        attach(app, "CarPlay-recently-added-albums")
        app.buttons["完成"].firstMatch.tap()
        XCTAssertTrue(app.buttons["carplay.addModule"].exists)
    }

    func testContentSourceReorderingPreservesItemsAfterRelaunch() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchEnvironment["PRIMUSE_CARPLAY_UI_TESTS"] = "1"
        app.launchEnvironment["PRIMUSE_CARPLAY_RESET"] = "1"
        app.launchEnvironment["PRIMUSE_CARPLAY_SOURCE_REORDER"] = "1"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let inspector = app.descendants(matching: .any)["carplay.inspector"].firstMatch
        XCTAssertTrue(inspector.waitForExistence(timeout: 15))
        let first = app.descendants(matching: .any)["carplay.source.source.1"].firstMatch
        let last = app.descendants(matching: .any)["carplay.source.source.3"].firstMatch
        reveal(last, in: inspector)
        XCTAssertTrue(first.isHittable)
        XCTAssertTrue(last.isHittable)
        dragBefore(app.descendants(matching: .any)["carplay.dragSource.source.3"].firstMatch, first)
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            last.exists && first.exists && last.frame.minY < first.frame.minY
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 4), .completed)
        XCTAssertTrue(app.descendants(matching: .any)["carplay.source.source.2"].firstMatch.exists)
        attach(app, "CarPlay-sources-reordered-device")
        app.buttons["完成"].firstMatch.tap()
        app.terminate()
        app.launchEnvironment["PRIMUSE_CARPLAY_RESET"] = nil
        app.launch()
        XCTAssertTrue(inspector.waitForExistence(timeout: 15))
        reveal(first, in: inspector)
        XCTAssertLessThan(last.frame.minY, first.frame.minY)
        reveal(app.descendants(matching: .any)["carplay.source.source.2"].firstMatch, in: inspector)
        let slider = app.sliders["carplay.itemLimit"]
        for _ in 0..<4 {
            if slider.exists && slider.isHittable { break }
            inspector.swipeDown(velocity: .slow)
        }
        XCTAssertTrue(slider.isHittable)
        slider.adjust(toNormalizedSliderPosition: 0.15)
        reveal(app.descendants(matching: .any)["carplay.source.source.4"].firstMatch, in: inspector)
    }

    private func reveal(_ element: XCUIElement, in scrollView: XCUIElement) {
        for _ in 0..<8 {
            if element.exists && element.isHittable { return }
            scrollView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
                .press(forDuration: 0.01, thenDragTo: scrollView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55)), withVelocity: .slow, thenHoldForDuration: 0)
        }
        XCTAssertTrue(element.exists && element.isHittable)
    }

    private func dragBefore(_ handle: XCUIElement, _ row: XCUIElement) {
        handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.8, thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.05)), withVelocity: .slow, thenHoldForDuration: 0.6)
    }

    private func assertHidden(_ element: XCUIElement) {
        let hidden = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !element.isHittable }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 3), .completed)
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

@MainActor
final class SpokenChapterManagementUITests: XCTestCase {
    func testImportApplyAndCancelAreIndependent() {
        let app = configuredApp()
        for text in ["00:00 Opening\n12:30 Next chapter",
                     #"{"version":"1.2.0","chapters":[{"startTime":0,"title":"Opening"},{"startTime":750,"title":"Next chapter"}]}"#] {
            app.launchEnvironment["PRIMUSE_CHAPTER_TEST_IMPORT"] = text
            app.launch()
            openChapters(app)
            app.buttons["chapters.import.cancel"].tap()
            XCTAssertFalse(app.buttons["chapters.import.apply"].exists)
            XCTAssertFalse(app.switches["chapters.saved.enabled"].exists)
            app.buttons["Done"].tap()
            openChapters(app)
            app.buttons["chapters.import.apply"].tap()
            XCTAssertTrue(app.switches["chapters.saved.enabled"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["chapters.import.apply"].waitForNonExistence(timeout: 5))
            app.buttons["Done"].tap()
            openChapters(app)
            XCTAssertTrue(app.switches["chapters.saved.enabled"].exists, "Applied chapters must survive reopening")
            app.buttons["chapters.import.cancel"].tap()
            app.buttons["Delete"].tap()
            app.alerts.buttons["Delete"].tap()
            XCTAssertTrue(app.switches["chapters.saved.enabled"].waitForNonExistence(timeout: 5))
            app.buttons["Done"].tap()
            app.terminate()
        }
    }

    func testSavedJobDeleteDoesNotResumeAndResumeDoesNotDelete() {
        let app = configuredApp()
        app.launchEnvironment["PRIMUSE_CHAPTER_TEST_MODE"] = "job"
        app.launch()
        openChapters(app)
        app.buttons["chapters.job.delete"].tap()
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Pause"].exists, "Delete must not start generation")
        app.alerts.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["chapters.job.resume"].exists)
        app.buttons["chapters.job.resume"].tap()
        XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.alerts.firstMatch.exists, "Resume must not request deletion")
        app.buttons["Pause"].tap()
        XCTAssertTrue(app.buttons["chapters.job.delete"].waitForExistence(timeout: 5))
        app.buttons["chapters.job.delete"].tap()
        app.alerts.buttons["Delete"].tap()
        XCTAssertTrue(app.buttons["chapters.job.delete"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Pause"].exists)
        app.buttons["Done"].tap()
        openChapters(app)
        XCTAssertFalse(app.buttons["chapters.job.delete"].exists)
        app.buttons["Done"].tap()
    }

    private func configuredApp() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchEnvironment["PRIMUSE_VISUAL_EVIDENCE"] = "chapterManagement"
        app.launchEnvironment["PRIMUSE_DIAGNOSTIC_LOGGING"] = "off"
        app.launchEnvironment["PRIMUSE_NO_NOTIFICATION_PROMPT"] = "1"
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                               "-primuse.hasSeenOnboarding", "YES", "-primuse.iCloudSyncEnabled", "NO",
                               "-primuse.notifyLongTasks", "NO", "-primuse.launch.consecutiveAborts", "0",
                               "-primuse.launch.safeModeLatched", "NO"]
        addTeardownBlock { @MainActor in
            if app.buttons["Done"].exists { app.buttons["Done"].tap() }
            app.terminate()
            app.launchEnvironment.removeValue(forKey: "PRIMUSE_VISUAL_EVIDENCE")
            app.launchEnvironment.removeValue(forKey: "PRIMUSE_CHAPTER_TEST_MODE")
            app.launchEnvironment.removeValue(forKey: "PRIMUSE_CHAPTER_TEST_IMPORT")
            app.launch()
            XCTAssertTrue(app.buttons["home.spaceFilter.music"].waitForExistence(timeout: 20))
            app.terminate()
        }
        return app
    }

    private func openChapters(_ app: XCUIApplication) {
        let open = app.buttons["chapters.test.open"]
        XCTAssertTrue(open.waitForExistence(timeout: 15))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: open)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
        open.tap()
        XCTAssertTrue(app.buttons["chapters.import"].waitForExistence(timeout: 5))
    }
}


@MainActor
final class TabVisibilityUITests: XCTestCase {
    func testHideTabsReopenSettingsRestartAndRestore() throws {
        continueAfterFailure = false
        let app = configuredApp()
        app.launchEnvironment["PRIMUSE_OPEN_SETTINGS"] = "appearance.tabs"
        launch(app)
        addTeardownBlock { @MainActor in self.restoreHome(app) }
        let editor = app.buttons["navigation.editTabs"]
        XCTAssertTrue(editor.waitForExistence(timeout: 30))
        editor.tap()
        for tab in [1, 2, 3] { setTab(tab, visible: false, in: app) }
        XCTAssertFalse(app.switches["navigation.tab.0"].isEnabled)
        app.buttons["navigation.applyTabs"].tap()
        let gear = app.buttons["navigation.hiddenSettings"]
        XCTAssertTrue(gear.waitForExistence(timeout: 10))
        XCTAssertEqual(app.tabBars.buttons.count, 1)
        XCTAssertTrue(app.tabBars.buttons["首页"].exists)
        attach(app, "tabs-home-only")

        app.terminate()
        app.launchEnvironment.removeValue(forKey: "PRIMUSE_OPEN_SETTINGS")
        launch(app)
        XCTAssertTrue(gear.waitForExistence(timeout: 20))
        XCTAssertEqual(app.tabBars.buttons.count, 1)
        gear.tap()
        let close = app.buttons["navigation.closeHiddenTab"]
        XCTAssertTrue(close.waitForExistence(timeout: 8))
        attach(app, "tabs-hidden-settings")
        close.tap()
        XCTAssertTrue(gear.waitForExistence(timeout: 5))

        // The settings deep link must reach the sheet even though its tab is absent.
        app.terminate()
        app.launchEnvironment["PRIMUSE_OPEN_SETTINGS"] = "appearance.tabs"
        launch(app)
        XCTAssertTrue(editor.waitForExistence(timeout: 25))
        editor.tap()
        for tab in [1, 2, 3] { setTab(tab, visible: true, in: app) }
        setTab(0, visible: false, in: app)
        app.buttons["navigation.applyTabs"].tap()
        XCTAssertTrue(app.tabBars.buttons["设置"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.tabBars.buttons["首页"].exists)
        XCTAssertFalse(gear.exists)
        attach(app, "tabs-home-hidden")

        app.tabBars.buttons["资料库"].tap()
        XCTAssertTrue(app.tabBars.buttons["资料库"].isSelected)
        app.tabBars.buttons["搜索"].tap()
        XCTAssertTrue(app.tabBars.buttons["搜索"].isSelected)

        app.terminate()
        launch(app)
        XCTAssertTrue(editor.waitForExistence(timeout: 25))
        editor.tap()
        for tab in [0, 1, 3] { setTab(tab, visible: false, in: app) }
        XCTAssertFalse(app.switches["navigation.tab.2"].isEnabled)
        app.buttons["navigation.applyTabs"].tap()
        XCTAssertTrue(gear.waitForExistence(timeout: 10))
        XCTAssertEqual(app.tabBars.buttons.count, 1)
        XCTAssertTrue(app.tabBars.buttons["搜索"].isSelected)
        gear.tap()
        XCTAssertTrue(close.waitForExistence(timeout: 8))
        attach(app, "tabs-search-only-settings")
        close.tap()
    }

    func testHiddenSearchOpensFromQuickActionAndCloses() throws {
        continueAfterFailure = false
        let app = configuredApp()
        app.launchEnvironment["PRIMUSE_OPEN_SETTINGS"] = "appearance.tabs"
        launch(app)
        addTeardownBlock { @MainActor in self.restoreHome(app) }
        let editor = app.buttons["navigation.editTabs"]
        XCTAssertTrue(editor.waitForExistence(timeout: 30))
        editor.tap()
        for tab in [0, 1] { setTab(tab, visible: true, in: app) }
        setTab(2, visible: false, in: app)
        setTab(3, visible: false, in: app)
        app.buttons["navigation.applyTabs"].tap()
        app.terminate()
        app.launchEnvironment.removeValue(forKey: "PRIMUSE_OPEN_SETTINGS")
        app.launchEnvironment["PRIMUSE_DEBUG_QUICK_ACTION"] = "com.welape.yuanyin.quick-action.search"
        launch(app)
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 25))
        attach(app, "tabs-hidden-search-editing")
        let cancelSearch = app.buttons.matching(NSPredicate(format: "label IN %@", ["取消", "Cancel", "关闭", "Close"])).firstMatch
        XCTAssertTrue(cancelSearch.waitForExistence(timeout: 5), app.debugDescription)
        cancelSearch.tap()
        let close = app.buttons["navigation.closeHiddenTab"]
        XCTAssertTrue(close.waitForExistence(timeout: 8))
        attach(app, "tabs-hidden-search")
        app.navigationBars["搜索"].buttons["navigation.hiddenSettings"].tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 8))
        close.tap()
        let gear = app.buttons["navigation.hiddenSettings"]
        XCTAssertTrue(gear.waitForExistence(timeout: 5))
        gear.tap()
        XCTAssertTrue(close.waitForExistence(timeout: 8))
        close.tap()
        XCTAssertTrue(app.tabBars.buttons["首页"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.tabBars.buttons["搜索"].exists)
        XCTAssertFalse(app.tabBars.buttons["设置"].exists)
    }

    func testHiddenLibraryStillOpensFromDeepLink() throws {
        continueAfterFailure = false
        let app = configuredApp()
        app.launchEnvironment["PRIMUSE_OPEN_SETTINGS"] = "appearance.tabs"
        launch(app)
        addTeardownBlock { @MainActor in self.restoreHome(app) }
        let editor = app.buttons["navigation.editTabs"]
        XCTAssertTrue(editor.waitForExistence(timeout: 30))
        editor.tap()
        for tab in [0, 2, 3] { setTab(tab, visible: true, in: app) }
        setTab(1, visible: false, in: app)
        app.buttons["navigation.applyTabs"].tap()
        app.terminate()
        app.launchEnvironment.removeValue(forKey: "PRIMUSE_OPEN_SETTINGS")
        app.launchEnvironment["PRIMUSE_OPEN_PAGE"] = "library"
        launch(app)
        let close = app.buttons["navigation.closeHiddenTab"]
        XCTAssertTrue(close.waitForExistence(timeout: 80))
        attach(app, "tabs-hidden-library")
        close.tap()
        XCTAssertTrue(app.tabBars.buttons["首页"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.tabBars.buttons["资料库"].exists)
    }

    private func configuredApp() -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-primuse.hasSeenOnboarding", "YES", "-primuse.iCloudSyncEnabled", "NO",
            "-primuse.playback.autoplayOnLaunch", "NO", "-primuse.navigation.mode.v1", "standard",
            "-primuse.launch.safeModeLatched", "NO",
            "-primuse.launch.consecutiveAborts", "0"]
        app.launchEnvironment["PRIMUSE_NO_NOTIFICATION_PROMPT"] = "1"
        app.launchEnvironment["PRIMUSE_DIAGNOSTIC_LOGGING"] = "off"
        return app
    }

    private func launch(_ app: XCUIApplication) {
        app.launch()
        let previousLaunch = app.alerts["上次启动没有完成"]
        if previousLaunch.waitForExistence(timeout: 2) {
            previousLaunch.buttons["关闭"].tap()
        }
    }

    private func setTab(_ tab: Int, visible: Bool, in app: XCUIApplication) {
        let toggle = app.switches["navigation.tab.\(tab)"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        if (toggle.value as? String == "1") != visible {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        }
        let expected = visible ? "1" : "0"
        let updated = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", expected), object: toggle)
        XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: 3), .completed)
        XCTAssertEqual(toggle.value as? String, expected)
    }

    private func restoreHome(_ app: XCUIApplication) {
        continueAfterFailure = true
        app.terminate()
        app.launchEnvironment.removeValue(forKey: "PRIMUSE_DEBUG_QUICK_ACTION")
        app.launchEnvironment.removeValue(forKey: "PRIMUSE_OPEN_PAGE")
        app.launchEnvironment["PRIMUSE_OPEN_SETTINGS"] = "appearance.tabs"
        launch(app)
        let editor = app.buttons["navigation.editTabs"]
        if editor.waitForExistence(timeout: 25) {
            editor.tap()
            for tab in 0...3 { setTab(tab, visible: true, in: app) }
            app.buttons["navigation.applyTabs"].tap()
        } else {
            XCTFail("Could not restore tab visibility")
        }
        app.terminate()
        app.launchEnvironment.removeValue(forKey: "PRIMUSE_OPEN_SETTINGS")
        launch(app)
        XCTAssertTrue(app.tabBars.buttons["首页"].waitForExistence(timeout: 20))
        XCTAssertEqual(app.tabBars.buttons.count, 4)
        app.tabBars.buttons["首页"].tap()
        XCTAssertTrue(app.tabBars.buttons["首页"].isSelected)
        app.terminate()
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
