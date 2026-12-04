import XCTest

final class ChineseTokenizerTests: XCTestCase {
    func testMatchesOriginalHuggingFaceBertTokenizer() throws {
        struct Fixture: Decodable { let query: String; let ids: [Int] }
        let bundle = Bundle(for: Self.self)
        let vocab = try XCTUnwrap(bundle.url(forResource: "vocab", withExtension: "txt"))
        let file = try XCTUnwrap(bundle.url(forResource: "tokenizer-fixtures", withExtension: "json"))
        let tokenizer = try ChineseTokenizer(folder: vocab.deletingLastPathComponent())
        let fixtures = try JSONDecoder().decode([Fixture].self, from: Data(contentsOf: file))
        for fixture in fixtures {
            let result = tokenizer.encode(fixture.query)
            XCTAssertEqual(result.ids, fixture.ids, fixture.query)
            XCTAssertEqual(result.mask, fixture.ids.map { $0 == 0 ? 0 : 1 }, fixture.query)
        }
    }
}
