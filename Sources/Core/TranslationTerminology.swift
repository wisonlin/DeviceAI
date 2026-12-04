import Foundation

enum TranslationTerminology {
    /// Preserve the subtitle term only when the source doesn't also discuss a
    /// title/headline. This narrow glossary leaves all other model output intact.
    static func apply(_ translation: String, source: String, target: String) -> String {
        let lower = source.lowercased()
        let withoutSubtitle = lower.replacingOccurrences(of: "subtitles", with: "").replacingOccurrences(of: "subtitle", with: "")
        guard target == "zh", source.contains("字幕") || lower.contains("subtitle"),
              !withoutSubtitle.contains("title"), !source.contains("タイトル"), !source.contains("見出し"),
              !source.contains("题名"), !source.contains("标题"), !source.contains("標題") else { return translation }
        return ["字下标题", "字副标题", "字标题", "下标题", "副标题", "标题"].reduce(translation) { $0.replacingOccurrences(of: $1, with: "字幕") }
    }
}
