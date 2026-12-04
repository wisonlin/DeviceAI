#if os(iOS)
import XCTest

final class SenseVoiceCaptionerTests: XCTestCase {
    func testSentencePiecesSpacesAndByteFallbackSurviveCaptioning() {
        let vocabulary = ["<blank>", "<|en|>", "▁Hel", "lo", ",", "▁wor", "ld", ".", "<0xE4>", "<0xBD>", "<0xA0>"]
        let ids = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]
        let tokens = ids.enumerated().map { SenseVoiceCaptioner.Token(id: $0.element, start: Double($0.offset) * 0.12 + 0.3, end: Double($0.offset) * 0.12 + 0.36) }
        let captions = SenseVoiceCaptioner.captions(tokens, vocabulary: vocabulary, duration: 4)
        XCTAssertEqual(captions.map(\.text).joined(), "Hello, world.你")
        XCTAssertTrue(zip(captions, captions.dropFirst()).allSatisfy { $0.end <= $1.start })
        XCTAssertTrue(captions.allSatisfy { $0.end > $0.start && $0.start >= 0 && $0.end <= 4 })
    }

    func testLongSentencesSplitAtWordsAndKeepEveryCharacter() {
        let vocabulary = ["<blank>", "▁readable", "▁subtitles", "▁remain", "▁complete"]
        let ids = Array(repeating: [1, 2, 3, 4], count: 4).flatMap { $0 }
        let tokens = ids.enumerated().map { SenseVoiceCaptioner.Token(id: $0.element, start: Double($0.offset) * 0.4, end: Double($0.offset) * 0.4 + 0.2) }
        let captions = SenseVoiceCaptioner.captions(tokens, vocabulary: vocabulary, duration: 7)
        XCTAssertGreaterThan(captions.count, 1)
        XCTAssertEqual(captions.map(\.text).joined(separator: " "), SenseVoiceCaptioner.decode(ids, vocabulary: vocabulary))
    }

    func testOldProjectsUseCurrentEngineWithoutChangingSavedCaptions() throws {
        let old = "{\"id\":\"99D6FE66-A32A-4B9D-8D12-08731AA7451D\",\"name\":\"old\",\"path\":\"a.mp4\",\"createdAt\":0,\"duration\":2,\"subtitles\":[],\"language\":\"auto\"}"
        let project = try JSONDecoder().decode(VideoProject.self, from: Data(old.utf8))
        XCTAssertEqual(project.selectedSpeechMode, .fast)
        XCTAssertEqual(SpeechMode.allCases, [.fast])
        XCTAssertFalse(SpeechMode.precise.ready)
        let fresh = VideoProject(name: "new", path: "b.mp4")
        XCTAssertEqual(fresh.selectedSpeechMode, .fast)
    }
}
#endif
