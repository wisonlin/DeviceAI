#if os(iOS)
import XCTest
import AVFoundation

private final class ExtractionProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []
    func add(_ value: Double) { lock.lock(); values.append(value); lock.unlock() }
    func snapshot() -> [Double] { lock.lock(); defer { lock.unlock() }; return values }
}
final class MediaStabilityTests: XCTestCase {
    private func fixture(_ name: String) throws -> URL {
        let folder = try XCTUnwrap(ProcessInfo.processInfo.environment["DEVICEAI_FIXTURES_ROOT"])
        let file = URL(fileURLWithPath: folder).appendingPathComponent(name)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), name)
        return file
    }
    func testLongAudioExtractionReportsPercentageWithoutLargeWaveformAllocation() async throws {
        let source = try fixture("long-5min.wav")
        let values = ExtractionProgress()
        let measurement = RuntimeMeasurement()
        let extracted = try await SpeechEngine.extractAudio(source) { values.add($0) }
        defer { SpeechEngine.removeExtractedAudio(extracted) }
        let duration = try await AVURLAsset(url: extracted).load(.duration).seconds
        XCTAssertEqual(duration, 300, accuracy: 0.2)
        let progress = values.snapshot()
        XCTAssertEqual(progress.first, 0)
        XCTAssertEqual(progress.last, 1)
        XCTAssertTrue(zip(progress, progress.dropFirst()).allSatisfy { $0 <= $1 })
        var record = measurement.finish(model: "AVFoundation PCM extraction", phase: "extraction", detail: "300 seconds → 16 kHz mono float32 CAF")
        record["durationSeconds"] = duration
        RuntimeMeasurement.emit(record)
    }
    func testVideoExportCancellationStopsNativeSession() async throws {
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Demo", withExtension: "mp4"))
        for iteration in 0..<4 {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("export-test-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let asset = AVURLAsset(url: source)
            let session = try XCTUnwrap(AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality))
            session.videoComposition = AVMutableVideoComposition(asset: asset) { request in
                request.finish(with: request.sourceImage, context: nil)
            }
            let values = ExtractionProgress()
            let task = Task { try await MediaExport.run(session, to: directory.appendingPathComponent("video.mp4"), as: .mp4) { values.add($0) } }
            for _ in 0..<4000 {
                let progress = values.snapshot()
                if iteration < 2 ? !progress.isEmpty : progress.contains(where: { $0 > 0 && $0 < 1 }) { break }
                try await Task.sleep(for: .milliseconds(1))
            }
            if iteration >= 2 { XCTAssertTrue(values.snapshot().contains { $0 > 0 && $0 < 1 }) }
            task.cancel()
            do { try await task.value; XCTFail("Cancellation must return an error") }
            catch { XCTAssertTrue(error is CancellationError, error.localizedDescription) }
            for _ in 0..<200 where session.status == .exporting || session.status == .waiting {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertFalse(session.status == .exporting || session.status == .waiting, "Native export must also stop")
        }
    }
    func testNoAudioAndCorruptVideoReturnErrorsInsteadOfCrashing() async throws {
        do {
            let output = try await SpeechEngine.extractAudio(fixture("no-audio.mp4"))
            SpeechEngine.removeExtractedAudio(output)
            XCTFail("A video without sound must not start recognition")
        } catch { XCTAssertTrue(error.localizedDescription.contains("音轨"), error.localizedDescription) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        try Data([0,1,2,3]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            let output = try await SpeechEngine.extractAudio(file)
            SpeechEngine.removeExtractedAudio(output)
            XCTFail("Corrupt media must fail safely")
        } catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
    }
    func testDigitalSilenceDoesNotHallucinateSubtitles() async throws {
        let engine = SenseVoiceEngine()
        let result = try await engine.transcribe(fixture("silence.wav"))
        XCTAssertTrue(result.cues.isEmpty)
        XCTAssertTrue(result.text.isEmpty)
        await engine.unload()
    }

    func testMissingModelReturnsLocalPathWithoutStartingAssetDownload() {
        let name = "missing-model-\(UUID())"
        XCTAssertEqual(AppPaths.modelFolder(name), AppPaths.models.appendingPathComponent(name, isDirectory: true))
        if #available(iOS 26, *) {
            XCTAssertNil(AppPaths.appleHostedModelFolder(AppPaths.whisperModelID))
            #if targetEnvironment(simulator)
            XCTAssertNil(AppPaths.appleHostedModelFolder("sdxl-base"))
            #endif
        }
    }
    func testCancellingActiveExtractionDoesNotLeaveTemporaryFiles() async throws {
        let source = try fixture("long-5min.wav")
        func temporaryFiles() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path).filter { $0.hasPrefix("deviceai-") })
        }
        for iteration in 0..<12 {
            let before = try temporaryFiles()
            let values = ExtractionProgress()
            let task = Task { try await SpeechEngine.extractAudio(source) { values.add($0) } }
            // Alternate cancellation at startup and after actual export progress.
            for _ in 0..<2000 {
                let progress = values.snapshot()
                if iteration % 2 == 0 ? !progress.isEmpty : progress.contains(where: { $0 > 0 && $0 < 1 }) { break }
                try await Task.sleep(for: .milliseconds(1))
            }
            XCTAssertEqual(values.snapshot().first, 0)
            if iteration % 2 != 0 { XCTAssertTrue(values.snapshot().contains { $0 > 0 && $0 < 1 }) }
            task.cancel()
            do {
                let output = try await task.value
                SpeechEngine.removeExtractedAudio(output)
                XCTFail("Cancelled work must not complete")
            } catch { XCTAssertTrue(error is CancellationError, error.localizedDescription) }
            try await Task.sleep(for: .milliseconds(40))
            XCTAssertEqual(try temporaryFiles(), before)
        }
    }
}
#endif
