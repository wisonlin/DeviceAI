import SwiftUI
import AVKit
import PhotosUI
import UniformTypeIdentifiers

struct VideoLibrary: View {
    @EnvironmentObject private var store: MobileStore
    @State private var pickerItem: PhotosPickerItem?
    @State private var showFiles = false
    @State private var search = ""
    private var filtered: [VideoProject] {
        search.isEmpty ? store.projects : store.projects.filter {
            $0.name.localizedCaseInsensitiveContains(search) || $0.subtitles.contains {
                $0.text.localizedCaseInsensitiveContains(search) || ($0.chinese?.localizedCaseInsensitiveContains(search) ?? false)
            }
        }
    }
    var body: some View {
        NavigationStack(path: $store.videoPath) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: 12) {
                        Label("随身 AI", systemImage: "waveform.circle.fill").font(.subheadline.weight(.semibold)).foregroundStyle(.white.opacity(0.7))
                        Text("让视频\n变成可用的内容。").font(.system(size: 31, weight: .bold, design: .rounded)).foregroundStyle(.white)
                        Text("听懂每一句，随时回到那一刻。").font(.subheadline).foregroundStyle(.white.opacity(0.75))
                        HStack(spacing: 10) {
                            PhotosPicker(selection: $pickerItem, matching: .videos) {
                                Label("选择视频", systemImage: "plus").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 14)
                            }.background(.white, in: RoundedRectangle(cornerRadius: 14))
                                .accessibilityIdentifier("pickVideo")
                            Button { showFiles = true } label: {
                                Image(systemName: "folder").font(.title3).frame(width: 50, height: 50)
                            }.foregroundStyle(.white).background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
                                .accessibilityLabel("从文件导入视频或音频")
                        }.padding(.top, 12).disabled(store.importing || store.receivingMedia)
                    }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
                        .background(PhoneStyle.ink.gradient, in: RoundedRectangle(cornerRadius: 26))

                    HStack {
                        Text("我的视频").font(.title3.bold())
                        Spacer()
                        Text("\(store.projects.count) 个项目").font(.caption).foregroundStyle(.secondary)
                    }
                    if store.importing || store.receivingMedia { HStack { ProgressView(); Text("正在导入，视频会保存在 App 内").font(.subheadline) } }
                    TaskProgressCard()
                    if filtered.isEmpty {
                        if search.isEmpty {
                            VStack(spacing: 12) {
                                Text("导入一段课程、访谈或生活视频。").foregroundStyle(.secondary).font(.subheadline)
                                Button { Task { await store.loadDemo() } } label: {
                                    Label("先体验示例视频", systemImage: "play.circle")
                                }.accessibilityIdentifier("openDemo").buttonStyle(.bordered).controlSize(.large)
                                Text("示例附有实际转写的字幕，可立即播放和编辑").font(.caption).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity).padding(.vertical, 24)
                        } else { ContentUnavailableView.search(text: search) }
                    }
                    ForEach(filtered) { project in
                        Button { store.open(project) } label: {
                            HStack(spacing: 14) {
                                VideoThumbnail(url: store.mediaURL(project))
                                    .frame(width: 98, height: 76).clipShape(RoundedRectangle(cornerRadius: 12))
                                VStack(alignment: .leading, spacing: 7) {
                                    Text(project.name).font(.headline).foregroundStyle(PhoneStyle.ink).lineLimit(2)
                                    Text("\(SubtitleCodec.clock(project.duration))  ·  \(project.subtitles.isEmpty ? "待生成字幕" : "\(project.subtitles.count) 条字幕")")
                                        .font(.caption).foregroundStyle(.secondary)
                                    if !search.isEmpty, let caption = project.subtitles.first(where: { $0.text.localizedCaseInsensitiveContains(search) }) {
                                        Text(caption.text).font(.caption).foregroundStyle(PhoneStyle.accent).lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right").font(.caption.weight(.bold)).foregroundStyle(.tertiary)
                            }.padding(12).background(.white, in: RoundedRectangle(cornerRadius: 18))
                        }.buttonStyle(.plain)
                            .contextMenu {
                                Button("删除项目和导入的视频", systemImage: "trash", role: .destructive) { store.delete(project) }
                                    .disabled(store.busy != nil)
                            }
                    }
                    Label("视频、字幕和 AI 处理都留在这台设备", systemImage: "iphone")
                        .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical)
                }.padding(20)
            }.background(PhoneStyle.canvas)
                .navigationTitle("视频工作室").navigationBarTitleDisplayMode(.inline)
                .toolbar { ModelToolbar() }
                .searchable(text: $search, prompt: "搜索视频或字幕内容")
                .navigationDestination(for: UUID.self) { _ in VideoDetail() }
        }
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            Task { await store.importPicker(item); pickerItem = nil }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.movie, .audio]) { result in
            switch result {
            case .success(let url): Task { await store.importMedia(url) }
            case .failure(let error): store.error = error.localizedDescription
            }
        }
    }
}

