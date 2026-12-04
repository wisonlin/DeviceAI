import Foundation

/// Bopomofo for the pinned Kokoro v1.1-zh model, IPA for English.
/// Uses a compact pypinyin phrase dictionary; no network or auxiliary neural G2P.
public final class LocalPhonemizer {
    private struct DictionaryData: Decodable {
        let singles: [String: String]
        let phrases: [String: [String]]
    }
    private let dictionary: DictionaryData
    private let maxPhrase: Int
    private let english = EnglishG2P()

    public enum Failure: LocalizedError {
        case missingDictionary, unsupported(String)
        public var errorDescription: String? {
            switch self {
            case .missingDictionary: return "中文发音词典缺失"
            case .unsupported(let value): return "暂时不能朗读这段内容：\(value)；目前支持普通话和英文"
            }
        }
    }

    public init() throws {
        guard let url = Bundle.module.url(forResource: "pinyin", withExtension: "json") else { throw Failure.missingDictionary }
        dictionary = try JSONDecoder().decode(DictionaryData.self, from: Data(contentsOf: url))
        maxPhrase = dictionary.phrases.keys.map(\.count).max() ?? 1
    }

    public func phonemize(_ source: String, mandarin: Bool) throws -> String {
        if !mandarin {
            guard !source.unicodeScalars.contains(where: Self.isHanzi) else { throw Failure.unsupported("英文音色收到中文，请选择中文音色") }
            return english.phonemize(text: source).0
        }
        let text = MandarinNumberNormalizer.normalize(source)
        let chars = Array(text)
        var index = 0
        var output = ""
        var syllables: [MandarinPinyinNormalizer.Syllable] = []
        var hanzi: [Character] = []
        func flush() throws {
            MandarinToneSandhi.apply(&syllables)
            for i in syllables.indices {
                // Ordinals retain 一's citation tone.
                if i > 0, hanzi[i] == "一", hanzi[i - 1] == "第" { syllables[i].tone = 1 }
                guard let value = MandarinBopomofoMap.encode(syllable: syllables[i].base, tone: syllables[i].tone) else {
                    throw Failure.unsupported(String(hanzi[i]))
                }
                output += value
            }
            syllables.removeAll(keepingCapacity: true); hanzi.removeAll(keepingCapacity: true)
        }
        while index < chars.count {
            if chars[index].unicodeScalars.contains(where: Self.isHanzi) {
                var matched = false
                let limit = min(maxPhrase, chars.count - index)
                if limit >= 2 {
                    for length in stride(from: limit, through: 2, by: -1) {
                        let word = String(chars[index..<(index + length)])
                        if let readings = dictionary.phrases[word], readings.count == length {
                            syllables += readings.map(MandarinPinyinNormalizer.normalize)
                            hanzi += chars[index..<(index + length)]
                            index += length; matched = true; break
                        }
                    }
                }
                if !matched {
                    guard let reading = dictionary.singles[String(chars[index])] else { throw Failure.unsupported(String(chars[index])) }
                    syllables.append(MandarinPinyinNormalizer.normalize(reading)); hanzi.append(chars[index]); index += 1
                }
            } else {
                try flush()
                if chars[index].isASCII && (chars[index].isLetter || chars[index].isNumber) {
                    let start = index
                    while index < chars.count, chars[index].isASCII,
                          chars[index].isLetter || chars[index].isNumber || " '-".contains(chars[index]) { index += 1 }
                    output += english.phonemize(text: String(chars[start..<index])).0
                } else {
                    let punctuation: [Character: String] = ["，": ",", "。": ".", "！": "!", "？": "?", "；": ";", "：": ":", "、": ",", "（": "(", "）": ")", "\n": ".", "\r": " "]
                    output += punctuation[chars[index]] ?? String(chars[index])
                    index += 1
                }
            }
        }
        try flush()
        return output
    }

    private static func isHanzi(_ scalar: Unicode.Scalar) -> Bool {
        (0x3400...0x9FFF).contains(scalar.value) || (0x20000...0x2FA1F).contains(scalar.value)
    }
}
