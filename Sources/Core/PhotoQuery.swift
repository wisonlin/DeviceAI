import Foundation
import CoreLocation

struct PhotoQueryFields: Codable, Equatable, Sendable {
    var date = ""
    var place = ""
    var visual = ""

    enum CodingKeys: String, CodingKey {
        case date = "d", place = "p", visual = "v"
    }

    static func decode(_ response: String) -> Self? {
        guard let start = response.firstIndex(of: "{") else { return nil }
        var quoted = false
        var escaped = false
        var depth = 0
        for i in response.indices[start...] {
            let character = response[i]
            if escaped { escaped = false; continue }
            if quoted && character == "\\" { escaped = true; continue }
            if character == "\"" { quoted.toggle(); continue }
            if quoted { continue }
            if character == "{" { depth += 1 }
            if character == "}" {
                depth -= 1
                if depth == 0, let result = try? JSONDecoder().decode(Self.self, from: Data(response[start...i].utf8)),
                   result.date.count <= 80, result.place.count <= 80, result.visual.count <= 200 {
                    return result
                }
            }
        }
        return nil
    }
}

struct PhotoDateWindow: Sendable, Equatable {
    let start: Date
    let end: Date
    let label: String

    func contains(_ date: Date) -> Bool { date >= start && date < end }
}

enum PhotoDateParser {
    private static let number = #"[0-9零〇一二两三四五六七八九十]{1,4}"#
    private static let year = #"(?:[0-9零〇一二三四五六七八九]{4}年|今年|去年|前年)"#
    private static let monthDay = "(?:\(year)\\s*)?(\(number))月(?:\\s*(\(number))[日号])?"
    private static let numeric = #"(?:(\d{4})[-/.])?(\d{1,2})[-/.](\d{1,2})(?!\d)"#
    private static let day = "(\(number))[日号]"
    private static let relative = #"(?:今天|今日|昨天|昨日|前天|本月|这个月|上个月|上月|先月|本周|这周|上周|上星期|本星期|先週)[一二三四五六日天]?"#
    private static let rolling = "最近\\s*\(number)\\s*(?:天|周|个月|年)"
    private static let englishMonth = #"(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:tember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)"#
    private static let english = "\\b(\(englishMonth))\\s+(\\d{1,2})(?:st|nd|rd|th)?(?:,?\\s+(\\d{4}))?\\b"
    private static let englishRelative = #"\b(?:day before yesterday|yesterday|today|last week|this week|last month|this month|last year|this year)\b"#
    private static let single = "(?:\(numeric)|\(monthDay)|\(relative)|\(rolling)|\(year)|\(english)|\(englishRelative))"
    private static let scanner = try! NSRegularExpression(
        pattern: "(?<![0-9])\(single)(?:\\s*(?:到|至|~|—|–|\\bto\\b)\\s*(?:\(single)|\(day)))?",
        options: .caseInsensitive)

    static func normalized(_ s: String) -> String {
        let compatible = s.precomposedStringWithCompatibilityMapping
        return compatible.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? compatible
    }

    static func extract(from query: String) -> String? {
        let query = normalized(query)
        return ranges(in: query).first.map { String(query[$0]) }
    }

