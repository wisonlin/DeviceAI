#if os(iOS)
import XCTest

final class TranslationRuntimeTests: XCTestCase {
    override func tearDownWithError() throws {
        try RuntimeMeasurement.clearCompilationCache()
        try super.tearDownWithError()
    }
    func testDedicatedTranslatorMatchesOriginalTokenizerAndTranslates() async throws {
        XCTAssertTrue(TranslationEngine.ready)
        let engine = TranslationEngine()
        let loading = RuntimeMeasurement()
        try await engine.load()
        RuntimeMeasurement.emit(loading.finish(model: "SMaLL-100 INT8", phase: "load"))
        struct Fixture: Decodable { var text: String; var ids: [Int] }
        let fixtures = try JSONDecoder().decode([Fixture].self, from: Data(contentsOf:
            TranslationEngine.folder.appendingPathComponent("tokenizer-fixtures.json")))
        for fixture in fixtures {
            let actual = try await engine.tokenIDs(fixture.text)
            XCTAssertEqual(actual, fixture.ids, fixture.text)
        }
        let examples: [(String, String, [String])] = [
            ("字幕を作成してください。", "zh", ["字幕"]),
            ("Hello. Please create subtitles for this video.", "zh", ["字幕", "视频"]),
            ("一只橙色的猫坐在窗边。", "en", ["cat", "window"]),
            ("東京駅で会いましょう。", "zh", ["东京"])
        ]
        for (source, target, keywords) in examples {
            let inference = RuntimeMeasurement()
            let result = try await engine.translate(text: source, target: target)
            var value = inference.finish(model: "SMaLL-100 INT8", phase: "inference", detail: source)
            value["output"] = result; value["target"] = target
            RuntimeMeasurement.emit(value)
            for word in keywords { XCTAssertTrue(result.lowercased().contains(word), result) }
            XCTAssertFalse(result.contains("字字幕"), result)
        }
        await engine.unload()
    }

    func testGlossaryPreservesSeparateTitleMeaning() {
        XCTAssertEqual(TranslationTerminology.apply("请创建标题", source: "字幕を作成", target: "zh"), "请创建字幕")
        XCTAssertEqual(TranslationTerminology.apply("请创建字标题", source: "create subtitles", target: "zh"), "请创建字幕")
        XCTAssertEqual(TranslationTerminology.apply("标题和字幕", source: "title and subtitles", target: "zh"), "标题和字幕")
        XCTAssertEqual(TranslationTerminology.apply("标题和字幕", source: "タイトルと字幕", target: "zh"), "标题和字幕")
    }
}
#endif
