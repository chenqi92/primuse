import XCTest

@MainActor
final class HomeFreeformUITests: XCTestCase {
    private static let allDisplayStyleIDs: [String] = [
        "colorBlocks",
        "compactCards",
        "verticalList",
        "horizontalList",
        "coverCarousel",
        "coverGrid",
        "heroBanner",
        "collageCard"
    ]

    func testFreeformHomeEndToEndAndRestoreClassic() throws {
        continueAfterFailure = false
        let app = configuredApp()
        var createdSchemeNames: [String] = []

        addTeardownBlock { @MainActor in
            self.continueAfterFailure = true
            self.restoreClassicHomeAndCleanSchemes(app, candidateNames: createdSchemeNames)
        }

        // 1. 进入「设置 › 外观 › 首页」，校验右上角方案切换胶囊、调整顺序、自定义三颗按钮并存且不重叠、不挤压标题
        app.launchEnvironment["PRIMUSE_OPEN_SETTINGS"] = "home.order"
        app.launch()

        let switcher = app.buttons["interfaceEditor.home.layoutSwitcher"]
        XCTAssertTrue(switcher.waitForExistence(timeout: 45), "设置 › 外观 › 首页右上角必须显示布局方案切换菜单")
        let customize = app.buttons["interfaceEditor.home.customize"]
        let arrange = app.buttons["interfaceEditor.home.arrange"]
        XCTAssertTrue(customize.waitForExistence(timeout: 10), "右上角必须提供自定义按钮")
        XCTAssertTrue(arrange.waitForExistence(timeout: 10), "右上角必须提供调整顺序按钮")
        XCTAssertTrue(switcher.isHittable)
        XCTAssertTrue(customize.isHittable)
        XCTAssertTrue(arrange.isHittable)
        for (name, other) in [("customize", customize), ("arrange", arrange)] {
            XCTAssertFalse(
                switcher.frame.intersects(other.frame),
                "右上角方案胶囊与\(name)按钮不得重叠: switcher=\(switcher.frame), \(name)=\(other.frame)"
            )
        }
        XCTAssertLessThanOrEqual(
            switcher.frame.maxX,
            app.frame.maxX,
            "方案胶囊不得超出屏幕右边界"
        )
        let navTitle = app.navigationBars.staticTexts["首页"].firstMatch
        if navTitle.exists && !navTitle.frame.isEmpty {
            XCTAssertLessThanOrEqual(
                navTitle.frame.maxX,
                switcher.frame.minX + 4,
                "居中导航标题不得与右上角方案胶囊碰撞: title=\(navTitle.frame), switcher=\(switcher.frame)"
            )
        }
        attach(app, "01-settings-home-classic-toolbar")

        // 默认首页的调整顺序面板：一屏列出显示中的区块，完成后关闭
        arrange.tap()
        let arrangeDone = app.buttons["home.arrange.done"]
        XCTAssertTrue(arrangeDone.waitForExistence(timeout: 8), "调整顺序面板必须弹出")
        attach(app, "01b-classic-arrange-sheet")
        tapOnceWhenSettled(arrangeDone, "调整顺序面板的完成按钮")
        XCTAssertTrue(arrangeDone.waitForNonExistence(timeout: 8), "点完成后调整顺序面板必须关闭")

        // 2. 在「自定义」里按曲库生成示例方案（区块来自曲库里真实有的语种、流派、年代）
        // 面板收起时右上角还在归位，两颗按钮又挨着：等停稳再点，免得点到旁边的「调整顺序」。
        tapOnceWhenSettled(customize, "自定义按钮")
        XCTAssertTrue(app.buttons["home.scheme.done"].waitForExistence(timeout: 8), "自定义面板必须弹出")
        XCTAssertFalse(arrangeDone.exists, "点自定义不得打开调整顺序面板")
        let newStarter = app.buttons["home.scheme.newStarter"]
        // 面板先停在半屏，「新建方案」在折叠线以下，列表还没建出这一行。
        if !scrollDown(to: newStarter, in: app) {
            attach(app, "02-customize-sheet-missing")
            XCTFail("自定义面板中必须提供按曲库生成方案的入口: 调整顺序面板\(arrangeDone.exists ? "还开着" : "已关闭"), "
                + "customize=\(customize.exists ? "\(customize.frame)" : "missing"), arrange=\(arrange.exists ? "\(arrange.frame)" : "missing")")
        }
        tapOnceWhenSettled(newStarter, "按曲库生成方案的入口")
        let schemeName = app.textFields["home.scheme.name"]
        XCTAssertTrue(scrollToTop(revealing: schemeName, in: app, timeout: 15), "生成方案后自定义面板应切到该方案的设置")
        let createdName = (schemeName.value as? String) ?? ""
        XCTAssertFalse(createdName.isEmpty, "新方案必须带默认名字")
        if !createdName.isEmpty {
            createdSchemeNames.append(createdName)
        }
        attach(app, "02a-customize-sheet-new-scheme")
        tapOnceWhenSettled(app.buttons["home.scheme.done"], "自定义面板的完成按钮")
        XCTAssertTrue(app.buttons["home.scheme.done"].waitForNonExistence(timeout: 8), "点完成后自定义面板必须关闭")

        let addBlock = app.buttons["home.freeform.addBlock"]
        XCTAssertTrue(addBlock.waitForExistence(timeout: 10), "切换到自由排版后编辑页顶部应显示添加区块按钮")
        let editorCanvas = app.descendants(matching: .any)["home.freeform.canvas"].firstMatch
        XCTAssertTrue(editorCanvas.waitForExistence(timeout: 10), "编辑态画布必须立即渲染")
        let activeLabel = switcher.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !activeLabel.isEmpty && activeLabel != "默认首页" && !createdSchemeNames.contains(activeLabel) {
            createdSchemeNames.append(activeLabel)
        }
        attach(app, "02-settings-freeform-starter-editor")

        // 3. 打开添加区块面板，核对全部 8 种展示样式示意图直选，并补齐其余 3 种样式（封面拼贴 / 焦点大卡 / 封面网格）
        addBlock.tap()
        let saveSheetButton = app.buttons["home.freeform.editorSheet.save"]
        XCTAssertTrue(saveSheetButton.waitForExistence(timeout: 10), "添加区块面板必须显示保存按钮")

        for styleID in Self.allDisplayStyleIDs {
            let styleBtn = app.buttons["home.freeform.editorSheet.style.\(styleID)"]
            XCTAssertTrue(styleBtn.waitForExistence(timeout: 5), "缺少展示样式直选按钮: \(styleID)")
        }

        // 推荐分类由曲库决定，名字从面板上读，不写死；曲库只有一类时两个分类区块都用它。
        let suggestionTiles = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "home.freeform.editorSheet.suggestion.")
        )
        require(suggestionTiles.firstMatch.waitForExistence(timeout: 20), "曲库里有歌时必须给出至少一个推荐分类", in: app)
        let secondSuggestionID = app.buttons["home.freeform.editorSheet.suggestion.1"].exists ? "suggestion.1" : "suggestion.0"
        let category = selectSourceTile("suggestion.0", in: app)
        var addedCategories = [category]
        selectStyle("collageCard", in: app)
        attach(app, "03-block-editor-sheet-8-styles")
        saveSheetButton.tap()
        XCTAssertTrue(saveSheetButton.waitForNonExistence(timeout: 8))

        // 再补焦点大卡和封面网格。「无损高解析」照样添加，但曲库里没有无损时它在首页不显示，
        // 所以焦点大卡另用真实分类加一块，保证首页上有真实卡片可查。
        for (tileID, styleID) in [("preset.lossless", "heroBanner"), ("suggestion.0", "heroBanner"), (secondSuggestionID, "coverGrid")] {
            addBlock.tap()
            XCTAssertTrue(saveSheetButton.waitForExistence(timeout: 8))
            require(suggestionTiles.firstMatch.waitForExistence(timeout: 20), "再次打开面板后推荐分类不见了", in: app)
            let title = selectSourceTile(tileID, in: app)
            if tileID.hasPrefix("suggestion.") { addedCategories.append(title) }
            selectStyle(styleID, in: app)
            saveSheetButton.tap()
            XCTAssertTrue(saveSheetButton.waitForNonExistence(timeout: 8))
        }
        attach(app, "04-settings-editor-after-adding-blocks")

        // 4. 重启进入真实首页（大曲库实机），计时验证自由画布加载延迟、8 种区块滚动与分类下钻详情页
        app.terminate()
        app.launchEnvironment.removeValue(forKey: "PRIMUSE_OPEN_SETTINGS")
        app.launchEnvironment["PRIMUSE_OPEN_PAGE"] = "home"
        let launchStart = Date()
        app.launch()

        // 以真实卡片为准：只有自由首页的区块解析出内容才会有这些标识。首页这一层何时出现只用来计时。
        let cardItems = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "home.freeform.item."))
        let homePage = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier IN %@", ["home.page.overview", "home.freeform.canvas"])
        ).firstMatch
        let cardsDeadline = launchStart.addingTimeInterval(45)
        var pageSeen: Date?
        var cardsSeen: Date?
        while cardsSeen == nil, Date.now < cardsDeadline {
            if pageSeen == nil, homePage.exists { pageSeen = .now }
            if cardItems.firstMatch.exists { cardsSeen = .now } else { RunLoop.current.run(until: .now.addingTimeInterval(0.2)) }
        }
        require(cardsSeen != nil, "自由首页区块必须在 45 秒内解析出真实卡片（首页\(pageSeen == nil ? "没出现" : "已出现")）", in: app)
        XCTAssertFalse(app.buttons["interfaceEditor.home.customize"].exists, "当前应处于真实首页而非设置编辑器")
        let cardsAt = cardsSeen ?? .now
        let resolveElapsed = cardsAt.timeIntervalSince(pageSeen ?? launchStart)
        let totalHomeReady = cardsAt.timeIntervalSince(launchStart)
        XCTContext.runActivity(
            named: String(format: "FreeformHomeTiming resolve=%.3fs launchToCards=%.3fs visibleItems=%d", resolveElapsed, totalHomeReady, cardItems.count)
        ) { _ in }
        require(resolveElapsed < 10, "大曲库自由首页首屏数据解析耗时过长: \(resolveElapsed)s，启动到出卡片 \(totalHomeReady)s", in: app)
        attach(app, "05-real-home-freeform-top")

        // 刚加的每个分类区块都要在首页上有自己的标题入口。歌曲卡片点了是播放，进分类要点标题。
        for name in Set(addedCategories) {
            let expected = addedCategories.filter { $0 == name }.count
            let entries = categoryEntries(name, in: app)
            let deadline = Date.now.addingTimeInterval(15)
            while entries.count < expected, Date.now < deadline { RunLoop.current.run(until: .now.addingTimeInterval(0.3)) }
            require(entries.count >= expected, "分类「\(name)」加了 \(expected) 块，首页只有 \(entries.count) 块", in: app)
        }

        let categoryEntry = categoryEntries(category, in: app).firstMatch
        require(scrollDown(to: categoryEntry, in: app) || scrollDown(to: categoryEntry, in: app), "首页上滚不到分类「\(category)」的入口", in: app)
        attach(app, "06a-category-entry")
        tapOnceWhenSettled(categoryEntry, "分类「\(category)」的入口")
        let sliceDetail = app.descendants(matching: .any)["home.freeform.sliceDetail"].firstMatch
        require(sliceDetail.waitForExistence(timeout: 10), "点分类「\(category)」必须进入分类详情页", in: app)
        require(app.staticTexts[category].firstMatch.waitForExistence(timeout: 5), "详情页标题必须是「\(category)」", in: app)
        // 随机播放只在这一类查到歌之后才出现。
        require(app.buttons["随机播放"].firstMatch.waitForExistence(timeout: 15), "分类「\(category)」的详情页必须列出歌曲", in: app)
        attach(app, "06-slice-detail-drilldown")
        tapOnceWhenSettled(app.navigationBars.buttons.element(boundBy: 0), "详情页的返回按钮")
        require(sliceDetail.waitForNonExistence(timeout: 10), "点返回后必须离开分类详情页", in: app)
        require(categoryEntry.waitForExistence(timeout: 10), "返回后必须回到自由首页", in: app)

        // 连续滚动整张自由首页画布，检视其余展示样式（横向列表/纵向列表/横向封面/封面拼贴/焦点大卡/封面网格）无崩溃或掉帧卡死
        for step in 1...4 {
            app.swipeUp()
            attach(app, "07-real-home-scroll-\(step)")
        }
        require(categoryEntry.exists && cardItems.firstMatch.exists, "全程滚动后自由首页的区块和卡片必须还在", in: app)

        // 5. 回到「设置 › 外观 › 首页」删除本次自检方案并恢复为「默认首页」
        app.terminate()
        app.launchEnvironment.removeValue(forKey: "PRIMUSE_OPEN_PAGE")
        app.launchEnvironment["PRIMUSE_OPEN_SETTINGS"] = "home.order"
        app.launch()

        XCTAssertTrue(switcher.waitForExistence(timeout: 30))
        deleteActiveSchemeIfNeeded(app, switcher: switcher)
        XCTAssertTrue(
            editorCanvas.waitForNonExistence(timeout: 10),
            "删除唯一下属方案或切回默认首页后必须回到默认首页编辑态"
        )
        attach(app, "08-settings-restored-classic")
    }

    // MARK: - Helpers

    /// 不满足时先留下当时的画面和界面元素树再报失败：`continueAfterFailure` 关着，失败之后就附不上了。
    private func require(
        _ condition: Bool, _ message: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line
    ) {
        guard !condition else { return }
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "failure-screen"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = "failure-tree"
        tree.lifetime = .keepAlways
        add(tree)
        XCTFail(message, file: file, line: line)
    }

    /// 在添加区块面板里选一个来源，返回它显示的名字。
    private func selectSourceTile(_ tileID: String, in app: XCUIApplication) -> String {
        let tile = app.buttons["home.freeform.editorSheet.\(tileID)"]
        // 面板刚打开时停在顶上，还没建出来的来源只会在下面。
        require(revealInSheet(tile, ifMissing: .below, in: app), "添加区块面板里滚不到来源 \(tileID): \(sheetPosition(of: tile, in: app))", in: app)
        // 按钮的读法是「图标, 名字」，名字在最后一段。
        let title = tile.label.components(separatedBy: CharacterSet(charactersIn: ",，")).last?
            .trimmingCharacters(in: .whitespaces) ?? ""
        require(!title.isEmpty, "来源 \(tileID) 没有名字: \(tile.label)", in: app)
        // 这一行只有一块时，按钮的外框是整行宽，正中间是空的：点靠左的图标和名字那一段。
        let frame = tile.frame
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.minX + min(60, frame.width * 0.3), dy: frame.midY))
            .tap()
        // 选中后名字会填进下面的标题栏，据此确认点到的就是这一块。
        let titleField = app.textFields.matching(NSPredicate(format: "value == %@", title)).firstMatch
        for _ in 0..<8 where !titleField.waitForExistence(timeout: 0.5) {
            guard let viewport = sheetViewport(in: app) else { break }
            dragSheet(by: -viewport.height * 0.35, viewport: viewport, in: app)
        }
        require(titleField.exists, "点了来源「\(title)」，标题栏没有跟着变", in: app)
        return title
    }

    private enum MissingRowSide { case above, below }

    /// 面板里内容真正露出来的那一块：标题栏以下、屏幕底边以上。面板不在时返回 nil。
    private func sheetViewport(in app: XCUIApplication) -> CGRect? {
        let save = app.buttons["home.freeform.editorSheet.save"]
        guard save.exists else { return nil }
        let bar = app.navigationBars.containing(.button, identifier: "home.freeform.editorSheet.save").firstMatch
        let barFrame = bar.exists ? bar.frame : save.frame.insetBy(dx: 0, dy: -8)
        var bottom = app.frame.maxY - 40
        // iPad 上面板不一定到屏幕底边，以里面的列表为准。
        let form = app.collectionViews.containing(
            NSPredicate(format: "identifier BEGINSWITH %@", "home.freeform.editorSheet.")
        ).firstMatch
        if form.exists { bottom = min(bottom, form.frame.maxY) }
        guard bottom - barFrame.maxY > 120 else { return nil }
        return CGRect(x: bar.exists ? barFrame.minX : app.frame.minX, y: barFrame.maxY,
                      width: bar.exists ? barFrame.width : app.frame.width, height: bottom - barFrame.maxY)
    }

    private func sheetPosition(of element: XCUIElement, in app: XCUIApplication) -> String {
        "frame=\(element.exists ? "\(element.frame)" : "missing"), viewport=\(sheetViewport(in: app).map { "\($0)" } ?? "missing")"
    }

    /// 等位置连续几次不变，返回停稳后的外框；不存在或一直在动时返回 nil。
    private func settledFrame(of element: XCUIElement) -> CGRect? {
        let deadline = Date.now.addingTimeInterval(4)
        var previous = CGRect.null
        var stableSamples = 0
        while Date.now < deadline {
            guard element.exists else { return nil }
            let frame = element.frame
            stableSamples = !frame.isEmpty && frame == previous ? stableSamples + 1 : 0
            if stableSamples >= 2 { return frame }
            previous = frame
            RunLoop.current.run(until: .now.addingTimeInterval(0.1))
        }
        return nil
    }

    /// 按位置把一行滚进面板的可见区：在上面就往下拖，在下面就往上拖，只拖差的那一段，不会越过去。
    /// 拖了却没动说明已经到头，马上停手，免得在顶上继续往下拖把面板关掉。
    private func revealInSheet(_ element: XCUIElement, ifMissing side: MissingRowSide, in app: XCUIApplication) -> Bool {
        var draggedFrom: CGRect?
        for _ in 0..<12 {
            _ = element.waitForExistence(timeout: 0.5)
            let frame = settledFrame(of: element)
            guard let viewport = sheetViewport(in: app) else { return false }
            guard let frame else {
                // 还在动就再等一轮；列表没建出这一行时才朝它那一侧找。
                if !element.exists {
                    dragSheet(by: viewport.height * (side == .above ? 0.35 : -0.35), viewport: viewport, in: app)
                }
                draggedFrom = nil
                continue
            }
            if frame.minY >= viewport.minY, frame.maxY <= viewport.maxY { return true }
            if frame == draggedFrom { return false }
            draggedFrom = frame
            // 多拖 34：露出边缘 24，再补上手势起步时不计入滚动的约 10。
            let distance = frame.minY < viewport.minY
                ? viewport.minY - frame.minY + 34
                : viewport.maxY - frame.maxY - 34
            dragSheet(by: distance, viewport: viewport, in: app)
        }
        return false
    }

    /// 在面板内容上拖一段，正数往下。落点都在可见区里，一次最多四成高，停住再松手不带惯性。
    private func dragSheet(by distance: CGFloat, viewport: CGRect, in app: XCUIApplication) {
        let limit = viewport.height * 0.4
        let clamped = min(max(distance, -limit), limit)
        let startY = viewport.minY + viewport.height * (clamped > 0 ? 0.3 : 0.7)
        let origin = app.coordinate(withNormalizedOffset: .zero)
        origin.withOffset(CGVector(dx: viewport.midX, dy: startY))
            .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: viewport.midX, dy: startY + clamped)),
                   withVelocity: .slow, thenHoldForDuration: 0.2)
    }

    /// 展示样式在面板最上面，选过来源后可能滚出去了：按位置滚回来再点。
    private func selectStyle(_ styleID: String, in app: XCUIApplication) {
        let button = app.buttons["home.freeform.editorSheet.style.\(styleID)"]
        let revealed = revealInSheet(button, ifMissing: .above, in: app)
        require(revealed && button.isHittable, "添加区块面板里点不到展示样式 \(styleID): \(sheetPosition(of: button, in: app))", in: app)
        tapOnceWhenSettled(button, "展示样式 \(styleID)")
    }

    /// 首页上某个分类的区块标题入口（按钮读法是「名字, 图标」）。
    private func categoryEntries(_ name: String, in app: XCUIApplication) -> XCUIElementQuery {
        app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND (label == %@ OR label BEGINSWITH %@ OR label BEGINSWITH %@)",
            "home.freeform.viewAll.", name, name + ",", name + "，"
        ))
    }

    private func configuredApp() -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
        app.launchEnvironment["PRIMUSE_DIAGNOSTIC_LOGGING"] = "off"
        app.launchEnvironment["PRIMUSE_NO_NOTIFICATION_PROMPT"] = "1"
        app.launchArguments = [
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-primuse.hasSeenOnboarding", "YES",
            "-primuse.iCloudSyncEnabled", "NO",
            "-primuse.notifyLongTasks", "NO",
            "-primuse.launch.consecutiveAborts", "0",
            "-primuse.launch.safeModeLatched", "NO",
            "-primuse.launch.backgroundLaunchRepairDone", "NO",
            "-primuse.navigation.mode.v1", "standard"
        ]
        return app
    }

    /// 等按钮能点且连续几次位置不变后只点一次。点了没反应由调用处的断言报出来，不补点。
    private func tapOnceWhenSettled(_ element: XCUIElement, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date.now.addingTimeInterval(8)
        var previous = CGRect.null
        var stableSamples = 0
        while stableSamples < 3, Date.now < deadline {
            let frame = element.exists ? element.frame : .null
            let ready = !frame.isEmpty && frame == previous && element.isEnabled && element.isHittable
            stableSamples = ready ? stableSamples + 1 : 0
            previous = frame
            if stableSamples < 3 { RunLoop.current.run(until: .now.addingTimeInterval(0.1)) }
        }
        XCTAssertEqual(stableSamples, 3, "\(name)一直没有停稳: \(previous)", file: file, line: line)
        element.tap()
    }

    /// 在打开的面板里往下找一行，找到能点为止。每次只拖一小段，不会一下越过去；到底还没有就返回 false。
    private func scrollDown(to element: XCUIElement, in app: XCUIApplication) -> Bool {
        for _ in 0..<10 {
            if element.waitForExistence(timeout: 0.5), element.isHittable { return true }
            drag(app, from: 0.80, to: 0.55)
        }
        return element.exists && element.isHittable
    }

    /// 回到面板顶上等 `element` 出现。看得到「当前方案」就是到顶了，之后只等不拖，免得把面板拉下去关掉。
    private func scrollToTop(revealing element: XCUIElement, in app: XCUIApplication, timeout: TimeInterval) -> Bool {
        let top = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "当前方案")).firstMatch
        let deadline = Date.now.addingTimeInterval(timeout)
        while Date.now < deadline {
            if element.exists, element.isHittable { return true }
            if top.exists, top.isHittable {
                RunLoop.current.run(until: .now.addingTimeInterval(0.2))
            } else {
                drag(app, from: 0.55, to: 0.80)
            }
        }
        return element.exists && element.isHittable
    }

    private func drag(_ app: XCUIApplication, from start: CGFloat, to end: CGFloat) {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: start))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: end)),
                   withVelocity: .slow, thenHoldForDuration: 0.1)
    }

    private func firstExistingButton(
        in app: XCUIApplication,
        identifiers: [String],
        timeout: TimeInterval
    ) -> XCUIElement {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            for id in identifiers {
                let byID = app.buttons[id].firstMatch
                if byID.exists { return byID }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        return app.buttons[identifiers[0]].firstMatch
    }

    private func isFreeformEditor(_ app: XCUIApplication) -> Bool {
        app.descendants(matching: .any)["home.freeform.canvas"].firstMatch.exists
    }

    private func deleteActiveSchemeIfNeeded(_ app: XCUIApplication, switcher: XCUIElement) {
        guard isFreeformEditor(app) else { return }
        let customize = app.buttons["interfaceEditor.home.customize"]
        guard customize.waitForExistence(timeout: 5) else { return }
        customize.tap()
        let deleteButton = app.buttons["home.scheme.deleteActive"]
        _ = app.buttons["home.scheme.done"].waitForExistence(timeout: 5)
        if scrollDown(to: deleteButton, in: app) {
            deleteButton.tap()
            let confirmDelete = firstExistingButton(in: app, identifiers: ["home.scheme.confirmDelete", "删除"], timeout: 5)
            if confirmDelete.exists {
                confirmDelete.tap()
            }
        }
        let done = app.buttons["home.scheme.done"]
        if done.waitForExistence(timeout: 3) { done.tap() }
        if isFreeformEditor(app) {
            switcher.tap()
            let classicBtn = firstExistingButton(
                in: app,
                identifiers: ["home.freeform.menu.classic", "默认首页"],
                timeout: 5
            )
            if classicBtn.exists {
                classicBtn.tap()
            }
        }
    }

    private func restoreClassicHomeAndCleanSchemes(_ app: XCUIApplication, candidateNames: [String]) {
        app.terminate()
        app.launchEnvironment.removeValue(forKey: "PRIMUSE_OPEN_PAGE")
        app.launchEnvironment["PRIMUSE_OPEN_SETTINGS"] = "home.order"
        app.launch()

        let switcher = app.buttons["interfaceEditor.home.layoutSwitcher"]
        if switcher.waitForExistence(timeout: 30) {
            // 如果当前仍停留在新建方案上，先删除它
            deleteActiveSchemeIfNeeded(app, switcher: switcher)
            // 再检查菜单里是否还有残留的测试方案名称
            for name in candidateNames where !name.isEmpty && name != "默认首页" {
                if switcher.exists && switcher.isHittable {
                    switcher.tap()
                    let leftover = app.buttons[name].firstMatch
                    if leftover.waitForExistence(timeout: 1.5) {
                        leftover.tap()
                        _ = app.buttons["home.freeform.addBlock"].waitForExistence(timeout: 4)
                        deleteActiveSchemeIfNeeded(app, switcher: switcher)
                    } else {
                        // 收起菜单
                        let classic = firstExistingButton(
                            in: app,
                            identifiers: ["home.freeform.menu.classic", "默认首页"],
                            timeout: 2
                        )
                        if classic.exists { classic.tap() }
                    }
                }
            }
        }

        // 最后回到正常默认首页确认状态干净，不把设备留在设置深层页面
        app.terminate()
        app.launchEnvironment.removeValue(forKey: "PRIMUSE_OPEN_SETTINGS")
        app.launchEnvironment["PRIMUSE_OPEN_PAGE"] = "home"
        app.launch()
        _ = app.descendants(matching: .any)["home.page.overview"].firstMatch.waitForExistence(timeout: 25)
        attach(app, "09-teardown-confirmed-classic-home")
        app.terminate()
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        Thread.sleep(forTimeInterval: 0.8)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