struct VideoThumbnail: View {
    let url: URL
    @State private var image: UIImage?
    var body: some View {
        ZStack {
            PhoneStyle.ink
            if let image { Image(uiImage: image).resizable().scaledToFill() }
            else { Image(systemName: "waveform").foregroundStyle(.white.opacity(0.7)) }
        }.clipped().task(id: url) {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 360, height: 240)
            if let result = try? await generator.image(at: .zero) { image = UIImage(cgImage: result.image) }
        }
    }
}

private final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}
struct PhonePlayerSurface: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> UIView {
        let view = PlayerLayerView()
        view.backgroundColor = .black
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        return view
    }
    func updateUIView(_ view: UIView, context: Context) { (view as? PlayerLayerView)?.playerLayer.player = player }
}

struct VideoDetail: View {
    @EnvironmentObject private var store: MobileStore
    @State private var editing: Subtitle?
    @State private var search = ""
    @State private var showSubtitleImport = false
    @State private var showReplace = false
    @State private var following = true
    @State private var renaming = false
    @State private var projectName = ""
    @State private var fullscreen = false
    private var filtered: [Subtitle] { store.captions.filter {
        search.isEmpty || $0.text.localizedCaseInsensitiveContains(search) || ($0.chinese?.localizedCaseInsensitiveContains(search) ?? false)
    } }
    private var videoRatio: CGFloat {
        guard let width = store.project?.videoWidth, let height = store.project?.videoHeight, height > 0 else { return 16 / 9 }
        return CGFloat(max(0.3, width / height))
    }
    var body: some View {
        GeometryReader { layout in
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                PhonePlayerSurface(player: store.player)
                if let active = store.activeCaption {
                    Text(store.captionText(active)).font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                        .multilineTextAlignment(.center).lineLimit(6)
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 7))
                        .padding(.horizontal, 20).padding(.bottom, 14)
                        .accessibilityIdentifier("currentCaption")
                }
            }.frame(height: min(layout.size.width / videoRatio, layout.size.height * 0.43)).background(.black)
                .accessibilityLabel("视频播放器")
            VStack(spacing: 8) {
                HStack(spacing: 16) {
                    Button { store.seek(store.currentTime - 5) } label: { Image(systemName: "gobackward.5") }.accessibilityLabel("后退五秒")
                    Button { store.playPause() } label: { Image(systemName: store.isPlaying ? "pause.fill" : "play.fill").frame(width: 28) }
                        .accessibilityLabel(store.isPlaying ? "暂停" : "播放").accessibilityIdentifier("playPause")
                    Slider(value: Binding(get: { min(store.currentTime, store.project?.duration ?? 1) }, set: { store.seek($0) }),
                           in: 0...max(1, store.project?.duration ?? 1))
                        .accessibilityLabel("视频进度")
                    Text("\(SubtitleCodec.clock(store.currentTime)) / \(SubtitleCodec.clock(store.project?.duration ?? 0))")
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                    Button { fullscreen = true } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                        .accessibilityLabel("全屏播放")
                }.font(.title3)
                HStack {
                    Menu {
                        ForEach([("auto", "自动识别"), ("zh", "中文"), ("en", "英语"), ("ja", "日语"), ("ko", "韩语")], id: \.0) { value in
                            Button(value.1) { store.setLanguage(value.0) }
                        }
                    } label: { Label(languageName, systemImage: "globe").font(.caption.weight(.medium)) }
                        .disabled(store.busy != nil)
                    Spacer()
                    Button {
                        if store.captions.isEmpty || store.transcriptionResumeSeconds != nil { store.transcribe() } else { showReplace = true }
                    } label: { Label(store.transcriptionResumeSeconds != nil ? "继续转写" : store.captions.isEmpty ? "生成字幕" : "重新转写", systemImage: "waveform").font(.subheadline.weight(.semibold)) }
                        .buttonStyle(.borderedProminent).disabled(store.busy != nil)
                        .accessibilityIdentifier("transcribeButton")
                }
                Toggle("识别后自动翻译中文", isOn: Binding(
                    get: { store.project?.translateAfterRecognition == true },
                    set: { store.setTranslateAfterRecognition($0) }))
                    .font(.caption).disabled(store.busy != nil)
                    .accessibilityIdentifier("translateAfterRecognition")
            }.padding(.horizontal, 18).padding(.vertical, 12).background(.white)

            Text("离线多语言字幕 · SenseVoiceSmall；可编辑文字与时间轴，已有字幕直接读取缓存。")
                .font(.caption2).foregroundStyle(.secondary).padding(.horizontal, 18).padding(.bottom, 6)
                .accessibilityIdentifier("speechEngine")
            if let seconds = store.transcriptionResumeSeconds {
                Text("已保存到 \(SubtitleCodec.clock(seconds))，可从断点继续识别。")
                    .font(.caption).foregroundStyle(PhoneStyle.accent).accessibilityIdentifier("transcriptionResume")
            }

            if store.busy != nil { TaskProgressCard().padding(12) }
            if let project = store.project, !project.subtitles.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label("字幕已保存在本机", systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button { store.translateSubtitles() } label: {
                            Label(project.translatedCount == project.subtitles.count ? "查看中文" :
                                  project.translatedCount > 0 ? "继续翻译" : "翻译中文", systemImage: "character.bubble")
                                .font(.caption.weight(.semibold))
                        }.disabled(store.busy != nil).accessibilityIdentifier("translateCaptions")
                    }
                    if project.translatedCount > 0 {
                        Picker("字幕显示和导出语言", selection: Binding(get: { project.displayMode }, set: { store.setSubtitleDisplay($0) })) {
                            ForEach(SubtitleDisplay.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
                        }.pickerStyle(.segmented).accessibilityIdentifier("captionDisplayMode")
                        if project.translatedCount < project.subtitles.count {
                            Text("译文已保存 \(project.translatedCount) / \(project.subtitles.count) 条，未翻译的字幕显示原文")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }.padding(.horizontal, 18).padding(.top, 10)
            }
            HStack {
                Text("字幕").font(.headline)
                Text("\(store.captions.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                if !store.captions.isEmpty {
                    Button { store.exportSubtitles("txt") } label: { Label("分享文字稿", systemImage: "doc.text").font(.caption.weight(.semibold)) }
                        .accessibilityIdentifier("useTranscript")
                }
                Toggle("跟随播放", isOn: $following).labelsHidden().scaleEffect(0.8).fixedSize()
                    .accessibilityLabel("字幕跟随播放")
            }.padding(.horizontal, 18).padding(.top, 16)
            if !store.captions.isEmpty {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("查找视频里说过的话", text: $search).font(.subheadline)
                        .accessibilityIdentifier("captionSearch")
                    if !search.isEmpty { Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }.accessibilityLabel("清空搜索") }
                }.padding(10).background(.white, in: RoundedRectangle(cornerRadius: 12)).padding(.horizontal, 18).padding(.vertical, 8)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 8) {
                        if store.captions.isEmpty {
                            EmptyScene(icon: "captions.bubble", title: "听懂这段视频", detail: "生成带时间轴的字幕。\n点一句字幕，就能回到对应画面。")
                            if store.project?.selectedSpeechMode.ready != true {
                                Button("准备字幕模型") { store.showModels = true }.buttonStyle(.bordered)
                            }
                        } else if filtered.isEmpty {
                            Text("没有找到匹配的字幕").foregroundStyle(.secondary).padding(24)
                        }
                        ForEach(filtered) { caption in
                            HStack(alignment: .top, spacing: 10) {
                                Button { store.seek(caption.start) } label: {
                                    HStack(alignment: .top, spacing: 12) {
                                        Text(SubtitleCodec.clock(caption.start)).font(.caption.monospacedDigit())
                                            .foregroundStyle(PhoneStyle.accent).frame(width: 42, alignment: .leading).padding(.top, 3)
                                        Text(store.captionText(caption)).font(.system(size: 16)).foregroundStyle(PhoneStyle.ink)
                                            .multilineTextAlignment(.leading).lineSpacing(5).frame(maxWidth: .infinity, alignment: .leading)
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain).accessibilityIdentifier("caption-\(Int(caption.start * 1000))")
                                Button { editing = caption } label: { Image(systemName: "pencil").font(.subheadline).padding(6) }
                                    .accessibilityLabel("编辑原文：\(caption.text)")
                                    .accessibilityIdentifier("edit-\(Int(caption.start * 1000))")
                                    .disabled(store.busy != nil || store.project?.subtitles.isEmpty == true)
                            }.padding(14)
                                .background(store.activeCaption?.id == caption.id ? PhoneStyle.accent.opacity(0.12) : .white,
                                            in: RoundedRectangle(cornerRadius: 14))
                                .id(caption.id)
                        }
                    }.padding(.horizontal, 16).padding(.bottom, 24)
                }
                .onChange(of: store.activeCaption?.id) { _, id in
                    if following, search.isEmpty, let id { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) } }
                }
            }
        }
        }.background(PhoneStyle.canvas)
            .navigationTitle(store.project?.name ?? "视频").navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.black, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("分享带字幕的视频", systemImage: "film") { store.exportCaptionedVideo() }.disabled(store.captions.isEmpty || store.busy != nil)
                        Button("分享 SRT 字幕", systemImage: "square.and.arrow.up") { store.exportSubtitles("srt") }.disabled(store.captions.isEmpty)
                        Button("分享 VTT 字幕", systemImage: "captions.bubble") { store.exportSubtitles("vtt") }.disabled(store.captions.isEmpty)
                        Button("分享文字稿", systemImage: "doc.text") { store.exportSubtitles("txt") }.disabled(store.captions.isEmpty)
                        Divider()
                        Button("重命名视频", systemImage: "pencil") { projectName = store.project?.name ?? ""; renaming = true }
                        Button("导入字幕", systemImage: "square.and.arrow.down") { showSubtitleImport = true }.disabled(store.busy != nil)
                        Button("撤销字幕修改", systemImage: "arrow.uturn.backward") { store.undoSubtitles() }.disabled(!store.canUndo || store.busy != nil)
                        Button("本地模型", systemImage: "cpu") { store.showModels = true }
                    } label: { Image(systemName: "ellipsis.circle") }
                        .accessibilityLabel("字幕和导出选项").accessibilityIdentifier("captionMenu")
                }
            }
            .sheet(item: $editing) { caption in CaptionEditor(subtitle: caption, duration: store.project?.duration ?? .infinity) { store.update($0) } }
            .fileImporter(isPresented: $showSubtitleImport, allowedContentTypes: [.item]) { result in
                switch result { case .success(let url): store.importSubtitles(url); case .failure(let error): store.error = error.localizedDescription }
            }
            .confirmationDialog("重新生成会替换现有字幕，完成后仍可撤销。", isPresented: $showReplace) {
                Button("重新生成字幕") { store.transcribe(force: true) }
            }
            .alert("重命名视频", isPresented: $renaming) {
                TextField("视频名称", text: $projectName)
                Button("取消", role: .cancel) {}
                Button("保存") { store.renameProject(projectName) }
            }
            .fullScreenCover(isPresented: $fullscreen) { FullScreenPlayback() }
            .onDisappear { if !fullscreen { store.player.pause() } }
    }
    private var languageName: String {
        ["auto": "自动识别语言", "zh": "中文", "en": "英语", "ja": "日语", "ko": "韩语"][store.project?.language ?? "auto"] ?? "自动识别语言"
    }
}

