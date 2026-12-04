import SwiftUI
import AVKit

enum Theme {
    static let background = Color(red: 0.047, green: 0.059, blue: 0.075)
    static let panel = Color(red: 0.071, green: 0.086, blue: 0.106)
    static let raised = Color(red: 0.10, green: 0.12, blue: 0.145)
    static let accent = Color(red: 0.43, green: 0.91, blue: 0.73)
    static let muted = Color(red: 0.52, green: 0.58, blue: 0.64)
    static let line = Color.white.opacity(0.07)
}

struct StudioView: View {
    @EnvironmentObject var store: StudioStore
    @State private var dropTargeted = false
    @StateObject private var photos = PhotoStore()
    @StateObject private var writing = WritingStore()
    @StateObject private var creation = CreationStore()

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(Theme.line).frame(width: 1)
            VStack(spacing: 0) {
                topbar
                Rectangle().fill(Theme.line).frame(height: 1)
                switch store.page {
                case .video:
                    if store.project != nil { VideoWorkspace() } else { WelcomeView() }
                case .photos: PhotosView(photos: photos)
                case .writing: WritingView(writing: writing)
                case .creation: CreationView(creation: creation)
                case .library: LibraryView()
                case .models: ModelsView()
                }
                if store.busy { jobBar }
            }
        }
        .background(Theme.background)
        .overlay(alignment: .bottomTrailing) {
            if let notice = store.notice {
                Label(notice, systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 18).padding(.vertical, 12)
                    .background(Theme.raised, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.line))
                    .padding(24)
                    .task(id: notice) {
                        try? await Task.sleep(for: .seconds(5))
                        if store.notice == notice { store.notice = nil }
                    }
            }
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.accent, style: StrokeStyle(lineWidth: 3, dash: [9]))
                    .padding(8).allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, url.isFileURL else { return false }
            store.openMedia(url); return true
        } isTargeted: { dropTargeted = $0 }
        .alert("需要处理一下", isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })) {
            Button("知道了") { store.error = nil }
        } message: { Text(store.error ?? "") }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "waveform.path").font(.system(size: 26, weight: .semibold)).foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("DeviceAI").font(.system(size: 20, weight: .bold, design: .rounded))
                    Text("LOCAL STUDIO").font(.system(size: 9, weight: .bold, design: .monospaced)).tracking(2.4).foregroundStyle(Theme.muted)
                }
            }.padding(.top, 48).padding(.bottom, 30).padding(.horizontal, 24)
            VStack(spacing: 5) {
                ForEach(StudioPage.allCases, id: \.self) { page in
                    Button { store.page = page } label: {
                        HStack(spacing: 11) {
                            Image(systemName: page.icon).font(.system(size: 15)).frame(width: 19)
                            Text(page.rawValue).font(.system(size: 13, weight: .medium))
                            Spacer()
                            if page == .library && store.completedCount > 0 {
                                Text("\(store.completedCount)").font(.system(size: 10, design: .monospaced)).foregroundStyle(Theme.muted)
                            }
                        }
                        .foregroundStyle(store.page == page ? Theme.accent : Color.white.opacity(0.65))
                        .padding(.horizontal, 14).padding(.vertical, 12)
                        .background(store.page == page ? Theme.accent.opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 8))
                    }.buttonStyle(.plain)
                }
            }.padding(.horizontal, 12)
            HStack {
                Text("最近的项目").font(.system(size: 10, weight: .semibold)).tracking(1)
                Spacer()
                Button { store.chooseVideo() } label: { Image(systemName: "plus") }.buttonStyle(.plain).help("打开视频")
            }.foregroundStyle(Theme.muted).padding(.horizontal, 24).padding(.top, 30).padding(.bottom, 12)
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(store.projects) { project in
                        Button { store.select(project) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: project.subtitles.isEmpty ? "film" : "captions.bubble.fill")
                                    .foregroundStyle(store.selectedID == project.id ? Theme.accent : Theme.muted)
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(project.name).lineLimit(1).font(.system(size: 12, weight: .medium))
                                    Text("\(SubtitleCodec.clock(project.duration)) · \(project.subtitles.isEmpty ? "待生成字幕" : "\(project.subtitles.count) 条字幕")")
                                        .font(.system(size: 10)).foregroundStyle(Theme.muted)
                                }
                                Spacer(minLength: 0)
                                if store.busyID == project.id { ProgressView().controlSize(.mini) }
                            }
                            .foregroundStyle(Color.white.opacity(0.8)).padding(12)
                            .background(store.selectedID == project.id && store.page == .video ? Color.white.opacity(0.045) : .clear, in: RoundedRectangle(cornerRadius: 8))
                        }.buttonStyle(.plain)
                    }
                    if store.projects.isEmpty {
                        Text("打开第一个视频，\n从这里继续你的工作。")
                            .font(.system(size: 11)).lineSpacing(5).foregroundStyle(Theme.muted)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    }
                }.padding(.horizontal, 12)
            }
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 7) {
                    Circle().fill(store.modelReady ? Theme.accent : .orange).frame(width: 6, height: 6)
                    Text(store.modelReady ? "本地引擎已就绪" : "字幕模型准备中").font(.system(size: 11, weight: .medium))
                }
                Text("视频与字幕保存在这台 Mac").font(.system(size: 10)).foregroundStyle(Theme.muted)
            }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.raised.opacity(0.45), in: RoundedRectangle(cornerRadius: 10)).padding(14)
        }
        .frame(width: 222).background(Theme.panel)
    }

    private var topbar: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(store.page == .video ? (store.project?.name ?? "视频工作台") : store.page.rawValue)
                    .font(.system(size: 15, weight: .semibold)).lineLimit(1)
                Text(pageDescription)
                    .font(.system(size: 11)).foregroundStyle(Theme.muted)
            }
            Spacer()
            if store.page == .video || store.page == .library {
                Button { store.chooseVideo() } label: { Label("打开视频", systemImage: "plus").font(.system(size: 12, weight: .medium)) }
                    .buttonStyle(QuietButtonStyle()).keyboardShortcut("o")
            }
            if store.page == .video && store.project != nil {
                Menu {
                    Button("SRT 字幕") { store.export("srt") }
                    Button("WebVTT 字幕") { store.export("vtt") }
                    Button("纯文本") { store.export("txt") }
                } label: { Label("导出", systemImage: "square.and.arrow.up").font(.system(size: 12, weight: .medium)) }
                    .menuStyle(.borderlessButton).fixedSize().padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Theme.raised, in: RoundedRectangle(cornerRadius: 7))
                    .disabled(store.project?.subtitles.isEmpty ?? true)
            }
        }.padding(.horizontal, 26).frame(height: 80)
    }

    private var pageDescription: String {
        switch store.page {
        case .video: return "看视频，找到每一句值得留下的话。"
        case .photos: return "用中文描述，在自己的图库里找到答案。"
        case .writing: return "把字幕和文字，整理成可以继续使用的内容。"
        case .creation: return "为故事、产品和灵感，创造自己的画面。"
        case .library: return "从所有视频的字幕中，找回你需要的内容。"
        case .models: return "模型留在设备，处理也在设备。"
        }
    }

    private var jobBar: some View {
        HStack(spacing: 14) {
            ProgressView().controlSize(.small).tint(Theme.accent)
            VStack(alignment: .leading, spacing: 5) {
                Text(store.status).font(.system(size: 11, weight: .medium))
                if let progress = store.progress {
                    ProgressView(value: progress).tint(Theme.accent).frame(maxWidth: 240)
                } else {
                    Text("你可以继续播放视频，任务在后台进行").font(.system(size: 10)).foregroundStyle(Theme.muted)
                }
            }
            Spacer()
            if let start = store.jobStartedAt {
                Text(start, style: .timer).font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.muted)
            }
            Button("取消") { store.cancel() }.buttonStyle(QuietButtonStyle())
        }.padding(.horizontal, 26).padding(.vertical, 14).background(Theme.panel)
    }
}

