#if os(iOS)
import XCTest
import AVFoundation

/// Opt-in real-human benchmark, separate from fast TTS regression fixtures.
final class SpeechQualityTests: XCTestCase {
    private struct Sample: Decodable {
        var id: String; var language: String; var audio: String; var reference: String
    }
    private struct Model: Decodable { var name: String; var path: String }
    func testRealHumanMultilingualModelComparison() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let fixturePath = environment["DEVICEAI_QUALITY_FIXTURES"],
              let modelsJSON = environment["DEVICEAI_QUALITY_MODELS"] else {
            throw XCTSkip("Run scripts/benchmark_speech.sh for the real-human quality suite")
        }
        let root = URL(fileURLWithPath: fixturePath)
        let samples = try JSONDecoder().decode([Sample].self, from: Data(contentsOf: root.appendingPathComponent("samples.json")))
        let models = try JSONDecoder().decode([Model].self, from: Data(modelsJSON.utf8))
        XCTAssertGreaterThanOrEqual(samples.count, 9)
        XCTAssertGreaterThanOrEqual(models.count, 2)
        var scores: [String: [String: [Double]]] = [:]
        for model in models {
            let engine = SpeechEngine()
            let folder = URL(fileURLWithPath: model.path)
            let loading = RuntimeMeasurement()
            try await engine.prepare(modelFolder: folder)
            RuntimeMeasurement.emit(loading.finish(model: model.name, phase: "load"))
            for sample in samples {
                let audio = root.appendingPathComponent(sample.audio)
                let duration = try await AVURLAsset(url: audio).load(.duration).seconds
                let inference = RuntimeMeasurement()
                let cues = try await engine.transcribe(url: audio,
                    modelFolder: folder, language: nil, onStatus: { print($0) }, onSegments: { _ in },
                    onDiagnostics: { value in
                        RuntimeMeasurement.emit(["model": model.name, "phase": "recognition-diagnostics", "detail": sample.id,
                            "rawText": value.rawText, "detectedLanguages": value.languages, "decodingProfile": value.decodingProfile])
                    })
                let text = cues.map(\.text).joined(separator: " ")
                var measurement = inference.finish(model: model.name, phase: "inference", detail: sample.id)
                measurement["audioDurationSeconds"] = duration
                measurement["realTimeFactor"] = (measurement["seconds"] as! Double) / duration
                measurement["reference"] = sample.reference; measurement["output"] = text
                measurement["language"] = sample.language; measurement["languageMode"] = "auto"
                measurement["decodingProfile"] = "modelDefaults"
                measurement["audioPreparation"] = "PCM 16 kHz mono extraction"
                let errorRate = Self.errorRate(reference: sample.reference, hypothesis: text, language: sample.language)
                measurement["characterErrorRate"] = errorRate
                scores[model.name, default: [:]][sample.language, default: []].append(errorRate)
                measurement["cueCount"] = cues.count
                RuntimeMeasurement.emit(measurement)
                // The retired small model is a research baseline: an empty
                // result is a measured 100% CER, not a failure of the shipped
                // candidate. Both Turbo variants still require real captions.
                if model.name != "Whisper small INT8" { XCTAssertFalse(cues.isEmpty, "\(model.name) \(sample.id)") }
                XCTAssertTrue(cues.allSatisfy { $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start })
            }
            let videos = root.deletingLastPathComponent().appendingPathComponent("videos")
            for name in ["kosys-ja.mp4", "mcdc-zh.mp4", "sintel-trailer-en.mp4"] {
                let file = videos.appendingPathComponent(name)
                XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), name)
                let duration = try await AVURLAsset(url: file).load(.duration).seconds
                let inference = RuntimeMeasurement()
                let cues = try await engine.transcribe(url: file, modelFolder: folder,
                    onStatus: { print($0) }, onSegments: { _ in }, onDiagnostics: { value in
                        RuntimeMeasurement.emit(["model": model.name, "phase": "video-diagnostics", "detail": name,
                            "rawText": value.rawText, "detectedLanguages": value.languages, "decodingProfile": value.decodingProfile])
                    })
                var measurement = inference.finish(model: model.name, phase: "video-inference", detail: name)
                measurement["audioDurationSeconds"] = duration
                measurement["realTimeFactor"] = (measurement["seconds"] as! Double) / duration
                measurement["output"] = cues.map(\.text).joined(separator: " ")
                measurement["cueCount"] = cues.count
                measurement["decodingProfile"] = "modelDefaults"
                RuntimeMeasurement.emit(measurement)
                XCTAssertFalse(cues.isEmpty, name)
            }
            await engine.unload()
            try RuntimeMeasurement.clearCompilationCache()
        }
        for language in ["zh", "ja", "en"] {
            let full = try XCTUnwrap(scores["Whisper Turbo FP16"]?[language])
            let compact = try XCTUnwrap(scores["Whisper Turbo INT8"]?[language])
            XCTAssertEqual(full.count, 3); XCTAssertEqual(compact.count, 3)
            let fullAverage = full.reduce(0, +) / Double(full.count)
            let compactAverage = compact.reduce(0, +) / Double(compact.count)
            // Keep a useful quality floor and prevent quantization regressions.
            XCTAssertLessThanOrEqual(compactAverage, 0.20, language)
            XCTAssertLessThanOrEqual(compactAverage, fullAverage + 0.03, language)
        }
    }

    func testLanguageAndExtractionControls() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let fixturePath = environment["DEVICEAI_QUALITY_FIXTURES"],
              let modelsJSON = environment["DEVICEAI_QUALITY_MODELS"] else {
            throw XCTSkip("Run the real-human benchmark script")
        }
        let root = URL(fileURLWithPath: fixturePath)
        let samples = try JSONDecoder().decode([Sample].self, from: Data(contentsOf: root.appendingPathComponent("samples.json")))
        let models = try JSONDecoder().decode([Model].self, from: Data(modelsJSON.utf8))
        let model = try XCTUnwrap(models.first { $0.name == "Whisper small INT8" })
        let engine = SpeechEngine()
        let folder = URL(fileURLWithPath: model.path)
        for sample in samples where ["cmn_hans_cn-1883", "ja_jp-1813", "en_us-1904"].contains(sample.id) {
            for mode in 0..<4 {
                let profile: SpeechEngine.DecodingProfile = mode == 0 ? .legacy : .modelDefaults
                let language = mode < 2 ? nil : sample.language
                let preparation: SpeechEngine.AudioPreparation = mode == 3 ? .preparedAudio : .legacyAAC
                let measurement = RuntimeMeasurement()
                let cues = try await engine.transcribe(url: root.appendingPathComponent(sample.audio), modelFolder: folder,
                    language: language, decodingProfile: profile, audioPreparation: preparation,
                    onStatus: { _ in }, onSegments: { _ in })
                let text = cues.map(\.text).joined(separator: " ")
                var result = measurement.finish(model: model.name, phase: "diagnostic-control", detail: sample.id)
                result["reference"] = sample.reference; result["output"] = text; result["language"] = sample.language
                result["languageMode"] = language ?? "auto"; result["decodingProfile"] = profile.rawValue
                result["audioPreparation"] = mode == 3 ? "original PCM" : "AAC extraction"
                result["characterErrorRate"] = Self.errorRate(reference: sample.reference, hypothesis: text, language: sample.language)
                RuntimeMeasurement.emit(result)
                XCTAssertFalse(cues.isEmpty)
                if mode > 0 { XCTAssertFalse(text.contains("[BLANK_AUDIO]"), text) }
            }
        }
        await engine.unload()
        try RuntimeMeasurement.clearCompilationCache()
    }

    /// Always runs the real pipeline, bypassing project/subtitle caching. The
    /// second pass distinguishes reuse of loaded weights from saved results.
    func testColdAndWarmShippingModelPerformance() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let fixturePath = environment["DEVICEAI_QUALITY_FIXTURES"],
              let modelsJSON = environment["DEVICEAI_QUALITY_MODELS"] else {
            throw XCTSkip("Run scripts/benchmark_speech.sh")
        }
        let models = try JSONDecoder().decode([Model].self, from: Data(modelsJSON.utf8))
        let model = try XCTUnwrap(models.first { $0.name == "Whisper Turbo INT8" })
        let folder = URL(fileURLWithPath: model.path)
        let videos = URL(fileURLWithPath: fixturePath).deletingLastPathComponent().appendingPathComponent("videos")
        let engine = SpeechEngine()
        try RuntimeMeasurement.clearCompilationCache()
        let cold = RuntimeMeasurement()
        try await engine.prepare(modelFolder: folder)
        RuntimeMeasurement.emit(cold.finish(model: model.name, phase: "performance-cold-load",
            detail: "Core ML compiled cache removed; OS file cache not flushed"))
        for pass in 1...2 {
            for name in ["mcdc-zh.mp4", "kosys-ja.mp4", "sintel-trailer-en.mp4"] {
                let file = videos.appendingPathComponent(name)
                let duration = try await AVURLAsset(url: file).load(.duration).seconds
                XCTAssertTrue(duration.isFinite && duration > 0)
                let probe = FirstCaptionProbe()
                let inference = RuntimeMeasurement()
                let cues = try await engine.transcribe(url: file, modelFolder: folder,
                    onStatus: { _ in }, onSegments: { if !$0.isEmpty { probe.mark() } })
                var result = inference.finish(model: model.name, phase: "performance-inference", detail: name)
                result["pass"] = pass
                result["audioDurationSeconds"] = duration
                result["realTimeFactor"] = (result["seconds"] as! Double) / duration
                result["firstCaptionSeconds"] = try XCTUnwrap(probe.elapsed)
                result["output"] = cues.map(\.text).joined(separator: " ")
                result["computeBackend"] = "CPU only in Simulator; device uses CPU + Neural Engine"
                RuntimeMeasurement.emit(result)
                XCTAssertFalse(cues.isEmpty)
            }
        }
        await engine.unload()
        let warm = RuntimeMeasurement()
        try await engine.prepare(modelFolder: folder)
        RuntimeMeasurement.emit(warm.finish(model: model.name, phase: "performance-warm-load",
            detail: "New model load after unload; Core ML compiled cache retained"))
        await engine.unload()
        try RuntimeMeasurement.clearCompilationCache()
    }

    private final class FirstCaptionProbe: @unchecked Sendable {
        private let started = Date()
        private let lock = NSLock()
        private var first: Double?
        func mark() {
            lock.lock(); defer { lock.unlock() }
            if first == nil { first = Date().timeIntervalSince(started) }
        }
        var elapsed: Double? {
            lock.lock(); defer { lock.unlock() }
            return first
        }
    }
    private static func normalized(_ text: String, language: String) -> [Character] {
        let converted = language == "zh" ? text.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? text : text
        return Array(converted.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined())
    }
    static func errorRate(reference: String, hypothesis: String, language: String) -> Double {
        let a = normalized(reference, language: language), b = normalized(hypothesis, language: language)
        var previous = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var row = [i + 1]
            for (j, y) in b.enumerated() { row.append(min(row[j] + 1, previous[j + 1] + 1, previous[j] + (x == y ? 0 : 1))) }
            previous = row
        }
        return Double(previous.last ?? 0) / Double(max(1, a.count))
    }
}
#endif
