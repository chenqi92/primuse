import XCTest

@MainActor
final class RadioHomeUITests: XCTestCase {
    private func launchRadio(layout: String = "cover", managing: Bool = false) throws -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchEnvironment["PRIMUSE_VISUAL_EVIDENCE"] = "libraryDetail"
        app.launchEnvironment["PRIMUSE_EVIDENCE_SET"] = "radio"
        if managing { app.launchEnvironment["PRIMUSE_DEBUG_EDIT"] = "radio" }
        app.launchEnvironment["PRIMUSE_RADIO_TEST_PORT"] = ProcessInfo.processInfo.environment["PRIMUSE_RADIO_TEST_PORT"]
        app.launchEnvironment["PRIMUSE_NO_NOTIFICATION_PROMPT"] = "1"
        let picks = #"{"order":"recent","pinnedIDs":["test-radio-3","test-radio-5","test-radio-2"]}"#
        app.launchArguments = [
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-primuse.hasSeenOnboarding", "YES", "-primuse.iCloudSyncEnabled", "NO",
            "-primuse.launch.consecutiveAborts", "0", "-primuse.launch.safeModeLatched", "NO",
            "-primuse.launch.backgroundLaunchRepairDone", "NO", "-radio.layoutMode", layout,
            "-primuse.home.filter", "radio", "-primuse.home.showRadio", "YES",
            "-primuse.home.radioSpotlight.v1", String(decoding: try JSONEncoder().encode(picks), as: UTF8.self)
        ]
        addTeardownBlock { @MainActor in
            if app.state != .notRunning { app.terminate() }
        }
        app.launch()
        XCTAssertTrue(app.buttons["下一个电台"].waitForExistence(timeout: 30))
        return app
    }

    func testArrowsStartSelectedStationsAndWrapAfterRecencyChanges() throws {
        let app = try launchRadio()
        let transport = app.staticTexts["radioFixture.transport"]
        let checkPlayback = app.launchEnvironment["PRIMUSE_RADIO_TEST_PORT"] != nil
        for (direction, number) in [("下", 5), ("下", 2), ("下", 3), ("上", 2)] {
            app.buttons["\(direction)一个电台"].tap()
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                transport.label == "test-radio-\(number)" && (!checkPlayback || transport.value as? String == "playing")
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 10), .completed)
            print("Radio after \(direction) → \(transport.label), \(transport.value as? String ?? "")")
        }
        if checkPlayback {
            app.buttons["停止"].firstMatch.tap()
            let stopped = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 'idle'"), object: transport)
            XCTAssertEqual(XCTWaiter.wait(for: [stopped], timeout: 5), .completed)
        }
    }

    func testRadioFiltersScrollWithContentAndAllowClearingEmptyIntersection() throws {
        for (layout, managing) in [("cover", false), ("list", false), ("list", true)] {
            let app = try launchRadio(layout: layout, managing: managing)
            app.buttons["管理 · 42"].firstMatch.tap()
            if managing { XCTAssertTrue(app.buttons["完成"].firstMatch.waitForExistence(timeout: 8)) }
            let east = app.buttons["East, 30"].firstMatch
            let talk = app.buttons["Talk, 12"].firstMatch
            XCTAssertTrue(east.waitForExistence(timeout: 10))
            XCTAssertTrue(talk.isHittable)
            print("Radio filters \(layout) managing=\(managing) height=\(talk.frame.maxY - east.frame.minY)")
            XCTAssertLessThan(talk.frame.maxY - east.frame.minY, app.frame.height / 5)
            for chip in [east, talk] {
                XCTAssertGreaterThanOrEqual(chip.frame.height, 44)
            }
            XCTAssertLessThanOrEqual(east.frame.maxY, talk.frame.minY + 1)
            let before = XCTAttachment(screenshot: app.screenshot())
            before.name = "radio-\(layout)-\(managing ? "manage" : "browse")"
            before.lifetime = .keepAlways
            add(before)
            let lower = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
            let upper = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
            lower.press(forDuration: 0.05, thenDragTo: upper, withVelocity: .slow, thenHoldForDuration: 0.2)
            XCTAssertFalse(east.exists && east.isHittable)
            XCTAssertFalse(talk.exists && talk.isHittable)
            if layout == "cover" {
                let scrolled = XCTAttachment(screenshot: app.screenshot())
                scrolled.name = "radio-cover-scrolled"
                scrolled.lifetime = .keepAlways
                add(scrolled)
            }
            upper.press(forDuration: 0.05, thenDragTo: lower, withVelocity: .fast, thenHoldForDuration: 0)
            XCTAssertTrue(east.waitForExistence(timeout: 5))
            XCTAssertTrue(east.isHittable)
            east.tap()
            talk.tap()
            let clear = app.buttons["清除筛选"]
            XCTAssertTrue(clear.waitForExistence(timeout: 5))
            clear.tap()
            XCTAssertTrue(clear.waitForNonExistence(timeout: 5))
            XCTAssertFalse(east.isSelected)
            app.terminate()
        }
    }
}

