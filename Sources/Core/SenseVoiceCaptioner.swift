import Foundation

/// CTC token timing for the fast mode. Precise mode retains Whisper word alignment.
enum SenseVoiceCaptioner {
    struct Token: Sendable {
        var id: Int
        var start: Double
        var end: Double
    }

    static func decode(_ ids: [Int], vocabulary: [String]) -> String {
        var output = "", bytes: [UInt8] = []
        func flushBytes() {
            if !bytes.isEmpty { output += String(decoding: bytes, as: UTF8.self); bytes.removeAll(keepingCapacity: true) }
        }
        for id in ids where vocabulary.indices.contains(id) {
            let piece = vocabulary[id]
            if piece.hasPrefix("<0x"), piece.hasSuffix(">"), let byte = UInt8(piece.dropFirst(3).dropLast(), radix: 16) {
                bytes.append(byte)
            } else {
                flushBytes()
                if !["<s>", "</s>", "<pad>", "<blank>"].contains(piece), !piece.hasPrefix("<|") { output += piece }
            }
        }
        flushBytes()
        return output.replacingOccurrences(of: "▁", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func captions(_ input: [Token], vocabulary: [String], duration: Double) -> [Subtitle] {
        let tokens = input.filter {
            vocabulary.indices.contains($0.id) && $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start && $0.start < duration &&
            !vocabulary[$0.id].hasPrefix("<|") && !["<s>", "</s>", "<pad>", "<blank>"].contains(vocabulary[$0.id])
        }
        var result: [Subtitle] = [], group: [Token] = []
        func flush() {
            guard let first = group.first, let last = group.last else { return }
            let text = decode(group.map(\.id), vocabulary: vocabulary)
            let start = max(0, first.start - 0.12)
            let end = min(duration, max(start + 0.6, last.end + 0.25))
            if !text.isEmpty, end > start { result.append(Subtitle(start: start, end: end, text: text)) }
            group.removeAll(keepingCapacity: true)
        }
        for token in tokens {
            let piece = vocabulary[token.id]
            let beginsWord = piece.hasPrefix("▁") || piece.unicodeScalars.contains { $0.value > 0x2E80 }
            if let first = group.first, let last = group.last {
                let width = decode(group.map(\.id), vocabulary: vocabulary).unicodeScalars.reduce(0) { $0 + ($1.value > 0x2E80 ? 2 : 1) }
                if token.start - last.end > 0.75 || (beginsWord && (width >= 48 || token.end - first.start > 5.5)) { flush() }
            }
            group.append(token)
            if let last = piece.last, "。！？.!?；;".contains(last) { flush() }
        }
        flush()
        return nonOverlapping(result, duration: duration)
    }

    static func nonOverlapping(_ input: [Subtitle], duration: Double) -> [Subtitle] {
        var cues = SubtitleCodec.clipped(input, duration: duration)
        for index in cues.indices.dropLast() where cues[index].end > cues[index + 1].start {
            let boundary = max(cues[index].start + 0.01, (cues[index].end + cues[index + 1].start) / 2)
            cues[index].end = min(boundary, cues[index + 1].end - 0.01)
            cues[index + 1].start = cues[index].end
        }
        return SubtitleCodec.ordered(cues)
    }
}
