import SwiftUI
import CryptoKit
import BackgroundAssets

enum MobileModel: String, CaseIterable, Identifiable, Codable {
    case fastSpeech = "sensevoice-small-int8"
    case photos = "chinese-clip-b16-int8"
    case photoQuery = "qwen25-photo-query-int4"
    case translation = "small100"
    case language = "qwen3-4b-instruct"
    case image = "sdxl-base"
    case sticker = "pinhole-m-fp16"
    case voice = "kokoro-82m-zh"
    static let allCases: [MobileModel] = [.fastSpeech, .photos, .photoQuery, .translation, .voice, .sticker, .image]
    var id: String { rawValue }
    var bundled: Bool { self != .image && self != .language }
    var bytes: Int64 {
        switch self {
        case .sticker: return 199634057
        case .fastSpeech: return 239124708
        case .language: return 2445391775
        case .image: return 3704144489
        case .translation, .photos, .photoQuery, .voice:
            guard let data = try? Data(contentsOf: AppPaths.modelFolder(rawValue).appendingPathComponent("conversion.json")),
                  let manifest = try? JSONDecoder().decode(ModelManifest.self, from: data) else { return 0 }
            return manifest.files.values.reduce(0) { $0 + $1.bytes }
        }
    }
    var title: String {
        switch self { case .fastSpeech: "快速字幕"; case .photos: "中文搜图"; case .photoQuery: "找图条件解析"; case .translation: "字幕翻译"; case .language: "文字整理"; case .image: "通用生图"; case .sticker: "轻量贴纸"; case .voice: "文字配音" }
    }
    var model: String {
        switch self {
        case .fastSpeech: "SenseVoiceSmall 多语言版"
        case .photos: "Chinese-CLIP ViT-B/16 · INT8"
        case .photoQuery: PhotoQueryEngine.displayName
        case .translation: "SMaLL-100 专用多语言翻译"
        case .language: "Qwen3-4B Instruct 2507"
        case .image: "Stable Diffusion XL"
        case .sticker: "Pinhole-M · 256×256"
        case .voice: "Kokoro 82M · 中文增强版"
        }
    }
    var icon: String {
        switch self { case .fastSpeech: "bolt.horizontal"; case .photos: "photo"; case .photoQuery: "text.magnifyingglass"; case .translation: "character.bubble"; case .language: "text.alignleft"; case .image, .sticker: "sparkles"; case .voice: "waveform" }
    }
    var ready: Bool {
        switch self {
        case .fastSpeech: SenseVoiceEngine.ready()
        case .photos: ImageSearchEngine.ready
        case .photoQuery: PhotoQueryEngine.ready
        case .translation: TranslationEngine.ready
        case .language: LanguageEngine.ready
        case .image: ImageGenerationEngine.ready
        case .sticker: PinholeEngine.ready
        case .voice: TextToSpeechEngine.ready
        }
    }
    var required: [String] {
        switch self {
        case .fastSpeech: ["Fbank.mlmodelc/coremldata.bin", "Recognizer.mlmodelc/coremldata.bin", "frontend.json", "vocabulary.json"]
        case .photos: ["ImageEncoder.mlmodelc/coremldata.bin", "TextEncoder.mlmodelc/coremldata.bin", "vocab.txt"]
        case .photoQuery: ["Decoder.mlmodelc/coremldata.bin", "tokenizer.json", "tokenizer_config.json", "prompt.txt"]
        case .translation: ["Vocabulary.mlmodelc/coremldata.bin", "Encoder.mlmodelc/coremldata.bin", "Decoder.mlmodelc/coremldata.bin", "tokenizer.json", "runtime.json"]
        case .language: ["meta.yaml", "tokenizer.json", "tokenizer_config.json"]
        case .sticker: ["TextEncoder.mlmodelc/coremldata.bin", "Generator.mlmodelc/coremldata.bin", "Decoder.mlmodelc/coremldata.bin", "vocab.json", "merges.txt", "frontend.json"]
        case .voice: ["Frontend.mlmodelc/coremldata.bin", "Decoder.mlmodelc/coremldata.bin", "vocab.json", "zf_001.bin", "zm_010.bin", "af_maple.bin"]
        case .image: ["TextEncoder.mlmodelc/coremldata.bin", "TextEncoder2.mlmodelc/coremldata.bin", "VAEDecoder.mlmodelc/coremldata.bin", "vocab.json", "merges.txt"]
        }
    }
}

