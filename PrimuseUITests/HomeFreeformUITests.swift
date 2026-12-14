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
        arrangeDone.tap()
        XCTAssertTrue(arrangeDone.waitForNonExistence(timeout: 8))

        // 2. 在「自定义」里按曲库生成示例方案（区块来自曲库里真实有的语种、流派、年代）
        customize.tap()
        let newStarter = app.buttons["home.scheme.newStarter"]
        XCTAssertTrue(newStarter.waitForExistence(timeout: 8), "自定义面板中必须提供按曲库生成方案的入口")
        newStarter.tap()
        let schemeName = app.textFields["home.scheme.name"]
        XCTAssertTrue(schemeName.waitForExistence(timeout: 15), "生成方案后自定义面板应切到该方案的设置")
        let createdName = (schemeName.value as? String) ?? ""
        if !createdName.isEmpty {
            createdSchemeNames.append(createdName)
        }
        attach(app, "02a-customize-sheet-new-scheme")
        app.buttons["home.scheme.done"].tap()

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

        let firstSuggestion = app.buttons["home.freeform.editorSheet.suggestion.0"]
        if firstSuggestion.waitForExistence(timeout: 5) && firstSuggestion.isHittable {
            firstSuggestion.tap()
        }
        app.buttons["home.freeform.editorSheet.style.collageCard"].tap()
        attach(app, "03-block-editor-sheet-8-styles")
        saveSheetButton.tap()
        XCTAssertTrue(saveSheetButton.waitForNonExistence(timeout: 8))

        // 再添加「无损高解析 -> 焦点大卡」与曲库第二类 -> 封面网格，让 8 种卡片形态同屏齐聚
        for (tileID, styleID) in [("preset.lossless", "heroBanner"), ("suggestion.1", "coverGrid")] {
            addBlock.tap()
            XCTAssertTrue(saveSheetButton.waitForExistence(timeout: 8))
            let presetBtn = app.buttons["home.freeform.editorSheet.\(tileID)"]
            if presetBtn.waitForExistence(timeout: 5) {
                if !presetBtn.isHittable { app.swipeUp() }
                if presetBtn.isHittable { presetBtn.tap() }
            }
            let styleBtn = app.buttons["home.freeform.editorSheet.style.\(styleID)"]
            if !styleBtn.isHittable { app.swipeDown() }
            XCTAssertTrue(styleBtn.waitForExistence(timeout: 5))
            styleBtn.tap()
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

        let homeCanvas = app.descendants(matching: .any)["home.freeform.canvas"].firstMatch
        XCTAssertTrue(homeCanvas.waitForExistence(timeout: 45), "真实首页必须渲染自由排版画布")
        XCTAssertFalse(app.buttons["interfaceEditor.home.customize"].exists, "当前应处于真实首页而非设置编辑器")

        let cardItems = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "home.freeform.item."))
        let resolveStart = Date()
        XCTAssertTrue(cardItems.firstMatch.waitForExistence(timeout: 15), "自由首页区块必须在实机曲库中解析出真实卡片")
        let resolveElapsed = Date().timeIntervalSince(resolveStart)
        let totalHomeReady = Date().timeIntervalSince(launchStart)
        XCTContext.runActivity(
            named: String(format: "FreeformHomeTiming resolve=%.3fs launchToCards=%.3fs visibleItems=%d", resolveElapsed, totalHomeReady, cardItems.count)
        ) { _ in }
        XCTAssertLessThan(resolveElapsed, 10.0, "大曲库自由首页首屏数据解析耗时过长: \(resolveElapsed)s")
        attach(app, "05-real-home-freeform-top")

        // 先测顶部华语分类组磁贴点击下钻分类详情页（测试 ruleSlice 快速 SQL 列表）
        let firstTile = cardItems.firstMatch
        if firstTile.exists && firstTile.isHittable {
            firstTile.tap()
            let sliceDetail = app.descendants(matching: .any)["home.freeform.sliceDetail"].firstMatch
            XCTAssertTrue(sliceDetail.waitForExistence(timeout: 10), "点击分类块必须平滑下钻到分类详情页且不卡死")
            attach(app, "06-slice-detail-drilldown")
            let backBtn = app.navigationBars.buttons.element(boundBy: 0)
            if backBtn.exists && backBtn.isHittable {
                backBtn.tap()
                XCTAssertTrue(homeCanvas.waitForExistence(timeout: 10))
            }
        }

        // 连续滚动整张自由首页画布，检视其余展示样式（横向列表/纵向列表/横向封面/封面拼贴/焦点大卡/封面网格）无崩溃或掉帧卡死
        for step in 1...4 {
            app.swipeUp()
            attach(app, "07-real-home-scroll-\(step)")
        }
        XCTAssertTrue(homeCanvas.exists, "全程滚动后自由首页画布必须保持存活")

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
        if deleteButton.waitForExistence(timeout: 5) {
            if !deleteButton.isHittable { app.swipeUp() }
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
