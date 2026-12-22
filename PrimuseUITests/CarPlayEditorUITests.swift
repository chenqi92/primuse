import XCTest

@MainActor
final class CarPlayEditorUITests: XCTestCase {
    func testPlaybackSideButtonsPreviewAndPersistSeparatelyForMusicAndBooks() throws {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchEnvironment = ["PRIMUSE_CARPLAY_UI_TESTS": "1", "PRIMUSE_CARPLAY_RESET": "1",
                                 "PRIMUSE_DIAGNOSTIC_LOGGING": "off", "PRIMUSE_NO_NOTIFICATION_PROMPT": "1"]
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        defer { app.terminate() }
        func openPlayback() {
            app.launch()
            XCTAssertTrue(app.buttons["carplay.actions"].waitForExistence(timeout: 20))
            app.buttons["carplay.actions"].tap()
            app.buttons["carplay.playbackSettings"].tap()
            XCTAssertTrue(app.segmentedControls["carplay.transport.content"].waitForExistence(timeout: 5))
        }
        func choose(_ side: String, _ title: String) {
            app.descendants(matching: .any)["carplay.transport." + side].firstMatch.tap()
            let choice = app.buttons[title].firstMatch
            XCTAssertTrue(choice.waitForExistence(timeout: 3))
            choice.tap()
            checkPreview(side, title)
        }
        func checkPreview(_ side: String, _ title: String) {
            let image = app.images["carplay.preview." + side]
            XCTAssertTrue(image.wait(for: \.label, toEqual: title, timeout: 3))
        }

        openPlayback()
        choose("backward", "上一首")
        choose("forward", "快进 45 秒")
        app.segmentedControls["carplay.transport.content"].buttons["有声书"].tap()
        choose("backward", "快退 30 秒")
        choose("forward", "下一章")
        attach(app, "CarPlay-book-transport")
        app.buttons["完成"].firstMatch.tap()
        XCTAssertTrue(app.buttons["carplay.actions"].waitForExistence(timeout: 5))
        app.terminate()
        app.launchEnvironment["PRIMUSE_CARPLAY_RESET"] = nil
        openPlayback()
        checkPreview("backward", "上一首")
        checkPreview("forward", "快进 45 秒")
        app.segmentedControls["carplay.transport.content"].buttons["有声书"].tap()
        checkPreview("backward", "快退 30 秒")
        checkPreview("forward", "下一章")
        choose("backward", "上一集")
        checkPreview("forward", "下一章")
        app.buttons["完成"].firstMatch.tap()
    }

