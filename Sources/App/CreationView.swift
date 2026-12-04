import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class CreationStore: ObservableObject {
    @Published var prompt = ""
    @Published var negative = "blurry, low quality, distorted, watermark"
    @Published var steps = 30
    @Published var seed = ""
    @Published var busy = false
    @Published var status = ""
    @Published var progress: Double = 0
    @Published var creations: [ImageRecipe] = []
    @Published var selected: UUID?
    @Published var error: String?
    @Published var translating = false
    let engine = ImageGenerationEngine()
    let language = LanguageEngine()
    private var task: Task<Void, Never>?
    var current: ImageRecipe? { creations.first { $0.id == selected } }

    init() {
        if let files = try? FileManager.default.contentsOfDirectory(at: ImageGenerationEngine.gallery,
                                                                    includingPropertiesForKeys: nil) {
            creations = files.filter { $0.pathExtension == "json" }.compactMap {
                guard let data = try? Data(contentsOf: $0) else { return nil }
                return try? JSONDecoder().decode(ImageRecipe.self, from: data)
            }.sorted { $0.created > $1.created }
            selected = creations.first?.id
        }
    }

    func generate() {
        guard !busy, !translating else { return }
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let chosenSeed: UInt32
        if seed.trimmingCharacters(in: .whitespaces).isEmpty { chosenSeed = UInt32.random(in: 0...UInt32.max) }
        else if let value = UInt32(seed) { chosenSeed = value }
        else { error = "种子请输入 0 到 4294967295 之间的整数，或留空随机生成。"; return }
        let recipe = ImageRecipe(prompt: text, negativePrompt: negative, seed: chosenSeed, steps: steps)
        busy = true; progress = 0; status = "正在加载模型，首次生成需要更长时间"
        task = Task {
            defer { busy = false }
            do {
                let result = try await engine.generate(recipe: recipe) { [weak self] step, total in
                    Task { @MainActor in
                        self?.progress = Double(step) / Double(total)
                        self?.status = "正在绘制 · \(step) / \(total)"
                    }
                }
                creations.insert(result, at: 0); selected = result.id
                status = "已完成 · \(Int(result.elapsed)) 秒"
            } catch is CancellationError { status = "已取消" }
            catch { self.error = error.localizedDescription; status = "生成未完成" }
            await engine.unload()
        }
    }

    func translate() {
        guard !busy, !translating, !prompt.isEmpty else { return }
        translating = true
        let original = prompt
        task = Task {
            defer { translating = false }
            do {
                let result = try await language.process(text: original,
                    instruction: "把这段图片描述翻译成自然、准确的英文绘画提示词。仅返回英文描述，不要解释，不要添加原文没有的主体。",
                    status: { _ in }, update: { _ in })
                prompt = result
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
            await language.unload()
        }
    }
    func cancel() { task?.cancel(); status = "正在停止…" }
    func export() {
        guard let current else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "DeviceAI-\(current.seed).png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: ImageGenerationEngine.gallery.appendingPathComponent(current.file))
            try data.write(to: url, options: .atomic)
        } catch { self.error = error.localizedDescription }
    }
}

