import XCTest

final class PhoneFlowTests: XCTestCase {
    @MainActor
    func testPhotoQueryShowsEditableDatePlaceAndVisualFilters() throws {
        let app = XCUIApplication()
        app.launch()
        app.tabBars.buttons["搜图"].tap()
        let source = app.segmentedControls["photoSearchSource"]
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        source.buttons["系统相册"].tap()
        let query = app.textFields["photoQueryInput"]
        query.tap()
        query.typeText("2011年6月3号在杭州拍的小狗")
        app.buttons["submitPhotoQuery"].tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let fullAccess = springboard.buttons.matching(NSPredicate(format: "label IN %@",
            ["Allow Full Access", "Allow Access to All Photos", "允许完全访问", "允许访问所有照片", "允许完整访问"])).firstMatch
        if fullAccess.waitForExistence(timeout: 6) { fullAccess.tap() }
        let date = app.staticTexts["photoParsedDate"]
        XCTAssertTrue(date.waitForExistence(timeout: 90))
        XCTAssertTrue(date.label.contains("2011-06-03"))
        XCTAssertTrue(app.staticTexts["photoParsedPlace"].label.contains("杭州"))
        XCTAssertTrue(app.staticTexts["photoParsedVisual"].label.contains("狗"))
        let edit = app.buttons["editPhotoFilters"]
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: edit)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 30), .completed)
        XCTAssertEqual(app.staticTexts["photoResultCount"].label, "2 张")
        let preview = app.buttons.matching(identifier: "photoResultTile").firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Photo search results after date, GPS and visual ranking"
        proof.lifetime = .keepAlways
        add(proof)
        preview.tap()
        XCTAssertTrue(app.navigationBars["照片"].buttons["完成"].waitForExistence(timeout: 5))
        app.navigationBars["照片"].buttons["完成"].tap()
        edit.tap()
        let dateField = app.textFields["photoDateEdit"]
        XCTAssertTrue(dateField.waitForExistence(timeout: 5))
        dateField.tap()
        let oldValue = dateField.value as? String ?? ""
        dateField.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: oldValue.count) + "2090-05-04")
        app.buttons["applyPhotoFilters"].tap()
        let edited = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "2090-05-04"), object: date)
        XCTAssertEqual(XCTWaiter.wait(for: [edited], timeout: 20), .completed)
        XCTAssertTrue(app.staticTexts["photoResultCount"].waitForExistence(timeout: 15))
        XCTAssertEqual(app.staticTexts["photoResultCount"].label, "0 张")
    }

    @MainActor
    func testTextToSpeechPlaybackAndPersistedHistory() throws {
        let app = XCUIApplication(); app.launch(); app.tabBars.buttons["配音"].tap()
        XCTAssertTrue(app.buttons["试一段中文"].waitForExistence(timeout: 5))
        app.buttons["试一段中文"].tap()
        app.buttons["generateSpeech"].tap()
        let play = app.buttons.matching(NSPredicate(format: "label == %@", "播放配音")).firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 90))
        if !play.isHittable { app.swipeUp() }
        play.tap()
        let pause = app.buttons.matching(NSPredicate(format: "label == %@", "暂停配音")).firstMatch
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        pause.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label == %@", "导出 WAV")).firstMatch.exists)
        app.terminate(); app.launch(); app.tabBars.buttons["配音"].tap()
        app.swipeUp()
        XCTAssertTrue(app.buttons.matching(identifier: "speechHistoryItem").firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(app.state, .runningForeground)
    }
    @MainActor
    func testStickerProcessingSurvivesAShortTripToTheHomeScreen() throws {
        let app = XCUIApplication(); app.launch(); app.tabBars.buttons["生图"].tap()
        let prompt = app.textFields["imagePrompt"]
        let multiline = app.textViews["imagePrompt"]
        let input = prompt.exists ? prompt : multiline
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        input.typeText("一只橙色狐狸坐在绿色草地上，绘本风格，柔和的阳光，简单背景，清晰的主体")
        if app.buttons["完成"].exists { app.buttons["完成"].tap() }
        app.buttons["generateImage"].tap()
        // SwiftUI propagates the progress card's identifier to its children.
        // Check the visible background status within that running-task card.
        let protection = app.staticTexts.matching(identifier: "taskProgress")
            .matching(NSPredicate(format: "label CONTAINS %@", "后台")).firstMatch
        XCTAssertTrue(protection.waitForExistence(timeout: 5))
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 2)
        app.activate()
        XCTAssertTrue(app.buttons["latestGeneratedImage"].waitForExistence(timeout: 90))
        XCTAssertEqual(app.state, .runningForeground)
    }
    @MainActor
    func testBundledStickerGenerationAndHistoryAfterRelaunch() throws {
        let app = XCUIApplication(); app.launch()
        app.tabBars.buttons["生图"].tap()
        let modes = app.segmentedControls["imageMode"]
        XCTAssertTrue(modes.waitForExistence(timeout: 5))
        XCTAssertTrue(modes.buttons["轻量贴纸"].isSelected)
        modes.buttons["通用生图"].tap(); modes.buttons["轻量贴纸"].tap()
        app.buttons["狐狸贴纸"].tap()
        app.buttons["generateImage"].tap()
        XCTAssertTrue(app.buttons["latestGeneratedImage"].waitForExistence(timeout: 90))
        XCTAssertTrue(app.staticTexts["imageTiming"].exists)
        app.buttons["latestGeneratedImage"].tap()
        XCTAssertTrue(app.buttons["分享图片"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "轻量贴纸 · 种子")).firstMatch.exists)
        app.buttons["完成"].tap()
        app.terminate(); app.launch(); app.tabBars.buttons["生图"].tap()
        app.swipeUp()
        XCTAssertTrue(app.staticTexts["我的创作"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.state, .runningForeground)
    }
    @MainActor
    func testVideoCaptionsEditingAndPersistence() throws {
        let app = XCUIApplication()
        app.launch()
        let sample = app.buttons["openDemo"]
        if sample.waitForExistence(timeout: 10) { sample.tap() }
        else {
            app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "从视频到字幕")).firstMatch.tap()
        }
        XCTAssertTrue(app.buttons["playPause"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["speechEngine"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.segmentedControls["speechMode"].exists)
        app.buttons["playPause"].tap()
        XCTAssertTrue(app.staticTexts["currentCaption"].waitForExistence(timeout: 8))
        app.buttons["playPause"].tap()
        let edit = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "edit-")).firstMatch
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        edit.tap()
        let editor = app.textViews["captionEditor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.tap()
        editor.typeText(" 已核对")
        app.buttons["saveCaption"].tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "已核对")).firstMatch.waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "从视频到字幕")).firstMatch.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "已核对")).firstMatch.waitForExistence(timeout: 5))
    }

    @MainActor
    func testRepeatedTabSwitchesAndModelSheet() throws {
        let app = XCUIApplication()
        app.launch()
        for _ in 0..<8 {
            for name in ["搜图", "生图", "配音", "视频"] {
                app.tabBars.buttons[name].tap()
                XCTAssertTrue(app.buttons["modelsButton"].waitForExistence(timeout: 3))
            }
            app.buttons["modelsButton"].tap()
            XCTAssertTrue(app.buttons["完成"].waitForExistence(timeout: 3))
            XCTAssertFalse(app.staticTexts["精确字幕"].exists)
            app.buttons["完成"].tap()
            XCTAssertEqual(app.state, .runningForeground)
        }
    }
}
