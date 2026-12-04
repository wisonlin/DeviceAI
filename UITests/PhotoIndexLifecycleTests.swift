import XCTest

// Run the launch-permission flow before other suites grant photo access.
final class AlbumIndexLifecycleTests: XCTestCase {
    private struct IndexState {
        let tab: Int
        let passes: Int
        let indexed: Int
        let total: Int
        let running: Bool
        let job: String
        let authorization: String

        init?(_ label: String) {
            let fields = label.split(separator: "|")
            guard fields.count == 7, let tab = Int(fields[0]), let passes = Int(fields[1]),
                  let indexed = Int(fields[2]), let total = Int(fields[3]) else { return nil }
            self.tab = tab
            self.passes = passes
            self.indexed = indexed
            self.total = total
            self.running = fields[4] == "running"
            self.job = String(fields[5])
            self.authorization = String(fields[6])
        }
    }

    @MainActor
    private func fixture() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["--photo-startup-fixture"]
        app.launchEnvironment["DEVICEAI_ALBUM_LIFECYCLE_FIXTURE"] = UUID().uuidString
        return app
    }

    @MainActor
    private func waitForIndex(_ app: XCUIApplication, timeout: TimeInterval = 30,
                              where matches: @escaping (IndexState) -> Bool) throws -> IndexState {
        let status = app.staticTexts["albumLifecycleSnapshot"]
        let condition = NSPredicate { _, _ in
            guard status.exists, let value = IndexState(status.label) else { return false }
            return matches(value)
        }
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: condition, object: nil)], timeout: timeout)
        XCTAssertEqual(result, .completed, status.exists ? status.label : app.debugDescription)
        return try XCTUnwrap(IndexState(status.label))
    }

    @MainActor
    func testAlbumIndexesOnLaunchKeepsRunningAcrossTabsAndResumesAfterCancellation() throws {
        let app = fixture()
        let started = ProcessInfo.processInfo.systemUptime
        app.launch()
        let first = try waitForIndex(app) { $0.tab == 0 && $0.passes == 1 && $0.indexed > 0 && $0.running }
        let startupSeconds = ProcessInfo.processInfo.systemUptime - started
        XCTAssertGreaterThanOrEqual(first.total, 148)
        XCTAssertTrue(["authorized", "limited"].contains(first.authorization))

        app.tabBars.buttons["搜图"].tap()
        app.segmentedControls["photoSearchSource"].buttons["系统相册"].tap()
        _ = try waitForIndex(app) { $0.tab == 1 && $0.passes == first.passes && $0.indexed >= first.indexed && $0.running }
        app.tabBars.buttons["配音"].tap()
        let away = try waitForIndex(app) { $0.tab == 4 && $0.passes == first.passes && $0.indexed > first.indexed && $0.running }
        XCTAssertGreaterThan(away.indexed, first.indexed)

        // Let a real foreground model job take the engine, then cancel it.
        // Album indexing must resume even though the user stays on this tab.
        let input = app.descendants(matching: .any).matching(identifier: "speechInput").firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        let draft = input.value as? String ?? ""
        input.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: draft.count)
                       + String(repeating: "索引期间，检查配音和视频页能不能正常使用。", count: 10))
        app.buttons["generateSpeech"].tap()
        let stop = app.buttons.matching(NSPredicate(format: "label == %@", "停止")).firstMatch
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        stop.tap()
        let resumed = try waitForIndex(app) {
            $0.tab == 4 && $0.job == "idle" && $0.passes == first.passes + 1
                && $0.indexed > away.indexed && $0.running
        }
        XCTAssertEqual(resumed.total, first.total)

        let finished = try waitForIndex(app, timeout: 75) {
            $0.tab == 4 && !$0.running && $0.indexed == $0.total && $0.total >= 148
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        XCTAssertEqual(finished.passes, first.passes + 1)
        XCTAssertEqual(app.state, .runningForeground)

        // Reopen on the default video tab and recover the same on-disk index.
        app.terminate()
        app.launch()
        let restored = try waitForIndex(app) {
            $0.tab == 0 && $0.passes == 1 && !$0.running && $0.indexed == finished.indexed
        }
        XCTAssertEqual(restored.total, finished.total)
        print("DEVICEAI_ALBUM_LIFECYCLE: {\"firstProgressSeconds\":\(startupSeconds),\"elapsedWithTestPacingSeconds\":\(elapsed),\"indexedAtLaunch\":\(first.indexed),\"indexedOnAnotherTab\":\(away.indexed),\"indexedAfterCancellation\":\(resumed.indexed),\"indexedAfterRelaunch\":\(restored.indexed),\"total\":\(restored.total),\"pacingMilliseconds\":200}")
    }

    @MainActor
    func testAFirstLaunchDoesNotAskForPhotoPermissionUntilRequested() throws {
        let app = fixture()
        app.launch()
        let initial = try waitForIndex(app) { $0.authorization == "undetermined" }
        XCTAssertEqual(initial.passes, 0)
        XCTAssertFalse(initial.running)
        app.tabBars.buttons["搜图"].tap()
        app.segmentedControls["photoSearchSource"].buttons["系统相册"].tap()
        let untouched = try waitForIndex(app) { $0.tab == 1 }
        XCTAssertEqual(untouched.authorization, "undetermined")
        XCTAssertEqual(untouched.passes, 0)

        // Confirm the real system permission prompt is still reachable. Use a
        // date-only query so automatic preparation must begin after the grant.
        let query = app.textFields["photoQueryInput"]
        query.tap()
        query.typeText("2011年6月3日")
        app.buttons["submitPhotoQuery"].tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let fullAccess = springboard.buttons.matching(NSPredicate(format: "label IN %@",
            ["Allow Full Access", "Allow Access to All Photos", "允许完全访问", "允许访问所有照片", "允许完整访问"])).firstMatch
        guard fullAccess.waitForExistence(timeout: 10) else {
            XCTFail("Submitting an explicit library search did not request photos access")
            return
        }
        fullAccess.tap()
        let granted = try waitForIndex(app) { $0.authorization == "authorized" && $0.passes == 1 && $0.indexed > 0 }
        XCTAssertGreaterThanOrEqual(granted.total, 148)
    }
}