struct ModelAsset: Codable { let bytes: Int64; let sha256: String }
struct ModelManifest: Codable {
    let originalRepository: String
    let originalRevision: String
    let convertedLocally: Bool
    let precision: String
    let files: [String: ModelAsset]
}
struct CatalogEntry: Codable, Identifiable {
    let id: String
    let bytes: Int64
    let manifestSHA256: String
}
struct ModelCatalog: Codable { let models: [CatalogEntry] }

@MainActor
final class MobileModelLibrary: ObservableObject {
    @Published var installing: MobileModel?
    @Published var progress: Double = 0
    @Published var status = ""
    @Published var error: String?
    @Published var revision = 0
    @Published var checking = false
    private var job: Task<Void, Never>?

    init() {
        // A terminated download can leave its private staging folder behind.
        // Completed model folders never start with a dot.
        let stale = (try? FileManager.default.contentsOfDirectory(at: AppPaths.models, includingPropertiesForKeys: nil)) ?? []
        for url in stale where MobileModel.allCases.contains(where: { url.lastPathComponent.hasPrefix(".\($0.rawValue)-") }) {
            try? FileManager.default.removeItem(at: url)
        }
    }
    private var downloadProgress: Progress?
    func install(_ model: MobileModel) {
        guard installing == nil, job == nil, !model.bundled else { return }
        #if targetEnvironment(simulator)
        error = "模拟器不支持苹果托管下载，请在 TestFlight 中下载模型"
        return
        #else
        guard #available(iOS 26, *) else { error = "苹果托管模型下载需要 iOS 26 或更新系统"; return }
        installing = model; progress = 0; status = "正在连接苹果模型下载服务"
        job = Task {
            let observer = Task {
                for await update in AssetPackManager.shared.statusUpdates(forAssetPackWithID: model.rawValue) {
                    if Task.isCancelled { return }
                    switch update {
                    case .downloading(_, let value):
                        downloadProgress = value
                        progress = value.fractionCompleted
                        status = "下载 \(model.title) · \(ByteCountFormatter.string(fromByteCount: value.completedUnitCount, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: value.totalUnitCount, countStyle: .file))"
                    case .paused: status = "下载已暂停，等待网络恢复"
                    case .finished: progress = 1
                    default: break
                    }
                }
            }
            defer { observer.cancel(); installing = nil; downloadProgress = nil; job = nil; revision += 1 }
            do {
                try Self.requireSpace(bytes: model.bytes)
                let pack = try await AssetPackManager.shared.assetPack(withID: model.rawValue)
                try await AssetPackManager.shared.ensureLocalAvailability(of: pack)
                try Task.checkCancellation()
                guard let folder = AppPaths.appleHostedModelFolder(model.rawValue) else {
                    throw DeviceAIError.message("模型资源尚未就绪，请稍后重试")
                }
                let manifest = try JSONDecoder().decode(ModelManifest.self, from: Data(contentsOf: folder.appendingPathComponent("conversion.json")))
                try Self.validate(manifest, for: model)
                status = "正在校验模型"
                try await Task.detached(priority: .utility) {
                    for (path, asset) in manifest.files {
                        try Task.checkCancellation()
                        try Self.validatePath(path)
                        try Self.check(folder.appendingPathComponent(path), asset: asset)
                    }
                }.value
                progress = 1; status = "已安装，之后可离线使用"
            } catch {
                if Task.isCancelled { status = "下载已停止，下次可继续" }
                else { self.error = "苹果模型下载未完成：" + error.localizedDescription }
            }
        }
        #endif
    }
    func importFolder(_ url: URL) {
        guard installing == nil else { return }
        let accessed = url.startAccessingSecurityScopedResource()
        do {
            let data = try Data(contentsOf: url.appendingPathComponent("conversion.json"))
            let manifest = try JSONDecoder().decode(ModelManifest.self, from: data)
            guard let model = MobileModel.allCases.first(where: { $0.rawValue == url.lastPathComponent }) else {
                throw DeviceAIError.message("请选择转换输出的模型文件夹，保留原文件夹名称。")
            }
            try Self.validate(manifest, for: model)
            installing = model; progress = 0; status = "正在检查并复制模型"
            job = Task {
                let stage = AppPaths.models.appendingPathComponent(".\(model.rawValue)-\(UUID().uuidString)")
                defer {
                    if accessed { url.stopAccessingSecurityScopedResource() }
                    try? FileManager.default.removeItem(at: stage)
                    installing = nil; job = nil; revision += 1
                }
                do {
                    let total = manifest.files.values.reduce(Int64(0)) { $0 + $1.bytes }
                    try Self.requireSpace(bytes: total)
                    var complete: Int64 = 0
                    for (path, asset) in manifest.files.sorted(by: { $0.key < $1.key }) {
                        try Task.checkCancellation()
                        try Self.validatePath(path)
                        let source = url.appendingPathComponent(path)
                        let target = stage.appendingPathComponent(path)
                        try await Task.detached(priority: .utility) {
                            try Self.check(source, asset: asset)
                            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                            try FileManager.default.copyItem(at: source, to: target)
                        }.value
                        complete += asset.bytes; progress = Double(complete) / Double(max(1, total))
                    }
                    try Task.checkCancellation()
                    try data.write(to: stage.appendingPathComponent("conversion.json"))
                    try Self.complete(stage, model: model)
                    status = "已安装 \(model.title)"
                } catch is CancellationError { status = "已取消导入" }
                catch { self.error = error.localizedDescription }
            }
        } catch {
            if accessed { url.stopAccessingSecurityScopedResource() }
            self.error = error.localizedDescription
        }
    }
    func cancel() { downloadProgress?.cancel(); job?.cancel() }
    func remove(_ model: MobileModel) {
        guard installing == nil, job == nil, !model.bundled else { return }
        installing = model
        job = Task {
            defer { installing = nil; job = nil; revision += 1 }
            do {
                let url = AppPaths.models.appendingPathComponent(model.rawValue)
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
                if #available(iOS 26, *), AppPaths.appleHostedModelFolder(model.rawValue) != nil {
                    try await AssetPackManager.shared.remove(assetPackWithID: model.rawValue)
                }
            } catch { self.error = error.localizedDescription }
        }
    }
    nonisolated private static func validate(_ manifest: ModelManifest, for model: MobileModel) throws {
        guard manifest.convertedLocally, manifest.originalRevision.count == 40,
              !manifest.files.isEmpty, manifest.files.values.allSatisfy({ $0.bytes >= 0 && $0.sha256.count == 64 }),
              model.required.allSatisfy({ manifest.files[$0] != nil }) else {
            throw DeviceAIError.message("模型清单不完整，不能安装。请使用本工程转换并校验过的模型。")
        }
        if model == .language {
            guard manifest.files.keys.filter({ $0.hasSuffix(".mlmodelc/coremldata.bin") }).count >= 6 else {
                throw DeviceAIError.message("文字模型缺少推理组件，不能安装。")
            }
        }
        if model == .image {
            let unet = manifest.files["Unet.mlmodelc/coremldata.bin"] != nil ||
                (manifest.files["UnetChunk1.mlmodelc/coremldata.bin"] != nil && manifest.files["UnetChunk2.mlmodelc/coremldata.bin"] != nil)
            guard unet else { throw DeviceAIError.message("生图模型缺少扩散组件，不能安装。") }
        }
    }
    nonisolated private static func validatePath(_ path: String) throws {
        guard !path.hasPrefix("/"), !path.contains("\\"), !path.contains(":"),
              !path.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0 == ".." || $0 == "." || $0.isEmpty }) else {
            throw DeviceAIError.message("模型文件路径无效")
        }
    }
    nonisolated private static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    nonisolated private static func check(_ file: URL, asset: ModelAsset) throws {
        let values = try file.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true, Int64(values.fileSize ?? -1) == asset.bytes else { throw DeviceAIError.message("模型文件大小不匹配：\(file.lastPathComponent)") }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty { hash.update(data: chunk) }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == asset.sha256 else {
            throw DeviceAIError.message("模型校验失败：\(file.lastPathComponent)")
        }
    }
    nonisolated private static func requireSpace(bytes: Int64) throws {
        let values = try AppPaths.support.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let available = values.volumeAvailableCapacityForImportantUsage, available < bytes + 512 * 1024 * 1024 {
            throw DeviceAIError.message("存储空间不足。请至少留出 \(ByteCountFormatter.string(fromByteCount: bytes + 512 * 1024 * 1024, countStyle: .file))。")
        }
    }
    nonisolated private static func complete(_ stage: URL, model: MobileModel) throws {
        let destination = AppPaths.models.appendingPathComponent(model.rawValue)
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw DeviceAIError.message("这个模型已经安装。需要更新时，请先移除旧模型。") }
        try FileManager.default.moveItem(at: stage, to: destination)
        var url = destination
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}