struct WelcomeView: View {
    @EnvironmentObject var store: StudioStore
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 2).fill(Theme.accent).frame(width: 16, height: 3)
                Text("让视频里的内容，变得可用").font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.accent)
            }
            Text("看见画面。\n也留住每一句话。")
                .font(.system(size: 44, weight: .semibold)).tracking(-1.5).lineSpacing(8).padding(.top, 20)
            Text("打开视频，在这里播放、生成字幕、修改文字。\n找到某一句，点击就能回到那个瞬间。")
                .font(.system(size: 14)).foregroundStyle(Theme.muted).lineSpacing(8).padding(.top, 20)
            HStack(spacing: 18) {
                Button { store.chooseVideo() } label: {
                    Label("选择视频开始", systemImage: "play.rectangle.fill").font(.system(size: 14, weight: .semibold))
                        .padding(.horizontal, 10).padding(.vertical, 6)
                }.buttonStyle(PrimaryButtonStyle())
                if let sample = Bundle.main.url(forResource: "Demo", withExtension: "mp4") {
                    Button {
                        let captions = Bundle.main.url(forResource: "Demo", withExtension: "srt")
                            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
                            .map(SubtitleCodec.parse) ?? []
                        store.openMedia(sample, initialSubtitles: captions)
                    } label: {
                        Label("体验示例视频", systemImage: "arrow.up.right").font(.system(size: 12))
                    }.buttonStyle(.plain).foregroundStyle(Theme.muted)
                }
            }.padding(.top, 30)
            Text("或将视频拖到窗口中  ·  也支持音频文件").font(.system(size: 11)).foregroundStyle(Theme.muted).padding(.top, 14)
            HStack(spacing: 16) {
                feature("play.circle", "边看边校对", "播放器与字幕同步")
                feature("text.magnifyingglass", "一句就能找到", "搜索字幕并跳转")
                feature("square.and.arrow.up", "带走你的内容", "SRT · VTT · 纯文本")
            }.padding(.top, 52)
            Spacer()
            HStack {
                Image(systemName: "lock.shield").foregroundStyle(Theme.accent)
                Text("处理全程在本机进行").foregroundStyle(Theme.muted)
                Spacer()
                Text("01 / VIDEO STUDIO").font(.system(size: 10, design: .monospaced)).foregroundStyle(Theme.muted.opacity(0.65))
            }.font(.system(size: 11)).padding(.bottom, 26)
        }.padding(.horizontal, 58).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    func feature(_ icon: String, _ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: icon).font(.system(size: 20)).foregroundStyle(Theme.accent.opacity(0.85))
            Text(title).font(.system(size: 12, weight: .medium))
            Text(detail).font(.system(size: 10)).foregroundStyle(Theme.muted)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
            .background(Theme.panel, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.line))
    }
}

struct QuietButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.padding(.horizontal, 12).padding(.vertical, 9)
            .background(Color.white.opacity(configuration.isPressed ? 0.1 : 0.055), in: RoundedRectangle(cornerRadius: 7))
            .foregroundStyle(Color.white.opacity(0.85))
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.padding(.horizontal, 14).padding(.vertical, 10)
            .foregroundStyle(Theme.background)
            .background(Theme.accent.opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.35), in: RoundedRectangle(cornerRadius: 8))
    }
}
