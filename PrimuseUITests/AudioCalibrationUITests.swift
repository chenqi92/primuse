import XCTest

final class AudioCalibrationUITests: XCTestCase {
    @MainActor private func catalogSearch(in app: XCUIApplication) -> XCUIElement {
        let field = app.searchFields.firstMatch
        if !field.isHittable {
            let searchButton = app.toolbars.buttons["搜索"].firstMatch
            if searchButton.waitForExistence(timeout: 2), searchButton.isHittable { searchButton.tap() }
        }
        return field
    }

    @MainActor func testFadersAndExpandedParametersShareOneScrollingPage() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["PRIMUSE_EQ_UI_TESTS"] = "1"
        app.launchArguments += ["-eq.promptsOnHeadphoneChange", "YES", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        app.launch()
        defer { app.terminate() }
        let page = app.scrollViews["eq.page.scroll"]
        XCTAssertTrue(page.waitForExistence(timeout: 15))
        let fader = app.descendants(matching: .any).matching(identifier: "eq.band.4").firstMatch
        XCTAssertTrue(fader.isHittable)
        let original = fader.value as? String
        let y = fader.frame.midY
        let mid = fader.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let above = fader.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
        mid.press(forDuration: 0.12, thenDragTo: above)
        XCTAssertNotEqual(fader.value as? String, original)
        XCTAssertEqual(fader.frame.midY, y, accuracy: 5)
        fader.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.83)).tap()
        let tappedGain = fader.value as? String
        XCTAssertTrue(tappedGain?.hasPrefix("-") == true)
        above.press(forDuration: 0.05, thenDragTo: above.withOffset(CGVector(dx: 0, dy: -125)))
        XCTAssertLessThan(fader.frame.midY, y - 20)
        XCTAssertEqual(fader.value as? String, tappedGain)

        let connect = app.buttons["eq.test.connect"]
        if !connect.isHittable { page.swipeDown() }
        connect.tap()
        let confirm = app.buttons["eq.calibration.confirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        page.swipeDown()
        app.buttons["Equalizer APO 参数"].tap()
        let preamp = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Preamp:")).firstMatch
        XCTAssertTrue(preamp.isHittable)
        XCTAssertEqual(page.scrollViews.count, 0)
        let initialY = preamp.frame.midY
        let parameter = preamp.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        parameter.press(forDuration: 0.05, thenDragTo: parameter.withOffset(CGVector(dx: 0, dy: -110)))
        XCTAssertLessThan(preamp.frame.midY, initialY - 30)
        let disconnect = app.buttons["eq.test.disconnect"]
        if !disconnect.isHittable { page.swipeDown() }
        disconnect.tap()
    }

    @MainActor func testHeadphonePresetRowSavesTwoHeadphonesAndSwitchesAfterRelaunch() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["PRIMUSE_EQ_UI_TESTS"] = "1"
        app.launchArguments += ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        defer { app.terminate() }
        let add = app.buttons["eq.headphones.add"]
        let scroll = app.scrollViews["eq.page.scroll"].firstMatch
        /// 点一次并确认选中，另一颗同时取消选中。换曲线会改变上方内容的高度，所以每次点之前都重新露全两颗。
        func select(_ chip: XCUIElement, insteadOf other: XCUIElement) {
            bringFullyIntoView([chip, other], of: scroll, in: app)
            XCTAssertTrue(chip.isEnabled)
            let frame = chip.frame
            chip.tap()
            let deadline = Date.now.addingTimeInterval(3)
            while !(chip.isSelected && !other.isSelected), Date.now < deadline { RunLoop.current.run(until: .now.addingTimeInterval(0.1)) }
            XCTAssertTrue(chip.isSelected && !other.isSelected, "Tapping \(chip.label) at \(frame) did not select only that headphone")
        }
        XCTAssertTrue(scroll.waitForExistence(timeout: 15))
        bringFullyIntoView([add], of: scroll, in: app)
        add.tap()
        app.buttons["eq.headphones.saveCurrent"].tap()
        let name = app.alerts.textFields.firstMatch
        beginEditing(name, in: app)
        name.typeText("Studio A")
        XCTAssertEqual(name.value as? String, "Studio A")
        tapAlertSaveOnce(in: app, evidence: "headphone-name")
        let manual = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
                                                      "eq.headphones.user.", "Studio A")).firstMatch
        let modelID = "autoeq.catalog.1b67e5d54423f50cae480b56"
        let extraModel = app.buttons["eq.calibration.preset.autoeq.catalog.1b0c739262215bd30fc03d71"]
        XCTAssertTrue(extraModel.waitForExistence(timeout: 5))
        extraModel.tap()
        let search = catalogSearch(in: app)
        search.tap()
        search.typeText("HD800S oratory1990")
        let model = app.buttons["eq.calibration.preset." + modelID]
        XCTAssertTrue(model.waitForExistence(timeout: 5))
        model.tap()
        XCTAssertTrue(model.isSelected)
        let done = app.buttons["eq.calibration.library.done"]
        if !done.isHittable { app.toolbars.buttons["关闭"].tap() }
        done.tap()
        let headphones = app.buttons["eq.headphones." + modelID]
        XCTAssertTrue(headphones.waitForExistence(timeout: 5))
        bringFullyIntoView([manual, headphones], of: scroll, in: app)
        XCTAssertGreaterThan(headphones.frame.minY, manual.frame.minY + 10)
        XCTAssertEqual(scroll.scrollViews.count, 0)
        select(manual, insteadOf: headphones)
        XCTAssertTrue(manual.isSelected)
        select(headphones, insteadOf: manual)
        XCTAssertTrue(headphones.isSelected)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "headphone-preset-row"
        attachment.lifetime = .keepAlways
        self.add(attachment)
        app.terminate()
        app.launchEnvironment["PRIMUSE_EQ_TEST_RELAUNCH"] = "1"
        app.launch()
        XCTAssertTrue(scroll.waitForExistence(timeout: 15))
        bringFullyIntoView([manual, headphones], of: scroll, in: app)
        XCTAssertTrue(headphones.exists)
        XCTAssertTrue(headphones.isSelected, "The selected headphone was not kept after relaunch")
        XCTAssertFalse(manual.isSelected)
        select(manual, insteadOf: headphones)
        XCTAssertTrue(manual.isSelected)
    }

    /// 把这几颗按钮整颗滚进导航栏与底部测试按钮之间，停稳后才返回。`isHittable` 只看露没露出一点，
    /// 被底部那排按钮压住、中心落在屏幕边上时照样为真，点下去却点不到，所以这里按整颗的位置判断。
    @MainActor private func bringFullyIntoView(_ elements: [XCUIElement], of scroll: XCUIElement, in app: XCUIApplication) {
        let bar = app.navigationBars.firstMatch, testRow = app.buttons["eq.test.connect"]
        XCTAssertTrue(testRow.waitForExistence(timeout: 5))
        let margin: CGFloat = 8
        let top = max(scroll.frame.minY, bar.exists ? bar.frame.maxY : 0) + margin
        let bottom = min(scroll.frame.maxY, testRow.frame.minY) - margin
        let middle = (top + bottom) / 2
        /// 连续半秒不动才算停稳；还没建出来时返回 nil。
        func settledArea() -> CGRect? {
            let deadline = Date.now.addingTimeInterval(5)
            var previous: [CGRect] = []
            var since = Date.now
            while Date.now < deadline {
                let frames = elements.map { $0.exists ? $0.frame : CGRect.null }
                if frames != previous {
                    previous = frames
                    since = .now
                } else if Date.now.timeIntervalSince(since) >= 0.5 {
                    return frames.contains { $0.isEmpty } ? nil : frames.reduce(CGRect.null) { $0.union($1) }
                }
                RunLoop.current.run(until: .now.addingTimeInterval(0.1))
            }
            return nil
        }
        var area = settledArea()
        for _ in 0..<12 {
            let shift: CGFloat
            if let area {
                if area.minY >= top, area.maxY <= bottom { break }
                shift = area.maxY > bottom ? bottom - area.maxY : top - area.minY
            } else {
                shift = -200
            }
            // 从页面左边的空白处拖，不碰频段推子和按钮；位移太短滚不动，至少拖 40 点。
            let distance = min(max(abs(shift) + 12, 40), (bottom - top) * 0.6) * (shift < 0 ? -1 : 1)
            let start = app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: scroll.frame.minX + 6, dy: middle - distance / 2))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: distance)),
                        withVelocity: .slow, thenHoldForDuration: 0.1)
            area = settledArea()
        }
        let inView = area.map { $0.minY >= top && $0.maxY <= bottom } ?? false
        if !inView {
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = "headphone-chips-not-in-view"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        XCTAssertTrue(inView, "Not fully inside y \(top)...\(bottom): \(area.map { "\($0)" } ?? "missing or still moving")")
        for element in elements { XCTAssertTrue(element.isHittable) }
    }

    @MainActor func testUnknownUSBOutputInMinimalNavigation() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["PRIMUSE_EQ_TEST_USB_OUTPUT"] = "DTC480"
        app.launchArguments += ["-eq.enabled", "YES", "-eq.promptsOnHeadphoneChange", "YES", "-eq.presetId", "jazz",
                                "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                                "-primuse.navigation.mode.v1", "minimal", "-primuse.hasSeenOnboarding", "YES",
                                "-primuse.iCloudSyncEnabled", "NO",
                                "-primuse.launch.consecutiveAborts", "0", "-primuse.launch.safeModeLatched", "NO"]
        app.launch()
        defer { app.terminate() }
        let choose = app.buttons["eq.calibration.change"]
        XCTAssertTrue(choose.waitForExistence(timeout: 12))
        XCTAssertTrue(app.staticTexts["DTC480"].exists)
        choose.tap()
        let search = catalogSearch(in: app)
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        let firstModel = app.buttons["eq.calibration.preset.autoeq.catalog.1b0c739262215bd30fc03d71"]
        XCTAssertTrue(firstModel.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("HD800S oratory1990")
        XCTAssertTrue(app.buttons["eq.calibration.preset.autoeq.catalog.1b67e5d54423f50cae480b56"].waitForExistence(timeout: 5))
        let done = app.buttons["eq.calibration.library.done"]
        if !done.isHittable { app.buttons["关闭"].tap() }
        XCTAssertTrue(done.isHittable)
        done.tap()
        XCTAssertTrue(search.waitForNonExistence(timeout: 3))
        XCTAssertTrue(choose.waitForNonExistence(timeout: 10))
        let cancelSearch = app.buttons["minimal.search.cancel"]
        if cancelSearch.exists { cancelSearch.tap() }
        let homeSearch = app.buttons["minimal.search"]
        XCTAssertTrue(homeSearch.waitForExistence(timeout: 10))
        homeSearch.tap()
        XCTAssertTrue(app.textFields["minimal.search.field"].waitForExistence(timeout: 3))
        cancelSearch.tap()
        XCTAssertTrue(homeSearch.waitForExistence(timeout: 5))
    }

    @MainActor func testMinimalNavigationWithEQOffSkipsCalibrationAfterRelaunch() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["PRIMUSE_EQ_TEST_USB_OUTPUT"] = "DTC480"
        app.launchArguments += ["-eq.enabled", "NO", "-eq.promptsOnHeadphoneChange", "YES", "-primuse.navigation.mode.v1", "minimal",
                                "-primuse.hasSeenOnboarding", "YES", "-primuse.iCloudSyncEnabled", "NO",
                                "-primuse.launch.consecutiveAborts", "0", "-primuse.launch.safeModeLatched", "NO"]
        defer { app.terminate() }
        for _ in 0..<2 {
            app.launch()
            XCTAssertTrue(app.buttons["minimal.search"].waitForExistence(timeout: 12))
            XCTAssertFalse(app.buttons["eq.calibration.change"].exists)
            XCTAssertFalse(app.buttons["eq.calibration.confirm"].exists)
            app.terminate()
        }
    }

    @MainActor func testDecliningCalibrationInPickerSilencesReconnectAndRelaunch() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["PRIMUSE_EQ_UI_TESTS"] = "1"
        app.launchArguments += ["-eq.promptsOnHeadphoneChange", "YES"]
        app.launch()
        defer { app.terminate() }
        let dac = app.buttons["eq.test.dac"]
        XCTAssertTrue(dac.waitForExistence(timeout: 15))
        dac.tap()
        let choose = app.buttons["eq.calibration.change"]
        choose.tap()
        app.buttons["eq.calibration.none"].tap()
        XCTAssertTrue(choose.waitForNonExistence(timeout: 3))
        app.buttons["eq.test.disconnect"].tap()
        dac.tap()
        XCTAssertFalse(choose.exists)
        XCTAssertFalse(app.buttons["eq.calibration.confirm"].exists)
        app.buttons["eq.test.disconnect"].tap()
        app.terminate()
        app.launchEnvironment["PRIMUSE_EQ_TEST_RELAUNCH"] = "1"
        app.launch()
        XCTAssertTrue(dac.waitForExistence(timeout: 15))
        dac.tap()
        XCTAssertFalse(choose.exists)
        XCTAssertFalse(app.buttons["eq.calibration.confirm"].exists)
        app.buttons["eq.test.disconnect"].tap()
    }

    @MainActor func testConfirmationAtAccessibilityTextSize() {
        let app = XCUIApplication()
        app.launchEnvironment["PRIMUSE_EQ_UI_TESTS"] = "1"
        app.launchArguments += ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        defer { app.terminate() }
        let sony = app.buttons["eq.test.connect"]
        XCTAssertTrue(sony.waitForExistence(timeout: 30))
        let toggle = app.switches["eq.calibration.promptOnChange"]
        XCTAssertEqual(toggle.value as? String, "0")
        toggle.tap()
        sony.tap()
        let confirm = app.buttons["eq.calibration.confirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 3))
        let change = app.buttons["eq.calibration.change"]
        XCTAssertTrue(change.isHittable && confirm.isHittable)
        let banner = XCTAttachment(screenshot: app.screenshot())
        banner.name = "accessibility-calibration-prompt"
        banner.lifetime = .keepAlways
        add(banner)
        confirm.tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 3))
        app.buttons["eq.test.disconnect"].tap()
        XCTAssertTrue(change.waitForExistence(timeout: 3))
    }

    @MainActor func testFullCatalogSearchSelectionAndDeviceRecall() throws {
        let app = XCUIApplication()
        app.launchEnvironment["PRIMUSE_EQ_UI_TESTS"] = "1"
        app.launchArguments += ["-eq.promptsOnHeadphoneChange", "YES", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        defer { app.terminate() }
        let dac = app.buttons["eq.test.dac"]
        XCTAssertTrue(dac.waitForExistence(timeout: 30))
        dac.tap()
        app.buttons["eq.calibration.change"].tap()
        let search = catalogSearch(in: app)
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap(); search.typeText("HD800S oratory1990")
        let profile = app.buttons["eq.calibration.preset.autoeq.catalog.1b67e5d54423f50cae480b56"]
        XCTAssertTrue(profile.waitForExistence(timeout: 5))
        let catalog = XCTAttachment(screenshot: app.screenshot())
        catalog.name = "complete-catalog-search"
        catalog.lifetime = .keepAlways
        add(catalog)
        profile.tap()
        XCTAssertTrue(app.staticTexts["Sennheiser HD 800 S"].firstMatch.waitForExistence(timeout: 3))
        app.buttons["eq.test.disconnect"].tap()
        dac.tap()
        XCTAssertTrue(app.buttons["eq.calibration.confirm"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Sennheiser HD 800 S"].firstMatch.exists)
        app.buttons["eq.calibration.confirm"].tap()
        app.buttons["eq.test.disconnect"].tap()
    }

    @MainActor func testAutomaticAcceptanceAndDACImport() throws {
        let app = XCUIApplication()
        app.launchEnvironment["PRIMUSE_EQ_UI_TESTS"] = "1"
        app.launchArguments += ["-eq.promptsOnHeadphoneChange", "YES", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        defer { app.terminate() }
        let connect = app.buttons["eq.test.connect"]
        XCTAssertTrue(connect.waitForExistence(timeout: 30))
        connect.tap()
        let confirm = app.buttons["eq.calibration.confirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 3))
        let prompt = XCTAttachment(screenshot: app.screenshot())
        prompt.name = "automatic-calibration-prompt"
        prompt.lifetime = .keepAlways
        add(prompt)
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 9))
        XCTAssertTrue(app.staticTexts["Sony WH-1000XM5"].firstMatch.exists)
        app.buttons["eq.test.disconnect"].tap()
        app.buttons["eq.test.dac"].tap()
        app.buttons["eq.calibration.change"].tap()
        XCTAssertTrue(app.navigationBars["耳机与音响"].waitForExistence(timeout: 3))
        app.buttons["导入均衡器"].tap()
        app.buttons["粘贴文本"].tap()
        let name = app.textFields["预设名称"]
        XCTAssertTrue(name.waitForExistence(timeout: 3))
        let form = XCTAttachment(screenshot: app.screenshot())
        form.name = "calibration-import-form"
        form.lifetime = .keepAlways
        add(form)
        name.tap(); name.typeText("Living room")
        let text = app.textViews["Equalizer APO 参数"]
        text.tap(); text.typeText("Preamp: -6 dB\nFilter 1: ON PK Fc 3500 Hz Gain -4 dB Q 2.5")
        app.buttons["应用"].tap()
        XCTAssertTrue(app.staticTexts["Living room"].firstMatch.waitForExistence(timeout: 3))
        app.buttons["eq.calibration.library"].tap()
        let search = catalogSearch(in: app)
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        search.tap(); search.typeText("EA500LM")
        let row = app.buttons["eq.calibration.preset.autoeq.simgot.audio.ea500lm.black.nozzle"]
        XCTAssertTrue(row.waitForExistence(timeout: 3))
        let catalog = XCTAttachment(screenshot: app.screenshot())
        catalog.name = "ea500lm-catalog"
        catalog.lifetime = .keepAlways
        add(catalog)
        let alternatives = app.buttons["eq.calibration.sources.autoeq.simgot.audio.ea500lm.black.nozzle"]
        XCTAssertTrue(alternatives.exists)
        let harpo = app.buttons["eq.calibration.preset.autoeq.catalog.4797500ba88ba49ebecfa26c"]
        XCTAssertFalse(harpo.exists)
        alternatives.tap()
        XCTAssertTrue(harpo.waitForExistence(timeout: 3))
        harpo.tap()
        XCTAssertTrue(app.staticTexts["Simgot Audio EA500LM (black nozzle)"].firstMatch.waitForExistence(timeout: 3))
        app.buttons["eq.test.disconnect"].tap()
        XCTAssertFalse(app.buttons["eq.calibration.confirm"].exists)
        app.buttons["eq.test.dac"].tap()
        app.buttons["eq.calibration.change"].tap()
        let reopenedSearch = catalogSearch(in: app)
        reopenedSearch.tap(); reopenedSearch.typeText("EA500LM black")
        XCTAssertTrue(harpo.waitForExistence(timeout: 3))
        XCTAssertFalse(row.exists)
        harpo.tap()
        app.buttons["eq.test.disconnect"].tap()
    }
}
