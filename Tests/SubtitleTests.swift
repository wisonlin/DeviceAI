import XCTest

final class CaptionLayoutTests: XCTestCase {
    func testLongChineseSpeechPreservesWordsAndTiming() {
        let text = "欢迎来到本地视频工作台你可以在这里选择视频自动生成字幕并且一边播放一边修改文字"
        let words = text.enumerated().map { TimedWord(text: String($0.element), start: Double($0.offset) * 0.25, end: Double($0.offset + 1) * 0.25) }
        let captions = SubtitleSegmenter.captions(words)
        XCTAssertGreaterThan(captions.count, 1)
        XCTAssertEqual(captions.map(\.text).joined(), text)
        XCTAssertEqual(captions.first?.start, 0)
        XCTAssertEqual(captions.last?.end, Double(text.count) * 0.25)
        XCTAssertTrue(captions.allSatisfy { $0.text.count <= 28 && $0.end - $0.start <= 6 })
    }

    func testPauseDoesNotLeaveCaptionOverSilence() {
        let words = [TimedWord(text: "Hello", start: 0, end: 0.5),
                     TimedWord(text: " world.", start: 0.5, end: 1),
                     TimedWord(text: "Next", start: 4, end: 4.5)]
        let captions = SubtitleSegmenter.captions(words)
        XCTAssertEqual(captions.map(\.text), ["Hello world.", "Next"])
        XCTAssertEqual(captions[0].end, 1)
        XCTAssertEqual(captions[1].start, 4)
    }
}

final class SubtitleTests: XCTestCase {
    func testMalformedTimesNeverCrashRenderingOrExport() {
        for value in [Double.nan, .infinity, -.infinity, Double.greatestFiniteMagnitude, -Double.greatestFiniteMagnitude, -1] {
            XCTAssertFalse(SubtitleCodec.timestamp(value).isEmpty)
            XCTAssertFalse(SubtitleCodec.clock(value).isEmpty)
        }
        XCTAssertNil(SubtitleCodec.seconds("999999999999999999999999999999999999:00:00"))
        XCTAssertTrue(SubtitleCodec.parse("1\n999999999999999999999:00:00 --> 9999999999999999999999:00:00\nbad\n").isEmpty)
    }

    func testOldProjectsDecodeWithoutTranslationAndBilingualExportsKeepTiming() throws {
        let original = Subtitle(start: 1.25, end: 3.75, text: "今日は晴れです。")
        let project = VideoProject(name: "旧项目", path: "old.mp4", duration: 8, subtitles: [original])
        let data = try JSONEncoder().encode(project)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["contentHash", "subtitleDisplay", "translationDate", "translationModel"] { legacy.removeValue(forKey: key) }
        var decoded = try JSONDecoder().decode(VideoProject.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(decoded.displayMode, .original)
        decoded.subtitles[0].translation = "今天天气晴朗。"
        decoded.subtitles[0].translationSource = original.text
        decoded.subtitleDisplay = .bilingual
        let restored = try JSONDecoder().decode(VideoProject.self, from: JSONEncoder().encode(decoded))
        let exported = SubtitleCodec.parse(SubtitleCodec.srt(restored.displaySubtitles))
        XCTAssertEqual(exported.first?.text, "今日は晴れです。\n今天天气晴朗。")
        XCTAssertEqual(exported.first?.start, 1.25)
        XCTAssertEqual(exported.first?.end, 3.75)
        decoded.subtitles[0].text = "原文已修改"
        XCTAssertEqual(decoded.translatedCount, 0)
        XCTAssertEqual(decoded.displaySubtitles[0].text, "原文已修改")
    }

    func testRoundTripKeepsMultilineChineseAndMillisecondTiming() {
        let input = [
            Subtitle(start: 0.9996, end: 3.125, text: "你好，世界。\n第二行字幕。"),
            Subtitle(start: 3601.25, end: 3603.75, text: "One hour later.")
        ]
        let encoded = SubtitleCodec.srt(input)
        XCTAssertTrue(encoded.contains("00:00:01,000 --> 00:00:03,125"))
        let decoded = SubtitleCodec.parse(encoded)
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0].text, input[0].text)
        XCTAssertEqual(decoded[1].start, 3601.25)
        XCTAssertEqual(decoded[1].end, 3603.75)
    }
    func testVTTSettingsAndCRLF() {
        let text = "WEBVTT\r\n\r\ncue-1\r\n00:01.500 --> 00:04.000 align:start\r\nHello!\r\n\r\n"
        let result = SubtitleCodec.parse(text)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].start, 1.5)
        XCTAssertEqual(result[0].text, "Hello!")
    }
    func testInvalidRangesAreNotExported() {
        let input = [
            Subtitle(start: -1, end: 2, text: "negative"),
            Subtitle(start: 5, end: 3, text: "reverse"),
            Subtitle(start: .nan, end: 3, text: "nan"),
            Subtitle(start: 2, end: 4, text: "valid")
        ]
        XCTAssertEqual(SubtitleCodec.parse(SubtitleCodec.srt(input)).map(\.text), ["valid"])
    }
    func testNoSpeechDoesNotBecomeSubtitle() {
        XCTAssertTrue(SubtitleCodec.parse("WEBVTT\n\n").isEmpty)
        XCTAssertTrue(SubtitleCodec.parse("1\n00:70:00 --> 00:72:00\nInvalid\n").isEmpty)
    }
    func testDecoderPaddingCannotCreateCaptionsOutsideVideo() {
        let cues = [Subtitle(start: 1, end: 3, text: "hello"),
                    Subtitle(start: 7, end: 9, text: "ending"),
                    Subtitle(start: 29.5, end: 29.8, text: "hallucination in padded silence")]
        let clipped = SubtitleCodec.clipped(cues, duration: 8)
        XCTAssertEqual(clipped.map(\.text), ["hello", "ending"])
        XCTAssertEqual(clipped.last?.end, 8)
    }
}
