import Foundation
import CoreML
import CoreGraphics

/// CLIP's byte-level BPE, including punctuation splitting and EOS padding.
/// Kept separate from the SDXL tokenizer: splitting only on spaces changes CLIP inputs.
struct PinholeTokenizer {
    private let vocabulary: [String: Int]
    private let ranks: [String: Int]
    private let bytes: [UInt8: String]
    private let pattern = try! NSRegularExpression(pattern: #"<\|startoftext\|>|<\|endoftext\|>|'s|'t|'re|'ve|'m|'ll|'d|[\p{L}]+|[\p{N}]|[^\s\p{L}\p{N}]+"#, options: .caseInsensitive)

    init(folder: URL) throws {
        vocabulary = try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: folder.appendingPathComponent("vocab.json")))
        guard vocabulary["<|startoftext|>"] == 49406, vocabulary["<|endoftext|>"] == 49407 else {
            throw DeviceAIError.message("贴纸分词器不匹配")
        }
        let lines = try String(contentsOf: folder.appendingPathComponent("merges.txt"), encoding: .utf8).components(separatedBy: .newlines)
        var mapping: [String: Int] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            mapping[line] = mapping.count
        }
        ranks = mapping
        let visible = Array(33...126) + Array(161...172) + Array(174...255)
        var table: [UInt8: String] = [:]
        for value in visible { table[UInt8(value)] = String(UnicodeScalar(value)!) }
        var extra = 0
        for value in 0...255 where table[UInt8(value)] == nil {
            table[UInt8(value)] = String(UnicodeScalar(256 + extra)!); extra += 1
        }
        bytes = table
    }

    func encode(_ input: String) -> (ids: [Int], mask: [Int]) {
        // Matches Transformers BasicTokenizer used by the pinned source environment.
        var cleaned = ""
        for scalar in input.unicodeScalars {
            let value = scalar.value
            if value == 0 || value == 0xfffd { continue }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { cleaned += " "; continue }
            if CharacterSet.controlCharacters.contains(scalar) || scalar.properties.generalCategory == .format { continue }
            let cjk = (0x4e00...0x9fff).contains(value) || (0x3400...0x4dbf).contains(value) ||
                (0x20000...0x2a6df).contains(value) || (0x2a700...0x2b73f).contains(value) ||
                (0x2b740...0x2b81f).contains(value) || (0x2b820...0x2ceaf).contains(value) ||
                (0xf900...0xfaff).contains(value) || (0x2f800...0x2fa1f).contains(value)
            cleaned += cjk ? " \(scalar) " : String(scalar)
        }
        let text = cleaned.precomposedStringWithCanonicalMapping.lowercased()
        var ids = [49406]
        for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text) else { continue }
            let word = String(text[range])
            if word == "<|startoftext|>" || word == "<|endoftext|>" {
                ids.append(vocabulary[word] ?? 49407); continue
            }
            var symbols = word.utf8.map { bytes[$0]! }
            guard !symbols.isEmpty else { continue }
            symbols[symbols.count - 1] += "</w>"
            while symbols.count > 1 {
                let pairs = (0..<(symbols.count - 1)).compactMap { index -> (Int, Int)? in
                    ranks[symbols[index] + " " + symbols[index + 1]].map { (index, $0) }
                }
                guard let best = pairs.min(by: { $0.1 < $1.1 }) else { break }
                let first = symbols[best.0], second = symbols[best.0 + 1]
                var merged: [String] = []; var i = 0
                while i < symbols.count {
                    if i + 1 < symbols.count, symbols[i] == first, symbols[i + 1] == second {
                        merged.append(first + second); i += 2
                    } else { merged.append(symbols[i]); i += 1 }
                }
                symbols = merged
            }
            ids += symbols.map { vocabulary[$0] ?? 49407 }
        }
        ids = Array(ids.prefix(76)) + [49407]
        let mask = Array(repeating: 1, count: ids.count) + Array(repeating: 0, count: 77 - ids.count)
        ids += Array(repeating: 49407, count: 77 - ids.count)
        return (ids, mask)
    }
}

