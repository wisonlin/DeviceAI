import SwiftUI
import PhotosUI
import Photos
import ImageIO

struct LocalImage: View {
    let url: URL
    var fit = false
    var pixels = 600
    @State private var image: UIImage?
    var body: some View {
        ZStack {
            Color.gray.opacity(0.08)
            if let image {
                if fit { Image(uiImage: image).resizable().scaledToFit() }
                else { Image(uiImage: image).resizable().scaledToFill() }
            } else { ProgressView() }
        }.clipped().task(id: url) {
            let imageURL = url
            let size = pixels
            let cgImage = await Task.detached(priority: .utility) {
                guard let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil) else { return nil as CGImage? }
                return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: size
                ] as CFDictionary)
            }.value
            if let cgImage { image = UIImage(cgImage: cgImage) }
        }
    }
}

struct PhonePhotos: View {
    @EnvironmentObject private var store: MobileStore
    @State private var selection: [PhotosPickerItem] = []
    @State private var detail: LocalPhoto?
    @State private var albumDetail: AlbumPhoto?
    @State private var showFilters = false
    @FocusState private var isTyping: Bool
    private var missing: Int { store.photos.filter { !$0.hasCurrentEmbedding }.count }
    private var library: Bool { store.photoSource == .library }
    private var resultCount: Int { library ? store.albumPhotoResults.count : store.sortedPhotos.count }
    private var canSearch: Bool {
        store.busy == nil && !store.importing && (library || !store.photos.isEmpty)
            && !store.photoQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Picker("搜索范围", selection: Binding(get: { store.photoSource }, set: store.setPhotoSource)) {
                        ForEach(PhotoSearchSource.allCases) { source in Text(source.title).tag(source) }
                    }.pickerStyle(.segmented).disabled(store.busy != nil || store.importing)
                        .accessibilityIdentifier("photoSearchSource")
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("5月3日在杭州拍的小狗", text: $store.photoQuery)
                            .focused($isTyping).submitLabel(.search).disabled(store.busy != nil)
                            .accessibilityIdentifier("photoQueryInput")
                            .onSubmit(submitSearch)
                        Button(action: submitSearch) { Image(systemName: "arrow.right.circle.fill").font(.title2) }
                            .disabled(!canSearch).accessibilityLabel("搜索照片").accessibilityIdentifier("submitPhotoQuery")
                    }.padding(14).background(.white, in: RoundedRectangle(cornerRadius: 16))
                    photoActions
                    if let plan = store.photoPlan { filterSummary(plan) }
                    if let message = store.photoSearchMessage {
                        Text(message).font(.footnote).foregroundStyle(.secondary)
                    }
                    if library { albumIndexStatus }
                    if store.importing { HStack { ProgressView(); Text("正在保存选中的照片").font(.subheadline) } }
                    if !library, !store.hasPhotoResults, missing > 0 {
                        Button { store.indexPhotos() } label: {
                            HStack {
                                Image(systemName: "sparkles")
                                Text("理解 \(missing) 张新照片").font(.subheadline.weight(.medium))
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption)
                            }.padding(16).background(PhoneStyle.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
                        }.disabled(store.busy != nil)
                    }
                    TaskProgressCard()
                    if store.hasPhotoResults && resultCount == 0, (store.albumSearchProgress?.pending ?? 0) == 0 {
                        EmptyScene(icon: "magnifyingglass", title: "没有符合条件的照片",
                                   detail: "可以修改日期、地点或画面描述，再搜一次。")
                            .accessibilityIdentifier("photoSearchEmpty")
                    } else if library && !store.hasPhotoResults && store.busy == nil {
                        EmptyScene(icon: "photo.on.rectangle.angled", title: "搜索系统相册",
                                   detail: "输入线索后，只搜索允许访问的照片。")
                    } else if !library && store.photos.isEmpty {
                        EmptyScene(icon: "photo.on.rectangle.angled", title: "先添加照片",
                                   detail: "也可以切换到「系统相册」直接搜索。")
                    } else if !library || store.hasPhotoResults {
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                            if library {
                                ForEach(store.albumPhotoResults) { match in
                                    photoTile(date: match.photo.capture.capturedAt, action: { albumDetail = match.photo }) {
                                        AlbumPhotoPreview(id: match.photo.id)
                                    }
                                }
                            } else {
                                ForEach(store.sortedPhotos) { photo in
                                    photoTile(date: photo.capture?.capturedAt, action: { detail = photo }) {
                                        LocalImage(url: photo.url)
                                    }
                                }
                            }
                        }
                    }
                    Text("查询和照片在本机处理。").font(.caption).foregroundStyle(.secondary)
                }.padding(20)
            }.background(PhoneStyle.canvas).navigationTitle("找照片")
                .toolbar { ModelToolbar() }
        }
        .onChange(of: store.photoPlan == nil) { _, cleared in
            if cleared { albumDetail = nil }
        }
        .onChange(of: selection) { _, items in
            guard !items.isEmpty else { return }
            Task { await store.addPhotos(items); selection = [] }
        }
        .sheet(isPresented: $showFilters) {
            if let plan = store.photoPlan {
                PhotoFilterEditor(fields: plan.fields) { edited in store.searchPhotos(using: edited) }
            }
        }
        .sheet(item: $albumDetail) { photo in
            NavigationStack {
                VStack(spacing: 16) {
                    AlbumPhotoPreview(id: photo.id, fit: true, pixels: 1600)
                    if let date = photo.capture.capturedAt {
                        Text(date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                    }
                }.padding(16).navigationTitle("照片").navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { albumDetail = nil } } }
            }
        }
        .sheet(item: $detail) { photo in
            NavigationStack {
                VStack(spacing: 24) {
                    LocalImage(url: photo.url, fit: true, pixels: 1600).frame(maxHeight: .infinity)
                    if let date = photo.capture?.capturedAt {
                        Text(date.formatted(date: .abbreviated, time: .shortened)).font(.subheadline).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 20) {
                        Button("找相似", systemImage: "square.on.square") { detail = nil; store.searchPhotos(similarTo: photo) }
                            .buttonStyle(.borderedProminent).disabled(store.busy != nil)
                        ShareLink(item: photo.url) { Label("分享", systemImage: "square.and.arrow.up") }.buttonStyle(.bordered)
                    }.padding(.bottom, 24)
                }.padding(16).navigationTitle("照片").navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("完成") { detail = nil } }
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("移除", role: .destructive) { store.removePhoto(photo); detail = nil }.disabled(store.busy != nil)
                        }
                    }
            }
        }
    }

    @ViewBuilder private var albumIndexStatus: some View {
        if let search = store.albumSearchProgress, search.pending > 0 {
            HStack {
                Text("已检查 \(search.attempted) / \(search.total) 张候选；\(store.busy == "搜图" || store.albumRefining ? "其余照片正在加入" : "其余照片尚未检查")。")
                    .foregroundStyle(.secondary).accessibilityIdentifier("photoIndexCoverage")
                Spacer(minLength: 0)
                if store.albumRefining && store.busy == nil { Button("暂停补索引") { store.cancel() } }
            }.font(.caption)
        } else if let search = store.albumSearchProgress, search.indexed > PhotoAlbumSearch.visibleResultLimit {
            Text("显示前 \(PhotoAlbumSearch.visibleResultLimit) 张，共 \(search.indexed) 张候选。")
                .font(.caption).foregroundStyle(.secondary)
        } else if !store.hasPhotoResults, store.busy == nil {
            if let issue = store.albumIndexIssue {
                HStack {
                    Text(issue)
                    Spacer(minLength: 0)
                    Button("重新准备") { store.toggleAlbumPreparation() }
                }.font(.caption).foregroundStyle(.secondary)
            } else if let index = store.albumIndexProgress {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("已准备 \(index.indexed) / \(index.total) 张照片\(index.unavailable > 0 ? "，\(index.unavailable) 张未能读取" : "")")
                            .accessibilityIdentifier("albumIndexProgress")
                        Spacer(minLength: 0)
                        if store.albumPreparationPaused {
                            Button("继续准备") { store.toggleAlbumPreparation() }
                        } else if store.albumPreparing && index.pending > 0 {
                            Button("暂停准备") { store.toggleAlbumPreparation() }
                        }
                    }
                    if store.albumPreparing && !store.albumPreparationPaused && index.total > 0 {
                        ProgressView(value: Double(index.attempted), total: Double(index.total))
                    }
                }.font(.caption).foregroundStyle(.secondary)
            } else if store.albumPreparationPaused {
                Button("继续准备相册索引") { store.toggleAlbumPreparation() }.font(.caption)
            } else if store.albumPreparing {
                HStack {
                    ProgressView()
                    Text("正在准备相册索引")
                    Spacer()
                    Button("暂停准备") { store.toggleAlbumPreparation() }
                }
                    .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("albumIndexProgress")
            }
        }
    }

    private func submitSearch() {
        guard canSearch else { return }
        isTyping = false
        store.searchPhotos()
    }

    private var photoActions: some View {
        HStack {
            if !library {
                PhotosPicker(selection: $selection, maxSelectionCount: 100, matching: .images, preferredItemEncoding: .current) {
                    Label("添加照片", systemImage: "plus")
                }.buttonStyle(.borderedProminent).disabled(store.importing || store.busy != nil)
            } else if store.albumHasLimitedAccess {
                Text("仅搜索获准访问的照片").font(.caption).foregroundStyle(.secondary)
                Button("管理照片权限") { PhotoAlbumSearch.manageAccess() }.font(.caption)
                    .disabled(store.busy != nil)
            }
            Spacer()
            if store.hasPhotoResults {
                Text("\(resultCount) 张").font(.subheadline.weight(.semibold)).accessibilityIdentifier("photoResultCount")
                Button("清除搜索") { store.resetPhotoResults(); store.photoQuery = "" }.font(.subheadline)
                    .disabled(store.busy != nil)
            } else if !library {
                Text("\(store.photos.count) 张").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func filterSummary(_ plan: PhotoSearchPlan) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("搜索条件").font(.subheadline.weight(.semibold))
                Spacer()
                Button("修改") { isTyping = false; showFilters = true }
                    .font(.subheadline).disabled(store.busy != nil)
                    .accessibilityIdentifier("editPhotoFilters")
            }
            if !plan.fields.date.isEmpty {
                Label(plan.window?.label ?? "日期无法识别：\(plan.fields.date)", systemImage: "calendar")
                    .accessibilityIdentifier("photoParsedDate")
            }
            if !plan.fields.place.isEmpty {
                Label(plan.place?.label ?? "\(plan.fields.place)（匹配照片中的地点名称）", systemImage: "mappin")
                    .accessibilityIdentifier("photoParsedPlace")
                if plan.place == nil, library {
                    Text("离线地点库未收录这个地名，可修改为附近城市。").font(.caption)
                }
            }
            if !plan.fields.visual.isEmpty {
                Label(plan.fields.visual, systemImage: "photo")
                    .accessibilityIdentifier("photoParsedVisual")
            }
        }.font(.footnote).foregroundStyle(PhoneStyle.ink)
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(.white, in: RoundedRectangle(cornerRadius: 16))
    }

    private func photoTile<Content: View>(date: Date?, action: @escaping () -> Void,
                                         @ViewBuilder content: @escaping () -> Content) -> some View {
        Button(action: action) {
            GeometryReader { geometry in
                content().frame(width: geometry.size.width, height: geometry.size.height)
            }.aspectRatio(1, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 16))
        }.buttonStyle(.plain)
            .accessibilityLabel(date.map { "查看照片，\($0.formatted(date: .abbreviated, time: .omitted))" } ?? "查看照片")
            .accessibilityIdentifier("photoResultTile")
    }
}

