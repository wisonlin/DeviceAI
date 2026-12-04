import SwiftUI
import AVKit
import UniformTypeIdentifiers

enum StudioPage: String, CaseIterable {
    case video = "视频工作台"
    case photos = "图库搜索"
    case writing = "内容整理"
    case creation = "图像创作"
    case library = "字幕资料库"
    case models = "本地模型"
    var icon: String {
        switch self {
        case .video: return "play.rectangle"
        case .photos: return "photo.on.rectangle.angled"
        case .writing: return "text.badge.star"
        case .creation: return "sparkles.rectangle.stack"
        case .library: return "text.magnifyingglass"
        case .models: return "cpu"
        }
    }
}

@MainActor
final class StudioStore: ObservableObject {
    @Published var page: StudioPage = .video
    @Published var projects: [VideoProject] = []
    @Published var selectedID: UUID?
    @Published var player = AVPlayer()
    @Published var currentTime: Double = 0
    @Published var isPlaying = false
    @Published var busyID: UUID?
    @Published var status = ""
    @Published var partial: [Subtitle] = []
    @Published var error: String?
    @Published var notice: String?
    @Published var subtitlesVisible = true
    @Published var subtitleSize: Double = 23
    @Published var followPlayback = true
    @Published var modelReady = false
    @Published var modelFolder: URL
    @Published var search = ""
    @Published var jobStartedAt: Date?
    @Published var previousSubtitles: [UUID: [Subtitle]] = [:]
    let speech = SpeechEngine()
    private var job: Task<Void, Never>?
    private var ticker: Any?
    private var modelTimer: Timer?
    private var saveTask: Task<Void, Never>?