struct PhoneModels: View {
    @EnvironmentObject private var models: MobileModelLibrary
    @EnvironmentObject private var store: MobileStore
    @Environment(\.dismiss) private var dismiss
    @State private var showFolder = false
    @State private var removing: MobileModel?
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label("模型准备一次，之后离线使用", systemImage: "iphone")
                        .font(.headline).padding(.vertical, 4)
                    Text("字幕、翻译、搜图、配音和轻量贴纸模型随 App 安装。通用生图模型可从苹果下载一次。")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                ForEach(MobileModel.allCases) { model in
                    Section {
                        HStack(spacing: 14) {
                            Image(systemName: model.icon).font(.title2).foregroundStyle(PhoneStyle.accent).frame(width: 36)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(model.title).font(.headline)
                                Text(model.model).font(.caption).foregroundStyle(.secondary)
                                if model.bytes > 0 { Text(ByteCountFormatter.string(fromByteCount: model.bytes, countStyle: .file)).font(.caption2).foregroundStyle(.secondary) }
                            }
                            Spacer()
                            if model.ready { Image(systemName: "checkmark.circle.fill").foregroundStyle(PhoneStyle.accent) }
                        }.padding(.vertical, 6)
                        if models.installing == model {
                            ProgressView(value: models.progress)
                            Text("\(Int(models.progress * 100))%").font(.caption.monospacedDigit())
                            Text(models.status).font(.caption).foregroundStyle(.secondary)
                            Button("取消安装", role: .cancel) { models.cancel() }
                        } else if model.ready {
                            Text(model.bundled ? "已内置 · 无需下载 · 离线使用" : "已就绪 · 本机运行")
                                .font(.subheadline).foregroundStyle(PhoneStyle.accent)
                            if !model.bundled {
                                Button("移除模型", role: .destructive) { removing = model }.font(.caption).disabled(store.busy != nil || models.installing != nil)
                            }
                        } else if !model.bundled {
                            Button("从苹果下载 · \(ByteCountFormatter.string(fromByteCount: model.bytes, countStyle: .file))") { models.install(model) }
                                .disabled(models.installing != nil || store.busy != nil)
                        } else {
                            Text("内置模型缺失，请重新安装 App").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    DisclosureGroup("导入已转换模型") {
                        Button("从文件导入模型文件夹") { showFolder = true }.disabled(models.installing != nil || store.busy != nil)
                    }
                    Text("模型下载由苹果托管，无需电脑或填写地址。普通 App 更新保留已下载模型；完整删除 App 会同时删除本机模型和项目。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("设备") {
                    LabeledContent("系统", value: "iOS \(UIDevice.current.systemVersion)")
                    #if targetEnvironment(simulator)
                    LabeledContent("运行环境", value: "iPhone 模拟器")
                    Text("当前使用 Mac 的内存和计算资源。模型实际速度、内存占用与发热需要在 iPhone 上测量。")
                        .font(.caption).foregroundStyle(.secondary)
                    #else
                    LabeledContent("内存", value: ByteCountFormatter.string(fromByteCount: Int64(ProcessInfo.processInfo.physicalMemory), countStyle: .memory))
                    Text("字幕、翻译、搜图与轻量贴纸可申请后台继续处理。任务结束后，闲置贴纸模型会在进入后台或内存紧张时释放。通用生图需要前台。")
                        .font(.caption).foregroundStyle(.secondary)
                    #endif
                }
                Section("模型许可") {
                    NavigationLink("轻量贴纸 · 来源与使用许可") {
                        ScrollView {
                            Text(Self.stickerLicense).font(.caption).textSelection(.enabled).padding(20)
                        }.navigationTitle("模型许可")
                    }
                }
            }.navigationTitle("本地模型").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
                .alert("模型操作未完成", isPresented: Binding(get: { models.error != nil }, set: { if !$0 { models.error = nil } })) {
                    Button("知道了", role: .cancel) { models.error = nil }
                } message: { Text(models.error ?? "") }
                .confirmationDialog("移除后需要重新下载才能使用。", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
                    if let model = removing { Button("移除\(model.title)模型", role: .destructive) { models.remove(model); removing = nil } }
                }
                .fileImporter(isPresented: $showFolder, allowedContentTypes: [.folder]) { result in
                    switch result { case .success(let url): models.importFolder(url); case .failure(let error): models.error = error.localizedDescription }
                }
        }
    }
    private static var stickerLicense: String {
        let names = ["Pinhole-M-Model", "Pinhole-OpenRAIL", "CLIP-Model", "TAESD-Model"]
        return "Pinhole-M by Nuhman PK, CLIP by OpenAI, TAESD by Ollin Boer Bohan.\n本 App 包含从原始权重自行转换的 Core ML 模型。\n\n" + names.map { name in
            guard let url = Bundle.main.url(forResource: name, withExtension: "txt"), let text = try? String(contentsOf: url, encoding: .utf8) else { return name }
            return text
        }.joined(separator: "\n\n")
    }
}
