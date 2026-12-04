import Foundation
import CoreML
import Tokenizers

/// A dedicated multilingual translator, independent of the optional writing LLM.
actor TranslationEngine {
    static var folder: URL { AppPaths.modelFolder("small100") }
    nonisolated static var ready: Bool {
        ["Vocabulary.mlmodelc", "Encoder.mlmodelc", "Decoder.mlmodelc", "tokenizer.json", "runtime.json", "conversion.json"].allSatisfy {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
    }
    private struct Runtime: Decodable {
        var length: Int
        var pad: Int
        var eos: Int
        var languages: [String: Int]
        var sourceMap: [Int]
        var targetMap: [Int]
    }
    private var runtime: Runtime?
    private var tokenizer: (any Tokenizer)?
    private var lookup: MLModel?
    private var projection: MLModel?
    private var encoder: MLModel?
    private var decoder: MLModel?

    func load() async throws {
        if encoder != nil { return }
        guard Self.ready else { throw DeviceAIError.message("内置翻译模型缺失，请重新安装 App") }
        let metadata = try JSONDecoder().decode(Runtime.self, from: Data(contentsOf: Self.folder.appendingPathComponent("runtime.json")))
        func open(_ name: String, function: String? = nil) throws -> MLModel {
            let config = MLModelConfiguration()
            #if targetEnvironment(simulator)
            config.computeUnits = .cpuOnly
            #else
            config.computeUnits = InferenceExecution.backgroundSafe ? .cpuOnly : .cpuAndNeuralEngine
            #endif
            config.functionName = function
            return try MLModel(contentsOf: Self.folder.appendingPathComponent(name + ".mlmodelc"), configuration: config)
        }
        let vocabulary = try open("Vocabulary", function: "embedding")
        let head = try open("Vocabulary", function: "projection")
        let encoding = try open("Encoder")
        let decoding = try open("Decoder")
        let tokens = try await AutoTokenizer.from(modelFolder: Self.folder)
        runtime = metadata; tokenizer = tokens
        lookup = vocabulary; projection = head; encoder = encoding; decoder = decoding
    }

    func tokenIDs(_ text: String) async throws -> [Int] {
        try await load()
        guard let runtime, let tokenizer else { throw DeviceAIError.message("翻译分词器未加载") }
        return try tokenizer.encode(text: text, addSpecialTokens: false).map { id in
            guard runtime.sourceMap.indices.contains(id) else { throw DeviceAIError.message("翻译分词结果无效") }
            return runtime.sourceMap[id]
        }
    }

    func translate(text: String, target: String = "zh") async throws -> String {
        try Task.checkCancellation()
        try await load()
        guard let runtime, let tokenizer else { throw DeviceAIError.message("翻译模型未加载") }
        let pieces = TokenBudgetSplitter.split(text, budget: runtime.length - 2) {
            tokenizer.encode(text: $0, addSpecialTokens: false).count
        }
        var translated: [String] = []
        for piece in pieces { translated.append(try decode(piece, target: target)) }
        let output = TranslationTerminology.apply(translated.joined(separator: "\n"), source: text, target: target)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !output.isEmpty else { throw DeviceAIError.message("没有生成译文，请校对原字幕后重试") }
        return target == "zh" ? output.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? output : output
    }

    private func decode(_ text: String, target: String) throws -> String {
        guard let runtime, let tokenizer, let lookup, let projection, let encoder, let decoder,
              let language = runtime.languages[target] else { throw DeviceAIError.message("暂不支持这个翻译目标语言") }
        let source = tokenizer.encode(text: text, addSpecialTokens: false).map { runtime.sourceMap[$0] }
        guard source.count <= runtime.length - 2 else { throw DeviceAIError.message("这条字幕超过翻译长度限制，请拆分后重试") }
        let ids = try integers([language] + source + [runtime.eos], length: runtime.length, pad: runtime.pad)
        let sourceMask = try integers([Int](repeating: 1, count: source.count + 2), length: runtime.length, pad: 0)
        let sourceEmbeddings = try predict(lookup, ["ids": ids], output: "embeddings")
        let encoded = try predict(encoder, ["embeddings": sourceEmbeddings, "mask": sourceMask], output: "encoded")
        var generated = [runtime.eos]
        for _ in 1..<runtime.length {
            try Task.checkCancellation()
            let targetIDs = try integers(generated, length: runtime.length, pad: runtime.pad)
            let targetMask = try integers([Int](repeating: 1, count: generated.count), length: runtime.length, pad: 0)
            let embeddings = try predict(lookup, ["ids": targetIDs], output: "embeddings")
            let index = try MLMultiArray(shape: [1], dataType: .int32)
            index[0] = NSNumber(value: generated.count - 1)
            let hidden = try predict(decoder, ["embeddings": embeddings, "mask": targetMask,
                "encoded": encoded, "source_mask": sourceMask, "index": index], output: "hidden")
            let next = try predict(projection, ["hidden": hidden], output: "token")[0].intValue
            if next == runtime.eos {
                let pieces = try generated.dropFirst().map { id -> Int in
                    guard runtime.targetMap.indices.contains(id) else { throw DeviceAIError.message("翻译模型返回无效文字") }
                    return runtime.targetMap[id]
                }
                return tokenizer.decode(tokens: pieces, skipSpecialTokens: true)
            }
            generated.append(next)
        }
        throw DeviceAIError.message("这条字幕的译文过长，请拆分原字幕后继续；已完成的译文已保存")
    }

    func translateToChinese(_ subtitles: [Subtitle], progress: @escaping @Sendable (Int, Int) -> Void,
        checkpoint: @escaping @Sendable (Subtitle) async throws -> Void) async throws {
        var completed = subtitles.filter { $0.chinese != nil }.count
        progress(completed, subtitles.count)
        for cue in subtitles where cue.chinese == nil {
            var result = cue
            result.translation = try await translate(text: cue.text)
            result.translationSource = cue.text
            try Task.checkCancellation()
            try await checkpoint(result)
            completed += 1
            progress(completed, subtitles.count)
        }
    }

    private func integers(_ values: [Int], length: Int, pad: Int) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: [1, NSNumber(value: length)], dataType: .int32)
        for index in 0..<length { array[index] = NSNumber(value: index < values.count ? values[index] : pad) }
        return array
    }
    private func predict(_ model: MLModel, _ arrays: [String: MLMultiArray], output: String) throws -> MLMultiArray {
        let result = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: arrays))
        guard let array = result.featureValue(for: output)?.multiArrayValue else { throw DeviceAIError.message("翻译模型没有返回结果") }
        return array
    }
    func unload() { lookup = nil; projection = nil; encoder = nil; decoder = nil; tokenizer = nil; runtime = nil }
}
