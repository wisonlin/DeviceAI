#if os(iOS)
import XCTest
import AVFoundation
import ImageIO
import CoreML

private final class MediaProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [MediaTaskProgress] = []
    func add(_ value: MediaTaskProgress) { lock.lock(); defer { lock.unlock() }; values.append(value) }
    func snapshot() -> [MediaTaskProgress] { lock.lock(); defer { lock.unlock() }; return values }
}

final class PhoneIntegrationTests: XCTestCase {
    override func tearDownWithError() throws {
        try RuntimeMeasurement.clearCompilationCache()
        try super.tearDownWithError()
    }
    @MainActor
    func testJapaneseRecognitionTranslationAndPersistentCache() async throws {
        XCTAssertTrue(TranslationEngine.ready, "The dedicated translation model must be bundled.")
        let source = try XCTUnwrap(Bundle(for: Self.self).resourceURL).appendingPathComponent("Speech/ja.m4a")
        let progress = MediaProgressRecorder()
        let engine = SenseVoiceEngine()
        let cues = try await engine.transcribe(source, onProgress: { progress.add($0) },
                                              onStatus: { print($0) }, onSegments: { _ in }).cues
        await engine.unload()
        XCTAssertFalse(cues.isEmpty)
        for stage in ["提取音轨", "识别语音"] {
            let fractions = progress.snapshot().filter { $0.stage == stage }.compactMap(\.fraction)
            XCTAssertEqual(fractions.first, 0)
            XCTAssertEqual(fractions.last, 1)
            XCTAssertTrue(fractions.allSatisfy { (0...1).contains($0) })
        }
        let store = MobileStore()
        await store.importMedia(source, name: "翻译验收 \(UUID().uuidString)", subtitles: cues)
        let imported = try XCTUnwrap(store.project)
        let initialCount = store.projects.count
        defer { store.delete(imported) }
        let started = Date()
        store.translateSubtitles()
        for _ in 0..<1800 where store.busy != nil { try await Task.sleep(for: .milliseconds(200)) }
        XCTAssertNil(store.busy, "Translation did not finish within six minutes")
        XCTAssertNil(store.error)
        let translated = try XCTUnwrap(store.project)
        XCTAssertEqual(translated.translatedCount, cues.count)
        let chinese = translated.subtitles.compactMap(\.chinese).joined(separator: " ")
        print("IOS_JAPANESE_CHINESE_REPORT: \(chinese)")
        print("IOS_JAPANESE_CHINESE_SECONDS: \(Date().timeIntervalSince(started))")
        XCTAssertTrue(chinese.contains("字幕"), chinese)
        XCTAssertTrue(chinese.contains("日语") || chinese.contains("日文") || chinese.contains("日本语"), chinese)
        let reloaded = MobileStore()
        let restored = try XCTUnwrap(reloaded.projects.first { $0.id == imported.id })
        XCTAssertEqual(restored.subtitles, translated.subtitles)
        XCTAssertEqual(restored.displayMode, .bilingual)
        reloaded.open(restored)
        reloaded.transcribe()
        XCTAssertNil(reloaded.busy, "Saved transcription must be reused without inference")
        reloaded.translateSubtitles()
        XCTAssertNil(reloaded.busy, "Saved translation must be reused without inference")
        await reloaded.importMedia(source)
        XCTAssertEqual(reloaded.project?.id, imported.id)
        XCTAssertEqual(reloaded.projects.count, initialCount)
        XCTAssertEqual(reloaded.project?.translatedCount, cues.count)
    }

