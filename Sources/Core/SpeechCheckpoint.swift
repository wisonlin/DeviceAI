import Foundation

struct SpeechCheckpoint: Codable, Sendable {
    static let pipelineVersion = "sensevoice-3847d57b6bdf2dd8875cb1508d2af43d80a16bf7-ctc-v2-fixed-pcm-blocks"
    var pipeline = pipelineVersion
    var language: String
    var totalFrames: Int64
    var completedFrames: Int64
    var text: String
    var cues: [Subtitle]
    var detectedLanguages: [String]
    var chunks: Int
}

struct SavedTranscription: Codable, Sendable {
    var id = UUID()
    var projectID: UUID
    var sourceHash: String
    var checkpoint: SpeechCheckpoint
    var updatedAt = Date()

    func matches(_ project: VideoProject) -> Bool {
        project.id == projectID && project.contentHash == sourceHash && project.language == checkpoint.language &&
        checkpoint.pipeline == SpeechCheckpoint.pipelineVersion && project.transcriptionJobID != id
    }
}

struct SpeechCheckpointStore: Sendable {
    let folder: URL
    init(folder: URL = AppPaths.support.appendingPathComponent("TranscriptionCheckpoints")) { self.folder = folder }
    func read(_ id: UUID) -> SavedTranscription? {
        guard let data = try? Data(contentsOf: path(id)) else { return nil }
        return try? JSONDecoder().decode(SavedTranscription.self, from: data)
    }
    func write(_ value: SavedTranscription) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #if os(iOS)
        try JSONEncoder().encode(value).write(to: path(value.projectID), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try JSONEncoder().encode(value).write(to: path(value.projectID), options: .atomic)
        #endif
    }
    func remove(_ id: UUID) throws {
        if FileManager.default.fileExists(atPath: path(id).path) { try FileManager.default.removeItem(at: path(id)) }
    }
    private func path(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".json") }
}
