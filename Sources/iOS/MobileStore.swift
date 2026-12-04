import SwiftUI
import AVFoundation
import PhotosUI
import Photos
import UniformTypeIdentifiers
import OSLog

struct ImportedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { value in
            SentTransferredFile(value.url)
        } importing: { received in
            let target = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension)
            try FileManager.default.copyItem(at: received.file, to: target)
            return ImportedMovie(url: target)
        }
    }
}

struct LocalPhoto: Codable, Identifiable {
    var id = UUID()
    var file: String
    var embedding: [Float]?
    var created = Date()
    var embeddingModel: String? = nil
    var capture: PhotoCaptureMetadata? = nil
    var hasCurrentEmbedding: Bool { embedding != nil && embeddingModel == ImageSearchEngine.indexVersion && embedding?.count == ImageSearchEngine.embeddingDimension }
    var url: URL { MobileStore.photoFolder.appendingPathComponent(file) }
}

struct ShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct PhotoSearchTiming {
    var parsingSeconds: Double?
    var firstResultsSeconds: Double?
    var completeSeconds: Double?
    var didUseLanguageModel = false
}

@MainActor
final class MobileStore: ObservableObject {
    @Published var tab = 0
    @Published var videoPath: [UUID] = []
    @Published var projects: [VideoProject] = []
    @Published var selectedID: UUID?
    @Published var currentTime: Double = 0
    @Published var isPlaying = false
    @Published var error: String?
    @Published var notice: String?
    @Published var share: ShareItem?
    @Published var showModels = false
    @Published var importing = false
    @Published var receivingMedia = false
    @Published var processingProjectID: UUID?
    @Published var busy: String?
    @Published var status = "" { didSet { syncBackgroundProgress() } }
    @Published var fraction: Double? { didSet { syncBackgroundProgress() } }
    @Published var progressStage = "" { didSet { syncBackgroundProgress() } }
    @Published var partial: [Subtitle] = []
    @Published var photos: [LocalPhoto] = []
    @Published var photoScores: [UUID: Float] = [:]
    @Published var photoQuery = ""
    @Published var hasPhotoResults = false
    @Published private(set) var photoSource: PhotoSearchSource = .added
    @Published private(set) var photoPlan: PhotoSearchPlan?
    @Published private(set) var albumPhotoResults: [AlbumPhotoMatch] = []
    @Published private(set) var albumSearchProgress: AlbumIndexProgress?
    @Published private(set) var albumIndexProgress: AlbumIndexProgress?
    @Published private(set) var albumPreparing = false
    @Published private(set) var albumRefining = false
    @Published private(set) var albumPreparationPaused = false
    @Published private(set) var albumIndexIssue: String?
    @Published private(set) var albumHasLimitedAccess = false
    @Published private(set) var photoSearchMessage: String?
    private(set) var photoSearchTiming = PhotoSearchTiming()
    @Published var writingInput = ""
    @Published var writingOutput = ""
    @Published var speechInput = ""
    @Published var speechVoice: SpeechVoice = .chineseFemale
    @Published var speechSpeed: Float = 1
    @Published var speechClips: [SpeechClip] = []
    @Published var latestSpeech: SpeechClip?
    @Published var recipes: [ImageRecipe] = []
    @Published var latestImage: ImageRecipe?
    @Published private(set) var pendingImage: PendingImageGeneration?
    @Published var canUndo = false
    let player = AVPlayer()
    nonisolated static var mediaFolder: URL { AppPaths.support.appendingPathComponent("Media") }
    nonisolated static var photoFolder: URL { AppPaths.support.appendingPathComponent("Photos") }
    @Published var backgroundMessage = ""
    @Published private(set) var backgroundCanContinue = false
    @Published private(set) var pendingTranscriptions: [UUID: SavedTranscription] = [:]
    private let checkpointStore = SpeechCheckpointStore()
    private let backgroundProvider: InferenceBackgroundProvider?
    private var interruptedInBackground = false
    private var translationChain = false
    private lazy var backgroundExecution = BackgroundInference(provider: backgroundProvider) { [weak self] state in
        self?.backgroundMessage = Self.backgroundMessage(for: state)
        self?.backgroundCanContinue = state == .continued
    }
    private var ticker: Any?
    private var job: Task<Void, Never>?
    private var oldSubtitles: [UUID: [Subtitle]] = [:]
    private let fastSpeech = SenseVoiceEngine()
    private let language = LanguageEngine()
    private let translator = TranslationEngine()
    private let imageSearch = ImageSearchEngine()
    private let photoQueryModel = PhotoQueryEngine()
    private let photoMetadata = PhotoMetadataStore()
    private lazy var albumIndex = AlbumPhotoIndex(cache: AlbumEmbeddingCache(folder: albumIndexDirectory), engine: imageSearch)
    private let albumIndexDirectory: URL
    private let automaticallyPrepareAlbum: Bool
    private let albumIndexPacing: Duration?
    private let albumIndexLog = Logger(subsystem: "studio.deviceai.iphone", category: "album-index")
    private var photoWarmup: Task<Void, Never>?
    private var albumPreparation: Task<Void, Never>?
    private var albumRefinement: Task<Void, Never>?
    private var albumNeedsPreparation = true
    private var photoSceneIsActive = false
    private var photoTabIsVisible = false
    private var albumAuthorization: PHAuthorizationStatus?
    private var albumMemoryPressure = false
    private var albumChangeObserver: PhotoAlbumChangeObserver?
    private var lastParsedPhotoQuery: (text: String, fields: PhotoQueryFields)?
    private var photoResultGeneration = UUID()
    private let generator = ImageGenerationEngine()
    private let stickerGenerator = PinholeEngine()
    private let speechGenerator = TextToSpeechEngine()
    private struct SpeechDraft: Codable { let text: String; let voice: SpeechVoice; let speed: Float }

    #if DEBUG && targetEnvironment(simulator)
    private var albumPreparationPasses = 0
    var albumLifecycleTestSnapshot: String {
        let progress = albumIndexProgress
        return [String(tab), String(albumPreparationPasses), String(progress?.indexed ?? 0),
                String(progress?.total ?? 0), albumPreparing ? "running" : "idle", busy ?? "idle",
                albumTestAuthorization].joined(separator: "|")
    }

