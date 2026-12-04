import Foundation

struct ChineseTokenizer {
    let vocab: [String: Int]
    let maxLength: Int
    init(folder: URL, maxLength: Int = 52) throws {
        // HF's BERT vocabulary uses LF records. Splitting on Unicode's entire
        // newline set also splits a vocabulary token and shifts every later ID.
        let lines = try String(contentsOf: folder.appendingPathComponent("vocab.txt"), encoding: .utf8)
            .components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        vocab = Dictionary(lines.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        self.maxLength = maxLength
    }
    func encode(_ text: String) -> (ids: [Int], mask: [Int]) {
        var basic: [String] = []
        var word = ""
        func flush() { if !word.isEmpty { basic.append(word); word = "" } }
        for scalar in text.lowercased().decomposedStringWithCanonicalMapping.unicodeScalars {
            let value = scalar.value
            if CharacterSet.nonBaseCharacters.contains(scalar) { continue }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { flush(); continue }
            if CharacterSet.controlCharacters.contains(scalar) || value == 0 || value == 0xFFFD { continue }
            let chinese = (0x4E00...0x9FFF).contains(value) || (0x3400...0x4DBF).contains(value) ||
                (0x20000...0x2A6DF).contains(value) || (0x2A700...0x2B73F).contains(value) ||
                (0x2B740...0x2B81F).contains(value) || (0x2B820...0x2CEAF).contains(value) ||
                (0xF900...0xFAFF).contains(value) || (0x2F800...0x2FA1F).contains(value)
            let asciiPunctuation = (33...47).contains(value) || (58...64).contains(value) ||
                (91...96).contains(value) || (123...126).contains(value)
            if chinese || asciiPunctuation || CharacterSet.punctuationCharacters.contains(scalar) {
                flush(); basic.append(String(scalar))
            } else { word.unicodeScalars.append(scalar) }
        }
        flush()
        var ids = [vocab["[CLS]"] ?? 101]
        for token in basic {
            let chars = Array(token)
            var pieces: [Int] = []
            var start = 0
            var failed = chars.count > 100
            while !failed && start < chars.count {
                var end = chars.count
                var found: (Int, Int)?
                while end > start {
                    let piece = (start > 0 ? "##" : "") + String(chars[start..<end])
                    if let id = vocab[piece] { found = (id, end); break }
                    end -= 1
                }
                if let found { pieces.append(found.0); start = found.1 } else { failed = true }
            }
            ids.append(contentsOf: failed ? [vocab["[UNK]"] ?? 100] : pieces)
        }
        ids = Array(ids.prefix(maxLength - 1)) + [vocab["[SEP]"] ?? 102]
        let count = ids.count
        ids += Array(repeating: vocab["[PAD]"] ?? 0, count: maxLength - count)
        return (ids, Array(repeating: 1, count: count) + Array(repeating: 0, count: maxLength - count))
    }
}

