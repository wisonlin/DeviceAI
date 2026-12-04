import Foundation
import CoreML
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import StableDiffusion

enum ImageGenerationMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case sticker, general
    var id: String { rawValue }
    var title: String { self == .sticker ? "轻量贴纸" : "通用生图" }
}

struct ImageRecipe: Identifiable, Codable, Sendable {
    var id = UUID()
    var prompt: String
    var negativePrompt: String
    var seed: UInt32
    var steps: Int
    var created = Date()
    var elapsed: Double = 0
    // Missing in older saved recipes, which used SDXL exclusively.
    var mode: ImageGenerationMode? = nil
    var originalPrompt: String? = nil
    var loadSeconds: Double? = nil
    var inferenceSeconds: Double? = nil
    var imageMode: ImageGenerationMode { mode ?? .general }
    var file: String { id.uuidString + ".png" }
}

private final class GenerationCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    var active: Bool { lock.lock(); defer { lock.unlock() }; return !cancelled }
}

actor ImageGenerationEngine {
    static var folder: URL { AppPaths.modelFolder("sdxl-base") }
    static let gallery = AppPaths.support.appendingPathComponent("Creations")
    private var pipeline: StableDiffusionXLPipeline?

    nonisolated static func save(_ image: CGImage, recipe: ImageRecipe) throws {
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: gallery, withIntermediateDirectories: true)
        let url = gallery.appendingPathComponent(recipe.file)
        let metadata = url.deletingPathExtension().appendingPathExtension("json")
        do {
            guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                throw DeviceAIError.message("无法保存图片")
            }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw DeviceAIError.message("图片写入失败") }
            try Task.checkCancellation()
            try JSONEncoder().encode(recipe).write(to: metadata, options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: metadata)
            throw error
        }
    }

    nonisolated static var ready: Bool {
        let files = ["TextEncoder.mlmodelc", "TextEncoder2.mlmodelc",
         "VAEDecoder.mlmodelc", "vocab.json", "merges.txt", "conversion.json"].allSatisfy {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
        let unet = FileManager.default.fileExists(atPath: folder.appendingPathComponent("Unet.mlmodelc").path) ||
            ["UnetChunk1.mlmodelc", "UnetChunk2.mlmodelc"].allSatisfy {
                FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
            }
        return files && unet
    }

    func generate(recipe: ImageRecipe,
                  progress: @escaping @Sendable (Int, Int) -> Void) async throws -> ImageRecipe {
        guard Self.ready else { throw DeviceAIError.message("生图模型还在准备中") }
        let cancellation = GenerationCancellation()
        return try await withTaskCancellationHandler {
            let start = Date()
            if pipeline == nil {
                let config = MLModelConfiguration()
                #if os(iOS) && !targetEnvironment(simulator)
                config.computeUnits = .cpuAndNeuralEngine
                #elseif targetEnvironment(simulator)
                config.computeUnits = .cpuOnly
                #else
                config.computeUnits = ProcessInfo.processInfo.environment["DEVICEAI_USE_NEURAL_ENGINE"] == "1"
                    ? .cpuAndNeuralEngine : .cpuAndGPU
                #endif
                pipeline = try StableDiffusionXLPipeline(resourcesAt: Self.folder,
                                                         configuration: config, reduceMemory: true)
            }
            try Task.checkCancellation()
            var config = PipelineConfiguration(prompt: recipe.prompt)
            config.negativePrompt = recipe.negativePrompt
            config.seed = recipe.seed
            config.stepCount = recipe.steps
            config.guidanceScale = 7
            config.schedulerType = .dpmSolverMultistepScheduler
            config.encoderScaleFactor = 0.13025
            config.decoderScaleFactor = 0.13025
            config.originalSize = 1024
            config.targetSize = 1024
            let images = try pipeline!.generateImages(configuration: config) { state in
                progress(state.step + 1, state.stepCount)
                return cancellation.active
            }
            try Task.checkCancellation()
            guard let image = images.first ?? nil else { throw DeviceAIError.message("没有生成图片，请重试") }
            try FileManager.default.createDirectory(at: Self.gallery, withIntermediateDirectories: true)
            let url = Self.gallery.appendingPathComponent(recipe.file)
            guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                throw DeviceAIError.message("无法保存图片")
            }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw DeviceAIError.message("图片写入失败") }
            var result = recipe
            result.elapsed = Date().timeIntervalSince(start)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(result).write(to: Self.gallery.appendingPathComponent(recipe.id.uuidString + ".json"), options: .atomic)
            return result
        } onCancel: { cancellation.cancel() }
    }

    func unload() { pipeline?.unloadResources(); pipeline = nil }
}