struct FullScreenPlayback: View {
    @EnvironmentObject private var store: MobileStore
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            PhonePlayerSurface(player: store.player).ignoresSafeArea()
            VStack {
                HStack {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark").font(.headline).padding(12).background(.black.opacity(0.5), in: Circle())
                    }.accessibilityLabel("退出全屏")
                    Spacer()
                }.padding()
                Spacer()
                if let caption = store.activeCaption {
                    Text(store.captionText(caption)).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                        .padding(10).background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 10)).padding(.horizontal, 24)
                }
                HStack(spacing: 20) {
                    Button { store.playPause() } label: { Image(systemName: store.isPlaying ? "pause.fill" : "play.fill").font(.title2) }
                        .accessibilityLabel(store.isPlaying ? "暂停" : "播放")
                    Slider(value: Binding(get: { min(store.currentTime, store.project?.duration ?? 1) }, set: { store.seek($0) }),
                           in: 0...max(1, store.project?.duration ?? 1)).tint(.white)
                    Text(SubtitleCodec.clock(store.currentTime)).font(.caption.monospacedDigit())
                }.padding(20).background(.black.opacity(0.45))
            }.foregroundStyle(.white)
        }
    }
}

struct CaptionEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var subtitle: Subtitle
    let duration: Double
    let save: (Subtitle) -> Void
    private var valid: Bool {
        subtitle.start.isFinite && subtitle.end.isFinite && subtitle.start >= 0 &&
            subtitle.end > subtitle.start && subtitle.end <= duration + 0.1 &&
            !subtitle.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var body: some View {
        NavigationStack {
            Form {
                Section("字幕原文") {
                    TextEditor(text: $subtitle.text).frame(minHeight: 140).accessibilityIdentifier("captionEditor")
                }
                if subtitle.translationSource == subtitle.text, subtitle.translation != nil {
                    Section("中文译文") {
                        TextEditor(text: Binding(get: { subtitle.translation ?? "" }, set: { subtitle.translation = $0 }))
                            .frame(minHeight: 100)
                    }
                }
                Section("时间 · 秒") {
                    HStack { Text("开始"); Spacer(); TextField("开始", value: $subtitle.start, format: .number.precision(.fractionLength(2))).keyboardType(.decimalPad).multilineTextAlignment(.trailing) }
                    HStack { Text("结束"); Spacer(); TextField("结束", value: $subtitle.end, format: .number.precision(.fractionLength(2))).keyboardType(.decimalPad).multilineTextAlignment(.trailing) }
                }
                if !valid { Text("字幕不能为空，结束时间需晚于开始时间，且在视频时长内。").font(.caption).foregroundStyle(.red) }
            }.navigationTitle("编辑字幕").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { Button("保存") { save(subtitle); dismiss() }.disabled(!valid).accessibilityIdentifier("saveCaption") }
                }
        }.presentationDetents([.medium, .large])
    }
}
