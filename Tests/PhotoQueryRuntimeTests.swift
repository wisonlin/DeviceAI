#if os(iOS)
import CoreLocation
import CryptoKit
import ImageIO
import XCTest

final class PhotoQueryRuntimeTests: XCTestCase {
    private let zone = TimeZone(identifier: "Asia/Shanghai") ?? .current
    private let hangzhou = CLLocation(latitude: 30.2741, longitude: 120.1551)
    private let shanghai = CLLocation(latitude: 31.2304, longitude: 121.4737)

    func testDateWindowsAndGroundingRejectInventedFilters() throws {
        let catalog = try PhotoPlaceCatalog(url: PhotoPlaceCatalog.bundled)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 24, hour: 10)))
        XCTAssertEqual(PhotoDateParser.resolve("五月三号到五号", now: now, timeZone: zone)?.label, "2026-05-03 至 2026-05-05")
        XCTAssertEqual(PhotoDateParser.resolve("上周六", now: now, timeZone: zone)?.label, "2026-11-21")
        XCTAssertEqual(PhotoDateParser.resolve("去年十一月", now: now, timeZone: zone)?.label, "2025-11-01 至 2025-11-30")
        XCTAssertEqual(PhotoDateParser.resolve("二〇二四年二月二十九日", now: now, timeZone: zone)?.label, "2024-02-29")
        XCTAssertNil(PhotoDateParser.resolve("2025年2月29日", now: now, timeZone: zone))
        let wrong = PhotoQueryFields(date: "昨天", place: "北京", visual: "烤鸭")
        let fixed = PhotoSearchPlan.ground(wrong, in: "帮我找拍到北京烤鸭的照片", catalog: catalog)
        XCTAssertTrue(fixed.date.isEmpty)
        XCTAssertTrue(fixed.place.isEmpty)
        XCTAssertTrue(fixed.visual.contains("北京烤鸭"))
        let landmark = PhotoSearchPlan.ground(.init(date: "", place: "上海", visual: "夜景"),
                                              in: "在上海外滩拍的夜景", catalog: catalog)
        XCTAssertEqual(landmark.place, "上海外滩")
        let plan = PhotoSearchPlan.build(.init(date: "2025年5月3日", place: "杭州"), catalog: catalog, timeZone: zone)
        XCTAssertTrue(plan.matches(.init(capturedAt: plan.window?.start, latitude: 30.2741, longitude: 120.1551)))
        XCTAssertFalse(plan.matches(.init(capturedAt: plan.window?.end, latitude: 30.2741, longitude: 120.1551)))
        XCTAssertFalse(plan.matches(.init(capturedAt: plan.window?.start)))
        XCTAssertFalse(plan.matches(.init(latitude: 30.2741, longitude: 120.1551)))
        XCTAssertFalse(plan.matches(.init(capturedAt: plan.window?.start, latitude: 31.2304, longitude: 121.4737)))
    }

    func testBundledSmallLanguageModelProducesUsableSearchPlans() async throws {
        XCTAssertTrue(PhotoQueryEngine.ready, "Real bundled Core ML model required")
        try RuntimeMeasurement.clearCompilationCache()
        let engine = PhotoQueryEngine()
        let catalog = try PhotoPlaceCatalog(url: PhotoPlaceCatalog.bundled)
        let load = RuntimeMeasurement()
        try await engine.load()
        RuntimeMeasurement.emit(load.finish(model: PhotoQueryEngine.displayName, phase: "photo-query-load"))
        let queries: [(text: String, date: String?, place: String, visualContains: String)] = [
            ("找2025年5月3号在杭州拍的小狗", "2025-05-03", "杭州", "狗"),
            ("去年十一月东京的夜景", "2025-11-01 至 2025-11-30", "东京", "夜景"),
            ("前天在北京拍的照片", "2026-11-22", "北京", ""),
            ("找红色汽车和旁边的小狗", nil, "", "红色汽车"),
            ("5月3号在上海外滩拍的夜景", "2026-05-03", "上海外滩", "夜景"),
            ("帮我找拍到北京烤鸭的照片", nil, "", "北京烤鸭"),
            ("Show me the sunset photos from Kyoto on May 3, 2024", "2024-05-03", "Kyoto", ""),
            ("找二〇二四年六月一号在成都拍的熊猫", "2024-06-01", "成都", "熊猫")
        ]
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-24T02:00:00Z"))
        for (i, item) in queries.enumerated() {
            let measurement = RuntimeMeasurement()
            let inference = try await engine.interpret(item.text)
            let fields = PhotoSearchPlan.ground(inference.fields, in: item.text, catalog: catalog)
            let plan = PhotoSearchPlan.build(fields, catalog: catalog, now: now, timeZone: zone)
            var row = measurement.finish(model: PhotoQueryEngine.displayName,
                                         phase: i == 0 ? "photo-query-first" : "photo-query-warm", detail: item.text)
            row["inputTokens"] = inference.promptTokens
            row["outputTokens"] = inference.generatedTokens
            row["raw"] = inference.raw
            row["date"] = plan.window?.label ?? ""
            row["place"] = fields.place
            row["visual"] = fields.visual
            RuntimeMeasurement.emit(row)
            XCTAssertNotNil(inference.fields, item.text + ": " + inference.raw)
            XCTAssertEqual(plan.window?.label, item.date, item.text)
            XCTAssertEqual(fields.place.lowercased(), item.place.lowercased(), item.text)
            if !item.visualContains.isEmpty {
                XCTAssertTrue(fields.visual.contains(item.visualContains), item.text + ": " + fields.visual)
            }
        }
        await engine.unload()
    }

    func testFastPathExtractsExplicitCluesWithoutSendingPureVisualTermsToQwen() async throws {
        let metadata = PhotoMetadataStore()
        let cold = RuntimeMeasurement()
        let first = try await metadata.quickPlan("找2025年5月3号在杭州拍的小狗")
        var coldRow = cold.finish(model: "Swift + GeoNames", phase: "photo-query-rules-cold", detail: "First query, includes city catalog")
        coldRow["date"] = first?.window?.label
        coldRow["place"] = first?.fields.place
        coldRow["visual"] = first?.fields.visual
        RuntimeMeasurement.emit(coldRow)
        XCTAssertEqual(first?.window?.label, "2025-05-03")
        XCTAssertEqual(first?.fields.place, "杭州")
        XCTAssertEqual(first?.fields.visual, "小狗")
        let catalog = try await metadata.catalog()
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-24T02:00:00Z"))
        let cases: [(String, String, String, String)] = [
            ("去年十一月东京的夜景", "2025-11-01 至 2025-11-30", "东京", "夜景"),
            ("前天在北京拍的照片", "2026-11-22", "北京", ""),
            ("红色汽车和旁边的小狗", "", "", "红色汽车和旁边的小狗"),
            ("帮我找拍到北京烤鸭的照片", "", "", "北京烤鸭"),
            ("Show me the sunset photos from Kyoto on May 3, 2024", "2024-05-03", "Kyoto", "sunset"),
            ("找二〇二四年六月一号在成都拍的熊猫", "2024-06-01", "成都", "熊猫"),
            ("昨天在海边拍的狗", "2026-11-23", "", "海边"),
            ("最近一周在杭州拍的咖啡", "2026-11-18 至 2026-11-24", "杭州", "咖啡"),
            ("写着「2025年5月3日」的票据", "", "", "2025年5月3日"),
            ("5月3日到5号在杭州拍的照片", "2026-05-03 至 2026-05-05", "杭州", ""),
            ("2025年5月3日 在杭州拍摄的 小狗", "2025-05-03", "杭州", "小狗"),
            ("2025年2月29日在杭州拍的狗", "", "杭州", "狗")
        ]
        let warm = RuntimeMeasurement()
        let results = try cases.map { input, _, _, _ in
            PhotoSearchPlan.build(try XCTUnwrap(PhotoSearchPlan.quickFields(input, catalog: catalog), input),
                                  catalog: catalog, now: now, timeZone: zone)
        }
        var warmRow = warm.finish(model: "Swift + GeoNames", phase: "photo-query-rules-warm", detail: "\(cases.count) queries")
        warmRow["queries"] = cases.count
        RuntimeMeasurement.emit(warmRow)
        for ((input, date, place, visual), result) in zip(cases, results) {
            XCTAssertEqual(result.window?.label ?? "", date, input)
            XCTAssertEqual(result.fields.place, place, input)
            if visual.isEmpty { XCTAssertTrue(result.fields.visual.isEmpty, input) }
            else { XCTAssertTrue(result.fields.visual.localizedCaseInsensitiveContains(visual), input + ": " + result.fields.visual) }
        }
        XCTAssertTrue(results.last?.invalidDate == true)
        XCTAssertNil(PhotoSearchPlan.quickFields("5月3号在上海外滩拍的夜景", catalog: catalog))
        XCTAssertNil(PhotoSearchPlan.quickFields("去年夏天在杭州拍的照片", catalog: catalog))
    }

    func testAlbumCacheKeepsExistingVectorsAndRejectsEditedAsset() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = AlbumPhoto(id: "photo-1", capture: .init(), modifiedAt: Date(timeIntervalSinceReferenceDate: 5),
                               pixelWidth: 600, pixelHeight: 400)
        let values = [Float(1)] + Array(repeating: Float(0), count: ImageSearchEngine.embeddingDimension - 1)
        let legacy = SHA256.hash(data: Data(first.id.utf8)).map { String(format: "%02x", $0) }.joined()
        let entry = AlbumEmbeddingCache.Entry(model: ImageSearchEngine.indexVersion, modifiedAt: try XCTUnwrap(first.modifiedAt),
                                              width: first.pixelWidth, height: first.pixelHeight, values: values)
        let file = folder.appendingPathComponent(legacy).appendingPathExtension("json")
        try JSONEncoder().encode(entry).write(to: file)
        let cache = AlbumEmbeddingCache(folder: folder)
        let migrated = await cache.get(first)
        XCTAssertEqual(migrated, values)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let restarted = AlbumEmbeddingCache(folder: folder)
        let persisted = await restarted.get(first)
        XCTAssertEqual(persisted, values)
        let updated = AlbumPhoto(id: first.id, capture: first.capture, modifiedAt: Date(timeIntervalSinceReferenceDate: 6),
                                 pixelWidth: first.pixelWidth, pixelHeight: first.pixelHeight)
        let stale = await restarted.get(updated)
        XCTAssertNil(stale)
    }

    @MainActor
    func testImportedPhotosAreFilteredBeforeRealCLIPRankingAndIndexIsReused() async throws {
        let store = MobileStore()
        let saved = store.photos
        let folder = MobileStore.photoFolder
        let index = folder.appendingPathComponent("index.json")
        let previous = try? Data(contentsOf: index)
        var originals: [URL] = []
        defer {
            for url in originals { try? FileManager.default.removeItem(at: url) }
            if let previous { try? previous.write(to: index, options: .atomic) }
            else { try? FileManager.default.removeItem(at: index) }
            store.photos = saved
        }
        let names = [("dog.png", 3, hangzhou), ("cats.png", 3, hangzhou), ("dog.png", 3, shanghai),
                     ("dog.png", 4, hangzhou), ("dog.png", 3, nil)]
        store.photos = try names.map { name, day, location in
            let url = folder.appendingPathComponent("photo-query-\(UUID().uuidString).jpg")
            originals.append(url)
            try writePhoto(name, day: day, location: location, to: url)
            return LocalPhoto(file: url.lastPathComponent)
        }
        let expected = store.photos.prefix(2).map(\.id)
        let measurement = RuntimeMeasurement()
        store.photoQuery = "找2025年5月3号在杭州拍的小狗"
        store.searchPhotos()
        try await waitForSearch(store)
        var row = measurement.finish(model: "Swift + Chinese-CLIP", phase: "photo-query-end-to-end",
                                     detail: "5 imported images, 2 pass time and GPS")
        row["candidates"] = store.photoScores.count
        row["parsingSeconds"] = store.photoSearchTiming.parsingSeconds
        row["firstResultsSeconds"] = store.photoSearchTiming.firstResultsSeconds
        row["languageModelUsed"] = store.photoSearchTiming.didUseLanguageModel
        RuntimeMeasurement.emit(row)
        XCTAssertFalse(store.photoSearchTiming.didUseLanguageModel)
        XCTAssertEqual(store.photoPlan?.window?.label, "2025-05-03")
        XCTAssertEqual(store.photoPlan?.fields.place, "杭州")
        XCTAssertEqual(store.sortedPhotos.map(\.id), expected)
        XCTAssertTrue(store.photos.prefix(2).allSatisfy(\.hasCurrentEmbedding))
        XCTAssertTrue(store.photos.dropFirst(2).allSatisfy { !$0.hasCurrentEmbedding }, "Excluded photos must not be embedded")
        let repeated = RuntimeMeasurement()
        store.searchPhotos()
        try await waitForSearch(store)
        var warmRow = repeated.finish(model: "Swift + Chinese-CLIP", phase: "photo-query-indexed-repeat",
                                      detail: "Same query, two cached photo vectors and warm text encoder")
        warmRow["parsingSeconds"] = store.photoSearchTiming.parsingSeconds
        warmRow["firstResultsSeconds"] = store.photoSearchTiming.firstResultsSeconds
        RuntimeMeasurement.emit(warmRow)
        XCTAssertEqual(store.sortedPhotos.map(\.id), expected)
        let restored = MobileStore()
        XCTAssertEqual(restored.photos.filter(\.hasCurrentEmbedding).map(\.id), expected)
        XCTAssertNil(restored.photos.last?.capture?.coordinate)
        restored.searchPhotos(using: .init(date: "2025年5月4日", place: "杭州"))
        try await waitForSearch(restored)
        XCTAssertEqual(restored.sortedPhotos.map(\.id), [store.photos[3].id])
    }

    private func writePhoto(_ name: String, day: Int, location: CLLocation?, to url: URL) throws {
        let root = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["DEVICEAI_FIXTURES_ROOT"]))
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(root.appendingPathComponent(name) as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        var props: [CFString: Any] = [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: String(format: "2025:05:%02d 12:00:00", day)]
        ]
        if let location {
            props[kCGImagePropertyGPSDictionary] = [
                kCGImagePropertyGPSLatitude: location.coordinate.latitude, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: location.coordinate.longitude, kCGImagePropertyGPSLongitudeRef: "E"
            ]
        }
        CGImageDestinationAddImage(destination, image, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    @MainActor
    private func waitForSearch(_ store: MobileStore) async throws {
        for _ in 0..<1800 {
            if store.busy == nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNil(store.busy)
        XCTAssertNil(store.error)
        XCTAssertTrue(store.hasPhotoResults)
    }
}
#endif
