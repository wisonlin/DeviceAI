#if os(iOS)
import XCTest

final class StoreStabilityTests: XCTestCase {
    @MainActor
    func testRepeatedStartsCancellationAndTranslationResume() async throws {
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Demo", withExtension: "mp4"))
        let store = MobileStore()
        let cues = (0..<4).map { Subtitle(start: Double($0 * 2), end: Double($0 * 2 + 1), text: "字幕を作成してください。") }
        await store.importMedia(source, name: "稳定性 \(UUID())", subtitles: cues)
        let imported = try XCTUnwrap(store.project)
        defer { store.delete(imported) }
        store.error = nil
        for _ in 0..<30 { store.translateSubtitles() }
        XCTAssertEqual(store.busy, "翻译")
        // Cancel after an actual persisted checkpoint, rather than a timer guess.
        for _ in 0..<2400 where (store.project?.translatedCount ?? 0) == 0 && store.busy != nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        let completed = store.project?.translatedCount ?? 0
        XCTAssertGreaterThan(completed, 0)
        store.cancel()
        for _ in 0..<1200 where store.busy != nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNil(store.busy)
        XCTAssertNil(store.error)
        let checkpoint = try XCTUnwrap(store.project)
        let reloaded = MobileStore()
        let saved = try XCTUnwrap(reloaded.projects.first { $0.id == imported.id })
        XCTAssertEqual(saved.subtitles, checkpoint.subtitles)
        reloaded.open(saved)
        for _ in 0..<30 { reloaded.translateSubtitles() }
        for _ in 0..<3600 where reloaded.busy != nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNil(reloaded.busy)
        XCTAssertNil(reloaded.error)
        XCTAssertEqual(reloaded.project?.translatedCount, cues.count)
        for original in checkpoint.subtitles where original.chinese != nil {
            XCTAssertEqual(reloaded.project?.subtitles.first { $0.id == original.id }?.chinese, original.chinese)
        }
        reloaded.delete(saved)
    }

    @MainActor
    func testInvalidImportDoesNotDamageSavedProject() async throws {
        let store = MobileStore()
        await store.loadDemo()
        let before = store.project
        let count = store.projects.count
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        try Data("this is not a video".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        await store.importMedia(file)
        XCTAssertNotNil(store.error)
        XCTAssertFalse(store.importing)
        XCTAssertEqual(store.projects.count, count)
        XCTAssertEqual(store.project?.id, before?.id)
        for _ in 0..<50 {
            if let before { store.open(before) }
            store.seek(.nan)
            store.seek(.infinity)
            store.seek(-10)
        }
    }
}
#endif
