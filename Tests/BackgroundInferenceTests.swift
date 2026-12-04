#if os(iOS)
import XCTest

@MainActor final class TestBackgroundSession: InferenceBackgroundSession {
    var completions: [Bool] = []
    var fractions: [Double] = []
    var updates: [(String, Double?)] = []
    func update(status: String, fraction: Double?) { updates.append((status, fraction)); if let fraction { fractions.append(fraction) } }
    func finish(success: Bool) { completions.append(success) }
}

@MainActor final class TestBackgroundProvider: InferenceBackgroundProvider {
    struct Request {
        let id: String
        let started: @MainActor (InferenceBackgroundSession) -> Void
        let expired: @MainActor () -> Void
    }
    var reject = false
    var autoStart = true
    var requests: [Request] = []
    var cancelled: [String] = []
    var leases: [TestBackgroundSession] = []
    var leaseExpirations: [@MainActor () -> Void] = []
    var sessions: [TestBackgroundSession] = []
    func request(id: String, title: String, started: @escaping @MainActor (InferenceBackgroundSession) -> Void,
                 expired: @escaping @MainActor () -> Void) throws {
        requests.append(Request(id: id, started: started, expired: expired))
        if reject { throw DeviceAIError.message("系统忙") }
        if autoStart { let session = TestBackgroundSession(); sessions.append(session); started(session) }
    }
    func cancel(id: String) { cancelled.append(id) }
    func shortLease(expired: @escaping @MainActor () -> Void) -> InferenceBackgroundSession? {
        let session = TestBackgroundSession(); leases.append(session); leaseExpirations.append(expired); return session
    }
}

final class BackgroundInferenceTests: XCTestCase {
    @MainActor func testContinuedTaskKeepsProgressAndFinishesExactlyOnce() {
        let provider = TestBackgroundProvider()
        let task = BackgroundInference(provider: provider)
        var expired = 0
        task.begin(title: "字幕", supported: true) { expired += 1 }
        XCTAssertEqual(task.state, .continued)
        XCTAssertEqual(provider.leases[0].completions, [true])
        task.update(status: "识别", fraction: 0.4)
        task.update(status: "下一阶段", fraction: 0.2)
        task.update(status: "不确定进度", fraction: .nan)
        provider.leaseExpirations[0]() // stale UIKit callback after upgrade
        task.enteredBackground()
        XCTAssertEqual(expired, 0)
        XCTAssertEqual(provider.sessions[0].fractions.last, 0.4)
        task.finish(success: true); task.finish(success: true)
        XCTAssertEqual(provider.sessions[0].completions, [true])
        XCTAssertEqual(task.state, .idle)
    }
    @MainActor func testRejectedRequestExpiresWithoutLosingCancellationOrLeakingLease() {
        let provider = TestBackgroundProvider(); provider.reject = true
        let task = BackgroundInference(provider: provider)
        var expired = 0
        task.begin(title: "字幕", supported: true) { expired += 1 }
        XCTAssertEqual(task.state, .limited)
        task.enteredBackground(); XCTAssertEqual(expired, 0)
        provider.leaseExpirations[0](); provider.leaseExpirations[0]()
        XCTAssertEqual(expired, 1)
        task.finish(success: false)
        XCTAssertEqual(provider.leases[0].completions, [false])
    }
    @MainActor func testSystemCancellationWaitsForJobCleanupAndCannotFireTwice() {
        let provider = TestBackgroundProvider()
        let task = BackgroundInference(provider: provider)
        var expired = 0
        task.begin(title: "字幕", supported: true) { expired += 1 }
        provider.requests[0].expired(); provider.requests[0].expired()
        XCTAssertEqual(expired, 1)
        XCTAssertEqual(task.state, .interrupted)
        XCTAssertTrue(provider.sessions[0].completions.isEmpty)
        task.finish(success: true) // an expired task must still report failure
        XCTAssertEqual(provider.sessions[0].completions, [false])
    }
    @MainActor func testForegroundOnlyJobStopsOnBackgroundWithCleanupTime() {
        let provider = TestBackgroundProvider()
        let task = BackgroundInference(provider: provider)
        var expired = 0
        task.begin(title: "通用生图", supported: false) { expired += 1 }
        XCTAssertTrue(provider.requests.isEmpty)
        task.enteredBackground()
        XCTAssertEqual(expired, 1)
        XCTAssertTrue(provider.leases[0].completions.isEmpty)
        task.finish(success: false)
        XCTAssertEqual(provider.leases[0].completions, [false])
    }
    @MainActor func testLateCallbackCannotCompleteOrCancelANewerJob() {
        let provider = TestBackgroundProvider(); provider.autoStart = false
        let task = BackgroundInference(provider: provider)
        var expired = 0
        task.begin(title: "旧任务", supported: true) { expired += 1 }
        task.finish(success: false)
        task.begin(title: "新任务", supported: true) { expired += 1 }
        let old = TestBackgroundSession(); provider.requests[0].started(old)
        XCTAssertEqual(old.completions, [false])
        XCTAssertEqual(task.state, .requesting)
        let current = TestBackgroundSession(); provider.requests[1].started(current)
        provider.requests[0].expired()
        XCTAssertEqual(expired, 0)
        task.finish(success: true)
        XCTAssertEqual(current.completions, [true])
    }
    @MainActor func testLateGrantReceivesTheActualResultOfAFastCompletedJob() {
        let provider = TestBackgroundProvider(); provider.autoStart = false
        let task = BackgroundInference(provider: provider)
        task.begin(title: "快速查询", supported: true) {}
        task.finish(success: true)
        let late = TestBackgroundSession(); provider.requests[0].started(late)
        XCTAssertEqual(late.completions, [true])
        XCTAssertEqual(task.state, .idle)
    }
}
#endif
