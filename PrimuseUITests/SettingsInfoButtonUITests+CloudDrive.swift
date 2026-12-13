import XCTest

extension SettingsInfoButtonUITests {
    func testCloudDriveCreateEditAndReauthorizeOnSYQ() {
        continueAfterFailure = false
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
            "-primuse.launch.backgroundLaunchRepairDone", "NO"
        ]
        addTeardownBlock { @MainActor in
            app.terminate()
            let normal = XCUIApplication(bundleIdentifier: "com.welape.yuanyin")
            normal.launch()
            let home = normal.tabBars.buttons.element(boundBy: 0)
            if home.waitForExistence(timeout: 12) { home.tap() }
        }
        app.launch()

        // 1. Navigate to 设置 -> 音乐源管理
        let settingsTab = app.tabBars.buttons["设置"].firstMatch
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 25), "Settings tab missing")
        settingsTab.tap()
        let sourcesRow = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "音乐源管理")).firstMatch
        if !sourcesRow.waitForExistence(timeout: 5) {
            app.staticTexts["音乐源管理"].firstMatch.tap()
        } else {
            sourcesRow.tap()
        }
        let addBtn = app.buttons["sources.add"].firstMatch
        XCTAssertTrue(addBtn.waitForExistence(timeout: 15), "sources.add button missing")
        attach(app, "01-sources-initial")

        func scrollTo(_ element: XCUIElement, maxSwipes: Int = 10) -> Bool {
            if element.exists && element.isHittable { return true }
            for _ in 0..<maxSwipes {
                app.swipeUp()
                if element.exists && element.isHittable { return true }
            }
            for _ in 0..<maxSwipes {
                app.swipeDown()
                if element.exists && element.isHittable { return true }
            }
            return element.exists
        }

        func clearAndType(_ field: XCUIElement, _ text: String) {
            XCTAssertTrue(field.waitForExistence(timeout: 8), "Field missing for \(text)")
            field.tap()
            let current = (field.value as? String) ?? ""
            if !current.isEmpty {
                // Tap near trailing edge and delete all characters
                field.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
                let deletes = String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count + 4)
                field.typeText(deletes)
            }
            field.typeText(text)
        }

        func tapTopCancel() {
            let cancel = app.navigationBars.buttons["取消"].firstMatch
            if cancel.waitForExistence(timeout: 5) {
                cancel.tap()
            } else {
                app.buttons["取消"].firstMatch.tap()
            }
        }

        func openAddSource(typeName: String) {
            XCTAssertTrue(addBtn.waitForExistence(timeout: 10))
            addBtn.tap()
            let item = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", typeName)).firstMatch
            let fallback = app.staticTexts[typeName].firstMatch
            if !scrollTo(item, maxSwipes: 6) {
                _ = scrollTo(fallback, maxSwipes: 6)
                XCTAssertTrue(fallback.exists, "Source type \(typeName) not found")
                fallback.tap()
            } else {
                item.tap()
            }
        }

        func deleteSourceCard(named name: String) {
            let card = app.staticTexts[name].firstMatch
            XCTAssertTrue(scrollTo(card, maxSwipes: 10), "Card \(name) not found to delete")
            card.press(forDuration: 1.0)
            let deleteBtn = app.buttons["删除"].firstMatch
            XCTAssertTrue(deleteBtn.waitForExistence(timeout: 5), "Delete context item missing for \(name)")
            deleteBtn.tap()
        }

        // === CASE 1: 115 网盘 ===
        openAddSource(typeName: "115 网盘")
        XCTAssertTrue(app.navigationBars["115 网盘"].waitForExistence(timeout: 8))
        // Verify NO extra "完成" button in 115 creation sheet
        XCTAssertFalse(app.navigationBars.buttons["完成"].exists, "Unexpected extra 完成 button on 115 AddSourceView")
        let nameField115 = app.textFields.element(boundBy: 0)
        clearAndType(nameField115, "QA-115-Temp")
        let nextBtn = app.navigationBars.buttons["下一步"].firstMatch
        XCTAssertTrue(nextBtn.waitForExistence(timeout: 5))
        nextBtn.tap()

        // Connection sheet opens for 115
        let tokenTab = app.buttons["使用 Refresh Token"].firstMatch
        XCTAssertTrue(tokenTab.waitForExistence(timeout: 12), "115 connection view did not show Refresh Token tab")
        XCTAssertFalse(app.navigationBars.buttons["完成"].exists, "Unexpected extra 完成 button on 115 CloudDriveConnectionView")
        attach(app, "02-115-new-connection")
        tapTopCancel()

        // Context menu -> 重新登录
        let card115 = app.staticTexts["QA-115-Temp"].firstMatch
        XCTAssertTrue(scrollTo(card115, maxSwipes: 10), "QA-115-Temp card missing")
        card115.press(forDuration: 1.0)
        let reauthMenu115 = app.buttons["重新登录"].firstMatch
        XCTAssertTrue(reauthMenu115.waitForExistence(timeout: 6), "115 context menu missing 重新登录")
        attach(app, "03-115-context-menu")
        reauthMenu115.tap()
        XCTAssertTrue(tokenTab.waitForExistence(timeout: 10), "115 reauth did not open setup view")
        tokenTab.tap()
        XCTAssertTrue(app.buttons["连接"].firstMatch.waitForExistence(timeout: 5))
        attach(app, "04-115-reauth-token")
        tapTopCancel()

        // Enter 115 detail/files page -> More menu -> 重新登录 & 编辑
        XCTAssertTrue(scrollTo(card115, maxSwipes: 6))
        card115.tap()
        let moreBtn = app.navigationBars.buttons["更多"].firstMatch
        XCTAssertTrue(moreBtn.waitForExistence(timeout: 10), "SourceFilesView More button missing")
        moreBtn.tap()
        let moreReauth = app.buttons["重新登录"].firstMatch
        XCTAssertTrue(moreReauth.waitForExistence(timeout: 5), "SourceFilesView More menu missing 重新登录")
        attach(app, "05-115-files-more-menu")
        moreReauth.tap()
        XCTAssertTrue(tokenTab.waitForExistence(timeout: 10), "115 More->重新登录 did not open setup")
        tapTopCancel()

        // More -> 编辑 -> verify 重新登录 inside Edit form -> open -> cancel -> rename & save
        XCTAssertTrue(moreBtn.waitForExistence(timeout: 8))
        moreBtn.tap()
        let editMenuItem = app.buttons["编辑"].firstMatch
        XCTAssertTrue(editMenuItem.waitForExistence(timeout: 5))
        editMenuItem.tap()
        XCTAssertTrue(app.navigationBars["编辑音乐源"].waitForExistence(timeout: 8))
        let editReauth115 = app.buttons["重新登录"].firstMatch
        XCTAssertTrue(editReauth115.waitForExistence(timeout: 5), "115 Edit form missing 重新登录")
        attach(app, "06-115-edit-sheet")
        editReauth115.tap()
        XCTAssertTrue(tokenTab.waitForExistence(timeout: 10), "115 Edit->重新登录 sheet did not open")
        attach(app, "07-115-edit-reauth")
        tapTopCancel()
        XCTAssertTrue(app.navigationBars["编辑音乐源"].waitForExistence(timeout: 6))
        clearAndType(app.textFields.element(boundBy: 0), "QA-115-Edited")
        app.navigationBars.buttons["保存"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["QA-115-Edited"].waitForExistence(timeout: 8), "115 rename did not persist")
        app.navigationBars.buttons.element(boundBy: 0).tap() // back to SourcesView
        XCTAssertTrue(addBtn.waitForExistence(timeout: 8))
        deleteSourceCard(named: "QA-115-Edited")

        // === CASE 2: 百度网盘 (built-in OAuth) ===
        openAddSource(typeName: "百度网盘")
        XCTAssertTrue(app.navigationBars["百度网盘"].waitForExistence(timeout: 8))
        clearAndType(app.textFields.element(boundBy: 0), "QA-Baidu-Temp")
        app.navigationBars.buttons["下一步"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["QA-Baidu-Temp"].waitForExistence(timeout: 10))
        tapTopCancel()

        let cardBaidu = app.staticTexts["QA-Baidu-Temp"].firstMatch
        XCTAssertTrue(scrollTo(cardBaidu, maxSwipes: 10), "QA-Baidu-Temp card missing")
        cardBaidu.press(forDuration: 1.0)
        let reauthBaidu = app.buttons["重新登录"].firstMatch
        XCTAssertTrue(reauthBaidu.waitForExistence(timeout: 6), "Baidu context menu missing 重新登录")
        reauthBaidu.tap()
        let useSignedIn = app.buttons["使用已登录账号"].firstMatch
        let loginOther = app.buttons["登录其他账号"].firstMatch
        XCTAssertTrue(useSignedIn.waitForExistence(timeout: 10), "Baidu reauth missing 使用已登录账号")
        XCTAssertTrue(loginOther.waitForExistence(timeout: 5), "Baidu reauth missing 登录其他账号")
        attach(app, "08-baidu-reauth-account-choice")
        tapTopCancel()

        XCTAssertTrue(scrollTo(cardBaidu, maxSwipes: 6))
        cardBaidu.tap()
        XCTAssertTrue(moreBtn.waitForExistence(timeout: 10))
        moreBtn.tap()
        XCTAssertTrue(app.buttons["重新登录"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["编辑"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["编辑音乐源"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["重新登录"].firstMatch.waitForExistence(timeout: 5), "Baidu Edit missing 重新登录")
        clearAndType(app.textFields.element(boundBy: 0), "QA-Baidu-Edited")
        app.navigationBars.buttons["保存"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["QA-Baidu-Edited"].waitForExistence(timeout: 8))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(addBtn.waitForExistence(timeout: 8))
        deleteSourceCard(named: "QA-Baidu-Edited")

        // === CASE 3: 阿里云盘 (custom OAuth Client ID + Secret preservation) ===
        openAddSource(typeName: "阿里云盘")
        XCTAssertTrue(app.navigationBars["阿里云盘"].waitForExistence(timeout: 8))
        clearAndType(app.textFields.element(boundBy: 0), "QA-Aliyun-Temp")
        let clientIDField = app.textFields["客户端 ID / App Key"].firstMatch
        clearAndType(clientIDField, "qa-aliyun-id-123")
        let secretField = app.secureTextFields["客户端密钥（可选）"].firstMatch
        if secretField.waitForExistence(timeout: 4) {
            secretField.tap()
            secretField.typeText("qa-aliyun-secret-xyz")
        }
        app.navigationBars.buttons["下一步"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["QA-Aliyun-Temp"].waitForExistence(timeout: 10))
        tapTopCancel()

        // Edit Aliyun: rename with blank secret -> preserves Keychain credentials!
        let cardAliyun = app.staticTexts["QA-Aliyun-Temp"].firstMatch
        XCTAssertTrue(scrollTo(cardAliyun, maxSwipes: 10), "QA-Aliyun-Temp card missing")
        cardAliyun.press(forDuration: 1.0)
        app.buttons["编辑"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["编辑音乐源"].waitForExistence(timeout: 8))
        let editReauthAliyun = app.buttons["重新登录"].firstMatch
        XCTAssertTrue(editReauthAliyun.waitForExistence(timeout: 5))
        XCTAssertTrue(editReauthAliyun.isEnabled, "Aliyun 重新登录 should be enabled when credentials unchanged")
        clearAndType(app.textFields.element(boundBy: 0), "QA-Aliyun-Edited")
        app.navigationBars.buttons["保存"].firstMatch.tap()
        XCTAssertFalse(app.alerts.firstMatch.waitForExistence(timeout: 1), "Unexpected credential save error on Aliyun rename")

        // Re-open Edit on QA-Aliyun-Edited -> test unsaved change disables button, revert enables, reauth reaches readyToAuth!
        let cardAliyunEdited = app.staticTexts["QA-Aliyun-Edited"].firstMatch
        XCTAssertTrue(scrollTo(cardAliyunEdited, maxSwipes: 10), "QA-Aliyun-Edited card missing")
        cardAliyunEdited.press(forDuration: 1.0)
        app.buttons["编辑"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["编辑音乐源"].waitForExistence(timeout: 8))
        XCTAssertTrue(editReauthAliyun.waitForExistence(timeout: 5))
        XCTAssertTrue(editReauthAliyun.isEnabled)
        attach(app, "09-aliyun-edit-sheet")

        // Dirty Client ID -> button disables; revert -> button re-enables
        let editClientID = app.textFields["客户端 ID / App Key"].firstMatch
        editClientID.tap()
        editClientID.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        editClientID.typeText("9")
        XCTAssertFalse(editReauthAliyun.isEnabled, "Aliyun 重新登录 should disable on unsaved Client ID edit")
        editClientID.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertTrue(editReauthAliyun.isEnabled, "Aliyun 重新登录 should re-enable after reverting Client ID")

        // Launch reauthorization -> must reach OAuth account choice (NOT missing-credentials setup guide!)
        editReauthAliyun.tap()
        XCTAssertTrue(useSignedIn.waitForExistence(timeout: 10), "Aliyun reauth failed to keep stored credentials")
        XCTAssertTrue(loginOther.waitForExistence(timeout: 5))
        attach(app, "10-aliyun-reauth-after-edit")
        tapTopCancel()
        XCTAssertTrue(app.navigationBars["编辑音乐源"].waitForExistence(timeout: 6))
        tapTopCancel()

        // Delete QA-Aliyun-Edited and wait for undo-toast soft delete commit (~5s)
        deleteSourceCard(named: "QA-Aliyun-Edited")
        Thread.sleep(forTimeInterval: 5.5)
        attach(app, "11-sources-after-cleanup")

        // Purge temporary QA-* sources from 最近删除 so SYQ stays spotless
        app.navigationBars.buttons.element(boundBy: 0).tap() // back to 设置
        let recentRow = app.staticTexts["最近删除"].firstMatch
        if recentRow.waitForExistence(timeout: 6) {
            recentRow.tap()
            for qaName in ["QA-115-Edited", "QA-Baidu-Edited", "QA-Aliyun-Edited"] {
                let row = app.staticTexts[qaName].firstMatch
                if row.waitForExistence(timeout: 3) {
                    row.swipeLeft()
                    let purgeBtn = app.buttons["彻底删除"].firstMatch
                    if purgeBtn.waitForExistence(timeout: 3) {
                        purgeBtn.tap()
                        _ = waitForNonExistence(row, timeout: 5)
                    }
                }
            }
            attach(app, "12-recently-deleted-cleaned")
        }
    }
}