private struct PhotoFilterEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var fields: PhotoQueryFields
    var onApply: (PhotoQueryFields) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("拍摄日期") {
                    TextField("例如 2025年5月3日、去年5月", text: $fields.date)
                        .accessibilityIdentifier("photoDateEdit")
                    Text("省略年份时按今年筛选。").font(.caption).foregroundStyle(.secondary)
                }
                Section("拍摄地点") { TextField("城市或照片里的地点名称", text: $fields.place) }
                Section("画面") { TextField("例如 海边跑步的小狗", text: $fields.visual) }
            }
            .navigationTitle("修改搜索条件").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("搜索") { dismiss(); onApply(fields) }.accessibilityIdentifier("applyPhotoFilters")
                }
            }
        }
    }
}

private struct AlbumPhotoPreview: View {
    let id: String
    var fit = false
    var pixels = 480
    @State private var image: UIImage?
    @State private var loaded = false

    var body: some View {
        ZStack {
            Color.gray.opacity(0.08)
            if let image {
                if fit { Image(uiImage: image).resizable().scaledToFit() }
                else { Image(uiImage: image).resizable().scaledToFill() }
            } else if loaded {
                Label("照片未在本机", systemImage: "icloud").font(.caption).foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }.clipped().task(id: id) {
            image = await PhotoAlbumSearch.localImage(id, pixels: pixels)
            loaded = true
        }
    }
}

struct PhoneWriting: View {
    @EnvironmentObject private var store: MobileStore
    @State private var action = "要点"
    @FocusState private var focused: Bool
    private let instructions = [
        "要点": "提炼这份材料的主要观点，按主题整理，每条保留关键细节和数字。如材料有时间戳，请保留对应时间。",
        "待办": "从材料提取明确的待办事项，逐项列出任务、负责人和时间。没有提到的字段写未提及，不要编造。",
        "润色": "将材料整理成通顺自然的中文，保留原意和事实，修正口语重复和明显错字。",
        "翻译": "将材料准确翻译成中文；如果原文是中文，则翻译成英文。保留专有名词、数字和时间戳。"
    ]
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("从一段话，到一份笔记。").font(.title2.bold()).foregroundStyle(PhoneStyle.ink)
                    Text("粘贴文字，或从视频字幕中带入内容。").font(.subheadline).foregroundStyle(.secondary)
                    if !store.projects.filter({ !$0.subtitles.isEmpty }).isEmpty {
                        Menu {
                            ForEach(store.projects.filter { !$0.subtitles.isEmpty }) { project in
                                Button(project.name) {
                                    store.writingInput = project.subtitles.map { "[\(SubtitleCodec.clock($0.start))] \($0.text)" }.joined(separator: "\n")
                                    store.saveWriting()
                                }
                            }
                        } label: { Label("从视频字幕导入", systemImage: "captions.bubble").font(.subheadline.weight(.medium)) }
                    }
                    ZStack(alignment: .topLeading) {
                        if store.writingInput.isEmpty { Text("在这里粘贴课程、会议或访谈内容…").foregroundStyle(.tertiary).padding(.horizontal, 16).padding(.top, 20) }
                        TextEditor(text: $store.writingInput).scrollContentBackground(.hidden).frame(minHeight: 200)
                            .padding(10).focused($focused).accessibilityIdentifier("writingInput")
                            .disabled(store.busy == "文字")
                    }.background(.white, in: RoundedRectangle(cornerRadius: 18))
                    Picker("处理方式", selection: $action) {
                        ForEach(["要点", "待办", "润色", "翻译"], id: \.self) { Text($0) }
                    }.pickerStyle(.segmented)
                    Button {
                        focused = false; store.write(instruction: instructions[action] ?? "")
                    } label: {
                        Label("生成\(action)", systemImage: "sparkles").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 10)
                    }.buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled(store.busy != nil || store.writingInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    TaskProgressCard()
                    if !store.writingOutput.isEmpty {
                        HStack {
                            Text("整理结果").font(.headline)
                            Spacer()
                            Button { UIPasteboard.general.string = store.writingOutput; store.notice = "已复制" } label: { Image(systemName: "doc.on.doc") }.accessibilityLabel("复制结果")
                            Button { store.shareText(store.writingOutput, name: "整理结果") } label: { Image(systemName: "square.and.arrow.up") }.accessibilityLabel("分享结果")
                        }
                        Text(store.writingOutput).textSelection(.enabled).font(.body).lineSpacing(6)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(20)
                            .background(.white, in: RoundedRectangle(cornerRadius: 18))
                        Text("请对照原文核对重要信息。").font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(20)
            }.background(PhoneStyle.canvas).navigationTitle("整理文字")
                .toolbar {
                    ModelToolbar()
                    ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("完成") { focused = false } }
                }
                .onDisappear { store.saveWriting() }
        }
    }
}

