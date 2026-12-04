#if os(iOS)
import XCTest
import AVFoundation

private final class FastRecognitionStarted: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func mark() { lock.lock(); value = true; lock.unlock() }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
}

private final class FastResidentSamples: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UInt64] = []
    func add() { let value = RuntimeMeasurement.memory().resident; lock.lock(); values.append(value); lock.unlock() }
    func snapshot() -> [UInt64] { lock.lock(); defer { lock.unlock() }; return values }
}

final class FastSpeechRuntimeTests: XCTestCase {
    override func tearDownWithError() throws { try RuntimeMeasurement.clearCompilationCache() }

    func testBundledFastModelLanguagesSilenceAndCancellation() async throws {
        XCTAssertTrue(SenseVoiceEngine.ready(), "Fast model must ship, not require a download")
        let fixtures = try XCTUnwrap(Bundle(for: Self.self).resourceURL).appendingPathComponent("Speech")
        let samples = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixtures.appendingPathComponent("expected.json"))) as? [[String: Any]])
        let engine = SenseVoiceEngine()
        try await engine.prepare()
        for sample in samples {
            let file = try XCTUnwrap(sample["file"] as? String)
            let keywords = try XCTUnwrap(sample["expected"] as? [String])
            let result = try await engine.transcribe(fixtures.appendingPathComponent(file))
            let text = sample["language"] as? String == "zh" ? result.text.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? result.text : result.text
            // The synthetic Chinese voice produces the homophone 字母 for 字幕.
            // Keep this error visible and bound the whole sentence CER, rather
            // than requiring a perfect rendering of this ambiguous TTS word.
            if sample["language"] as? String == "zh" {
                let reference = try XCTUnwrap(sample["text"] as? String)
                let normalize: (String) -> [Character] = { Array($0.filter { $0.isLetter || $0.isNumber }) }
                let expected = normalize(reference), actual = normalize(text)
                var previous = Array(0...actual.count)
                for (i, lhs) in expected.enumerated() {
                    var row = [i + 1]
                    for (j, rhs) in actual.enumerated() {
                        row.append(min(row[j] + 1, previous[j + 1] + 1, previous[j] + (lhs == rhs ? 0 : 1)))
                    }
                    previous = row
                }
                let cer = Double(previous[actual.count]) / Double(max(1, expected.count))
                print("FAST_TTS_SMOKE: zh CER=\(cer), reference=\(reference), recognized=\(text)")
                XCTAssertLessThanOrEqual(cer, 0.10, text)
                XCTAssertTrue(text.contains("手机"), text)
            } else {
                for keyword in keywords { XCTAssertTrue(text.lowercased().contains(keyword.lowercased()), text) }
            }
            XCTAssertFalse(result.cues.isEmpty)
        }
        let root = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["DEVICEAI_FIXTURES_ROOT"]))
        let silence = try await engine.transcribe(root.appendingPathComponent("silence.wav"))
        XCTAssertTrue(silence.text.isEmpty && silence.cues.isEmpty)
        let started = FastRecognitionStarted()
        let cancelled = Task {
            try await engine.transcribe(root.appendingPathComponent("long-5min.wav"), onProgress: {
                if $0.stage == "识别语音" { started.mark() }
            })
        }
        for _ in 0..<2000 where !started.get() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(started.get(), "Cancel during the actual pipeline, after extraction")
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("Cancelled speech must stop") }
        catch { XCTAssertTrue(error is CancellationError) }
        await engine.unload()
    }

    func testFiveMinuteFastCaptioningKeepsBoundedMemoryAndTimeline() async throws {
        let root = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["DEVICEAI_FIXTURES_ROOT"]))
        let engine = SenseVoiceEngine()
        try await engine.prepare()
        // AVAssetReader resampling can vary slightly across separate reads.
        // A sub-100 ms tail may add one chunk; keep a strict duration bound.
        let pcm = try await SpeechEngine.extractAudio(root.appendingPathComponent("long-5min.wav"))
        let pcmFile = try AVAudioFile(forReading: pcm)
        let audioDuration = Double(pcmFile.length) / pcmFile.processingFormat.sampleRate
        let minimumChunks = Int(ceil((audioDuration - 0.1) / 30))
        let maximumChunks = Int(ceil((audioDuration + 0.1) / 30))
        SpeechEngine.removeExtractedAudio(pcm)
        XCTAssertEqual(audioDuration, 300, accuracy: 0.1)
        let measurement = RuntimeMeasurement()
        let residents = FastResidentSamples()
        let result = try await engine.transcribe(root.appendingPathComponent("long-5min.wav"), language: "ja", onSegments: { _ in residents.add() })
        let samples = residents.snapshot()
        var record = measurement.finish(model: "SenseVoiceSmall INT8", phase: "long-audio-stability", detail: "300 s TTS loop; stability only")
        record["chunks"] = result.chunks
        record["chunkResidentBytes"] = samples
        record["extractedAudioSeconds"] = audioDuration
        RuntimeMeasurement.emit(record)
        XCTAssertGreaterThanOrEqual(result.chunks, minimumChunks)
        XCTAssertLessThanOrEqual(result.chunks, maximumChunks)
        XCTAssertGreaterThan(result.text.count, 200)
        XCTAssertLessThan(try XCTUnwrap(result.cues.first).start, 5)
        XCTAssertGreaterThan(try XCTUnwrap(result.cues.last).end, 285)
        XCTAssertTrue(result.cues.allSatisfy { $0.start >= 0 && $0.end > $0.start && $0.end <= 300.1 })
        XCTAssertTrue(zip(result.cues, result.cues.dropFirst()).allSatisfy { $0.end <= $1.start })
        XCTAssertEqual(samples.count, result.chunks)
        if samples.count >= 3, let last = samples.last {
            XCTAssertLessThan(Int64(last) - Int64(samples[2]), 128 * 1024 * 1024, "Warm chunk memory must remain bounded")
        }
        // Test-host RSS budget, not an estimate of iPhone memory consumption.
        XCTAssertLessThan(try XCTUnwrap(record["residentPeakBytes"] as? UInt64), 2_750_000_000)
        await engine.unload()
    }

    @MainActor
    func testCaptionsPersistAndRetiredEngineCannotBeSelected() async throws {
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Demo", withExtension: "mp4"))
        // A valid MP4 free box gives the fixture a unique content hash, so this
        // test cannot reuse or delete an existing saved demo/project.
        let unique = FileManager.default.temporaryDirectory.appendingPathComponent("fast-\(UUID()).mp4")
        try FileManager.default.copyItem(at: source, to: unique)
        defer { try? FileManager.default.removeItem(at: unique) }
        let marker = Data(UUID().uuidString.utf8)
        var size = UInt32(8 + marker.count).bigEndian
        var padding = withUnsafeBytes(of: &size) { Data($0) }
        padding.append(Data("free".utf8)); padding.append(marker)
        do {
            let handle = try FileHandle(forWritingTo: unique)
            defer { try? handle.close() }
            try handle.seekToEnd(); try handle.write(contentsOf: padding)
        }
        let store = MobileStore()
        await store.importMedia(unique, name: "快速字幕验收 \(UUID())")
        let imported = try XCTUnwrap(store.project)
        defer { store.delete(imported) }
        XCTAssertEqual(imported.selectedSpeechMode, .fast)
        store.transcribe()
        for _ in 0..<2400 where store.busy != nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNil(store.busy); XCTAssertNil(store.error)
        let completed = try XCTUnwrap(store.project)
        XCTAssertFalse(completed.subtitles.isEmpty)
        XCTAssertTrue(completed.model?.contains("SenseVoiceSmall") == true)
        store.setSpeechMode(.precise)
        store.transcribe()
        XCTAssertNil(store.busy, "Existing subtitles must remain cached when the mode changes")
        let reloaded = MobileStore()
        let saved = try XCTUnwrap(reloaded.projects.first { $0.id == completed.id })
        XCTAssertEqual(saved.subtitles, completed.subtitles)
        XCTAssertEqual(saved.selectedSpeechMode, .fast)
        XCTAssertEqual(saved.transcriptionDate, completed.transcriptionDate)
    }
}
#endif
