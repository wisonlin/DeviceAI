import SwiftUI
import UniformTypeIdentifiers
import ImageIO

@MainActor
final class PhotoStore: ObservableObject {
    @Published var records: [PhotoRecord] = []
    @Published var ranked: [(PhotoRecord, Float)] = []
    @Published var query = ""
    @Published var status = ""
    @Published var running = false
    @Published var ready = ImageSearchEngine.ready
    @Published var error: String?
    @Published var searching = false
    @Published var hasResults = false
    let engine = ImageSearchEngine()
    private var task: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private let indexURL = AppPaths.support.appendingPathComponent("photo-index.json")
    init() {
        if let data = try? Data(contentsOf: indexURL), let saved = try? JSONDecoder().decode([PhotoRecord].self, from: data) { records = saved.filter { $0.embeddingModel == ImageSearchEngine.indexVersion && $0.embedding.count == ImageSearchEngine.embeddingDimension } }
    }
    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.message = "只索引你选择的文件夹。图片保留在原位置。"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        running = true
        task = Task {
            defer { running = false; task = nil }
            let urls = await Task.detached { ImageSearchEngine.enumerate(folder) }.value
            var failed = 0
            for (index, url) in urls.enumerated() {
                if Task.isCancelled { break }
                status = "正在索引 \(index + 1) / \(urls.count) · \(url.lastPathComponent)"
                do {
                    let modified = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast
                    if records.contains(where: { $0.path == url.path && $0.modified == modified }) { continue }
                    let embedding = try await engine.image(url)
                    let item = PhotoRecord(path: url.path, modified: modified, embedding: embedding, embeddingModel: ImageSearchEngine.indexVersion)
                    if let i = records.firstIndex(where: { $0.path == url.path }) { records[i] = item } else { records.append(item) }
                    if index % 20 == 0 { save() }
                } catch is CancellationError { break }
                catch { failed += 1 }
            }
            save()
            await engine.unloadImage()
            status = Task.isCancelled ? "已停止，已完成的索引已保存" : "索引完成 · \(records.count) 张图片\(failed > 0 ? "，\(failed) 张未能读取" : "")"
            if !query.isEmpty { search() }
        }
    }
    func cancel() { task?.cancel() }
    func search() {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        searchTask?.cancel()
        guard !text.isEmpty else { ranked = []; hasResults = false; searching = false; return }
        searching = true
        searchTask = Task {
            do {
                let vector = try await engine.text(text)
                try Task.checkCancellation()
                ranked = rank(vector)
                hasResults = true
                searching = false
            } catch is CancellationError {} catch { searching = false; self.error = error.localizedDescription }
        }
    }
    func similar(_ record: PhotoRecord) {
        searchTask?.cancel()
        query = ""
        searching = false
        ranked = rank(record.embedding).filter { $0.0.id != record.id }
        hasResults = true
        status = "与「\(URL(fileURLWithPath: record.path).lastPathComponent)」相似的图片"
    }
    func resetSearch() { searchTask?.cancel(); searching = false; query = ""; ranked = []; hasResults = false }
    private func rank(_ vector: [Float]) -> [(PhotoRecord, Float)] {
        records.filter { $0.embedding.count == vector.count && FileManager.default.fileExists(atPath: $0.path) }
            .map { ($0, zip($0.embedding, vector).reduce(Float(0)) { $0 + $1.0 * $1.1 }) }
            .sorted { $0.1 > $1.1 }
    }
    private func save() {
        do { try JSONEncoder().encode(records).write(to: indexURL, options: .atomic) }
        catch { self.error = "图片索引保存失败：\(error.localizedDescription)" }
    }
}

