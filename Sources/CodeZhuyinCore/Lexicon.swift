import Foundation

/// 詞庫單元：一個讀音底下的候選詞與分數（ln 機率，越大越常見）
public struct Unigram: Equatable, Sendable {
    public let value: String
    public let score: Double
    /// 常用詞優先表（scripts/preferred-words.txt）的詞：整句選字時另外加分，
    /// 免得語料統計把工作用語蓋掉（單打 ㄔㄥˊ ㄕˋ 出「城市」而不是「程式」）
    public let preferred: Bool

    public init(value: String, score: Double, preferred: Bool = false) {
        self.value = value
        self.score = score
        self.preferred = preferred
    }
}

/// 詞庫：data.txt 格式（`讀音 詞 分數`，讀音的音節以 - 連接；第四欄 `*` 是常用詞優先表的詞）。
/// 載入後唯讀，可跨執行緒共享。
public final class Lexicon: Sendable {
    private let map: [String: [Unigram]]
    /// 單字 → 它的讀音（常用的在前）：幫情境詞推注音用
    private let charReadings: [String: [String]]
    /// 詞庫中最長的詞（音節數），詞圖搜尋的跨距上限
    public let maxSpan: Int
    /// 罕用讀音的單字（key 是「讀音 字」）：整句選字有語言模型時另外扣分，見 isRareReading
    private let rareReadings: Set<String>

    /// 罕用讀音：單字在這個讀音的分數比它最常用的讀音低 rareGap 以上，
    /// 而且詞庫裡用到這個字的多字詞，用這個讀音的（依詞頻加權）不到 rarePhraseShare。
    /// 「有 ㄧㄡˋ」「的 ㄉㄧˋ」「大 ㄉㄞˋ」「會 ㄎㄨㄞˋ」是；「長 ㄓㄤˇ」（成長、校長）、「和 ㄏㄢˋ」不是。
    /// 門檻由 --eval 四份評測集掃描（gap 4～5、share 0.02～0.1 都不改壞任何一句）
    static let rareGap = 5.0
    static let rarePhraseShare = 0.1
    /// 變調讀音（一 ㄧˊ／ㄧˋ、不 ㄅㄨˊ）照唸法打是正常的，不算罕用
    private static let sandhi: Set<String> = ["ㄧˊ 一", "ㄧˋ 一", "ㄅㄨˊ 不"]

    public init(dataText: String) {
        var building: [String: [Unigram]] = [:]
        var span = 1
        for line in dataText.split(separator: "\n") {
            if line.isEmpty || line.hasPrefix("#") { continue }
            let fields = line.split(separator: " ")
            guard fields.count == 3 || fields.count == 4, let score = Double(fields[2]) else { continue }
            let reading = String(fields[0])
            let preferred = fields.count == 4 && fields[3] == "*"
            building[reading, default: []].append(Unigram(value: String(fields[1]), score: score, preferred: preferred))
            let syllables = 1 + reading.count(where: { $0 == "-" })
            if syllables > span { span = syllables }
        }
        for key in building.keys where building[key]!.count > 1 {
            building[key]!.sort { $0.score > $1.score }
        }
        var chars: [String: [(String, Double)]] = [:]
        for (reading, unigrams) in building where !reading.contains("-") {
            for unigram in unigrams where unigram.value.count == 1 {
                chars[unigram.value, default: []].append((reading, unigram.score))
            }
        }
        charReadings = chars.mapValues { $0.sorted { $0.1 > $1.1 }.map(\.0) }
        map = building
        maxSpan = span
        rareReadings = Self.findRareReadings(building, singles: chars)
    }

    private static func findRareReadings(_ map: [String: [Unigram]], singles: [String: [(String, Double)]]) -> Set<String> {
        // 先找分數差得多的（讀音, 字），再看多字詞裡這個讀音用得多不多
        var candidates: [Character: Set<String>] = [:]
        for (char, readings) in singles {
            guard let best = readings.map(\.1).max(), let c = char.first else { continue }
            for (reading, score) in readings where best - score >= rareGap && !sandhi.contains("\(reading) \(char)") {
                candidates[c, default: []].insert(reading)
            }
        }
        guard !candidates.isEmpty else { return [] }
        var used: [Character: [String: Double]] = [:]
        var total: [Character: Double] = [:]
        for (reading, unigrams) in map where reading.contains("-") {
            let syllables = reading.split(separator: "-")
            for unigram in unigrams {
                let chars = Array(unigram.value)
                guard chars.count == syllables.count else { continue }
                let mass = exp(unigram.score)
                for (char, syllable) in zip(chars, syllables) where candidates[char] != nil {
                    total[char, default: 0] += mass
                    used[char, default: [:]][String(syllable), default: 0] += mass
                }
            }
        }
        var rare = Set<String>()
        for (char, readings) in candidates {
            let all = total[char] ?? 0
            for reading in readings where all == 0 || (used[char]?[reading] ?? 0) / all < rarePhraseShare {
                rare.insert("\(reading) \(char)")
            }
        }
        return rare
    }

    /// 這個單字在這個讀音是不是罕用讀音（打 ㄧㄡˋ 的人要的是「又」，不是「有」）
    public func isRareReading(_ reading: String, _ value: String) -> Bool {
        rareReadings.contains("\(reading) \(value)")
    }

    public convenience init(contentsOf url: URL) throws {
        self.init(dataText: try String(contentsOf: url, encoding: .utf8))
    }

    /// 依分數由高到低
    public func unigrams(_ reading: String) -> [Unigram] {
        map[reading] ?? []
    }

    /// 這個字的讀音，常用的在前（查不到是空陣列）
    public func readings(ofCharacter char: String) -> [String] {
        charReadings[char] ?? []
    }

    /// 推一個詞的注音：先找整個詞在詞庫裡的讀音（破音字選對），找不到就每個字取最常用的讀音。
    /// 每個字的候選讀音也一併回傳，讓使用者改破音字。查不到讀音的字回傳 nil
    public func guessReading(of word: String) -> (reading: String, choices: [[String]])? {
        let chars = word.map(String.init)
        let choices = chars.map { Array(readings(ofCharacter: $0).prefix(4)) }
        guard !chars.isEmpty, choices.allSatisfy({ !$0.isEmpty }) else { return nil }
        // 整詞查得到的讀音組合優先（每字最多 4 種，詞長 ≤ 6 才試，避免組合爆炸）
        if chars.count <= 6 {
            var combos: [[String]] = [[]]
            for options in choices {
                combos = combos.flatMap { prefix in options.map { prefix + [$0] } }
            }
            for combo in combos {
                let reading = combo.joined(separator: "-")
                if unigrams(reading).contains(where: { $0.value == word }) {
                    return (reading, choices)
                }
            }
        }
        return (choices.map { $0[0] }.joined(separator: "-"), choices)
    }

    public var entryCount: Int {
        map.values.reduce(0) { $0 + $1.count }
    }
}
