import XCTest

@MainActor
final class SongLocationUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testFolderModeOpensContainingDirectoryAndLocatesAgain() {
        let app = launch("songs", folders: true)
        defer { app.terminate() }
        openMoreMenu(app)
        XCTAssertFalse(app.navigationBars.buttons["libraryBrowseMode.toggle"].exists)
        XCTAssertTrue(app.buttons["平铺"].firstMatch.waitForExistence(timeout: 5))
        let shuffle = app.buttons["随机播放"].firstMatch
        XCTAssertTrue(shuffle.exists)
        XCTAssertEqual(shuffle.frame.midY, app.buttons["平铺"].firstMatch.frame.midY, accuracy: 2)
        app.buttons["平铺"].firstMatch.tap()
        XCTAssertTrue(app.buttons["songRow.location-0"].firstMatch.waitForExistence(timeout: 10))
        openMoreMenu(app)
        XCTAssertTrue(app.buttons["目录"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["目录"].firstMatch.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "libraryFolderNode.source.")).firstMatch.waitForExistence(timeout: 10))
        locateAndVerify(app)
        XCTAssertTrue(app.navigationBars["Album"].exists)
        app.scrollViews.firstMatch.swipeDown(velocity: .fast)
        locateAndVerify(app)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "libraryFolderNode.source.")).firstMatch.waitForExistence(timeout: 5))
    }

    func testHomeFolderLocationOpensFullListBeyondPreview() {
        let app = launch("folders", folders: true)
        defer { app.terminate() }
        locateAndVerify(app)
        XCTAssertTrue(app.navigationBars["Album"].exists)
        XCTAssertTrue(app.navigationBars.buttons["homeFolder.more"].exists,
                      "Locating a song past 300 stays on the folder page itself with its full toolbar")
        XCTAssertFalse(app.staticTexts["查看全部"].exists)
        app.scrollViews.firstMatch.swipeDown(velocity: .fast)
        XCTAssertFalse(app.navigationBars.buttons["toolbar.actions.more"].exists)
        locateAndVerify(app)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["目录"].waitForExistence(timeout: 5),
                      "A single back tap returns directly to the folders overview without an extra see-all page")
    }

    func testHomeFolderLocationLeavesAnotherDirectory() {
        let app = launch("otherFolder", folders: true, target: "100")
        defer { app.terminate() }
        XCTAssertTrue(app.navigationBars["Other"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.navigationBars.buttons["toolbar.actions.more"].exists)
        let locate = app.buttons["songList.locateCurrent"].firstMatch
        XCTAssertTrue(locate.waitForExistence(timeout: 10))
        locate.tap()
        let target = app.buttons["song.actions.location-100"].firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: 15))
        let visible = expectation(for: NSPredicate(format: "hittable == true"), evaluatedWith: target)
        wait(for: [visible], timeout: 10)
        XCTAssertTrue(app.navigationBars["Album"].exists)
    }

    func testMiniPlayerRevealPreservesFolderMode() {
        let app = launch("playlist", folders: true)
        defer { app.terminate() }
        let mini = app.buttons.matching(identifier: "locationFixture.miniPlayer")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "正在播放:")).firstMatch
        XCTAssertTrue(mini.waitForExistence(timeout: 30))
        mini.press(forDuration: 1)
        let reveal = app.buttons["在资料库中显示"]
        XCTAssertTrue(reveal.waitForExistence(timeout: 5))
        reveal.tap()
        XCTAssertTrue(targetRow(app).waitForExistence(timeout: 15))
        assertTargetVisible(app)
        XCTAssertTrue(app.navigationBars["Album"].exists)
    }

    func testLargeSongListLocatesPausedSongAndRepeatsAfterScrollingAway() {
        let app = launch("songs")
        defer { app.terminate() }
        dismissStoredSourceAuthenticationAlerts(in: app)
        locateAndVerify(app)
        app.scrollViews.firstMatch.swipeDown(velocity: .fast)
        app.scrollViews.firstMatch.swipeDown(velocity: .fast)
        locateAndVerify(app)
        attach(app, "song-location-large-library")
    }

    func testArtworkCoversLocateDistantSongAndOpenLongPressActions() {
        assertDecorativeAppearance("artwork")
    }

    /// 列表行长按浮起来的是不透明的卡片(行自己没有底色,叠在别的行上字会糊在一起);选择模式里长按什么也不弹。
    func testLongPressOnAPlaylistRowLiftsAnOpaqueCardAndStaysQuietWhileSelecting() {
        let app = launch("playlist", target: "missing")
        defer { app.terminate() }
        dismissStoredSourceAuthenticationAlerts(in: app)
        func row(_ index: Int) -> XCUIElement {
            app.scrollViews.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS %@", "Track 000\(index)")).firstMatch
        }
        XCTAssertTrue(row(0).waitForExistence(timeout: 30))
        // 往上推一段:按中间的行,上下都有别的行,菜单也要把它挪开。
        app.scrollViews.firstMatch.swipeUp(velocity: .slow)
        let visible = (0...9).filter { row($0).exists && row($0).frame.minY > app.frame.height * 0.2 && row($0).frame.maxY < app.frame.height * 0.8 }
        guard visible.count >= 3, let target = visible.last, let other = visible.first else {
            return XCTFail("Not enough rows in the middle of the screen")
        }
        row(target).press(forDuration: 1)
        let select = app.buttons["选择"].firstMatch
        XCTAssertTrue(select.waitForExistence(timeout: 5))
        attach(app, "playlist-long-press")
        select.tap()
        XCTAssertTrue(app.buttons["取消"].firstMatch.waitForExistence(timeout: 5))
        row(other).press(forDuration: 1.2)
        XCTAssertFalse(select.waitForExistence(timeout: 2), "No menu while selecting")
        attach(app, "playlist-long-press-while-selecting")
        XCTAssertEqual(app.state, .runningForeground)
        app.buttons["取消"].firstMatch.tap()
        XCTAssertTrue(app.buttons["取消"].firstMatch.waitForNonExistence(timeout: 5))
        row(target).press(forDuration: 1)
        XCTAssertTrue(select.waitForExistence(timeout: 5), "The menu is back after leaving selection")
    }

    func testTimelineCardsLocateDistantSongAndOpenLongPressActions() {
        assertDecorativeAppearance("timeline")
    }

    func testLocationEmphasisRepeatsWithoutMovingVisibleSongsInEveryStyle() {
        for (appearance, colorScheme) in [("list", "dark"), ("artwork", "dark"), ("artwork", "light"),
                                          ("timeline", "dark"), ("timeline", "light")] {
            let app = launch("songs", appearance: appearance, colorScheme: colorScheme)
            defer { app.terminate() }
            tapLocate(app)
            let row = app.buttons["songRow.location-3990"].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 15))
            let visible = expectation(for: NSPredicate(format: "hittable == true"), evaluatedWith: row)
            wait(for: [visible], timeout: 15)
            let originalFrame = row.frame
            tapLocate(app)
            attach(app, "location-emphasis-\(appearance)-\(colorScheme)")
            XCTAssertEqual(row.frame.midY, originalFrame.midY, accuracy: 1,
                "Repeating location should emphasize the visible song without scrolling it")
            XCTAssertEqual(row.frame.height, originalFrame.height, accuracy: 1)
            app.terminate()
        }
    }

    func testTimelineAndArtworkScrollInLightAndDarkAppearance() {
        for (appearance, colorScheme) in [("artwork", "light"), ("artwork", "dark"),
                                          ("timeline", "light"), ("timeline", "dark")] {
            let app = launch("songs", appearance: appearance, colorScheme: colorScheme)
            defer { app.terminate() }
            tapLocate(app)
            let row = app.buttons["songRow.location-3990"].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 15))
            let visible = expectation(for: NSPredicate(format: "hittable == true"), evaluatedWith: row)
            wait(for: [visible], timeout: 15)
            let initialHeight = row.frame.height
            attach(app, "\(appearance)-\(colorScheme)-center")
            let scroll = app.scrollViews.firstMatch
            let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.68))
            let end = start.withOffset(CGVector(dx: 0, dy: -160))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.4)
            XCTAssertTrue(row.isHittable)
            XCTAssertEqual(row.frame.height, initialHeight, accuracy: 1, "Scroll effects must not change the scroll target height")
            attach(app, "\(appearance)-\(colorScheme)-upper")
            row.press(forDuration: 1)
            let select = app.buttons["选择"].firstMatch
            XCTAssertTrue(select.waitForExistence(timeout: 5))
            select.tap()
            XCTAssertEqual(row.value as? String, "已选择", "A moving card must still open its own song menu")
            app.buttons["取消"].firstMatch.tap()
            app.terminate()
        }
    }

    func testAppearancePickerSwitchesLayoutFromTheMoreMenu() {
        // 不带启动参数：参数域里的值会盖住菜单写进去的选择。
        let app = launch("songs", appearance: nil)
        defer {
            chooseAppearance("列表", in: app)
            app.terminate()
        }
        chooseAppearance("列表", in: app)
        tapLocate(app)
        let row = app.buttons["songRow.location-3990"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["song.actions.location-3990"].waitForExistence(timeout: 5))

        for title in ["封面", "时间线"] {
            chooseAppearance(title, in: app)
            tapLocate(app)
            XCTAssertTrue(row.waitForExistence(timeout: 15))
            let visible = expectation(for: NSPredicate(format: "hittable == true"), evaluatedWith: row)
            wait(for: [visible], timeout: 15)
            XCTAssertFalse(app.buttons["song.actions.location-3990"].exists,
                           "\(title) keeps single-song actions in the long-press menu")
            // 一首一个槽位，下一首在中轴另一侧、紧接着的下一个槽位。
            let neighbour = app.buttons["songRow.location-3991"].firstMatch
            XCTAssertTrue(neighbour.waitForExistence(timeout: 5))
            XCTAssertGreaterThan(neighbour.frame.minY, row.frame.midY, "\(title) stacks one song per slot")
            XCTAssertGreaterThan(row.frame.width, app.frame.width * 0.75)
            XCTAssertFalse(app.descendants(matching: .any)["songList.alphabetIndex"].exists,
                           "\(title) keeps the centred axis free of the alphabet index")
            attach(app, "appearance-picker-\(title)")
            row.press(forDuration: 1)
            XCTAssertTrue(app.buttons["加入播放队列"].firstMatch.waitForExistence(timeout: 5),
                          "Without swipe actions the menu offers adding to the queue")
            app.buttons["选择"].firstMatch.tap()
            XCTAssertEqual(row.value as? String, "已选择")
            app.buttons["取消"].firstMatch.tap()
        }
    }

    /// 存着能手动检查的音乐源时，歌曲页和文件夹页都带下拉刷新。进、出多选都不能让列表回到第一首。
    func testSelectionKeepsTheDistantSongInViewWithACheckableSource() {
        for (appearance, folders) in [("list", false), ("artwork", false), ("timeline", false), ("list", true)] {
            let step = folders ? "folder" : appearance
            let app = launch("songs", appearance: appearance, folders: folders, checkableSource: true)
            defer { app.terminate() }
            tapLocate(app)
            // 文件夹页的歌曲行没有 `songRow.` 标识，按歌名找。
            let row = folders ? targetRow(app) : app.buttons["songRow.location-3990"].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 15), step)
            wait(for: [expectation(for: NSPredicate(format: "hittable == true"), evaluatedWith: row)], timeout: 15)
            let first = folders ? app.scrollViews.staticTexts["Track 0020"].firstMatch
                : app.buttons["songRow.location-0"].firstMatch
            row.press(forDuration: 1)
            let select = app.buttons["选择"].firstMatch
            XCTAssertTrue(select.waitForExistence(timeout: 5), step)
            select.tap()
            let cancel = app.buttons["取消"].firstMatch
            XCTAssertTrue(cancel.waitForExistence(timeout: 5), step)
            wait(for: [expectation(for: NSPredicate(format: "hittable == true"), evaluatedWith: row)], timeout: 5)
            XCTAssertFalse(first.exists && first.isHittable, "\(step): selecting must not return to the first song")
            attach(app, "selection-keeps-position-\(step)")
            cancel.tap()
            XCTAssertTrue(cancel.waitForNonExistence(timeout: 5), step)
            wait(for: [expectation(for: NSPredicate(format: "hittable == true"), evaluatedWith: row)], timeout: 5)
            XCTAssertFalse(first.exists && first.isHittable, "\(step): leaving selection must not return to the first song")
            app.terminate()
        }
    }

    private func chooseAppearance(_ title: String, in app: XCUIApplication) {
        openMoreMenu(app)
        let picker = app.buttons["列表样式"].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 5), "The appearance picker lives in the more menu")
        picker.tap()
        let option = app.buttons[title].firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 5))
        option.tap()
    }

    private func assertDecorativeAppearance(_ appearance: String) {
        let app = launch("songs", appearance: appearance)
        defer { app.terminate() }
        tapLocate(app)
        let row = app.buttons["songRow.location-3990"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        let visible = expectation(for: NSPredicate(format: "hittable == true"), evaluatedWith: row)
        wait(for: [visible], timeout: 15)
        XCTAssertFalse(app.buttons["song.actions.location-3990"].exists,
                       "Timeline cards and artwork capsules keep single-song actions in the long-press menu")
        XCTAssertLessThan(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "songRow.")).count, 100,
                          "A 4,000-song list must not materialize every row")
        attach(app, "song-list-\(appearance)")
        row.press(forDuration: 1)
        let select = app.buttons["选择"].firstMatch
        XCTAssertTrue(select.waitForExistence(timeout: 5))
        select.tap()
        let cancel = app.buttons["取消"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        let selectedValue = row.value as? String
        row.tap()
        XCTAssertNotEqual(row.value as? String, selectedValue, "Tapping a card in selection mode toggles its own song")
        row.tap()
        XCTAssertEqual(row.value as? String, selectedValue)
        cancel.tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.press(forDuration: 1)
        XCTAssertTrue(app.buttons["选择"].firstMatch.waitForExistence(timeout: 5))
    }

    func testPlaylistLocatesDistantSongAndRepeatsAfterScrollingAway() {
        assertPlaylistLocation("playlist")
    }

    func testLikedSongsLocatesDistantSongAndRepeatsAfterScrollingAway() {
        assertPlaylistLocation("liked")
    }

    func testPlaylistCoverWallDoesNotCaptureSongLocation() {
        assertPlaylistLocation("playlist", coverWall: true)
    }

    func testLikedSongsCoverWallDoesNotCaptureSongLocation() {
        assertPlaylistLocation("liked", coverWall: true)
    }

    private func assertPlaylistLocation(_ page: String, coverWall: Bool = false) {
        let app = launch(page, coverWall: coverWall)
        defer { app.terminate() }
        dismissStoredSourceAuthenticationAlerts(in: app)
        locateAndVerify(app)
        let originalFrame = targetRow(app).frame
        locateAndVerify(app)
        XCTAssertEqual(targetRow(app).frame.midY, originalFrame.midY, accuracy: 1,
                       "Locating a visible song must not move the list")
        app.scrollViews.firstMatch.swipeDown(velocity: .fast)
        app.scrollViews.firstMatch.swipeDown(velocity: .fast)
        locateAndVerify(app)
        attach(app, "song-location-\(page)")
    }

    private func openMoreMenu(_ app: XCUIApplication) {
        let more = app.buttons["toolbar.actions.more"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 30))
        more.tap()
    }

    func testPlaylistWithThreeButtonsShowsActionsDirectly() {
        let app = launch("playlist", target: "missing")
        defer { app.terminate() }
        dismissStoredSourceAuthenticationAlerts(in: app)
        let bar = app.navigationBars.firstMatch
        XCTAssertTrue(bar.buttons["playlistDetail.find"].waitForExistence(timeout: 15))
        XCTAssertTrue(bar.buttons["playlistDetail.sort"].isHittable)
        XCTAssertTrue(bar.buttons["playlistDetail.more"].isHittable)
        XCTAssertFalse(bar.buttons["songList.locateCurrent"].exists)
        XCTAssertFalse(bar.buttons["toolbar.actions.more"].exists)
    }

    func testPlaylistToolbarCollapsesFourButtonsIntoSystemMenu() {
        let app = launch("playlist", coverWall: true)
        defer { app.terminate() }
        dismissStoredSourceAuthenticationAlerts(in: app)
        let bar = app.navigationBars.firstMatch
        let more = bar.buttons["toolbar.actions.more"]
        XCTAssertTrue(more.waitForExistence(timeout: 15))
        let locate = bar.buttons["songList.locateCurrent"]
        XCTAssertTrue(locate.isHittable)
        XCTAssertLessThan(locate.frame.midX, more.frame.midX)
        for id in ["playlistDetail.find", "playlistDetail.sort", "playlistDetail.more"] {
            XCTAssertFalse(bar.buttons[id].exists, id)
        }

        more.tap()
        let find = app.buttons["查找"].firstMatch
        let sort = app.buttons["排序方式"].firstMatch
        let export = app.buttons["导出"].firstMatch
        XCTAssertTrue(find.waitForExistence(timeout: 5))
        XCTAssertTrue(sort.exists)
        XCTAssertTrue(export.exists)
        XCTAssertLessThan(find.frame.maxY, sort.frame.midY)
        XCTAssertLessThan(sort.frame.midY, export.frame.midY)
        attach(app, "playlist-more-menu")

        sort.tap()
        XCTAssertTrue(app.buttons["歌单顺序"].waitForExistence(timeout: 5))
        app.buttons["歌单顺序"].tap()
        XCTAssertTrue(export.waitForNonExistence(timeout: 5))
        // 导出的确认框挂在「⋯」上，菜单收起后照样弹出来。
        more.tap()
        XCTAssertTrue(export.waitForExistence(timeout: 5))
        export.tap()
        XCTAssertTrue(app.buttons["M3U8"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Primuse JSON"].exists)
    }

    func testPlaylistFilterRequiresConfirmationAndPreservesItOnCancel() {
        let app = launch("playlist", coverWall: true)
        defer { app.terminate() }
        dismissStoredSourceAuthenticationAlerts(in: app)
        openMoreMenu(app)
        let find = app.buttons["查找"].firstMatch
        XCTAssertTrue(find.waitForExistence(timeout: 5))
        find.tap()
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("Track 0001\n")
        tapLocate(app)
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 5))
        app.alerts.buttons["取消"].tap()
        XCTAssertEqual(field.value as? String, "Track 0001")
        tapLocate(app)
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 5))
        app.alerts.buttons["清除筛选并定位"].tap()
        XCTAssertTrue(targetRow(app).waitForExistence(timeout: 12))
        assertTargetVisible(app)
        XCTAssertFalse(field.exists)
        attach(app, "song-location-playlist-filter-cleared")
    }

    func testAlbumLocatesDistantTrack() {
        let app = launch("album")
        defer { app.terminate() }
        locateAndVerify(app)
        attach(app, "song-location-album")
    }

    func testSmartPlaylistLocatesDistantTrack() {
        let app = launch("smart")
        defer { app.terminate() }
        dismissStoredSourceAuthenticationAlerts(in: app)
        let bar = app.navigationBars.firstMatch
        openMoreMenu(app)
        XCTAssertFalse(bar.buttons["smartPlaylist.find"].exists)
        let pin = app.buttons.matching(NSPredicate(format: "label IN %@", ["钉选", "取消钉选"])).firstMatch
        XCTAssertTrue(pin.waitForExistence(timeout: 5))
        XCTAssertEqual(pin.frame.midY, app.buttons["查找"].firstMatch.frame.midY, accuracy: 2)
        XCTAssertTrue(app.buttons["编辑智能歌单"].firstMatch.exists)
        app.buttons["查找"].firstMatch.tap()
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("Track 0001\n")
        tapLocate(app)
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 5))
        app.alerts.buttons["清除筛选并定位"].tap()
        XCTAssertTrue(targetRow(app).waitForExistence(timeout: 15))
        assertTargetVisible(app)
        attach(app, "song-location-smart-playlist")
    }

    func testArtistLocatesSongOutsidePopularPreview() {
        let app = launch("artist")
        defer { app.terminate() }
        locateAndVerify(app)
        attach(app, "song-location-artist-all-songs")
    }

    /// 艺人页定位一首不在「常听」里的歌（4,000 首里的第 3,990 首）：推进「全部歌曲」就停在那一首上；滚开再定位、
    /// 转成竖屏之后、竖屏再定位，那一行都看得见（QA 见过停在 0000，重试 15 秒后还在 0006 附近）。
    func testArtistAllSongsShowsLocatedTrackOnEntryRetryAndRotation() {
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = launch("artist")
        defer {
            app.terminate()
            XCUIDevice.shared.orientation = .portrait
        }
        tapLocate(app)
        assertArtistTargetVisible(app, "entry")
        app.swipeDown(velocity: .fast)
        app.swipeDown(velocity: .fast)
        tapLocate(app)
        assertArtistTargetVisible(app, "retry")
        XCUIDevice.shared.orientation = .portrait
        assertArtistTargetVisible(app, "rotation")
        app.swipeDown(velocity: .fast)
        tapLocate(app)
        assertArtistTargetVisible(app, "retry after rotation")
        attach(app, "song-location-artist-all-songs-rotation")
    }

    private func assertArtistTargetVisible(_ app: XCUIApplication, _ step: String) {
        let row = app.descendants(matching: .any).matching(identifier: "artistSong.location-3990").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "\(step): the located row exists")
        let hittable = expectation(for: NSPredicate(format: "hittable == true"), evaluatedWith: row)
        wait(for: [hittable], timeout: 15)
        let bounds = app.windows.firstMatch.frame
        XCTAssertGreaterThan(row.frame.midY, bounds.minY + 100, "\(step): below the navigation bar")
        XCTAssertLessThan(row.frame.midY, bounds.maxY - 130, "\(step): above the mini player")
    }

    func testArtistOfflineFailureHintKeepsCurrentSongUntilTitleIsTapped() {
        let app = launch("artistOfflineFailure")
        defer { app.terminate() }
        let mini = app.buttons["locationFixture.miniPlayer"].firstMatch
        XCTAssertTrue(mini.waitForExistence(timeout: 30))
        XCTAssertTrue(mini.label.contains("Track 3990"), mini.label)

        let warning = app.buttons["离线下载失败"].firstMatch
        for _ in 0..<3 where !warning.isHittable || warning.frame.maxY >= mini.frame.minY - 16 {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -240)),
                        withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        XCTAssertTrue(warning.isHittable)
        warning.tap()
        let reason = app.staticTexts["连接超时。"]
        XCTAssertTrue(reason.waitForExistence(timeout: 5))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.15)).tap()
        XCTAssertTrue(reason.waitForNonExistence(timeout: 5))
        XCTAssertTrue(mini.label.contains("Track 3990"), mini.label)

        app.scrollViews.staticTexts["Track 0000"].firstMatch.tap()
        let changed = expectation(for: NSPredicate(format: "label CONTAINS %@", "Track 0000"),
                                  evaluatedWith: mini)
        wait(for: [changed], timeout: 8)
    }

    func testMiniPlayerMenuRevealsSongInLibrary() {
        let app = launch("playlist")
        defer { app.terminate() }
        let mini = app.buttons.matching(identifier: "locationFixture.miniPlayer")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "正在播放:")).firstMatch
        XCTAssertTrue(mini.waitForExistence(timeout: 30))
        mini.press(forDuration: 1)
        let reveal = app.buttons["在资料库中显示"]
        XCTAssertTrue(reveal.waitForExistence(timeout: 5))
        reveal.tap()
        XCTAssertTrue(targetRow(app).waitForExistence(timeout: 12))
        assertTargetVisible(app)
        attach(app, "song-location-mini-player-menu")
    }

    func testFullPlayerMenuRevealsSongInLibrary() {
        let app = launch("playlist")
        defer { app.terminate() }
        let mini = app.buttons.matching(identifier: "locationFixture.miniPlayer")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "正在播放:")).firstMatch
        XCTAssertTrue(mini.waitForExistence(timeout: 30))
        mini.tap()
        guard let more = app.buttons.matching(identifier: "nowPlaying.more").soleHittableButton(timeout: 10) else { return }
        more.tap()
        let reveal = app.buttons["在资料库中显示"]
        XCTAssertTrue(reveal.waitForExistence(timeout: 5))
        reveal.tap()
        XCTAssertTrue(targetRow(app).waitForExistence(timeout: 12))
        assertTargetVisible(app)
        attach(app, "song-location-full-player-menu")
    }

    func testPlayerControlsIgnoreSwipesAndAcceptTheNextTap() {
        let app = launch("playlist", playerGestures: true)
        defer { app.terminate() }
        let mini = app.buttons.matching(identifier: "locationFixture.miniPlayer")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "正在播放:")).firstMatch
        XCTAssertTrue(mini.waitForExistence(timeout: 30))
        mini.tap()
        let shuffle = app.buttons["随机播放"].firstMatch
        XCTAssertTrue(shuffle.waitForExistence(timeout: 10))
        let original = shuffle.value as? String
        let start = shuffle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 3, dy: 48)))
        XCTAssertEqual(shuffle.value as? String, original)
        shuffle.tap()
        XCTAssertNotEqual(shuffle.value as? String, original)
        shuffle.tap()
        XCTAssertEqual(shuffle.value as? String, original)

        let volume = app.descendants(matching: .any).matching(identifier: "音量").firstMatch
        XCTAssertTrue(volume.isHittable)
        let originalVolume = volume.value as? String
        XCTAssertNotNil(originalVolume)
        let volumeStart = volume.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        volumeStart.press(forDuration: 0.05, thenDragTo: volumeStart.withOffset(CGVector(dx: 2, dy: 32)))
        XCTAssertEqual(volume.value as? String, originalVolume)
        let volumeValue = Double((originalVolume ?? "100%").replacingOccurrences(of: "%", with: "")) ?? 100
        let adjustment: CGFloat = volumeValue > 50 ? -36 : 36
        volumeStart.press(forDuration: 0.05, thenDragTo: volumeStart.withOffset(CGVector(dx: adjustment, dy: 0)))
        XCTAssertNotEqual(volume.value as? String, originalVolume)
        volumeStart.press(forDuration: 0.05, thenDragTo: volumeStart.withOffset(CGVector(dx: -adjustment, dy: 0)))

        let queue = app.buttons["播放队列"].firstMatch
        XCTAssertTrue(queue.isHittable)
        let queueStart = queue.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        queueStart.press(forDuration: 0.05, thenDragTo: queueStart.withOffset(CGVector(dx: 2, dy: 40)))
        XCTAssertTrue(shuffle.isHittable, "Swiping a bottom button must not open its panel")
        queue.tap()
        XCTAssertFalse(shuffle.isHittable, "A separate tap must still open the queue")
        attach(app, "player-controls-tap-after-swipe")
    }

    func testProgressSliderKeepsPositionDuringDownwardSwipesAndMovingLayout() {
        let app = launch("progressGestures")
        defer { app.terminate() }
        let slider = app.descendants(matching: .any).matching(identifier: "progressFixture.slider").firstMatch
        let result = app.staticTexts["progressFixture.result"]
        XCTAssertTrue(slider.waitForExistence(timeout: 30))
        XCTAssertEqual(result.label, "0:120:idle")

        let leading = slider.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5))
        leading.tap()
        XCTAssertEqual(result.label, "0:120:idle")
        leading.press(forDuration: 0.05, thenDragTo: leading.withOffset(CGVector(dx: 3, dy: 80)))
        XCTAssertEqual(result.label, "0:120:idle")

        let start = slider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 56, dy: 0)))
        let fields = result.label.split(separator: ":")
        XCTAssertEqual(fields.first, "1")
        XCTAssertEqual(Double(fields.dropFirst().first ?? "") ?? -1, 140, accuracy: 3)
        XCTAssertEqual(fields.last, "idle")
        let afterSeek = result.label

        for _ in 0..<2 {
            let nextStart = slider.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5))
            nextStart.press(forDuration: 0.05, thenDragTo: nextStart.withOffset(CGVector(dx: 2, dy: 70)))
            XCTAssertEqual(result.label, afterSeek)
        }
        let next = slider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        next.press(forDuration: 0.05, thenDragTo: next.withOffset(CGVector(dx: -28, dy: 0)))
        let finalFields = result.label.split(separator: ":")
        XCTAssertEqual(finalFields.first, "2")
        XCTAssertEqual(Double(finalFields.dropFirst().first ?? "") ?? -1, 80, accuracy: 3)
        XCTAssertEqual(finalFields.last, "idle")
    }

    private func launch(_ page: String, appearance: String? = "list", colorScheme: String = "dark",
                        coverWall: Bool = false, folders: Bool = false, target: String? = nil,
                        playerGestures: Bool = false, checkableSource: Bool = false) -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchEnvironment["PRIMUSE_VISUAL_EVIDENCE"] = "songLocation"
        app.launchEnvironment["PRIMUSE_LOCATION_PAGE"] = page
        if folders { app.launchEnvironment["PRIMUSE_LOCATION_FOLDERS"] = "1" }
        if checkableSource { app.launchEnvironment["PRIMUSE_LOCATION_CHECKABLE_SOURCE"] = "1" }
        if let target { app.launchEnvironment["PRIMUSE_LOCATION_TARGET"] = target }
        if coverWall {
            app.launchEnvironment["PRIMUSE_LOCATION_COVER_WALL"] = "1"
            app.launchEnvironment["PRIMUSE_LOCATION_TARGET"] = "1990"
        }
        app.launchEnvironment["PRIMUSE_DIAGNOSTIC_LOGGING"] = "off"
        app.launchArguments = [
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-library.songBrowseMode", folders ? "folder" : "flat",
            "-library.songFilter.v1", "all",
            "-primuse.library.playlistCoverWall.v1", coverWall ? "YES" : "NO",
            "-primuse.navigation.mode.v1", "standard",
            "-primuse.hasSeenOnboarding", "YES",
            "-primuse.launch.consecutiveAborts", "0",
            "-primuse.launch.safeModeLatched", "NO"
        ]
        if let appearance {
            app.launchArguments += ["-songListAppearance", appearance]
        }
        if appearance != "list" {
            app.launchEnvironment["PRIMUSE_LOCATION_REFERENCE_ARTWORK"] = "1"
        }
        app.launchArguments += ["-primuse.appearance", colorScheme]
        if playerGestures {
            app.launchArguments += ["-primuse.player.showsVolumeBar", "YES", "-primuse.player.controls.music.v1", "{}"]
        }
        app.launch()
        return app
    }

    private func targetRow(_ app: XCUIApplication) -> XCUIElement {
        let index = app.launchEnvironment["PRIMUSE_LOCATION_TARGET"] ?? "3990"
        return app.scrollViews.staticTexts["Track \(index)"].firstMatch
    }

    private func tapLocate(_ app: XCUIApplication) {
        let locate = app.navigationBars.buttons["songList.locateCurrent"].firstMatch
        XCTAssertTrue(locate.waitForExistence(timeout: 30))
        XCTAssertTrue(locate.isHittable)
        locate.tap()
    }

    private func locateAndVerify(_ app: XCUIApplication) {
        tapLocate(app)
        XCTAssertTrue(targetRow(app).waitForExistence(timeout: 15))
        assertTargetVisible(app)
    }

    private func assertTargetVisible(_ app: XCUIApplication) {
        let target = targetRow(app)
        let visibleExpectation = expectation(for: NSPredicate(format: "hittable == true"), evaluatedWith: target)
        wait(for: [visibleExpectation], timeout: 15)
        let index = app.launchEnvironment["PRIMUSE_LOCATION_TARGET"] ?? "3990"
        let labels = app.scrollViews.staticTexts.matching(identifier: "Track \(index)")
        let visible = labels.allElementsBoundByIndex.contains { label in
            label.isHittable && label.frame.midY > app.frame.minY + 100
                && label.frame.midY < app.frame.maxY - 130
        }
        XCTAssertTrue(visible, "The playing track must be visible in the song list, above the mini player")
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
