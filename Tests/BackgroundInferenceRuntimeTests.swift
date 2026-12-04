#if os(iOS)
import XCTest
import AVFoundation

final class BackgroundInferenceRuntimeTests: XCTestCase {
    override func tearDownWithError() throws { try RuntimeMeasurement.clearCompilationCache() }

    private func shortLoop() throws -> URL {
        let root = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["DEVICEAI_FIXTURES_ROOT"]))
        let source = try AVAudioFile(forReading: root.appendingPathComponent("long-5min.wav"))
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("resume-\(UUID()).caf")
        let destination = try AVAudioFile(forWriting: output, settings: source.processingFormat.settings,
                                          commonFormat: source.processingFormat.commonFormat, interleaved: source.processingFormat.isInterleaved)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: 4096))
        let frames = AVAudioFramePosition(source.processingFormat.sampleRate * 65)
        while source.framePosition < frames {
            try source.read(into: buffer, frameCount: AVAudioFrameCount(min(4096, frames - source.framePosition)))
            try destination.write(from: buffer)
        }
        return output
    }
    @MainActor
    func testBackgroundExpirationPersistsRealSpeechAndRestartResumesWithoutReplacingOldCaptionsEarly() async throws {
        let fixture = try shortLoop()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let provider = TestBackgroundProvider()
        let store = MobileStore(backgroundProvider: provider)
        let original = [Subtitle(start: 0, end: 1, text: "原来已经保存的字幕")]
        await store.importMedia(fixture, name: "断点测试 \(UUID())", subtitles: original)
        let project = try XCTUnwrap(store.project)
        defer { store.delete(project) }
        store.setLanguage("ja"); store.transcribe(force: true)
        for _ in 0..<2400 where store.pendingTranscriptions[project.id] == nil && store.busy != nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        let first = try XCTUnwrap(store.pendingTranscriptions[project.id])
        provider.requests[0].expired()
        for _ in 0..<1200 where store.busy != nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNil(store.busy); XCTAssertNil(store.error)
        XCTAssertEqual(store.project?.subtitles, original)
        XCTAssertEqual(provider.sessions[0].completions, [false])
        let saved = try XCTUnwrap(SpeechCheckpointStore().read(project.id))
        XCTAssertEqual(saved.id, first.id)
        XCTAssertGreaterThanOrEqual(saved.checkpoint.completedFrames, 480000)
        XCTAssertLessThan(saved.checkpoint.completedFrames, saved.checkpoint.totalFrames)
        let resumedProvider = TestBackgroundProvider()
        let restored = MobileStore(backgroundProvider: resumedProvider)
        restored.open(try XCTUnwrap(restored.projects.first { $0.id == project.id }))
        XCTAssertNotNil(restored.transcriptionResumeSeconds)
        restored.transcribe()
        for _ in 0..<2400 where restored.busy != nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNil(restored.busy); XCTAssertNil(restored.error)
        let completed = try XCTUnwrap(restored.project)
        XCTAssertEqual(completed.transcriptionJobID, saved.id)
        XCTAssertNil(restored.transcriptionResumeSeconds)
        XCTAssertNil(SpeechCheckpointStore().read(project.id))
        XCTAssertEqual(resumedProvider.sessions[0].completions, [true])
        let engine = SenseVoiceEngine()
        let measurement = RuntimeMeasurement()
        let resumed = try await engine.transcribe(fixture, language: "ja", resume: saved.checkpoint)
        var record = measurement.finish(model: "SenseVoiceSmall INT8", phase: "checkpoint-resume", detail: "65 s synthetic stability fixture; not human accuracy evidence")
        record["savedFrames"] = saved.checkpoint.completedFrames; record["resumedChunks"] = resumed.resumedChunks
        record["totalChunks"] = resumed.chunks
        RuntimeMeasurement.emit(record)
        XCTAssertEqual(resumed.resumedChunks, saved.checkpoint.chunks)
        XCTAssertEqual(resumed.cues.map(\.text), completed.subtitles.map(\.text))
        let fresh = try await engine.transcribe(fixture, language: "ja")
        XCTAssertEqual(resumed.text, fresh.text)
        XCTAssertEqual(resumed.cues.map(\.text), fresh.cues.map(\.text))
        for (a, b) in zip(resumed.cues, fresh.cues) {
            XCTAssertEqual(a.start, b.start, accuracy: 0.1); XCTAssertEqual(a.end, b.end, accuracy: 0.1)
        }
        await engine.unload()
        restored.delete(completed)
    }
    @MainActor
    func testAutomaticTranslationUsesTheSameContinuedSession() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).resourceURL).appendingPathComponent("Speech/ja.m4a")
        let provider = TestBackgroundProvider()
        let store = MobileStore(backgroundProvider: provider)
        await store.importMedia(fixture, name: "后台识别加翻译 \(UUID())")
        let project = try XCTUnwrap(store.project)
        defer { store.delete(project) }
        store.setLanguage("ja"); store.setTranslateAfterRecognition(true); store.transcribe()
        for _ in 0..<2400 where store.busy != nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNil(store.busy); XCTAssertNil(store.error)
        XCTAssertGreaterThan(store.project?.translatedCount ?? 0, 0)
        XCTAssertEqual(store.project?.translatedCount, store.project?.subtitles.count)
        XCTAssertEqual(provider.requests.count, 1, "Translation must not submit a new foreground-only request from the background")
        XCTAssertEqual(provider.sessions[0].completions, [true])
    }
    @MainActor
    func testGeneralImageTaskSavesParametersBeforeBackgroundCancellation() async throws {
        let previous = try? Data(contentsOf: PendingImageGeneration.file)
        defer {
            if let previous { try? previous.write(to: PendingImageGeneration.file, options: .atomic) }
            else { try? FileManager.default.removeItem(at: PendingImageGeneration.file) }
        }
        let provider = TestBackgroundProvider()
        let store = MobileStore(backgroundProvider: provider)
        store.generate(prompt: "background persistence fixture", negative: "blur", steps: 1, seed: 4421, mode: .general)
        let request = try XCTUnwrap(store.pendingImage)
        store.enteredBackground()
        for _ in 0..<200 where store.busy != nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(store.busy); XCTAssertNil(store.error)
        let restored = try XCTUnwrap(MobileStore().pendingImage)
        XCTAssertEqual(restored.id, request.id); XCTAssertEqual(restored.seed, 4421)
        XCTAssertEqual(restored.prompt, request.prompt)
        XCTAssertTrue(provider.requests.isEmpty)
        XCTAssertEqual(provider.leases[0].completions, [false])
    }
    func testCheckpointIdentityRejectsDifferentSourceLanguageAndAlreadyCommittedRun() throws {
        var project = VideoProject(name: "test", path: "test.mp4", duration: 60)
        project.contentHash = "hash"; project.language = "ja"
        let checkpoint = SpeechCheckpoint(language: "ja", totalFrames: 960000, completedFrames: 480000,
            text: "text", cues: [], detectedLanguages: ["ja"], chunks: 1)
        let saved = SavedTranscription(projectID: project.id, sourceHash: "hash", checkpoint: checkpoint)
        XCTAssertTrue(saved.matches(project))
        project.language = "zh"; XCTAssertFalse(saved.matches(project))
        project.language = "ja"; project.contentHash = "other"; XCTAssertFalse(saved.matches(project))
        project.contentHash = "hash"; project.transcriptionJobID = saved.id; XCTAssertFalse(saved.matches(project))
    }
}
#endif