    init() {
        let custom = UserDefaults.standard.string(forKey: "whisperModelFolder")
        modelFolder = custom.map { URL(fileURLWithPath: $0) } ?? AppPaths.whisper
        do {
            try AppPaths.prepare()
            if FileManager.default.fileExists(atPath: AppPaths.projects.path) {
                projects = try JSONDecoder().decode([VideoProject].self, from: Data(contentsOf: AppPaths.projects))
            }
        } catch { self.error = "无法读取项目资料：\(error.localizedDescription)" }
        refreshModel()
        ticker = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.12, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                self.currentTime = time.seconds.isFinite ? time.seconds : 0
                self.isPlaying = self.player.timeControlStatus == .playing
            }
        }
        modelTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshModel() }
        }
    }

    var project: VideoProject? { projects.first { $0.id == selectedID } }
    var busy: Bool { busyID != nil }
    var visibleSubtitles: [Subtitle] {
        guard let project else { return [] }
        if busyID == project.id && project.subtitles.isEmpty { return partial }
        return project.subtitles
    }
    var activeSubtitle: Subtitle? {
        visibleSubtitles.first { currentTime >= $0.start && currentTime < $0.end }
    }
    var completedCount: Int { projects.filter { !$0.subtitles.isEmpty }.count }
    var totalSubtitleCount: Int { projects.reduce(0) { $0 + $1.subtitles.count } }
    var progress: Double? {
        guard let p = projects.first(where: { $0.id == busyID }), p.duration > 0,
              let last = partial.last else { return nil }
        return min(0.99, last.end / p.duration)
    }

    func refreshModel() { modelReady = AppPaths.whisperReady(at: modelFolder) }

    func chooseVideo() {
        let panel = NSOpenPanel()
        panel.title = "选择视频或音频"
        panel.prompt = "打开"
        panel.allowedContentTypes = [.movie, .video, .audio]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openMedia(url)
    }

    func openMedia(_ url: URL, initialSubtitles: [Subtitle] = []) {
        guard url.isFileURL else { return }
        Task {
            do {
                let asset = AVURLAsset(url: url)
                let tracks = try await asset.loadTracks(withMediaType: .audio)
                let videoTracks = try await asset.loadTracks(withMediaType: .video)
                guard !tracks.isEmpty || !videoTracks.isEmpty else {
                    throw DeviceAIError.message("这个文件无法播放，请选择 MP4、MOV、M4A、MP3 或 WAV 等媒体文件。")
                }
                let time = try await asset.load(.duration).seconds
                guard time.isFinite, time > 0 else { throw DeviceAIError.message("无法读取文件时长") }
                if let existing = projects.first(where: { $0.path == url.path }) {
                    select(existing)
                    return
                }
                var project = VideoProject(name: url.deletingPathExtension().lastPathComponent, path: url.path, duration: time)
                if !initialSubtitles.isEmpty {
                    project.subtitles = initialSubtitles
                    project.model = "示例字幕 · Whisper large-v3"
                }
                project.bookmark = try? url.bookmarkData(options: .minimalBookmark)
                projects.insert(project, at: 0)
                save()
                select(project)
            } catch { self.error = error.localizedDescription }
        }
    }

    func select(_ project: VideoProject, at time: Double? = nil) {
        var url = URL(fileURLWithPath: project.path)
        if let bookmark = project.bookmark {
            var stale = false
            if let resolved = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI], bookmarkDataIsStale: &stale) { url = resolved }
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            error = "找不到原视频「\(project.name)」。它可能已被移动。请通过「文件 → 重新关联视频」选择新的位置，已有字幕会保留。"
            selectedID = project.id
            player.replaceCurrentItem(with: nil)
            currentTime = 0
            page = .video
            return
        }
        player.pause()
        selectedID = project.id
        page = .video
        currentTime = 0
        search = ""
        player.replaceCurrentItem(with: AVPlayerItem(url: url))
        if let index = projects.firstIndex(where: { $0.id == project.id }), projects[index].path != url.path {
            projects[index].path = url.path
            save()
        }
        if let time { seek(time) }
    }

    func relink() {
        guard let id = selectedID, busyID != id else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .audio]
        panel.message = "选择与已有字幕对应的原始媒体文件"
        guard panel.runModal() == .OK, let url = panel.url,
              let index = projects.firstIndex(where: { $0.id == id }) else { return }
        projects[index].path = url.path
        projects[index].bookmark = try? url.bookmarkData(options: .minimalBookmark)
        save()
        select(projects[index])
    }

    func seek(_ time: Double) {
        player.seek(to: CMTime(seconds: max(0, time), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = time
    }

    func togglePlayback() {
        if player.timeControlStatus == .playing { player.pause() } else { player.play() }
    }

    func updateLanguage(_ language: String) {
        guard let index = projects.firstIndex(where: { $0.id == selectedID }) else { return }
        projects[index].language = language
        save()
    }

    func transcribe() {
        guard let project, !busy else { return }
        guard modelReady else { page = .models; return }
        guard FileManager.default.fileExists(atPath: project.path) else {
            error = "原始媒体文件不存在，请先重新关联视频。"
            return
        }
        busyID = project.id
        partial = []
        status = "准备转写"
        jobStartedAt = Date()
        let folder = modelFolder
        job = Task {
            defer {
                busyID = nil
                partial = []
                jobStartedAt = nil
                job = nil
            }
            do {
                let result = try await speech.transcribe(
                    url: URL(fileURLWithPath: project.path),
                    modelFolder: folder,
                    language: project.language == "auto" ? nil : project.language,
                    onStatus: { [weak self] value in
                        Task { @MainActor in self?.status = value }
                    },
                    onSegments: { [weak self] segments in
                        Task { @MainActor in
                            guard let self, self.busyID == project.id else { return }
                            for segment in segments {
                                if !self.partial.contains(where: { abs($0.start - segment.start) < 0.01 && $0.text == segment.text }) {
                                    self.partial.append(segment)
                                }
                            }
                            self.partial.sort { $0.start < $1.start }
                        }
                    }
                )
                try Task.checkCancellation()
                guard !result.isEmpty else {
                    throw DeviceAIError.message("没有识别到语音。请确认视频中有清晰的人声，或手动选择音频语言后重试。")
                }
                guard let index = projects.firstIndex(where: { $0.id == project.id }) else { return }
                previousSubtitles[project.id] = projects[index].subtitles
                projects[index].subtitles = result
                projects[index].model = "\(AppPaths.whisperDisplayName) · 自行转换 INT8"
                projects[index].transcriptionDate = Date()
                save()
                notice = "已生成 \(result.count) 条字幕，修改会自动保存"
            } catch is CancellationError {
                notice = "已取消生成，原有字幕已保留"
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func cancel() {
        status = "正在停止，原有字幕会保留"
        job?.cancel()
    }

    func updateSubtitle(_ subtitle: Subtitle) {
        guard let i = projects.firstIndex(where: { $0.id == selectedID }),
              let j = projects[i].subtitles.firstIndex(where: { $0.id == subtitle.id }) else { return }
        guard subtitle.start.isFinite, subtitle.end.isFinite, subtitle.start >= 0,
              subtitle.end > subtitle.start else { return }
        projects[i].subtitles[j] = subtitle
        projects[i].subtitles = SubtitleCodec.ordered(projects[i].subtitles)
        scheduleSave()
    }

    func restoreSubtitles() {
        guard let id = selectedID, let old = previousSubtitles[id],
              let i = projects.firstIndex(where: { $0.id == id }), !busy else { return }
        previousSubtitles[id] = projects[i].subtitles
        projects[i].subtitles = old
        save()
    }

    func importSubtitles() {
        guard let id = selectedID, !busy else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "srt") ?? .plainText, UTType(filenameExtension: "vtt") ?? .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let subtitles = SubtitleCodec.parse(try String(contentsOf: url, encoding: .utf8))
            guard !subtitles.isEmpty else { throw DeviceAIError.message("没有找到有效的字幕时间轴，请选择 UTF-8 编码的 SRT 或 VTT 文件。") }
            guard let i = projects.firstIndex(where: { $0.id == id }) else { return }
            previousSubtitles[id] = projects[i].subtitles
            projects[i].subtitles = subtitles
            projects[i].model = "导入字幕"
            save()
        } catch { self.error = error.localizedDescription }
    }

    func export(_ format: String) {
        guard let project, !project.subtitles.isEmpty else { return }
        let panel = NSSavePanel()
        panel.title = "导出\(format.uppercased())"
        panel.nameFieldStringValue = project.name + "." + format
        panel.allowedContentTypes = [UTType(filenameExtension: format) ?? .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let text: String
        switch format {
        case "vtt": text = SubtitleCodec.vtt(project.subtitles)
        case "txt": text = project.subtitles.map(\.text).joined(separator: "\n")
        default: text = SubtitleCodec.srt(project.subtitles)
        }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            notice = "已导出 \(url.lastPathComponent)"
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch { self.error = "导出失败：\(error.localizedDescription)" }
    }

    func chooseModel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "选择包含 AudioEncoder、TextDecoder、MelSpectrogram、tokenizer 和 conversion.json 的模型目录"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        guard AppPaths.whisperReady(at: folder) else {
            error = "这个目录的模型或分词器不完整，请选择转换完成后的模型目录。"
            return
        }
        modelFolder = folder
        UserDefaults.standard.set(folder.path, forKey: "whisperModelFolder")
        refreshModel()
    }

    func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            save()
        }
    }

    func save() {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(projects).write(to: AppPaths.projects, options: .atomic)
        } catch { self.error = "保存失败：\(error.localizedDescription)" }
    }
}
