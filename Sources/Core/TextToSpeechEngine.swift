import AVFoundation
import CoreML
import CryptoKit
import DeviceAIPhonemizers

enum SpeechVoice: String, CaseIterable, Codable, Identifiable {
    case chineseFemale = "zf_001", chineseMale = "zm_010", englishFemale = "af_maple"
    var id: String { rawValue }
    var title: String {
        switch self { case .chineseFemale: "中文女声"; case .chineseMale: "中文男声"; case .englishFemale: "英文女声" }
    }
    var mandarin: Bool { self != .englishFemale }
}

struct SpeechClip: Codable, Identifiable, Sendable {
    let id: String
    let text: String
    let voice: SpeechVoice
    let speed: Float
    let duration: Double
    let created: Date
    let model: String
    var url: URL { TextToSpeechEngine.gallery.appendingPathComponent(id + ".wav") }
}

struct SpeechSynthesisResult: Sendable {
    let clip: SpeechClip
    let cached: Bool
}

actor TextToSpeechEngine {
    static let modelID = "kokoro-82m-zh"
    static let pipeline = "kokoro-1.1-zh-split-fp32-fp16-v1"
    static let sampleRate: Double = 24000
    static var folder: URL { AppPaths.modelFolder(modelID) }
    static var gallery: URL { AppPaths.support.appendingPathComponent("Speech") }
    static var ready: Bool {
        ["Frontend.mlmodelc/coremldata.bin", "Decoder.mlmodelc/coremldata.bin", "vocab.json", "zf_001.bin", "zm_010.bin", "af_maple.bin", "conversion.json"].allSatisfy {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
    }
    private var frontend: MLModel?
    private var decoder: MLModel?
    private var phonemizer: LocalPhonemizer?
    private var vocabulary: [String: Int] = [:]
    private var voices: [SpeechVoice: [Float]] = [:]

    func load() throws {
        guard frontend == nil || decoder == nil else { return }
        guard Self.ready else { throw DeviceAIError.message("内置配音模型缺失，请重新安装 App") }
        let config = MLModelConfiguration(); config.computeUnits = .cpuOnly
        let front = try MLModel(contentsOf: Self.folder.appendingPathComponent("Frontend.mlmodelc"), configuration: config)
        try Task.checkCancellation()
        let back = try MLModel(contentsOf: Self.folder.appendingPathComponent("Decoder.mlmodelc"), configuration: config)
        let vocab = try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: Self.folder.appendingPathComponent("vocab.json")))
        let g2p = try LocalPhonemizer()
        frontend = front; decoder = back; vocabulary = vocab; phonemizer = g2p
    }

    func unload() { frontend = nil; decoder = nil; phonemizer = nil; vocabulary = [:]; voices = [:] }

    static func history() -> [SpeechClip] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: gallery, includingPropertiesForKeys: nil)) ?? []
        return urls.filter { $0.pathExtension == "json" }.compactMap { url in
            guard let data = try? Data(contentsOf: url), let item = try? JSONDecoder().decode(SpeechClip.self, from: data),
                  FileManager.default.fileExists(atPath: item.url.path) else { return nil }
            return item
        }.sorted { $0.created > $1.created }
    }

    func synthesize(text: String, voice: SpeechVoice, speed: Float = 1,
                    useCache: Bool = true,
                    onProgress: @escaping @Sendable (Double, String) -> Void = { _, _ in }) async throws -> SpeechSynthesisResult {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 2000 else { throw DeviceAIError.message("请输入 1～2000 个字的配音内容") }
        guard speed.isFinite, (0.75...1.5).contains(speed) else { throw DeviceAIError.message("语速超出支持范围") }
        let key = try JSONEncoder().encode([Self.pipeline, clean, voice.rawValue, String(speed)])
        let id = SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
        let metadata = Self.gallery.appendingPathComponent(id + ".json")
        if useCache, let data = try? Data(contentsOf: metadata), let clip = try? JSONDecoder().decode(SpeechClip.self, from: data),
           clip.model == Self.pipeline, FileManager.default.fileExists(atPath: clip.url.path) {
            onProgress(1, "已读取保存的配音"); return SpeechSynthesisResult(clip: clip, cached: true)
        }
        try Task.checkCancellation()
        onProgress(0.02, "加载本地配音模型")
        try load()
        guard let frontend, let decoder, let phonemizer else { throw DeviceAIError.message("配音模型尚未就绪") }
        let phonemes = try phonemizer.phonemize(clean, mandarin: voice.mandarin)
        let chunks = try Self.chunks(phonemes, vocabulary: vocabulary)
        guard !chunks.isEmpty else { throw DeviceAIError.message("没有可以朗读的内容") }
        if voices[voice] == nil {
            let data = try Data(contentsOf: Self.folder.appendingPathComponent(voice.rawValue + ".bin"))
            guard data.count >= 256 * 4, data.count % (256 * 4) == 0 else { throw DeviceAIError.message("配音音色损坏") }
            voices[voice] = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
        let styles = voices[voice] ?? []
        try FileManager.default.createDirectory(at: Self.gallery, withIntermediateDirectories: true)
        let temporary = Self.gallery.appendingPathComponent(".\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: temporary) }
        var writer: AVAudioFile? = try AVAudioFile(forWriting: temporary, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Self.sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 1)!
        var samples = 0
        for (index, ids) in chunks.enumerated() {
            try Task.checkCancellation()
            let styleIndex = min(max(0, ids.count - 3), styles.count / 256 - 1)
            let style = Array(styles[(styleIndex * 256)..<((styleIndex + 1) * 256)])
            let input = try MLDictionaryFeatureProvider(dictionary: [
                "input_ids": Self.integers(ids), "attention_mask": Self.integers(Array(repeating: 1, count: ids.count)),
                "ref_s": Self.floats(style, shape: [1, 256]), "speed": Self.floats([speed], shape: [1]),
                "random_phases": Self.floats((0..<9).map { _ in Float.random(in: 0..<1) }, shape: [1, 9])
            ])
            let features = try await frontend.prediction(from: input)
            try Task.checkCancellation()
            var decoderInputs: [String: Any] = ["s_content": try Self.floats(Array(style.prefix(128)), shape: [1, 128])]
            for name in ["asr", "F0_pred", "N_pred", "har"] {
                guard let tensor = features.featureValue(for: name)?.multiArrayValue else { throw DeviceAIError.message("配音模型输出不完整") }
                decoderInputs[name] = tensor
            }
            let result = try await decoder.prediction(from: MLDictionaryFeatureProvider(dictionary: decoderInputs))
            guard let audio = result.featureValue(for: "audio")?.multiArrayValue,
                  let lengthTensor = features.featureValue(for: "audio_length_samples")?.multiArrayValue, lengthTensor.count > 0 else { throw DeviceAIError.message("配音输出不完整") }
            let length = lengthTensor[0].intValue
            guard
                  length > 0, length <= audio.count, length <= 2_400_000 else { throw DeviceAIError.message("配音输出长度异常") }
            try Task.checkCancellation()
            let silence = index + 1 < chunks.count ? 2400 : 0
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(length + silence)),
                  let channel = buffer.floatChannelData?[0] else { throw DeviceAIError.message("不能创建音频缓存") }
            buffer.frameLength = AVAudioFrameCount(length + silence)
            for i in 0..<length {
                let value = audio[i].floatValue
                guard value.isFinite else { throw DeviceAIError.message("配音生成了无效采样") }
                channel[i] = min(1, max(-1, value))
            }
            for i in length..<(length + silence) { channel[i] = 0 }
            try writer?.write(from: buffer); samples += length + silence
            onProgress(Double(index + 1) / Double(chunks.count), "生成配音 \(index + 1)/\(chunks.count)")
            await Task.yield()
        }
        writer = nil
        try Task.checkCancellation()
        let clip = SpeechClip(id: id, text: clean, voice: voice, speed: speed, duration: Double(samples) / Self.sampleRate, created: Date(), model: Self.pipeline)
        // Move the complete WAV before committing its index. Interrupted work
        // cannot replace an already saved clip with a partial waveform.
        if FileManager.default.fileExists(atPath: clip.url.path) { try FileManager.default.removeItem(at: clip.url) }
        try FileManager.default.moveItem(at: temporary, to: clip.url)
        try JSONEncoder().encode(clip).write(to: metadata, options: .atomic)
        #if os(iOS)
        for url in [clip.url, metadata] { try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path) }
        #endif
        return SpeechSynthesisResult(clip: clip, cached: false)
    }

    static func chunks(_ phonemes: String, vocabulary: [String: Int]) throws -> [[Int]] {
        var result: [[Int]] = []
        var piece: [Character] = []
        func flush(_ count: Int) {
            let values = piece.prefix(count).compactMap { vocabulary[String($0)] }
            if values.contains(where: { $0 != vocabulary[" "] }) { result.append([0] + values + [0]) }
            piece.removeFirst(count)
        }
        for char in phonemes {
            guard vocabulary[String(char)] != nil else {
                if char.isWhitespace { continue }
                throw DeviceAIError.message("无法朗读字符「\(char)」，请改写这一处文字")
            }
            piece.append(char)
            if ".!?;".contains(char), piece.count >= 8 { flush(piece.count) }
            else if piece.count >= 110 {
                let boundary = piece.lastIndex(where: { " ,12345".contains($0) }).map { $0 + 1 } ?? piece.count
                flush(boundary)
            }
        }
        if !piece.isEmpty { flush(piece.count) }
        return result
    }

    private static func integers(_ values: [Int]) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: [1, NSNumber(value: values.count)], dataType: .int32)
        for (i, value) in values.enumerated() { array[i] = NSNumber(value: value) }
        return array
    }
    private static func floats(_ values: [Float], shape: [NSNumber]) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: shape, dataType: .float32)
        for (i, value) in values.enumerated() { array[i] = NSNumber(value: value) }
        return array
    }
}