    func testPodcastRadioAndHomeShortcutPreferencesSurviveRelaunch() throws {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchEnvironment = ["PRIMUSE_CARPLAY_UI_TESTS": "1", "PRIMUSE_CARPLAY_RESET": "1",
                                 "PRIMUSE_DIAGNOSTIC_LOGGING": "off", "PRIMUSE_NO_NOTIFICATION_PROMPT": "1"]
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        defer { app.terminate() }
        let kinds = app.segmentedControls["carplay.transport.content"]
        let next = app.descendants(matching: .any)["carplay.transport.forward"].firstMatch
        let radio = app.switches["carplay.shortcut.radio"].firstMatch
        let book = app.switches["carplay.shortcut.spokenWord"].firstMatch
        let music = app.switches["carplay.shortcut.music"].firstMatch
        func shortcuts() {
            app.launch()
            let home = app.buttons["carplay.previewTab.tab.home"]
            XCTAssertTrue(home.waitForExistence(timeout: 20))
            home.tap()
            let module = app.buttons["carplay.module.legacy.shortcuts"]
            XCTAssertTrue(module.waitForExistence(timeout: 5))
            module.tap()
            XCTAssertTrue(radio.waitForExistence(timeout: 5))
        }
        func openButtons() {
            app.buttons["完成"].firstMatch.tap()
            app.buttons["carplay.actions"].tap()
            app.buttons["carplay.playbackSettings"].tap()
            XCTAssertTrue(kinds.waitForExistence(timeout: 5))
            kinds.buttons["播客"].tap()
        }
        shortcuts()
        XCTAssertEqual(radio.value as? String, "1")
        radio.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(radio.value as? String, "0")
        app.buttons["carplay.moveShortcut.spokenWord"].tap()
        app.buttons["上移"].firstMatch.tap()
        XCTAssertLessThan(book.frame.midY, music.frame.midY)
        attach(app, "CarPlay-home-spaces")
        openButtons()
        XCTAssertTrue(app.images["carplay.preview.forward"].wait(for: \.label, toEqual: "快进 30 秒", timeout: 3))
        next.tap()
        app.buttons["下一集"].firstMatch.tap()
        XCTAssertTrue(app.images["carplay.preview.forward"].wait(for: \.label, toEqual: "下一集", timeout: 3))
        attach(app, "CarPlay-podcast")
        kinds.buttons["电台"].tap()
        XCTAssertFalse(next.exists)
        XCTAssertTrue(app.images["carplay.preview.forward"].wait(for: \.label, toEqual: "下一个电台", timeout: 3))
        XCTAssertTrue(app.buttons["carplay.button.favoriteStation"].waitForExistence(timeout: 3))
        app.buttons["carplay.button.favoriteStation"].tap()
        app.buttons["删除"].firstMatch.tap()
        XCTAssertFalse(app.buttons["carplay.button.favoriteStation"].exists)
        attach(app, "CarPlay-radio")
        app.buttons["完成"].firstMatch.tap()
        XCTAssertTrue(app.buttons["carplay.actions"].waitForExistence(timeout: 5))
        app.terminate()
        app.launchEnvironment["PRIMUSE_CARPLAY_RESET"] = nil
        shortcuts()
        XCTAssertLessThan(book.frame.midY, music.frame.midY)
        XCTAssertEqual(radio.value as? String, "0")
        openButtons()
        XCTAssertTrue(app.images["carplay.preview.forward"].wait(for: \.label, toEqual: "下一集", timeout: 3))
        kinds.buttons["电台"].tap()
        XCTAssertFalse(app.buttons["carplay.button.favoriteStation"].exists)
        XCTAssertTrue(app.buttons["carplay.button.stationList"].exists)
        app.buttons["完成"].firstMatch.tap()
    }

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
            let list = app.descendants(matching: .any)["carplay.playbackOptions"].firstMatch
            XCTAssertTrue(list.waitForExistence(timeout: 5))
            reveal(app.descendants(matching: .any)["carplay.lyricsPosition"].firstMatch, in: list)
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
        XCTAssertTrue(shortcuts.waitForNonExistence(timeout: 5), "The removed module must leave the list")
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
        XCTAssertTrue(radio.waitForNonExistence(timeout: 5), "The removed menu must leave the list")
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
            let viewAll = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "查看全部")).firstMatch
            XCTAssertTrue(viewAll.waitForExistence(timeout: 20), app.debugDescription)
            viewAll.tap()
            let list = app.scrollViews["spokenWord.continue.all"]
            XCTAssertTrue(list.waitForExistence(timeout: 5))
            XCTAssertTrue(app.navigationBars["继续收听"].exists)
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
        // 滑块停下 1.6 秒就淡出，也不再接手指：位置趁它露着时记下来，拖之前先滚一小段列表让它重新露出来。
        let initialThumbFrame = thumb.frame
        XCTAssertGreaterThanOrEqual(initialThumbFrame.width, 44)
        XCTAssertGreaterThanOrEqual(initialThumbFrame.height, 56)
        let initialThumbCenter = initialThumbFrame.midY
        let listFrame = list.frame
        var thumbFrame = initialThumbFrame
        attach(app, "chapters-compact-top")

        let origin = app.coordinate(withNormalizedOffset: .zero)
        func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            origin.withOffset(CGVector(dx: x, dy: y))
        }
        func drag(to fraction: CGFloat) {
            // 滚的这一小段会让滑块挪开一两点，拖到两头时多拖一截，确保真的到头。
            let overshoot: CGFloat = fraction == 0 ? -20 : (fraction == 1 ? 20 : 0)
            let target = point(initialThumbFrame.midX, initialThumbCenter
                + (listFrame.maxY - 40 - initialThumbCenter) * fraction + overshoot)
            let grip = point(thumbFrame.midX, thumbFrame.midY)
            let nudge: CGFloat = fraction == 0 ? 120 : -120
            let nudgeStart = point(listFrame.minX + listFrame.width * 0.3, listFrame.midY)
            nudgeStart.press(forDuration: 0.05, thenDragTo: nudgeStart.withOffset(CGVector(dx: 0, dy: nudge)),
                             withVelocity: .default, thenHoldForDuration: 0.1)
            grip.press(forDuration: 0.05, thenDragTo: target, withVelocity: .slow, thenHoldForDuration: 0.1)
            XCTAssertTrue(thumb.exists, "The handle stays visible right after a drag")
            thumbFrame = thumb.frame
        }
        func visibleChapters() -> [XCUIElement] {
            app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'spokenWord.chapter.'"))
                .allElementsBoundByIndex.filter { $0.isHittable && $0.frame.intersects(listFrame) }
        }

        drag(to: 0.5)
        let middle = visibleChapters()
        XCTAssertTrue(middle.contains { Int($0.identifier.split(separator: ".").last ?? "0").map { (450...550).contains($0) } ?? false },
                      middle.map(\.identifier).joined(separator: ", "))
        XCTAssertGreaterThan(thumbFrame.midY, listFrame.minY + listFrame.height * 0.4)
        XCTAssertLessThan(thumbFrame.midY, listFrame.minY + listFrame.height * 0.6)
        attach(app, "chapters-drag-middle")

        drag(to: 1)
        XCTAssertTrue(app.buttons["spokenWord.chapter.1000"].isHittable)
        attach(app, "chapters-drag-end")
        let selected = app.staticTexts["spokenWord.selectedChapter"]
        let selectedBeforeTap = selected.label
        drag(to: 0)

        // A tap on the handle must not unexpectedly jump away from the current rows.
        point(thumbFrame.midX, thumbFrame.midY).tap()
        XCTAssertEqual(thumbFrame.midY, initialThumbCenter, accuracy: 1)
        XCTAssertTrue(app.buttons["spokenWord.chapter.1"].isHittable)
        XCTAssertEqual(selected.label, selectedBeforeTap, "The tap must land on the handle, not on a row")
        let chapter = app.buttons["spokenWord.chapter.3"]
        XCTAssertLessThanOrEqual(chapter.frame.height, 49)
        chapter.tap()
        XCTAssertEqual(selected.label, "chapter-3")
        list.swipeUp(velocity: .slow)
        XCTAssertTrue(thumb.exists, "Scrolling reveals the handle")
        XCTAssertGreaterThan(thumb.frame.minY, thumbFrame.minY)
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
        let listStyle = menuItem("carplay.style.list", "清单式", in: app)
        menuItem("carplay.style.wall", "卡墙式", in: app)
        menuItem("carplay.style.capsules", "胶囊式", in: app)
        menuItem("carplay.styles", "CarPlay 样式", in: app)
        XCTAssertFalse(app.buttons["carplay.undo"].exists)
        XCTAssertFalse(app.buttons["carplay.redo"].exists)
        listStyle.tap()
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
        beginEditing(field, in: app)
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 2) + "全部音乐")
        saveName("全部音乐", in: alert, of: app)
        // 关掉之前先确认这一次已经改上，分清是没改成还是没存下来。
        let renamed = app.buttons["carplay.editTab." + songID]
        XCTAssertTrue(renamed.wait(for: \.label, toEqual: "全部音乐", timeout: 3), "Save closed the alert but the menu is still \(renamed.label)")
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
        menuItem("carplay.style.capsules", "胶囊式", in: app).tap()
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
        // 快捷入口的播放开关排在布局与数量之前，小屏上要往下滚才露出来。
        let inspector = app.collectionViews["carplay.inspector"]
        XCTAssertTrue(inspector.waitForExistence(timeout: 3))
        let grid = app.buttons["carplay.layout.3"]
        reveal(grid, in: inspector)
        grid.tap()
        let slider = app.sliders["carplay.itemLimit"]
        reveal(slider, in: inspector)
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
        menuItem("carplay.styles", "CarPlay 样式", in: app).tap()
        let wall = app.buttons["carplay.preset.wall"]
        XCTAssertTrue(wall.waitForExistence(timeout: 3))
        wall.tap()
        attach(app, "CarPlay-style-library-device")
        wall.tap()
        app.buttons["carplay.actions"].tap()
        let wallStyle = menuItem("carplay.style.wall", "卡墙式", in: app)
        XCTAssertTrue(wallStyle.label.contains("卡墙式"), wallStyle.label)
        wallStyle.tap()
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
        beginEditing(alert.textFields.firstMatch, in: app)
        alert.textFields.firstMatch.typeText("通勤布局")
        saveName("通勤布局", in: alert, of: app)
        app.buttons["carplay.actions"].tap()
        menuItem("carplay.styles", "CarPlay 样式", in: app).tap()
        app.swipeUp()
        XCTAssertTrue(app.staticTexts["通勤布局"].waitForExistence(timeout: 3), "Save closed the alert but added no preset")
        app.terminate()
        app.launchEnvironment["PRIMUSE_CARPLAY_RESET"] = nil
        app.launch()
        XCTAssertTrue(app.buttons["carplay.actions"].waitForExistence(timeout: 10))
        app.buttons["carplay.actions"].tap()
        menuItem("carplay.styles", "CarPlay 样式", in: app).tap()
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

    /// 名字已经输好后，等键盘与弹窗都停稳，只点一次「保存」。
    private func saveName(_ name: String, in alert: XCUIElement, of app: XCUIApplication,
                          file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(alert.textFields.firstMatch.value as? String, name, file: file, line: line)
        tapAlertSaveOnce(in: app, evidence: "CarPlay-" + name, file: file, line: line)
    }

    /// 菜单里带标题的分组不把条目的标识符交给辅助功能，只剩文字；标识符或整句文字对上、而且点得到才算。
    /// 菜单底下的页面可能有同名按钮，它们这时点不到。
    @discardableResult
    private func menuItem(_ identifier: String, _ title: String, in app: XCUIApplication,
                          file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let matches = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@", identifier, title))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            matches.allElementsBoundByIndex.contains { $0.exists && $0.isHittable }
        }, object: nil)
        if XCTWaiter.wait(for: [ready], timeout: 5) != .completed {
            XCTFail("Missing menu item \(identifier) / \(title): \(app.debugDescription)", file: file, line: line)
        }
        return matches.allElementsBoundByIndex.first { $0.exists && $0.isHittable } ?? matches.firstMatch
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

