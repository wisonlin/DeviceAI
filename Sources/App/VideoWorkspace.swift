import SwiftUI
import AVKit

struct NativePlayer: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .floating
        view.videoGravity = .resizeAspect
        view.showsFullScreenToggleButton = false
        view.allowsPictureInPicturePlayback = false
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) { view.player = player }
}

struct VideoWorkspace: View {
    @EnvironmentObject var store: StudioStore
    @State private var selectedSubtitle: Subtitle?
    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 0) {
                ZStack(alignment: .bottom) {
                    NativePlayer(player: store.player)
                    if store.subtitlesVisible, let subtitle = store.activeSubtitle {
                        Text(subtitle.text)
                            .font(.system(size: store.subtitleSize, weight: .semibold))
                            .multilineTextAlignment(.center).foregroundStyle(.white)
                            .padding(.horizontal, 16).padding(.vertical, 9)
                            .background(.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 6))
                            .padding(.horizontal, 28).padding(.bottom, 66)
                            .allowsHitTesting(false)
                    }
                }
                .frame(minHeight: 250, maxHeight: .infinity)
                .background(.black).clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.line))
                .padding(.horizontal, 24).padding(.top, 24)

                HStack {
                    Text(SubtitleCodec.clock(store.currentTime)).foregroundStyle(Theme.accent)
                    Text("/ \(SubtitleCodec.clock(store.project?.duration ?? 0))").foregroundStyle(Theme.muted)
                    Spacer()
                    Toggle(isOn: $store.subtitlesVisible) { Image(systemName: "captions.bubble") }
                        .toggleStyle(.switch).controlSize(.mini).help("显示视频字幕")
                    Menu {
                        ForEach([18.0, 23.0, 30.0], id: \.self) { size in
                            Button(size == 18 ? "小字幕" : size == 23 ? "中字幕" : "大字幕") { store.subtitleSize = size }
                        }
                    } label: { Image(systemName: "textformat.size") }.menuStyle(.borderlessButton).fixedSize().padding(.leading, 8)
                }.font(.system(size: 11, design: .monospaced)).padding(.horizontal, 28).padding(.vertical, 17)

                VStack(alignment: .leading, spacing: 18) {
                    HStack {
                        VStack(alignment: .leading, spacing: 7) {
                            Text("把声音，变成可编辑的字幕").font(.system(size: 16, weight: .semibold))
                            Text(store.project?.subtitles.isEmpty ?? true ? "选择音频语言，开始生成。你可以继续播放视频。" : "字幕已自动保存。点击右侧时间码可跳转，双击文字可编辑。")
                                .font(.system(size: 11)).foregroundStyle(Theme.muted)
                        }
                        Spacer()
                    }
                    HStack(spacing: 12) {
                        Picker("音频语言", selection: Binding(get: { store.project?.language ?? "auto" }, set: { store.updateLanguage($0) })) {
                            Text("自动识别").tag("auto")
                            Text("中文").tag("zh")
                            Text("English").tag("en")
                            Text("日本語").tag("ja")
                            Text("한국어").tag("ko")
                            Text("Español").tag("es")
                            Text("Français").tag("fr")
                            Text("Deutsch").tag("de")
                        }.labelsHidden().frame(width: 130).disabled(store.busy)
                        Spacer()
                        if !store.visibleSubtitles.isEmpty {
                            Text("\(store.visibleSubtitles.count) 条字幕").font(.system(size: 11)).foregroundStyle(Theme.muted)
                        }
                        Button { store.transcribe() } label: {
                            Label(store.busyID == store.selectedID ? "正在生成…" : ((store.project?.subtitles.isEmpty ?? true) ? "生成字幕" : "重新生成"),
                                  systemImage: "waveform.badge.mic")
                            .font(.system(size: 12, weight: .semibold))
                        }.buttonStyle(PrimaryButtonStyle()).disabled(store.busy)
                            .accessibilityIdentifier("generate-subtitles")
                    }
                    HStack(spacing: 6) {
                        Image(systemName: "lock").font(.system(size: 10))
                        Text("本地处理").font(.system(size: 10))
                        Circle().fill(Theme.muted).frame(width: 2, height: 2).padding(.horizontal, 4)
                        Text(store.project?.model ?? "Whisper large-v3 · 完整模型").font(.system(size: 10))
                        Spacer()
                        Button("在 Finder 中显示") {
                            if let p = store.project { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p.path)]) }
                        }.buttonStyle(.plain).font(.system(size: 10))
                    }.foregroundStyle(Theme.muted)
                }
                .padding(22).background(Theme.panel, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.line))
                .padding(.horizontal, 24).padding(.bottom, 24)
            }.frame(minWidth: 420, maxWidth: .infinity)
            transcript.frame(minWidth: 300, idealWidth: 350, maxWidth: 470)
        }
        .sheet(item: $selectedSubtitle) { subtitle in
            SubtitleEditor(subtitle: subtitle) { store.updateSubtitle($0) }
        }
    }

    private var filtered: [Subtitle] {
        if store.search.isEmpty { return store.visibleSubtitles }
        return store.visibleSubtitles.filter { $0.text.localizedCaseInsensitiveContains(store.search) }
    }

    private var transcript: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("字幕").font(.system(size: 14, weight: .semibold))
                Text("\(store.visibleSubtitles.count)").font(.system(size: 10, design: .monospaced)).foregroundStyle(Theme.muted)
                    .padding(.horizontal, 6).padding(.vertical, 3).background(Theme.raised, in: Capsule())
                Spacer()
                Toggle("跟随播放", isOn: $store.followPlayback).toggleStyle(.switch).controlSize(.mini)
                    .font(.system(size: 10)).foregroundStyle(Theme.muted)
                Menu {
                    Button("整理这段视频的内容") { store.page = .writing }.disabled(store.project?.subtitles.isEmpty ?? true)
                    Button("导入 SRT / VTT…") { store.importSubtitles() }.disabled(store.busy)
                    Button("复制全部文本") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(store.visibleSubtitles.map(\.text).joined(separator: "\n"), forType: .string)
                    }.disabled(store.visibleSubtitles.isEmpty)
                    Button("撤销字幕替换") { store.restoreSubtitles() }
                        .disabled(store.selectedID.flatMap { store.previousSubtitles[$0] } == nil || store.busy)
                } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).fixedSize().frame(width: 20)
            }.padding(.horizontal, 18).padding(.top, 25).padding(.bottom, 18)

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted)
                TextField("搜索视频里的某句话", text: $store.search).textFieldStyle(.plain).font(.system(size: 12))
                    .accessibilityIdentifier("subtitle-search")
                if !store.search.isEmpty {
                    Button { store.search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(Theme.muted)
                }
            }.padding(10).background(Theme.background, in: RoundedRectangle(cornerRadius: 8)).padding(.horizontal, 18).padding(.bottom, 14)

            Rectangle().fill(Theme.line).frame(height: 1)
            if store.visibleSubtitles.isEmpty {
                Spacer()
                VStack(spacing: 16) {
                    Image(systemName: "text.bubble").font(.system(size: 32, weight: .light)).foregroundStyle(Theme.muted.opacity(0.6))
                    Text(store.busyID == store.selectedID ? "正在等待第一段字幕" : "每一句话，都在这里")
                        .font(.system(size: 13, weight: .medium))
                    Text(store.busyID == store.selectedID ? "模型加载完成后会逐段显示结果。" : "生成字幕后，可以搜索、跳转和编辑。\n也可以导入已有的 SRT 或 VTT。")
                        .font(.system(size: 11)).multilineTextAlignment(.center).lineSpacing(5).foregroundStyle(Theme.muted)
                    if !store.busy {
                        Button("导入已有字幕") { store.importSubtitles() }.buttonStyle(QuietButtonStyle()).font(.system(size: 11))
                    }
                }.frame(maxWidth: .infinity).padding(20)
                Spacer()
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(filtered) { subtitle in
                                subtitleRow(subtitle)
                                    .id(subtitle.id)
                            }
                            if filtered.isEmpty {
                                Text("没有找到「\(store.search)」").font(.system(size: 12)).foregroundStyle(Theme.muted).padding(30)
                            }
                        }.padding(12)
                    }
                    .onChange(of: store.activeSubtitle?.id) { _, id in
                        guard store.followPlayback, store.search.isEmpty, let id else { return }
                        withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
                    }
                }
                HStack(spacing: 6) {
                    Image(systemName: store.busyID == store.selectedID ? "waveform" : "checkmark.circle")
                    Text(store.busyID == store.selectedID ? "正在生成 · 结果会继续更新" : "已保存到本机 · 双击文字编辑")
                }.font(.system(size: 10)).foregroundStyle(Theme.muted).padding(16)
            }
        }.background(Theme.panel)
    }

    private func subtitleRow(_ subtitle: Subtitle) -> some View {
        let active = store.activeSubtitle?.id == subtitle.id
        return HStack(alignment: .top, spacing: 12) {
            Button { store.seek(subtitle.start) } label: {
                Text(SubtitleCodec.clock(subtitle.start)).font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(active ? Theme.accent : Theme.muted).padding(.top, 3)
            }.buttonStyle(.plain).help("跳转到 \(SubtitleCodec.clock(subtitle.start))")
            Text(subtitle.text).font(.system(size: 13)).lineSpacing(6)
                .foregroundStyle(active ? Color.white : Color.white.opacity(0.7))
                .frame(maxWidth: .infinity, alignment: .leading)
                .onTapGesture(count: 2) {
                    if store.busyID != store.selectedID { selectedSubtitle = subtitle }
                }
                .onTapGesture { store.seek(subtitle.start) }
            Button {
                selectedSubtitle = subtitle
            } label: { Image(systemName: "pencil").font(.system(size: 10)).foregroundStyle(Theme.muted) }
                .buttonStyle(.plain).disabled(store.busyID == store.selectedID).help("编辑字幕")
        }
        .padding(.vertical, 14).padding(.horizontal, 12)
        .background(active ? Theme.accent.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .overlay(alignment: .leading) {
            if active { RoundedRectangle(cornerRadius: 2).fill(Theme.accent).frame(width: 2).padding(.vertical, 12) }
        }
        .contextMenu {
            Button("从这里播放") { store.seek(subtitle.start); store.player.play() }
            Button("编辑字幕") { selectedSubtitle = subtitle }.disabled(store.busyID == store.selectedID)
            Button("复制文字") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(subtitle.text, forType: .string) }
        }
    }
}

