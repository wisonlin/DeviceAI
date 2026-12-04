import SwiftUI

struct LibraryView: View {
    @EnvironmentObject var store: StudioStore
    @State private var query = ""
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                HStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("你看过的，值得被找到。").font(.system(size: 28, weight: .semibold))
                        Text("\(store.completedCount) 个已转写视频 · \(store.totalSubtitleCount) 条字幕")
                            .font(.system(size: 12)).foregroundStyle(Theme.muted)
                    }
                    Spacer()
                    Image(systemName: "text.magnifyingglass").font(.system(size: 34, weight: .light)).foregroundStyle(Theme.accent)
                }
                HStack(spacing: 12) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Theme.accent)
                    TextField("搜索所有视频的标题或字幕内容", text: $query).textFieldStyle(.plain)
                }.padding(17).background(Theme.panel, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.line))
                if store.completedCount == 0 {
                    VStack(spacing: 14) {
                        Image(systemName: "rectangle.stack").font(.system(size: 32, weight: .light)).foregroundStyle(Theme.muted)
                        Text("还没有字幕资料").font(.system(size: 16, weight: .medium))
                        Text("视频生成字幕后，会自动出现在这里。").font(.system(size: 12)).foregroundStyle(Theme.muted)
                        Button("选择视频") { store.chooseVideo() }.buttonStyle(PrimaryButtonStyle())
                    }.frame(maxWidth: .infinity).padding(.vertical, 100)
                } else {
                    ForEach(store.projects.filter { !$0.subtitles.isEmpty }) { project in
                        let matches = project.subtitles.filter { $0.text.localizedCaseInsensitiveContains(query) }
                        if query.isEmpty || project.name.localizedCaseInsensitiveContains(query) || !matches.isEmpty {
                            VStack(alignment: .leading, spacing: 14) {
                                HStack {
                                    Image(systemName: "captions.bubble").foregroundStyle(Theme.accent)
                                    Text(project.name).font(.system(size: 15, weight: .semibold))
                                    Spacer()
                                    Text(SubtitleCodec.clock(project.duration)).font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.muted)
                                    Button("打开视频") { store.select(project) }.buttonStyle(QuietButtonStyle()).font(.system(size: 11))
                                }
                                if query.isEmpty {
                                    Text(project.subtitles.prefix(2).map(\.text).joined(separator: " "))
                                        .font(.system(size: 12)).foregroundStyle(Theme.muted).lineLimit(2)
                                } else {
                                    ForEach(matches.prefix(20)) { subtitle in
                                        Button { store.select(project, at: subtitle.start) } label: {
                                            HStack(alignment: .top, spacing: 14) {
                                                Text(SubtitleCodec.clock(subtitle.start)).font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.accent)
                                                Text(subtitle.text).font(.system(size: 13)).multilineTextAlignment(.leading)
                                                Spacer()
                                                Image(systemName: "play.circle").foregroundStyle(Theme.muted)
                                            }
                                        }.buttonStyle(.plain).padding(.vertical, 6)
                                    }
                                    if matches.count > 20 {
                                        Text("还有 \(matches.count - 20) 处匹配，请打开视频继续查看。").font(.caption).foregroundStyle(Theme.muted)
                                    }
                                }
                            }.padding(22).background(Theme.panel, in: RoundedRectangle(cornerRadius: 12))
                                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.line))
                        }
                    }
                }
            }.padding(36)
        }
    }
}

