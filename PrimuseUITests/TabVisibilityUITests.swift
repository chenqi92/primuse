import XCTest

@MainActor
final class TabVisibilityUITests: XCTestCase {
    func testExtraLibraryTabCanBeAddedReplacedAndRemoved() throws {
        continueAfterFailure = false
        let app = configuredApp()
        app.launchArguments += ["-primuse.player.pinsMiniPlayer", "YES", "-primuse.diagnostics.frameRateHUD", "NO",
                                "-primuse.navigation.selectedTab.v1", "3"]
        launch(app)
        let tabs = app.tabBars.buttons
        XCTAssertTrue(tabs["设置"].waitForExistence(timeout: 25))
        try XCTSkipUnless(tabs.count == 4 && tabs["首页"].exists && tabs["资料库"].exists && tabs["搜索"].exists,
                          "需要默认的四个标签")
        openTabEditor(app)
        let toggle = app.switches["navigation.scrollToTop"]
        XCTAssertEqual(toggle.value as? String, "0")
        chooseExtraTab("歌单", in: app)
        setScrollToTop(true, in: app)
        app.buttons["取消"].firstMatch.tap()
        XCTAssertFalse(tabs["歌单"].exists)
        openTabEditor(app)
        XCTAssertEqual(toggle.value as? String, "0")
        chooseExtraTab("歌单", in: app)
        setScrollToTop(true, in: app)
        let done = app.buttons["navigation.applyTabs"]
        addTeardownBlock { @MainActor in
            if (self.testRun?.totalFailureCount ?? 0) > 0 {
                app.terminate()
                self.launch(app)
                self.openTabEditor(app)
                self.chooseExtraTab("已关闭", in: app)
                self.setScrollToTop(false, in: app)
                done.tap()
                tabs["首页"].tap()
            }
        }
        done.tap()
        XCTAssertTrue(tabs["歌单"].waitForExistence(timeout: 8))
        XCTAssertEqual(tabs.count, 5)
        tabs["歌单"].tap()
        XCTAssertTrue(app.navigationBars["歌单"].waitForExistence(timeout: 12))
        XCTAssertTrue(tabs["歌单"].isSelected)
        tabs["资料库"].tap()
        XCTAssertTrue(tabs["资料库"].isSelected)
        tabs["歌单"].tap()
        XCTAssertTrue(app.navigationBars["歌单"].waitForExistence(timeout: 8))
        app.terminate()
        launch(app)
        XCTAssertTrue(tabs["歌单"].waitForExistence(timeout: 25))
        openTabEditor(app)
        XCTAssertEqual(toggle.value as? String, "1")
        chooseExtraTab("专辑", in: app)
        done.tap()
        XCTAssertTrue(tabs["专辑"].waitForExistence(timeout: 8))
        XCTAssertFalse(tabs["歌单"].exists)
        tabs["专辑"].tap()
        XCTAssertTrue(app.navigationBars["专辑"].waitForExistence(timeout: 12))
        openTabEditor(app)
        chooseExtraTab("已关闭", in: app)
        setScrollToTop(false, in: app)
        done.tap()
        XCTAssertTrue(tabs["专辑"].waitForNonExistence(timeout: 8))
        XCTAssertEqual(tabs.count, 4)
        tabs["首页"].tap()
        XCTAssertTrue(tabs["首页"].isSelected)
    }

