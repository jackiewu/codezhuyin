import Foundation

/// 組字區元素：一個已完成的注音音節，或一段直出文字（英文、標點）。
public enum Element: Equatable, Sendable {
    case reading(String)  // canonical 注音（含調號），如 "ㄋㄧˇ"
    case literal(String)  // 直出片段，原樣上屏

    public var readingValue: String? {
        if case .reading(let r) = self { return r }
        return nil
    }
}

/// 詞圖上走出來的一段：elements[start..<start+length] 對應的詞
public struct DecodedSegment: Equatable, Sendable {
    public let start: Int
    public let length: Int
    public let value: String
    public let reading: String?  // literal 段為 nil

    public init(start: Int, length: Int, value: String, reading: String?) {
        self.start = start
        self.length = length
        self.value = value
        self.reading = reading
    }

    public var end: Int { start + length }
}

/// 整句解碼：音節串 → 詞圖 → 最佳路徑（有語言模型時是 bigram Viterbi，沒有時是 unigram 分數 DP）。
/// pin（使用者指定的候選）強制走過，等長重疊的其他節點一律跳過。
public struct SentenceDecoder {
    private let lexicon: Lexicon
    /// 使用者學習加權：(讀音, 詞) → 額外分數
    public var scoreBonus: ((String, String) -> Double)?
    /// 使用者自造詞：讀音 → 額外候選（與內建詞庫合流）
    public var extraUnigrams: ((String) -> [Unigram])?
    /// 使用者語料的詞對加分：(前詞, 後詞) → 加分（沒打過就 0）
    public var transitionBonus: ((String, String) -> Double)?
    /// 詞對加分的權重：2.0 由 --eval --train 掃描而得
    /// （同句打 1 次 87%、3 次 96%；未學過的句子完全不受影響）
    public var transitionWeight = 2.0
    /// 每個跨距取幾個候選進詞圖：>1 才讓上下文有選擇餘地（有語言模型時用 lmCandidateDepth）
    public var candidateDepth = 4
    /// 詞語接續模型（BopoMola 通語 bigram）：有它時每個詞的分數改成
    /// λ·ln P(詞|前一詞) + (1−λ)·詞庫分數，路徑最後加句尾項，不再用 nodePenalty。
    /// nil＝舊的 unigram 組字（沒有模型檔時）
    public var languageModel: BigramModel?
    /// 語言模型的權重 λ：0.7 由 BopoMola CC0 評測集掃描而得（0.5／0.6／0.7／0.8）
    public var lambda = 0.7
    /// 有語言模型時每個跨距試幾個詞（同 BopoMola PER_KEY）
    public var lmCandidateDepth = 12
    /// 游標前的文字（組字開始時由殼層讀，只取同一行）：
    /// 結尾的漢字當第一個詞的前一詞；裡面的相鄰兩字在候選路徑重現就加分
    public var leftContext = ""
    /// 前文重現的加分（每對相鄰漢字）：BopoMola RECUR_BETA = 2（log10）換成 ln
    private let recurrenceBonus = 2 * M_LN10
    /// 常用詞優先表的詞每用到一次加的分（ln）：有語言模型時詞庫分數只佔 (1−λ)，
    /// 表上「只領先同音詞 0.01」的安排被語料統計蓋掉（程式→城市、上線、匯出）。
    /// 1.0 由 --eval 掃描（0.5～4）：再大就把「上限」改成「上線」（同 BopoMola word-boost.tsv）
    public var preferredBonus = 1.0
    /// 罕用讀音的單字（Lexicon.isRareReading）每用到一次扣的分（ln）：語言模型不看讀音，
    /// 只知道「有」比「又」常見得多，打 ㄧㄡˋ 就組出「有」、打 ㄉㄧˋ 組出「的」。
    /// 6 由 --eval 掃描（6～20 結果相同）；候選字窗照舊列得到這些字，使用者選過的（學習加分）不扣
    public var rareReadingPenalty = 6.0
    /// 相似音（ㄓㄗ、ㄕㄙ、ㄣㄥ…互通）：開啟後打錯也找得到字
    public var fuzzyEnabled = false
    /// 相似音候選的罰分：確保正確讀音永遠排在前面，只在沒有更好選擇時遞補
    private let fuzzyPenalty = -6.0
    /// 未知讀音（詞庫查不到的單音節）的懲罰分數
    private let unknownPenalty = -17.0
    /// 每節點固定罰分：偏好長詞路徑，補償 unigram 獨立性假設低估長詞的問題。
    /// −2.0 由 codezhuyin-cli --eval 對 90 句自然語句掃描而得（80%→83%）。
    /// ponytail: 從詞庫片語推的 char-bigram 實測會倒退（見 commit 說明），
    /// 真要再進一步需要連續文本語料的詞對統計。
    private let nodePenalty = -2.0