    private func requireQwenRuntime() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Qwen needs physical-device validation: this simulator's CPU stateful-model fallback produced incorrect output.")
        #else
        guard ProcessInfo.processInfo.environment["DEVICEAI_MODEL_ROOT"] != nil,
              LanguageEngine.ready else { throw XCTSkip("The locally converted Qwen model is required.") }
        #endif
    }

    func testQwenShortAnswerInIOSRuntime() async throws {
        try requireQwenRuntime()
        let engine = LanguageEngine()
        let answer = try await engine.process(
            text: "两项任务的总预算为300元。",
            instruction: "总预算是多少？只输出数字，不要单位或解释。",
            status: { print($0) }, update: { print("QWEN_IOS_PARTIAL: \($0)") })
        XCTAssertEqual(answer.trimmingCharacters(in: .whitespacesAndNewlines), "300")
        await engine.unload()
    }

    func testQwenExtractsConcreteTasksInIOSRuntime() async throws {
        try requireQwenRuntime()
        let engine = LanguageEngine()
        let result = try await engine.process(
            text: "会议决定：李明在10月22日之前完成视频字幕校对。王芳负责整理相册，截止10月25日。两项任务总预算为300元。",
            instruction: "列出两项待办，每项写负责人、任务和截止日期。最后写总预算。不要增加材料之外的信息。",
            status: { print($0) }, update: { _ in })
        print("QWEN_IOS_RESULT: \(result)")
        XCTAssertTrue(result.contains("李明"))
        XCTAssertTrue(result.contains("王芳"))
        XCTAssertTrue(result.contains("22"))
        XCTAssertTrue(result.contains("25"))
        XCTAssertTrue(result.contains("300"))
        XCTAssertFalse(result.contains("<think>"))
        let translation = try await engine.process(
            text: "一只橙色的猫坐在窗边，温暖的阳光。",
            instruction: "Translate this image description into English. Output only the English translation.",
            status: { _ in }, update: { _ in })
        print("QWEN_IOS_TRANSLATION: \(translation)")
        XCTAssertTrue(translation.lowercased().contains("cat"))
        XCTAssertTrue(translation.lowercased().contains("window"))
        await engine.unload()
    }

    func testSDXLGeneratesShareableImageInIOSRuntime() async throws {
        guard ProcessInfo.processInfo.environment["DEVICEAI_MODEL_ROOT"] != nil,
              ImageGenerationEngine.ready else { throw XCTSkip("The locally converted SDXL model is required.") }
        // Measure initialization separately. Core ML may still page weights in
        // at first prediction; the generation measurement includes that work.
        for component in ["TextEncoder", "TextEncoder2", "UnetChunk1", "UnetChunk2", "VAEDecoder"] {
            try autoreleasepool {
                let configuration = MLModelConfiguration()
                #if targetEnvironment(simulator)
                configuration.computeUnits = .cpuOnly
                #else
                configuration.computeUnits = .cpuAndNeuralEngine
                #endif
                let loading = RuntimeMeasurement()
                let model = try MLModel(contentsOf: ImageGenerationEngine.folder.appendingPathComponent(component + ".mlmodelc"), configuration: configuration)
                RuntimeMeasurement.emit(loading.finish(model: "SDXL " + component, phase: "load-API", detail: "Component initialization; lazy paging may continue at inference"))
                withExtendedLifetime(model) {}
            }
        }
        let engine = ImageGenerationEngine()
        let steps = Int(ProcessInfo.processInfo.environment["DEVICEAI_IMAGE_TEST_STEPS"] ?? "") ?? 20
        let inference = RuntimeMeasurement()
        let recipe = try await engine.generate(recipe: ImageRecipe(
            prompt: "A small orange cat sitting on a wooden windowsill, warm afternoon sunlight, a green plant, detailed natural photography",
            negativePrompt: "blurry, low quality, distorted", seed: 42, steps: steps)) { step, total in
                print("SDXL_IOS_STEP: \(step)/\(total)")
            }
        RuntimeMeasurement.emit(inference.finish(model: "SDXL INT8 / FP32 VAE", phase: "inference-with-lazy-load", detail: "1024×1024, \(steps) step(s)"))
        await engine.unload()
        let file = ImageGenerationEngine.gallery.appendingPathComponent(recipe.file)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(file as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 1024)
        XCTAssertEqual(image.height, 1024)
        XCTAssertGreaterThan(try Data(contentsOf: file).count, 50_000)
        let saved = try JSONDecoder().decode(ImageRecipe.self, from:
            Data(contentsOf: file.deletingPathExtension().appendingPathExtension("json")))
        XCTAssertEqual(saved.seed, 42)
        XCTAssertEqual(saved.steps, steps)
        print("SDXL_IOS_IMAGE: \(file.path)")
        print("SDXL_IOS_SECONDS: \(recipe.elapsed)")
    }

    func testPortraitExportKeepsVideoUpright() async throws {
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Portrait", withExtension: "mp4"))
        let output = try await CaptionVideoExporter.export(video: source,
            captions: [Subtitle(start: 0.5, end: 4, text: "竖屏字幕")], name: "竖屏验证")
        defer { try? FileManager.default.removeItem(at: output.deletingLastPathComponent()) }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: output))
        generator.appliesPreferredTrackTransform = true
        let frame = try await generator.image(at: CMTime(seconds: 2, preferredTimescale: 600))
        XCTAssertGreaterThan(frame.image.height, frame.image.width)
        XCTAssertEqual(frame.image.width, 720)
        XCTAssertEqual(frame.image.height, 1280)
    }
    func testExportedVideoIncludesPlayableAudioAndCaptionTimeline() async throws {
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Demo", withExtension: "mp4"))
        let output = try await CaptionVideoExporter.export(video: source,
            captions: [Subtitle(start: 0.5, end: 4, text: "手机字幕导出测试\n这一句应出现在画面底部")], name: "导出验证")
        let asset = AVURLAsset(url: output)
        let duration = try await asset.load(.duration).seconds
        let sourceDuration = try await AVURLAsset(url: source).load(.duration).seconds
        XCTAssertEqual(duration, sourceDuration, accuracy: 0.1)
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(video.count, 1)
        XCTAssertEqual(audio.count, 1)
        let frame = try await AVAssetImageGenerator(asset: asset).image(at: CMTime(seconds: 2, preferredTimescale: 600))
        XCTAssertGreaterThan(frame.image.width, 100)
        print("CAPTION_EXPORT_FIXTURE: \(output.path)")
    }
    @MainActor
    func testImportedVideoAndEditedCaptionsSurviveRelaunch() async throws {
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Demo", withExtension: "mp4"))
        let store = MobileStore()
        let initialInput = store.writingInput
        let initialOutput = store.writingOutput
        await store.importMedia(source, name: "Integration \(UUID().uuidString)",
                                subtitles: [Subtitle(start: 0.5, end: 2, text: "校对前")])
        let project = try XCTUnwrap(store.project)
        defer {
            store.delete(project)
            store.writingInput = initialInput; store.writingOutput = initialOutput; store.saveWriting()
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.mediaURL(project).path))
        XCTAssertNotEqual(store.mediaURL(project), source)
        XCTAssertGreaterThan(project.duration, 2)
        var cue = try XCTUnwrap(project.subtitles.first)
        cue.text = "已校对的手机字幕"
        cue.start = 0.75
        store.update(cue)
        store.useTranscript()
        XCTAssertTrue(store.writingInput.contains("[00:00] 已校对的手机字幕"))
        let reloaded = MobileStore()
        let restored = try XCTUnwrap(reloaded.projects.first { $0.id == project.id })
        XCTAssertEqual(restored.subtitles.first?.text, cue.text)
        XCTAssertEqual(restored.subtitles.first?.start, 0.75)
        XCTAssertTrue(reloaded.writingInput.contains(cue.text))
        store.undoSubtitles()
        XCTAssertEqual(store.project?.subtitles.first?.text, "校对前")
    }



    func testChinesePhotoSearchInIOSRuntime() async throws {
        guard let fixtures = ProcessInfo.processInfo.environment["DEVICEAI_FIXTURES_ROOT"],
              ProcessInfo.processInfo.environment["DEVICEAI_MODEL_ROOT"] != nil,
              ImageSearchEngine.ready else { throw XCTSkip("Local models and image fixtures are required.") }
        let engine = ImageSearchEngine()
        let imageLoading = RuntimeMeasurement()
        try await engine.prepareImage()
        RuntimeMeasurement.emit(imageLoading.finish(model: "Chinese-CLIP B/16 ImageEncoder INT8", phase: "load"))
        let textLoading = RuntimeMeasurement()
        try await engine.prepareText()
        RuntimeMeasurement.emit(textLoading.finish(model: "Chinese-CLIP B/16 TextEncoder INT8", phase: "load"))
        let files = ["cats.png", "dog.png", "car.jpg"]
        var embeddings: [[Float]] = []
        for file in files {
            let inference = RuntimeMeasurement()
            embeddings.append(try await engine.image(URL(fileURLWithPath: fixtures).appendingPathComponent(file)))
            RuntimeMeasurement.emit(inference.finish(model: "Chinese-CLIP B/16 ImageEncoder INT8", phase: "inference", detail: file))
        }
        for (index, query) in ["一只猫", "一只狗", "一辆汽车"].enumerated() {
            let inference = RuntimeMeasurement()
            let text = try await engine.text(query)
            RuntimeMeasurement.emit(inference.finish(model: "Chinese-CLIP B/16 TextEncoder INT8", phase: "inference", detail: query))
            let scores = embeddings.map { zip($0, text).reduce(Float(0)) { $0 + $1.0 * $1.1 } }
            XCTAssertEqual(scores.indices.max(by: { scores[$0] < scores[$1] }), index, "\(query): \(scores)")
            XCTAssertTrue(scores.allSatisfy(\.isFinite))
        }
        await engine.unload()
    }
}
#endif