    func testReselectReturnsFromDetailBeforeScrollingRootToTop() {
        continueAfterFailure = false
        let app = configuredApp()
        app.launchArguments += ["-primuse.navigation.scrollToTopOnReselect", "YES",
                                "-primuse.player.pinsMiniPlayer", "YES", "-primuse.diagnostics.frameRateHUD", "NO",
                                "-primuse.navigation.selectedTab.v1", "3", "-primuse.navigation.hiddenTabs.v1", "0"]
        launch(app)
        let settings = app.tabBars.buttons["设置"]
        let firstRow = app.staticTexts["音乐源管理"].firstMatch
        XCTAssertTrue(firstRow.waitForExistence(timeout: 25))
        XCTAssertTrue(firstRow.isHittable)
        openAppearance(app)
        settings.tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 8))
        XCTAssertFalse(firstRow.exists && firstRow.isHittable)
        app.tabBars.buttons["首页"].tap()
        settings.tap()
        XCTAssertFalse(firstRow.exists && firstRow.isHittable)
        settings.tap()
        XCTAssertTrue(firstRow.wait(for: \.isHittable, toEqual: true, timeout: 6))
        app.tabBars.buttons["首页"].tap()
        XCTAssertTrue(app.tabBars.buttons["首页"].isSelected)
    }

    private func openTabEditor(_ app: XCUIApplication) {
        let editor = app.buttons["navigation.editTabs"]
        if !editor.exists {
            let settings = app.tabBars.buttons["设置"]
            XCTAssertTrue(settings.waitForExistence(timeout: 8))
            if !settings.isSelected { settings.tap() }
            if !editor.waitForExistence(timeout: 2) { openAppearance(app) }
        }
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        editor.tap()
        XCTAssertTrue(app.buttons["navigation.extraTab"].waitForExistence(timeout: 5))
    }

    private func setScrollToTop(_ enabled: Bool, in app: XCUIApplication) {
        let toggle = app.switches["navigation.scrollToTop"]
        if (toggle.value as? String == "1") != enabled {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        }
        XCTAssertEqual(toggle.value as? String, enabled ? "1" : "0")
    }

    private func chooseExtraTab(_ title: String, in app: XCUIApplication) {
        app.buttons["navigation.extraTab"].tap()
        let option = app.buttons[title].firstMatch
        if !option.waitForExistence(timeout: 2), title == "已关闭" {
            app.buttons["专辑"].firstMatch.swipeDown()
        }
        XCTAssertTrue(option.waitForExistence(timeout: 5))
        option.tap()
    }

    func testHomeOnlyMenuReturnsToHomeFromEveryDestination() {
        continueAfterFailure = false
        let app = configuredApp(mode: "homeOnly")
        // 普通模式藏了首页、上次停在资料库，也必须直接显示用户的首页。
        app.launchArguments += ["-primuse.navigation.hiddenTabs.v1", "1", "-primuse.navigation.selectedTab.v1", "1",
                                "-primuse.home.showHero", "NO", "-primuse.diagnostics.frameRateHUD", "NO"]
        launch(app)
        let menu = app.buttons["navigation.homeOnly.menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 30))
        XCTAssertFalse(app.tabBars.firstMatch.exists)
        XCTAssertFalse(app.buttons["minimal.settings"].exists)
        XCTAssertFalse(app.buttons["navigation.hiddenSettings"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["home.spaceFilter"].exists)
        attach(app, "home-only")

        for title in ["编辑首页", "资料库", "搜索", "设置"] {
            openFromHome(title, in: app)
            let close = app.buttons[title == "编辑首页" ? "navigation.homeOnly.finishEditing" : "navigation.closeHiddenTab"]
            switch title {
            case "编辑首页":
                XCTAssertTrue(app.buttons["interfaceEditor.home.customize"].waitForExistence(timeout: 10))
                XCTAssertFalse(app.switches["home.librarySectionTabs.toggle"].exists)
                XCTAssertFalse(app.buttons["home.edit.filterBar"].exists)
            case "搜索":
                XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 10))
                if !close.isHittable {
                    let cancel = app.buttons.matching(NSPredicate(format: "label IN %@", ["取消", "Cancel", "关闭", "Close"])).firstMatch
                    XCTAssertTrue(cancel.waitForExistence(timeout: 5))
                    cancel.tap()
                }
            default:
                XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10))
            }
            XCTAssertTrue(close.waitForExistence(timeout: 10))
            close.tap()
            XCTAssertTrue(close.waitForNonExistence(timeout: 8))
            XCTAssertTrue(menu.waitForExistence(timeout: 8))
            XCTAssertTrue(menu.isHittable)
            XCTAssertFalse(app.tabBars.firstMatch.exists)
        }
    }

    func testHomeOnlyPersistsAndRestoresPreviousNavigation() throws {
        continueAfterFailure = false
        let app = configuredApp(mode: nil)
        app.launchArguments += ["-primuse.navigation.hiddenTabs.v1", "0", "-primuse.navigation.selectedTab.v1", "0",
                                "-primuse.home.showHero", "NO", "-primuse.diagnostics.frameRateHUD", "NO"]
        launch(app)
        let menu = app.buttons["navigation.homeOnly.menu"]
        let minimal = app.buttons["minimal.settings"]
        let standard = app.tabBars.buttons["设置"]
        let startingControl = app.buttons.matching(NSPredicate(
            format: "identifier IN %@ OR label == %@", ["minimal.settings", "navigation.homeOnly.menu"], "设置"
        )).firstMatch
        XCTAssertTrue(startingControl.waitForExistence(timeout: 30))
        guard standard.exists || minimal.exists else {
            throw XCTSkip("需要从标准标签栏或极简模式切换到仅首页")
        }
        let original = minimal.exists ? "极简模式" : "标准模式"
        let entry = minimal.exists ? minimal : standard
        addTeardownBlock { @MainActor in
            if menu.exists && menu.isHittable {
                self.openFromHome("设置", in: app)
                self.chooseNavigationMode(original, in: app)
            }
        }
        entry.tap()
        chooseNavigationMode("仅首页", in: app)
        XCTAssertTrue(menu.waitForExistence(timeout: 12))
        XCTAssertFalse(app.tabBars.firstMatch.exists)
        app.terminate()
        launch(app)
        XCTAssertTrue(menu.waitForExistence(timeout: 30))
        openFromHome("设置", in: app)
        chooseNavigationMode(original, in: app)
        XCTAssertTrue(entry.waitForExistence(timeout: 12))
        XCTAssertFalse(menu.exists)
    }

    private func openFromHome(_ title: String, in app: XCUIApplication) {
        app.buttons["navigation.homeOnly.menu"].tap()
        let action = app.buttons[title].firstMatch
        XCTAssertTrue(action.waitForExistence(timeout: 5))
        action.tap()
    }

    private func openAppearance(_ app: XCUIApplication) {
        let appearance = app.staticTexts["颜色和图标"].firstMatch
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 10))
        for _ in 0..<5 {
            if appearance.exists && appearance.isHittable { break }
            app.collectionViews.firstMatch.swipeUp()
        }
        XCTAssertTrue(appearance.isHittable)
        appearance.tap()
        XCTAssertTrue(app.buttons["navigation.mode"].waitForExistence(timeout: 8))
    }

    private func chooseNavigationMode(_ title: String, in app: XCUIApplication) {
        openAppearance(app)
        let picker = app.buttons["navigation.mode"]
        picker.tap()
        let option = app.buttons[title].firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 5))
        option.tap()
    }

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

    func testSingleTabHidesTheBarAndTheGearBringsItBack() throws {
        continueAfterFailure = false
        let app = configuredApp()
        app.launchEnvironment["PRIMUSE_OPEN_SETTINGS"] = "appearance.tabs"
        launch(app)
        addTeardownBlock { @MainActor in self.restoreHome(app) }
        let editor = app.buttons["navigation.editTabs"]
        let hidesBar = app.switches["navigation.hidesSingleTabBar"]
        let gear = app.buttons["navigation.hiddenSettings"]
        XCTAssertTrue(editor.waitForExistence(timeout: 30))
        editor.tap()
        XCTAssertTrue(hidesBar.waitForExistence(timeout: 5))
        XCTAssertEqual(hidesBar.value as? String, "0")
        for tab in [1, 2, 3] { setTab(tab, visible: false, in: app) }
        setSwitch(hidesBar, on: true)
        app.buttons["navigation.applyTabs"].tap()
        XCTAssertTrue(gear.waitForExistence(timeout: 10))
        XCTAssertFalse(app.tabBars.firstMatch.exists)

        app.terminate()
        app.launchEnvironment.removeValue(forKey: "PRIMUSE_OPEN_SETTINGS")
        launch(app)
        XCTAssertTrue(gear.waitForExistence(timeout: 20))
        XCTAssertFalse(app.tabBars.firstMatch.exists)
        attach(app, "tabs-single-hidden")
        gear.tap()
        openAppearance(app)
        editor.tap()
        XCTAssertTrue(hidesBar.waitForExistence(timeout: 5))
        setSwitch(hidesBar, on: false)
        app.buttons["navigation.applyTabs"].tap()
        let close = app.buttons["navigation.closeHiddenTab"]
        if !close.waitForExistence(timeout: 2) { app.navigationBars.buttons.firstMatch.tap() }
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        close.tap()
        XCTAssertTrue(app.tabBars.buttons["首页"].waitForExistence(timeout: 8))
        XCTAssertEqual(app.tabBars.buttons.count, 1)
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

    private func configuredApp(mode: String? = "standard") -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-primuse.hasSeenOnboarding", "YES", "-primuse.iCloudSyncEnabled", "NO",
            "-primuse.playback.autoplayOnLaunch", "NO",
            "-primuse.launch.safeModeLatched", "NO",
            "-primuse.launch.consecutiveAborts", "0"]
        if let mode { app.launchArguments += ["-primuse.navigation.mode.v1", mode] }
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
        setSwitch(toggle, on: visible)
    }

    private func setSwitch(_ toggle: XCUIElement, on: Bool) {
        if (toggle.value as? String == "1") != on {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        }
        let expected = on ? "1" : "0"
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
            setSwitch(app.switches["navigation.hidesSingleTabBar"], on: false)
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
