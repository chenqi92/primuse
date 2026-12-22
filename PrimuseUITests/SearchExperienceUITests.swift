import XCTest

@MainActor
final class SearchExperienceUITests: XCTestCase {
    func testRecentSearchChipsExpandCollapseAndSubmitWithoutTyping() throws {
        continueAfterFailure = false
        let app = searchApp(navigationMode: "standard")
        let terms = ["Harbor", "Aria", "After the Rain", "Autumn River", "Moonlight",
                     "The Long Way Around the Lake", "Morning on the Coast", "Far Away",
                     "Through the Pines", "Echoes of the Sea", "The Last Train", "December"]
        let history = "(" + terms.map { "\"\($0)\"" }.joined(separator: ",") + ")"
        app.launchArguments += ["-search_recent_queries", history]
        app.launch()
        defer { app.terminate() }
        dismissStoredSourceAuthenticationAlerts(in: app)
        let chips = app.buttons.matching(identifier: "search.history.item")
        let toggle = app.buttons["search.history.toggle"]
        XCTAssertTrue(chips.firstMatch.waitForExistence(timeout: 25))
        guard app.frame.width < 500 else { throw XCTSkip("Requires a compact search column") }
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        let visible = chips.count
        XCTAssertLessThan(visible, terms.count)
        XCTAssertEqual(Set(chips.allElementsBoundByIndex.map { $0.frame.minY.rounded() }).count, 3)
        attach(app, "search-suggestions")
        toggle.tap()
        XCTAssertTrue(chips.element(boundBy: terms.count - 1).waitForExistence(timeout: 3))
        XCTAssertEqual(chips.allElementsBoundByIndex.map(\.label), terms)
        toggle.tap()
        XCTAssertTrue(chips.element(boundBy: visible).waitForNonExistence(timeout: 3))
        chips.firstMatch.press(forDuration: 1)
        XCTAssertTrue(app.buttons["删除"].waitForExistence(timeout: 3))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.2)).tap()
        XCTAssertTrue(app.buttons["删除"].waitForNonExistence(timeout: 3))
        chips.firstMatch.tap()
        let result = app.buttons["search.reopen"]
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        XCTAssertTrue(result.label.contains("Harbor"))
        XCTAssertFalse(chips.firstMatch.exists)
        XCTAssertFalse(app.buttons["search.artist.item"].exists)
        XCTAssertFalse(app.keyboards.firstMatch.exists)
    }

    func testCategoryTabsFilterResultsAndKeepSavedOrder() {
        continueAfterFailure = false
        let app = resultsApp()
        app.launchArguments += [
            "-primuse.search.displayMode.v1", "tabs",
            "-primuse.search.sectionOrder.v1", #""[\"metadata\",\"albums\",\"artists\"]""#,
            "-primuse.search.hiddenSections.v1", #""[]""#
        ]
        app.launch()
        defer { app.terminate() }
        dismissStoredSourceAuthenticationAlerts(in: app)
        submitSearch(in: app)
        let songs = app.buttons["search.tab.metadata"]
        let albums = app.buttons["search.tab.albums"]
        XCTAssertTrue(songs.waitForExistence(timeout: 15))
        XCTAssertTrue(albums.exists)
        XCTAssertEqual(songs.label, "歌曲")
        XCTAssertLessThan(songs.frame.minX, albums.frame.minX)
        songs.tap()
        XCTAssertTrue(songs.isSelected)
        let songMenu = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'song.actions.' AND label == '更多操作'")).firstMatch
        XCTAssertTrue(songMenu.waitForExistence(timeout: 5))
        let albumMenu = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'search.album.more.'")).firstMatch
        XCTAssertFalse(albumMenu.exists)
        XCTAssertFalse(app.staticTexts["标题 / 艺术家 / 专辑"].exists)
        attach(app, "search-tabs-songs")
        albums.tap()
        XCTAssertTrue(albums.isSelected)
        XCTAssertTrue(albumMenu.waitForExistence(timeout: 5))
        XCTAssertFalse(songMenu.exists)
        attach(app, "search-tabs-albums")
        app.buttons["search.tab.all"].tap()
        XCTAssertTrue(albumMenu.waitForExistence(timeout: 5))
        XCTAssertTrue(songMenu.waitForExistence(timeout: 5))
        attach(app, "search-tabs-all")
    }

    func testDisplayModeSwitchPersistsAcrossLaunches() {
        continueAfterFailure = false
        let app = resultsApp()
        app.launch()
        defer { app.terminate() }
        dismissStoredSourceAuthenticationAlerts(in: app)
        XCTAssertTrue(app.buttons["search.layout.button"].waitForExistence(timeout: 25))
        app.buttons["search.layout.button"].tap()
        let continuous = app.buttons["连续滚动"]
        let tabs = app.buttons["分类标签"]
        XCTAssertTrue(continuous.waitForExistence(timeout: 5))
        let originallyTabbed = tabs.isSelected
        // 先换成另一种再换回来：只点已经选中的那一颗，证明不了控件有反应。
        chooseDisplayMode(originallyTabbed ? continuous : tabs, in: app, stage: "before search, first sheet")
        app.buttons["search.layout.button"].tap()
        chooseDisplayMode(originallyTabbed ? tabs : continuous, in: app, stage: "before search, second sheet")
        if originallyTabbed {
            app.buttons["search.layout.button"].tap()
            chooseDisplayMode(continuous, in: app, stage: "before search, third sheet")
        }
        submitSearch(in: app)
        XCTAssertTrue(app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'search.album.more.' OR identifier BEGINSWITH 'song.actions.'"
        )).firstMatch.waitForExistence(timeout: 15), "Results must be on screen before checking that tabs are absent")
        XCTAssertFalse(app.buttons["search.tab.all"].exists)
        app.buttons["search.layout.button"].tap()
        chooseDisplayMode(tabs, in: app, stage: "after search", evidence: "search-display-mode-settings")
        XCTAssertTrue(app.buttons["search.tab.all"].waitForExistence(timeout: 10))
        app.terminate()
        app.launch()
        dismissStoredSourceAuthenticationAlerts(in: app)
        submitSearch(in: app)
        XCTAssertTrue(app.buttons["search.tab.all"].waitForExistence(timeout: 15))
        app.buttons["search.layout.button"].tap()
        XCTAssertTrue(tabs.waitForExistence(timeout: 5))
        XCTAssertTrue(tabs.isSelected)
        chooseDisplayMode(originallyTabbed ? tabs : continuous, in: app, stage: "restoring after relaunch")
    }

    /// 结果分块的拖动把手仍能排序，关掉面板再打开顺序还在；最后拖回原样。
    func testResultSectionsReorderByHandleAndKeepTheirOrder() throws {
        continueAfterFailure = false
        let app = resultsApp()
        app.launch()
        defer { app.terminate() }
        dismissStoredSourceAuthenticationAlerts(in: app)
        let open = app.buttons["search.layout.button"]
        XCTAssertTrue(open.waitForExistence(timeout: 25))
        open.tap()
        waitUntilSettled(app.buttons["连续滚动"])
        // 开关自己的文字是空的，按每一块的标识或显示的名字找行；只取屏幕上点得到的。
        let titles = ["albums": "专辑", "artists": "艺术家", "metadata": "歌曲", "path": "路径匹配", "lyrics": "歌词命中"]
        func rowY(_ section: String) -> CGFloat? {
            let matches = app.descendants(matching: .any).matching(NSPredicate(
                format: "identifier == %@ OR label == %@", "search.layout.section." + section, titles[section] ?? section
            ))
            return matches.allElementsBoundByIndex.first { $0.exists && $0.isHittable }?.frame.midY
        }
        let rows = titles.keys.compactMap { section in rowY(section).map { (section: section, y: $0) } }.sorted { $0.y < $1.y }
        guard rows.count >= 2 else {
            attach(app, "search-section-rows-missing")
            add(XCTAttachment(string: app.debugDescription))
            return XCTFail("Need two visible section rows, found \(rows.map(\.section))")
        }
        let first = rows[0].section, second = rows[1].section
        func dragBelow(_ upper: String, _ lower: String) throws {
            let start = try XCTUnwrap(rowY(upper), "\(upper) is not visible")
            let distance = try XCTUnwrap(rowY(lower), "\(lower) is not visible") - start
            // 把手在行尾，402 点宽的屏幕上中心在 x 355。
            let handle = app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: app.frame.maxX - 47, dy: start))
            handle.press(forDuration: 0.3, thenDragTo: handle.withOffset(CGVector(dx: 0, dy: distance * 1.3)),
                         withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        func assertOrder(_ upper: String, above lower: String, _ message: String) {
            func isOrdered() -> Bool {
                guard let top = rowY(upper), let bottom = rowY(lower) else { return false }
                return top < bottom
            }
            let deadline = Date.now.addingTimeInterval(4)
            var ordered = isOrdered()
            while !ordered, Date.now < deadline {
                RunLoop.current.run(until: .now.addingTimeInterval(0.2))
                ordered = isOrdered()
            }
            if !ordered { attach(app, "search-sections-order-failed") }
            XCTAssertTrue(ordered, message)
        }
        try dragBelow(first, second)
        assertOrder(second, above: first, "Dragging the handle did not move \(first) below \(second)")
        attach(app, "search-sections-reordered")
        app.buttons["完成"].tap()
        XCTAssertTrue(app.buttons["连续滚动"].waitForNonExistence(timeout: 5))
        open.tap()
        waitUntilSettled(app.buttons["连续滚动"])
        assertOrder(second, above: first, "The new order was not kept")
        try dragBelow(second, first)
        assertOrder(first, above: second, "The original order was not restored")
        app.buttons["完成"].tap()
    }

    /// 面板升起途中取到的位置会过时，点下去落在别处。等它停稳再点，只点一次，并确认真的选上、面板真的收起。
    private func chooseDisplayMode(_ option: XCUIElement, in app: XCUIApplication, stage: String, evidence: String? = nil) {
        let frame = waitUntilSettled(option)
        option.tap()
        if !waitUntilSelected(option) {
            let title = option.label
            attach(app, "search-display-mode-not-selected")
            add(XCTAttachment(string: app.debugDescription))
            let keyboard = app.keyboards.firstMatch.exists
            XCTFail("The tap at \(frame) did not select \(title) (\(stage)); keyboard=\(keyboard); \(ignoredTapEvidence(title, in: app))")
        }
        if let evidence { attach(app, evidence) }
        app.buttons["完成"].tap()
        XCTAssertTrue(option.waitForNonExistence(timeout: 5), "The display mode sheet did not close")
    }

    /// 只在已经判定失败之后取证，结果不影响成败：同一张表里另一颗分段控件有没有反应；重开 App 后那一项是否其实
    /// 已经存下。前者分清是不是整张表都收不到点击，后者分清是点击没送到，还是存了但界面没跟着刷新。
    private func ignoredTapEvidence(_ title: String, in app: XCUIApplication) -> String {
        let clear = app.buttons["每次清空"], resume = app.buttons["保留上次搜索"]
        var behavior = "not hittable"
        if clear.exists, resume.exists, clear.isHittable, resume.isHittable {
            let original = clear.isSelected ? clear : resume
            let other = clear.isSelected ? resume : clear
            other.tap()
            let responded = waitUntilSelected(other)
            behavior = responded ? "responds" : "ignored"
            attach(app, "search-behavior-probe")
            // 界面没跟着变时也可能已经写进去了，两种情况都点回原来那一项。
            original.tap()
        }
        // 同一张表里的开关有没有反应：也没有就是整张表收不到点击，有就只是分段控件的问题。点完点回去。
        behavior += ", toggle=" + toggleEvidence(in: app)
        app.buttons["完成"].tap()
        app.terminate()
        app.launch()
        dismissStoredSourceAuthenticationAlerts(in: app)
        let open = app.buttons["search.layout.button"]
        guard open.waitForExistence(timeout: 25) else { return "other segmented control=\(behavior); stored=unknown" }
        open.tap()
        let option = app.buttons[title]
        guard option.waitForExistence(timeout: 5) else { return "other segmented control=\(behavior); stored=unknown" }
        attach(app, "search-display-mode-after-relaunch")
        return "other segmented control=\(behavior); selected after relaunch=\(option.isSelected)"
    }

    private func toggleEvidence(in app: XCUIApplication) -> String {
        let list = app.collectionViews.allElementsBoundByIndex.last.map { "\($0.frame)" } ?? "none"
        guard let toggle = app.switches.allElementsBoundByIndex.first(where: { $0.exists && $0.isHittable && $0.isEnabled }) else {
            return "not hittable, list=\(list)"
        }
        let before = toggle.value as? String
        func tapSwitch() {
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: toggle.frame.maxX - 25, dy: toggle.frame.midY)).tap()
            RunLoop.current.run(until: .now.addingTimeInterval(1))
        }
        tapSwitch()
        let changed = (toggle.value as? String) != before
        attach(app, "search-toggle-probe")
        if changed { tapSwitch() }
        return "\(changed ? "responds" : "ignored"), list=\(list)"
    }

    private func waitUntilSelected(_ option: XCUIElement) -> Bool {
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in option.isSelected }, object: nil)
        return XCTWaiter.wait(for: [selected], timeout: 3) == .completed
    }

    @discardableResult
    private func waitUntilSettled(_ option: XCUIElement) -> CGRect {
        XCTAssertTrue(option.waitForExistence(timeout: 5))
        let deadline = Date.now.addingTimeInterval(8)
        var previous = CGRect.null
        var settled = false
        while !settled, Date.now < deadline {
            let frame = option.frame
            settled = frame == previous && option.isHittable
            previous = frame
            if !settled { RunLoop.current.run(until: .now.addingTimeInterval(0.1)) }
        }
        XCTAssertTrue(settled, "The display mode control never settled")
        return previous
    }

    /// 默认搜独立的样例曲库（一首歌、一张专辑「Geometry」），不靠本机曲库里恰好有什么；
    /// 给了 `PRIMUSE_SEARCH_TEST_QUERY` 就照旧在本机曲库里搜那个词。
    private func resultsApp() -> XCUIApplication {
        let app = searchApp(navigationMode: "standard")
        if ProcessInfo.processInfo.environment["PRIMUSE_SEARCH_TEST_QUERY"] == nil {
            app.launchEnvironment["PRIMUSE_VISUAL_EVIDENCE"] = "nowPlayingTransition"
            app.launchEnvironment["PRIMUSE_EVIDENCE_MINI_PLAYER"] = "1"
            // 样例曲库只换掉曲库，音乐源还是本机的：关掉服务器与 Apple Music 搜索，不向任何账号发请求。
            app.launchArguments += [
                "-primuse.playback.autoplayOnLaunch", "NO",
                "-primuse.search.serverSearchEnabled.v1", "NO", "-primuse.search.serverSearchSourceOverrides.v1", "",
                "-primuse.appleMusic.catalogSearchEnabled", "NO"
            ]
        }
        return app
    }

    private func submitSearch(in app: XCUIApplication) {
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 25))
        field.tap()
        let query = ProcessInfo.processInfo.environment["PRIMUSE_SEARCH_TEST_QUERY"] ?? "Geometry"
        field.typeText(query + "\n")
        let submitted = app.buttons["search.reopen"]
        XCTAssertTrue(submitted.waitForExistence(timeout: 10))
        XCTAssertTrue(submitted.label.contains(query), "The submitted query was lost: \(submitted.label)")
    }

    func testAlbumMoreIncludesPlayAllAndSongMoreKeepsFullMenu() throws {
        continueAfterFailure = false
        let app = searchApp(navigationMode: "standard")
        app.launch()
        defer { app.terminate() }
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 25))
        field.tap()
        let query = ProcessInfo.processInfo.environment["PRIMUSE_SEARCH_TEST_QUERY"] ?? "大鱼"
        field.typeText(query + "\n")
        let albumMenu = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'search.album.more.'")).firstMatch
        guard albumMenu.waitForExistence(timeout: 10) else {
            throw XCTSkip("Import an album and song matching PRIMUSE_SEARCH_TEST_QUERY to run the menu regression")
        }
        albumMenu.tap()
        XCTAssertTrue(app.buttons["全部播放"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["编辑"].exists)
        attach(app, "search-album-full-actions")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.15)).tap()

        let songMenu = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'song.actions.' AND label == '更多操作'")).firstMatch
        for _ in 0..<5 where !songMenu.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(songMenu.isHittable)
        songMenu.tap()
        attach(app, "search-song-original-actions")
        XCTAssertTrue(app.buttons["编辑"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["分享"].exists)
        XCTAssertTrue(app.buttons["歌曲信息"].exists)
        app.buttons["编辑"].tap()
        attach(app, "search-song-original-edit-actions")
        XCTAssertTrue(app.buttons["编辑标签"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["编辑歌词"].exists)
    }

    func testSettingsSearchIsVisibleAboveListAndFindsSettings() {
        continueAfterFailure = false
        let app = searchApp(navigationMode: "standard")
        app.launchEnvironment["PRIMUSE_OPEN_PAGE"] = "settings"
        app.launch()
        defer { app.terminate() }
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 25))
        XCTAssertGreaterThan(field.frame.width, app.frame.width * 0.7)
        attach(app, "settings-search-above-list")
        field.tap()
        field.typeText("锁屏没歌词")
        let result = app.buttons["settings.result.lyrics.lockScreen"]
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        attach(app, "settings-search-results")
    }

    func testMinimalControlsSearchOpensMusicLyricsAndCarPlaySeparately() {
        continueAfterFailure = false
        let app = searchApp(navigationMode: "standard")
        app.launchEnvironment["PRIMUSE_OPEN_PAGE"] = "settings"
        app.launchEnvironment["PRIMUSE_NO_NOTIFICATION_PROMPT"] = "1"
        app.launch()
        defer { app.terminate() }

        let field = app.searchFields.firstMatch
        let music = app.buttons["settings.result.player.lyrics.minimalControls"]
        let carPlay = app.buttons["settings.result.carplay.minimal"]
        func search() {
            XCTAssertTrue(field.waitForExistence(timeout: 25))
            field.tap()
            field.typeText("精简播放控件")
            XCTAssertTrue(music.waitForExistence(timeout: 8))
            XCTAssertTrue(carPlay.waitForExistence(timeout: 5))
        }
        search()
        XCTAssertLessThan(music.frame.minY, carPlay.frame.minY)
        XCTAssertTrue(music.label.contains("音乐 › 歌词"))
        XCTAssertTrue(carPlay.label.contains("CarPlay"))
        music.tap()
        let toggle = app.switches["player.lyrics.minimalControls"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 8))
        XCTAssertTrue(toggle.isHittable)

        app.navigationBars.buttons.element(boundBy: 0).tap()
        search()
        carPlay.tap()
        let options = app.descendants(matching: .any)["carplay.playbackOptions"].firstMatch
        XCTAssertTrue(options.waitForExistence(timeout: 8))
        app.buttons["完成"].firstMatch.tap()
        XCTAssertTrue(options.waitForNonExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
    }

    func testKaraokeCacheSearchOpensStorageWithoutClearingSongs() {
        continueAfterFailure = false
        let app = searchApp(navigationMode: "standard")
        app.launchEnvironment["PRIMUSE_OPEN_PAGE"] = "settings"
        app.launch()
        defer { app.terminate() }

        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 30))
        field.tap()
        field.typeText("karaoke")
        let result = app.buttons["settings.result.storage.clearKaraokeCache"]
        XCTAssertTrue(result.waitForExistence(timeout: 8))
        result.tap()

        XCTAssertTrue(app.navigationBars["存储管理"].waitForExistence(timeout: 8))
        let clear = app.buttons["settings.storage.karaokeCache"]
        XCTAssertTrue(clear.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["AI 分离缓存"].exists)
        attach(app, "storage-karaoke-cache")
        if clear.isEnabled {
            clear.tap()
            let alert = app.alerts["AI 分离缓存"]
            XCTAssertTrue(alert.waitForExistence(timeout: 5))
            XCTAssertTrue(alert.buttons["清除缓存"].exists)
            alert.buttons["取消"].tap()
            XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
            XCTAssertTrue(clear.isEnabled)
        }
    }

    func testKaraokeModelSearchOpensItsOwnStorageRow() {
        continueAfterFailure = false
        let app = searchApp(navigationMode: "standard")
        app.launchEnvironment["PRIMUSE_OPEN_PAGE"] = "settings"
        app.launch()
        defer { app.terminate() }
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 30))
        field.tap()
        field.typeText("卸载模型")
        let result = app.buttons["settings.result.storage.removeKaraokeModel"]
        XCTAssertTrue(result.waitForExistence(timeout: 8))
        result.tap()
        XCTAssertTrue(app.navigationBars["存储管理"].waitForExistence(timeout: 8))
        let remove = app.buttons["settings.storage.karaokeModel"]
        XCTAssertTrue(remove.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["AI 分离模型"].exists)
        XCTAssertTrue(app.buttons["settings.storage.karaokeCache"].exists)
        if remove.isEnabled {
            remove.tap()
            let alert = app.alerts["AI 分离模型"]
            XCTAssertTrue(alert.waitForExistence(timeout: 5))
            XCTAssertTrue(alert.buttons["删除 AI 模型"].exists)
            alert.buttons["取消"].tap()
            XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        } else {
            XCTAssertTrue(app.staticTexts["未下载"].waitForExistence(timeout: 5))
        }
        attach(app, "storage-karaoke-model")
    }

    func testSettingsSearchReturnsToStableRoot() {
        verifySettingsSearchReturn(navigationMode: "standard")
    }

    func testMinimalSettingsSearchReturnsToStableRoot() {
        verifySettingsSearchReturn(navigationMode: "minimal")
    }

    private func verifySettingsSearchReturn(navigationMode: String) {
        continueAfterFailure = false
        let app = searchApp(navigationMode: navigationMode)
        app.launchEnvironment["PRIMUSE_OPEN_PAGE"] = "settings"
        addTeardownBlock { @MainActor in
            app.terminate()
            app.launchEnvironment.removeValue(forKey: "PRIMUSE_OPEN_PAGE")
            app.launchArguments += ["-primuse.navigation.mode.v1", "standard", "-primuse.navigation.selectedTab.v1", "0"]
            app.launch()
            let home = app.tabBars.buttons["首页"]
            if home.waitForExistence(timeout: 20) { home.tap() }
            XCTAssertTrue(app.buttons["home.spaceFilter.music"].waitForExistence(timeout: 15))
            app.terminate()
        }
        app.launch()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 90))
        let rootFieldFrame = field.frame
        let results = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'settings.result.'"))

        for (index, query) in ["封面", "歌词"].enumerated() {
            field.tap()
            field.typeText(query)
            let result = results.firstMatch
            XCTAssertTrue(result.waitForExistence(timeout: 5))
            result.tap()
            XCTAssertTrue(field.waitForNonExistence(timeout: 5))
            XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
            attach(app, "settings-\(navigationMode)-search-detail-\(index)")

            if index == 0 {
                app.navigationBars.buttons.element(boundBy: 0).tap()
            } else {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
                    .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)))
            }

            XCTAssertTrue(field.waitForExistence(timeout: 5))
            XCTAssertEqual(results.count, 0)
            XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
            XCTAssertNotEqual(field.value as? String, query)
            XCTAssertEqual(field.frame.minY, rootFieldFrame.minY, accuracy: 1)
            XCTAssertEqual(field.frame.height, rootFieldFrame.height, accuracy: 1)
            attach(app, "settings-\(navigationMode)-search-return-\(index)")
        }
    }

    func testStandardSearchSubmissionKeepsQueryAndCanResumeEditing() {
        continueAfterFailure = false
        let app = searchApp(navigationMode: "standard")
        app.launch()
        dismissStoredSourceAuthenticationAlerts(in: app)
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 25))
        field.tap()
        field.typeText("晚风\n")
        let collapsed = app.buttons["search.reopen"]
        XCTAssertTrue(collapsed.waitForExistence(timeout: 5))
        XCTAssertTrue(collapsed.label.contains("晚风"))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertFalse(field.exists)
        attach(app, "search-standard-submitted")
        collapsed.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, "晚风")
        attach(app, "search-standard-reopened")
    }

    func testMinimalSearchReopensWithTheChosenBehavior() {
        continueAfterFailure = false
        let term = "QZ90177"
        for mode in ["resume", "clear"] {
            let app = searchApp(navigationMode: "minimal")
            app.launchArguments += ["-primuse.search.reopenBehavior.v1", mode]
            app.launchEnvironment["PRIMUSE_OPEN_PAGE"] = "search:" + term
            app.launch()
            defer { app.terminate() }
            dismissStoredSourceAuthenticationAlerts(in: app)
            let field = app.textFields["minimal.search.field"]
            let noMatches = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", term)).firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 25))
            XCTAssertTrue(noMatches.waitForExistence(timeout: 15))
            XCTAssertEqual(field.value as? String, term)
            app.buttons["search.layout.button"].tap()
            let choice = app.buttons[mode == "resume" ? "保留上次搜索" : "每次清空"]
            XCTAssertTrue(choice.waitForExistence(timeout: 5))
            XCTAssertTrue(choice.isSelected)
            XCTAssertTrue(app.staticTexts["结果排序与显示"].exists)
            app.buttons["完成"].tap()
            app.buttons["minimal.search.cancel"].tap()
            XCTAssertTrue(app.buttons["minimal.search"].waitForExistence(timeout: 5))
            app.buttons["minimal.search"].tap()
            XCTAssertTrue(field.waitForExistence(timeout: 5))
            if mode == "resume" {
                XCTAssertEqual(field.value as? String, term)
                XCTAssertTrue(noMatches.waitForExistence(timeout: 10))
            } else {
                XCTAssertTrue(field.value as? String == field.placeholderValue || (field.value as? String ?? "").isEmpty)
                XCTAssertFalse(noMatches.exists)
            }
            app.buttons["minimal.search.cancel"].tap()
            XCTAssertTrue(app.buttons["minimal.search"].waitForExistence(timeout: 5))
        }
    }

    func testMinimalSearchSubmissionKeepsQueryAndCanResumeEditing() {
        continueAfterFailure = false
        let app = searchApp(navigationMode: "minimal")
        app.launch()
        // 极简顶栏点搜索后换成输入框；提交只收起键盘，输入框和查询都留在顶栏上。
        let field = app.textFields["minimal.search.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 25))
        field.tap()
        field.typeText("晚风\n")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, "晚风")
        attach(app, "search-minimal-submitted")
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, "晚风")
        attach(app, "search-minimal-reopened")
        app.buttons["minimal.search.cancel"].tap()
        XCTAssertTrue(app.buttons["minimal.search"].waitForExistence(timeout: 5))
    }

    func testArtistAlbumsExpandInlineAndStayExpandedAfterOpeningAlbum() {
        assertArtistAlbumsExpandInline(collection: "albums")
    }

    func testArtistAppearsOnAlbumsExpandInlineAndStayExpandedAfterOpeningAlbum() {
        assertArtistAlbumsExpandInline(collection: "appearsOn")
    }

    /// 默认用独立的样例曲库：一位艺人有六张自己的专辑，在另外四位艺人的专辑里各客串一首。
    /// 给了 `PRIMUSE_ARTIST_TEST_NAME` 就在本机曲库里用那位艺人跑。
    private func assertArtistAlbumsExpandInline(collection: String) {
        continueAfterFailure = false
        let app = searchApp(navigationMode: "standard")
        let artist = ProcessInfo.processInfo.environment["PRIMUSE_ARTIST_TEST_NAME"]
        let fixtureEntry = app.buttons["locationFixture.artist"]
        if let artist {
            app.launchEnvironment["PRIMUSE_OPEN_PAGE"] = "artist:\(artist)"
        } else {
            app.launchEnvironment["PRIMUSE_OPEN_PAGE"] = nil
            app.launchEnvironment["PRIMUSE_VISUAL_EVIDENCE"] = "songLocation"
            app.launchEnvironment["PRIMUSE_LOCATION_PAGE"] = "artistAlbums"
            // 本机存过的区块先后与显隐不带进来。
            app.launchArguments += ["-primuse.artist.pageSections.v1", ""]
        }
        app.launch()
        defer { app.terminate() }
        if artist == nil {
            XCTAssertTrue(fixtureEntry.waitForExistence(timeout: 30), app.debugDescription)
            fixtureEntry.tap()
        } else {
            dismissStoredSourceAuthenticationAlerts(in: app)
        }
        let launchAlert = app.alerts["上次启动没有完成"]
        if launchAlert.exists {
            launchAlert.buttons["关闭"].tap()
            XCTAssertTrue(launchAlert.waitForNonExistence(timeout: 5))
        }
        let artistMenu = app.buttons["artistDetail.more"]
        XCTAssertTrue(artistMenu.waitForExistence(timeout: 30))
        let seeAll = app.buttons["artist.albums.\(collection).seeAll"]
        let collapse = app.buttons["artist.albums.\(collection).collapse"]
        for _ in 0..<8 where !seeAll.isHittable { app.swipeUp() }
        XCTAssertTrue(seeAll.isHittable)
        let navigationButtons = app.navigationBars.buttons.allElementsBoundByIndex.map(\.identifier)
        seeAll.tap()
        XCTAssertTrue(seeAll.waitForNonExistence(timeout: 5))
        XCTAssertTrue(collapse.waitForExistence(timeout: 5))
        XCTAssertEqual(collapse.label, "收起")
        XCTAssertTrue(artistMenu.exists, "Expanding albums must keep the artist page open")
        XCTAssertEqual(app.navigationBars.buttons.allElementsBoundByIndex.map(\.identifier), navigationButtons)
        let albums = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "artist.album."))
        XCTAssertTrue(albums.firstMatch.waitForExistence(timeout: 5))
        attach(app, "artist-albums-\(collection)-expanded-inline")

        let firstAlbum = albums.firstMatch
        if artist == nil {
            let title = collection == "albums" ? "Solo Record" : "Host Record"
            XCTAssertTrue(firstAlbum.label.contains(title), "Wrong shelf: \(firstAlbum.label)")
        }
        for _ in 0..<4 where !firstAlbum.isHittable { app.swipeUp() }
        XCTAssertTrue(firstAlbum.isHittable)
        XCTAssertLessThan(firstAlbum.frame.width, 150, "Expanded album cards should remain compact")
        if collection == "albums" {
            let thirdAlbum = albums.element(boundBy: 2)
            XCTAssertTrue(thirdAlbum.exists)
            XCTAssertEqual(firstAlbum.frame.minY, thirdAlbum.frame.minY, accuracy: 1,
                           "A standard iPhone should fit three album cards per row")
        }
        firstAlbum.tap()
        XCTAssertTrue(artistMenu.waitForNonExistence(timeout: 5))
        let back = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(artistMenu.waitForExistence(timeout: 5))
        XCTAssertFalse(seeAll.exists)
        XCTAssertTrue(collapse.exists)
        XCTAssertTrue(albums.firstMatch.exists)
        for _ in 0..<8 where !collapse.isHittable { app.swipeDown() }
        XCTAssertTrue(collapse.isHittable)
        collapse.tap()
        XCTAssertTrue(seeAll.waitForExistence(timeout: 5))
        XCTAssertTrue(collapse.waitForNonExistence(timeout: 5))
        XCTAssertTrue(albums.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertTrue(artistMenu.exists)
        attach(app, "artist-albums-\(collection)-collapsed")
        seeAll.tap()
        XCTAssertTrue(collapse.waitForExistence(timeout: 5))
        XCTAssertTrue(albums.firstMatch.waitForExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(artistMenu.waitForNonExistence(timeout: 5))
        if artist == nil { XCTAssertTrue(fixtureEntry.waitForExistence(timeout: 5)) }
    }

    private func searchApp(navigationMode: String) -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchEnvironment["PRIMUSE_OPEN_PAGE"] = "search"
        app.launchEnvironment["PRIMUSE_DIAGNOSTIC_LOGGING"] = "off"
        app.launchEnvironment["PRIMUSE_NO_NOTIFICATION_PROMPT"] = "1"
        app.launchArguments = [
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-primuse.navigation.mode.v1", navigationMode,
            "-primuse.hasSeenOnboarding", "YES", "-primuse.iCloudSyncEnabled", "NO",
            "-primuse.launch.consecutiveAborts", "0",
            "-primuse.launch.safeModeLatched", "NO"
        ]
        return app
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