struct ModelsView: View {
    @EnvironmentObject var store: StudioStore
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("留在设备里的能力").font(.system(size: 29, weight: .semibold))
                    Text("视频、图片和文字都在这台 Mac 上处理。模型准备完成后可以离线使用。")
                        .font(.system(size: 13)).foregroundStyle(Theme.muted)
                }
                VStack(alignment: .leading, spacing: 22) {
                    HStack(alignment: .top, spacing: 16) {
                        Image(systemName: "waveform").font(.system(size: 28)).foregroundStyle(Theme.accent)
                            .frame(width: 60, height: 60).background(Theme.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 13))
                        VStack(alignment: .leading, spacing: 7) {
                            Text("Whisper large-v3").font(.system(size: 20, weight: .semibold))
                            Text("多语言语音识别 · 字词时间戳 · 视频字幕").font(.system(size: 12)).foregroundStyle(Theme.muted)
                            Text("OpenAI 原始权重 → 本机转换 → Core ML").font(.system(size: 11)).foregroundStyle(Theme.muted)
                        }
                        Spacer()
                        Label(store.modelReady ? "已就绪" : "尚未就绪", systemImage: store.modelReady ? "checkmark.circle.fill" : "clock")
                            .font(.system(size: 11, weight: .medium)).foregroundStyle(store.modelReady ? Theme.accent : .orange)
                            .padding(9).background(Theme.raised, in: Capsule())
                    }
                    Divider().overlay(Theme.line)
                    HStack(spacing: 40) {
                        metric("模型规格", "1.55B · FP16")
                        metric("工作方式", "完全本地")
                        metric("主要用途", "高质量字幕")
                    }
                    if !store.modelReady {
                        Text("完整模型的下载与转换需要一些时间。准备完成后，这里会自动显示「已就绪」。已有字幕的导入、播放和编辑可以先使用。")
                            .font(.system(size: 12)).foregroundStyle(Theme.muted).lineSpacing(5)
                    }
                    Text(store.modelFolder.path).font(.system(size: 10, design: .monospaced)).foregroundStyle(Theme.muted).textSelection(.enabled)
                    HStack {
                        Button("选择模型文件夹…") { store.chooseModel() }.buttonStyle(QuietButtonStyle()).disabled(store.busy)
                        Button("打开模型目录") { NSWorkspace.shared.open(AppPaths.models) }.buttonStyle(QuietButtonStyle())
                        Spacer()
                        Button("释放模型内存") {
                            Task { await store.speech.unload(); store.notice = "模型内存已释放，下次生成会重新加载" }
                        }.buttonStyle(QuietButtonStyle()).disabled(store.busy)
                    }.font(.system(size: 11))
                }.padding(26).background(Theme.panel, in: RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.line))
                TimelineView(.periodic(from: .now, by: 4)) { _ in
                    VStack(spacing: 16) {
                        modelCard("Chinese-CLIP ViT-H/14", subtitle: "中文描述搜图 · 以图找图", detail: "原始权重 → 本机 Core ML 转换 · FP16",
                                  icon: "photo.on.rectangle.angled", ready: ImageSearchEngine.ready)
                        modelCard("Qwen3-8B", subtitle: "字幕摘要 · 待办提取 · 文字润色与翻译", detail: "原始权重 → 本机 Core ML 转换 · 6 / 8-bit",
                                  icon: "text.badge.star", ready: LanguageEngine.ready)
                        modelCard("Stable Diffusion XL", subtitle: "文字生成图片 · 1024 × 1024 · 本地作品库", detail: "原始权重 → 本机 Core ML 转换 · FP16 / FP32",
                                  icon: "sparkles", ready: ImageGenerationEngine.ready)
                    }
                }
                Label("视频文件仍保存在原位置，项目中保存字幕与视频引用。", systemImage: "folder")
                    .font(.system(size: 12)).foregroundStyle(Theme.muted)
            }.padding(36)
        }
    }
    func modelCard(_ name: String, subtitle: String, detail: String, icon: String, ready: Bool) -> some View {
        HStack(spacing: 18) {
            Image(systemName: icon).font(.system(size: 25)).foregroundStyle(Theme.accent).frame(width: 60)
            VStack(alignment: .leading, spacing: 7) {
                Text(name).font(.system(size: 17, weight: .semibold))
                Text(subtitle).font(.system(size: 12)).foregroundStyle(Theme.muted)
                Text(detail).font(.system(size: 10)).foregroundStyle(Theme.muted)
            }
            Spacer()
            Label(ready ? "已就绪" : "尚未就绪", systemImage: ready ? "checkmark.circle.fill" : "clock")
                .font(.system(size: 11)).foregroundStyle(ready ? Theme.accent : .orange)
        }.padding(24).background(Theme.panel, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.line))
    }
    func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 10)).foregroundStyle(Theme.muted)
            Text(value).font(.system(size: 13, weight: .medium))
        }
    }
}
