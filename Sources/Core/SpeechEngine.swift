import Foundation
import AVFoundation
import CoreML
import WhisperKit

enum DeviceAIError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

actor SpeechEngine {
    enum DecodingProfile: String, Sendable { case legacy, modelDefaults }
    enum AudioPreparation: Sendable, Equatable { case extractTrack, legacyAAC, preparedAudio }
    struct Diagnostics: Sendable {
        var rawText: String
        var languages: [String]
        var decodingProfile: String
    }
    private var engine: WhisperKit?
    private var loadedPath: String?

    func prepare(modelFolder: URL = AppPaths.whisper) async throws {
        guard AppPaths.whisperReady(at: modelFolder) else { throw DeviceAIError.message("字幕模型文件不完整") }
        if engine != nil && loadedPath == modelFolder.path { return }
        struct Manifest: Decodable { var originalRepository: String }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: modelFolder.appendingPathComponent("conversion.json")))
        guard manifest.originalRepository.hasPrefix("openai/whisper-") else { throw DeviceAIError.message("字幕模型来源不受支持") }
        let config = WhisperKitConfig(
            model: manifest.originalRepository.replacingOccurrences(of: "openai/whisper-", with: ""),
            modelFolder: modelFolder.path, tokenizerFolder: modelFolder,
            computeOptions: Self.computeOptions, verbose: false, logLevel: .error,
            prewarm: false, load: true, download: false)
        engine = try await WhisperKit(config)
        loadedPath = modelFolder.path
    }

    func transcribe(
        url: URL,
        modelFolder: URL = AppPaths.whisper,
        language: String? = nil,
        decodingProfile: DecodingProfile = .modelDefaults,
        audioPreparation: AudioPreparation = .extractTrack,
        onProgress: @escaping @Sendable (MediaTaskProgress) -> Void = { _ in },
        onStatus: @escaping @Sendable (String) -> Void,
        onSegments: @escaping @Sendable ([Subtitle]) -> Void,
        onDiagnostics: @escaping @Sendable (Diagnostics) -> Void = { _ in }
    ) async throws -> [Subtitle] {
        guard AppPaths.whisperReady(at: modelFolder) else {
            throw DeviceAIError.message("字幕模型还未准备好。请在「本地模型」中查看转换状态或选择已转换的模型文件夹。")
        }
        try Task.checkCancellation()
        onStatus("正在提取音轨")
        let audio: URL
        if audioPreparation != .preparedAudio {
            audio = try await Self.extractAudio(url, legacyAAC: audioPreparation == .legacyAAC) { value in
                onProgress(MediaTaskProgress(stage: "提取音轨", fraction: value))
            }
        } else {
            audio = url
        }
        defer { if audioPreparation != .preparedAudio { Self.removeExtractedAudio(audio) } }
        try Task.checkCancellation()
        let duration = try await AVURLAsset(url: audio).load(.duration).seconds
        if try Self.isSilent(audio) { return [] }
        if engine == nil || loadedPath != modelFolder.path {
            onStatus("正在加载字幕模型，首次加载可能需要几分钟")
            onProgress(MediaTaskProgress(stage: "加载字幕模型", fraction: nil))
            try await prepare(modelFolder: modelFolder)
        }
        guard let engine else { throw DeviceAIError.message("模型加载失败") }
        try Task.checkCancellation()
        onStatus("正在听取视频并生成字幕")
        onProgress(MediaTaskProgress(stage: "识别语音", fraction: 0))
        engine.segmentDiscoveryCallback = { segments in
            let cues = SubtitleCodec.clipped(Self.convert(segments), duration: duration)
            onSegments(cues)
            if duration > 0, let end = cues.last?.end {
                onProgress(MediaTaskProgress(stage: "识别语音", fraction: min(0.99, end / duration)))
            }
        }
        defer { engine.segmentDiscoveryCallback = nil }
        let suppressed = decodingProfile == .modelDefaults ? try Self.suppressedTokens(in: modelFolder) : []
        let options = DecodingOptions(
            language: language,
            temperatureFallbackCount: 3,
            usePrefillPrompt: true,
            detectLanguage: language == nil,
            skipSpecialTokens: true,
            withoutTimestamps: false,
            wordTimestamps: true,
            suppressBlank: decodingProfile == .modelDefaults,
            suppressTokens: suppressed,
            concurrentWorkerCount: 1
        )
        let results = try await engine.transcribe(
            audioPath: audio.path,
            audioInputOptions: AudioInputOptions(audioLoadingMode: .incremental(chunkDurationSeconds: 300, maxBufferedChunks: 1)),
            decodeOptions: options,
            callback: { _ in Task.isCancelled ? false : nil }
        )
        try Task.checkCancellation()
        onDiagnostics(Diagnostics(rawText: results.map(\.text).joined(separator: " "), languages: results.map(\.language), decodingProfile: decodingProfile.rawValue))
        onProgress(MediaTaskProgress(stage: "识别语音", fraction: 1))
        return SubtitleCodec.clipped(Self.convert(results.flatMap(\.segments)), duration: duration)
    }

    nonisolated static func suppressedTokens(in folder: URL) throws -> [Int] {
        struct Configuration: Decodable { let suppress_tokens: [Int] }
        let configuration = try JSONDecoder().decode(Configuration.self,
            from: Data(contentsOf: folder.appendingPathComponent("generation_config.json")))
        guard !configuration.suppress_tokens.isEmpty, configuration.suppress_tokens.allSatisfy({ $0 >= 0 }) else {
            throw DeviceAIError.message("字幕模型的解码配置不完整")
        }
        return configuration.suppress_tokens
    }

    func unload() async {
        await engine?.unloadModels()
        engine = nil
        loadedPath = nil
    }

    private static var computeOptions: ModelComputeOptions {
        #if os(iOS) && !targetEnvironment(simulator)
        return ModelComputeOptions(melCompute: .cpuAndGPU, audioEncoderCompute: .cpuAndNeuralEngine, textDecoderCompute: .cpuAndNeuralEngine)
        #elseif targetEnvironment(simulator)
        return ModelComputeOptions(melCompute: .cpuOnly, audioEncoderCompute: .cpuOnly, textDecoderCompute: .cpuOnly)
        #else
        return ModelComputeOptions(melCompute: .cpuAndGPU, audioEncoderCompute: .cpuAndGPU, textDecoderCompute: .cpuAndGPU)
        #endif
    }

    nonisolated static func convert(_ segments: [TranscriptionSegment]) -> [Subtitle] {
        segments.flatMap { segment -> [Subtitle] in
            if let words = segment.words, !words.isEmpty {
                let cues = SubtitleSegmenter.captions(words.map {
                    TimedWord(text: $0.word, start: Double($0.start), end: Double($0.end))
                })
                if !cues.isEmpty { return cues }
            }
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: #"<\|[^|]*\|>"#, with: "", options: .regularExpression)
            guard !text.isEmpty, segment.end > segment.start else { return [] }
            return [Subtitle(start: Double(segment.start), end: Double(segment.end), text: text)]
        }
    }

    nonisolated static func extractAudio(_ input: URL, legacyAAC: Bool = false,
        progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: input)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw DeviceAIError.message("这个文件没有音轨。请选择包含声音的视频或音频。") }
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0, duration <= 359_999_999 else { throw DeviceAIError.message("音轨时长无效") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deviceai-audio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let output = directory.appendingPathComponent(legacyAAC ? "audio.m4a" : "audio.caf")
        do {
            if legacyAAC {
                guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
                    throw DeviceAIError.message("无法读取这个文件的音轨")
                }
                try await MediaExport.run(session, to: output, as: .m4a, progress: progress)
            } else {
                try Self.readPCM(asset: asset, tracks: tracks, duration: duration, to: output, progress: progress)
            }
            try Task.checkCancellation()
            return output
        } catch {
            Self.removeExtractedAudio(output)
            throw error
        }
    }

    /// Stream lossless 16 kHz mono PCM in bounded buffers. Avoid AAC priming,
    /// lossy re-encoding and AVAssetExportSession's async cancellation race.
    nonisolated private static func readPCM(asset: AVAsset, tracks: [AVAssetTrack], duration: Double,
        to url: URL, progress: @escaping @Sendable (Double) -> Void) throws {
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw DeviceAIError.message("无法解码这个文件的音轨") }
        reader.add(output)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192),
              let pointer = buffer.floatChannelData?[0] else { throw DeviceAIError.message("无法创建音频缓冲区") }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        var written: Int64 = 0
        var lastProgress: Double = 0
        func write(_ data: CMBlockBuffer?, offset: Int, frames: Int) throws {
            buffer.frameLength = AVAudioFrameCount(frames)
            if let data {
                let code = CMBlockBufferCopyDataBytes(data, atOffset: offset * 4, dataLength: frames * 4, destination: pointer)
                guard code == kCMBlockBufferNoErr else { throw DeviceAIError.message("音轨数据损坏") }
            } else { pointer.update(repeating: 0, count: frames) }
            try file.write(from: buffer)
            written += Int64(frames)
            let fraction = min(0.99, Double(written) / 16000 / duration)
            if fraction - lastProgress >= 0.005 { lastProgress = fraction; progress(fraction) }
        }
        progress(0)
        try Task.checkCancellation()
        guard reader.startReading() else { throw reader.error ?? DeviceAIError.message("无法开始读取音轨") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let frames = CMSampleBufferGetNumSamples(sample)
            guard frames > 0, let data = CMSampleBufferGetDataBuffer(sample) else { continue }
            guard CMBlockBufferGetDataLength(data) >= frames * 4 else { throw DeviceAIError.message("音轨数据不完整") }
            let timestamp = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            guard timestamp.isFinite, abs(timestamp) <= duration + 1 else { throw DeviceAIError.message("音轨时间无效") }
            let start = Int64((timestamp * 16000).rounded())
            // Preserve leading/internal gaps and trim overlapping preroll. This
            // keeps captions aligned with the original video timeline.
            while written < start {
                try Task.checkCancellation()
                try write(nil, offset: 0, frames: Int(min(8192, start - written)))
            }
            var offset = Int(min(Int64(frames), max(0, written - start)))
            while offset < frames {
                try Task.checkCancellation()
                let count = min(8192, frames - offset)
                try write(data, offset: offset, frames: count)
                offset += count
            }
        }
        try Task.checkCancellation()
        guard reader.status == .completed else { throw reader.error ?? DeviceAIError.message("音轨读取未完成") }
        progress(1)
    }

    nonisolated static func removeExtractedAudio(_ output: URL) {
        let directory = output.deletingLastPathComponent()
        guard directory.lastPathComponent.hasPrefix("deviceai-audio-"),
              directory.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    // Reject digital silence before decoding. Whisper can otherwise hallucinate
    // words in the padding of an empty recording. Read fixed-size buffers so
    // long recordings do not allocate the entire waveform.
    nonisolated private static func isSilent(_ url: URL) throws -> Bool {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192) else { return false }
        while file.framePosition < file.length {
            try Task.checkCancellation()
            try file.read(into: buffer)
            guard buffer.frameLength > 0, let channels = buffer.floatChannelData else { break }
            for channel in 0..<Int(buffer.format.channelCount) {
                for index in 0..<Int(buffer.frameLength) where abs(channels[channel][index]) > 0.0000001 { return false }
            }
        }
        return true
    }
}