struct SubtitleEditor: View {
    @Environment(\.dismiss) var dismiss
    @State var subtitle: Subtitle
    let onSave: (Subtitle) -> Void
    var valid: Bool { subtitle.start >= 0 && subtitle.end > subtitle.start && !subtitle.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("编辑这句字幕").font(.system(size: 20, weight: .semibold))
            HStack(spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("开始时间 / 秒").font(.caption).foregroundStyle(Theme.muted)
                    TextField("开始", value: $subtitle.start, format: .number.precision(.fractionLength(2))).textFieldStyle(.roundedBorder)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("结束时间 / 秒").font(.caption).foregroundStyle(Theme.muted)
                    TextField("结束", value: $subtitle.end, format: .number.precision(.fractionLength(2))).textFieldStyle(.roundedBorder)
                }
            }
            TextEditor(text: $subtitle.text).font(.system(size: 15)).scrollContentBackground(.hidden)
                .padding(10).frame(height: 140).background(Theme.background, in: RoundedRectangle(cornerRadius: 8))
            if !valid { Text("文字不能为空，结束时间必须晚于开始时间。").font(.caption).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(QuietButtonStyle())
                Button("保存修改") { onSave(subtitle); dismiss() }
                    .keyboardShortcut(.defaultAction).buttonStyle(PrimaryButtonStyle()).disabled(!valid)
            }
        }.padding(28).frame(width: 480).background(Theme.panel)
    }
}
