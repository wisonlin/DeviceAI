#if os(iOS)
import XCTest
import AVFoundation
import CoreML
import Accelerate

final class SenseVoiceCandidateTests: XCTestCase {
    private struct Sample: Decodable { var id: String; var language: String; var audio: String; var reference: String }
    func testCandidateSpeedQualityAndLanguageControls() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["DEVICEAI_SENSEVOICE_MODEL_ROOT"], let fixturePath = env["DEVICEAI_QUALITY_FIXTURES"] else { throw XCTSkip("Opt-in speech benchmark candidate") }
        let root = URL(fileURLWithPath: fixturePath), folder = URL(fileURLWithPath: path)
        let samples = try JSONDecoder().decode([Sample].self, from: Data(contentsOf: root.appendingPathComponent("samples.json")))
        XCTAssertEqual(samples.count, 9)
        let manifest = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("conversion.json"))) as? [String: Any])
        let validations = try XCTUnwrap(manifest["validation"] as? [[String: Any]])
        let goldens = Dictionary(uniqueKeysWithValues: validations.compactMap { item -> (String, String)? in
            guard item["component"] as? String == "Recognizer INT8", let id = item["sample"] as? String,
                  let output = item["convertedOutput"] as? String else { return nil }
            return (id, output.replacingOccurrences(of: "<\\|[^|]+\\|>", with: "", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines))
        })
        XCTAssertEqual(goldens.count, 9)
        let engine = SenseVoiceEngine()
        try RuntimeMeasurement.clearCompilationCache()
        let loading = RuntimeMeasurement()
        try await engine.prepare(folder)
        RuntimeMeasurement.emit(loading.finish(model: "SenseVoiceSmall INT8", phase: "candidate-cold-load"))
        var scores: [String: [Double]] = [:]
        for sample in samples {
            let url = root.appendingPathComponent(sample.audio)
            let duration = try await AVURLAsset(url: url).load(.duration).seconds
            let measurement = RuntimeMeasurement()
            let result = try await engine.transcribe(url)
            var record = measurement.finish(model: "SenseVoiceSmall INT8", phase: "candidate-inference", detail: sample.id)
            record["audioDurationSeconds"] = duration; record["realTimeFactor"] = (record["seconds"] as! Double) / duration
            record["output"] = result.text; record["reference"] = sample.reference; record["language"] = sample.language
            record["detectedLanguages"] = result.detectedLanguages; record["languageMode"] = "auto"
            record["characterErrorRate"] = SpeechQualityTests.errorRate(reference: sample.reference, hypothesis: result.text, language: sample.language)
            record["captionOutput"] = result.cues.map(\.text).joined(separator: " ")
            let error = record["characterErrorRate"] as! Double
            scores[sample.language, default: []].append(error)
            XCTAssertLessThanOrEqual(error, 0.25, "Fast-mode sentence quality floor")
            record["featureSeconds"] = result.featureSeconds; record["recognitionSeconds"] = result.recognitionSeconds
            record["decodingSeconds"] = result.decodingSeconds; record["extractionSeconds"] = result.extractionSeconds
            RuntimeMeasurement.emit(record)
            XCTAssertFalse(result.text.isEmpty, sample.id)
            XCTAssertEqual(Self.characters(result.text), Self.characters(result.cues.map(\.text).joined()), "Displayed captions must preserve the full recognized text")
            XCTAssertTrue(zip(result.cues, result.cues.dropFirst()).allSatisfy { $0.end <= $1.start })
            if let golden = goldens[sample.id] { XCTAssertEqual(result.text, golden, "Native frontend/CTC must match the converted original reference") }
        }
        for language in ["zh", "ja", "en"] {
            let values = try XCTUnwrap(scores[language])
            XCTAssertEqual(values.count, 3)
            XCTAssertLessThanOrEqual(values.reduce(0, +) / Double(values.count), 0.10, "Fast-mode mean CER \(language)")
        }
        let videos = root.deletingLastPathComponent().appendingPathComponent("videos")
        for name in ["kosys-ja.mp4", "mcdc-zh.mp4", "sintel-trailer-en.mp4"] {
            let url = videos.appendingPathComponent(name)
            let duration = try await AVURLAsset(url: url).load(.duration).seconds
            let measurement = RuntimeMeasurement()
            let result = try await engine.transcribe(url)
            var record = measurement.finish(model: "SenseVoiceSmall INT8", phase: "candidate-video-inference", detail: name)
            record["audioDurationSeconds"] = duration; record["realTimeFactor"] = (record["seconds"] as! Double) / duration
            record["output"] = result.text; record["chunks"] = result.chunks; record["languageMode"] = "auto"
            record["captionOutput"] = result.cues.map(\.text).joined(separator: " ")
            record["featureSeconds"] = result.featureSeconds; record["recognitionSeconds"] = result.recognitionSeconds
            record["decodingSeconds"] = result.decodingSeconds; record["extractionSeconds"] = result.extractionSeconds
            record["approximateCueCount"] = result.cues.count
            RuntimeMeasurement.emit(record)
            XCTAssertFalse(result.text.isEmpty, name)
            XCTAssertEqual(Self.characters(result.text), Self.characters(result.cues.map(\.text).joined()))
            XCTAssertTrue(zip(result.cues, result.cues.dropFirst()).allSatisfy { $0.end <= $1.start })
            XCTAssertTrue(result.cues.allSatisfy { $0.start >= 0 && $0.end > $0.start && $0.end <= duration + 0.05 })
        }
        for language in ["zh", "ja", "en"] {
            let sample = try XCTUnwrap(samples.first { $0.language == language })
            for mode in ["auto", language] {
                let measurement = RuntimeMeasurement()
                let result = try await engine.transcribe(root.appendingPathComponent(sample.audio), language: mode)
                var record = measurement.finish(model: "SenseVoiceSmall INT8", phase: "candidate-language-control", detail: sample.id)
                record["language"] = language; record["languageMode"] = mode; record["output"] = result.text; record["reference"] = sample.reference
                record["characterErrorRate"] = SpeechQualityTests.errorRate(reference: sample.reference, hypothesis: result.text, language: language)
                RuntimeMeasurement.emit(record)
            }
        }
        await engine.unload()
        let warm = RuntimeMeasurement()
        try await engine.prepare(folder)
        RuntimeMeasurement.emit(warm.finish(model: "SenseVoiceSmall INT8", phase: "candidate-warm-load"))
        await engine.unload()
        try RuntimeMeasurement.clearCompilationCache()
    }
    private static func characters(_ text: String) -> String {
        text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.map(String.init).joined()
    }
}
#endif