    static func ranges(in normalizedQuery: String) -> [Range<String.Index>] {
        scanner.matches(in: normalizedQuery, range: NSRange(normalizedQuery.startIndex..., in: normalizedQuery)).compactMap { match in
            guard let range = Range(match.range, in: normalizedQuery) else { return nil }
            let prefix = normalizedQuery[..<range.lowerBound].suffix(16).lowercased()
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: "：:“‘\"'「『")))
            let suffix = normalizedQuery[range.upperBound...].prefix(6)
            guard !["写着", "写有", "印着", "标着", "文字", "says", "captioned", "text", "dated"].contains(where: { prefix.hasSuffix($0) }),
                  suffix.range(of: #"^\s*(?:版|号线|款|街|路|号店)"#, options: .regularExpression) == nil else { return nil }
            return range
        }
    }

    static func resolve(_ phrase: String, now: Date = Date(), timeZone: TimeZone = .current) -> PhotoDateWindow? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.firstWeekday = 2
        let phrase = normalized(phrase).lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"^(on|in|during)\s+"#, with: "", options: .regularExpression)
        let parts = phrase.replacingOccurrences(of: #"\s*(到|至|~|—|–|\bto\b)\s*"#, with: "|", options: .regularExpression)
            .split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count <= 2, let first = parts.first,
              let begin = interval(String(first), now: now, calendar: calendar) else { return nil }
        let end: Date
        if parts.count == 2 {
            guard let last = interval(String(parts[1]), now: begin.start, calendar: calendar, allowDay: true),
                  last.start >= begin.start else { return nil }
            end = last.end
        } else { end = begin.end }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        let firstDay = formatter.string(from: begin.start)
        let lastDay = formatter.string(from: end.addingTimeInterval(-1))
        return PhotoDateWindow(start: begin.start, end: end, label: firstDay == lastDay ? firstDay : "\(firstDay) 至 \(lastDay)")
    }

    private static func interval(_ text: String, now: Date, calendar: Calendar, allowDay: Bool = false) -> DateInterval? {
        let yearNow = calendar.component(.year, from: now)
        let today = calendar.startOfDay(for: now)
        let dayOffsets = ["今天": 0, "今日": 0, "today": 0, "昨天": -1, "昨日": -1,
                          "yesterday": -1, "前天": -2, "day before yesterday": -2]
        if let n = dayOffsets[text], let date = calendar.date(byAdding: .day, value: n, to: today) {
            return calendar.dateInterval(of: .day, for: date)
        }
        if let m = groups("最近\\s*(\(number))\\s*(天|周|个月|年)", in: text),
           let count = integer(m[1]), (1...366).contains(count),
           let end = calendar.date(byAdding: .day, value: 1, to: today) {
            let unit: Calendar.Component = ["天": .day, "周": .weekOfYear, "个月": .month, "年": .year][m[2]] ?? .day
            if let start = calendar.date(byAdding: unit, value: -count, to: end) { return DateInterval(start: start, end: end) }
        }
        let monthOffsets = ["这个月": 0, "本月": 0, "this month": 0, "上个月": -1, "上月": -1,
                            "先月": -1, "last month": -1]
        if let n = monthOffsets[text], let date = calendar.date(byAdding: .month, value: n, to: today) {
            return calendar.dateInterval(of: .month, for: date)
        }
        let weeks = ["上星期": -1, "本星期": 0, "上周": -1, "本周": 0, "这周": 0, "先週": -1,
                     "last week": -1, "this week": 0]
        if let key = weeks.keys.first(where: { text.hasPrefix($0) }),
           let date = calendar.date(byAdding: .weekOfYear, value: weeks[key] ?? 0, to: today),
           let week = calendar.dateInterval(of: .weekOfYear, for: date) {
            let suffix = String(text.dropFirst(key.count))
            if suffix.isEmpty { return week }
            let weekdays = ["一", "二", "三", "四", "五", "六", "日", "天"]
            if let index = weekdays.firstIndex(of: suffix),
               let date = calendar.date(byAdding: .day, value: min(index, 6), to: week.start) {
                return calendar.dateInterval(of: .day, for: date)
            }
        }
        let yearOffsets = ["今年": 0, "this year": 0, "去年": -1, "last year": -1, "前年": -2]
        if let n = yearOffsets[text] { return dates(yearNow + n, 1, 1, .year, calendar) }
        if let m = groups(numeric, in: text), let month = Int(m[2]), let day = Int(m[3]) {
            return dates(Int(m[1]) ?? yearNow, month, day, .day, calendar)
        }
        if let m = groups(english, in: text), let day = Int(m[2]),
           let month = ["jan","feb","mar","apr","may","jun","jul","aug","sep","oct","nov","dec"]
            .firstIndex(of: String(m[1].prefix(3))) {
            return dates(Int(m[3]) ?? yearNow, month + 1, day, .day, calendar)
        }
        if let m = groups("(\(year))?\\s*(\(number))月(?:\\s*(\(number))[日号])?", in: text),
           let month = integer(m[2]) {
            let y = m[1].isEmpty ? yearNow : (yearOffsets[m[1]].map { yearNow + $0 } ?? integer(String(m[1].dropLast())))
            guard let y else { return nil }
            return dates(y, month, integer(m[3]) ?? 1, m[3].isEmpty ? .month : .day, calendar)
        }
        if let m = groups("(\(number))年", in: text), m[1].count == 4, let y = integer(m[1]) {
            return dates(y, 1, 1, .year, calendar)
        }
        if allowDay, let m = groups(day, in: text), let day = integer(m[1]) {
            return dates(yearNow, calendar.component(.month, from: now), day, .day, calendar)
        }
        return nil
    }

    private static func dates(_ y: Int, _ m: Int, _ d: Int, _ unit: Calendar.Component, _ c: Calendar) -> DateInterval? {
        guard (1900...2200).contains(y), (1...12).contains(m), (1...31).contains(d),
              let date = c.date(from: DateComponents(year: y, month: m, day: d)) else { return nil }
        let decoded = c.dateComponents([.year, .month, .day], from: date)
        guard decoded.year == y, decoded.month == m, decoded.day == d else { return nil }
        return c.dateInterval(of: unit, for: date)
    }

    private static func integer(_ s: String) -> Int? {
        if let n = Int(s) { return n }
        let digits: [Character: Int] = ["零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
                                         "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]
        if let ten = s.firstIndex(of: "十") {
            let before = s[..<ten]
            let after = s[s.index(after: ten)...]
            guard before.count <= 1, after.count <= 1 else { return nil }
            return (before.first.flatMap { digits[$0] } ?? 1) * 10 + (after.first.flatMap { digits[$0] } ?? 0)
        }
        let values = s.compactMap { digits[$0] }
        guard !values.isEmpty, values.count == s.count else { return nil }
        return values.reduce(0) { $0 * 10 + $1 }
    }

    private static func groups(_ pattern: String, in text: String) -> [String]? {
        guard let matcher = try? NSRegularExpression(pattern: "^(?:\(pattern))$"),
              let match = matcher.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (0..<match.numberOfRanges).map {
            guard let range = Range(match.range(at: $0), in: text) else { return "" }
            return String(text[range])
        }
    }
}

