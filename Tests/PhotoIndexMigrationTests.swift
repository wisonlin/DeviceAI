#if os(iOS)
import XCTest

final class PhotoIndexMigrationTests: XCTestCase {
    @MainActor
    func testLegacySearchVectorsAreRebuiltWithoutDeletingPhotos() async throws {
        let index = MobileStore.photoFolder.appendingPathComponent("index.json")
        try FileManager.default.createDirectory(at: MobileStore.photoFolder, withIntermediateDirectories: true)
        let previous = try? Data(contentsOf: index)
        let name = "migration-\(UUID().uuidString).png"
        let photo = MobileStore.photoFolder.appendingPathComponent(name)
        let root = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["DEVICEAI_FIXTURES_ROOT"]))
        try FileManager.default.copyItem(at: root.appendingPathComponent("cats.png"), to: photo)
        defer {
            try? FileManager.default.removeItem(at: photo)
            if let previous { try? previous.write(to: index, options: .atomic) }
            else { try? FileManager.default.removeItem(at: index) }
        }
        let old = LocalPhoto(file: name, embedding: Array(repeating: 1, count: 1024))
        try JSONEncoder().encode([old]).write(to: index, options: .atomic)
        let store = MobileStore()
        XCTAssertNil(store.error)
        XCTAssertEqual(store.photos.count, 1)
        XCTAssertNil(store.photos.first?.embedding)
        XCTAssertTrue(FileManager.default.fileExists(atPath: photo.path))
        store.indexPhotos()
        for _ in 0..<1200 where store.busy != nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNil(store.busy); XCTAssertNil(store.error)
        let updated = try XCTUnwrap(store.photos.first)
        XCTAssertEqual(updated.id, old.id)
        XCTAssertEqual(updated.embedding?.count, 512)
        XCTAssertTrue(updated.hasCurrentEmbedding)
        let restored = try XCTUnwrap(MobileStore().photos.first)
        XCTAssertEqual(restored.embedding, updated.embedding)
        XCTAssertEqual(restored.embeddingModel, ImageSearchEngine.indexVersion)
        store.photoQuery = "一只猫"; store.searchPhotos()
        for _ in 0..<1200 where store.busy != nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNil(store.error); XCTAssertNotNil(store.photoScores[old.id])
    }
}
#endif