/// 极简导航「音乐」分类横滑翻页：起手落在卡片、歌曲行上也要能翻（取证页 `sectionSwipe` 是 4000 首带流派的假曲库）。
@MainActor
final class LibrarySectionSwipeUITests: XCTestCase {
    private func launchGroupedPlaylists() throws -> XCUIApplication {
        let grouping = #"{"groups":[{"id":"empty","name":"Empty Shelf"},{"id":"smart","name":"Smart Shelf"}],"memberships":{"smart:location-smart":"smart"}}"#
        return launch(page: "playlists", extraArguments: [
            "-primuse.fixture.playlistGroups", String(decoding: try JSONEncoder().encode(grouping), as: UTF8.self)
        ])
    }

    func testPlaylistGroupLongPressReordersOnlyOnDone() throws {
        let app = try launchGroupedPlaylists()
        let empty = app.buttons["playlistGroup.toggle.empty"]
        let smart = app.buttons["playlistGroup.toggle.smart"]
        let member = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Location Smart")).firstMatch
        XCTAssertTrue(smart.waitForExistence(timeout: 10))
        smart.tap()
        XCTAssertTrue(member.waitForExistence(timeout: 5))

        for action in ["取消", "完成"] {
            smart.press(forDuration: 0.9)
            let first = app.cells.containing(.staticText, identifier: "playlistGroup.order.empty").firstMatch
            let second = app.cells.containing(.staticText, identifier: "playlistGroup.order.smart").firstMatch
            XCTAssertTrue(second.waitForExistence(timeout: 10))
            XCTAssertLessThan(first.frame.midY, second.frame.midY)
            let handle = second.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5))
            let destination = first.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.3))
            handle.press(forDuration: 0.4, thenDragTo: destination, withVelocity: .slow, thenHoldForDuration: 0.4)
            XCTAssertLessThan(second.frame.midY, first.frame.midY)
            app.buttons[action].firstMatch.tap()
            XCTAssertTrue(second.waitForNonExistence(timeout: 5))
            XCTAssertTrue(member.waitForExistence(timeout: 5))
            XCTAssertEqual(smart.frame.midY < empty.frame.midY, action == "完成")
        }
    }

    func testPlaylistGroupDisclosureAndPlayAllMenu() throws {
        let app = try launchGroupedPlaylists()
        let emptyGroup = app.buttons["playlistGroup.toggle.empty"]
        let smartGroup = app.buttons["playlistGroup.toggle.smart"]
        let emptyRow = app.staticTexts["没有歌单"].firstMatch
        let smartRow = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Location Smart")).firstMatch
        XCTAssertTrue(smartGroup.waitForExistence(timeout: 10))
        XCTAssertFalse(emptyRow.exists)
        XCTAssertFalse(smartRow.exists)
        // 依次点击分组标题名、中间空白处、右侧箭头，确认整行各区域都能展开与收起分组。
        smartGroup.coordinate(withNormalizedOffset: CGVector(dx: 0.18, dy: 0.5)).tap()
        XCTAssertTrue(smartRow.waitForExistence(timeout: 5))
        XCTAssertFalse(emptyRow.exists)

        emptyGroup.coordinate(withNormalizedOffset: CGVector(dx: 0.58, dy: 0.5)).tap()
        XCTAssertTrue(emptyRow.waitForExistence(timeout: 5))
        XCTAssertFalse(smartRow.exists)
        smartGroup.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        XCTAssertTrue(smartRow.waitForExistence(timeout: 5))
        XCTAssertFalse(emptyRow.exists)
        smartGroup.coordinate(withNormalizedOffset: CGVector(dx: 0.58, dy: 0.5)).tap()
        XCTAssertTrue(smartRow.waitForNonExistence(timeout: 5))

        smartGroup.coordinate(withNormalizedOffset: CGVector(dx: 0.18, dy: 0.5)).tap()
        XCTAssertTrue(smartRow.waitForExistence(timeout: 5))
        app.buttons["playlistGroup.more.smart"].tap()
        let playAll = app.buttons["全部播放"]
        XCTAssertTrue(playAll.waitForExistence(timeout: 5))
        XCTAssertTrue(playAll.isEnabled)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)).tap()
        XCTAssertTrue(playAll.waitForNonExistence(timeout: 5))
        XCTAssertTrue(smartRow.exists, "Tapping the independent menu button must preserve group expansion")
        assertActive(app, "playlists")
        XCTAssertTrue(smartGroup.isHittable)
    }

    func testPlaylistCoversGridShowsThreeColumnsInsideExpandedGroup() throws {
        let grouping = #"{"groups":[{"id":"shelf","name":"Cover Shelf"}],"memberships":{}}"#
        let app = launch(page: "playlists", extraArguments: [
            "-primuse.fixture.playlistGroups", String(decoding: try JSONEncoder().encode(grouping), as: UTF8.self),
            "-primuse.fixture.playlistDisplayMode", "covers",
            "-primuse.fixture.extraPlaylists", "4",
            "-primuse.fixture.extraPlaylistsGroupID", "shelf"
        ])
        let groupToggle = app.buttons["playlistGroup.toggle.shelf"]
        XCTAssertTrue(groupToggle.waitForExistence(timeout: 15))
        let card1 = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Grid Shelf 1")).firstMatch
        XCTAssertFalse(card1.exists)

        // 点击分组标题空白区域展开分组，验证组内歌单按每行 3 列排布（新建歌单按最近创建倒序：4、3、2 在首行，1 换行到第二行）。
        groupToggle.coordinate(withNormalizedOffset: CGVector(dx: 0.62, dy: 0.5)).tap()
        XCTAssertTrue(card1.waitForExistence(timeout: 5))
        let card2 = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Grid Shelf 2")).firstMatch
        let card3 = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Grid Shelf 3")).firstMatch
        let card4 = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Grid Shelf 4")).firstMatch
        XCTAssertTrue(card2.exists && card3.exists && card4.exists)

        let f4 = card4.frame
        let f3 = card3.frame
        let f2 = card2.frame
        let f1 = card1.frame
        XCTAssertLessThan(abs(f4.minY - f3.minY), CGFloat(4))
        XCTAssertLessThan(abs(f3.minY - f2.minY), CGFloat(4))
        XCTAssertLessThan(f4.minX, f3.minX)
        XCTAssertLessThan(f3.minX, f2.minX)
        XCTAssertGreaterThan(f1.minY, f4.maxY)
    }

    func testDragStartingOnGenreCardSwitchesSection() {
        let app = launch(page: "genres")
        // 流派按名字排，第一排是 Ambient、Blues：取屏幕上看得见的卡片，往回从左边那张起手，往后从右边那张起手。
        let left = app.buttons["Ambient"].firstMatch
        XCTAssertTrue(left.waitForExistence(timeout: 30))
        drag(app, from: app.buttons["Blues"].firstMatch, by: -230)
        XCTAssertTrue(app.staticTexts["sectionSwipe.active"].label == "genres", "Genres is the last category")
        drag(app, from: left, by: 230)
        assertActive(app, "songs", "A drag that starts on a genre card must page to the previous category")
    }

    func testDragStartingOnSongRowSwitchesSection() {
        let app = launch(page: "songs")
        let row = middleSongRow(app)
        drag(app, from: row, by: -230)
        assertActive(app, "genres", "A drag that starts on a song row must page to the next category")
        let card = app.buttons["Ambient"].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        drag(app, from: card, by: 230)
        assertActive(app, "songs")
        drag(app, from: middleSongRow(app), by: 230)
        assertActive(app, "favorites", "A rightward drag on a song row must page back as well")
    }

    func testRowLongPressStillOffersQueueActions() {
        let app = launch(page: "songs")
        middleSongRow(app).press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["加入播放队列"].firstMatch.waitForExistence(timeout: 5),
                      "Queue actions stay in the row menu when swipes page between categories")
    }

    func testSongRowSwipePreferenceControlsBothDirections() throws {
        for enabled in [false, true] {
            let app = launch(page: "songs", extraArguments: [
                "-primuse.library.sectionSwipe.v1", "NO",
                "-primuse.library.songRowSwipeActions", enabled ? "YES" : "NO"
            ])
            var previousRowID: String?
            for (distance, title) in [(CGFloat(105), "下一首播放"), (CGFloat(-105), "加入播放队列")] {
                let row = middleSongRow(app, excluding: previousRowID)
                previousRowID = row.identifier
                let frame = row.frame
                drag(app, from: row, by: distance)
                let area = CGRect(x: distance > 0 ? frame.minX : frame.maxX - 115,
                                  y: frame.minY, width: 115, height: frame.height)
                try assertRevealedAction(title, in: area, app: app, visible: enabled)
            }
            if !enabled {
                middleSongRow(app).press(forDuration: 1.2)
                XCTAssertTrue(app.buttons["加入播放队列"].firstMatch.waitForExistence(timeout: 5))
            }
            app.terminate()
        }
    }

    private func launch(page: String, extraArguments: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchEnvironment["PRIMUSE_VISUAL_EVIDENCE"] = "sectionSwipe"
        app.launchEnvironment["PRIMUSE_DIAGNOSTIC_LOGGING"] = "off"
        app.launchEnvironment["PRIMUSE_NO_NOTIFICATION_PROMPT"] = "1"
        let hidden = ["recommendations", "playlists", "artists", "albums", "folders", "releaseDate", "statistics"]
            .filter { $0 != page }
        app.launchArguments = [
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-primuse.hasSeenOnboarding", "YES", "-primuse.iCloudSyncEnabled", "NO",
            "-primuse.notifyLongTasks", "NO", "-primuse.launch.consecutiveAborts", "0",
            "-primuse.launch.safeModeLatched", "NO", "-primuse.launch.backgroundLaunchRepairDone", "NO",
            "-primuse.navigation.libraryPage.v1", "section:\(page)",
            "-primuse.library.sectionOrder.v1", "",
            "-primuse.library.hiddenSections.v1",
            String(decoding: try! JSONEncoder().encode(String(decoding: try! JSONEncoder().encode(hidden), as: UTF8.self)), as: UTF8.self),
            "-songListAppearance", "list", "-library.songBrowseMode", "flat", "-library.songFilter.v1", "all"
        ]
        app.launchArguments += extraArguments.isEmpty ? ["-primuse.library.sectionSwipe.v1", "YES"] : extraArguments
        addTeardownBlock { @MainActor in
            guard app.state != .notRunning else { return }
            if self.testRun?.hasSucceeded == false {
                let shot = XCTAttachment(screenshot: app.screenshot())
                shot.name = "section-swipe-failure"
                shot.lifetime = .keepAlways
                self.add(shot)
            }
            app.terminate()
        }
        app.launch()
        assertActive(app, page, timeout: 90)
        return app
    }

    private func middleSongRow(_ app: XCUIApplication, excluding previousRowID: String? = nil) -> XCUIElement {
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "songRow."))
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 60))
        let screen = app.frame
        for index in 0..<min(20, rows.count) {
            let row = rows.element(boundBy: index)
            let frame = row.frame
            if row.identifier != previousRowID, frame.width > screen.width / 2, frame.minY > screen.height * 0.4,
               frame.maxY < screen.height * 0.75, row.isHittable {
                return rows.matching(identifier: row.identifier).firstMatch
            }
        }
        XCTFail("No song row in the middle of the screen")
        return rows.firstMatch
    }

    private func drag(_ app: XCUIElement, from element: XCUIElement, by distance: CGFloat) {
        let frame = element.frame
        let screen = app.frame
        let startX = distance > 0 ? max(screen.minX + 60, frame.midX - distance / 2) : min(screen.maxX - 80, frame.midX - distance / 2)
        let start = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: startX - screen.minX, dy: frame.midY - screen.minY))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: distance, dy: 0)),
                    withVelocity: .default, thenHoldForDuration: 0)
    }

    private func assertActive(_ app: XCUIApplication, _ section: String, _ message: String = "",
                              timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line) {
        let label = app.staticTexts["sectionSwipe.active"]
        let matched = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            label.exists && label.label == section
        }, object: nil)
        let result = XCTWaiter.wait(for: [matched], timeout: timeout)
        XCTAssertEqual(result, .completed, "\(message) (now: \(label.exists ? label.label : "missing"))", file: file, line: line)
    }
}
