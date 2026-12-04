import XCTest

final class TokenBudgetSplitterTests: XCTestCase {
    func testChineseAndEmojiAreNeverLostAtChunkBoundaries() {
        let text = String(repeating: "会议纪要 👩🏽‍💻：这是一段需要完整保留的中文。\n", count: 20)
        // A byte-based counter deliberately makes graphemes multi-unit, as BPE
        // does for rare Chinese characters and joined emoji.
        let chunks = TokenBudgetSplitter.split(text, budget: 120) { $0.utf8.count }
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertEqual(chunks.joined(), text)
        XCTAssertTrue(chunks.allSatisfy { $0.utf8.count <= 120 })
        XCTAssertFalse(chunks.contains { $0.contains("\u{FFFD}") })
    }
}