struct CreationView: View {
    @ObservedObject var creation: CreationStore
    var body: some View {
        HSplitView {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("让想法成为画面").font(.system(size: 24, weight: .semibold))
                        Text("1024 × 1024 · 本地生成 · SDXL")
                            .font(.system(size: 11)).foregroundStyle(Theme.muted)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text("描述你想要的画面").font(.system(size: 12, weight: .medium))
                        TextEditor(text: $creation.prompt).font(.system(size: 13))
                            .scrollContentBackground(.hidden).padding(10)
                            .frame(height: 135).background(Theme.panel, in: RoundedRectangle(cornerRadius: 9))
                        HStack {
                            Text("英文描述效果更稳定").font(.system(size: 10)).foregroundStyle(Theme.muted)
                            Spacer()
                            Button(creation.translating ? "正在翻译…" : "中文转英文") { creation.translate() }
                                .buttonStyle(.plain).foregroundStyle(Theme.accent).font(.system(size: 11))
                                .disabled(!LanguageEngine.ready || creation.busy || creation.translating)
                        }
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text("试试这些场景").font(.system(size: 11)).foregroundStyle(Theme.muted)
                        ForEach([
                            ("产品灵感", "Editorial product photography of a ceramic coffee cup on a light oak table, soft morning window light, linen cloth, warm neutral colors, minimal composition, detailed"),
                            ("故事插画", "A small red fox reading a book in a cozy forest library, watercolor illustration, warm glowing lamps, intricate foliage, whimsical storybook art"),
                            ("桌面壁纸", "A serene alpine lake reflecting snow covered mountains at sunrise, cinematic landscape photography, gentle mist, pastel sky, extremely detailed")
                        ], id: \.0) { sample in
                            Button { creation.prompt = sample.1 } label: {
                                HStack { Text(sample.0); Spacer(); Image(systemName: "arrow.up.left") }
                                    .font(.system(size: 12)).padding(12)
                                    .background(Theme.panel, in: RoundedRectangle(cornerRadius: 7))
                            }.buttonStyle(.plain).disabled(creation.busy)
                        }
                    }
                    DisclosureGroup("生成设置") {
                        VStack(alignment: .leading, spacing: 16) {
                            Picker("细节", selection: $creation.steps) {
                                Text("20 步").tag(20); Text("30 步").tag(30); Text("50 步").tag(50)
                            }
                            TextField("随机种子（留空自动）", text: $creation.seed)
                            TextField("不希望出现的内容", text: $creation.negative)
                        }.font(.system(size: 12)).padding(.top, 12)
                    }.font(.system(size: 12))
                    if creation.busy {
                        ProgressView(value: creation.progress).tint(Theme.accent)
                        Text(creation.status).font(.system(size: 11)).foregroundStyle(Theme.muted)
                        Button("取消生成") { creation.cancel() }.buttonStyle(QuietButtonStyle())
                    } else {
                        Button { creation.generate() } label: {
                            Label("生成图片", systemImage: "sparkles").frame(maxWidth: .infinity)
                        }.buttonStyle(PrimaryButtonStyle())
                            .disabled(!ImageGenerationEngine.ready || creation.translating || creation.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if !ImageGenerationEngine.ready {
                            Text("生图模型转换完成后即可使用。").font(.system(size: 11)).foregroundStyle(Theme.muted)
                        }
                    }
                }.padding(28)
            }.frame(minWidth: 310, idealWidth: 350, maxWidth: 400)
            VStack(spacing: 0) {
                if let current = creation.current,
                   let image = NSImage(contentsOf: ImageGenerationEngine.gallery.appendingPathComponent(current.file)) {
                    Image(nsImage: image).resizable().scaledToFit().padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
                    HStack {
                        Text("种子 \(current.seed) · \(current.steps) 步 · \(Int(current.elapsed)) 秒")
                            .font(.system(size: 10, design: .monospaced)).foregroundStyle(Theme.muted)
                        Spacer()
                        Button("复用描述") { creation.prompt = current.prompt; creation.seed = String(current.seed) }
                            .buttonStyle(QuietButtonStyle())
                        Button("保存 PNG") { creation.export() }.buttonStyle(PrimaryButtonStyle())
                    }.font(.system(size: 11)).padding(.horizontal, 24).padding(.bottom, 18)
                } else {
                    VStack(spacing: 16) {
                        Image(systemName: "photo.artframe").font(.system(size: 46, weight: .ultraLight)).foregroundStyle(Theme.accent)
                        Text("你的下一张作品，从一句描述开始。").font(.system(size: 15))
                        Text("生成后会自动保存到本地作品库").font(.system(size: 12)).foregroundStyle(Theme.muted)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if !creation.creations.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: 10) {
                            ForEach(creation.creations) { item in
                                if let image = NSImage(contentsOf: ImageGenerationEngine.gallery.appendingPathComponent(item.file)) {
                                    Button { creation.selected = item.id } label: {
                                        Image(nsImage: image).resizable().scaledToFill().frame(width: 76, height: 76).clipped()
                                            .clipShape(RoundedRectangle(cornerRadius: 6))
                                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(item.id == creation.selected ? Theme.accent : .clear, lineWidth: 2))
                                    }.buttonStyle(.plain).help(item.prompt)
                                }
                            }
                        }.padding(20)
                    }.background(Theme.panel)
                }
            }.frame(minWidth: 400)
        }
        .alert("生成提示", isPresented: Binding(get: { creation.error != nil }, set: { if !$0 { creation.error = nil } })) {
            Button("知道了") { creation.error = nil }
        } message: { Text(creation.error ?? "") }
    }
}
