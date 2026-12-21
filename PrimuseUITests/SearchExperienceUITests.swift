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
        let app = searchApp(navigationMode: "standard")
        app.launchArguments += [
            "-primuse.search.displayMode.v1", "tabs",
            "-primuse.search.sectionOrder.v1", #""[\"metadata\",\"albums\",\"artists\"]""#,
            "-primuse.search.hiddenSections.v1", #""[]""#
        ]
        app.launch()
        defer { app.terminate() }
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
        let app = searchApp(navigationMode: "standard")
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["search.layout.button"].waitForExistence(timeout: 25))
        app.buttons["search.layout.button"].tap()
        let continuous = app.buttons["连续滚动"]
        let tabs = app.buttons["分类标签"]
        XCTAssertTrue(continuous.waitForExistence(timeout: 5))
        let originallyTabbed = tabs.isSelected
        continuous.tap()
        app.buttons["完成"].tap()
        submitSearch(in: app)
        XCTAssertFalse(app.buttons["search.tab.all"].exists)
        app.buttons["search.layout.button"].tap()
        tabs.tap()
        attach(app, "search-display-mode-settings")
        app.buttons["完成"].tap()
        XCTAssertTrue(app.buttons["search.tab.all"].waitForExistence(timeout: 10))
        app.terminate()
        app.launch()
        submitSearch(in: app)
        XCTAssertTrue(app.buttons["search.tab.all"].waitForExistence(timeout: 15))
        app.buttons["search.layout.button"].tap()
        XCTAssertTrue(tabs.waitForExistence(timeout: 5))
        XCTAssertTrue(tabs.isSelected)
        if !originallyTabbed { continuous.tap() }
        app.buttons["完成"].tap()
    }

    private func submitSearch(in app: XCUIApplication) {
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 25))
        field.tap()
        let query = ProcessInfo.processInfo.environment["PRIMUSE_SEARCH_TEST_QUERY"] ?? "大鱼"
        field.typeText(query + "\n")
        XCTAssertTrue(app.buttons["search.reopen"].waitForExistence(timeout: 10))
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

    private func assertArtistAlbumsExpandInline(collection: String) {
        continueAfterFailure = false
        let app = searchApp(navigationMode: "standard")
        let artist = ProcessInfo.processInfo.environment["PRIMUSE_ARTIST_TEST_NAME"] ?? "王菲"
        app.launchEnvironment["PRIMUSE_OPEN_PAGE"] = "artist:\(artist)"
        app.launch()
        defer { app.terminate() }
        dismissStoredSourceAuthenticationAlerts(in: app)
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
    }

    private func searchApp(navigationMode: String) -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchEnvironment["PRIMUSE_OPEN_PAGE"] = "search"
        app.launchEnvironment["PRIMUSE_DIAGNOSTIC_LOGGING"] = "off"
        app.launchArguments = [
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-primuse.navigation.mode.v1", navigationMode,
            "-primuse.hasSeenOnboarding", "YES",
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
