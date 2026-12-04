import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class WritingStore: ObservableObject {
    @Published var input = ""
    @Published var output = ""
    @Published var action = "摘要"
    @Published var busy = false
    @Published var status = ""
    @Published var error: String?
    @Published var ready = LanguageEngine.ready
    private var task: Task<Void, Never>?
    let engine = LanguageEngine()
    private let file = AppPaths.support.appendingPathComponent("writing.json")
    let actions = ["摘要", "待办", "润色", "译成英文", "译成中文"]
    init() {
        if let data = try? Data(contentsOf: file),
           let content = try? JSONDecoder().decode([String: String].self, from: data) {
            input = content["input"] ?? ""; output = content["output"] ?? ""
        }
    }
    func run() {
        guard !busy, !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let instructions = [
            "摘要": "用中文总结核心观点，列出关键事实。若材料有时间标记，保留对应时间方便回看。",
            "待办": "提取明确的待办事项、负责人和截止日期。原文没有的信息写“未提及”。没有待办就说明没有明确待办。",
            "润色": "润色以下文字，使表达清晰自然，保留原意和全部事实。",
            "译成英文": "把材料完整翻译成自然的英文，保留段落与专有名词。",
            "译成中文": "把材料完整翻译成自然的中文，保留段落与专有名词。"
        ]
        let source = input
        let instruction = instructions[action]!
        busy = true
        output = ""
        task = Task {
            defer { busy = false; save(); task = nil }
            do {
                output = try await engine.process(text: source, instruction: instruction,
                    status: { [weak self] value in Task { @MainActor in self?.status = value } },
                    update: { [weak self] value in Task { @MainActor in self?.output = value } })
                status = "已完成 · 结果已保存到本机"
            } catch is CancellationError { status = "已停止，已生成内容已保留" }
            catch { self.error = error.localizedDescription; status = "生成失败" }
        }
    }
    func cancel() { task?.cancel() }
    func save() {
        do { try JSONEncoder().encode(["input": input, "output": output]).write(to: file, options: .atomic) }
        catch { self.error = "保存文字失败：\(error.localizedDescription)" }
    }
    func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "整理结果.txt"
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try output.write(to: url, atomically: true, encoding: .utf8) }
        catch { self.error = error.localizedDescription }
    }
}

struct WritingView: View {
    @EnvironmentObject var studio: StudioStore
    @ObservedObject var writing: WritingStore
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack {
                VStack(alignment: .leading, spacing: 8) {
                    Text("把内容，整理成下一步。").font(.system(size: 28, weight: .semibold))
                    Text("从视频字幕提炼重点，或贴入一段需要整理的文字。").font(.system(size: 12)).foregroundStyle(Theme.muted)
                }
                Spacer()
                if !(studio.project?.subtitles.isEmpty ?? true) {
                    Button("导入当前视频字幕") {
                        writing.input = studio.project!.subtitles.map { "[\(SubtitleCodec.clock($0.start))] \($0.text)" }.joined(separator: "\n")
                        writing.save()
                    }.buttonStyle(QuietButtonStyle()).disabled(writing.busy)
                }
            }
            HStack(spacing: 8) {
                ForEach(writing.actions, id: \.self) { action in
                    Button { writing.action = action } label: {
                        Text(action).font(.system(size: 12, weight: .medium)).padding(.horizontal, 15).padding(.vertical, 9)
                            .foregroundStyle(writing.action == action ? Theme.background : Color.white.opacity(0.7))
                            .background(writing.action == action ? Theme.accent : Theme.panel, in: Capsule())
                    }.buttonStyle(.plain).disabled(writing.busy)
                }
                Spacer()
                if writing.busy {
                    Button("停止") { writing.cancel() }.buttonStyle(QuietButtonStyle())
                } else {
                    Button("开始整理") { writing.run() }.buttonStyle(PrimaryButtonStyle())
                        .disabled(!writing.ready || writing.input.isEmpty)
                }
            }
            HSplitView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("原始内容").font(.system(size: 12, weight: .semibold))
                        Spacer()
                        Text("\(writing.input.count) 字").font(.system(size: 10)).foregroundStyle(Theme.muted)
                    }
                    TextEditor(text: $writing.input).font(.system(size: 14)).lineSpacing(6)
                        .scrollContentBackground(.hidden).disabled(writing.busy)
                        .accessibilityLabel("待整理的文字")
                }.padding(18).frame(minWidth: 280).background(Theme.panel, in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("整理结果").font(.system(size: 12, weight: .semibold))
                        Spacer()
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(writing.output, forType: .string)
                        } label: { Image(systemName: "doc.on.doc") }.buttonStyle(.plain).disabled(writing.output.isEmpty).help("复制结果")
                        Button { writing.export() } label: { Image(systemName: "square.and.arrow.up") }.buttonStyle(.plain).disabled(writing.output.isEmpty)
                    }
                    if writing.output.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: "text.alignleft").font(.system(size: 30, weight: .light))
                            Text(writing.busy ? writing.status : "整理好的内容会出现在这里")
                                .font(.system(size: 12)).multilineTextAlignment(.center)
                        }.foregroundStyle(Theme.muted).frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        TextEditor(text: $writing.output).font(.system(size: 14)).lineSpacing(6)
                            .scrollContentBackground(.hidden).disabled(writing.busy).accessibilityLabel("整理结果")
                    }
                }.padding(18).frame(minWidth: 280).background(Theme.panel, in: RoundedRectangle(cornerRadius: 10))
            }
            HStack(spacing: 8) {
                if writing.busy { ProgressView().controlSize(.mini) } else { Image(systemName: "cpu") }
                Text(writing.ready ? (writing.status.isEmpty ? "Qwen3-8B · 本地整理" : writing.status) : "文字模型正在准备中")
                Spacer()
                Text("长内容会分段处理并保留每段结果")
            }.font(.system(size: 10)).foregroundStyle(Theme.muted)
        }.padding(32)
            .onDisappear { writing.save() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in writing.save() }
            .task {
                while !Task.isCancelled {
                    writing.ready = LanguageEngine.ready
                    try? await Task.sleep(for: .seconds(4))
                }
            }
            .alert("文字整理", isPresented: Binding(get: { writing.error != nil }, set: { if !$0 { writing.error = nil } })) {
                Button("知道了") { writing.error = nil }
            } message: { Text(writing.error ?? "") }
    }
}