struct PhoneCreation: View {
    @EnvironmentObject private var store: MobileStore
    @State private var prompt = ""
    @State private var mode: ImageGenerationMode = .sticker
    @State private var negative = "blurry, low quality, distorted, watermark"
    @State private var steps = 20
    @State private var seed = String(UInt32.random(in: 0...UInt32.max))
    @State private var selected: ImageRecipe?
    @FocusState private var focused: Bool
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("把一个想法，画出来。").font(.title2.bold()).foregroundStyle(PhoneStyle.ink)
                    if let pending = store.pendingImage, store.busy == nil {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("上次生图未完成").font(.headline)
                            Text(pending.prompt).font(.caption).lineLimit(3)
                            Text("参数已保留；重新生成会从第一步开始。").font(.caption).foregroundStyle(.secondary)
                            HStack {
                                Button("重新生成") { store.retryPendingImage() }.buttonStyle(.borderedProminent).accessibilityIdentifier("retryPendingImage")
                                Button("放弃任务") { store.clearPendingImage() }.buttonStyle(.bordered)
                            }
                        }.padding(14).background(.white, in: RoundedRectangle(cornerRadius: 16))
                    }
                    Picker("生图模式", selection: $mode) {
                        ForEach(ImageGenerationMode.allCases) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented).accessibilityIdentifier("imageMode").disabled(store.busy != nil)
                    Text(mode == .sticker ? "256×256 轻量贴纸、图标与像素画，模型约 200 MB，已内置。适合简单单一主体，画质有限。" : "1024×1024 通用生图，需下载较大的 SDXL 模型，生成耗时更长。")
                        .font(.subheadline).foregroundStyle(.secondary)
                    TextField("描述画面、风格和光线…", text: $prompt, axis: .vertical).lineLimit(4...7)
                        .accessibilityIdentifier("imagePrompt").focused($focused).padding(18).background(.white, in: RoundedRectangle(cornerRadius: 18))
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(mode == .sticker ? ["狐狸贴纸", "房屋图标", "像素火箭"] : ["晨雾森林", "桌面静物", "海边黄昏"], id: \.self) { sample in
                                Button(sample) { prompt = samplePrompt(sample) }.buttonStyle(.bordered).font(.caption)
                            }
                        }
                    }
                    DisclosureGroup("画面设置") {
                        VStack(alignment: .leading, spacing: 14) {
                            if mode == .general { TextField("不希望出现的内容（英文）", text: $negative, axis: .vertical).font(.subheadline) }
                            Stepper("采样步数：\(steps) 步", value: $steps, in: 10...40, step: 5)
                            HStack {
                                Text("随机种子")
                                TextField("种子", text: $seed).keyboardType(.numberPad).multilineTextAlignment(.trailing)
                                Button { seed = String(UInt32.random(in: 0...UInt32.max)) } label: { Image(systemName: "dice") }.accessibilityLabel("更换随机种子")
                            }.font(.subheadline)
                        }.padding(.top, 12)
                    }.padding(16).background(.white, in: RoundedRectangle(cornerRadius: 16))
                    Button {
                        focused = false
                        store.generate(prompt: prompt, negative: negative, steps: steps, seed: UInt32(seed) ?? 0, mode: mode)
                    } label: {
                        Label("生成图片", systemImage: "sparkles").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 10)
                    }.buttonStyle(.borderedProminent).controlSize(.large).accessibilityIdentifier("generateImage")
                        .disabled(store.busy != nil || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || UInt32(seed) == nil)
                    TaskProgressCard()
                    if let image = store.latestImage {
                        Text("\(image.imageMode.title) · 完成用时 \(image.elapsed, specifier: "%.2f") 秒")
                            .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("imageTiming")
                        Text("包含本次加载、提示词翻译和保存；首次与连续生成可能不同。").font(.caption2).foregroundStyle(.secondary)
                        Button { selected = image } label: {
                            LocalImage(url: ImageGenerationEngine.gallery.appendingPathComponent(image.file), fit: true)
                                .aspectRatio(1, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 20))
                        }.accessibilityIdentifier("latestGeneratedImage")
                    }
                    if !store.recipes.isEmpty {
                        Text("我的创作").font(.headline)
                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                            ForEach(store.recipes) { recipe in
                                Button { selected = recipe } label: {
                                    GeometryReader { geometry in
                                        LocalImage(url: ImageGenerationEngine.gallery.appendingPathComponent(recipe.file))
                                            .frame(width: geometry.size.width, height: geometry.size.height)
                                    }.aspectRatio(1, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 14))
                                }.buttonStyle(.plain)
                            }
                        }
                    } else {
                        Text("轻量贴纸可申请后台继续；通用生图需要前台。中断时保留提示词和种子，可重新生成。")
                            .font(.caption).foregroundStyle(.secondary).lineSpacing(4)
                    }
                }.padding(20)
            }.background(PhoneStyle.canvas).navigationTitle("画点什么")
                .toolbar {
                    ModelToolbar()
                    ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("完成") { focused = false } }
                }
        }
        .sheet(item: $selected) { recipe in
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        LocalImage(url: ImageGenerationEngine.gallery.appendingPathComponent(recipe.file), fit: true, pixels: 1600)
                            .aspectRatio(1, contentMode: .fit)
                        Text(recipe.originalPrompt ?? recipe.prompt).font(.subheadline).textSelection(.enabled)
                        Text("\(recipe.imageMode.title) · 种子 \(String(recipe.seed)) · \(recipe.steps) 步 · \(recipe.elapsed, specifier: "%.2f") 秒").font(.caption).foregroundStyle(.secondary)
                        ShareLink(item: ImageGenerationEngine.gallery.appendingPathComponent(recipe.file)) {
                            Label("分享图片", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                        }.buttonStyle(.borderedProminent).controlSize(.large)
                        Button("使用这个提示词") { prompt = recipe.originalPrompt ?? recipe.prompt; mode = recipe.imageMode; negative = recipe.negativePrompt; seed = String(recipe.seed); steps = recipe.steps; selected = nil }.frame(maxWidth: .infinity)
                    }.padding(20)
                }.navigationTitle("创作").navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { selected = nil } } }
            }
        }
    }
    private func samplePrompt(_ value: String) -> String {
        switch value {
        case "狐狸贴纸": return "sticker of a smiling orange fox"
        case "房屋图标": return "flat icon of a cozy green house"
        case "像素火箭": return "pixel art of a retro blue rocket"
        case "晨雾森林": return "A peaceful pine forest at dawn, soft mist between the trees, warm sunlight, atmospheric landscape photography, rich natural detail"
        case "桌面静物": return "A ceramic cup and an open book on an oak desk beside a window, soft morning light, warm minimalist still life, editorial photography"
        default: return "A quiet ocean beach at sunset, pastel peach sky, gentle waves, cinematic landscape photograph, serene composition"
        }
    }
}
