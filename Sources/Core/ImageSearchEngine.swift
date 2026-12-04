import Accelerate
import Foundation
import CoreML
import Vision
import ImageIO

struct PhotoRecord: Identifiable, Codable, Sendable {
    var id: String { path }
    var path: String
    var modified: Date
    var embedding: [Float]
    var embeddingModel: String? = nil
}

actor ImageSearchEngine {
    static let modelID = "chinese-clip-b16-int8"
    static let indexVersion = "chinese-clip-b16-int8@36e679e65c2a2fead755ae21162091293ad37834"
    static let embeddingDimension = 512
    static var folder: URL { AppPaths.modelFolder(modelID) }
    private var imageModel: VNCoreMLModel?
    private var textModel: MLModel?
    private var tokenizer: ChineseTokenizer?
    private var textVector: (query: String, values: [Float])?
    private static var computeUnits: MLComputeUnits {
        #if os(iOS) && !targetEnvironment(simulator)
        return InferenceExecution.backgroundSafe ? .cpuOnly : .cpuAndNeuralEngine
        #else
        return .cpuOnly
        #endif
    }

    nonisolated static var ready: Bool {
        ["ImageEncoder.mlmodelc", "TextEncoder.mlmodelc", "vocab.txt", "conversion.json"].allSatisfy {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
    }

    func prepareImage() throws {
        try Task.checkCancellation()
        guard Self.ready else { throw DeviceAIError.message("搜图模型还在准备中") }
        if imageModel == nil {
            let config = MLModelConfiguration()
            config.computeUnits = Self.computeUnits
            imageModel = try VNCoreMLModel(for: MLModel(contentsOf: Self.folder.appendingPathComponent("ImageEncoder.mlmodelc"), configuration: config))
        }
    }

    func image(_ url: URL) throws -> [Float] {
        try prepareImage()
        let source = CGImageSourceCreateWithURL(url as CFURL, nil)
        let properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
        let rawOrientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value ?? 1
        let orientation = CGImagePropertyOrientation(rawValue: rawOrientation) ?? .up
        return try encodeImage(VNImageRequestHandler(url: url, orientation: orientation))
    }

    func image(_ image: CGImage, orientation: CGImagePropertyOrientation) throws -> [Float] {
        try prepareImage()
        return try encodeImage(VNImageRequestHandler(cgImage: image, orientation: orientation))
    }

    private func encodeImage(_ handler: VNImageRequestHandler) throws -> [Float] {
        guard let imageModel else { throw DeviceAIError.message("搜图模型未加载") }
        let request = VNCoreMLRequest(model: imageModel)
        request.imageCropAndScaleOption = .centerCrop
        try handler.perform([request])
        guard let observation = request.results?.first as? VNCoreMLFeatureValueObservation,
              let array = observation.featureValue.multiArrayValue else {
            throw DeviceAIError.message("无法提取这张照片的画面特征")
        }
        return try normalized(array)
    }

    func prepareText() throws {
        try Task.checkCancellation()
        guard Self.ready else { throw DeviceAIError.message("搜图模型还在准备中") }
        if textModel == nil {
            let config = MLModelConfiguration()
            config.computeUnits = Self.computeUnits
            let tokens = try ChineseTokenizer(folder: Self.folder)
            textModel = try MLModel(contentsOf: Self.folder.appendingPathComponent("TextEncoder.mlmodelc"), configuration: config)
            tokenizer = tokens
        }
    }

    func text(_ query: String) throws -> [Float] {
        try prepareText()
        if let saved = textVector, saved.query == query { return saved.values }
        let tokens = tokenizer!.encode(query)
        let ids = try MLMultiArray(shape: [1, 52], dataType: .int32)
        let mask = try MLMultiArray(shape: [1, 52], dataType: .int32)
        for i in 0..<52 { ids[i] = NSNumber(value: tokens.ids[i]); mask[i] = NSNumber(value: tokens.mask[i]) }
        let input = try MLDictionaryFeatureProvider(dictionary: ["input_ids": ids, "attention_mask": mask])
        let prediction = try textModel!.prediction(from: input)
        guard let array = prediction.featureValue(for: "embedding")?.multiArrayValue else {
            throw DeviceAIError.message("模型没有返回图片搜索向量")
        }
        let values = try normalized(array)
        textVector = (query, values)
        return values
    }

    func warmText() throws {
        if textModel == nil { _ = try text("照片") }
    }

    func unloadImage() { imageModel = nil }
    func unload() { imageModel = nil; textModel = nil; tokenizer = nil; textVector = nil }

    nonisolated static func similarity(_ lhs: [Float], _ rhs: [Float]) -> Float {
        guard lhs.count == embeddingDimension, rhs.count == embeddingDimension else { return 0 }
        var result: Float = 0
        vDSP_dotpr(lhs, 1, rhs, 1, &result, vDSP_Length(embeddingDimension))
        return result
    }
    private func normalized(_ array: MLMultiArray) throws -> [Float] {
        let values = (0..<array.count).map { array[$0].floatValue }
        let norm = sqrt(values.reduce(Float(0)) { $0 + $1 * $1 })
        guard values.count == Self.embeddingDimension, values.allSatisfy(\.isFinite), norm.isFinite, norm > 1e-12 else {
            throw DeviceAIError.message("搜索模型返回了无效特征，请重新转换并校验模型。")
        }
        return values.map { $0 / max(norm, 1e-12) }
    }

    nonisolated static func enumerate(_ folder: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(at: folder,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        return enumerator.compactMap { item in
            guard let url = item as? URL,
                  ["jpg", "jpeg", "png", "heic", "heif", "webp", "tif", "tiff"].contains(url.pathExtension.lowercased()),
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
            return url
        }.sorted { $0.path < $1.path }
    }
}
