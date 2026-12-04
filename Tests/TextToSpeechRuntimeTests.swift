#if os(iOS)
import XCTest
import AVFoundation
import DeviceAIPhonemizers

private final class SpeechChunkStarted: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    func mark() { lock.lock(); started = true; lock.unlock() }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return started }
}

final class TextToSpeechRuntimeTests: XCTestCase {
    override func tearDownWithError() throws { try RuntimeMeasurement.clearCompilationCache() }

    func testBundledSpeechAudioIntelligibilityAndMeasuredRuntime() async throws {
        XCTAssertTrue(TextToSpeechEngine.ready, "TTS must work without a model download")
        let engine = TextToSpeechEngine()
        let loading = RuntimeMeasurement()
        try await engine.load()
        RuntimeMeasurement.emit(loading.finish(model: "Kokoro 82M zh", phase: "tts-first-load", detail: "Fresh engine; simulator Core ML compiler cache state is not an iPhone cold install"))
        let samples: [(String, SpeechVoice, [String])] = [
            ("你好，欢迎使用随身智能。我们可以在手机上生成语音。", .chineseFemale, ["手机", "语音"]),
            ("银行行长在重庆重新办理业务。", .chineseMale, ["银行", "重庆"]),
            ("Hello. We can generate speech directly on your phone.", .englishFemale, ["speech", "phone"])
        ]
        var clips: [(SpeechClip, [String])] = []
        for (text, voice, keywords) in samples {
            let measurement = RuntimeMeasurement()
            let result = try await engine.synthesize(text: text, voice: voice, useCache: false)
            XCTAssertFalse(result.cached)
            let file = try AVAudioFile(forReading: result.clip.url)
            let duration = Double(file.length) / file.processingFormat.sampleRate
            XCTAssertEqual(file.processingFormat.sampleRate, 24000)
            XCTAssertEqual(file.processingFormat.channelCount, 1)
            XCTAssertEqual(duration, result.clip.duration, accuracy: 0.001)
            XCTAssertGreaterThan(duration, 1)
            XCTAssertLessThan(duration, 40)
            var record = measurement.finish(model: "Kokoro 82M zh", phase: "tts-inference", detail: "Text preprocessing + Core ML + WAV persistence; warm model, no output cache")
            record["text"] = text; record["voice"] = voice.rawValue; record["audioDurationSeconds"] = duration
            record["realTimeFactor"] = (record["seconds"] as? Double ?? 0) / duration
            record["file"] = result.clip.url.path
            RuntimeMeasurement.emit(record)
            clips.append((result.clip, keywords))
        }
        await engine.unload()
        let warm = RuntimeMeasurement(); try await engine.load()
        RuntimeMeasurement.emit(warm.finish(model: "Kokoro 82M zh", phase: "tts-warm-load", detail: "New model objects with same-process compiler/filesystem caches"))
        await engine.unload()
        let recognizer = SenseVoiceEngine()
        for (clip, keywords) in clips {
            let result = try await recognizer.transcribe(clip.url, language: clip.voice.mandarin ? "zh" : "en")
            print("TTS_ROUNDTRIP: \(clip.voice.rawValue) INPUT=\(clip.text) OUTPUT=\(result.text)")
            for keyword in keywords { XCTAssertTrue(result.text.lowercased().contains(keyword.lowercased()), result.text) }
            // This is an intelligibility smoke check, not human MOS/listening evidence.
            var record: [String: Any] = ["model": "Kokoro 82M zh", "phase": "tts-roundtrip", "environment": "iOS-simulator", "text": clip.text, "voice": clip.voice.rawValue, "recognized": result.text]
            record["audioDurationSeconds"] = clip.duration
            RuntimeMeasurement.emit(record)
        }
        await recognizer.unload()
    }

    func testSavedAudioCacheSurvivesNewEngineAndCancellationDoesNotCommitPartialWav() async throws {
        let engine = TextToSpeechEngine()
        let text = "这是保存在手机里的本地配音。"
        let initial = try await engine.synthesize(text: text, voice: .chineseFemale, useCache: false)
        let digest = try MediaFingerprint.sha256(initial.clip.url)
        let other = TextToSpeechEngine()
        let measurement = RuntimeMeasurement()
        let cached = try await other.synthesize(text: text, voice: .chineseFemale)
        RuntimeMeasurement.emit(measurement.finish(model: "Kokoro 82M zh", phase: "tts-output-cache", detail: "Reload saved WAV with new engine; no model loading/inference"))
        XCTAssertTrue(cached.cached); XCTAssertEqual(cached.clip.id, initial.clip.id)
        XCTAssertEqual(try MediaFingerprint.sha256(cached.clip.url), digest)
        XCTAssertTrue(TextToSpeechEngine.history().contains { $0.id == initial.clip.id })
        let before = Set(TextToSpeechEngine.history().map(\.id))
        let started = SpeechChunkStarted()
        let task = Task {
            try await engine.synthesize(text: String(repeating: "这是一段用于中断测试的语音。", count: 10), voice: .chineseMale, useCache: false) { _, status in
                if status.hasPrefix("生成配音") { started.mark() }
            }
        }
        for _ in 0..<4000 where !started.get() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(started.get(), "Cancel after actual audio has been generated")
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled audio must not commit") }
        catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(Set(TextToSpeechEngine.history().map(\.id)), before)
        XCTAssertEqual(try MediaFingerprint.sha256(initial.clip.url), digest)
        await engine.unload(); await other.unload()
    }

    func testMandarinPolyphonesDatesChunkBoundsAndInvalidInput() async throws {
        let phonemizer = try LocalPhonemizer()
        XCTAssertEqual(try phonemizer.phonemize("你好。", mandarin: true), "ㄋㄧ2ㄏㄠ3.")
        let polyphones = try phonemizer.phonemize("银行行长在重庆重新办理业务。", mandarin: true)
        XCTAssertTrue(polyphones.contains("阴2ㄏㄤ2ㄏㄤ2ㄓㄤ3"), polyphones)
        XCTAssertTrue(polyphones.contains("ㄔ中2ㄑ应4ㄔ中2ㄒ阴1"), polyphones)
        let date = try phonemizer.phonemize("2026年10月29日", mandarin: true)
        XCTAssertFalse(date.contains("0") || date.contains("6") || date.contains("9"), date)
        let vocabulary = try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: TextToSpeechEngine.folder.appendingPathComponent("vocab.json")))
        let long = String(repeating: polyphones, count: 15)
        let chunks = try TextToSpeechEngine.chunks(long, vocabulary: vocabulary)
        XCTAssertGreaterThan(chunks.count, 1); XCTAssertTrue(chunks.allSatisfy { (3...128).contains($0.count) })
        XCTAssertThrowsError(try TextToSpeechEngine.chunks("你好🙂", vocabulary: vocabulary))
        XCTAssertThrowsError(try phonemizer.phonemize("中文", mandarin: false))
        let engine = TextToSpeechEngine()
        for (text, speed) in [("", Float(1)), (String(repeating: "字", count: 2001), Float(1)), ("你好", Float.nan)] {
            do { _ = try await engine.synthesize(text: text, voice: .chineseFemale, speed: speed); XCTFail("Invalid input accepted") }
            catch { XCTAssertFalse(error is CancellationError) }
        }
    }
}
#endif
