#if os(iOS)
import Foundation
import CoreML
import Tokenizers

struct PhotoQueryInference: Sendable {
    let fields: PhotoQueryFields?
    let promptTokens: Int
    let generatedTokens: Int
    let raw: String
}

actor PhotoQueryEngine {
    static let modelID = "qwen25-photo-query-int4"
    static let displayName = "Qwen2.5 0.5B · INT4 Core ML"
    static let maxQueryLength = 160
    private static let context = 512
    private static let cachePlanes = 48
    private static let kvHeads = 2
    private static let headSize = 64
    private static let eos = [151643, 151645]
    nonisolated static var folder: URL { AppPaths.modelFolder(modelID) }
    nonisolated static var ready: Bool {
        ["Decoder.mlmodelc/coremldata.bin", "tokenizer.json", "tokenizer_config.json", "prompt.txt",
         "conversion.json"].allSatisfy { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
    }

    private var model: MLModel?
    private var tokenizer: (any Tokenizer)?
    private var prompt: String?

    func load() async throws {
        if model != nil { return }
        guard Self.ready else { throw DeviceAIError.message("离线找图语言模型缺失，请更新 App") }
        try Task.checkCancellation()
        let config = MLModelConfiguration()
        #if targetEnvironment(simulator)
        config.computeUnits = .cpuOnly
        #else
        config.computeUnits = InferenceExecution.backgroundSafe ? .cpuOnly : .cpuAndNeuralEngine
        #endif
        let tokens = try await AutoTokenizer.from(modelFolder: Self.folder, strict: false)
        try Task.checkCancellation()
        let instructions = try String(contentsOf: Self.folder.appendingPathComponent("prompt.txt"), encoding: .utf8)
        let decoder = try MLModel(contentsOf: Self.folder.appendingPathComponent("Decoder.mlmodelc"), configuration: config)
        model = decoder
        tokenizer = tokens
        prompt = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func interpret(_ query: String) async throws -> PhotoQueryInference {
        guard !query.isEmpty, query.count <= Self.maxQueryLength else {
            throw DeviceAIError.message("请输入 1～\(Self.maxQueryLength) 字的找图描述")
        }
        try await load()
        guard let model, let tokenizer, let prompt else { throw DeviceAIError.message("找图语言模型未加载") }
        let input = query.replacingOccurrences(of: "<|", with: "＜|")
            .components(separatedBy: .newlines).joined(separator: " ")
        let message = "\(prompt)\n<|im_start|>user\n\(input)<|im_end|>\n<|im_start|>assistant\n"
        let promptIDs = tokenizer.encode(text: message, addSpecialTokens: false)
        guard !promptIDs.isEmpty, promptIDs.count <= Self.context - 64 else {
            throw DeviceAIError.message("找图描述过长，请缩短后再试")
        }
        let cache = try MLMultiArray(shape: [Self.cachePlanes, Self.kvHeads, Self.context, Self.headSize]
            .map { NSNumber(value: $0) }, dataType: .float16)
        cache.dataPointer.initializeMemory(as: UInt16.self, repeating: 0, count: cache.count)
        var position = 0
        var tokens = promptIDs
        var generated: [Int] = []
        var content = ""
        for _ in 0..<64 {
            try Task.checkCancellation()
            let prediction = try await model.prediction(from: Self.features(tokens, position: position, cache: cache))
            guard let next = prediction.featureValue(for: "nextToken")?.multiArrayValue?[0].intValue,
                  let newCache = prediction.featureValue(for: "newCache")?.multiArrayValue else {
                throw DeviceAIError.message("找图模型未返回预期的解码结果")
            }
            generated.append(next)
            if Self.eos.contains(next) { break }
            content = tokenizer.decode(tokens: generated, skipSpecialTokens: true)
            if let fields = PhotoQueryFields.decode(content) {
                try Task.checkCancellation()
                return PhotoQueryInference(fields: fields, promptTokens: promptIDs.count, generatedTokens: generated.count, raw: content)
            }
            try Self.copy(newCache, into: cache, position: position, length: tokens.count)
            position += tokens.count
            tokens = [next]
        }
        try Task.checkCancellation()
        return PhotoQueryInference(fields: nil, promptTokens: promptIDs.count, generatedTokens: generated.count, raw: content)
    }

    func unload() {
        model = nil
        tokenizer = nil
        prompt = nil
    }

    private static func features(_ tokens: [Int], position: Int, cache: MLMultiArray) throws -> MLDictionaryFeatureProvider {
        let length = tokens.count
        let ids = try MLMultiArray(shape: [NSNumber(value: length)], dataType: .int32)
        let positions = try MLMultiArray(shape: [NSNumber(value: length)], dataType: .int32)
        let columns = context + length
        let mask = try MLMultiArray(shape: [NSNumber(value: length), NSNumber(value: columns)], dataType: .float16)
        let values = mask.dataPointer.initializeMemory(as: UInt16.self,
                                                       repeating: Float16(-10_000).bitPattern, count: mask.count)
        for row in 0..<length {
            ids[row] = NSNumber(value: tokens[row])
            positions[row] = NSNumber(value: position + row)
            let start = row * columns
            for column in 0..<position { values[start + column] = 0 }
            for column in 0...row { values[start + context + column] = 0 }
        }
        return try MLDictionaryFeatureProvider(dictionary: ["tokens": ids, "positions": positions, "past": cache, "mask": mask])
    }

    private static func copy(_ output: MLMultiArray, into cache: MLMultiArray, position: Int, length: Int) throws {
        guard output.dataType == .float16, output.shape.map(\.intValue) == [cachePlanes, kvHeads, length, headSize],
              position + length <= context else {
            throw DeviceAIError.message("找图模型返回的缓存形状无效")
        }
        let source = output.dataPointer.assumingMemoryBound(to: UInt16.self)
        let target = cache.dataPointer.assumingMemoryBound(to: UInt16.self)
        let from = output.strides.map(\.intValue)
        let to = cache.strides.map(\.intValue)
        for plane in 0..<cachePlanes {
            for head in 0..<kvHeads {
                for row in 0..<length {
                    let start = plane * from[0] + head * from[1] + row * from[2]
                    let end = plane * to[0] + head * to[1] + (position + row) * to[2]
                    if from[3] == 1 && to[3] == 1 {
                        target.advanced(by: end).update(from: source.advanced(by: start), count: headSize)
                    } else {
                        for col in 0..<headSize { target[end + col * to[3]] = source[start + col * from[3]] }
                    }
                }
            }
        }
    }
}
#endif