    public init(lexicon: Lexicon) {
        self.lexicon = lexicon
    }

    /// 詞圖搜尋跨距：至少留 6，使用者自造詞不受小詞庫的 maxSpan 限制
    private var searchSpan: Int { max(lexicon.maxSpan, 6) }

    private func adjusted(_ unigram: Unigram, reading: String) -> Double {
        unigram.score + (scoreBonus?(reading, unigram.value) ?? 0)
    }

    /// 內建詞庫＋使用者詞＋相似音變體合流，同值保留調整後分數較高者
    /// - Parameter fuzzy: 要不要併入相似音變體（候選字窗要；整句組字只在正確讀音查不到時才要）
    private func allUnigrams(_ reading: String, fuzzy: Bool = true) -> [Unigram] {
        let extras = extraUnigrams?(reading) ?? []
        let withFuzzy = fuzzy && fuzzyEnabled
        guard withFuzzy || !extras.isEmpty else { return lexicon.unigrams(reading) }
        var pool = lexicon.unigrams(reading) + extras
        if withFuzzy {
            for variant in FuzzyReading.variants(of: reading) {
                pool += lexicon.unigrams(variant).map {
                    Unigram(value: $0.value, score: $0.score + fuzzyPenalty)
                }
            }
        }
        var best: [String: Unigram] = [:]
        for unigram in pool {
            if let current = best[unigram.value],
               adjusted(current, reading: reading) >= adjusted(unigram, reading: reading) {
                continue
            }
            best[unigram.value] = unigram
        }
        return Array(best.values)
    }

    /// 整句組字用的詞：正確讀音（含使用者詞、情境詞）查得到就只用它們，查不到才讓相似音遞補。
    /// 相似音的罰分是詞庫分數上的 −6，但有語言模型時詞庫分數只佔 (1−λ)，罰分會被常用字的接續機率蓋過
    /// （打 ㄌㄧˇ 組出 ㄋㄧˇ 的「你」）；所以不靠罰分，直接不讓它跟正確讀音的字比。
    private func walkUnigrams(_ reading: String) -> [Unigram] {
        let exact = allUnigrams(reading, fuzzy: false)
        return exact.isEmpty ? allUnigrams(reading) : exact
    }

    /// 詞圖上的一個狀態：以某位置結尾的節點，及走到它的最佳分數與回溯指標
    private struct State {
        let segment: DecodedSegment
        let score: Double
        let prevIndex: Int  // states[segment.start] 的索引；-1 代表句首
        /// 下一個詞看到的前文（語言模型用；英文、標點等直出片段後面重新從句首算）
        var context: BigramModel.Context = .none
    }

    /// 有語言模型時，一次組字共用的查詢結果
    private struct LMScope {
        let model: BigramModel
        let lambda: Double
        let start: BigramModel.Context
        let recurring: Set<String>
        let sentenceStart: BigramModel.Context
        var ids: [String: Int?] = [:]

        mutating func id(_ word: String) -> Int? {
            if let cached = ids[word] { return cached }
            let found = model.wordID(word)
            ids[word] = found
            return found
        }
    }