    private var albumTestAuthorization: String {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .notDetermined: return "undetermined"
        case .denied, .restricted: return "unavailable"
        case .limited: return "limited"
        case .authorized: return "authorized"
        @unknown default: return "unavailable"
        }
    }
    #endif

    func saveSpeechDraft() {
        do {
            let draft = SpeechDraft(text: speechInput, voice: speechVoice, speed: speechSpeed)
            try JSONEncoder().encode(draft).write(to: AppPaths.support.appendingPathComponent("speech-draft.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch { self.error = "保存配音草稿失败：" + error.localizedDescription }
    }

    func generateSpeech() {
        guard busy == nil else { return }
        let text = speechInput; let voice = speechVoice; let speed = speechSpeed
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.count <= 2000 else { error = "请输入 1～2000 个字的配音内容"; return }
        saveSpeechDraft()
        guard error == nil else { return }
        player.pause(); busy = "配音"; fraction = 0; progressStage = "生成语音"; status = "准备配音"
        startJob(title: "生成本地配音") { [self] in
            defer { finishJob() }
            do {
                await unloadModels()
                let result = try await speechGenerator.synthesize(text: text, voice: voice, speed: speed) { [weak self] progress, message in
                    Task { @MainActor in self?.fraction = progress; self?.status = message }
                }
                latestSpeech = result.clip; speechClips = TextToSpeechEngine.history()
                notice = result.cached ? "已读取保存的配音，无需重新生成" : "配音已保存，可以试听或导出"
            } catch is CancellationError { notice = "配音已停止，文字草稿已保存" }
            catch { self.error = error.localizedDescription }
            await speechGenerator.unload()
        }
    }

    init(backgroundProvider: InferenceBackgroundProvider? = nil,
         albumIndexDirectory: URL = AlbumEmbeddingCache.directory, automaticallyPrepareAlbum: Bool = true,
         albumIndexPacing: Duration? = nil) {
        self.backgroundProvider = backgroundProvider
        self.albumIndexDirectory = albumIndexDirectory
        self.automaticallyPrepareAlbum = automaticallyPrepareAlbum
        self.albumIndexPacing = albumIndexPacing
        do {
            try AppPaths.prepare()
            for path in [Self.mediaFolder, Self.photoFolder, ImageGenerationEngine.gallery] {
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            }
            if FileManager.default.fileExists(atPath: AppPaths.projects.path) {
                projects = try JSONDecoder().decode([VideoProject].self, from: Data(contentsOf: AppPaths.projects))
            }
            for project in projects {
                if let saved = checkpointStore.read(project.id), saved.matches(project) {
                    pendingTranscriptions[project.id] = saved
                }
            }
            let photoIndex = Self.photoFolder.appendingPathComponent("index.json")
            if FileManager.default.fileExists(atPath: photoIndex.path) {
                photos = try JSONDecoder().decode([LocalPhoto].self, from: Data(contentsOf: photoIndex))
                var migrated = false
                for i in photos.indices where photos[i].embedding != nil && !photos[i].hasCurrentEmbedding {
                    photos[i].embedding = nil; photos[i].embeddingModel = nil; migrated = true
                }
                if migrated { try JSONEncoder().encode(photos).write(to: photoIndex, options: .atomic) }
            }
            let writing = AppPaths.support.appendingPathComponent("writing.json")
            if let data = try? Data(contentsOf: writing),
               let saved = try? JSONDecoder().decode([String: String].self, from: data) {
                writingInput = saved["input"] ?? ""; writingOutput = saved["output"] ?? ""
            }
            reloadRecipes()
            speechClips = TextToSpeechEngine.history()
            if let data = try? Data(contentsOf: AppPaths.support.appendingPathComponent("speech-draft.json")),
               let draft = try? JSONDecoder().decode(SpeechDraft.self, from: data) {
                speechInput = draft.text; speechVoice = draft.voice; speechSpeed = draft.speed
            }
            if let data = try? Data(contentsOf: PendingImageGeneration.file) {
                pendingImage = try? JSONDecoder().decode(PendingImageGeneration.self, from: data)
                if let pendingImage, recipes.contains(where: { $0.id == pendingImage.id }) { clearPendingImage() }
            }
        } catch { self.error = "读取资料失败：\(error.localizedDescription)" }
        ticker = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor in
                self?.currentTime = time.seconds.isFinite ? time.seconds : 0
                self?.isPlaying = self?.player.timeControlStatus == .playing
            }
        }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
    }

    var project: VideoProject? { projects.first { $0.id == selectedID } }
    var captions: [Subtitle] { project?.subtitles.isEmpty == true && busy == "字幕" && selectedID == processingProjectID ? partial : project?.subtitles ?? [] }
    var activeCaption: Subtitle? { captions.first { currentTime >= $0.start && currentTime < $0.end } }
    func captionText(_ caption: Subtitle) -> String { caption.displayed(project?.displayMode ?? .original) }
    func setSubtitleDisplay(_ mode: SubtitleDisplay) {
        guard let i = projects.firstIndex(where: { $0.id == selectedID }) else { return }
        projects[i].subtitleDisplay = mode; saveProjects()
    }
    func setTranslateAfterRecognition(_ enabled: Bool) {
        guard let i = projects.firstIndex(where: { $0.id == selectedID }) else { return }
        projects[i].translateAfterRecognition = enabled; saveProjects()
    }
    func setSpeechMode(_ mode: SpeechMode) {
        guard mode == .fast, busy == nil, let i = projects.firstIndex(where: { $0.id == selectedID }) else { return }
        projects[i].speechMode = mode; saveProjects()
    }
    var sortedPhotos: [LocalPhoto] {
        guard hasPhotoResults else { return photos }
        return photos.filter { photoScores[$0.id] != nil }.sorted {
            let left = photoScores[$0.id] ?? 0
            let right = photoScores[$1.id] ?? 0
            if left != right { return left > right }
            return ($0.capture?.capturedAt ?? $0.created) > ($1.capture?.capturedAt ?? $1.created)
        }
    }
    func mediaURL(_ project: VideoProject) -> URL { Self.mediaFolder.appendingPathComponent(project.path) }

    func importMedia(_ url: URL, name: String? = nil, subtitles: [Subtitle] = []) async {
        guard !importing else { return }
        importing = true
        defer { importing = false; preparePhotoWorkspace() }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        var copied: URL?
        do {
            let file = UUID().uuidString + "." + (url.pathExtension.isEmpty ? "mov" : url.pathExtension)
            let destination = Self.mediaFolder.appendingPathComponent(file)
            copied = destination
            let fingerprint = try await Task.detached(priority: .userInitiated) {
                try FileManager.default.copyItem(at: url, to: destination)
                return try MediaFingerprint.sha256(destination)
            }.value
            if subtitles.isEmpty {
                // Upgrade old projects lazily; compare bytes before hashing large videos.
                let bytes = try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize
                let legacy = projects.filter { $0.contentHash == nil }.map { ($0.id, mediaURL($0)) }
                for (id, existing) in legacy {
                    if (try? existing.resourceValues(forKeys: [.fileSizeKey]).fileSize) == bytes {
                        let hash = try await Task.detached { try MediaFingerprint.sha256(existing) }.value
                        if let index = projects.firstIndex(where: { $0.id == id }) { projects[index].contentHash = hash }
                    }
                }
                if let existing = projects.first(where: { $0.contentHash == fingerprint }) {
                    try FileManager.default.removeItem(at: destination)
                    try persistProjects()
                    open(existing)
                    notice = existing.subtitles.isEmpty ? "已打开已有视频" : "已读取保存的字幕，无需重新识别"
                    return
                }
            }
            let asset = AVURLAsset(url: destination)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: destination.path)
            let duration = try await asset.load(.duration).seconds
            let audio = try await asset.loadTracks(withMediaType: .audio)
            let video = try await asset.loadTracks(withMediaType: .video)
            guard duration.isFinite, duration > 0, !audio.isEmpty || !video.isEmpty else {
                throw DeviceAIError.message("无法播放这个文件，请选择 MP4、MOV 或音频文件。")
            }
            var project = VideoProject(name: name ?? url.deletingPathExtension().lastPathComponent,
                                       path: file, duration: duration, subtitles: subtitles)
            project.contentHash = fingerprint
            if let track = video.first {
                let size = try await track.load(.naturalSize)
                let transform = try await track.load(.preferredTransform)
                let rect = CGRect(origin: .zero, size: size).applying(transform)
                project.videoWidth = Double(abs(rect.width)); project.videoHeight = Double(abs(rect.height))
            }
            if !subtitles.isEmpty { project.model = "示例字幕 · Whisper large-v3-turbo 转写并校对" }
            projects.insert(project, at: 0)
            saveProjects()
            open(project)
        } catch {
            if let copied { try? FileManager.default.removeItem(at: copied) }
            self.error = error.localizedDescription
        }
    }

    func importPicker(_ item: PhotosPickerItem) async {
        guard !receivingMedia else { return }
        receivingMedia = true
        defer { receivingMedia = false }
        do {
            guard let movie = try await item.loadTransferable(type: ImportedMovie.self) else {
                throw DeviceAIError.message("未能从相册读取视频，请重试。")
            }
            defer { try? FileManager.default.removeItem(at: movie.url) }
            await importMedia(movie.url, name: "视频 · \(Date().formatted(date: .abbreviated, time: .shortened))")
        } catch { self.error = error.localizedDescription }
    }

    func loadDemo() async {
        if let existing = projects.first(where: { $0.name == "从视频到字幕" }) { open(existing); return }
        guard let url = Bundle.main.url(forResource: "Demo", withExtension: "mp4") else { return }
        let text = Bundle.main.url(forResource: "Demo", withExtension: "srt")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        await importMedia(url, name: "从视频到字幕", subtitles: SubtitleCodec.parse(text))
    }

    func open(_ project: VideoProject) {
        player.pause()
        selectedID = project.id
        currentTime = 0
        player.replaceCurrentItem(with: AVPlayerItem(url: mediaURL(project)))
        canUndo = oldSubtitles[project.id] != nil
        tab = 0
        videoPath = [project.id]
    }
    func seek(_ seconds: Double) {
        guard seconds.isFinite else { return }
        let time = max(0, min(seconds, project?.duration ?? seconds))
        player.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = time
    }
    func playPause() {
        if player.timeControlStatus == .playing { player.pause() }
        else {
            if currentTime >= (project?.duration ?? .infinity) - 0.15 { seek(0) }
            player.play()
        }
    }
    func setLanguage(_ value: String) {
        guard let i = projects.firstIndex(where: { $0.id == selectedID }) else { return }
        projects[i].language = value; saveProjects()
    }
    func renameProject(_ name: String) {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, let i = projects.firstIndex(where: { $0.id == selectedID }) else { return }
        projects[i].name = String(value.prefix(120)); saveProjects()
    }
    func delete(_ project: VideoProject) {
        guard busy == nil else { return }
        if selectedID == project.id { player.replaceCurrentItem(with: nil); selectedID = nil; videoPath = [] }
        projects.removeAll { $0.id == project.id }
        oldSubtitles[project.id] = nil
        try? checkpointStore.remove(project.id); pendingTranscriptions[project.id] = nil
        saveProjects()
        try? FileManager.default.removeItem(at: mediaURL(project))
    }

    var transcriptionResumeSeconds: Double? {
        guard let project, let saved = pendingTranscriptions[project.id], saved.matches(project) else { return nil }
        return Double(saved.checkpoint.completedFrames) / 16000
    }
    func transcribe(force: Bool = false) {
        guard let project, busy == nil else { return }
        let pending = pendingTranscriptions[project.id].flatMap { $0.matches(project) ? $0 : nil }
        if !force, pending == nil, !project.subtitles.isEmpty {
            if project.translateAfterRecognition == true { translateSubtitles(projectID: project.id); return }
            notice = "已读取保存的 \(project.subtitles.count) 条字幕，无需重新识别"; return
        }
        guard project.selectedSpeechMode.ready else { showModels = true; return }
        busy = "字幕"; processingProjectID = project.id; status = "准备音轨"; partial = []; fraction = nil; progressStage = ""
        translationChain = project.translateAfterRecognition == true
        startJob(title: "生成视频字幕") {
            defer { self.finishJob() }
            do {
                await self.unloadModels()
                var current = project
                if current.contentHash == nil {
                    let source = self.mediaURL(project)
                    current.contentHash = try await Task.detached { try MediaFingerprint.sha256(source) }.value
                    if let i = self.projects.firstIndex(where: { $0.id == project.id }) {
                        self.projects[i].contentHash = current.contentHash; try self.persistProjects()
                    }
                }
                let hash = current.contentHash!
                try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: self.mediaURL(project).path)
                let saved = force ? nil : self.checkpointStore.read(project.id).flatMap { $0.matches(current) ? $0 : nil }
                if force { try self.checkpointStore.remove(project.id); self.pendingTranscriptions[project.id] = nil }
                let checkpointID = saved?.id ?? UUID()
                let progressHandler: @Sendable (MediaTaskProgress) -> Void = { [weak self] value in
                    Task { @MainActor in self?.setMediaProgress(value, for: project.id) }
                }
                let statusHandler: @Sendable (String) -> Void = { [weak self] value in Task { @MainActor in
                    guard self?.processingProjectID == project.id, self?.busy == "字幕" else { return }
                    self?.status = value
                } }
                let result = try await self.fastSpeech.transcribe(self.mediaURL(project), language: project.language,
                    resume: saved?.checkpoint, onProgress: progressHandler, onStatus: statusHandler,
                    onCheckpoint: { [weak self] value in
                        try await self?.saveRecognitionCheckpoint(value, id: checkpointID, projectID: project.id, sourceHash: hash)
                    }).cues
                try Task.checkCancellation()
                guard !result.isEmpty else { throw DeviceAIError.message("没有识别到人声。可以选择具体语言后重试。") }
                guard let i = self.projects.firstIndex(where: { $0.id == project.id }) else { return }
                let previous = self.projects[i]
                self.oldSubtitles[project.id] = previous.subtitles
                self.projects[i].subtitles = result
                self.projects[i].model = "\(project.selectedSpeechMode.modelName) · 本地 Core ML INT8"
                self.projects[i].transcriptionDate = Date(); self.projects[i].transcriptionJobID = checkpointID
                self.projects[i].translationDate = nil; self.projects[i].translationModel = nil
                self.canUndo = self.selectedID.flatMap { self.oldSubtitles[$0] } != nil
                do { try self.persistProjects() } catch { self.projects[i] = previous; throw error }
                try? self.checkpointStore.remove(project.id); self.pendingTranscriptions[project.id] = nil
                await self.fastSpeech.unload()
                if project.translateAfterRecognition == true {
                    try await self.performTranslation(projectID: project.id)
                } else { self.notice = "已保存 \(result.count) 条字幕，下次打开无需重新识别" }
            } catch is CancellationError {
                self.notice = self.interruptedInBackground ? "后台处理已暂停，已完成进度已保存，可继续" : "已停止，字幕断点及原有字幕已保留"
            } catch { self.error = error.localizedDescription }
            await self.fastSpeech.unload(); await self.translator.unload()
        }
    }
    private func saveRecognitionCheckpoint(_ value: SpeechCheckpoint, id: UUID, projectID: UUID, sourceHash: String) async throws {
        guard let project = projects.first(where: { $0.id == projectID }), project.contentHash == sourceHash,
              project.language == value.language else { throw DeviceAIError.message("视频或语言已改变，请重新转写") }
        let saved = SavedTranscription(id: id, projectID: projectID, sourceHash: sourceHash, checkpoint: value)
        let store = checkpointStore
        try await Task.detached(priority: .utility) { try store.write(saved) }.value
        pendingTranscriptions[projectID] = saved; partial = value.cues
    }
    private func setMediaProgress(_ value: MediaTaskProgress, for id: UUID) {
        guard processingProjectID == id, busy == "字幕" else { return }
        let stages = ["提取音轨", "加载字幕模型", "识别语音"]
        if let current = stages.firstIndex(of: progressStage), let next = stages.firstIndex(of: value.stage), next < current { return }
        fraction = progressStage == value.stage ? value.fraction.map { max(fraction ?? 0, $0) } : value.fraction
        progressStage = value.stage
    }
    func translateSubtitles(projectID: UUID? = nil) {
        guard busy == nil, let project = projects.first(where: { $0.id == (projectID ?? selectedID) }), !project.subtitles.isEmpty else { return }
        if project.translatedCount == project.subtitles.count {
            if let i = projects.firstIndex(where: { $0.id == project.id }) { projects[i].subtitleDisplay = .bilingual; saveProjects() }
            notice = "已读取保存的中文译文，无需重新翻译"; return
        }
        guard TranslationEngine.ready else { showModels = true; notice = "请检查内置翻译模型是否完整"; return }
        busy = "翻译"; processingProjectID = project.id; status = "正在加载翻译模型"; fraction = nil; progressStage = "加载翻译模型"
        startJob(title: "翻译中文字幕") {
            defer { self.finishJob() }
            do { try await self.performTranslation(projectID: project.id) }
            catch is CancellationError { self.notice = "已暂停翻译，已完成的译文已保存，下次可继续" }
            catch { self.error = error.localizedDescription }
            await self.translator.unload()
        }
    }
    private func performTranslation(projectID: UUID) async throws {
        guard let project = projects.first(where: { $0.id == projectID }) else { return }
        fraction = nil; progressStage = "加载翻译模型"; busy = "翻译"; status = "正在加载翻译模型"
        await unloadModels()
        try await translator.translateToChinese(project.subtitles, progress: { [weak self] done, total in
            Task { @MainActor in
                guard let self, self.busy == "翻译", self.processingProjectID == project.id else { return }
                self.progressStage = "翻译中文字幕"; self.status = "已保存译文 \(done) / \(total) 条"
                self.fraction = max(self.fraction ?? 0, Double(done) / Double(max(1, total)))
            }
        }, checkpoint: { [weak self] translated in try await self?.saveTranslation(translated, projectID: project.id) })
        try Task.checkCancellation()
        if let i = projects.firstIndex(where: { $0.id == project.id }) { projects[i].translationDate = Date(); try persistProjects() }
        notice = "中文译文已保存，可切换原文、中文或双语播放和导出"
    }
    private func saveTranslation(_ cue: Subtitle, projectID: UUID) throws {
        guard let i = projects.firstIndex(where: { $0.id == projectID }),
              let j = projects[i].subtitles.firstIndex(where: { $0.id == cue.id }),
              projects[i].subtitles[j].text == cue.translationSource else {
            throw DeviceAIError.message("原字幕已变化，请重新打开后继续翻译")
        }
        let previous = projects[i]
        projects[i].subtitles[j].translation = cue.translation
        projects[i].subtitles[j].translationSource = cue.translationSource
        projects[i].translationModel = "SMaLL-100 · 本地 Core ML INT8"
        projects[i].subtitleDisplay = .bilingual
        do { try persistProjects() }
        catch { projects[i] = previous; throw error }
    }
    func cancel() {
        if let job { job.cancel(); status = "正在停止…" }
        else { albumRefinement?.cancel() }
    }
    private func finishJob() {
        backgroundExecution.finish(success: error == nil && !Task.isCancelled && !interruptedInBackground)
        busy = nil; processingProjectID = nil; fraction = nil; progressStage = ""; partial = []; job = nil; translationChain = false
        preparePhotoWorkspace()
    }
    private func startJob(title: String, background supported: Bool = true, photoWork: Bool = false,
                          operation: @escaping @MainActor () async -> Void) {
        error = nil; interruptedInBackground = false
        pausePhotoPreparation(warmup: !photoWork)
        backgroundExecution.begin(title: title, supported: supported) { [weak self] in
            self?.interruptedInBackground = true; self?.job?.cancel(); self?.status = "正在保存进度并暂停"
        }
        job = Task {
            await waitForPhotoPreparation()
            if self.interruptedInBackground || Task.isCancelled { self.finishJob(); return }
            await InferenceExecution.$backgroundSafe.withValue(supported) { await operation() }
        }
    }
    func enteredBackground() {
        setPhotoSceneActive(false)
        saveProjects(); saveWriting(); saveSpeechDraft(); backgroundExecution.enteredBackground(); releaseIdleModels()
    }
    private func syncBackgroundProgress() {
        guard busy != nil else { return }
        var value = fraction
        if busy == "字幕" {
            let scale = translationChain ? 0.7 : 1.0
            switch progressStage {
            case "提取音轨": value = (fraction ?? 0) * 0.15 * scale
            case "加载字幕模型": value = 0.15 * scale
            case "识别语音": value = (0.2 + 0.8 * (fraction ?? 0)) * scale
            default: value = nil
            }
        } else if busy == "翻译", translationChain { value = 0.7 + 0.3 * (fraction ?? 0) }
        backgroundExecution.update(status: status, fraction: value)
    }
    private static func backgroundMessage(for state: BackgroundInference.State) -> String {
        switch state {
        case .idle: return ""
        case .requesting: return "正在申请后台继续处理"
        case .continued: return "可以切到后台，系统任务卡会显示进度"
        case .limited: return "后台时间有限，已完成的字幕、译文和索引会保存"
        case .foregroundOnly: return "此任务需要保持前台，切后台会停止"
        case .interrupted: return "系统已结束后台执行，正在保存并暂停"
        }
    }
    func releaseIdleModels() {
        guard busy == nil else { return }
        pausePhotoPreparation(warmup: true)
        Task { await stickerGenerator.unload() }
        Task { await speechGenerator.unload() }
        Task { await photoQueryModel.unload() }
        Task { await waitForPhotoPreparation(); if busy == nil { await imageSearch.unload() } }
    }

    func handleMemoryWarning() {
        // Keep completed vectors. Don't reload the vision model in a loop
        // while the process is under memory pressure.
        if !albumPreparationPaused {
            albumMemoryPressure = true
            albumPreparationPaused = true
        }
        albumNeedsPreparation = true
        releaseIdleModels()
    }
    private func unloadModels(preservingSticker: Bool = false, preservingPhotoSearch: Bool = false) async {
        if !preservingSticker { await stickerGenerator.unload() }
        await fastSpeech.unload(); await translator.unload(); await language.unload()
        if !preservingPhotoSearch { await imageSearch.unload() }
        await generator.unload()
        await speechGenerator.unload()
        if !preservingPhotoSearch { await photoQueryModel.unload() }
    }
    func update(_ subtitle: Subtitle) {
        guard let i = projects.firstIndex(where: { $0.id == selectedID }),
              let j = projects[i].subtitles.firstIndex(where: { $0.id == subtitle.id }),
              subtitle.start >= 0, subtitle.end > subtitle.start, subtitle.end <= projects[i].duration + 0.1,
              !subtitle.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        oldSubtitles[projects[i].id] = projects[i].subtitles
        projects[i].subtitles[j] = subtitle
        if subtitle.translationSource != subtitle.text {
            projects[i].subtitles[j].translation = nil; projects[i].subtitles[j].translationSource = nil
        }
        projects[i].subtitles = SubtitleCodec.ordered(projects[i].subtitles)
        canUndo = true; saveProjects()
    }
    func undoSubtitles() {
        guard busy == nil, let id = selectedID, let old = oldSubtitles[id],
              let i = projects.firstIndex(where: { $0.id == id }) else { return }
        oldSubtitles[id] = projects[i].subtitles
        projects[i].subtitles = old; saveProjects()
    }
    func importSubtitles(_ url: URL) {
        guard let i = projects.firstIndex(where: { $0.id == selectedID }), busy == nil else { return }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let values = SubtitleCodec.parse(try String(contentsOf: url, encoding: .utf8))
            guard !values.isEmpty else { throw DeviceAIError.message("文件中没有有效字幕，请使用 UTF-8 编码的 SRT 或 VTT。") }
            oldSubtitles[projects[i].id] = projects[i].subtitles
            projects[i].subtitles = values; projects[i].model = "导入字幕"
            canUndo = true; saveProjects()
        } catch { self.error = error.localizedDescription }
    }
    func exportSubtitles(_ format: String) {
        guard let project, !project.subtitles.isEmpty else { return }
        let captions = project.displaySubtitles
        let text = format == "txt" ? captions.map(\.text).joined(separator: "\n") :
            format == "vtt" ? SubtitleCodec.vtt(captions) : SubtitleCodec.srt(captions)
        shareText(text, name: project.name + "-" + project.displayMode.title, extension: format)
    }
    func exportCaptionedVideo() {
        guard busy == nil, let project, !project.subtitles.isEmpty else { return }
        busy = "导出"; status = "正在合成带字幕的视频"; fraction = nil; player.pause()
        startJob(title: busy ?? "本地处理") { [self] in
            defer { finishJob() }
            do {
                await unloadModels()
                let source = mediaURL(project)
                let result = try await CaptionVideoExporter.export(video: source, captions: project.displaySubtitles, name: project.name) { [weak self] value in
                    Task { @MainActor in
                        guard self?.busy == "导出" else { return }
                        self?.fraction = value
                    }
                }
                share = ShareItem(url: result)
            } catch is CancellationError { notice = "已停止导出" }
            catch { self.error = error.localizedDescription }
        }
    }
    func shareText(_ text: String, name: String, extension ext: String = "txt") {
        do {
            let safe = name.replacingOccurrences(of: "/", with: "-")
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(safe).appendingPathExtension(ext)
            try text.write(to: url, atomically: true, encoding: .utf8)
            share = ShareItem(url: url)
        } catch { self.error = error.localizedDescription }
    }
    func useTranscript() {
        guard let project else { return }
        writingInput = project.displaySubtitles.map { "[\(SubtitleCodec.clock($0.start))] \($0.text)" }.joined(separator: "\n")
        writingOutput = ""; saveWriting(); player.pause(); tab = 2
    }
    func write(instruction: String) {
        guard busy == nil, !writingInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard LanguageEngine.ready else { showModels = true; return }
        busy = "文字"; status = "准备文字模型"; writingOutput = ""; fraction = nil
        let input = writingInput
        startJob(title: "整理文字", background: false) { [self] in
            defer { finishJob(); saveWriting() }
            do {
                await unloadModels()
                writingOutput = try await language.process(text: input, instruction: instruction,
                    status: { [weak self] text in Task { @MainActor in self?.status = text } },
                    update: { [weak self] text in Task { @MainActor in self?.writingOutput = text } })
            } catch is CancellationError { notice = "已停止，已生成的内容已保留" }
            catch { self.error = error.localizedDescription }
            await language.unload()
        }
    }
    func saveWriting() {
        do {
            try JSONEncoder().encode(["input": writingInput, "output": writingOutput])
                .write(to: AppPaths.support.appendingPathComponent("writing.json"), options: .atomic)
        } catch { self.error = "保存文字失败：\(error.localizedDescription)" }
    }

    func addPhotos(_ items: [PhotosPickerItem]) async {
        guard !importing, busy == nil else { return }
        importing = true
        defer { importing = false; preparePhotoWorkspace() }
        do {
            for item in items {
                guard let data = try await item.loadTransferable(type: Data.self) else { continue }
                let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                let file = UUID().uuidString + "." + ext
                let url = Self.photoFolder.appendingPathComponent(file)
                try data.write(to: url, options: .atomic)
                var capture = await photoMetadata.read(url)
                if PhotoAlbumSearch.available(PHPhotoLibrary.authorizationStatus(for: .readWrite)),
                   let identifier = item.itemIdentifier,
                   let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject {
                    capture = PhotoAlbumSearch.capture(asset, with: capture)
                }
                photos.insert(LocalPhoto(file: file, capture: capture), at: 0)
            }
            savePhotos()
            resetPhotoResults()
            if ImageSearchEngine.ready { indexPhotos() }
        } catch { self.error = "导入照片失败：\(error.localizedDescription)" }
    }
    func indexPhotos() {
        guard busy == nil else { return }
        guard ImageSearchEngine.ready else { showModels = true; return }
        let missing = photos.filter { !$0.hasCurrentEmbedding }
        guard !missing.isEmpty else { return }
        busy = "搜图"; status = "正在理解照片"; fraction = 0
        startJob(title: busy ?? "本地处理", photoWork: true) { [self] in
            defer { finishJob() }
            do {
                await unloadModels(preservingPhotoSearch: true)
                for (index, photo) in missing.enumerated() {
                    try Task.checkCancellation()
                    let embedding = try await imageSearch.image(photo.url)
                    if let i = photos.firstIndex(where: { $0.id == photo.id }) {
                        photos[i].embedding = embedding
                        photos[i].embeddingModel = ImageSearchEngine.indexVersion
                    }
                    status = "已理解 \(index + 1) / \(missing.count) 张照片"
                    fraction = Double(index + 1) / Double(missing.count)
                    savePhotos()
                }
                notice = "照片已准备好，可以用中文搜索"
            } catch is CancellationError { notice = "已停止，已完成的照片索引已保留" }
            catch { self.error = error.localizedDescription }
            await imageSearch.unloadImage()
        }
    }
    func setPhotoSource(_ source: PhotoSearchSource) {
        guard busy == nil, !importing, source != photoSource else { return }
        photoSource = source
        resetPhotoResults()
        preparePhotoWorkspace()
    }

    func resetPhotoResults() {
        albumRefinement?.cancel()
        photoResultGeneration = UUID()
        photoPlan = nil
        photoScores = [:]
        albumPhotoResults = []
        albumSearchProgress = nil
        photoSearchMessage = nil
        hasPhotoResults = false
    }

    func setPhotoSceneActive(_ active: Bool) {
        let wasActive = photoSceneIsActive
        photoSceneIsActive = active
        guard active else {
            pausePhotoPreparation(warmup: true)
            return
        }
        refreshPhotoAuthorization()
        if !wasActive {
            albumNeedsPreparation = true
            if albumMemoryPressure {
                albumMemoryPressure = false
                albumPreparationPaused = false
            }
        }
        preparePhotoWorkspace()
    }

    func setPhotoTabVisible(_ visible: Bool) {
        photoTabIsVisible = visible
        if visible { preparePhotoWorkspace() }
    }

    private func refreshPhotoAuthorization() {
        let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard albumAuthorization != access else { return }
        albumAuthorization = access
        albumHasLimitedAccess = access == .limited
        albumNeedsPreparation = true
        if PhotoAlbumSearch.available(access) {
            if !albumPreparationPaused { albumIndexIssue = nil }
        } else {
            albumIndexProgress = nil
            albumIndexIssue = nil
            albumPreparation?.cancel()
        }
        // A narrower permission grant must not leave an older result visible.
        if photoSource == .library, photoPlan != nil || hasPhotoResults { resetPhotoResults() }
    }

    func toggleAlbumPreparation() {
        guard busy == nil else { return }
        if albumPreparing, !albumPreparationPaused {
            albumMemoryPressure = false
            albumPreparationPaused = true
            albumNeedsPreparation = true
            albumPreparation?.cancel()
        } else {
            albumMemoryPressure = false
            albumPreparationPaused = false
            albumIndexIssue = nil
            albumNeedsPreparation = true
            preparePhotoWorkspace()
        }
    }

    private func pausePhotoPreparation(warmup: Bool) {
        if warmup { photoWarmup?.cancel() }
        if let albumRefinement {
            albumNeedsPreparation = true
            albumRefinement.cancel()
        }
        if let albumPreparation {
            albumNeedsPreparation = true
            albumPreparation.cancel()
        }
    }

    private func waitForPhotoPreparation() async {
        let warmup = photoWarmup, preparation = albumPreparation, refinement = albumRefinement
        await warmup?.value
        await preparation?.value
        await refinement?.value
    }

    private func preparePhotoWorkspace() {
        guard photoSceneIsActive, !importing, busy == nil, albumRefinement == nil,
              ImageSearchEngine.ready else { return }
        let canRead = PhotoAlbumSearch.available(PHPhotoLibrary.authorizationStatus(for: .readWrite))
        if photoTabIsVisible, photoWarmup == nil, albumPreparation == nil, !albumPreparationPaused,
           (photoSource == .library ? canRead : !photos.isEmpty) {
            photoWarmup = Task(priority: .utility) { [weak self] in
                guard let self else { return }
                defer { photoWarmup = nil }
                // Use the same CPU configuration as searches that can continue in background.
                try? await InferenceExecution.$backgroundSafe.withValue(true) {
                    try await self.imageSearch.warmText()
                }
            }
        }
        guard automaticallyPrepareAlbum, canRead, albumNeedsPreparation, !albumPreparationPaused,
              albumPreparation == nil else { return }
        observePhotoLibrary()
        albumNeedsPreparation = false
        albumIndexIssue = nil
        albumPreparing = true
        #if DEBUG && targetEnvironment(simulator)
        albumPreparationPasses += 1
        #endif
        albumIndexLog.info("Album preparation started")
        let pacing = albumIndexPacing
        albumPreparation = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                albumPreparation = nil
                albumPreparing = false
                if albumNeedsPreparation { preparePhotoWorkspace() }
            }
            do {
                try await InferenceExecution.$backgroundSafe.withValue(true) {
                    await self.photoWarmup?.value
                    try Task.checkCancellation()
                    let all = try await self.fetchAlbum(matching: PhotoSearchPlan(fields: .init(), window: nil, place: nil), priority: .utility)
                    let pending = try await self.albumIndex.pending(all)
                    try Task.checkCancellation()
                    self.albumIndexProgress = pending.progress
                    let completed = try await self.albumIndex.fill(pending.candidates, progress: pending.progress,
                        afterPersist: { if let pacing { try await Task.sleep(for: pacing) } },
                        didIndex: { [weak self] progress, _, _ in
                            if progress.attempted.isMultiple(of: 8) { await self?.updateAlbumIndexProgress(progress) }
                        })
                    try Task.checkCancellation()
                    self.albumIndexProgress = completed
                    self.albumIndexLog.info("Album preparation finished: \(completed.indexed, privacy: .public) of \(completed.total, privacy: .public)")
                }
            } catch is CancellationError { albumIndexLog.info("Album preparation paused") }
            catch {
                if !Task.isCancelled { albumIndexIssue = "暂时无法更新相册索引，可以重新准备。" }
            }
            if busy != "搜图" { await albumIndex.unloadImage() }
        }
    }

    private func observePhotoLibrary() {
        if albumChangeObserver == nil {
            albumChangeObserver = PhotoAlbumChangeObserver { [weak self] in
                self?.photoLibraryChanged()
            }
        }
    }

    private func updateAlbumIndexProgress(_ progress: AlbumIndexProgress) { albumIndexProgress = progress }

    private func photoLibraryChanged() {
        // Even a limited library can lose individual authorized assets.
        // Discard stale visible results before the next fetch.
        if photoSource == .library, photoPlan != nil || hasPhotoResults || busy == "搜图" {
            resetPhotoResults()
            if busy == "搜图" { cancel() }
        }
        refreshPhotoAuthorization()
        albumNeedsPreparation = true
        albumPreparation?.cancel()
        preparePhotoWorkspace()
    }

    func searchPhotos(similarTo photo: LocalPhoto? = nil, using edits: PhotoQueryFields? = nil) {
        let query = photoQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = photoSource
        guard busy == nil, !importing, photo != nil || edits != nil || !query.isEmpty else { return }
        guard source == .library || !photos.isEmpty else { return }
        if photo == nil, edits == nil, query.count > PhotoQueryEngine.maxQueryLength {
            error = "请输入不超过 \(PhotoQueryEngine.maxQueryLength) 字的找图描述"
            return
        }
        resetPhotoResults()
        photoSearchTiming = .init()
        let began = ProcessInfo.processInfo.systemUptime
        let generation = photoResultGeneration
        busy = "搜图"
        status = source == .library ? "正在检查相册访问权限" : "正在准备本地搜图"
        startJob(title: "查找照片", photoWork: true) { [self] in
            var continuation: AlbumSearchRefinement?
            defer {
                if let continuation { refineAlbum(continuation, began: began, generation: generation) }
                finishJob()
            }
            do {
                if source == .library {
                    try await authorizePhotoLibrary()
                    observePhotoLibrary()
                }
                await unloadModels(preservingPhotoSearch: true)
                try Task.checkCancellation()
                let parsingBegan = ProcessInfo.processInfo.systemUptime
                let plan: PhotoSearchPlan
                if photo != nil {
                    plan = PhotoSearchPlan(fields: .init(), window: nil, place: nil)
                } else {
                    status = "正在读取搜索线索"
                    if let edits { plan = try await photoMetadata.plan(for: edits) }
                    else if let quick = try await photoMetadata.quickPlan(query) { plan = quick }
                    else if let saved = lastParsedPhotoQuery, saved.text == query {
                        plan = try await photoMetadata.plan(for: saved.fields)
                    }
                    else {
                        status = "正在解析较复杂的描述"
                        photoSearchTiming.didUseLanguageModel = true
                        var fields: PhotoQueryFields?
                        await imageSearch.unload()
                        do { fields = try await photoQueryModel.interpret(query).fields }
                        catch {}
                        await photoQueryModel.unload()
                        try Task.checkCancellation()
                        if fields == nil {
                            photoSearchMessage = "部分描述无法解析，可以修改搜索条件。"
                        }
                        plan = try await photoMetadata.groundedPlan(fields, in: query)
                        if fields != nil { lastParsedPhotoQuery = (query, plan.fields) }
                    }
                    try Task.checkCancellation()
                    photoPlan = plan
                }
                photoSearchTiming.parsingSeconds = ProcessInfo.processInfo.systemUptime - parsingBegan

                status = "正在按拍摄日期和地点筛选"
                let refinement: AlbumSearchRefinement?
                if source == .library {
                    refinement = try await searchAlbum(plan, began: began)
                } else {
                    try await searchAdded(plan, similarTo: photo)
                    refinement = nil
                }
                try Task.checkCancellation()
                let elapsed = ProcessInfo.processInfo.systemUptime - began
                if photoSearchTiming.firstResultsSeconds == nil, refinement == nil { photoSearchTiming.firstResultsSeconds = elapsed }
                if let refinement { continuation = refinement }
                else { photoSearchTiming.completeSeconds = elapsed }
                hasPhotoResults = true
            } catch is CancellationError { notice = "已暂停搜索，已完成的索引已保存" }
            catch { self.error = error.localizedDescription }
            if continuation == nil { await imageSearch.unloadImage() }
        }
    }

    private func authorizePhotoLibrary() async throws {
        var access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if access == .notDetermined { access = await PHPhotoLibrary.requestAuthorization(for: .readWrite) }
        refreshPhotoAuthorization()
        guard PhotoAlbumSearch.available(access) else {
            throw DeviceAIError.message("请在系统设置允许访问照片，或切回「已添加」搜索已选照片。")
        }
    }

    private func searchAdded(_ plan: PhotoSearchPlan, similarTo reference: LocalPhoto?) async throws {
        let matched = try await addedPhotos(matching: plan, excluding: reference?.id)
        guard !matched.isEmpty else { return }
        let vector: [Float]
        if let reference {
            if reference.hasCurrentEmbedding, let cached = reference.embedding { vector = cached }
            else { vector = try await imageSearch.image(reference.url) }
        } else if plan.fields.visual.isEmpty {
            photoScores = Dictionary(uniqueKeysWithValues: matched.map { ($0.id, 0) })
            return
        } else {
            vector = try await imageSearch.text(plan.fields.visual)
        }
        var scores: [UUID: Float] = [:]
        var unavailable = 0
        for (n, item) in matched.enumerated() {
            try Task.checkCancellation()
            setPhotoRankingProgress(n, total: matched.count)
            if item.hasCurrentEmbedding, let embedding = item.embedding {
                scores[item.id] = ImageSearchEngine.similarity(embedding, vector)
                continue
            }
            // Store partial work so cancelling or relaunching never re-encodes a completed image.
            try await imageSearch.prepareImage()
            do {
                let embedding = try await imageSearch.image(item.url)
                try Task.checkCancellation()
                if let i = photos.firstIndex(where: { $0.id == item.id }) {
                    photos[i].embedding = embedding
                    photos[i].embeddingModel = ImageSearchEngine.indexVersion
                    savePhotos()
                }
                scores[item.id] = ImageSearchEngine.similarity(embedding, vector)
            } catch is CancellationError { throw CancellationError() }
            catch { unavailable += 1 }
        }
        if unavailable > 0 { photoSearchMessage = "有 \(unavailable) 张候选照片无法读取。" }
        photoScores = scores
    }

    private func addedPhotos(matching plan: PhotoSearchPlan, excluding id: UUID?) async throws -> [LocalPhoto] {
        guard !plan.invalidDate else { return [] }
        guard plan.usesMetadata else { return photos.filter { $0.id != id && FileManager.default.fileExists(atPath: $0.url.path) } }
        var changed = false
        var matched: [LocalPhoto] = []
        defer { if changed { savePhotos() } }
        for index in photos.indices {
            try Task.checkCancellation()
            let item = photos[index]
            guard item.id != id, FileManager.default.fileExists(atPath: item.url.path) else { continue }
            let capture: PhotoCaptureMetadata
            if let stored = item.capture { capture = stored }
            else {
                capture = await photoMetadata.read(item.url)
                try Task.checkCancellation()
                photos[index].capture = capture
                changed = true
            }
            if plan.matches(capture) { matched.append(photos[index]) }
        }
        return matched
    }

    private func fetchAlbum(matching plan: PhotoSearchPlan, priority: TaskPriority) async throws -> [AlbumSearchCandidate] {
        let fetch = Task.detached(priority: priority) { PhotoAlbumSearch.candidates(plan: plan) }
        let photos = await withTaskCancellationHandler { await fetch.value } onCancel: { fetch.cancel() }
        try Task.checkCancellation()
        return photos
    }

    private func searchAlbum(_ plan: PhotoSearchPlan, began: Double) async throws -> AlbumSearchRefinement? {
        let matched = try await fetchAlbum(matching: plan, priority: .userInitiated)
        guard !matched.isEmpty else { return nil }
        guard !plan.fields.visual.isEmpty else {
            albumPhotoResults = matched.prefix(PhotoAlbumSearch.visibleResultLimit).map { AlbumPhotoMatch(photo: $0.photo, score: 0) }
            albumSearchProgress = .init(total: matched.count, indexed: matched.count)
            return nil
        }
        progressStage = "比较已准备的照片"
        status = "正在匹配画面"
        let vector = try await imageSearch.text(plan.fields.visual)
        var cached = try await albumIndex.ranked(matched, against: vector)
        try Task.checkCancellation()
        if cached.matches.isEmpty, !cached.candidates.isEmpty {
            // A cold library searches a bounded batch before releasing the
            // search box. The remaining matches are accumulated separately.
            let firstBatch = Array(cached.candidates.prefix(PhotoAlbumSearch.firstSearchBatch))
            let batch = AlbumSearchDelivery(matches: [], vector: vector)
            setAlbumSearchProgress(cached.progress)
            cached.progress = try await albumIndex.fill(firstBatch, progress: cached.progress) { [self] progress, photo, embedding in
                try await batch.receive(progress, photo: photo, embedding: embedding) { matches in
                    try await self.publishAlbumSearch(matches, progress: progress, began: began)
                }
            }
            cached.matches = await batch.snapshot()
            cached.candidates.removeFirst(firstBatch.count)
        }
        try Task.checkCancellation()
        albumSearchProgress = cached.progress
        albumPhotoResults = cached.matches
        if !albumPhotoResults.isEmpty, photoSearchTiming.firstResultsSeconds == nil {
            photoSearchTiming.firstResultsSeconds = ProcessInfo.processInfo.systemUptime - began
            hasPhotoResults = true
        }
        if !cached.candidates.isEmpty { return AlbumSearchRefinement(ranked: cached, vector: vector) }
        describeUnavailable(cached.progress)
        return nil
    }

    private func refineAlbum(_ refinement: AlbumSearchRefinement, began: Double, generation: UUID) {
        guard photoSceneIsActive else {
            Task { await albumIndex.unloadImage() }
            return
        }
        let delivery = AlbumSearchDelivery(matches: refinement.ranked.matches, vector: refinement.vector)
        albumRefining = true
        albumRefinement = Task(priority: .utility) { [self] in
            defer {
                albumRefinement = nil
                albumRefining = false
                if !Task.isCancelled || generation != photoResultGeneration { preparePhotoWorkspace() }
            }
            do {
                let completed = try await InferenceExecution.$backgroundSafe.withValue(true) {
                    try await self.albumIndex.fill(refinement.ranked.candidates, progress: refinement.ranked.progress) { progress, photo, embedding in
                        try await delivery.receive(progress, photo: photo, embedding: embedding) { matches in
                            try await self.publishAlbumSearch(matches, progress: progress, began: began, generation: generation)
                        }
                    }
                }
                if generation == photoResultGeneration, !Task.isCancelled {
                    albumSearchProgress = completed
                    describeUnavailable(completed)
                    photoSearchTiming.completeSeconds = ProcessInfo.processInfo.systemUptime - began
                }
            } catch is CancellationError {}
            catch {
                if generation == photoResultGeneration { photoSearchMessage = error.localizedDescription }
            }
            if busy != "搜图" { await albumIndex.unloadImage() }
        }
    }

    private func setAlbumSearchProgress(_ progress: AlbumIndexProgress) {
        progressStage = "补充相册索引"
        status = "已检查 \(progress.attempted) / \(progress.total) 张候选"
        fraction = Double(progress.attempted) / Double(max(1, progress.total))
    }

    private func publishAlbumSearch(_ matches: [AlbumPhotoMatch], progress: AlbumIndexProgress, began: Double,
                                    generation: UUID? = nil) throws {
        try Task.checkCancellation()
        if let generation, generation != photoResultGeneration { throw CancellationError() }
        guard PhotoAlbumSearch.available(PHPhotoLibrary.authorizationStatus(for: .readWrite)) else {
            resetPhotoResults()
            throw DeviceAIError.message("相册访问权限已更改。")
        }
        if busy == "搜图" { setAlbumSearchProgress(progress) }
        albumSearchProgress = progress
        albumPhotoResults = matches
        if !matches.isEmpty {
            if photoSearchTiming.firstResultsSeconds == nil {
                photoSearchTiming.firstResultsSeconds = ProcessInfo.processInfo.systemUptime - began
            }
            hasPhotoResults = true
        }
    }

    private func describeUnavailable(_ progress: AlbumIndexProgress) {
        if progress.unavailable > 0 {
            photoSearchMessage = "有 \(progress.unavailable) 张候选照片未在本机或无法读取，已跳过。"
        }
    }

    private func setPhotoRankingProgress(_ done: Int, total: Int) {
        status = "正在比较画面 \(done + 1) / \(total)"
        fraction = Double(done) / Double(max(1, total))
    }
    func removePhoto(_ photo: LocalPhoto) {
        guard busy == nil, !importing else { return }
        photos.removeAll { $0.id == photo.id }; savePhotos()
        try? FileManager.default.removeItem(at: photo.url)
    }
    private func savePhotos() {
        do { try JSONEncoder().encode(photos).write(to: Self.photoFolder.appendingPathComponent("index.json"), options: .atomic) }
        catch { self.error = "保存相册失败：\(error.localizedDescription)" }
    }

    func generate(prompt: String, negative: String, steps: Int, seed: UInt32, mode: ImageGenerationMode = .general, requestID: UUID? = nil) {
        guard busy == nil, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard mode == .sticker ? PinholeEngine.ready : ImageGenerationEngine.ready else { showModels = true; return }
        let request = PendingImageGeneration(id: requestID ?? UUID(), prompt: prompt, negative: negative, steps: steps, seed: seed, mode: mode)
        do { try request.save(); pendingImage = request } catch { self.error = "保存生图任务失败：" + error.localizedDescription; return }
        let started = ProcessInfo.processInfo.systemUptime
        busy = "生图"; status = "正在准备画布"; fraction = nil
        startJob(title: mode == .sticker ? "生成轻量贴纸" : "生成通用图片", background: mode == .sticker) { [self] in
            defer { finishJob() }
            do {
                await unloadModels(preservingSticker: mode == .sticker)
                var translated = prompt
                if prompt.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }) {
                    status = "正在翻译画面描述"
                    translated = try await translator.translate(text: prompt, target: "en")
                    await translator.unload()
                }
                try Task.checkCancellation()
                let recipe = ImageRecipe(id: request.id, prompt: translated, negativePrompt: mode == .sticker ? "" : negative,
                                         seed: seed, steps: steps, mode: mode, originalPrompt: prompt)
                let progress: @Sendable (Int, Int) -> Void = { [weak self] step, count in
                    Task { @MainActor in
                        guard self?.busy == "生图" else { return }
                        self?.status = "正在绘制 \(step) / \(count)"; self?.fraction = Double(step) / Double(count)
                    }
                }
                var result = mode == .sticker
                    ? try await stickerGenerator.generate(recipe: recipe, progress: progress)
                    : try await generator.generate(recipe: recipe, progress: progress)
                result.elapsed = ProcessInfo.processInfo.systemUptime - started
                try JSONEncoder().encode(result).write(to: ImageGenerationEngine.gallery.appendingPathComponent(result.id.uuidString + ".json"), options: .atomic)
                latestImage = result
                reloadRecipes()
                clearPendingImage()
            } catch is CancellationError { notice = "生图已停止，提示词和种子已保存，可重新生成"; await stickerGenerator.unload() }
            catch { self.error = error.localizedDescription; await stickerGenerator.unload() }
            await language.unload()
            await generator.unload()
        }
    }
    func retryPendingImage() {
        guard let pendingImage else { return }
        generate(prompt: pendingImage.prompt, negative: pendingImage.negative, steps: pendingImage.steps,
                 seed: pendingImage.seed, mode: pendingImage.mode, requestID: pendingImage.id)
    }
    func clearPendingImage() {
        do {
            if FileManager.default.fileExists(atPath: PendingImageGeneration.file.path) { try FileManager.default.removeItem(at: PendingImageGeneration.file) }
            pendingImage = nil
        } catch { self.error = "未能清理生图任务记录：" + error.localizedDescription }
    }
    private func reloadRecipes() {
        recipes = ((try? FileManager.default.contentsOfDirectory(at: ImageGenerationEngine.gallery, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }.compactMap { url in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? JSONDecoder().decode(ImageRecipe.self, from: data)
            }.sorted { $0.created > $1.created }
    }
    func saveProjects() {
        do { try persistProjects() }
        catch { self.error = "保存项目失败：\(error.localizedDescription)" }
    }
    private func persistProjects() throws {
        try JSONEncoder().encode(projects).write(to: AppPaths.projects, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
