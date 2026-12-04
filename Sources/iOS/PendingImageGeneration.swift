import Foundation

struct PendingImageGeneration: Codable, Sendable {
    var id = UUID()
    var prompt: String
    var negative: String
    var steps: Int
    var seed: UInt32
    var mode: ImageGenerationMode
    static var file: URL { AppPaths.support.appendingPathComponent("pending-image-generation.json") }
    func save() throws {
        try JSONEncoder().encode(self).write(to: Self.file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
