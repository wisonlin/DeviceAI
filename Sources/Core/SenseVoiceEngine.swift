import Foundation
import AVFoundation
import CoreML
import Accelerate

/// Compact multilingual CTC engine. FP32 activations avoid FP16 overflow.
actor SenseVoiceEngine {
    struct Result: Sendable {
        var text: String
        var cues: [Subtitle]
        var detectedLanguages: [String]
        var extractionSeconds: Double
        var featureSeconds: Double
        var recognitionSeconds: Double
        var decodingSeconds: Double
        var chunks: Int
        var resumedChunks: Int = 0
    }
    private struct Configuration: Decodable { var cmvn: [[Float]]; var languages: [String: Int] }
    private var frontend: MLModel?
    private var recognizer: MLModel?
    private var configuration: Configuration?
    private var vocabulary: [String] = []
    func prepare(_ folder: URL = AppPaths.senseVoice) async throws {
        try Task.checkCancellation()
        guard Self.ready(at: folder) else { throw DeviceAIError.message("快速字幕模型文件不完整") }
        if recognizer != nil { return }
        let options = MLModelConfiguration()
        options.computeUnits = .cpuOnly // CPU backend validated against original FP32 weights.
        configuration = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: folder.appendingPathComponent("frontend.json")))
        vocabulary = try JSONDecoder().decode([String].self, from: Data(contentsOf: folder.appendingPathComponent("vocabulary.json")))
        frontend = try await MLModel.load(contentsOf: folder.appendingPathComponent("Fbank.mlmodelc"), configuration: options)
        try Task.checkCancellation()
        recognizer = try await MLModel.load(contentsOf: folder.appendingPathComponent("Recognizer.mlmodelc"), configuration: options)
        try Task.checkCancellation()
    }
    func unload() { frontend = nil; recognizer = nil; configuration = nil; vocabulary = [] }

    private func inputFeatures(_ fbank: MLMultiArray) throws -> MLMultiArray {
        guard let configuration, fbank.dataType == .float32, fbank.shape.count == 3,
              fbank.shape[0].intValue == 1, fbank.shape[1].intValue > 0, fbank.shape[2].intValue == 80,
              configuration.cmvn.count == 2, configuration.cmvn.allSatisfy({ $0.count == 560 }) else {
            throw DeviceAIError.message("快速字幕前处理配置无效")
        }
        let frames = fbank.shape[1].intValue
        let outputFrames = (frames + 5) / 6
        let output = try MLMultiArray(shape: [1, NSNumber(value: outputFrames), 560], dataType: .float32)
        let source = fbank.dataPointer.assumingMemoryBound(to: Float.self)
        let target = output.dataPointer.assumingMemoryBound(to: Float.self)
        let rowStride = fbank.strides[1].intValue, binStride = fbank.strides[2].intValue
        for row in 0..<outputFrames {
            for offset in 0..<7 {
                let frame = min(frames - 1, max(0, row * 6 + offset - 3))
                for bin in 0..<80 {
                    let feature = offset * 80 + bin
                    target[row * 560 + feature] = (source[frame * rowStride + bin * binStride] + configuration.cmvn[0][feature]) * configuration.cmvn[1][feature]
                }
            }
        }
        return output
    }
    private func decode(_ ids: [Int]) -> String {
        var result = "", bytes: [UInt8] = []
        func flush() {
            if !bytes.isEmpty { result += String(decoding: bytes, as: UTF8.self); bytes.removeAll(keepingCapacity: true) }
        }
        for id in ids where vocabulary.indices.contains(id) {
            let piece = vocabulary[id]
            if piece.hasPrefix("<0x"), piece.hasSuffix(">"), let byte = UInt8(piece.dropFirst(3).dropLast(), radix: 16) { bytes.append(byte) }
            else {
                flush()
                if !["<s>", "</s>", "<pad>"].contains(piece) { result += piece }
            }
        }
        flush()
        return result.replacingOccurrences(of: "▁", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func transcribe(_ url: URL, language: String = "auto", resume: SpeechCheckpoint? = nil,
        onProgress: @escaping @Sendable (MediaTaskProgress) -> Void = { _ in },
        onStatus: @escaping @Sendable (String) -> Void = { _ in },
        onSegments: @escaping @Sendable ([Subtitle]) -> Void = { _ in },
        onCheckpoint: @escaping @Sendable (SpeechCheckpoint) async throws -> Void = { _ in }) async throws -> Result {
        try Task.checkCancellation()
        let extractionStart = Date()
        onStatus("正在提取音轨")
        let audio = try await SpeechEngine.extractAudio(url) { onProgress(MediaTaskProgress(stage: "提取音轨", fraction: $0)) }
        defer { SpeechEngine.removeExtractedAudio(audio) }
        let file = try AVAudioFile(forReading: audio, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard file.processingFormat.sampleRate == 16000, file.processingFormat.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 480000),
              let scratch = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096) else {
            throw DeviceAIError.message("无法读取快速字幕音轨")
        }
        let duration = Double(file.length) / 16000
        let extractionSeconds = Date().timeIntervalSince(extractionStart)
        if let resume {
            guard resume.pipeline == SpeechCheckpoint.pipelineVersion, resume.language == language,
                  resume.completedFrames >= 0, resume.completedFrames <= resume.totalFrames,
                  abs(resume.totalFrames - file.length) <= 1600,
                  resume.completedFrames % 480000 == 0 || resume.completedFrames == resume.totalFrames,
                  resume.chunks == Int(resume.completedFrames / 480000 + (resume.completedFrames % 480000 == 0 ? 0 : 1)),
                  resume.cues.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start && $0.start < Double(resume.completedFrames) / 16000 + 0.1 && $0.end <= duration + 0.1 }) else {
                throw DeviceAIError.message("字幕断点与当前音轨不一致，请选择重新转写")
            }
            file.framePosition = resume.completedFrames == resume.totalFrames ? file.length : resume.completedFrames
            onSegments(resume.cues)
        }
        var result = Result(text: resume?.text ?? "", cues: resume?.cues ?? [], detectedLanguages: resume?.detectedLanguages ?? [],
                            extractionSeconds: extractionSeconds, featureSeconds: 0, recognitionSeconds: 0,
                            decodingSeconds: 0, chunks: resume?.chunks ?? 0, resumedChunks: resume?.chunks ?? 0)
        if file.framePosition == file.length {
            onProgress(MediaTaskProgress(stage: "识别语音", fraction: 1)); return result
        }
        if recognizer == nil {
            onStatus("正在加载快速字幕模型")
            onProgress(MediaTaskProgress(stage: "加载字幕模型", fraction: nil))
            try await prepare()
        }
        guard let frontend, let recognizer, let configuration else { throw DeviceAIError.message("快速字幕模型尚未加载") }
        onStatus("正在生成快速字幕")
        onProgress(MediaTaskProgress(stage: "识别语音", fraction: Double(file.framePosition) / Double(file.length)))
        while file.framePosition < file.length {
            try Task.checkCancellation()
            let offset = Double(file.framePosition) / 16000
            // AVAudioFile can return a short read before EOF (e.g. 479232
            // frames for a 480000-frame request). Fill a deterministic block
            // so the same PCM cursor has the same inference boundary on restart.
            let wanted = AVAudioFrameCount(min(480000, file.length - file.framePosition))
            var filled: AVAudioFrameCount = 0
            while filled < wanted {
                try Task.checkCancellation()
                try file.read(into: scratch, frameCount: min(4096, wanted - filled))
                guard scratch.frameLength > 0, let source = scratch.floatChannelData?[0],
                      let destination = buffer.floatChannelData?[0] else {
                    throw DeviceAIError.message("音轨提前结束，未完成的字幕可稍后继续")
                }
                destination.advanced(by: Int(filled)).update(from: source, count: Int(scratch.frameLength))
                filled += scratch.frameLength
            }
            buffer.frameLength = filled
            guard buffer.frameLength > 0, let samples = buffer.floatChannelData?[0] else { break }
            if UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)).allSatisfy({ abs($0) <= 0.0000001 }) {
                result.chunks += 1
                try await onCheckpoint(SpeechCheckpoint(language: language, totalFrames: file.length, completedFrames: file.framePosition,
                    text: result.text, cues: result.cues, detectedLanguages: result.detectedLanguages, chunks: result.chunks))
                onProgress(MediaTaskProgress(stage: "识别语音", fraction: min(0.99, Double(file.framePosition) / Double(file.length))))
                continue
            }
            let count = max(400, Int(buffer.frameLength))
            let waveform = try MLMultiArray(shape: [1, 1, NSNumber(value: count)], dataType: .float32)
            let pointer = waveform.dataPointer.assumingMemoryBound(to: Float.self)
            pointer.update(from: samples, count: Int(buffer.frameLength))
            if count > Int(buffer.frameLength) { pointer.advanced(by: Int(buffer.frameLength)).initialize(repeating: 0, count: count - Int(buffer.frameLength)) }
            let featureStart = Date()
            let fb = try await frontend.prediction(from: MLDictionaryFeatureProvider(dictionary: ["waveform": waveform]))
            guard let fbank = fb.featureValue(for: "fbank")?.multiArrayValue else { throw DeviceAIError.message("快速字幕音频特征无效") }
            let features = try inputFeatures(fbank)
            result.featureSeconds += Date().timeIntervalSince(featureStart)
            let languageID = try MLMultiArray(shape: [1], dataType: .int32)
            languageID[0] = NSNumber(value: configuration.languages[language] ?? 0)
            let recognitionStart = Date()
            let prediction = try await recognizer.prediction(from: MLDictionaryFeatureProvider(dictionary: ["features": features, "language_id": languageID]))
            result.recognitionSeconds += Date().timeIntervalSince(recognitionStart)
            guard let logits = prediction.featureValue(for: "logits")?.multiArrayValue,
                  logits.dataType == .float32, logits.shape.count == 3, logits.shape[0].intValue == 1,
                  logits.shape[2].intValue == vocabulary.count, vocabulary.count > 0,
                  logits.strides[2].intValue == 1 else { throw DeviceAIError.message("快速字幕模型输出无效") }
            let decodingStart = Date()
            let values = logits.dataPointer.assumingMemoryBound(to: Float.self)
            var ids: [Int] = [], tokens: [SenseVoiceCaptioner.Token] = [], previous = -1
            for frame in 0..<logits.shape[1].intValue {
                if frame % 16 == 0 { try Task.checkCancellation() }
                let row = values.advanced(by: frame * logits.strides[1].intValue)
                guard UnsafeBufferPointer(start: row, count: vocabulary.count).allSatisfy({ $0.isFinite }) else {
                    throw DeviceAIError.message("字幕模型计算异常，请停止后重试或选择较短片段")
                }
                var maximum: Float = 0, index: vDSP_Length = 0
                vDSP_maxvi(row, 1, &maximum, &index, vDSP_Length(vocabulary.count))
                let token = Int(index)
                if token != previous && token != 0 {
                    ids.append(token)
                    if frame >= 4 {
                        tokens.append(.init(id: token, start: offset + Double(frame - 4) * 0.06,
                                            end: offset + Double(frame - 3) * 0.06))
                    }
                } else if token != 0, let last = tokens.indices.last, tokens[last].id == token {
                    tokens[last].end = offset + Double(frame - 3) * 0.06
                }
                previous = token
            }
            let raw = decode(ids)
            for name in ["zh", "en", "ja", "yue", "ko"] where raw.contains("<|\(name)|>") {
                if !result.detectedLanguages.contains(name) { result.detectedLanguages.append(name) }
            }
            let text = raw.replacingOccurrences(of: "<\\|[^|]+\\|>", with: "", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { result.text += (result.text.isEmpty ? "" : " ") + text }
            result.cues += SenseVoiceCaptioner.captions(tokens, vocabulary: vocabulary, duration: duration)
            result.cues = SenseVoiceCaptioner.nonOverlapping(result.cues, duration: duration)
            onSegments(result.cues)
            onProgress(MediaTaskProgress(stage: "识别语音", fraction: min(0.99, Double(file.framePosition) / Double(file.length))))
            result.decodingSeconds += Date().timeIntervalSince(decodingStart)
            result.chunks += 1
            try await onCheckpoint(SpeechCheckpoint(language: language, totalFrames: file.length, completedFrames: file.framePosition,
                text: result.text, cues: result.cues, detectedLanguages: result.detectedLanguages, chunks: result.chunks))
        }
        try Task.checkCancellation()
        onProgress(MediaTaskProgress(stage: "识别语音", fraction: 1))
        return result
    }
    nonisolated static func ready(at folder: URL = AppPaths.senseVoice) -> Bool {
        ["Fbank.mlmodelc/coremldata.bin", "Recognizer.mlmodelc/coremldata.bin", "frontend.json", "vocabulary.json", "conversion.json"].allSatisfy {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
    }
}