struct PhotosView: View {
    @ObservedObject var photos: PhotoStore
    private let columns = [GridItem(.adaptive(minimum: 170, maximum: 260), spacing: 16)]
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 9) {
                    Text("用一句话，找到那张图。").font(.system(size: 28, weight: .semibold))
                    Text("例如「海边的日落」「桌上的咖啡」「正在奔跑的小狗」")
                        .font(.system(size: 12)).foregroundStyle(Theme.muted)
                }
                Spacer()
                Button { photos.chooseFolder() } label: { Label("添加图片文件夹", systemImage: "folder.badge.plus") }
                    .buttonStyle(PrimaryButtonStyle()).disabled(!photos.ready || photos.running)
            }
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.accent)
                TextField("描述你想找的图片，按回车搜索", text: $photos.query).textFieldStyle(.plain)
                    .onSubmit { photos.search() }.disabled(photos.records.isEmpty)
                if photos.searching { ProgressView().controlSize(.small) }
                if photos.hasResults {
                    Button("全部图片") { photos.resetSearch() }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Theme.muted)
                }
                Button("搜索") { photos.search() }.buttonStyle(QuietButtonStyle()).disabled(photos.records.isEmpty || photos.searching)
            }.padding(12).background(Theme.panel, in: RoundedRectangle(cornerRadius: 10))
            if !photos.ready {
                Label("中文搜图模型正在准备。准备好后可以添加文件夹建立索引。", systemImage: "cpu")
                    .font(.system(size: 12)).foregroundStyle(.orange)
            }
            if photos.running {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(photos.status).font(.system(size: 11)).lineLimit(1)
                    Spacer()
                    Button("停止") { photos.cancel() }.buttonStyle(QuietButtonStyle()).font(.system(size: 11))
                }
            } else if !photos.status.isEmpty {
                Text(photos.status).font(.system(size: 11)).foregroundStyle(Theme.muted)
            }
            if photos.records.isEmpty {
                VStack(spacing: 16) {
                    Image(systemName: "photo.stack").font(.system(size: 46, weight: .ultraLight)).foregroundStyle(Theme.accent.opacity(0.6))
                    Text("把你的图库带进来").font(.system(size: 18, weight: .medium))
                    Text("选择一个文件夹，建立一次索引。\n之后就能用中文搜索，也能找到相似图片。")
                        .font(.system(size: 12)).multilineTextAlignment(.center).lineSpacing(6).foregroundStyle(Theme.muted)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
                        ForEach(photos.hasResults ? photos.ranked.map(\.0) : photos.records) { photo in
                            VStack(alignment: .leading, spacing: 9) {
                                PhotoThumbnail(path: photo.path).frame(height: 150).frame(maxWidth: .infinity)
                                    .background(Theme.panel).clipShape(RoundedRectangle(cornerRadius: 10))
                                    .onTapGesture(count: 2) { NSWorkspace.shared.open(URL(fileURLWithPath: photo.path)) }
                                Text(URL(fileURLWithPath: photo.path).lastPathComponent).font(.system(size: 11)).lineLimit(1)
                                HStack {
                                    Button("找相似") { photos.similar(photo) }
                                    Spacer()
                                    Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: photo.path)]) } label: {
                                        Image(systemName: "folder")
                                    }.help("在 Finder 中显示")
                                }.buttonStyle(.plain).font(.system(size: 10)).foregroundStyle(Theme.accent)
                            }
                            .contextMenu {
                                Button("打开图片") { NSWorkspace.shared.open(URL(fileURLWithPath: photo.path)) }
                                Button("找相似图片") { photos.similar(photo) }
                                Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: photo.path)]) }
                            }
                        }
                    }.padding(.top, 5)
                }
            }
            HStack {
                Image(systemName: "lock")
                Text("\(photos.records.count) 张本地图片 · Chinese-CLIP ViT-H/14")
                Spacer()
                Text("双击打开原图")
            }.font(.system(size: 10)).foregroundStyle(Theme.muted)
        }.padding(32)
            .task {
                while !Task.isCancelled {
                    photos.ready = ImageSearchEngine.ready
                    try? await Task.sleep(for: .seconds(4))
                }
            }
            .alert("图片搜索", isPresented: Binding(get: { photos.error != nil }, set: { if !$0 { photos.error = nil } })) {
                Button("知道了") { photos.error = nil }
            } message: { Text(photos.error ?? "") }
    }
}

struct PhotoThumbnail: View {
    let path: String
    @State private var image: CGImage?
    var body: some View {
        Group {
            if let image { Image(decorative: image, scale: 1).resizable().scaledToFit() }
            else { Image(systemName: "photo").foregroundStyle(Theme.muted) }
        }.task(id: path) {
            let path = path
            image = await Task.detached(priority: .utility) {
                guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil as CGImage? }
                return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 512,
                    kCGImageSourceCreateThumbnailWithTransform: true
                ] as CFDictionary)
            }.value
        }
    }
}
