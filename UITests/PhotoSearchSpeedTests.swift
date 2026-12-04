import XCTest

final class PhotoSearchSpeedTests: XCTestCase {
    @MainActor
    func testLargeAlbumReturnsBeforeIndexCompletesAndAcceptsAnotherQuery() throws {
        let app = XCUIApplication()
        app.launchArguments += ["--photo-speed-fixture"]
        app.launch()
        app.tabBars.buttons["搜图"].tap()
        app.segmentedControls["photoSearchSource"].buttons["系统相册"].tap()
        let field = app.textFields["photoQueryInput"]
        let submit = app.buttons["submitPhotoQuery"]
        let result = app.buttons.matching(identifier: "photoResultTile").firstMatch
        let original = "2011年7月14日在杭州拍的狗"
        field.tap()
        field.typeText(original)
        let start = ProcessInfo.processInfo.systemUptime
        submit.tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let fullAccess = springboard.buttons.matching(NSPredicate(format: "label IN %@",
            ["Allow Full Access", "Allow Access to All Photos", "允许完全访问", "允许访问所有照片", "允许完整访问"])).firstMatch
        let prompted = fullAccess.exists
        if prompted { fullAccess.tap() }
        XCTAssertTrue(result.waitForExistence(timeout: 60))
        let first = ProcessInfo.processInfo.systemUptime - start
        let interactive = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: submit)
        XCTAssertEqual(XCTWaiter.wait(for: [interactive], timeout: 30), .completed)
        let ready = ProcessInfo.processInfo.systemUptime - start
        let progress = app.staticTexts["photoIndexCoverage"]
        XCTAssertTrue(progress.waitForExistence(timeout: 5))
        XCTAssertTrue(progress.label.contains("144"), progress.label)
        XCTAssertTrue(app.buttons["暂停补索引"].isEnabled)
        let firstProof = XCTAttachment(screenshot: app.screenshot())
        firstProof.name = "First indexed results while remaining photos are prepared"
        firstProof.lifetime = .keepAlways
        add(firstProof)

        // Re-submit while remaining candidates are still being indexed. The
        // saved prefix is available immediately and the old pass must stop.
        XCTAssertTrue(progress.exists)
        let again = ProcessInfo.processInfo.systemUptime
        submit.tap()
        XCTAssertTrue(result.waitForExistence(timeout: 25))
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: submit)], timeout: 25), .completed)
        let repeatTime = ProcessInfo.processInfo.systemUptime - again
        XCTAssertTrue(app.staticTexts["photoIndexCoverage"].exists)

        // Change the date while that pass is running; no late results from it
        // may enter the new result set.
        app.buttons["editPhotoFilters"].tap()
        let date = app.textFields["photoDateEdit"]
        XCTAssertTrue(date.waitForExistence(timeout: 5))
        date.tap()
        let old = try XCTUnwrap(date.value as? String)
        date.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count) + "2090-07-14")
        app.buttons["applyPhotoFilters"].tap()
        let empty = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "0 张"), object: app.staticTexts["photoResultCount"])
        XCTAssertEqual(XCTWaiter.wait(for: [empty], timeout: 15), .completed)
        XCTAssertFalse(result.exists)
        XCTAssertEqual(app.state, .runningForeground)
        print("DEVICEAI_PHOTO_SPEED: {\"firstResultSeconds\":\(first),\"searchUnlockedSeconds\":\(ready),\"cachedRepeatSeconds\":\(repeatTime),\"candidateCount\":144,\"permissionPromptIncluded\":\(prompted)}")
    }
}
