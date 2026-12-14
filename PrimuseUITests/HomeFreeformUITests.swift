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

        // 1. 进入「设置 › 外观 › 首页」，校验右上角布局切换胶囊与恢复按钮并存且不重叠、不挤压标题
        app.launchEnvironment["PRIMUSE_OPEN_SETTINGS"] = "home.order"
        app.launch()

        let switcher = app.buttons["interfaceEditor.home.layoutSwitcher"]
        XCTAssertTrue(switcher.waitForExistence(timeout: 45), "设置 › 外观 › 首页右上角必须显示布局方案切换菜单")
        let restore = app.buttons["interfaceEditor.home.restore"]
        XCTAssertTrue(restore.waitForExistence(timeout: 10), "默认首页模式下必须保留恢复默认按钮")
        XCTAssertTrue(switcher.isHittable)
        XCTAssertTrue(restore.isHittable)
        XCTAssertFalse(
            switcher.frame.intersects(restore.frame),
            "右上角方案胶囊与恢复按钮不得重叠: switcher=\(switcher.frame), restore=\(restore.frame)"
        )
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

        // 2. 从右上角新建示例自由排版方案（覆盖块状/小卡片/横向列表/列表/横向封面 5 种默认区块）
        switcher.tap()
        let newStarter = firstExistingButton(
            in: app,
            identifiers: ["home.freeform.menu.newStarter", "新建示例自由排版…"],
            timeout: 8
        )
        XCTAssertTrue(newStarter.exists, "方案菜单中必须提供新建示例自由排版入口")
        newStarter.tap()

        let createButton = firstExistingButton(
            in: app,
            identifiers: ["创建方案"],
            timeout: 8
        )
        XCTAssertTrue(createButton.exists, "新建方案弹窗必须显示创建方案按钮")
        if let field = app.alerts.textFields.firstMatch.exists ? app.alerts.textFields.firstMatch : nil {
            let currentText = (field.value as? String) ?? ""
            if !currentText.isEmpty {
                createdSchemeNames.append(currentText)
            }
        }
        createButton.tap()

        let addBlockToolbar = app.buttons["interfaceEditor.home.addFreeformBlock"]
        XCTAssertTrue(addBlockToolbar.waitForExistence(timeout: 10), "切换到自由排版后右上角应切换为添加区块按钮")
        let editorCanvas = app.descendants(matching: .any)["home.freeform.canvas"].firstMatch
        XCTAssertTrue(editorCanvas.waitForExistence(timeout: 10), "编辑态画布必须立即渲染")
        let activeLabel = switcher.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !activeLabel.isEmpty && activeLabel != "默认首页" && !createdSchemeNames.contains(activeLabel) {
            createdSchemeNames.append(activeLabel)
        }
        attach(app, "02-settings-freeform-starter-editor")

        // 3. 打开添加区块面板，核对全部 8 种展示样式示意图直选，并补齐其余 3 种样式（封面拼贴 / 焦点大卡 / 封面网格）
        addBlockToolbar.tap()
        let saveSheetButton = app.buttons["home.freeform.editorSheet.save"]
        XCTAssertTrue(saveSheetButton.waitForExistence(timeout: 10), "添加区块面板必须显示保存按钮")

        for styleID in Self.allDisplayStyleIDs {
            let styleBtn = app.buttons["home.freeform.editorSheet.style.\(styleID)"]
            XCTAssertTrue(styleBtn.waitForExistence(timeout: 5), "缺少展示样式直选按钮: \(styleID)")
        }

        let ninetiesPreset = app.buttons["home.freeform.editorSheet.preset.nineties"]
        if ninetiesPreset.waitForExistence(timeout: 5) && ninetiesPreset.isHittable {
            ninetiesPreset.tap()
        }
        app.buttons["home.freeform.editorSheet.style.collageCard"].tap()
        attach(app, "03-block-editor-sheet-8-styles")
        saveSheetButton.tap()
        XCTAssertTrue(saveSheetButton.waitForNonExistence(timeout: 8))

        // 再添加「无损高解析 -> 焦点大卡」与「摇滚与独立 -> 封面网格」，让 8 种卡片形态同屏齐聚
        for (presetID, styleID) in [("lossless", "heroBanner"), ("rock", "coverGrid")] {
            addBlockToolbar.tap()
            XCTAssertTrue(saveSheetButton.waitForExistence(timeout: 8))
            let presetBtn = app.buttons["home.freeform.editorSheet.preset.\(presetID)"]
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
        XCTAssertFalse(app.buttons["interfaceEditor.home.restore"].exists, "当前应处于真实首页而非设置编辑器")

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
            app.buttons["interfaceEditor.home.restore"].waitForExistence(timeout: 10),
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

    private func deleteActiveSchemeIfNeeded(_ app: XCUIApplication, switcher: XCUIElement) {
        guard !app.buttons["interfaceEditor.home.restore"].exists else { return }
        switcher.tap()
        let deleteMenuBtn = firstExistingButton(
            in: app,
            identifiers: ["home.freeform.menu.deleteActive", "删除当前方案"],
            timeout: 5
        )
        if deleteMenuBtn.exists {
            deleteMenuBtn.tap()
            let confirmDelete = firstExistingButton(in: app, identifiers: ["删除"], timeout: 5)
            if confirmDelete.exists {
                confirmDelete.tap()
            }
        }
        if !app.buttons["interfaceEditor.home.restore"].waitForExistence(timeout: 4) {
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
            if !app.buttons["interfaceEditor.home.restore"].exists {
                deleteActiveSchemeIfNeeded(app, switcher: switcher)
            }
            // 再检查菜单里是否还有残留的测试方案名称
            for name in candidateNames where !name.isEmpty && name != "默认首页" {
                if switcher.exists && switcher.isHittable {
                    switcher.tap()
                    let leftover = app.buttons[name].firstMatch
                    if leftover.waitForExistence(timeout: 1.5) {
                        leftover.tap()
                        _ = app.buttons["interfaceEditor.home.addFreeformBlock"].waitForExistence(timeout: 4)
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
