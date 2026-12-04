#if os(iOS)
import XCTest
import AVFoundation

/// Research baseline only. Whisper weights are deliberately absent from the app.
final class CompactSpeechQualityTests: XCTestCase {
    private struct Sample: Decodable { let id: String; let language: String; let audio: String; let reference: String }
    func testRetiredWhisperAgainstTheSamePinnedHumanFixtures() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try XCTUnwrap(env["DEVICEAI_QUALITY_FIXTURES"]))
        let folder = URL(fileURLWithPath: try XCTUnwrap(env["DEVICEAI_RETIRED_WHISPER_ROOT"]))
        let samples = try JSONDecoder().decode([Sample].self, from: Data(contentsOf: root.appendingPathComponent("samples.json")))
        XCTAssertEqual(samples.count, 9)
        let engine = SpeechEngine()
        try RuntimeMeasurement.clearCompilationCache()
        let loading = RuntimeMeasurement()
        try await engine.prepare(modelFolder: folder)
        RuntimeMeasurement.emit(loading.finish(model: "Whisper Turbo INT8", phase: "retired-reference-load", detail: "Research baseline; NOT bundled or selectable"))
        for sample in samples {
            let file = root.appendingPathComponent(sample.audio)
            let duration = try await AVURLAsset(url: file).load(.duration).seconds
            let measurement = RuntimeMeasurement()
            let cues = try await engine.transcribe(url: file, modelFolder: folder, onStatus: { _ in }, onSegments: { _ in }, onDiagnostics: { value in
                RuntimeMeasurement.emit(["model": "Whisper Turbo INT8", "phase": "recognition-diagnostics", "detail": sample.id,
                    "rawText": value.rawText, "detectedLanguages": value.languages, "role": "retired-reference"])
            })
            let text = cues.map(\.text).joined(separator: " ")
            var record = measurement.finish(model: "Whisper Turbo INT8", phase: "inference", detail: sample.id)
            record["role"] = "retired-reference"; record["audioDurationSeconds"] = duration
            record["output"] = text; record["reference"] = sample.reference; record["language"] = sample.language
            record["characterErrorRate"] = SpeechQualityTests.errorRate(reference: sample.reference, hypothesis: text, language: sample.language)
            record["realTimeFactor"] = (record["seconds"] as! Double) / duration
            RuntimeMeasurement.emit(record)
            XCTAssertFalse(cues.isEmpty)
        }
        for name in ["kosys-ja.mp4", "mcdc-zh.mp4", "sintel-trailer-en.mp4"] {
            let file = root.deletingLastPathComponent().appendingPathComponent("videos").appendingPathComponent(name)
            let duration = try await AVURLAsset(url: file).load(.duration).seconds
            let measurement = RuntimeMeasurement()
            let cues = try await engine.transcribe(url: file, modelFolder: folder, onStatus: { _ in }, onSegments: { _ in })
            var record = measurement.finish(model: "Whisper Turbo INT8", phase: "video-inference", detail: name)
            record["role"] = "retired-reference"; record["audioDurationSeconds"] = duration
            record["output"] = cues.map(\.text).joined(separator: " "); record["cueCount"] = cues.count
            record["realTimeFactor"] = (record["seconds"] as! Double) / duration
            RuntimeMeasurement.emit(record)
            XCTAssertFalse(cues.isEmpty)
        }
        await engine.unload()
        try RuntimeMeasurement.clearCompilationCache()
    }
}
#endif
