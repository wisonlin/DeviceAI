#if os(iOS)
import XCTest
import ImageIO
import CoreGraphics

final class PinholeRuntimeTests: XCTestCase {
    private var fixtures: URL { Bundle(for: Self.self).resourceURL!.appendingPathComponent("Pinhole") }
    private let prompts = ["sticker of a smiling orange fox", "flat icon of a cozy green house", "pixel art of a retro blue rocket"]
    private func remove(_ recipe: ImageRecipe) {
        for suffix in ["png", "json"] { try? FileManager.default.removeItem(at: ImageGenerationEngine.gallery.appendingPathComponent(recipe.id.uuidString + "." + suffix)) }
    }
    private func pixels(_ url: URL) throws -> [UInt8] {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 256); XCTAssertEqual(image.height, 256)
        var bytes = [UInt8](repeating: 0, count: 256 * 256 * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: 256, height: 256, bitsPerComponent: 8,
                                                  bytesPerRow: 1024, space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: 256, height: 256))
        }
        return bytes.enumerated().filter { $0.offset % 4 != 3 }.map(\.element)
    }
    func testTokenizerMatchesPinnedOriginalIncludingPunctuationAndTruncation() throws {
        struct Sample: Decodable { let prompt: String; let ids: [Int]; let mask: [Int] }
        let samples = try JSONDecoder().decode([Sample].self, from: Data(contentsOf: fixtures.appendingPathComponent("tokens.json")))
        let tokenizer = try PinholeTokenizer(folder: PinholeEngine.folder)
        XCTAssertEqual(samples.count, 11)
        for sample in samples {
            let result = tokenizer.encode(sample.prompt)
            XCTAssertEqual(result.ids, sample.ids, sample.prompt)
            XCTAssertEqual(result.mask, sample.mask, sample.prompt)
        }
    }
    func testTwentyStepNativeOutputsMatchThreeOriginalImages() async throws {
        XCTAssertTrue(PinholeEngine.ready, "The complete lightweight model must be bundled")
        let engine = PinholeEngine()
        let load = RuntimeMeasurement(); try await engine.load()
        RuntimeMeasurement.emit(load.finish(model: "Pinhole-M FP16", phase: "load", detail: "CPU_ONLY; model handles + tokenizer + empty context; OS caches not cleared"))
        for index in 0..<3 {
            let data = try Data(contentsOf: fixtures.appendingPathComponent("noise-\(index).f32"))
            let noise = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            let measurement = RuntimeMeasurement()
            let recipe = try await engine.generate(recipe: ImageRecipe(prompt: prompts[index], negativePrompt: "", seed: UInt32(index), steps: 20, mode: .sticker), initialNoise: noise) { _, _ in }
            defer { remove(recipe) }
            let actual = try pixels(ImageGenerationEngine.gallery.appendingPathComponent(recipe.file))
            let reference = try pixels(fixtures.appendingPathComponent("reference-\(index).png"))
            let mse = zip(actual, reference).reduce(0.0) { sum, pair in sum + pow(Double(pair.0) - Double(pair.1), 2) } / Double(actual.count)
            let psnr = 10 * log10(255 * 255 / max(mse, 1e-12))
            XCTAssertGreaterThanOrEqual(psnr, 30, "Native pipeline differs from original: \(prompts[index])")
            var record = measurement.finish(model: "Pinhole-M FP16", phase: "native-parity", detail: "256×256 / 20 steps / CFG 4; original Torch noise fixture \(index)")
            record["sourceImagePSNRdB"] = psnr; RuntimeMeasurement.emit(record)
        }
        await engine.unload()
    }
    func testRepeatedGenerationDeterminismCancellationAndRecovery() async throws {
        let engine = PinholeEngine()
        var first: [UInt8]?
        for index in 0..<10 {
            let measurement = RuntimeMeasurement()
            let recipe = try await engine.generate(recipe: ImageRecipe(prompt: prompts[0], negativePrompt: "", seed: 42, steps: 20, mode: .sticker)) { _, _ in }
            defer { remove(recipe) }
            let actual = try pixels(ImageGenerationEngine.gallery.appendingPathComponent(recipe.file))
            if let first { XCTAssertEqual(actual, first) } else { first = actual }
            var record = measurement.finish(model: "Pinhole-M FP16", phase: "native-stability", detail: "CPU_ONLY / 256×256 / 20 steps; includes generation and persistence")
            record["pass"] = index + 1; record["loadSeconds"] = recipe.loadSeconds; record["inferenceSeconds"] = recipe.inferenceSeconds
            RuntimeMeasurement.emit(record)
        }
        let cancelled = ImageRecipe(prompt: prompts[0], negativePrompt: "", seed: 42, steps: 20, mode: .sticker)
        let task = Task {
            try await engine.generate(recipe: cancelled) { step, _ in
                if step == 2 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do { _ = try await task.value; XCTFail("Cancellation must throw") } catch is CancellationError {} catch { throw error }
        XCTAssertFalse(FileManager.default.fileExists(atPath: ImageGenerationEngine.gallery.appendingPathComponent(cancelled.file).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ImageGenerationEngine.gallery.appendingPathComponent(cancelled.id.uuidString + ".json").path))
        let recovered = try await engine.generate(recipe: ImageRecipe(prompt: prompts[0], negativePrompt: "", seed: 42, steps: 20, mode: .sticker)) { _, _ in }
        defer { remove(recovered) }
        XCTAssertEqual(try pixels(ImageGenerationEngine.gallery.appendingPathComponent(recovered.file)), first)
        await engine.unload()
    }
    @MainActor
    func testChinesePromptAndSavedRecipeSurviveStoreRestart() async throws {
        let store = MobileStore()
        let prompt = "微笑的橙色狐狸贴纸"
        store.generate(prompt: prompt, negative: "", steps: 20, seed: 7, mode: .sticker)
        for _ in 0..<1200 where store.busy != nil { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertNil(store.busy); XCTAssertNil(store.error)
        let recipe = try XCTUnwrap(store.latestImage); defer { remove(recipe) }
        XCTAssertEqual(recipe.imageMode, .sticker); XCTAssertEqual(recipe.originalPrompt, prompt)
        XCTAssertFalse(recipe.prompt.contains("狐狸")); XCTAssertGreaterThan(recipe.elapsed, 0)
        XCTAssertGreaterThan(recipe.inferenceSeconds ?? 0, 0)
        let restored = try XCTUnwrap(MobileStore().recipes.first { $0.id == recipe.id })
        XCTAssertEqual(restored.mode, recipe.mode); XCTAssertEqual(restored.elapsed, recipe.elapsed)
        _ = try pixels(ImageGenerationEngine.gallery.appendingPathComponent(restored.file))
        var legacy = recipe; legacy.mode = nil
        let decoded = try JSONDecoder().decode(ImageRecipe.self, from: JSONEncoder().encode(legacy))
        XCTAssertEqual(decoded.imageMode, .general, "Existing SDXL creations must retain their model mode")
        store.releaseIdleModels()
    }
}
#endif