/// 弹窗里输入名字再保存。软键盘可能在字都输完之后才升起，弹窗随后整个上移：只看「保存」短时间没动，
/// 会赶在上移之前点到旧位置。
@MainActor
extension XCTestCase {
    /// 键盘露出来的范围；没有、在屏幕外或只有一条外接键盘的工具栏时为 nil。
    private func shownKeyboardFrame(in app: XCUIApplication) -> CGRect? {
        let keyboard = app.keyboards.firstMatch
        guard keyboard.exists else { return nil }
        let shown = keyboard.frame.intersection(app.frame)
        return shown.height > 100 ? shown : nil
    }

    private func waitForShownKeyboard(in app: XCUIApplication, timeout: TimeInterval) -> Bool {
        let deadline = Date.now.addingTimeInterval(timeout)
        while shownKeyboardFrame(in: app) == nil {
            guard Date.now < deadline else { return false }
            RunLoop.current.run(until: .now.addingTimeInterval(0.1))
        }
        return true
    }

    /// 点输入框，先等键盘升起再输入。这里没等到不算失败，点保存前还会再等一次。
    func beginEditing(_ field: XCUIElement, in app: XCUIApplication) {
        field.tap()
        _ = waitForShownKeyboard(in: app, timeout: 5)
    }

    /// 等键盘升起、「保存」露在键盘上方，两者的位置连续一秒不变后只点一次；弹窗必须因此收起。
    /// 没生效就在这里失败：留到下一步操作时，XCTest 会自己按「取消」关掉弹窗，看起来像保存过却没存下来。
    func tapAlertSaveOnce(in app: XCUIApplication, evidence: String, file: StaticString = #filePath, line: UInt = #line) {
        let alert = app.alerts.firstMatch
        let save = alert.buttons["保存"]
        func capture(_ stage: String) {
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = evidence + "-" + stage
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        // 接着外接键盘时软键盘不会出来：等满这段时间仍没有，才按没有键盘的版面继续。
        let expectsKeyboard = waitForShownKeyboard(in: app, timeout: 10)
        let deadline = Date.now.addingTimeInterval(15)
        var previousSave = CGRect.null
        var previousKeyboard: CGRect?
        var stableSince: Date?
        var settled = false
        while !settled, Date.now < deadline {
            let frame = save.exists ? save.frame : .null
            let keyboard = shownKeyboardFrame(in: app)
            let clear = expectsKeyboard ? keyboard.map { frame.maxY <= $0.minY } ?? false : keyboard == nil
            if !frame.isEmpty, clear, frame == previousSave, keyboard == previousKeyboard, save.isEnabled, save.isHittable {
                let since = stableSince ?? .now
                stableSince = since
                settled = Date.now.timeIntervalSince(since) >= 1
            } else {
                stableSince = nil
            }
            previousSave = frame
            previousKeyboard = keyboard
            if !settled { RunLoop.current.run(until: .now.addingTimeInterval(0.1)) }
        }
        let layout = "save=\(previousSave) keyboard=\(previousKeyboard.map { "\($0)" } ?? "none")"
        capture("before-save")
        guard settled else {
            XCTFail("The alert never settled above the keyboard: \(layout) enabled=\(save.exists && save.isEnabled)", file: file, line: line)
            return
        }
        save.tap()
        guard !alert.waitForNonExistence(timeout: 5) else { return }
        capture("save-ignored")
        let after = "save=\(save.exists ? "\(save.frame)" : "missing") keyboard=\(shownKeyboardFrame(in: app).map { "\($0)" } ?? "none")"
        XCTFail("Tapping Save did not close the alert. Before: \(layout). After: \(after)", file: file, line: line)
    }
}
