import Foundation
import CryptoKit
#if os(iOS)
import BackgroundAssets
#endif

struct TimedWord {
    let text: String
    let start: Double
    let end: Double
}

enum SubtitleSegmenter {
    /// Keep word alignment while producing readable, two-line captions.
    static func captions(_ words: [TimedWord]) -> [Subtitle] {
        var result: [Subtitle] = []
        var text = ""
        var start: Double = 0
        var end: Double = 0
        var width = 0
        func visualWidth(_ string: String) -> Int {
            string.unicodeScalars.reduce(0) { $0 + ($1.value > 0x2E80 ? 2 : 1) }
        }
        func flush() {
            let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty, end > start { result.append(Subtitle(start: start, end: end, text: clean)) }
            text = ""; width = 0
        }
        for word in words where word.start.isFinite && word.end.isFinite && word.start >= 0 && word.end >= word.start {
            let clean = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            let extra = visualWidth(word.text)
            if !text.isEmpty && (width + extra > 56 || word.end - start > 6 || word.start - end > 0.75) {
                flush()
            }
            if text.isEmpty { start = word.start; end = word.end }
            text += word.text
            end = max(end, word.end)
            width += extra
            let terminal = clean.last.map { "。！？.!?；;".contains($0) } ?? false
            let comma = clean.last.map { "，,、".contains($0) } ?? false
            if terminal || (comma && end - start >= 1.2 && width >= 14) { flush() }
        }
        flush()
        return result
    }
}

struct Subtitle: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var start: Double
    var end: Double
    var text: String
    var translation: String?
    var translationSource: String?

    var chinese: String? {
        guard translationSource == text, let translation,
              !translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return translation
    }

    func displayed(_ mode: SubtitleDisplay) -> String {
        switch mode {
        case .original: return text
        case .chinese: return chinese ?? text
        case .bilingual: return chinese.map { text + "\n" + $0 } ?? text
        }
    }
}

enum SubtitleDisplay: String, Codable, CaseIterable {
    case original, chinese, bilingual
    var title: String {
        switch self { case .original: return "原文"; case .chinese: return "中文"; case .bilingual: return "双语" }
    }
}

enum MediaFingerprint {
    // Stream the full file: identical filenames or durations never share a cache.
    static func sha256(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

enum SubtitleCodec {
    static func timestamp(_ seconds: Double, separator: String = ",") -> String {
        // Imported subtitle files can contain non-finite or enormous values.
        // Never trap when converting an untrusted timestamp to Int.
        let safe = seconds.isFinite ? min(359_999_999, max(0, seconds)) : 0
        let ms = Int((safe * 1000).rounded())
        return String(format: "%02d:%02d:%02d%@%03d",
                      ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, separator, ms % 1000)
    }

    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds <= 359_999_999 else { return "00:00" }
        let s = Int(max(0, seconds))
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) }
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    static func srt(_ subtitles: [Subtitle]) -> String {
        ordered(subtitles).enumerated().map {
            "\($0.offset + 1)\n\(timestamp($0.element.start)) --> \(timestamp($0.element.end))\n\($0.element.text)\n"
        }.joined(separator: "\n")
    }

    static func vtt(_ subtitles: [Subtitle]) -> String {
        "WEBVTT\n\n" + ordered(subtitles).map {
            "\(timestamp($0.start, separator: ".")) --> \(timestamp($0.end, separator: "."))\n\($0.text)\n"
        }.joined(separator: "\n")
    }

    static func ordered(_ subtitles: [Subtitle]) -> [Subtitle] {
        subtitles.filter { $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
    }

    static func clipped(_ subtitles: [Subtitle], duration: Double) -> [Subtitle] {
        guard duration.isFinite, duration > 0 else { return [] }
        return ordered(subtitles.compactMap {
            guard $0.start < duration else { return nil }
            var cue = $0
            cue.end = min(cue.end, duration)
            return cue
        })
    }

    static func parse(_ source: String) -> [Subtitle] {
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        var result: [Subtitle] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            guard line.contains("-->") else { index += 1; continue }
            let pair = line.components(separatedBy: "-->")
            guard pair.count == 2,
                  let start = seconds(pair[0]),
                  let end = seconds(pair[1].trimmingCharacters(in: .whitespaces).components(separatedBy: " ")[0]),
                  start >= 0, end > start else { index += 1; continue }
            index += 1
            var text: [String] = []
            while index < lines.count && !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                text.append(lines[index]); index += 1
            }
            result.append(Subtitle(start: start, end: end, text: text.joined(separator: "\n")))
        }
        return ordered(result)
    }

    static func seconds(_ value: String) -> Double? {
        let pieces = value.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".").split(separator: ":")
        guard (2...3).contains(pieces.count) else { return nil }
        let values = pieces.compactMap { Double($0) }
        guard values.count == pieces.count, values.allSatisfy({ $0.isFinite && $0 >= 0 }),
              let seconds = values.last, seconds < 60, values[values.count - 2] < 60 else { return nil }
        let total = values.reversed().enumerated().reduce(0) { $0 + $1.element * pow(60, Double($1.offset)) }
        return total.isFinite && total <= 359_999_999 ? total : nil
    }
}

