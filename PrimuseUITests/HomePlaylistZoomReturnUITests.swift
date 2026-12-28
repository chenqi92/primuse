import XCTest

@MainActor
final class HomePlaylistZoomReturnUITests: XCTestCase {
    private let bundleID = "com.welape.yuanyin"

    private struct ButtonNode {
        let identifier: String
        let label: String
        let frame: CGRect
        var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }

        func safeTapPoint(screenWidth: CGFloat) -> CGPoint {
            let clampedMinX = max(24, frame.minX + 14)
            let clampedMaxX = min(screenWidth - 44, frame.maxX - 14)
            let x = clampedMinX <= clampedMaxX
                ? min(max(frame.midX, clampedMinX), clampedMaxX)
                : min(max(frame.midX, 24), screenWidth - 36)
            return CGPoint(x: x, y: frame.midY)
        }
    }

    /// 真机综合回归：覆盖默认首页（网格 / 列表 / 横滑轮播 + 极简导航）与自定义自由排版首页（封面网格 / 封面横滑 / 封面拼贴 / 纵向列表 / 紧凑双列 / 全部歌单二级列表），
    /// 验证从歌单详情页侧滑缩放返回后在弹簧收尾期（松手后约 0.24s）立即点击同一或另一张歌单封面时绝不误播旧详情页曲目，并在结束后完整恢复设备原始首页与暂停态。
    func testPlaylistCoverTapAfterSwipeBackAcrossDefaultAndCustomHomesNeverMisplays() throws {
        continueAfterFailure = false
        let app = baseApp()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

        addTeardownBlock { @MainActor in
            self.continueAfterFailure = true
            self.restoreCleanUserHomeAndPause(app, springboard: springboard)
        }

        // 1. 默认首页 · 网格封面版式（标准导航）—— 复刻原录屏前半段（原处复点 + 跨卡点击）
        try verifyClassicHomeLayout(
            style: "grid",
            navigationMode: "standard",
            tag: "01-classic-grid",
            app: app,
            springboard: springboard
        )

        // 2. 默认首页 · 列表行版式（标准导航）—— 复刻原录屏后半段（退 001/002 后立即点下方 003 跨歌单坐标）
        try verifyClassicHomeLayout(
            style: "list",
            navigationMode: "standard",
            tag: "02-classic-list",
            app: app,
            springboard: springboard
        )

        // 3. 默认首页 · 横滑轮播版式 + 极简导航外壳
        try verifyClassicHomeLayout(
            style: "carousel",
            navigationMode: "minimal",
            tag: "03-minimal-carousel",
            app: app,
            springboard: springboard
        )

        // 4. 自定义首页（自由排版）· 封面网格 (coverGrid) + 封面横滑 (coverCarousel) + 全部歌单二级缩放页
        try verifyCustomFreeformGridCarouselAndAllPlaylists(
            app: app,
            springboard: springboard
        )

        // 5. 自定义首页（自由排版）· 封面拼贴 (collageCard) + 纵向列表 (verticalList) + 紧凑卡片 (compactCards)
        try verifyCustomFreeformCollageListAndCompact(
            app: app,
            springboard: springboard
        )
    }

    // MARK: - 默认首页多种版式验证

    private func verifyClassicHomeLayout(
        style: String,
        navigationMode: String,
        tag: String,
        app: XCUIApplication,
        springboard: XCUIApplication
    ) throws {
        if app.state != .notRunning { app.terminate() }
        let configured = baseApp(navigationMode: navigationMode)
        let layoutJSON = #"{"styles":{"playlists":"\#(style)"},"itemCounts":{},"rows":{},"columns":{},"coverSizes":{}}"#
        let classicModeJSON = #"{"activeMode":{"kind":"classic"},"schemes":[]}"#
        let showHero = style == "grid" ? "YES" : "NO"
        configured.launchArguments += [
            "-primuse.home.freeformWorkspace.v1", quotedJSON(classicModeJSON),
            "-primuse.home.sectionLayout.v1", quotedJSON(layoutJSON),
            "-primuse.home.showHero", showHero,
            "-primuse.home.showPlaylists", "YES",
            "-primuse.home.showStartListening", "NO",
            "-primuse.home.showAlbumPick", "NO",
            "-primuse.home.showStatsGlimpse", "NO",
            "-primuse.home.showContinueListening", "NO",
            "-primuse.home.showQuickAccess", "NO",
            "-primuse.home.showForYou", "NO",
            "-primuse.home.showTopArtists", "NO",
            "-primuse.home.showRecentlyAdded", "NO",
            "-primuse.home.showMusicVideos", "NO",
            "-primuse.home.showRecentlyAddedSongs", "NO",
            "-primuse.home.showFolders", "NO",
            "-primuse.home.showListeningRanking", "NO",
            "-primuse.home.showContinueSpaces", "NO",
            "-primuse.home.showBooksInProgress", "NO",
            "-primuse.home.showAudiobooks", "NO",
            "-primuse.home.showPodcasts", "NO"
        ]
        configured.launchEnvironment["PRIMUSE_OPEN_PAGE"] = "home"
        configured.launch()

        let screenSize = screenBounds(in: configured)
        closeLaunchNotices(configured, springboard: springboard)
        collapseFullScreenPlayerIfOpen(configured, springboard: springboard)

        XCTAssertNotNil(
            waitForOrScrollToButton(
                id: "home.playlists.viewAll",
                screenSize: screenSize,
                in: configured,
                springboard: springboard,
                timeout: 65
            ),
            "[\(tag)] 默认首页应显示「我的歌单」区块"
        )
        let positionedHeader = positionButtonInMiddleBand(
            id: "home.playlists.viewAll",
            screenSize: screenSize,
            in: configured,
            springboard: springboard
        )
        let headerMaxY = positionedHeader?.frame.maxY ?? (screenSize.height * 0.28)
        ensureMiniPlayerPaused(in: configured, springboard: springboard, screenSize: screenSize)
        let baseline = snapshotState(in: configured, screenHeight: screenSize.height).nowPlaying

        let tiles = classicPlaylistNodes(belowY: headerMaxY, screenSize: screenSize, in: configured)
        XCTAssertGreaterThanOrEqual(tiles.count, 2, "[\(tag)] 我的歌单区块至少需要 2 张可见歌单进行实测")
        attachShot("\(tag)-home-ready")

        let firstPoint = tiles[0].safeTapPoint(screenWidth: screenSize.width)

        // 轮次 A: 点第 1 张进详情 -> 侧滑缩放返回 -> 松手 0.24s 立即在原处复点第 1 张封面
        tapPoint(firstPoint, via: springboard)
        XCTAssertTrue(waitForPlaylistDetail(in: configured, timeout: 12), "[\(tag)] 点击第 1 张歌单封面应进入歌单详情页")
        Thread.sleep(forTimeInterval: 0.9)
        attachShot("\(tag)-detail-first")

        swipeBackAndTapDuringSpringTail(
            targetPoint: firstPoint,
            delayAfterRelease: 0.24,
            screenSize: screenSize,
            in: configured,
            springboard: springboard,
            baselineSignature: baseline,
            context: "\(tag)-same-cover"
        )
        returnToAnchor(id: "home.playlists.viewAll", screenSize: screenSize, in: configured, springboard: springboard)

        // 轮次 B: 点第 1 张进详情 -> 侧滑缩放返回 -> 松手 0.24s 立即跨卡点击另一张歌单（如 003 / 002）
        let refreshedMaxY = findButton(id: "home.playlists.viewAll", in: configured)?.frame.maxY ?? headerMaxY
        let refreshedTiles = classicPlaylistNodes(belowY: refreshedMaxY, screenSize: screenSize, in: configured)
        if refreshedTiles.count >= 2 {
            let crossIndex = refreshedTiles.count >= 3 ? 2 : 1
            let crossPoint = refreshedTiles[crossIndex].safeTapPoint(screenWidth: screenSize.width)
            tapPoint(refreshedTiles[0].safeTapPoint(screenWidth: screenSize.width), via: springboard)
            XCTAssertTrue(waitForPlaylistDetail(in: configured, timeout: 12), "[\(tag)] 再次点击歌单应正常打开详情页")
            Thread.sleep(forTimeInterval: 0.9)

            swipeBackAndTapDuringSpringTail(
                targetPoint: crossPoint,
                delayAfterRelease: 0.24,
                screenSize: screenSize,
                in: configured,
                springboard: springboard,
                baselineSignature: baseline,
                context: "\(tag)-cross-cover"
            )
            returnToAnchor(id: "home.playlists.viewAll", screenSize: screenSize, in: configured, springboard: springboard)

            // 轮次 C（列表模式专项）：从第 2 张歌单详情页头部右向左滑退出（左滑退场）-> 收尾期对第 2 行做带 18pt 左向微滑的点击
            if style == "list" {
                let listMaxY = findButton(id: "home.playlists.viewAll", in: configured)?.frame.maxY ?? headerMaxY
                let listTiles = classicPlaylistNodes(belowY: listMaxY, screenSize: screenSize, in: configured)
                if listTiles.count >= 2 {
                    let secondPoint = listTiles[1].safeTapPoint(screenWidth: screenSize.width)
                    tapPoint(secondPoint, via: springboard)
                    XCTAssertTrue(waitForPlaylistDetail(in: configured, timeout: 12), "[\(tag)] 点击列表第 2 张歌单应进入详情页")
                    Thread.sleep(forTimeInterval: 0.9)
                    leftSwipeBackAndFlickTapDuringSpringTail(
                        targetPoint: secondPoint,
                        delayAfterRelease: 0.22,
                        screenSize: screenSize,
                        in: configured,
                        springboard: springboard,
                        baselineSignature: baseline,
                        context: "\(tag)-left-swipe-second-row-flick"
                    )
                    returnToAnchor(id: "home.playlists.viewAll", screenSize: screenSize, in: configured, springboard: springboard)
                }
            }
        }
    }

    // MARK: - 自定义自由排版首页多种样式验证

    private func verifyCustomFreeformGridCarouselAndAllPlaylists(
        app: XCUIApplication,
        springboard: XCUIApplication
    ) throws {
        if app.state != .notRunning { app.terminate() }
        let configured = baseApp(navigationMode: "standard")
        let workspaceJSON = """
        {"activeMode":{"kind":"freeform","schemeID":"qa-zoom-grid-carousel"},"schemes":[{"id":"qa-zoom-grid-carousel","name":"歌单缩放测试A","blocks":[{"id":"pl-grid","title":"网格歌单","displayStyle":"coverGrid","columnCount":2,"itemLimit":4,"tapBehavior":"automatic","source":{"kind":"dynamicFeed","feedKind":"allPlaylists"}},{"id":"pl-carousel","title":"横滑歌单","displayStyle":"coverCarousel","rowCount":1,"itemLimit":6,"tapBehavior":"automatic","source":{"kind":"dynamicFeed","feedKind":"allPlaylists"}}]}]}
        """
        configured.launchArguments += [
            "-primuse.home.freeformWorkspace.v1", quotedJSON(workspaceJSON)
        ]
        configured.launchEnvironment["PRIMUSE_OPEN_PAGE"] = "home"
        configured.launch()

        let screenSize = screenBounds(in: configured)
        closeLaunchNotices(configured, springboard: springboard)
        collapseFullScreenPlayerIfOpen(configured, springboard: springboard)

        XCTAssertNotNil(
            waitForOrScrollToButton(
                id: "home.freeform.viewAll.pl-grid",
                screenSize: screenSize,
                in: configured,
                springboard: springboard,
                timeout: 65
            ),
            "[freeform-grid] 自定义首页应渲染出「网格歌单」区块"
        )
        let gridHeader = positionButtonInMiddleBand(
            id: "home.freeform.viewAll.pl-grid",
            screenSize: screenSize,
            in: configured,
            springboard: springboard
        )
        ensureMiniPlayerPaused(in: configured, springboard: springboard, screenSize: screenSize)
        let baseline = snapshotState(in: configured, screenHeight: screenSize.height).nowPlaying
        attachShot("04a-freeform-grid-home")

        // 4A. 自由排版 · 封面网格 (coverGrid)
        let nextCarouselMinY = findButton(id: "home.freeform.viewAll.pl-carousel", in: configured)?.frame.minY
        let gridCards = freeformPlaylistNodes(
            belowY: gridHeader?.frame.maxY ?? (screenSize.height * 0.28),
            aboveY: nextCarouselMinY,
            screenSize: screenSize,
            in: configured
        )
        XCTAssertGreaterThanOrEqual(gridCards.count, 2, "[freeform-grid] 网格歌单区块至少应有 2 张可见歌单卡片")
        let gridTargetPoint = gridCards[1].safeTapPoint(screenWidth: screenSize.width)
        tapPoint(gridCards[0].safeTapPoint(screenWidth: screenSize.width), via: springboard)
        XCTAssertTrue(waitForPlaylistDetail(in: configured, timeout: 12), "[freeform-grid] 点击自由排版封面网格歌单应进入详情页")
        Thread.sleep(forTimeInterval: 0.9)

        swipeBackAndTapDuringSpringTail(
            targetPoint: gridTargetPoint,
            delayAfterRelease: 0.24,
            screenSize: screenSize,
            in: configured,
            springboard: springboard,
            baselineSignature: baseline,
            context: "04a-freeform-coverGrid"
        )
        returnToAnchor(id: "home.freeform.viewAll.pl-grid", screenSize: screenSize, in: configured, springboard: springboard)

        // 4B. 自由排版 · 封面横滑 (coverCarousel)
        if scrollToRevealButton(
            id: "home.freeform.viewAll.pl-carousel",
            screenSize: screenSize,
            in: configured,
            springboard: springboard
        ) != nil {
            let carouselHeader = positionButtonInMiddleBand(
                id: "home.freeform.viewAll.pl-carousel",
                screenSize: screenSize,
                in: configured,
                springboard: springboard
            )
            let carouselCards = freeformPlaylistNodes(
                belowY: carouselHeader?.frame.maxY ?? (screenSize.height * 0.30),
                aboveY: nil,
                screenSize: screenSize,
                in: configured
            )
            if carouselCards.count >= 2 {
                let carouselTarget = carouselCards[1].safeTapPoint(screenWidth: screenSize.width)
                tapPoint(carouselCards[0].safeTapPoint(screenWidth: screenSize.width), via: springboard)
                XCTAssertTrue(waitForPlaylistDetail(in: configured, timeout: 12), "[freeform-carousel] 点击横滑歌单卡应进入详情页")
                Thread.sleep(forTimeInterval: 0.9)

                swipeBackAndTapDuringSpringTail(
                    targetPoint: carouselTarget,
                    delayAfterRelease: 0.24,
                    screenSize: screenSize,
                    in: configured,
                    springboard: springboard,
                    baselineSignature: baseline,
                    context: "04b-freeform-coverCarousel"
                )
                returnToAnchor(id: "home.freeform.viewAll.pl-carousel", screenSize: screenSize, in: configured, springboard: springboard)
            }
        }

        // 4C. 自由排版 ·「全部歌单」二级列表（带封面缩放源 PlaylistListView）
        if let headerBtn = findButton(id: "home.freeform.viewAll.pl-carousel", in: configured)
            ?? findButton(id: "home.freeform.viewAll.pl-grid", in: configured) {
            tapPoint(headerBtn.safeTapPoint(screenWidth: screenSize.width), via: springboard)
            let navBarFrame = waitForNavigationBar(title: "歌单", in: configured, timeout: 10)
            XCTAssertNotNil(navBarFrame, "[freeform-allPlaylists] 点区块标题应进入全部歌单列表页")
            Thread.sleep(forTimeInterval: 0.8)
            let rows = visibleRowNodes(
                minY: (navBarFrame?.maxY ?? 108) + 12,
                maxY: screenSize.height - 140,
                in: configured
            )
            if rows.count >= 2 {
                let lowerRowPoint = rows[min(2, rows.count - 1)].safeTapPoint(screenWidth: screenSize.width)
                tapPoint(rows[0].safeTapPoint(screenWidth: screenSize.width), via: springboard)
                XCTAssertTrue(waitForPlaylistDetail(in: configured, timeout: 12), "[freeform-allPlaylists] 点歌单行应缩放展开歌单详情页")
                Thread.sleep(forTimeInterval: 0.9)

                swipeBackAndTapDuringSpringTail(
                    targetPoint: lowerRowPoint,
                    delayAfterRelease: 0.24,
                    screenSize: screenSize,
                    in: configured,
                    springboard: springboard,
                    baselineSignature: baseline,
                    context: "04c-freeform-allPlaylists-zoom"
                )
            }
        }
    }

    private func verifyCustomFreeformCollageListAndCompact(
        app: XCUIApplication,
        springboard: XCUIApplication
    ) throws {
        if app.state != .notRunning { app.terminate() }
        let configured = baseApp(navigationMode: "standard")
        let workspaceJSON = """
        {"activeMode":{"kind":"freeform","schemeID":"qa-zoom-list-compact"},"schemes":[{"id":"qa-zoom-list-compact","name":"歌单缩放测试B","blocks":[{"id":"pl-collage","title":"拼贴歌单","displayStyle":"collageCard","itemLimit":4,"tapBehavior":"automatic","source":{"kind":"dynamicFeed","feedKind":"allPlaylists"}},{"id":"pl-vlist","title":"列表歌单","displayStyle":"verticalList","itemLimit":4,"tapBehavior":"automatic","source":{"kind":"dynamicFeed","feedKind":"allPlaylists"}},{"id":"pl-compact","title":"紧凑歌单","displayStyle":"compactCards","columnCount":2,"itemLimit":4,"tapBehavior":"automatic","source":{"kind":"dynamicFeed","feedKind":"allPlaylists"}}]}]}
        """
        configured.launchArguments += [
            "-primuse.home.freeformWorkspace.v1", quotedJSON(workspaceJSON)
        ]
        configured.launchEnvironment["PRIMUSE_OPEN_PAGE"] = "home"
        configured.launch()

        let screenSize = screenBounds(in: configured)
        closeLaunchNotices(configured, springboard: springboard)
        collapseFullScreenPlayerIfOpen(configured, springboard: springboard)

        XCTAssertNotNil(
            waitForOrScrollToButton(
                id: "home.freeform.viewAll.pl-collage",
                screenSize: screenSize,
                in: configured,
                springboard: springboard,
                timeout: 65
            ),
            "[freeform-collage] 自定义首页应渲染出「拼贴歌单」区块"
        )
        ensureMiniPlayerPaused(in: configured, springboard: springboard, screenSize: screenSize)
        let baseline = snapshotState(in: configured, screenHeight: screenSize.height).nowPlaying
        attachShot("050-freeform-collage-home")

        // 5A. 自由排版 · 封面拼贴 (collageCard)
        let collageHeader = positionButtonInMiddleBand(
            id: "home.freeform.viewAll.pl-collage",
            screenSize: screenSize,
            in: configured,
            springboard: springboard
        )
        let nextVListMinY = findButton(id: "home.freeform.viewAll.pl-vlist", in: configured)?.frame.minY
        let collageItems = freeformPlaylistNodes(
            belowY: collageHeader?.frame.maxY ?? 150,
            aboveY: nextVListMinY,
            screenSize: screenSize,
            in: configured
        )
        XCTAssertGreaterThanOrEqual(collageItems.count, 1, "[freeform-collage] 封面拼贴区块至少应有可见歌单卡")
        let collageTarget = collageItems[min(1, collageItems.count - 1)].safeTapPoint(screenWidth: screenSize.width)
        tapPoint(collageItems[0].safeTapPoint(screenWidth: screenSize.width), via: springboard)
        XCTAssertTrue(waitForPlaylistDetail(in: configured, timeout: 12), "[freeform-collage] 点击封面拼贴歌单卡应进入详情页")
        Thread.sleep(forTimeInterval: 0.9)

        swipeBackAndTapDuringSpringTail(
            targetPoint: collageTarget,
            delayAfterRelease: 0.24,
            screenSize: screenSize,
            in: configured,
            springboard: springboard,
            baselineSignature: baseline,
            context: "05a-freeform-collageCard"
        )
        returnToAnchor(id: "home.freeform.viewAll.pl-collage", screenSize: screenSize, in: configured, springboard: springboard)

        // 5B. 自由排版 · 纵向列表 (verticalList)
        XCTAssertNotNil(
            scrollToRevealButton(id: "home.freeform.viewAll.pl-vlist", screenSize: screenSize, in: configured, springboard: springboard),
            "[freeform-vlist] 自定义首页应渲染出「列表歌单」区块"
        )
        let vlistHeader = positionButtonInMiddleBand(
            id: "home.freeform.viewAll.pl-vlist",
            screenSize: screenSize,
            in: configured,
            springboard: springboard
        )
        let nextCompactMinY = findButton(id: "home.freeform.viewAll.pl-compact", in: configured)?.frame.minY
        let vlistItems = freeformPlaylistNodes(
            belowY: vlistHeader?.frame.maxY ?? (screenSize.height * 0.28),
            aboveY: nextCompactMinY,
            screenSize: screenSize,
            in: configured
        )
        XCTAssertGreaterThanOrEqual(vlistItems.count, 2, "[freeform-vlist] 纵向列表区块至少应有 2 行歌单")
        let vlistTarget = vlistItems[min(2, vlistItems.count - 1)].safeTapPoint(screenWidth: screenSize.width)
        tapPoint(vlistItems[0].safeTapPoint(screenWidth: screenSize.width), via: springboard)
        XCTAssertTrue(waitForPlaylistDetail(in: configured, timeout: 12), "[freeform-vlist] 点击纵向列表歌单应进入详情页")
        Thread.sleep(forTimeInterval: 0.9)

        swipeBackAndTapDuringSpringTail(
            targetPoint: vlistTarget,
            delayAfterRelease: 0.24,
            screenSize: screenSize,
            in: configured,
            springboard: springboard,
            baselineSignature: baseline,
            context: "05b-freeform-verticalList"
        )
        returnToAnchor(id: "home.freeform.viewAll.pl-vlist", screenSize: screenSize, in: configured, springboard: springboard)

        // 5C. 自由排版 · 紧凑双列卡片 (compactCards)
        if scrollToRevealButton(
            id: "home.freeform.viewAll.pl-compact",
            screenSize: screenSize,
            in: configured,
            springboard: springboard
        ) != nil {
            let compactHeader = positionButtonInMiddleBand(
                id: "home.freeform.viewAll.pl-compact",
                screenSize: screenSize,
                in: configured,
                springboard: springboard
            )
            let compactItems = freeformPlaylistNodes(
                belowY: compactHeader?.frame.maxY ?? (screenSize.height * 0.30),
                aboveY: nil,
                screenSize: screenSize,
                in: configured
            )
            if compactItems.count >= 2 {
                let compactTarget = compactItems[1].safeTapPoint(screenWidth: screenSize.width)
                tapPoint(compactItems[0].safeTapPoint(screenWidth: screenSize.width), via: springboard)
                XCTAssertTrue(waitForPlaylistDetail(in: configured, timeout: 12), "[freeform-compact] 点击紧凑歌单卡应进入详情页")
                Thread.sleep(forTimeInterval: 0.9)

                swipeBackAndTapDuringSpringTail(
                    targetPoint: compactTarget,
                    delayAfterRelease: 0.24,
                    screenSize: screenSize,
                    in: configured,
                    springboard: springboard,
                    baselineSignature: baseline,
                    context: "05c-freeform-compactCards"
                )
                returnToAnchor(id: "home.freeform.viewAll.pl-compact", screenSize: screenSize, in: configured, springboard: springboard)
            }
        }
    }

    // MARK: - 核心手势与单次快照断言

    private func swipeBackAndTapDuringSpringTail(
        targetPoint: CGPoint,
        delayAfterRelease: TimeInterval,
        screenSize: CGSize,
        in app: XCUIApplication,
        springboard: XCUIApplication,
        baselineSignature: String,
        context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let start = springboard.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: 10, dy: screenSize.height * 0.50))
        let end = springboard.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: screenSize.width * 0.84, dy: screenSize.height * 0.53))
        start.press(forDuration: 0.02, thenDragTo: end)

        Thread.sleep(forTimeInterval: delayAfterRelease)
        tapPoint(targetPoint, via: springboard)

        Thread.sleep(forTimeInterval: 0.75)
        attachShot("\(context)-after-spring-tail-tap")

        let state = snapshotState(in: app, screenHeight: screenSize.height)
        XCTAssertFalse(
            state.isPlaying,
            "[\(context)] 缩放返回收尾期点击歌单封面绝不能触发歌曲播放",
            file: file,
            line: line
        )
        if !baselineSignature.isEmpty, !state.nowPlaying.isEmpty {
            XCTAssertEqual(
                state.nowPlaying,
                baselineSignature,
                "[\(context)] 迷你播放条当前曲目不得被已退场的歌单详情页篡改 (before=\(baselineSignature), after=\(state.nowPlaying))",
                file: file,
                line: line
            )
        }

        if !state.isInDetail {
            tapPoint(targetPoint, via: springboard)
            XCTAssertTrue(
                waitForPlaylistDetail(in: app, timeout: 10),
                "[\(context)] 返回落地后点击目标歌单必须正常推入歌单详情页",
                file: file,
                line: line
            )
            let postOpenState = snapshotState(in: app, screenHeight: screenSize.height)
            XCTAssertFalse(
                postOpenState.isPlaying,
                "[\(context)] 正常点开歌单详情页也不得自动播歌",
                file: file,
                line: line
            )
        }
    }

    private func leftSwipeBackAndFlickTapDuringSpringTail(
        targetPoint: CGPoint,
        delayAfterRelease: TimeInterval,
        screenSize: CGSize,
        in app: XCUIApplication,
        springboard: XCUIApplication,
        baselineSignature: String,
        context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let start = springboard.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: screenSize.width * 0.82, dy: screenSize.height * 0.24))
        let end = springboard.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: screenSize.width * 0.14, dy: screenSize.height * 0.27))
        start.press(forDuration: 0.02, thenDragTo: end)

        Thread.sleep(forTimeInterval: delayAfterRelease)
        // 纯横向左滑可能没有触发系统缩放返回，此时第二行的坐标仍指向详情页的添加按钮。
        let afterSwipe = snapshotState(in: app, screenHeight: screenSize.height)
        if afterSwipe.isInDetail && !afterSwipe.buttonIDs.contains("home.playlists.viewAll") {
            attachShot("\(context)-left-swipe-stayed-in-detail")
            let edge = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.016, dy: 0.48))
            let landing = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.86, dy: 0.52))
            edge.press(forDuration: 0.02, thenDragTo: landing)
            Thread.sleep(forTimeInterval: delayAfterRelease)
        }
        let flickStart = springboard.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: targetPoint.x, dy: targetPoint.y))
        let flickEnd = springboard.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: max(20, targetPoint.x - 18), dy: targetPoint.y))
        flickStart.press(forDuration: 0.02, thenDragTo: flickEnd)

        Thread.sleep(forTimeInterval: 0.75)
        attachShot("\(context)-after-left-swipe-flick")

        let state = snapshotState(in: app, screenHeight: screenSize.height)
        XCTAssertFalse(state.isPlaying, "[\(context)] 左滑退场收尾期微左滑点击第 2 个歌单绝不能误播歌曲", file: file, line: line)
        if !baselineSignature.isEmpty, !state.nowPlaying.isEmpty {
            XCTAssertEqual(state.nowPlaying, baselineSignature, "[\(context)] 迷你播放条曲目不得被篡改", file: file, line: line)
        }
        if !state.isInDetail {
            tapPoint(targetPoint, via: springboard)
            XCTAssertTrue(waitForPlaylistDetail(in: app, timeout: 10), "[\(context)] 落地后点击第 2 个歌单应正常进入详情", file: file, line: line)
            XCTAssertFalse(snapshotState(in: app, screenHeight: screenSize.height).isPlaying, "[\(context)] 进入详情不得自动播歌", file: file, line: line)
        }
    }

    // MARK: - 单次快照树解析（避免真机逐元素 IPC 查询与动画静默 60s 阻塞）

    private func screenBounds(in app: XCUIApplication) -> CGSize {
        if let root = try? app.snapshot(), root.frame.width > 100, root.frame.height > 100 {
            return root.frame.size
        }
        return CGSize(width: 393, height: 852)
    }

    private func flattenButtons(in app: XCUIApplication) -> [ButtonNode] {
        guard let root = try? app.snapshot() else { return [] }
        var nodes: [ButtonNode] = []
        func walk(_ snap: XCUIElementSnapshot) {
            if snap.elementType == .button, !snap.frame.isEmpty {
                nodes.append(ButtonNode(identifier: snap.identifier, label: snap.label, frame: snap.frame))
            }
            for child in snap.children {
                walk(child)
            }
        }
        walk(root)
        return nodes
    }

    private func findButton(id: String, in app: XCUIApplication) -> ButtonNode? {
        flattenButtons(in: app).first { $0.identifier == id }
    }

    private func waitForOrScrollToButton(
        id: String,
        screenSize: CGSize,
        in app: XCUIApplication,
        springboard: XCUIApplication,
        timeout: TimeInterval
    ) -> ButtonNode? {
        let start = Date.now
        let deadline = start.addingTimeInterval(timeout)
        var nextScrollAt = start.addingTimeInterval(10)
        var scrollCount = 0
        while Date.now < deadline {
            if let found = findButton(id: id, in: app) { return found }
            if Date.now >= nextScrollAt, scrollCount < 5 {
                dragVertical(springboard: springboard, screenSize: screenSize, from: 0.72, to: 0.44)
                scrollCount += 1
                nextScrollAt = Date.now.addingTimeInterval(8)
            }
            RunLoop.current.run(until: .now.addingTimeInterval(0.35))
        }
        return findButton(id: id, in: app)
    }

    private func waitForNavigationBar(title: String, in app: XCUIApplication, timeout: TimeInterval) -> CGRect? {
        func search() -> CGRect? {
            guard let root = try? app.snapshot() else { return nil }
            func walk(_ snap: XCUIElementSnapshot) -> CGRect? {
                if snap.elementType == .navigationBar,
                   snap.identifier == title || snap.label == title {
                    return snap.frame
                }
                for child in snap.children {
                    if let hit = walk(child) { return hit }
                }
                return nil
            }
            return walk(root)
        }
        let deadline = Date.now.addingTimeInterval(timeout)
        while Date.now < deadline {
            if let frame = search() { return frame }
            RunLoop.current.run(until: .now.addingTimeInterval(0.25))
        }
        return search()
    }

    private func snapshotState(
        in app: XCUIApplication,
        screenHeight: CGFloat
    ) -> (isPlaying: Bool, nowPlaying: String, isInDetail: Bool, buttonIDs: Set<String>) {
        let buttons = flattenButtons(in: app)
        let minY = screenHeight - 185
        var isPlaying = false
        var nowPlaying = ""
        var isInDetail = false
        var ids: Set<String> = []

        for b in buttons {
            if !b.identifier.isEmpty { ids.insert(b.identifier) }
            if b.identifier == "playlistDetail.more"
                || b.identifier == "playlistDetail.find"
                || b.label == "播放全部" {
                isInDetail = true
            }
            if b.identifier == "minimal.dock.play" && (b.label == "暂停" || b.label == "停止") {
                isPlaying = true
            } else if (b.label == "暂停" || b.label == "停止") && b.frame.minY >= minY {
                isPlaying = true
            }
            if b.label.hasPrefix("正在播放") && b.frame.minY >= screenHeight - 195 {
                nowPlaying = b.label
            }
        }
        return (isPlaying, nowPlaying, isInDetail, ids)
    }

    private func classicPlaylistNodes(
        belowY headerMaxY: CGFloat,
        screenSize: CGSize,
        in app: XCUIApplication
    ) -> [ButtonNode] {
        let minY = headerMaxY - 6
        let maxY = screenSize.height - 135
        let excludedIDs: Set<String> = ["home.playlists.viewAll", "home.playlists.choose"]
        let candidates = flattenButtons(in: app).filter { b in
            guard !excludedIDs.contains(b.identifier) else { return false }
            let f = b.frame
            guard f.minY >= minY, f.maxY <= maxY, f.height >= 40, f.width >= 68, f.minX >= 0, f.minX <= screenSize.width - 64 else {
                return false
            }
            return !b.label.contains("听歌统计") && !b.label.contains("查看全部")
        }
        return sortVisually(candidates)
    }

    private func freeformPlaylistNodes(
        belowY headerMaxY: CGFloat,
        aboveY nextHeaderMinY: CGFloat?,
        screenSize: CGSize,
        in app: XCUIApplication
    ) -> [ButtonNode] {
        let minY = headerMaxY - 6
        let bottomBound = screenSize.height - 135
        let maxY = if let nextY = nextHeaderMinY, nextY > minY + 40 {
            min(bottomBound, nextY + 4)
        } else {
            bottomBound
        }
        func visibleCards() -> [ButtonNode] {
            flattenButtons(in: app).filter { b in
                guard b.identifier.hasPrefix("home.freeform.item.") else { return false }
                let f = b.frame
                return f.minY >= minY && f.maxY <= maxY && f.height >= 36 && f.width >= 64 && f.minX >= 0 && f.minX <= screenSize.width - 64
            }
        }
        let deadline = Date.now.addingTimeInterval(4)
        var candidates = visibleCards()
        while candidates.isEmpty, Date.now < deadline {
            RunLoop.current.run(until: .now.addingTimeInterval(0.2))
            candidates = visibleCards()
        }
        return sortVisually(candidates)
    }

    private func visibleRowNodes(
        minY: CGFloat,
        maxY: CGFloat,
        in app: XCUIApplication
    ) -> [ButtonNode] {
        flattenButtons(in: app).filter { b in
            let f = b.frame
            return f.minY >= minY && f.maxY <= maxY && f.height >= 44 && f.width >= 140
        }.sorted { $0.frame.minY < $1.frame.minY }
    }

    private func sortVisually(_ nodes: [ButtonNode]) -> [ButtonNode] {
        nodes.sorted { lhs, rhs in
            let rowL = Int((lhs.frame.minY / 24).rounded())
            let rowR = Int((rhs.frame.minY / 24).rounded())
            if rowL != rowR { return rowL < rowR }
            return lhs.frame.minX < rhs.frame.minX
        }
    }

    // MARK: - 常规辅助与收尾恢复

    private func baseApp(navigationMode: String = "standard") -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: bundleID)
        app.launchEnvironment["PRIMUSE_DIAGNOSTIC_LOGGING"] = "off"
        app.launchEnvironment["PRIMUSE_NO_NOTIFICATION_PROMPT"] = "1"
        app.launchArguments = [
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-primuse.hasSeenOnboarding", "YES",
            "-primuse.iCloudSyncEnabled", "NO",
            "-primuse.notifyLongTasks", "NO",
            "-primuse.playback.autoplayOnLaunch", "NO",
            "-primuse.diagnostics.frameRateHUD", "NO",
            "-primuse.minimal.showsHome.v1", "YES",
            "-primuse.navigation.selectedTab.v1", "0",
            "-primuse.launch.consecutiveAborts", "0",
            "-primuse.launch.safeModeLatched", "NO",
            "-primuse.launch.backgroundLaunchRepairDone", "NO",
            "-primuse.navigation.mode.v1", navigationMode
        ]
        return app
    }

    private func restoreCleanUserHomeAndPause(_ app: XCUIApplication, springboard: XCUIApplication) {
        if app.state != .notRunning {
            app.terminate()
        }
        let clean = XCUIApplication(bundleIdentifier: bundleID)
        clean.launchEnvironment = ["PRIMUSE_NO_NOTIFICATION_PROMPT": "1"]
        clean.launchArguments = []
        clean.launch()
        let screenSize = screenBounds(in: clean)
        closeLaunchNotices(clean, springboard: springboard)
        collapseFullScreenPlayerIfOpen(clean, springboard: springboard)
        ensureMiniPlayerPaused(in: clean, springboard: springboard, screenSize: screenSize)
        if let root = try? clean.snapshot() {
            func homeTab(_ snap: XCUIElementSnapshot) -> XCUIElementSnapshot? {
                if snap.elementType == .button, ["首页", "Home"].contains(snap.label),
                   snap.frame.midY > screenSize.height - 100, snap.frame.midY < screenSize.height {
                    return snap
                }
                for child in snap.children {
                    if let hit = homeTab(child) { return hit }
                }
                return nil
            }
            func showsHome(_ snap: XCUIElementSnapshot) -> Bool {
                if ["home.page.overview", "home.spaceFilter", "home.freeform.canvas", "home.forYou.title"].contains(snap.identifier),
                   snap.frame.intersects(root.frame) { return true }
                return snap.children.contains { showsHome($0) }
            }
            if let tab = homeTab(root), !tab.isSelected, !showsHome(root) {
                tapPoint(CGPoint(x: tab.frame.midX, y: tab.frame.midY), via: springboard)
            }
        }
        Thread.sleep(forTimeInterval: 1.0)
        attachShot("99-restored-user-home-clean")
    }

    private func closeLaunchNotices(_ app: XCUIApplication, springboard: XCUIApplication) {
        for _ in 0..<3 {
            guard let root = try? app.snapshot() else { return }
            func findAlertDismiss(_ snap: XCUIElementSnapshot) -> CGPoint? {
                if snap.elementType == .alert {
                    for child in snap.children {
                        if let btn = findDismissButton(child) { return btn }
                    }
                }
                for child in snap.children {
                    if let hit = findAlertDismiss(child) { return hit }
                }
                return nil
            }
            func findDismissButton(_ snap: XCUIElementSnapshot) -> CGPoint? {
                if snap.elementType == .button,
                   snap.label == "稍后" || snap.label == "关闭" || snap.label == "仅 WiFi",
                   !snap.frame.isEmpty {
                    return CGPoint(x: snap.frame.midX, y: snap.frame.midY)
                }
                for child in snap.children {
                    if let hit = findDismissButton(child) { return hit }
                }
                return nil
            }
            if let pt = findAlertDismiss(root) {
                tapPoint(pt, via: springboard)
                Thread.sleep(forTimeInterval: 0.4)
            } else {
                break
            }
        }
    }

    private func collapseFullScreenPlayerIfOpen(_ app: XCUIApplication, springboard: XCUIApplication) {
        Thread.sleep(forTimeInterval: 0.4)
        if let closeBtn = flattenButtons(in: app).first(where: { $0.label == "收起播放器" }) {
            tapPoint(closeBtn.center, via: springboard)
            Thread.sleep(forTimeInterval: 0.6)
        }
    }

    private func ensureMiniPlayerPaused(
        in app: XCUIApplication,
        springboard: XCUIApplication,
        screenSize: CGSize
    ) {
        Thread.sleep(forTimeInterval: 0.5)
        let minY = screenSize.height - 185
        for b in flattenButtons(in: app) {
            let shouldPause = (b.identifier == "minimal.dock.play" && (b.label == "暂停" || b.label == "停止"))
                || ((b.label == "暂停" || b.label == "停止") && b.frame.minY >= minY)
            if shouldPause {
                tapPoint(b.center, via: springboard)
                Thread.sleep(forTimeInterval: 0.5)
                return
            }
        }
    }

    private func waitForPlaylistDetail(in app: XCUIApplication, timeout: TimeInterval) -> Bool {
        let h = screenBounds(in: app).height
        let deadline = Date.now.addingTimeInterval(timeout)
        while Date.now < deadline {
            if snapshotState(in: app, screenHeight: h).isInDetail { return true }
            RunLoop.current.run(until: .now.addingTimeInterval(0.2))
        }
        return snapshotState(in: app, screenHeight: h).isInDetail
    }

    private func returnToAnchor(
        id: String,
        screenSize: CGSize,
        in app: XCUIApplication,
        springboard: XCUIApplication
    ) {
        for _ in 0..<3 {
            let state = snapshotState(in: app, screenHeight: screenSize.height)
            if state.buttonIDs.contains(id) && !state.isInDetail {
                Thread.sleep(forTimeInterval: 0.9)
                return
            }
            let start = springboard.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: 10, dy: screenSize.height * 0.50))
            let end = springboard.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: screenSize.width * 0.85, dy: screenSize.height * 0.52))
            start.press(forDuration: 0.02, thenDragTo: end)
            Thread.sleep(forTimeInterval: 1.0)
        }
    }

    private func positionButtonInMiddleBand(
        id: String,
        screenSize: CGSize,
        in app: XCUIApplication,
        springboard: XCUIApplication
    ) -> ButtonNode? {
        let h = screenSize.height
        var previousY: CGFloat?
        for _ in 0..<5 {
            guard let header = findButton(id: id, in: app) else { break }
            let y = header.frame.minY
            // 到达滚动边界时标题仍可能在目标带之外，重复同一手势无法再移动它。
            if let previousY, abs(y - previousY) < 1, y >= 0, header.frame.maxY < h - 135 { return header }
            previousY = y
            if y > h * 0.58 {
                dragVertical(springboard: springboard, screenSize: screenSize, from: 0.72, to: 0.48)
            } else if y < h * 0.20 {
                dragVertical(springboard: springboard, screenSize: screenSize, from: 0.36, to: 0.60)
            } else {
                return header
            }
            Thread.sleep(forTimeInterval: 0.35)
        }
        return findButton(id: id, in: app)
    }

    private func scrollToRevealButton(
        id: String,
        screenSize: CGSize,
        in app: XCUIApplication,
        springboard: XCUIApplication
    ) -> ButtonNode? {
        for _ in 0..<6 {
            if let node = findButton(id: id, in: app),
               node.frame.minY > 0,
               node.frame.maxY < screenSize.height - 150 {
                return node
            }
            dragVertical(springboard: springboard, screenSize: screenSize, from: 0.76, to: 0.44)
            Thread.sleep(forTimeInterval: 0.35)
        }
        if let node = findButton(id: id, in: app), node.frame.maxY < screenSize.height - 135 {
            return node
        }
        return nil
    }

    private func dragVertical(
        springboard: XCUIApplication,
        screenSize: CGSize,
        from startY: CGFloat,
        to endY: CGFloat
    ) {
        let start = springboard.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: screenSize.width * 0.5, dy: screenSize.height * startY))
        let end = springboard.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: screenSize.width * 0.5, dy: screenSize.height * endY))
        start.press(
            forDuration: 0.04,
            thenDragTo: end,
            withVelocity: .slow,
            thenHoldForDuration: 0.08
        )
    }

    private func tapPoint(_ point: CGPoint, via springboard: XCUIApplication) {
        springboard.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: point.x, dy: point.y))
            .tap()
    }

    private func quotedJSON(_ json: String) -> String {
        "\"" + json.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private func attachShot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
