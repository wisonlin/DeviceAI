import SwiftUI
import AVFoundation

struct PhoneSpeech: View {
    @EnvironmentObject private var store: MobileStore
    @FocusState private var focused: Bool
    @State private var selected: SpeechClip?
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("把文字，变成一段声音。").font(.title2.bold()).foregroundStyle(PhoneStyle.ink)
                    Text("给短视频写旁白，或把已有字幕生成语音。普通话与英文在手机本地合成，音频会保存。").font(.subheadline).foregroundStyle(.secondary)
                    if store.projects.contains(where: { !$0.subtitles.isEmpty }) {
                        Menu {
                            ForEach(store.projects.filter { !$0.subtitles.isEmpty }) { project in
                                Button("\(project.name) · 原文") { store.speechInput = project.subtitles.map(\.text).joined(separator: "\n"); store.saveSpeechDraft() }
                                if project.subtitles.contains(where: { $0.chinese != nil }) {
                                    Button("\(project.name) · 中文译文") { store.speechInput = project.subtitles.map { $0.chinese ?? $0.text }.joined(separator: "\n"); store.saveSpeechDraft() }
                                }
                            }
                        } label: { Label("从视频字幕导入", systemImage: "captions.bubble") }.disabled(store.busy != nil)
                    }
                    TextField("输入想朗读的文字…", text: $store.speechInput, axis: .vertical).lineLimit(5...10)
                        .focused($focused).padding(16).background(.white, in: RoundedRectangle(cornerRadius: 18))
                        .disabled(store.busy == "配音").accessibilityIdentifier("speechInput")
                    HStack {
                        Button("试一段中文") { store.speechVoice = .chineseFemale; store.speechInput = "你好，欢迎使用随身 AI。输入一段文字，就能在手机上生成配音。" }
                        Button("English") { store.speechVoice = .englishFemale; store.speechInput = "Hello! Turn your ideas into a voice, right here on your phone." }
                        Spacer()
                        Text("\(store.speechInput.count)/2000").font(.caption).foregroundStyle(store.speechInput.count > 2000 ? .red : .secondary)
                    }.font(.caption).disabled(store.busy != nil)
                    Picker("音色", selection: $store.speechVoice) {
                        ForEach(SpeechVoice.allCases) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented).disabled(store.busy != nil).accessibilityIdentifier("speechVoice")
                    HStack {
                        Text("语速").font(.subheadline)
                        Slider(value: $store.speechSpeed, in: 0.75...1.5, step: 0.05).accessibilityLabel("语速")
                        Text(String(format: "%.2f×", store.speechSpeed)).font(.caption.monospacedDigit()).frame(width: 50)
                    }.disabled(store.busy != nil)
                    Button {
                        focused = false; store.generateSpeech()
                    } label: {
                        Label("生成配音", systemImage: "waveform").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 10)
                    }.buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled(store.busy != nil || store.speechInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.speechInput.count > 2000)
                        .accessibilityIdentifier("generateSpeech")
                    TaskProgressCard()
                    if let clip = store.latestSpeech {
                        SpeechAudioCard(clip: clip).id(clip.id).accessibilityIdentifier("latestSpeech")
                    }
                    if !store.speechClips.isEmpty {
                        Text("保存的配音").font(.headline)
                        ForEach(store.speechClips) { clip in
                            Button { selected = clip } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "play.circle.fill").font(.title2)
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(clip.text).lineLimit(2).font(.subheadline).foregroundStyle(PhoneStyle.ink)
                                        Text("\(clip.voice.title) · \(SubtitleCodec.clock(clip.duration))").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer(); Image(systemName: "chevron.right").font(.caption)
                                }.padding(16).background(.white, in: RoundedRectangle(cornerRadius: 16))
                            }.buttonStyle(.plain).accessibilityIdentifier("speechHistoryItem")
                        }
                    }
                    Text("Kokoro 中文增强版 · 本地 Core ML。合成音频并非真人录音；多音字、专名和数字读法请试听核对。字幕导入用于朗读，不会自动对齐或替换原视频音轨。")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(20)
            }.background(PhoneStyle.canvas).navigationTitle("文字配音")
                .toolbar {
                    ModelToolbar()
                    ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("完成") { focused = false } }
                }
                .onDisappear { store.saveSpeechDraft() }
                .sheet(item: $selected) { clip in
                    NavigationStack {
                        ScrollView { SpeechAudioCard(clip: clip).padding(20) }.background(PhoneStyle.canvas).navigationTitle("已保存的配音")
                            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { selected = nil } } }
                    }
                }
        }
    }
}

struct SpeechAudioCard: View {
    let clip: SpeechClip
    @State private var player: AVAudioPlayer?
    @State private var playing = false
    @State private var time = 0.0
    @State private var playbackError: String?
    private let timer = Timer.publish(every: 0.2, on: .main, in: .common).autoconnect()
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(clip.text).font(.subheadline).lineSpacing(4).textSelection(.enabled)
            HStack {
                Button {
                    do {
                        if player == nil { player = try AVAudioPlayer(contentsOf: clip.url) }
                        if playing { player?.pause() }
                        else {
                            try AVAudioSession.sharedInstance().setActive(true)
                            guard player?.play() == true else { throw DeviceAIError.message("无法播放这段音频") }
                        }
                        playing.toggle()
                    } catch { playbackError = error.localizedDescription }
                } label: { Image(systemName: playing ? "pause.circle.fill" : "play.circle.fill").font(.largeTitle) }
                    .accessibilityLabel(playing ? "暂停配音" : "播放配音")
                Slider(value: Binding(get: { time }, set: { time = $0; player?.currentTime = $0 }), in: 0...max(0.01, clip.duration)).accessibilityLabel("配音播放进度")
                Text(SubtitleCodec.clock(time) + " / " + SubtitleCodec.clock(clip.duration)).font(.caption.monospacedDigit())
            }
            HStack {
                Text(clip.voice.title).font(.caption).foregroundStyle(.secondary)
                Spacer()
                ShareLink(item: clip.url) { Label("导出 WAV", systemImage: "square.and.arrow.up") }.font(.subheadline)
            }
            if let playbackError { Text(playbackError).font(.caption).foregroundStyle(.red) }
        }.padding(18).background(.white, in: RoundedRectangle(cornerRadius: 18))
            .onReceive(timer) { _ in
                if let player { time = player.currentTime; playing = player.isPlaying }
            }
            .onDisappear { player?.stop(); playing = false }
    }
}