    private static func isHan(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x3134F: return true
        default: return false
        }
    }

    /// 游標前文 → 第一個詞的前一詞：結尾連續的至多 2 個漢字，先試整段、再試最後一個字，
    /// 模型裡有接續資料才算；否則從句首算（BopoMola decoder.md §4.3）
    static func historyWord(_ text: String, model: BigramModel) -> String {
        var tail: [Unicode.Scalar] = []
        for scalar in text.unicodeScalars.reversed() {
            guard isHan(scalar), tail.count < 2 else { break }
            tail.insert(scalar, at: 0)
        }
        guard !tail.isEmpty else { return BigramModel.sentenceStart }
        let whole = String(String.UnicodeScalarView(tail))
        if model.hasContext(whole) { return whole }
        let last = String(String.UnicodeScalarView([tail.last!]))
        if model.hasContext(last) { return last }
        return BigramModel.sentenceStart
    }

    /// 前文最後 64 個字裡兩個都是漢字的相鄰字對（BopoMola decoder.md §4.6）
    static func recurringPairs(_ text: String) -> Set<String> {
        let scalars = Array(text.unicodeScalars.suffix(64))
        guard scalars.count >= 2 else { return [] }
        var pairs = Set<String>()
        for i in 0..<(scalars.count - 1) where isHan(scalars[i]) && isHan(scalars[i + 1]) {
            pairs.insert(String(String.UnicodeScalarView([scalars[i], scalars[i + 1]])))
        }
        return pairs
    }

    /// 文字裡有幾個相鄰字對出現在前文（頭一個字可以是前一個詞的最後一個字）
    private func recurrenceCount(_ text: String, after previous: String?, in pairs: Set<String>) -> Int {
        guard !pairs.isEmpty else { return 0 }
        var chars = Array(text)
        if let last = previous?.last { chars.insert(last, at: 0) }
        guard chars.count >= 2 else { return 0 }
        var count = 0
        for i in 0..<(chars.count - 1) where pairs.contains(String([chars[i], chars[i + 1]])) {
            count += 1
        }
        return count
    }

    /// Viterbi：逐節點保留狀態，轉移時加上使用者語料的詞對加分
    public func walk(_ elements: [Element], pins: [DecodedSegment] = []) -> [DecodedSegment] {
        let n = elements.count
        guard n > 0 else { return [] }

        var states = [[State]](repeating: [], count: n + 1)
        var lm: LMScope? = languageModel.map { model in
            let history = Self.historyWord(leftContext, model: model)
            return LMScope(
                model: model,
                lambda: lambda,
                start: model.context(of: history),
                recurring: Self.recurringPairs(leftContext),
                sentenceStart: model.context(of: BigramModel.sentenceStart)
            )
        }
        let penalty = lm == nil ? nodePenalty : 0

        // 只「跨過」pin 邊界的詞段不能走；以 pin 開頭、而且開頭幾個字跟 pin 一樣的詞可以走：
        // 先選了「私」再打 ㄧㄠˋ，要能組出詞庫裡的「私鑰」，而不是被釘死成「私」＋「要」。
        // pin 在詞中間或詞尾（世界 → 單選「界」）仍照舊拆開：那是使用者刻意改字
        func conflictsWithPin(start: Int, end: Int) -> Bool {
            pins.contains { pin in
                let overlaps = pin.start < end && start < pin.end
                let exact = pin.start == start && pin.end == end
                let leading = start == pin.start && pin.end <= end
                return overlaps && !exact && !leading
            }
        }
        func containedPins(start: Int, end: Int) -> [DecodedSegment] {
            pins.filter { $0.start == start && $0.end < end }
        }

        for end in 1...n {
            let earliest = max(0, end - searchSpan)
            for start in earliest..<end {
                guard start == 0 || !states[start].isEmpty else { continue }
                guard !conflictsWithPin(start: start, end: end) else { continue }
                let inner = containedPins(start: start, end: end)
                var candidates = nodes(elements, start: start, end: end, pins: pins)
                if !inner.isEmpty {
                    // 一個音節一個字才能對位；吻合的詞跟 pin 同等待遇（0 分），同分時仍依詞頻排
                    candidates = candidates.compactMap { node in
                        let chars = Array(node.segment.value)
                        guard chars.count == end - start, inner.allSatisfy({ pin in
                            String(chars[(pin.start - start)..<(pin.end - start)]) == pin.value
                        }) else { return nil }
                        return Node(segment: node.segment, score: node.score * 0.01, usesModel: false)
                    }
                }
                for node in candidates {
                    let base = node.score + penalty
                    // 這個詞之後的前文：直出片段（英文、標點）後面從句首重新算
                    let isText = node.segment.reading != nil
                    let wordID = isText ? lm?.id(node.segment.value) : nil
                    let nextContext: BigramModel.Context = lm.map { scope in
                        isText ? scope.model.context(of: wordID) : scope.sentenceStart
                    } ?? .none
                    // 語言模型的分數：λ·ln P(詞|前一詞) + (1−λ)·詞庫分數（ln）。使用者欽點的詞
                    // 與 pin 底下的詞維持原本的固定分數，只當後面的詞的前文
                    func scored(after context: BigramModel.Context) -> Double {
                        guard let scope = lm, node.usesModel else { return base }
                        let p = scope.model.probability(
                            of: wordID, after: context, backoff: exp(node.score), kneserNey: !node.boosted)
                        return scope.lambda * log(max(p, 1e-300)) + (1 - scope.lambda) * node.score
                            + (node.preferred ? preferredBonus : 0) - (node.rare ? rareReadingPenalty : 0)
                    }
                    func recurrence(after previous: String?) -> Double {
                        guard let scope = lm, isText else { return 0 }
                        return recurrenceBonus * Double(recurrenceCount(node.segment.value, after: previous, in: scope.recurring))
                    }
                    if start == 0 {
                        let score = scored(after: lm?.start ?? .none) + recurrence(after: nil)
                        states[end].append(State(segment: node.segment, score: score, prevIndex: -1, context: nextContext))
                        continue
                    }
                    var bestScore = -Double.infinity
                    var bestPrev = -1
                    for (index, previous) in states[start].enumerated() {
                        let bonus = transitionBonus.map {
                            transitionWeight * $0(previous.segment.value, node.segment.value)
                        } ?? 0
                        let joined = previous.segment.reading != nil ? previous.segment.value : nil
                        let score = previous.score + scored(after: previous.context) + recurrence(after: joined) + bonus
                        if score > bestScore {
                            bestScore = score
                            bestPrev = index
                        }
                    }
                    if bestPrev >= 0 {
                        states[end].append(State(segment: node.segment, score: bestScore, prevIndex: bestPrev, context: nextContext))
                    }
                }
            }
        }

        var result: [DecodedSegment] = []
        var position = n
        // 句尾項：λ·ln P(</s>|最後一個詞)（最後是直出片段就不加）
        func closing(_ state: State) -> Double {
            guard let scope = lm, state.segment.reading != nil else { return state.score }
            return state.score + scope.lambda * log(max(scope.model.endProbability(after: state.context), 1e-300))
        }
        var index = states[n].enumerated().max { closing($0.element) < closing($1.element) }?.offset ?? -1
        while position > 0, index >= 0 {
            let state = states[position][index]
            result.append(state.segment)
            position = state.segment.start
            index = state.prevIndex
        }
        let walked = Array(result.reversed())
        return lm == nil ? walked : learnedSingle(elements, pins: pins, instead: walked)
    }

    /// 只打一個音時，選過的字優先：語言模型下詞庫分數只佔 (1−λ)，單字又被限制「最多剛好當上第一名」，
    /// 學習加分幾乎不起作用（選過「地」，單打 ㄉㄧˋ 還是「第」）。
    /// 只管單獨一個音：句子裡的字照舊由前後文決定，選字加分不拆詞（單字全面加分會把「再」改成「在」這類，評測改壞幾十句）。
    /// 選過的字（含學習加分）要比語言模型選的字（含它的學習加分）分數高才換，沒有語言模型時同樣的門檻
    private func learnedSingle(_ elements: [Element], pins: [DecodedSegment], instead walked: [DecodedSegment]) -> [DecodedSegment] {
        guard elements.count == 1, pins.isEmpty, case .reading(let reading) = elements[0],
              let current = walked.first, walked.count == 1 else { return walked }
        let unigrams = walkUnigrams(reading)
        let currentScore = unigrams.first { $0.value == current.value }.map { adjusted($0, reading: reading) } ?? -.infinity
        let learned = unigrams
            .filter { adjusted($0, reading: reading) > $0.score && adjusted($0, reading: reading) > currentScore }
            .max { adjusted($0, reading: reading) < adjusted($1, reading: reading) }
        guard let learned else { return walked }
        return [DecodedSegment(start: 0, length: 1, value: learned.value, reading: reading)]
    }

    /// 候選字窗用：從 start 起所有跨距的候選，長詞在前、同長依分數（含學習加權）
    public func candidateSegments(_ elements: [Element], start: Int) -> [DecodedSegment] {
        var segments: [DecodedSegment] = []
        for length in stride(from: min(elements.count - start, searchSpan), through: 1, by: -1) {
            guard let reading = joinedReading(elements, start: start, end: start + length) else { continue }
            let ranked = allUnigrams(reading)
                .sorted { adjusted($0, reading: reading) > adjusted($1, reading: reading) }
            for unigram in ranked {
                segments.append(DecodedSegment(start: start, length: length, value: unigram.value, reading: reading))
            }
        }
        return segments
    }

    /// 按 ↓ 開的候選：先列從詞段開頭起算的整個詞（「一件」「一見」），
    /// 再列「結束在游標左邊那個字」的較短詞與單字（「件」「鍵」），最後才是其餘從開頭起算的短詞與單字。
    /// 這樣游標停在「一件」後面時，「件」可以單獨換成「鍵」，不用先把游標移回去。
    public func candidateSegments(_ elements: [Element], segmentStart start: Int, length: Int, index: Int) -> [DecodedSegment] {
        let fromStart = candidateSegments(elements, start: start)
        guard index > start else { return fromStart }
        var tail: [DecodedSegment] = []
        for tailStart in (start + 1)...index {
            guard let reading = joinedReading(elements, start: tailStart, end: index + 1) else { continue }
            tail += allUnigrams(reading)
                .sorted { adjusted($0, reading: reading) > adjusted($1, reading: reading) }
                .map { DecodedSegment(start: tailStart, length: index + 1 - tailStart, value: $0.value, reading: reading) }
        }
        let whole = fromStart.filter { $0.length >= length }
        return whole + tail + fromStart.filter { $0.length < length }
    }

    private struct Node {
        let segment: DecodedSegment
        let score: Double
        /// 照語言模型打分（詞庫裡的詞）；pin、直出片段、查不到的讀音維持固定分數
        var usesModel = true
        /// 使用者學過、分數被加過的詞：語言模型不套承接，加分才不會被縮回去
        var boosted = false
        /// 常用詞優先表的詞
        var preferred = false
        /// 罕用讀音的單字（打 ㄧㄡˋ 的「有」）
        var rare = false
    }

    private func nodes(_ elements: [Element], start: Int, end: Int, pins: [DecodedSegment]) -> [Node] {
        // pin 精確命中：只走 pin
        if let pin = pins.first(where: { $0.start == start && $0.end == end }) {
            return [Node(segment: pin, score: 0, usesModel: false)]  // 使用者欽點，分數歸零（最高待遇）
        }
        let length = end - start
        if length == 1, case .literal(let text) = elements[start] {
            return [Node(segment: DecodedSegment(start: start, length: 1, value: text, reading: nil), score: -0.1, usesModel: false)]
        }
        guard let reading = joinedReading(elements, start: start, end: end) else { return [] }
        let unigrams = walkUnigrams(reading)
        if !unigrams.isEmpty {
            // 單音節的選字加分只用來在同音字之間排先後，最多讓它剛好當上這個音的第一名，
            // 不能把詞拆散：「是」選過幾十次，加分會大到「測」＋「是」贏過詞庫的「測試」
            let top = length == 1 ? unigrams.map(\.score).max() : nil
            func walkScore(_ unigram: Unigram) -> Double {
                let full = adjusted(unigram, reading: reading)
                guard let top else { return full }
                let bonus = full - unigram.score
                return min(full, max(unigram.score, top + 0.01 * bonus))
            }
            // 取前 K 名進詞圖：只留第一名的話，詞對加分沒有可選的對象
            let ranked = unigrams
                .sorted { walkScore($0) > walkScore($1) }
                .prefix(max(1, languageModel == nil ? candidateDepth : lmCandidateDepth))
            return ranked.map { unigram in
                Node(
                    segment: DecodedSegment(start: start, length: length, value: unigram.value, reading: reading),
                    score: walkScore(unigram),
                    boosted: walkScore(unigram) > unigram.score,
                    preferred: unigram.preferred,
                    rare: length == 1 && walkScore(unigram) <= unigram.score
                        && lexicon.isRareReading(reading, unigram.value)
                )
            }
        }
        if length == 1 {
            // 詞庫沒有的讀音：原樣顯示注音，重罰但仍可通行
            return [Node(segment: DecodedSegment(start: start, length: 1, value: reading, reading: reading), score: unknownPenalty, usesModel: false)]
        }
        return []
    }

    private func joinedReading(_ elements: [Element], start: Int, end: Int) -> String? {
        var parts: [String] = []
        for index in start..<end {
            guard let reading = elements[index].readingValue else { return nil }
            parts.append(reading)
        }
        return parts.joined(separator: "-")
    }
}