enum SpeechMode: String, Codable, CaseIterable, Sendable {
    case fast, precise // precise remains decodable for saved projects only.
    static let allCases: [SpeechMode] = [.fast]
    var title: String { self == .fast ? "快速" : "精确" }
    var modelName: String { self == .fast ? "SenseVoiceSmall · 快速字幕" : AppPaths.whisperDisplayName }
    var ready: Bool { self == .fast && AppPaths.senseVoiceReady() }
}

struct VideoProject: Identifiable, Codable {
    var id: UUID = UUID()
    var name: String
    var path: String
    var createdAt: Date = Date()
    var duration: Double = 0
    var subtitles: [Subtitle] = []
    var language: String = "auto"
    var model: String?
    var transcriptionDate: Date?
    var transcriptionJobID: UUID?
    var bookmark: Data?
    var videoWidth: Double?
    var videoHeight: Double?
    var contentHash: String?
    var subtitleDisplay: SubtitleDisplay?
    var translationDate: Date?
    var translationModel: String?
    var translateAfterRecognition: Bool?
    var speechMode: SpeechMode? = .fast

    // Existing captions retain their recorded model and content; new transcription uses the current engine.
    var selectedSpeechMode: SpeechMode { .fast }
    var translatedCount: Int { subtitles.filter { $0.chinese != nil }.count }
    var displayMode: SubtitleDisplay { subtitleDisplay ?? .original }
    var displaySubtitles: [Subtitle] {
        subtitles.map { cue in
            var displayed = cue
            displayed.text = cue.displayed(displayMode)
            return displayed
        }
    }
}

enum AppPaths {
    static let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("DeviceAI", isDirectory: true)
    static let models = ProcessInfo.processInfo.environment["DEVICEAI_MODEL_ROOT"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        ?? support.appendingPathComponent("Models", isDirectory: true)
    static func modelFolder(_ name: String) -> URL {
        let local = models.appendingPathComponent(name, isDirectory: true)
        if FileManager.default.fileExists(atPath: local.appendingPathComponent("conversion.json").path) { return local }
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("Models").appendingPathComponent(name),
           FileManager.default.fileExists(atPath: bundled.appendingPathComponent("conversion.json").path) { return bundled }
        #if os(iOS)
        if #available(iOS 26, *), let managed = appleHostedModelFolder(name) { return managed }
        #endif
        return local
    }
    #if os(iOS)
    @available(iOS 26, *)
    static func appleHostedModelFolder(_ name: String) -> URL? {
        // Only the optional SDXL pack is hosted. Unsigned simulator processes
        // cannot initialize AssetPackManager (it aborts without a team ID).
        guard name == "sdxl-base" else { return nil }
        #if targetEnvironment(simulator)
        return nil
        #else
        guard let manifest = try? AssetPackManager.shared.url(for: .init("Models/\(name)/conversion.json")),
              FileManager.default.fileExists(atPath: manifest.path) else { return nil }
        return manifest.deletingLastPathComponent()
        #endif
    }
    #endif
    static let whisperModelID = "openai_whisper-large-v3-turbo-int8"
    static let whisperDisplayName = "Whisper large-v3-turbo 多语言版"
    static var whisper: URL { modelFolder(whisperModelID) }
    static let senseVoiceModelID = "sensevoice-small-int8"
    static var senseVoice: URL { modelFolder(senseVoiceModelID) }
    static func senseVoiceReady(at folder: URL = senseVoice) -> Bool {
        ["Fbank.mlmodelc/coremldata.bin", "Recognizer.mlmodelc/coremldata.bin", "frontend.json", "vocabulary.json", "conversion.json"].allSatisfy {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
    }
    static let projects = support.appendingPathComponent("projects.json")

    static func prepare() throws {
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        var modelDirectory = models
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? modelDirectory.setResourceValues(values)
        // The new signed bundle supplies speech recognition. Retire only the
        // previous app-managed speech cache, preserving projects and other models.
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("Models").appendingPathComponent(whisperModelID),
           whisperReady(at: bundled) {
            let legacy = models.appendingPathComponent("openai_whisper-large-v3-turbo")
            if let data = try? Data(contentsOf: legacy.appendingPathComponent("conversion.json")),
               let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               manifest["originalRepository"] as? String == "openai/whisper-large-v3-turbo",
               manifest["convertedLocally"] as? Bool == true {
                try? FileManager.default.removeItem(at: legacy)
            }
        }
    }

    static func whisperReady(at folder: URL = whisper) -> Bool {
        ["AudioEncoder.mlmodelc", "TextDecoder.mlmodelc", "MelSpectrogram.mlmodelc", "tokenizer.json", "tokenizer_config.json", "conversion.json"].allSatisfy {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
    }
}