actor PinholeEngine {
    static var folder: URL { AppPaths.modelFolder("pinhole-m-fp16") }
    nonisolated static var ready: Bool {
        ["TextEncoder.mlmodelc", "Generator.mlmodelc", "Decoder.mlmodelc", "vocab.json", "merges.txt", "frontend.json", "conversion.json"].allSatisfy {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
    }
    private struct Frontend: Decodable {
        struct Stats: Decodable { let mean: [Float]; let std: [Float] }
        let resolution: Int
        let latent_stats: Stats
    }
    private var tokenizer: PinholeTokenizer?
    private var text: MLModel?
    private var generator: MLModel?
    private var decoder: MLModel?
    private var null: (context: [Float], pooled: [Float])?
    private var stats: Frontend.Stats?

    func load() throws {
        if generator != nil { return }
        try Task.checkCancellation()
        guard Self.ready else { throw DeviceAIError.message("内置贴纸模型缺失，请重新安装 App") }
        let frontend = try JSONDecoder().decode(Frontend.self, from: Data(contentsOf: Self.folder.appendingPathComponent("frontend.json")))
        guard frontend.resolution == 256, frontend.latent_stats.mean.count == 4, frontend.latent_stats.std.count == 4 else {
            throw DeviceAIError.message("贴纸模型配置不匹配")
        }
        let tokens = try PinholeTokenizer(folder: Self.folder)
        func open(_ name: String) throws -> MLModel {
            let config = MLModelConfiguration()
            // The CPU path is validated against original weights on all platforms.
            config.computeUnits = .cpuOnly
            return try MLModel(contentsOf: Self.folder.appendingPathComponent(name + ".mlmodelc"), configuration: config)
        }
        let encoder = try open("TextEncoder")
        let gen = try open("Generator")
        let dec = try open("Decoder")
        let empty = try Self.encode("", tokenizer: tokens, model: encoder)
        tokenizer = tokens; text = encoder; generator = gen; decoder = dec
        null = empty; stats = frontend.latent_stats
    }

    private static func array(_ values: [Float], shape: [Int]) throws -> MLMultiArray {
        let result = try MLMultiArray(shape: shape.map(NSNumber.init), dataType: .float32)
        guard result.count == values.count else { throw DeviceAIError.message("贴纸模型输入尺寸错误") }
        let pointer = result.dataPointer.bindMemory(to: Float.self, capacity: values.count)
        pointer.update(from: values, count: values.count)
        return result
    }
    private static func values(_ output: MLFeatureProvider, name: String, shape: [Int]) throws -> [Float] {
        guard let tensor = output.featureValue(for: name)?.multiArrayValue,
              tensor.shape.map(\.intValue) == shape else { throw DeviceAIError.message("贴纸模型输出尺寸错误") }
        var stride = 1
        var contiguous = true
        for i in shape.indices.reversed() {
            if tensor.strides[i].intValue != stride { contiguous = false }
            stride *= shape[i]
        }
        let result: [Float]
        if tensor.dataType == .float32 && contiguous {
            result = Array(UnsafeBufferPointer(start: tensor.dataPointer.assumingMemoryBound(to: Float.self), count: tensor.count))
        } else {
            result = (0..<tensor.count).map { tensor[$0].floatValue }
        }
        guard result.allSatisfy(\.isFinite) else { throw DeviceAIError.message("贴纸模型输出无效，请重试") }
        return result
    }
    private static func encode(_ prompt: String, tokenizer: PinholeTokenizer, model: MLModel) throws -> (context: [Float], pooled: [Float]) {
        let tokens = tokenizer.encode(prompt)
        let ids = try MLMultiArray(shape: [1,77], dataType: .int32)
        let mask = try MLMultiArray(shape: [1,77], dataType: .int32)
        for i in 0..<77 { ids[i] = NSNumber(value: tokens.ids[i]); mask[i] = NSNumber(value: tokens.mask[i]) }
        let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["input_ids": ids, "attention_mask": mask]))
        return (try values(output, name: "context", shape: [1,77,512]), try values(output, name: "pooled", shape: [1,512]))
    }

    /// Optional noise is solely for pinned original-framework parity fixtures.
    func generate(recipe: ImageRecipe, initialNoise: [Float]? = nil,
                  progress: @escaping @Sendable (Int, Int) -> Void) throws -> ImageRecipe {
        guard (10...40).contains(recipe.steps) else { throw DeviceAIError.message("贴纸步数应为 10 至 40") }
        let start = ProcessInfo.processInfo.systemUptime
        try load()
        let loaded = ProcessInfo.processInfo.systemUptime
        guard let tokenizer, let text, let generator, let decoder, let null, let stats else { throw DeviceAIError.message("贴纸模型尚未加载") }
        try Task.checkCancellation()
        let condition = try Self.encode(recipe.prompt, tokenizer: tokenizer, model: text)
        let context = try Self.array(condition.context + null.context, shape: [2,77,512])
        let pooled = try Self.array(condition.pooled + null.pooled, shape: [2,512])
        var random = PinholeRandom(seed: UInt64(recipe.seed))
        var x = initialNoise ?? (0..<4096).map { _ in random.normal() }
        guard x.count == 4096, x.allSatisfy(\.isFinite) else { throw DeviceAIError.message("贴纸噪声输入无效") }
        for step in 0..<recipe.steps {
            try Task.checkCancellation()
            let t = Float(1) - Float(step) / Float(recipe.steps)
            let next = Float(1) - Float(step + 1) / Float(recipe.steps)
            let output = try generator.prediction(from: MLDictionaryFeatureProvider(dictionary: [
                "latent": Self.array(x + x, shape: [2,4,32,32]),
                "timestep": Self.array([t,t], shape: [2]), "context": context, "pooled": pooled]))
            let velocity = try Self.values(output, name: "velocity", shape: [2,4,32,32])
            for i in 0..<4096 { x[i] += (next - t) * (velocity[i + 4096] + 4 * (velocity[i] - velocity[i + 4096])) }
            progress(step + 1, recipe.steps)
        }
        try Task.checkCancellation()
        for i in 0..<4096 { x[i] = x[i] * stats.std[i / 1024] + stats.mean[i / 1024] }
        let output = try decoder.prediction(from: MLDictionaryFeatureProvider(dictionary: ["latent": Self.array(x, shape: [1,4,32,32])]))
        let image = try Self.values(output, name: "image", shape: [1,3,256,256])
        var rgba = [UInt8](repeating: 255, count: 256 * 256 * 4)
        for p in 0..<(256 * 256) {
            for c in 0..<3 { rgba[p * 4 + c] = UInt8(((min(1, max(-1, image[c * 65536 + p])) + 1) * 127.5).rounded(.toNearestOrEven)) }
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let cgImage = CGImage(width: 256, height: 256, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 1024,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw DeviceAIError.message("贴纸图片创建失败")
        }
        var result = recipe
        result.mode = .sticker
        result.loadSeconds = loaded - start
        result.inferenceSeconds = ProcessInfo.processInfo.systemUptime - loaded
        result.elapsed = ProcessInfo.processInfo.systemUptime - start
        try ImageGenerationEngine.save(cgImage, recipe: result)
        return result
    }
    func unload() { tokenizer = nil; text = nil; generator = nil; decoder = nil; null = nil; stats = nil }
}

private struct PinholeRandom {
    var seed: UInt64
    mutating func uniform() -> Double {
        seed &+= 0x9e3779b97f4a7c15
        var value = seed
        value = (value ^ (value >> 30)) &* 0xbf58476d1ce4e5b9
        value = (value ^ (value >> 27)) &* 0x94d049bb133111eb
        value ^= value >> 31
        return (Double(value >> 11) + 0.5) / 9007199254740992.0
    }
    mutating func normal() -> Float { Float(sqrt(-2 * log(uniform())) * cos(2 * .pi * uniform())) }
}