struct PhotoPlace: Sendable {
    let title: String
    let country: String
    let latitude: Double
    let longitude: Double
    let radius: Double
    let population: Int

    var label: String {
        let region = Locale(identifier: "zh_CN").localizedString(forRegionCode: country) ?? country
        return "\(title)（\(region)，约 \(Int(radius / 1000)) 公里内）"
    }

    func contains(_ coordinate: CLLocationCoordinate2D) -> Bool {
        CLLocation(latitude: latitude, longitude: longitude)
            .distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)) <= radius
    }
}

struct PhotoPlaceCatalog: Sendable {
    private var cities: [PhotoPlace] = []
    private var aliases: [String: Int] = [:]
    static let bundled: URL? = Bundle.main.url(forResource: "PhotoPlaces", withExtension: "tsv")
    private static let locationCue = try! NSRegularExpression(
        pattern: #"(?:拍于|摄于|在|于|\btaken in |\bfrom )"#, options: .caseInsensitive)

    init(url: URL?) throws {
        guard let url else { throw DeviceAIError.message("离线地点库未安装") }
        for line in try String(contentsOf: url, encoding: .utf8).split(separator: "\n") {
            let f = line.split(separator: "\t")
            guard f.count >= 8, let lat = Double(f[3]), let lon = Double(f[4]),
                  let radius = Double(f[5]), let population = Int(f[6]) else { continue }
            let i = cities.count
            cities.append(PhotoPlace(title: String(f[1]), country: String(f[2]), latitude: lat,
                                     longitude: lon, radius: radius * 1000, population: population))
            for alias in f.dropFirst(7) where aliases[String(alias)] == nil { aliases[String(alias)] = i }
        }
        guard !cities.isEmpty else { throw DeviceAIError.message("离线地点库为空") }
    }

    func resolve(_ input: String) -> PhotoPlace? {
        let key = Self.key(input)
        if let i = aliases[key] { return cities[i] }
        if key.hasSuffix("市"), let i = aliases[String(key.dropLast())] { return cities[i] }
        return nil
    }

    func explicitlyNamed(in query: String) -> String? {
        // An exact city after a location cue is a conservative fallback when
        // the model misses a place. A city inside a food name is only visual.
        for match in Self.locationCue.matches(in: query, range: NSRange(query.startIndex..., in: query)) {
            guard let range = Range(match.range, in: query) else { continue }
            let tail = query[range.upperBound...].drop(while: \.isWhitespace).prefix(40)
            for length in stride(from: tail.count, through: 2, by: -1) {
                let text = String(tail.prefix(length))
                // Avoid matching "Paris" as a prefix of "Parish", for example.
                if let next = tail.dropFirst(length).first, next.isASCII && next.isLetter,
                   text.last?.isASCII == true { continue }
                if resolve(text) != nil { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
            }
        }
        return nil
    }

    func namedCaptureLocation(in query: String) -> String? {
        let pattern = #"(?:在|于)\s*([\p{Han}A-Za-z0-9·・ ]{2,32}?)\s*(?:拍摄|拍下|拍过|拍的|拍了|摄于)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: query, range: NSRange(query.startIndex..., in: query)),
              let range = Range(match.range(at: 1), in: query) else { return nil }
        let name = String(query[range]).trimmingCharacters(in: .whitespacesAndNewlines)
        // A recognized city at the start establishes a geographic clue while
        // preserving any more specific place attached to it.
        for length in stride(from: name.count, through: 2, by: -1) {
            if resolve(String(name.prefix(length))) != nil { return name }
        }
        return nil
    }

    static func key(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

actor PhotoMetadataStore {
    private var placeCatalog: PhotoPlaceCatalog?

    func catalog() throws -> PhotoPlaceCatalog {
        if let placeCatalog { return placeCatalog }
        let result = try PhotoPlaceCatalog(url: PhotoPlaceCatalog.bundled)
        placeCatalog = result
        return result
    }

    func read(_ url: URL) -> PhotoCaptureMetadata { PhotoCaptureMetadata.read(url) }

    func quickPlan(_ input: String) throws -> PhotoSearchPlan? {
        let catalog = try catalog()
        guard let fields = PhotoSearchPlan.quickFields(input, catalog: catalog) else { return nil }
        return PhotoSearchPlan.build(fields, catalog: catalog)
    }

    func plan(for fields: PhotoQueryFields) throws -> PhotoSearchPlan {
        PhotoSearchPlan.build(fields, catalog: try catalog())
    }

    func groundedPlan(_ fields: PhotoQueryFields?, in query: String) throws -> PhotoSearchPlan {
        let catalog = try catalog()
        return PhotoSearchPlan.build(PhotoSearchPlan.ground(fields, in: query, catalog: catalog), catalog: catalog)
    }
}

struct PhotoSearchPlan: Sendable {
    let fields: PhotoQueryFields
    let window: PhotoDateWindow?
    let place: PhotoPlace?

    var usesMetadata: Bool { !fields.date.isEmpty || !fields.place.isEmpty }
    var invalidDate: Bool { !fields.date.isEmpty && window == nil }

    func matches(_ meta: PhotoCaptureMetadata) -> Bool {
        if invalidDate { return false }
        if let window, meta.capturedAt.map(window.contains) != true { return false }
        if !fields.place.isEmpty {
            let key = PhotoPlaceCatalog.key(fields.place)
            if meta.placeNames.contains(where: { PhotoPlaceCatalog.key($0) == key }) { return true }
            guard let coord = meta.coordinate, let place else { return false }
            return place.contains(coord)
        }
        return true
    }

    static func build(_ fields: PhotoQueryFields, catalog: PhotoPlaceCatalog, now: Date = Date(),
                      timeZone: TimeZone = .current) -> Self {
        let clean = PhotoQueryFields(date: tidy(fields.date), place: tidy(fields.place), visual: tidy(fields.visual))
        return PhotoSearchPlan(fields: clean, window: PhotoDateParser.resolve(clean.date, now: now, timeZone: timeZone),
                               place: catalog.resolve(clean.place))
    }

    /// Use rules when capture clues are explicit. A plain visual description
    /// can go straight to CLIP, as in PhotoSearcher.
    static func quickFields(_ original: String, catalog: PhotoPlaceCatalog) -> PhotoQueryFields? {
        var remaining = tidy(PhotoDateParser.normalized(original))
        let dates = PhotoDateParser.ranges(in: remaining)
        guard dates.count <= 1 else { return nil }
        var date = ""
        if let range = dates.first {
            // A year followed by a season or vague period is not a whole-year request.
            if remaining[range.upperBound...].range(of: #"^\s*(?:春天|夏天|秋天|冬天|暑假|寒假|年底|年初|国庆|春节)"#,
                                                     options: .regularExpression) != nil { return nil }
            date = String(remaining[range])
            var lower = range.lowerBound
            if let cue = remaining[..<lower].range(of: #"\b(?:on|during|in)\s+$"#, options: [.regularExpression, .caseInsensitive]) {
                lower = cue.lowerBound
            }
            remaining.replaceSubrange(lower..<range.upperBound, with: " ")
        }
        remaining = tidy(remaining.replacingOccurrences(of: requestPrefix, with: "", options: [.regularExpression, .caseInsensitive]))
        var place = ""
        if let match = capturePhrase.firstMatch(in: remaining, range: NSRange(remaining.startIndex..., in: remaining)),
           let nameRange = Range(match.range(at: 1), in: remaining), let clause = Range(match.range, in: remaining) {
            let name = tidy(String(remaining[nameRange]))
            if catalog.resolve(name) != nil {
                place = name
                remaining.replaceSubrange(clause, with: " ")
            } else if !generalScenes.contains(PhotoPlaceCatalog.key(name)) { return nil }
        } else if let match = englishPlace.firstMatch(in: remaining, range: NSRange(remaining.startIndex..., in: remaining)),
                  let nameRange = Range(match.range(at: 1), in: remaining), let clause = Range(match.range, in: remaining) {
            let name = tidy(String(remaining[nameRange]))
            if catalog.resolve(name) != nil {
                place = name
                remaining.replaceSubrange(clause, with: " ")
            } else if remaining.range(of: #"\b(?:taken|shot)\s+(?:in|at)\s+"#, options: [.regularExpression, .caseInsensitive]) != nil {
                return nil
            }
        } else {
            // "去年十一月东京的夜景" and "在杭州的小狗", while a city in
            // "北京烤鸭" or elsewhere in the visual wording is not a GPS filter.
            let probe = tidy(remaining)
            let prefix = probe.hasPrefix("在") || probe.hasPrefix("于") ? String(probe.dropFirst()) : probe
            if let delimiter = prefix.firstIndex(of: "的"), (prefix != probe || !date.isEmpty) {
                let name = tidy(String(prefix[..<delimiter]))
                if catalog.resolve(name) != nil {
                    place = name
                    remaining = String(prefix[prefix.index(after: delimiter)...])
                }
            }
            if place.isEmpty, !date.isEmpty, catalog.resolve(prefix) != nil {
                place = prefix
                remaining = ""
            }
        }
        if place.isEmpty, remaining.range(of: #"拍于|摄于"#,
                                           options: .regularExpression) != nil { return nil }
        // Removing capture clues should not also strip objects, text, or visual locations.
        return PhotoQueryFields(date: date, place: place, visual: visualClue(remaining))
    }

    private static let requestPrefix = #"^(?:\s|帮我|给我|请|查找|找一下|看看|找|搜索|show me\s+|find\s+)+"#
    private static let generalScenes: Set<String> = ["公园", "海边", "沙滩", "草地", "街上", "室内", "室外", "山上", "水里",
                                     "park", "the park", "the beach", "beach", "grass", "indoors", "outdoors"]
    private static let capturePhrase = try! NSRegularExpression(
        pattern: #"(?:拍于|摄于|在|于)\s*([\p{Han}A-Za-z0-9·・ ]{2,32}?)\s*(?:拍摄的|拍的|拍摄|拍过的|拍下的|拍了的|拍过|拍下|拍了)"#)
    private static let englishPlace = try! NSRegularExpression(
        pattern: #"\b(?:(?:taken|shot)\s+(?:in|at)|from|in)\s+([\p{L}.'’ -]{2,40}?)\s*$"#, options: .caseInsensitive)

    private static func visualClue(_ input: String) -> String {
        let trimmed = tidy(input).replacingOccurrences(of: requestPrefix, with: "", options: [.regularExpression, .caseInsensitive])
        let cleaned = tidy(trimmed.replacingOccurrences(
            of: #"^(?:\s|拍摄?的|拍到的|的|所有|(?:my\s+)?photos?\s+of\s+)+|(?:的照片|的图像|的图片|照片|图片|photographs?|photos?)\s*$"#,
            with: "", options: [.regularExpression, .caseInsensitive]))
        return ["在", "的", "拍的", "所有", "the", "a"].contains(cleaned.lowercased()) ? "" : cleaned
    }

    static func ground(_ prediction: PhotoQueryFields?, in original: String, catalog: PhotoPlaceCatalog) -> PhotoQueryFields {
        let query = PhotoDateParser.normalized(original)
        func grounded(_ value: String?) -> String? {
            guard let value, !value.isEmpty, let range = query.range(of: PhotoDateParser.normalized(tidy(value)),
                   options: .caseInsensitive), !range.isEmpty else { return nil }
            return String(query[range])
        }
        let extractedDate = PhotoDateParser.extract(from: query)
        let modelDate = grounded(prediction?.date).flatMap { candidate in
            PhotoDateParser.resolve(candidate) != nil || PhotoDateParser.extract(from: candidate) != nil ? candidate : nil
        }
        let date: String
        if let exact = extractedDate, modelDate == nil || exact.localizedCaseInsensitiveContains(modelDate ?? "") {
            date = exact
        } else { date = modelDate ?? "" }
        let modelPlace = grounded(prediction?.place)
        let genericPlace = modelPlace.map { generalScenes.contains(PhotoPlaceCatalog.key($0)) } ?? false
        let explicitPlace = catalog.namedCaptureLocation(in: query) ?? catalog.explicitlyNamed(in: query)
        let chosenPlace = modelPlace.flatMap { candidate -> String? in
            guard !genericPlace, let range = query.range(of: candidate, options: .caseInsensitive) else { return nil }
            let before = String(query[..<range.lowerBound].suffix(20)).lowercased()
            let after = String(query[range.upperBound...].prefix(5))
            let hasLocationCue = ["在", "于", "从", "in ", "from ", "at "].contains(where: { before.hasSuffix($0) })
            let followedByCapture = ["拍", "摄", "taken"].contains(where: { after.hasPrefix($0) })
            let appearsInImage = ["拍到", "看到", "写着", "印着", "画着", "写有"].contains(where: { before.hasSuffix($0) })
            if appearsInImage && !hasLocationCue { return nil }
            if (prediction?.visual.localizedCaseInsensitiveContains(candidate) ?? false) && !hasLocationCue { return nil }
            return catalog.resolve(candidate) != nil || hasLocationCue || followedByCapture ? candidate : nil
        }
        let place: String
        if let explicitPlace, let chosenPlace, explicitPlace.localizedCaseInsensitiveContains(chosenPlace) {
            place = explicitPlace
        } else { place = chosenPlace ?? explicitPlace ?? "" }
        let inconsistent = (!tidy(prediction?.date ?? "").isEmpty && modelDate == nil && date.isEmpty)
            || (!tidy(prediction?.place ?? "").isEmpty && chosenPlace == nil && place.isEmpty)
        let sourceVisual = genericPlace || inconsistent ? query : (prediction?.visual ?? query)
        var visual = sourceVisual
        for term in [date, place] where !term.isEmpty {
            visual = visual.replacingOccurrences(of: term, with: "", options: .caseInsensitive)
        }
        visual = visual.replacingOccurrences(
            of: #"^(?:帮我|给我|请|查找|找一下|看看|找|搜索|拍的|在|的|show me\s+|find\s+|photos? of\s+)+|(?:拍的|的照片|的图像|的图片|的图|照片|图片|photographs?|photos?)$"#,
            with: "", options: [.regularExpression, .caseInsensitive])
        visual = tidy(visual)
        if ["在", "的", "拍的", "找的", "所有"].contains(visual) { visual = "" }
        return PhotoQueryFields(date: date, place: place, visual: visual)
    }

    static func tidy(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "，。！；、,;!?")))
    }
}
