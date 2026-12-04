import Foundation

@main
struct DeviceAICLI {
    static func main() async {
        setbuf(stdout, nil)
        let args = CommandLine.arguments
        guard args.count >= 3 else {
            print("Usage: deviceai transcribe <video-or-audio> [output.json] [model-folder] [language]\n       deviceai write <input.txt> [instruction]\n       deviceai image <prompt> [steps]\n       deviceai search <query> <image>...\n       deviceai tokenizer <conversion.json>")
            return
        }
        do {
            if args[1] == "write" {
                let source = try String(contentsOfFile: args[2], encoding: .utf8)
                let result = try await LanguageEngine().process(text: source,
                    instruction: args.count > 3 ? args[3] : "用三句话总结内容。", status: { print($0) }, update: { _ in })
                print("RESULT:\n\(result)"); return
            }
            if args[1] == "image" {
                let recipe = ImageRecipe(prompt: args[2], negativePrompt: "blurry, low quality", seed: 42,
                                         steps: args.count > 3 ? Int(args[3]) ?? 20 : 20)
                let result = try await ImageGenerationEngine().generate(recipe: recipe) { print("STEP: \($0)/\($1)") }
                print("IMAGE: \(ImageGenerationEngine.gallery.appendingPathComponent(result.file).path)\nSECONDS: \(result.elapsed)")
                return
            }
            if args[1] == "search" {
                let engine = ImageSearchEngine()
                let query = try await engine.text(args[2])
                var results: [(String, Float)] = []
                for path in args.dropFirst(3) {
                    let embedding = try await engine.image(URL(fileURLWithPath: path))
                    results.append((path, zip(embedding, query).reduce(0) { $0 + $1.0 * $1.1 }))
                }
                for result in results.sorted(by: { $0.1 > $1.1 }) { print("\(result.1)\t\(result.0)") }
                return
            }
            if args[1] == "tokenizer" {
                let data = try Data(contentsOf: URL(fileURLWithPath: args[2]))
                let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
                let tokenizer = try ChineseTokenizer(folder: ImageSearchEngine.folder)
                let fixtures = (json["validation"] as! [[String: Any]]).filter { $0["query"] != nil }
                for fixture in fixtures {
                    let text = fixture["query"] as! String
                    guard tokenizer.encode(text).ids == fixture["ids"] as! [Int] else {
                        throw DeviceAIError.message("Native tokenizer mismatch: \(text)")
                    }
                }
                print("PASS: \(fixtures.count) native tokenizer fixtures"); return
            }
        } catch {
            fputs("ERROR: \(error.localizedDescription)\n", stderr); exit(1)
        }
        guard args[1] == "transcribe" else { fputs("Unknown command\n", stderr); exit(1) }
        let output = args.count > 3 ? args[3] : "/tmp/deviceai-transcript.json"
        let model = args.count > 4 ? URL(fileURLWithPath: args[4]) : AppPaths.whisper
        let language = args.count > 5 ? args[5] : nil
        let start = Date()
        do {
            let engine = SpeechEngine()
            let subtitles = try await engine.transcribe(
                url: URL(fileURLWithPath: args[2]), modelFolder: model, language: language,
                onStatus: { print($0) },
                onSegments: { segments in segments.forEach { print("[\(SubtitleCodec.clock($0.start))] \($0.text)") } }
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(subtitles).write(to: URL(fileURLWithPath: output), options: .atomic)
            try SubtitleCodec.srt(subtitles).write(toFile: output.replacingOccurrences(of: ".json", with: ".srt"), atomically: true, encoding: .utf8)
            print("DONE: \(subtitles.count) segments, \(String(format: "%.1f", Date().timeIntervalSince(start))) seconds")
        } catch {
            fputs("ERROR: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}
