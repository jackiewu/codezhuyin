/// 輸入引擎：組字區狀態機。吃 KeyInput、維護元素串／游標／pin／候選窗，
/// 產出上屏文字與組字區顯示。IMK 殼層與 CLI 共用，全邏輯可單元測試。
public final class InputEngine {

    // MARK: - 對外型別

    public struct Output: Equatable, Sendable {
        public var handled: Bool
        public var commitText: String?

        static let ignored = Output(handled: false, commitText: nil)
        static let consumed = Output(handled: true, commitText: nil)
    }

    public struct Preedit: Equatable, Sendable {
        public enum Style: Equatable, Sendable {
            case converted  // 已組句文字
            case active     // 游標所在的詞（按 ↓ 會開它的候選）
            case raw        // 組字中的注音
            case caret      // 插入位置記號（見 InputEngine.caretMark）
        }
        public struct Piece: Equatable, Sendable {
            public let text: String
            public let style: Style
        }
        public let pieces: [Piece]
        public let caretUTF16: Int
        /// 游標所在詞的範圍（UTF-16 起點與長度）：組字中沒有注音時用它反白，
        /// 讓使用者看得見自己停在哪個詞。核心層零 Foundation 依賴，故不用 NSRange。
        public let activeRangeUTF16: (start: Int, length: Int)?

        public static func == (lhs: Preedit, rhs: Preedit) -> Bool {
            lhs.pieces == rhs.pieces && lhs.caretUTF16 == rhs.caretUTF16
                && lhs.activeRangeUTF16?.start == rhs.activeRangeUTF16?.start
                && lhs.activeRangeUTF16?.length == rhs.activeRangeUTF16?.length
        }

        public var text: String { pieces.map(\.text).joined() }
        public var isEmpty: Bool { pieces.isEmpty }
    }

    public struct SheetView: Equatable, Sendable {
        public struct Item: Equatable, Sendable {
            public let label: String   // 「1」〜「9」
            public let value: String
        }
        public let items: [Item]
        public let highlightedInPage: Int
        public let pageIndex: Int
        public let pageCount: Int
        /// 正在改字的詞在組字區裡的起點（UTF-16），候選窗對齊這裡
        public let anchorUTF16: Int
        /// 橫排（聯想詞）：像手機鍵盤的建議列
        public var horizontal = false
    }

    // MARK: - 狀態

    private let lexicon: Lexicon
    private var decoder: SentenceDecoder
    /// 候選字窗每頁字數（偏好設定）
    public var pageSize = 9

    private var elements: [Element] = []
    /// 每個元素當初實際按的鍵（與 elements 等長）：回頭改字時可以還原成英文原鍵（唷 → ui）
    private var elementKeys: [String] = []
    private var cursor = 0  // 元素邊界位置 0...elements.count
    private var pins: [DecodedSegment] = []
    /// 選字時順帶保住的字（選「再試」時，原本「試試看」剩下的「試看」）：照樣當 pin 走，但不算使用者改的字、不學習
    private var keptPins: [DecodedSegment] = []
    private var composer = SyllableComposer()
    private var walked: [DecodedSegment] = []

    private struct Sheet {
        /// 選字改詞（pin）、插入符號、或把某個數字元素換成另一種寫法
        enum Kind: Equatable { case words, symbols, number(index: Int) }
        var all: [DecodedSegment]
        var anchor: Int
        var highlighted: Int
        var kind = Kind.words
    }
    private var sheet: Sheet?
    /// 已由長按轉成直出的鍵：吞掉它後續的自動重複
    private var longPressKey: Character?
    /// 進行中的「數字起頭英數串」（1.62、1mm、0.4mm；空字串＝未追蹤）與期間組出的元素數
    private var numericRaw = ""
    private var numericElements = 0
    /// 這串數字已確定不是注音（12、100、2026）：之後的數字鍵直接當數字，打到字母或其他鍵才結束
    private var numericLiteral = false
    /// 英文接續段：Shift+字母或長按開啟後，後續按鍵原樣直出（大小寫、數字、
    /// 半形標點、空白），直到 Shift 單擊／Esc／方向鍵／上屏結束
    public private(set) var isInLiteralRun = false
    /// 英文段裡的反向偵測（同英文模式）：發現在打注音就自動結束英文段、改組中文
    private lazy var literalRunDetector = ChineseTypingDetector { [lexicon] reading in
        !lexicon.unigrams(reading).isEmpty
    }

    /// 中英並列選字：組字中偵測到英文時按空白／↓ 開啟，
    /// 英文大小寫變體與一聲中文字並列，數字直選
    private enum BilingualChoice: Equatable {
        case english(String)
        case tone1(display: String)
    }
    private struct BilingualSheet {
        var choices: [BilingualChoice]
        var highlighted = 0
    }
    private var bilingual: BilingualSheet?

    /// 聯想詞（像手機鍵盤）：組字中依「你打過的詞語接續」提示下一個詞。
    /// 先按 Tab 進入選擇（第一個反白），再按 1〜5 選、或再按一次 Tab 選反白的；滑鼠點任一個。
    /// 組字中的 Tab 原本就不送給 app（沒有別的用途），
    /// 而且跟英文／數字提示同一個規則「Tab＝接受小窗的提示」，所以不和任何快捷鍵衝突。
    /// 不另設「接受並送出」鍵：Enter 的組合鍵各 app 都有用途（Shift+Enter 是聊天軟體換行），
    /// 打完字習慣按它的人會被多塞一個詞。要送出就 Tab 再 Enter。
    /// ponytail: 上屏後不提示——那時 Tab 屬於 app（縮排、換欄），只剩滑鼠能選反而礙眼
    public var associationsEnabled = true
    /// 按過 Tab、等使用者選第幾個；任何其他按鍵或組字區變動都會取消
    private var associationArmed = false

    /// AI 補句：殼層非同步問 AI 後填入，顯示在提示列最前面，按 → 接受。
    /// 組字區一有變動（rewalk）就作廢，所以不會顯示過期的補句。
    public var aiCompletion: String?

    /// 全形標點開關（偏好設定）。碼注音預設關：工程師要的是鍵盤上的半形 ASCII 標點
    public var fullWidthPunctuation = false
    /// 橫式候選字窗（偏好設定）：←→ 逐項、↑↓ 翻頁
    public var horizontalCandidates = false
    /// 偵測到英文時空白＝英文＋空格、. , / ; - 照英文打（偏好設定）。關掉＝空白開中英並列選字
    public var spaceCommitsEnglish = true
    /// 反引號開符號表（偏好設定）。碼注音預設關：` 一律原樣輸出（Markdown、行內程式碼）
    public var backtickOpensSymbolSheet = false
    /// 輸出轉換（偏好設定「輸出簡體中文」）：組字區、候選窗、上屏文字都套用。
    /// 詞庫、學習資料與 AI 仍用繁體原文。核心不依賴 Foundation，轉換由殼層注入。
    public var outputTransform: ((String) -> String)?
    /// 中英之間自動加空白開關（偏好設定）：我愛mac → 我愛 mac
    public var autoSpacing = true
    /// 相似音修正開關（偏好設定）：ㄓㄗ、ㄔㄘ、ㄕㄙ、ㄌㄋ、ㄈㄏ、ㄣㄥ、ㄢㄤ 互通
    public var fuzzyReadingEnabled = false {
        didSet {
            decoder.fuzzyEnabled = fuzzyReadingEnabled
            rewalk()
        }
    }
    /// 英文自動偵測開關（偏好設定）
    public var englishHintEnabled = true
    /// 英文詞偵測器（載妥後注入；nil 時只剩覆寫啟發式）
    public var englishDetector: EnglishDetector?
    /// 使用者選字學習與自造詞（nil 時不學習）
    public var userPhrases: UserPhraseStore? {
        didSet {
            if let store = userPhrases {
                decoder.scoreBonus = { [weak store] reading, value in
                    store?.bonus(reading: reading, value: value) ?? 0
                }
                decoder.extraUnigrams = { [weak store, weak self] reading in
                    (store?.userWords(reading: reading) ?? []) + (self?.contextUnigrams?(reading) ?? [])
                }
                decoder.transitionBonus = { [weak store] previous, next in
                    store?.transitionBonus(from: previous, to: next) ?? 0
                }
            } else {
                decoder.scoreBonus = nil
                decoder.extraUnigrams = { [weak self] reading in self?.contextUnigrams?(reading) ?? [] }
                decoder.transitionBonus = nil
            }
            rewalk()
        }
    }
    /// 詞語接續模型（BopoMola 通語 bigram）：整句組字看前後詞，長串同音字才選得對。nil＝舊的 unigram 組字
    public var languageModel: BigramModel? {
        get { decoder.languageModel }
        set {
            guard newValue !== decoder.languageModel else { return }
            decoder.languageModel = newValue
            rewalk()
        }
    }
    /// 游標前的文字（殼層在組字開始時讀，只在記憶體、不存檔）：當第一個詞的前文
    public var leftContext: String {
        get { decoder.leftContext }
        set { decoder.leftContext = newValue }
    }
    /// 情境詞：讀音 → 打開的情境裡的詞（nil＝沒有情境）
    public var contextUnigrams: ((String) -> [Unigram])? {
        didSet {
            if userPhrases == nil {
                decoder.extraUnigrams = { [weak self] reading in self?.contextUnigrams?(reading) ?? [] }
            }
            rewalk()
        }
    }

    public init(lexicon: Lexicon) {
        self.lexicon = lexicon
        decoder = SentenceDecoder(lexicon: lexicon)
    }

    /// 空組字區的符號表、聯想詞提示也算忙（Cmd 快捷鍵才會先收起）
    public var isIdle: Bool { elements.isEmpty && composer.isEmpty && sheet == nil }

    /// 插入位置記號：組字中的游標不在句尾時顯示，讓使用者看得見會插在哪兩個字中間。
    /// macOS 不保證 app 會在組字文字裡畫游標，所以自己畫一個（純顯示，不會被送出）。
    public static let caretMark = "|"
    /// 句中插入點畫 | 記號；關掉時由 app 自己的游標表示（殼層把選取範圍設成零長度）
    public var caretMarkEnabled = true

    /// 數字（1.62）或「數字＋單位」（1mm、0.4mm、5V）——Tab 直接輸出原樣。
    /// 後面接的字母必須是已知單位才算，否則多半是在打注音
    /// （2k＝ㄉㄜ的、2l＝ㄉㄠ到、1i＝ㄅㄛ波 都是常用字，不能亂跳提示）。
    public var numberHint: String? {
        guard numericRaw.contains(where: \.isNumber) else { return nil }
        guard let firstLetter = numericRaw.firstIndex(where: \.isLetter) else {
            return numericRaw  // 純數字與 . , -
        }
        let unit = String(numericRaw[firstLetter]).lowercased()
            + String(numericRaw[numericRaw.index(after: firstLetter)...]).lowercased()
        return Self.units.contains(unit) ? numericRaw : nil
    }

    /// 常見單位白名單。刻意排除 k／l／p／i／o／u／j 等單字母——
    /// 它們接在數字鍵後面正好是 ㄉㄜ、ㄉㄠ、ㄅㄛ 這些高頻注音組合。
    private static let units: Set<String> = [
        // 長度
        "mm", "cm", "dm", "m", "km", "nm", "um", "in", "ft", "yd", "mil",
        // 重量
        "g", "kg", "mg", "t", "lb", "oz",
        // 容量
        "ml", "cc", "gal",
        // 時間與頻率
        "s", "ms", "ns", "us", "min", "h", "hr", "hz", "khz", "mhz", "ghz", "rpm", "bpm", "fps",
        // 電
        "v", "mv", "kv", "a", "ma", "w", "kw", "mw", "wh", "kwh", "ah", "mah", "ohm",
        // 資料
        "b", "kb", "mb", "gb", "tb", "bit", "bps", "mbps", "gbps",
        // 溫度、角度、壓力
        "c", "f", "deg", "rad", "bar", "psi", "pa", "kpa", "mpa",
        // 顯示與倍率
        "px", "pt", "dpi", "ppi", "x", "n",
    ]

    /// 組字中的原始按鍵看起來是英文時，提供 Tab 直接上英文的提示。
    /// 兩個訊號：命中英文詞典，或注音槽位被反覆覆寫（打英文的特徵）。
    public var englishHint: String? {
        guard englishHintEnabled else { return nil }
        let raw = composer.rawKeys
        // 允許字母數字混合（1mm、3D、v2），但至少要有一個字母——純數字歸 numberHint
        guard raw.count >= 2, raw.allSatisfy({ $0.isLetter || $0.isNumber }),
              raw.contains(where: \.isLetter) else { return nil }
        if raw.count >= 3, let detector = englishDetector, detector.isWord(raw) { return raw }
        // 注音槽位被覆寫＝打字途中改鍵，多半不是在打注音。
        // 兩個字母也算（db、ip、js 都是兩個聲母互相覆寫，注音不可能這樣打）
        if composer.overwriteCount >= 1 { return raw }
        return nil
    }

    /// 提示用的英文：englishHint 之外，再加上「像注音的兩字母英文」（ui、go）。
    /// 只用在提示窗、Tab、↓；空白與標點仍只認 englishHint，所以照打中文不受影響
    public var englishSuggestion: String? {
        if let hint = englishHint { return hint }
        guard englishHintEnabled else { return nil }
        let raw = composer.rawKeys
        guard raw.count == 2, raw.allSatisfy(\.isLetter), TechWords.twoLetter.contains(raw.lowercased()) else { return nil }
        return raw
    }

    /// 組字中的顯示：偵測到英文就顯示原始字母——打 google 看到 google，
    /// 而不是被覆寫剩下的「ㄍㄠ」；Enter 送出的也是這個
    /// 開著時組字區顯示原始按鍵（打 ui 看到 ui），注音改由 composingBadge 標在旁邊（像華碩）
    public var rawKeysPreedit = false

    private var composingText: String {
        if let hint = englishHint { return hint }
        return rawKeysPreedit ? composer.rawKeys : composer.display
    }

    /// 原始按鍵模式下，組字中按鍵對應的注音（ui → ㄧㄛ）與它在組字區的起點，給殼層畫小標籤
    public var composingBadge: (text: String, anchorUTF16: Int)? {
        guard rawKeysPreedit, !composer.isEmpty, sheet == nil else { return nil }
        let caret = preedit().caretUTF16
        return (composer.display, caret - composingText.utf16.count)
    }

    // MARK: - 事件入口

    public func handle(_ key: KeyInput) -> Output {
        if case .repeatedCharacter = key {} else { longPressKey = nil }
        switch key {
        case .character, .space: break
        default: literalRunDetector.reset()  // 只有連續打字才累積，其他鍵都打斷
        }
        switch key {
        case .character, .space, .tab, .enter: break  // 這些要用到數字追蹤；character/space 自行管理
        default: cancelNumericRun()
        }
        if associationArmed, let output = handleArmedAssociations(key) {
            return output
        }
        if bilingual != nil, let output = handleInBilingual(key) {
            return output
        }
        if sheet != nil, let output = handleInSheet(key) {
            return output
        }
        switch key {
        case .character(let ch):
            if isInLiteralRun { return handleLiteralRunKey(ch) }
            return handleCharacter(ch)
        case .repeatedCharacter(let ch):
            if isInLiteralRun {
                if longPressKey == ch { return .consumed }  // 長按轉換後的殘餘重複仍要吞
                insertLiteral(String(ch))  // 段中按住新鍵＝真的要連打（如 aaa）
                return .consumed
            }
            return handleLongPress(ch)
        case .englishLiteral(let ch):
            // 組字中的按鍵原樣併進英文段：iPhone 的 i、macOS 的 mac 不能被吃掉
            let pending = composer.rawKeys
            composer.clear()
            for key in pending { insertLiteral(String(key)) }
            insertLiteral(String(ch))
            isInLiteralRun = true  // 開始英文接續段：後續小寫字母原樣直出
            return .consumed
        case .space:
            if isInLiteralRun { return handleLiteralRunKey(" ") }
            if !composer.isEmpty {
                // 偵測到英文：預設空白＝英文加一個空格（brew install …），
                // 關掉 spaceCommitsEnglish 才改開中英並列選字（↓ 永遠可以開）
                // 例外：整串不是英文詞、但「英文詞＋一聲注音」拆得開（google＋ㄐㄧㄣ＝google今），照注音組
                if let hint = englishHint, !splitsIntoWordAndTone1(hint) {
                    if spaceCommitsEnglish { return acceptEnglish(hint, then: " ") }
                    openBilingualSheet()
                    return .consumed
                }
                // 數字串且標一聲也組不出字（ㄅ、ㄉ 單獨不是字）：空白＝直接出數字。
                // 組得出字的維持注音優先（18＋空白還是「八」，要 18 用 Tab）。
                if numberHint != nil, !tone1FormsKnownReading() {
                    acceptNumber()
                    return .consumed
                }
                return handleCharacter(" ")
            }
            // 組字區只有這串數字（沒有注音）：空白直接送出，不開候選窗
            if numberHint != nil, numericElements == elements.count, !elements.isEmpty {
                return Output(handled: true, commitText: flush())
            }
            if !elements.isEmpty { openSheet(); return .consumed }
            return .ignored
        case .enter:
            return flushOutput()
        case .escape:
            if isInLiteralRun { isInLiteralRun = false; return .consumed }
            if !composer.isEmpty { composer.clear(); return .consumed }
            if !elements.isEmpty { reset(); return .consumed }
            return .ignored
        case .backspace:
            if !composer.isEmpty {
                _ = composer.backspace()
                return .consumed
            }
            guard cursor > 0 else { return elements.isEmpty ? .ignored : .consumed }
            removeElement(at: cursor - 1)
            // 接續段的字母全被退光就自動結束，回到注音組字
            if isInLiteralRun, cursor == 0 || !isLiteral(at: cursor - 1) {
                isInLiteralRun = false
            }
            return .consumed
        case .arrowLeft:
            isInLiteralRun = false
            guard !isIdle else { return .ignored }
            if composer.isEmpty { cursor = max(0, cursor - 1) }
            return .consumed
        case .arrowRight:
            // 游標在句尾時 → 原本沒有作用（Gmail 智慧撰寫也用 → 接受），拿來接受 AI 補句
            if let completion = visibleCompletion {
                acceptAssociation(completion)
                return .consumed
            }
            isInLiteralRun = false
            guard !isIdle else { return .ignored }
            if composer.isEmpty { cursor = min(elements.count, cursor + 1) }
            return .consumed
        case .arrowDown:
            isInLiteralRun = false
            if !composer.isEmpty {
                if englishSuggestion != nil { openBilingualSheet() }  // 組字中只開中英並列
                return elements.isEmpty && englishHint == nil ? .ignored : .consumed
            }
            guard !elements.isEmpty else { return .ignored }
            openSheet()
            return .consumed
        case .tab:
            // 跟畫面一致：提示窗（⇥ 數字／英文）顯示時 Tab 就是選它，聯想詞這時根本沒顯示
            if let view = englishHintView(), let hint = view.items.first?.value {
                if numberHint == hint {
                    acceptNumber()
                } else {
                    composer.clear()
                    cancelNumericRun()
                    insertLiteral(hint)
                }
                return .consumed
            }
            if !visibleAssociations.isEmpty {
                associationArmed = true
                return .consumed
            }
            if numberHint != nil {
                acceptNumber()
                return .consumed
            }
            if let hint = englishHint {
                composer.clear()
                insertLiteral(hint)
                return .consumed
            }
            // 其餘組字中的鍵：Tab＝照鍵盤原樣送出（; 是 ㄤ，要分號就 ; Tab）
            if !composer.isEmpty {
                let raw = composer.rawKeys
                composer.clear()
                cancelNumericRun()
                insertLiteral(raw)
                return .consumed
            }
            return isIdle ? .ignored : .consumed
        case .arrowUp, .pageUp, .pageDown:
            return isIdle ? .ignored : .consumed
        }
    }

    /// 失焦／換行時把組字區內容送出
    public func flush() -> String? {
        learnPinnedWords()
        // 上屏的詞序列＝真實連續文本語料，記下詞對供下次斷詞參考
        if composer.isEmpty, walked.count >= 2 {
            userPhrases?.noteCommit(walked.map(\.value))
        }
        let text = committedText()
        reset()
        return text.isEmpty ? nil : text
    }

    /// 自動造詞：上屏時，把「連續被改字（pin）的單字串」回報為造詞候補。
    /// 連續兩次上屏同一串，就升格為使用者詞（UserPhraseStore 負責門檻）。
    private func learnPinnedWords() {
        guard let store = userPhrases else { return }
        // 連在一起的「使用者定下來的段」（選的字、選的詞、選字時保住的字）湊成造詞候補。
        // 只靠保住的字不算（使用者沒改東西）；有選整個詞的（再試＋保住的試看）直接升格，
        // 不然下次打「再試試看」又被重組成「在試試看」
        var run: [DecodedSegment] = []
        func closeRun() {
            defer { run = [] }
            let syllables = run.reduce(0) { $0 + $1.length }
            guard run.count >= 2, (2...6).contains(syllables),
                  run.contains(where: { !keptPins.contains($0) }) else { return }
            store.noteWordCandidate(
                reading: run.compactMap(\.reading).joined(separator: "-"),
                value: run.map(\.value).joined(),
                immediately: run.contains { $0.length > 1 }
            )
        }
        for segment in walked {
            let isPinned = pins.contains {
                $0.start == segment.start && $0.length == segment.length && $0.value == segment.value
            }
            // 詞以使用者選的字開頭（選了「私」，組出「私鑰」）＝使用者確認了這個詞，給它加分；
            // 否則下次單字「私」的選字加分反而讓「私要」贏過「私鑰」
            if segment.length > 1, let reading = segment.reading,
               pins.contains(where: { $0.start == segment.start && $0.length < segment.length && !keptPins.contains($0) }) {
                store.bump(reading: reading, value: segment.value)
            }
            if segment.reading != nil, isPinned {
                run.append(segment)
            } else {
                closeRun()
            }
        }
        closeRun()
    }

    // MARK: - 顯示

    public func preedit() -> Preedit {
        let texts = elementTexts()
        let active = anchorSegment()
        var pieces: [Preedit.Piece] = []
        var caret = 0

        func append(_ text: String, _ style: Preedit.Style) {
            guard !text.isEmpty else { return }
            if let last = pieces.last, last.style == style {
                pieces[pieces.count - 1] = Preedit.Piece(text: last.text + text, style: style)
            } else {
                pieces.append(Preedit.Piece(text: text, style: style))
            }
        }

        // 游標在句中時畫出插入記號；句尾不畫（app 自己的游標就在那，畫了反而多餘），
        // 正在打注音時也不畫（注音本身就長在游標處，位置一目了然）
        let showCaretMark = caretMarkEnabled && composer.isEmpty && cursor < elements.count
        var caretMarkOffset: Int?

        for index in 0..<elements.count {
            if index == cursor {
                append(composingText, .raw)
                caret = pieces.reduce(0) { $0 + $1.text.utf16.count }
                if showCaretMark {
                    caretMarkOffset = caret
                    append(Self.caretMark, .caret)
                }
            }
            let style: Preedit.Style =
                (active != nil && index >= active!.start && index < active!.end) ? .active : .converted
            append(texts[index], style)
        }
        if cursor == elements.count {
            append(composingText, .raw)
            caret = pieces.reduce(0) { $0 + $1.text.utf16.count }
        }
        // 游標所在詞的反白範圍：只在沒有組字中的注音時提供，
        // 這樣使用者用方向鍵回頭改字時看得見自己停在哪個詞
        // 反白「游標所在的那個字」而非整個詞：先前框整個詞，導致在多字詞
        // 內移動游標時畫面完全沒變化，使用者看不出游標在哪。
        var activeRange: (start: Int, length: Int)?
        if composer.isEmpty, !elements.isEmpty {
            let index = anchorIndex
            let texts = elementTexts()
            var start = texts[..<index].reduce(0) { $0 + $1.utf16.count }
            let width = texts[index].utf16.count
            if let offset = caretMarkOffset, offset <= start {
                start += Self.caretMark.utf16.count  // 記號插在前面，反白起點跟著移
            }
            if width > 0 { activeRange = (start: start, length: width) }
        }
        return Preedit(pieces: pieces, caretUTF16: caret, activeRangeUTF16: activeRange)
    }

    public func sheetView() -> SheetView? {
        if let bilingual {
            let items = bilingual.choices.enumerated().map { offset, choice in
                let value: String
                switch choice {
                case .english(let text): value = text
                case .tone1(let display): value = outputTransform?(display) ?? display
                }
                return SheetView.Item(label: "\(offset + 1)", value: value)
            }
            let current = preedit()
            return SheetView(
                items: items,
                highlightedInPage: bilingual.highlighted,
                pageIndex: 0,
                pageCount: 1,
                anchorUTF16: current.caretUTF16 - composingText.utf16.count,
                horizontal: horizontalCandidates
            )
        }
        guard let sheet, !sheet.all.isEmpty else { return nil }
        let pageCount = (sheet.all.count + pageSize - 1) / pageSize
        let page = sheet.highlighted / pageSize
        let range = (page * pageSize)..<min(sheet.all.count, (page + 1) * pageSize)
        let items = sheet.all[range].enumerated().map { offset, segment in
            SheetView.Item(label: "\(offset + 1)", value: outputTransform?(segment.value) ?? segment.value)
        }
        let anchorUTF16 = elementTexts()[..<min(sheet.anchor, elements.count)]
            .reduce(0) { $0 + $1.utf16.count }
        return SheetView(
            items: items,
            highlightedInPage: sheet.highlighted - page * pageSize,
            pageIndex: page,
            pageCount: pageCount,
            anchorUTF16: anchorUTF16,
            horizontal: horizontalCandidates
        )
    }

    /// 聯想詞提示的呈現（橫排）。還沒按 Tab 時數字鍵是注音（1＝ㄅ），所以只在第一個標 ⇥；
    /// 按了 Tab 進入選擇，第一個反白、才標 1〜5
    public func associationView() -> SheetView? {
        let shown = visibleAssociations
        let completion = visibleCompletion
        guard !shown.isEmpty || completion != nil else { return nil }
        var items = shown.enumerated().map {
            SheetView.Item(
                label: associationArmed ? "\($0.offset + 1)" : ($0.offset == 0 ? "⇥" : ""),
                value: outputTransform?($0.element) ?? $0.element)
        }
        if let completion {
            items.insert(SheetView.Item(label: "✨→", value: outputTransform?(completion) ?? completion), at: 0)
        }
        return SheetView(
            items: items,
            highlightedInPage: associationArmed ? (completion == nil ? 0 : 1) : -1, pageIndex: 0, pageCount: 1,
            // 對齊最後一個詞的開頭（同英文提示）。組字文字的「結尾」位置很多 app 回報不出來，窗會跑掉
            anchorUTF16: walked.last.map { elementTexts()[..<$0.start].reduce(0) { $0 + $1.utf16.count } } ?? 0,
            horizontal: true
        )
    }

    /// 英文／數字提示的候選窗呈現（單一項目、⇥ 標籤、不搶按鍵）
    public func englishHintView() -> SheetView? {
        guard sheet == nil, bilingual == nil else { return nil }
        let numeric = numericRaw.count >= 2 ? numberHint : nil
        guard let hint = numeric ?? englishSuggestion else { return nil }
        let current = preedit()
        // 英文提示只跨組字中的注音；數字提示還要往回涵蓋這串期間已組出的字
        var width = composingText.utf16.count
        if numeric != nil {
            let texts = elementTexts()
            for index in max(0, cursor - numericElements)..<cursor {
                width += texts[index].utf16.count
            }
        }
        return SheetView(
            items: [SheetView.Item(label: "⇥", value: hint)],
            highlightedInPage: -1,
            pageIndex: 0,
            pageCount: 1,
            anchorUTF16: max(0, current.caretUTF16 - width)
        )
    }

    // MARK: - 字元與候選窗

    /// 長按（自動重複）：把剛被吃成注音組件的鍵退掉、改為直出原始字元，
    /// 並開始英文接續段（長按開頭＝要打小寫英文）。
    /// 聲調鍵除外（按下當下音節已完成，undo 語意混亂，且空組字區時聲調鍵本來就放行）。
    private func handleLongPress(_ ch: Character) -> Output {
        if longPressKey == ch { return .consumed }  // 已轉換，吞掉後續重複
        if composer.rawKeys.last == ch,
           let component = DachenLayout.component(for: ch),
           !component.isTone {
            _ = composer.backspace()
            insertLiteral(String(ch))
            longPressKey = ch
            if ch.isLetter { isInLiteralRun = true }  // 數字長按維持單發
            return .consumed
        }
        return isIdle ? .ignored : .consumed
    }

    /// 英文段中的一般按鍵：原樣直出；但若偵測到其實在打注音（兩個查得到的音節、
    /// 含數字聲調），就把這串已直出的按鍵退掉、結束英文段、改走注音組字
    private func handleLiteralRunKey(_ ch: Character) -> Output {
        // 標點是分界：之前已經打出來的英數不再被收回重組（abc.qweert 的 abc. 不動），
        // 偵測從標點之後重新算
        if ".,/;-".contains(ch) {
            literalRunDetector.reset()
            insertLiteral(String(ch))
            return .consumed
        }
        guard englishHintEnabled, let keys = literalRunDetector.feed(ch) else {
            insertLiteral(String(ch))
            return .consumed
        }
        // 最後一鍵還沒直出；前面的必須確實是剛直出的那幾個字元才動手
        let emitted = keys.dropLast().map { Element.literal(String($0)) }
        guard cursor >= emitted.count,
              Array(elements[(cursor - emitted.count)..<cursor]) == emitted else {
            insertLiteral(String(ch))
            return .consumed
        }
        for _ in emitted { removeElement(at: cursor - 1) }
        isInLiteralRun = false
        for key in keys { _ = handle(key == " " ? .space : .character(key)) }
        return .consumed
    }

    /// 數字鍵串追蹤：組字器空著時以數字鍵起頭就開始記，之後連續的
    /// 數字鍵（含 . , -，它們同時是 ㄡㄝㄦ）一路累積；出現其他鍵即取消。
    private func trackNumeric(_ ch: Character, composerWasEmpty: Bool) {
        if !numericRaw.isEmpty {
            // 數字起頭之後，字母與 . , - 都算同一串（1mm、0.4mm、5v）
            if ch.isLetter || ch.isNumber || ".,-".contains(ch) {
                numericRaw.append(ch)
            } else {
                cancelNumericRun()
            }
        } else if composerWasEmpty, ch.isNumber {
            numericRaw = String(ch)
        }
    }

    /// 組字中的音節標上一聲後，詞庫查得到嗎（空白鍵讓路給數字的判準）
    private func tone1FormsKnownReading() -> Bool {
        let syllable = composer.syllable
        // 只有 ㄓㄔㄕㄖㄗㄘㄙ 能單獨成音節（知、吃、是、日、資、次、思）；
        // 其餘聲母單獨出現不是字——詞庫雖收了「ㄅ」這個注音符號本身，不能當數。
        let standalone: Set<Syllable.Initial> = [.zh, .ch, .sh, .r, .z, .c, .s]
        guard syllable.medial != nil || syllable.final != nil
                || syllable.initial.map(standalone.contains) == true else { return false }
        var withTone = syllable
        withTone.tone = .tone1
        return !lexicon.unigrams(withTone.canonical).isEmpty
    }

    private func cancelNumericRun() {
        numericRaw = ""
        numericElements = 0
        numericLiteral = false
    }

    /// 數字串到目前為止只有數字與 . , -（沒有字母單位）
    private var numericRunIsPureNumber: Bool {
        numericRaw.count >= 2 && numericRaw.allSatisfy { $0.isNumber || ".,-".contains($0) }
    }

    /// 數字串改成直接顯示數字：期間組出的注音與組字中的鍵都換回原本的數字，之後的數字鍵照打
    private func convertNumericRunToLiteral() {
        let raw = numericRaw
        composer.clear()
        for _ in 0..<min(numericElements, cursor) {
            removeElement(at: cursor - 1)
        }
        insertLiteral(raw)
        numericElements = 1
        numericLiteral = true
    }

    /// 把這串數字期間組出的注音全數退掉，改為直出數字文字
    private func acceptNumber() {
        guard let number = numberHint else { return }
        composer.clear()
        for _ in 0..<min(numericElements, cursor) {
            removeElement(at: cursor - 1)
        }
        insertLiteral(number)
        cancelNumericRun()
    }

    private func handleCharacter(_ ch: Character) -> Output {
        // 已確定在打數字（123456）：數字與小數點、千分位直接照打，不再組注音
        if numericLiteral {
            if ch.isNumber || ".,-".contains(ch) {
                numericRaw.append(ch)
                insertLiteral(String(ch))
                numericElements += 1
                return .consumed
            }
            numericLiteral = false  // 字母（4mm 的單位、150是 的注音）照常處理，數字串仍會追蹤
        }
        // 英文字後面的 . , / ; -（同時是注音鍵 ㄡㄝㄥㄤㄦ）：照英文打（llama.cpp、a/b）
        if spaceCommitsEnglish, ".,/;-".contains(ch), let hint = englishHint {
            // 英文詞後面直接接注音，標點鍵其實是韻母（ux＋都＝ux 2.）：拆出英文，後段繼續組字
            if let (word, tail) = splitWordBeforePartial(hint + String(ch)) {
                cancelNumericRun()
                composer.clear()
                insertLiteral(word)
                for key in tail { _ = composer.press(key) }
                return .consumed
            }
            let output = acceptEnglish(hint, then: String(ch))
            // 英文後面的 . / - ,（llama.cpp、src/app、foo-bar、code,name）：後面多半還是英數，進英文接續段；
            // 打回注音（兩個帶聲調的音節）會自動切回中文
            if "./-,".contains(ch) { isInLiteralRun = true }
            return output
        }
        // 加上這個鍵就組不出任何字（jy. ＝ ㄗㄨㄡ，任何聲調都不存在）：前面是英文，. 照打。
        // 之後進英文接續段，網址、路徑（jy.origin/api）一路照打；打回注音會自動切回中文
        if spaceCommitsEnglish, englishHintEnabled, ".,/;-".contains(ch), !composer.isEmpty,
           composer.rawKeys.contains(where: \.isLetter),
           composer.rawKeys.allSatisfy({ $0.isLetter || $0.isNumber }) {
            var probe = composer
            if probe.press(ch) == .absorbed, !syllableExists(probe.syllable) {
                let output = acceptEnglish(composer.rawKeys, then: String(ch))
                isInLiteralRun = true
                return output
            }
        }
        let composerWasEmpty = composer.isEmpty
        let keysBefore = composer.rawKeys
        let overwritten = composer.overwriteCount > 0
        switch composer.press(ch) {
        case .absorbed:
            trackNumeric(ch, composerWasEmpty: composerWasEmpty)
            // 純數字鍵卻覆寫了注音槽位（12＝ㄅ被ㄉ蓋掉、100）：注音不可能這樣打，就是數字
            if composer.overwriteCount > 0, numericRunIsPureNumber { convertNumericRunToLiteral() }
            return .consumed
        case .composed(let syllable):
            if let (word, rest) = splitLiteralPrefix(keysBefore + String(ch), composed: syllable, overwritten: overwritten) {
                cancelNumericRun()
                insertLiteral(word)
                insertReading(rest, keys: String((keysBefore + String(ch)).dropFirst(word.count)))
                return .consumed
            }
            trackNumeric(ch, composerWasEmpty: composerWasEmpty)
            if !numericRaw.isEmpty { numericElements += 1 }
            insertReading(syllable, keys: keysBefore + String(ch))
            // 純數字鍵組出詞庫沒有的音（24＝ㄉˋ）：是數字。組得出字的（283＝打、18＝八）維持中文
            if numericRunIsPureNumber, lexicon.unigrams(syllable.canonical).isEmpty { convertNumericRunToLiteral() }
            return .consumed
        case .rejected:
            // 3/4/6/7 是聲調鍵，打在空音節上會被拒——那它就是使用者要的數字。
            // 納入數字串（4mm、60fps 才起得了頭），並直接放進組字區。
            if ch.isNumber, composer.isEmpty {
                trackNumeric(ch, composerWasEmpty: true)
                insertLiteral(String(ch))
                if !numericRaw.isEmpty { numericElements += 1 }
                // 數字串中間打到聲調鍵（56＝值，再打 3）：前面那個字其實也是數字
                if numericRunIsPureNumber { convertNumericRunToLiteral() }
                return .consumed
            }
            cancelNumericRun()
            if ch == "`", backtickOpensSymbolSheet {
                if !composer.isEmpty { return .consumed }  // 打錯鍵不打斷組字
                openSymbolSheet()
                return .consumed
            }
            if ch == "`" || !fullWidthPunctuation, let output = passThroughCodePunctuation(ch) {
                return output
            }
            // 全形模式下，打到一半的鍵後面接標點（https: 、config_、db:）：前面當英文、標點用半形，
            // 後面接續英文。舊版這裡直接吞掉按鍵，: 和 _ 就不見了
            if !composer.isEmpty {
                let raw = composer.rawKeys
                composer.clear()
                insertLiteral(raw)
                insertLiteral(String(ch))
                isInLiteralRun = true
                return .consumed
            }
            if fullWidthPunctuation, let punct = Punctuation.fullWidth(ch) {
                if elements.isEmpty { return Output(handled: true, commitText: punct) }
                insertLiteral(punct)
                return .consumed
            }
            if elements.isEmpty { return .ignored }
            // 組字區有內容時打到非注音鍵：先上屏，再讓按鍵原樣送給應用程式
            return Output(handled: false, commitText: flush())
        }
    }

    /// 把組字中的英文原樣放進組字區，後面接著這個鍵（空白或標點），之後照常組字
    private func acceptEnglish(_ hint: String, then text: String) -> Output {
        composer.clear()
        cancelNumericRun()
        insertLiteral(hint)
        insertLiteral(text)
        return .consumed
    }

    /// 半形標點直出（碼注音的核心規則）：` _ ( ) [ ] = 這類非注音鍵出現時，
    /// 前面還沒打完的按鍵幾乎都是英文識別字（`foo`、foo_bar、fn(x)）——
    /// 未完成的注音音節本來就組不出字，所以把原始按鍵原樣當英文，
    /// 連同已組好的中文一起上屏，再讓這個標點鍵原樣送進應用程式。
    /// 組字區全空時回傳 ignored：按鍵完全不經手，跟英文鍵盤一模一樣。
    private func passThroughCodePunctuation(_ ch: Character) -> Output? {
        guard !ch.isNumber, !ch.isLetter else { return nil }
        if !composer.isEmpty {
            let raw = composer.rawKeys
            composer.clear()
            insertLiteral(raw)
        }
        if elements.isEmpty { return .ignored }
        // 標點自己跟著一起送出，不交還給 app：有些 app 在同一個按鍵裡先收到上屏文字、
        // 再收到原按鍵時會把按鍵丟掉（db 後面的 : 沒反應）
        return Output(handled: true, commitText: (flush() ?? "") + String(ch))
    }

    /// 打完英文或數字沒按 Tab 就接著打注音：鍵全混進同一個音節（push＋上＝ㄕㄧㄤˋ、150＋個＝ㄍㄜˋ，
    /// 前面的鍵被後面的覆寫掉）。這時拆成「英文詞／數字＋剩下組出的音節」，前段越長越優先。
    /// 只在「整串查不到」或「中途有覆寫」時才試——正常打注音兩者都不會發生。
    /// ponytail: 一聲（空白收尾）且整串都是字母時會先被英文提示攔去開中英並列窗，那條路不拆
    /// 前段是詞典裡的英文詞（或數字）優先；找不到才退而接受「前段自己有覆寫、看起來像英文」的拆法。
    /// 否則 googlerup（google＋今）會先被拆成 googleru＋ㄣ。
    private func splitLiteralPrefix(_ keys: String, composed: Syllable, overwritten: Bool) -> (String, Syllable)? {
        splitLiteralPrefix(keys, composed: composed, overwritten: overwritten, wordsOnly: true)
            ?? splitLiteralPrefix(keys, composed: composed, overwritten: overwritten, wordsOnly: false)
    }

    /// 整串不是英文詞，但能拆成「英文詞＋還沒標調的注音」（ux＋2.＝ux＋ㄉㄡ）
    private func splitWordBeforePartial(_ keys: String) -> (String, String)? {
        guard englishHintEnabled, englishDetector?.isWord(keys) != true else { return nil }
        let chars = Array(keys)
        for cut in stride(from: chars.count - 1, through: 2, by: -1) {
            let prefix = String(chars[..<cut])
            guard prefix.allSatisfy({ $0.isLetter || $0.isNumber }), prefix.contains(where: \.isLetter) else { continue }
            let tail = chars[cut...]
            // 兩字母只認常用技術詞（ui、ux、ai）：系統詞典收了 ab、ad 這類冷僻兩字母詞，
            // abc. 會被拆成 ab＋ㄏㄡ，接著 qweert3 全被吃掉變成「ab 醜」
            let techPair = cut == 2 && TechWords.twoLetter.contains(prefix.lowercased())
            // 詞典詞後面只剩「字母＋標點」（files. 的 s.、users- 的 s-）：那是英文詞的一部分加標點，
            // 不是要打注音。要拆，尾巴得夾數字鍵或其他注音鍵（ux2. 的 2）
            let tailLooksZhuyin = tail.dropLast().contains(where: { !$0.isLetter })
            guard techPair || (cut >= 3 && tailLooksZhuyin && englishDetector?.isWord(prefix) == true)
            else { continue }
            var rest = SyllableComposer()
            // 尾巴只有一個標點鍵（code, 的 , ＝ㄝ）不算注音：那是英文後面的標點，不是要打「欸」
            guard tail.contains(where: { $0.isLetter || $0.isNumber }),
                  tail.allSatisfy({ rest.press($0) == .absorbed }), rest.overwriteCount == 0,
                  syllableExists(rest.syllable) else { continue }
            return (prefix, String(tail))
        }
        return nil
    }

    /// 空白鍵前檢查：英文提示整串不是詞，但能拆成「詞典英文詞＋一聲音節」
    private func splitsIntoWordAndTone1(_ hint: String) -> Bool {
        guard englishDetector?.isWord(hint) != true else { return false }
        var probe = composer
        guard case .composed(let syllable) = probe.press(" ") else { return false }
        return splitLiteralPrefix(composer.rawKeys + " ", composed: syllable, overwritten: true, wordsOnly: true) != nil
    }

    private func splitLiteralPrefix(_ keys: String, composed: Syllable, overwritten: Bool, wordsOnly: Bool) -> (String, Syllable)? {
        let wholeKnown = !lexicon.unigrams(composed.canonical).isEmpty
        guard overwritten || !wholeKnown else { return nil }
        let chars = Array(keys)
        // 剩下至少「一個注音＋聲調」兩鍵
        for cut in stride(from: chars.count - 2, through: 1, by: -1) {
            let prefix = String(chars[..<cut])
            let isNumber = prefix.first!.isNumber && prefix.last!.isNumber
                && prefix.allSatisfy { $0.isNumber || ".,".contains($0) }
            // 整串本來查得到（只是有覆寫）時，英文詞要 3 字母以上，避免把改鍵誤判成英文
            let alphanumeric = prefix.allSatisfy { $0.isLetter || $0.isNumber }
            // 兩字母常用英文（ui、ux、db）也算：ui＋跟 連打時整串會覆寫成組不出字的音，拆得開才對
            // ai＋的（ai2k7）整串覆寫後剛好也是「的」，兩字母詞照樣要拆
            let isWord = englishHintEnabled && alphanumeric
                && ((cut >= (wholeKnown ? 3 : 2) && englishDetector?.isWord(prefix) == true)
                    || (cut == 2 && TechWords.twoLetter.contains(prefix.lowercased())))
            // 詞典沒收的英文（k8s、新產品名）：前段自己就有注音覆寫＝不像注音，也算英文
            let looksEnglish = !wordsOnly && englishHintEnabled && cut >= 3 && alphanumeric
                && prefix.contains(where: \.isLetter) && Self.overwrites(prefix) >= 1
            guard isNumber || isWord || looksEnglish else { continue }
            var rest = SyllableComposer()
            let tail = chars[cut...]
            // 中途就組成音節（夾了聲調鍵）＝不是「一個音節」，跳過。
            // 後段本身也不能有覆寫：goo＋gle現 這種「後段吃掉英文尾巴」的拆法是錯的
            guard tail.dropLast().allSatisfy({ rest.press($0) == .absorbed }),
                  rest.overwriteCount == 0,
                  case .composed(let syllable) = rest.press(tail.last!),
                  !lexicon.unigrams(syllable.canonical).isEmpty else { continue }
            return (prefix, syllable)
        }
        return nil
    }

    /// 這個（還沒標調的）音節配上任何聲調，詞庫裡查得到嗎
    private func syllableExists(_ syllable: Syllable) -> Bool {
        Syllable.Tone.allCases.contains { tone in
            var probe = syllable
            probe.tone = tone
            return !lexicon.unigrams(probe.canonical).isEmpty
        }
    }

    /// 這串鍵當注音打會覆寫幾次（打英文的特徵）
    private static func overwrites(_ keys: String) -> Int {
        var composer = SyllableComposer()
        for key in keys { _ = composer.press(key) }
        return composer.overwriteCount
    }

    private func handleInSheet(_ key: KeyInput) -> Output? {
        guard var current = sheet else { return nil }
        switch key {
        case .character(let ch):
            if let digit = ch.wholeNumberValue, (1...9).contains(digit) {
                let page = current.highlighted / pageSize
                let index = page * pageSize + digit - 1
                // 只選本頁（每頁 7 字時，8、9 不該跳去選下一頁的字）
                if digit <= pageSize, index < current.all.count { return choose(current.all[index], kind: current.kind) }
                return .consumed
            }
            if ch == "`", current.kind == .symbols {
                return choose(DecodedSegment(start: cursor, length: 0, value: "`", reading: nil), kind: .symbols)  // 連按兩下＝要 ` 本身
            }
            // 繼續打字：關窗、照常組字
            sheet = nil
            return nil
        // 直式清單導航：↑↓ 逐項、←→ 與 PgUp/PgDn 翻頁、空白循環
        case .space:
            current.highlighted = (current.highlighted + 1) % current.all.count
            sheet = current
            return .consumed
        // 橫式：↑↓ 翻頁（←→ 逐項，見下）
        case .arrowDown where horizontalCandidates:
            current.highlighted = min(current.all.count - 1, (current.highlighted / pageSize + 1) * pageSize)
            sheet = current
            return .consumed
        case .arrowUp where horizontalCandidates:
            current.highlighted = max(0, (current.highlighted / pageSize - 1) * pageSize)
            sheet = current
            return .consumed
        case .arrowDown:
            current.highlighted = min(current.all.count - 1, current.highlighted + 1)
            sheet = current
            return .consumed
        case .arrowUp:
            current.highlighted = max(0, current.highlighted - 1)
            sheet = current
            return .consumed
        case .arrowRight where horizontalCandidates:
            current.highlighted = min(current.all.count - 1, current.highlighted + 1)
            sheet = current
            return .consumed
        case .arrowLeft where horizontalCandidates:
            current.highlighted = max(0, current.highlighted - 1)
            sheet = current
            return .consumed
        case .arrowRight, .pageDown, .tab:
            current.highlighted = min(current.all.count - 1, current.highlighted + pageSize)
            sheet = current
            return .consumed
        case .arrowLeft, .pageUp:
            current.highlighted = max(0, current.highlighted - pageSize)
            sheet = current
            return .consumed
        case .enter:
            return choose(current.all[current.highlighted], kind: current.kind)
        case .escape:
            sheet = nil
            return .consumed
        case .backspace:
            sheet = nil
            return current.kind == .symbols ? .consumed : nil  // 符號表退格只收窗
        case .englishLiteral:
            sheet = nil
            return nil
        case .repeatedCharacter:
            return .consumed  // 候選窗開啟時忽略長按重複，避免連續選字
        }
    }

    // MARK: - 聯想詞

/// 目前該顯示的聯想詞（空＝不顯示）。其他視窗或提示開著時讓路。
    /// 跟著最後一個詞即時更新；打注音打到一半也維持顯示，不會每個音節閃一下。
    private var visibleAssociations: [String] {
        guard associationsEnabled, suggestionsAllowed, let store = userPhrases, let last = walked.last
        else { return [] }
        return store.nextWords(after: last.value, limit: 5)
    }

    private var visibleCompletion: String? { suggestionsAllowed ? aiCompletion : nil }

    /// 提示列（聯想詞、AI 補句）可以出現的時機：其他視窗或提示開著時讓路，
    /// 游標回頭改字時不提示
    private var suggestionsAllowed: Bool {
        sheet == nil && bilingual == nil && !isInLiteralRun && englishSuggestion == nil && numberHint == nil
            && cursor == elements.count && !elements.isEmpty
    }

    /// AI 校正的對象：組好的字與「每個字」的注音（英文、標點等直出的字為 nil＝不能改）。
    /// 夾了 google 這種多字的英文也照樣校正（英文原樣保留，只改注音組出的字）——
    /// 工程師幾乎每句都夾英文，舊版一夾英文就整句不校正。
    /// 注音元素一定要剛好一個字（詞值與讀音對不上的就不校正），游標要在句尾（回頭改字時不動它）。
    public var correctionTarget: (text: String, readings: [String?])? {
        guard let parts = correctionParts else { return nil }
        return (parts.texts.joined(), parts.readings)
    }

    /// correctionTarget 的底層：每個元素的文字、逐字注音、每個元素在文字裡的起點（字數）
    private var correctionParts: (texts: [String], readings: [String?], offsets: [Int])? {
        guard composer.isEmpty, sheet == nil, bilingual == nil, !isInLiteralRun,
              !elements.isEmpty, cursor == elements.count,
              elements.contains(where: { $0.readingValue != nil }) else { return nil }
        let texts = elementTexts(converted: false)
        var readings: [String?] = []
        var offsets: [Int] = []
        for (element, text) in zip(elements, texts) {
            offsets.append(readings.count)
            if let reading = element.readingValue {
                // 自動空白會加在字前面（我愛 mac 的空白掛在 mac 上；mac 愛 的空白掛在「愛」上）
                let body = text.drop(while: { $0 == " " })
                guard body.count == 1 else { return nil }
                readings += Array(repeating: nil, count: text.count - 1) + [reading]
            } else {
                guard !text.isEmpty else { return nil }
                readings += Array(repeating: nil, count: text.count)
            }
        }
        return (texts, readings, offsets)
    }

    /// AI 校正的文法限制（llama.cpp GBNF）：每一格只能是原字或同讀音的常用字（前 12 個），
    /// 標點等直出的字只能原樣。模型根本寫不出不同音的字，就不會白問一次（實驗 H：修 5、改壞 0）。
    public var correctionGrammar: String? {
        guard let target = correctionTarget else { return nil }
        func quoted(_ text: String) -> String {
            "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let slots = zip(target.text, target.readings).map { char, reading -> String in
            var choices = [String(char)]
            for unigram in reading.map({ lexicon.unigrams($0) }) ?? [] where unigram.value.count == 1 {
                guard choices.count < 13 else { break }
                if !choices.contains(unigram.value) { choices.append(unigram.value) }
            }
            return "(" + choices.map(quoted).joined(separator: " | ") + ")"
        }
        return "root ::= " + slots.joined(separator: " ")
    }

    /// 套用 AI 校正：組字區還是同一句、字數一樣才套用；只採用「同音」的改動（保險），
    /// 改到的詞以 pin 固定（跟使用者自己選字一樣，按 ↓ 還能改回來，但不記入選字學習）。
    /// - Returns: 有沒有真的改到字
    @discardableResult
    public func applyCorrection(_ corrected: String, to original: String) -> Bool {
        guard let parts = correctionParts else { return false }
        let target = (text: parts.texts.joined(), readings: parts.readings)
        guard target.text == original, corrected.count == original.count else { return false }
        let old = Array(original), proposed = Array(corrected)
        var chars = old
        for index in old.indices where proposed[index] != old[index] {
            guard let reading = target.readings[index] else { continue }  // 標點等直出的字不改
            let candidate = String(proposed[index])
            if lexicon.unigrams(reading).contains(where: { $0.value == candidate }) {
                chars[index] = proposed[index]
            }
        }
        // 元素 → 它那個字在文字裡的位置（注音元素前面可能掛著自動空白，字在最後）
        func charIndex(_ element: Int) -> Int {
            let next = element + 1 < parts.offsets.count ? parts.offsets[element + 1] : chars.count
            return next - 1
        }
        // 詞不能被逐字拆成不是詞的同音字：AI 的文法只限制每一格同音，
        // 「代碼」會被換成「大嗎」（大也唸 ㄉㄞˋ、嗎也唸 ㄇㄚˇ）。多字詞改完要還是這個讀音下的詞
        // （詞庫、使用者詞、情境詞），否則這個詞整個不改；單字照舊可以換（在→再）
        for segment in walked where segment.length >= 2 {
            guard let reading = segment.reading else { continue }
            let indices = (segment.start..<segment.end).map(charIndex)
            let changed = String(indices.map { chars[$0] })
            guard changed != String(indices.map { old[$0] }) else { continue }
            if !isWord(changed, reading: reading) {
                for index in indices { chars[index] = old[index] }
            }
        }
        // 單字不能換成「只在罕用讀音下才同音」的字：「的」唸 ㄉㄧˋ（目的）、「大」唸 ㄉㄞˋ（大夫）
        // 都查得到，AI 卻會因為「我的」常見把「我第一次」改成「我的一次」。
        // 這個讀音的分數比那個字最常用的讀音低 5 以上（破音字表的罕用讀音）就不換
        for segment in walked where segment.length == 1 {
            guard let reading = segment.reading else { continue }
            let index = charIndex(segment.start)
            guard chars[index] != old[index], isRareReading(String(chars[index]), reading: reading) else { continue }
            chars[index] = old[index]
        }
        guard chars != old else { return false }
        for segment in walked where segment.reading != nil
            && (segment.start..<segment.end).contains(where: { chars[charIndex($0)] != old[charIndex($0)] }) {
            pins.removeAll { $0.start < segment.end && segment.start < $0.end }
            pins.append(DecodedSegment(
                start: segment.start, length: segment.length,
                value: String((segment.start..<segment.end).map { chars[charIndex($0)] }), reading: segment.reading
            ))
        }
        rewalk()
        return true
    }

    /// 這個字在這個讀音下是不是罕用讀音（比它最常用的讀音低 5 以上，約 150 倍）
    private func isRareReading(_ char: String, reading: String) -> Bool {
        guard let score = lexicon.unigrams(reading).first(where: { $0.value == char })?.score,
              let main = lexicon.readings(ofCharacter: char).first,
              let best = lexicon.unigrams(main).first(where: { $0.value == char })?.score
        else { return false }
        return score < best - 5
    }

    /// 這個讀音下有沒有這個詞（詞庫＋使用者詞＋情境詞）
    private func isWord(_ value: String, reading: String) -> Bool {
        lexicon.unigrams(reading).contains { $0.value == value }
            || (decoder.extraUnigrams?(reading) ?? []).contains { $0.value == value }
    }

    /// 要給 AI 接下去的「目前組好的字」：注音打完一個音節、游標在句尾時才有值
    public var completionContext: String? {
        guard composer.isEmpty, suggestionsAllowed else { return nil }
        return elementTexts(converted: false).joined()
    }

    private func handleArmedAssociations(_ key: KeyInput) -> Output? {
        associationArmed = false
        let shown = visibleAssociations
        guard !shown.isEmpty else { return nil }
        switch key {
        case .character(let ch):
            guard let digit = ch.wholeNumberValue, (1...shown.count).contains(digit) else { return nil }
            acceptAssociation(shown[digit - 1])
            return .consumed
        case .tab:
            acceptAssociation(shown[0])  // Tab 兩下＝第一個
            return .consumed
        case .escape:
            return .consumed  // 只取消選擇，組字區不動
        default:
            return nil  // 其他鍵：取消選擇、照常處理
        }
    }

    /// 打到一半的注音當作就是要打這個詞，換成它
    /// ponytail: 以直出片段插入（接續表只存詞、不存讀音），插入後不能再用 ↓ 改字；要能改得在接續表存讀音
    private func acceptAssociation(_ word: String) {
        composer.clear()
        cancelNumericRun()
        associationArmed = false
        insertLiteral(word)
    }

    /// 滑鼠點了小窗的第 index 項（本頁內，從 0 起）：跟按對應的鍵一樣
    public func click(itemAt index: Int) -> Output {
        if sheet != nil || bilingual != nil {
            return handle(.character(Character(String(index + 1))))
        }
        if englishHintView() != nil { return handle(.tab) }
        var shown = visibleAssociations
        if let completion = visibleCompletion { shown.insert(completion, at: 0) }  // 同提示列的順序
        guard shown.indices.contains(index) else { return .ignored }
        acceptAssociation(shown[index])
        return .consumed
    }

    // MARK: - 中英並列選字

    private func openBilingualSheet() {
        guard let raw = englishSuggestion else { return }
        var choices: [BilingualChoice] = []
        var seen = Set<String>()
        for variant in [raw, raw.prefix(1).uppercased() + raw.dropFirst(), raw.uppercased()]
        where seen.insert(variant).inserted {
            choices.append(.english(variant))
        }
        // 一聲中文字並列：使用者按空白原本想要的那個字
        var syllable = composer.syllable
        syllable.tone = .tone1
        let tone1Display = lexicon.unigrams(syllable.canonical).first?.value ?? syllable.display
        choices.append(.tone1(display: tone1Display))
        bilingual = BilingualSheet(choices: choices)
    }

    private func handleInBilingual(_ key: KeyInput) -> Output? {
        guard var current = bilingual else { return nil }
        switch key {
        case .character(let ch):
            if let digit = ch.wholeNumberValue, (1...current.choices.count).contains(digit) {
                selectBilingual(current.choices[digit - 1])
                return .consumed
            }
            // 繼續打字＝先上反白項，再照常處理這個鍵（不然 google 會被接著打的注音吃掉）
            selectBilingual(current.choices[current.highlighted])
            return nil
        case .englishLiteral:
            selectBilingual(current.choices[current.highlighted])
            return nil
        case .space, .arrowDown:
            current.highlighted = (current.highlighted + 1) % current.choices.count
            bilingual = current
            return .consumed
        case .arrowUp:
            current.highlighted = (current.highlighted - 1 + current.choices.count) % current.choices.count
            bilingual = current
            return .consumed
        case .enter:
            selectBilingual(current.choices[current.highlighted])
            return .consumed
        case .tab:
            // Tab 維持快速上英文：選反白項，反白在一聲字上則取第一個英文
            if case .tone1 = current.choices[current.highlighted] {
                selectBilingual(current.choices[0])
            } else {
                selectBilingual(current.choices[current.highlighted])
            }
            return .consumed
        case .escape:
            bilingual = nil  // 收窗、保留組字中的注音
            return .consumed
        case .backspace:
            // 退一個字母、窗不關（還像英文就用新字串重開）
            bilingual = nil
            _ = composer.backspace()
            openBilingualSheet()
            return .consumed
        default:
            bilingual = nil
            return nil
        }
    }

    private func selectBilingual(_ choice: BilingualChoice) {
        bilingual = nil
        switch choice {
        case .english(let text):
            composer.clear()
            insertLiteral(text)
        case .tone1:
            // 使用者明確選了一聲中文字：直接組，不走「英文＋注音」拆字
            cancelNumericRun()
            let keys = composer.rawKeys + " "
            if case .composed(let syllable) = composer.press(" ") { insertReading(syllable, keys: keys) }
        }
    }

    private func openSheet() {
        guard let anchor = anchorSegment() else { return }
        // 數字（Tab 確認過的 1234）：列出千分位、大寫、國字等寫法
        if anchor.reading == nil {
            let forms = NumberForms.forms(of: anchor.value)
            guard !forms.isEmpty else { return }
            sheet = Sheet(
                all: forms.map { DecodedSegment(start: anchor.start, length: 1, value: $0, reading: nil) },
                anchor: anchor.start, highlighted: 0, kind: .number(index: anchor.start)
            )
            return
        }
        var all = decoder.candidateSegments(
            elements, segmentStart: anchor.start, length: anchor.length, index: anchorIndex
        )
        guard !all.isEmpty else { return }
        let highlighted = all.firstIndex {
            $0.value == anchor.value && $0.start == anchor.start && $0.length == anchor.length
        } ?? 0
        // 今天、現在…：日期時間寫法緊接在目前的詞後面，第一頁就看得到
        // ponytail: 只認整個詞剛好是「今天」的段；被併進長詞（今天晚上）時不出現
        if let reading = anchor.reading {
            let dates = DateMacro.forms(for: reading).map {
                DecodedSegment(start: anchor.start, length: anchor.length, value: $0, reading: reading)
            }
            all.insert(contentsOf: dates, at: highlighted + 1)
        }
        // 最後一項：這個詞當初按的鍵，原樣還原成英文（打 ui 空白變成「唷」時，↓ 選 ui）
        let keys = String(elementKeys[anchor.start..<anchor.end].joined().filter { $0 != " " })
        if keys.contains(where: { $0.isLetter }), keys != anchor.value, !all.contains(where: { $0.value == keys }) {
            all.append(DecodedSegment(start: anchor.start, length: anchor.length, value: keys, reading: nil))
        }
        sheet = Sheet(all: all, anchor: anchor.start, highlighted: highlighted)
    }

    /// 把一段字換回當初的按鍵（英文原樣）
    private func restoreKeys(_ segment: DecodedSegment) {
        sheet = nil
        pins = pins.compactMap { pin in
            if pin.end <= segment.start { return pin }
            if pin.start >= segment.end {
                return DecodedSegment(start: pin.start - segment.length + 1, length: pin.length,
                                      value: pin.value, reading: pin.reading)
            }
            return nil
        }
        elements.replaceSubrange(segment.start..<segment.end, with: [.literal(segment.value)])
        elementKeys.replaceSubrange(segment.start..<segment.end, with: [segment.value])
        cursor = segment.start + 1
        rewalk()
    }

    private func openSymbolSheet() {
        sheet = Sheet(
            all: SymbolTable.symbols.map { DecodedSegment(start: cursor, length: 0, value: $0, reading: nil) },
            anchor: cursor, highlighted: 0, kind: .symbols
        )
    }

    private func choose(_ segment: DecodedSegment, kind: Sheet.Kind) -> Output {
        switch kind {
        case .words:
            if segment.reading == nil, segment.length > 0 { restoreKeys(segment) } else { select(segment) }
        case .symbols:
            sheet = nil
            if elements.isEmpty { return Output(handled: true, commitText: segment.value) }
            insertLiteral(segment.value)
        case .number(let index):
            sheet = nil
            elements[index] = .literal(segment.value)
            rewalk()
        }
        return .consumed
    }

    private func select(_ segment: DecodedSegment) {
        // 只換使用者選的那幾個字：被選字切到的詞，沒選到的部分維持畫面上原本的字。
        // 否則選了「再試」，原本「試試看」剩下的「試看」會被重組成「是看」，又要再選一次
        var kept: [DecodedSegment] = []
        for old in walked where old.start < segment.end && segment.start < old.end
            && (old.start < segment.start || old.end > segment.end) {
            guard let reading = old.reading else { continue }
            let syllables = reading.split(separator: "-").map(String.init)
            let chars = Array(old.value)
            guard syllables.count == old.length, chars.count == old.length else { continue }
            func piece(_ from: Int, _ to: Int) -> DecodedSegment {
                DecodedSegment(
                    start: from, length: to - from,
                    value: String(chars[(from - old.start)..<(to - old.start)]),
                    reading: syllables[(from - old.start)..<(to - old.start)].joined(separator: "-"))
            }
            if old.start < segment.start { kept.append(piece(old.start, segment.start)) }
            if old.end > segment.end { kept.append(piece(segment.end, old.end)) }
        }
        pins.removeAll { $0.start < segment.end && segment.start < $0.end }
        pins.append(segment)
        pins += kept
        keptPins = keptPins.filter { pins.contains($0) } + kept
        if let reading = segment.reading, !DateMacro.forms(for: reading).contains(segment.value) {
            userPhrases?.bump(reading: reading, value: segment.value)
        }
        rewalk()
        cursor = min(segment.end + 1, elements.count)  // 指向下一個字（游標＝其右邊）
        sheet = nil
    }

    // MARK: - 元素操作

    private func insertReading(_ syllable: Syllable, keys: String) {
        insert(.reading(syllable.canonical), keys: keys)
    }

    private func insertLiteral(_ text: String) {
        insert(.literal(text), keys: text)
    }

    private func insert(_ element: Element, keys: String) {
        pins = pins.compactMap { pin in
            if pin.end <= cursor { return pin }
            if pin.start >= cursor {
                return DecodedSegment(start: pin.start + 1, length: pin.length, value: pin.value, reading: pin.reading)
            }
            return nil  // 插入點落在 pin 中間：拆掉
        }
        elements.insert(element, at: cursor)
        elementKeys.insert(keys, at: cursor)
        cursor += 1
        rewalk()
    }

    private func removeElement(at index: Int) {
        pins = pins.compactMap { pin in
            if pin.end <= index { return pin }
            if pin.start > index {
                return DecodedSegment(start: pin.start - 1, length: pin.length, value: pin.value, reading: pin.reading)
            }
            return nil  // 覆蓋刪除點的 pin：拆掉
        }
        elements.remove(at: index)
        elementKeys.remove(at: index)
        cursor -= 1
        rewalk()
    }

    private func rewalk() {
        walked = decoder.walk(elements, pins: pins)
        aiCompletion = nil  // 組字區變了：舊的補句作廢
    }

    /// 結束英文接續段（Shift 單擊時由殼層呼叫）
    public func endLiteralRun() {
        isInLiteralRun = false
    }

    private func isLiteral(at index: Int) -> Bool {
        guard elements.indices.contains(index) else { return false }
        if case .literal = elements[index] { return true }
        return false
    }

    private func reset() {
        elements = []
        elementKeys = []
        cursor = 0
        pins = []
        keptPins = []
        walked = []
        composer.clear()
        sheet = nil
        bilingual = nil
        associationArmed = false
        isInLiteralRun = false
        cancelNumericRun()
    }

    private func flushOutput() -> Output {
        // 這裡刻意不碰數字提示：「打」＝2ㄉ8ㄚ3ˇ 整串都是數字鍵，
        // Enter 若自動選數字就會把打好的中文換成 283。要數字請按 Tab。
        guard let text = flush() else { return .ignored }
        return Output(handled: true, commitText: text)
    }

    private func committedText() -> String {
        spaced(elementTexts() + [composingText]).joined()
    }

    /// 漢字與英數字相鄰處補一個空白（加在後一段開頭）。已有空白就不再加，重複套用結果不變。
    /// ponytail: 只看組字區內部；跟 app 裡已上屏的前文之間不補（要讀 client 前文才做得到）
    private func spaced(_ texts: [String]) -> [String] {
        guard autoSpacing else { return texts }
        func isHan(_ ch: Character) -> Bool { ch.unicodeScalars.first?.properties.isIdeographic == true }
        func isAlnum(_ ch: Character) -> Bool { ch.isASCII && (ch.isLetter || ch.isNumber) }
        var result = texts
        var previous: Character?
        for index in result.indices {
            guard let first = result[index].first else { continue }
            if let previous, (isHan(previous) && isAlnum(first)) || (isAlnum(previous) && isHan(first)) {
                result[index] = " " + result[index]
            }
            previous = result[index].last
        }
        return result
    }

    /// 每個元素對應的顯示文字：詞值一字對一音時逐字分配，否則整段掛在首元素
    /// converted：套用輸出轉換（簡體）。AI 補句／校正要拿詞庫原文（繁體），傳 false
    private func elementTexts(converted: Bool = true) -> [String] {
        var texts = [String](repeating: "", count: elements.count)
        for segment in walked {
            let chars = Array(segment.value)
            if chars.count == segment.length {
                for (offset, ch) in chars.enumerated() {
                    texts[segment.start + offset] = String(ch)
                }
            } else if segment.start < texts.count {
                texts[segment.start] = segment.value
            }
        }
        if converted, let outputTransform { texts = texts.map(outputTransform) }
        return spaced(texts)
    }

    /// 游標所在的詞段（按 ↓ 開候選的對象）
    private func anchorSegment() -> DecodedSegment? {
        guard !elements.isEmpty else { return nil }
        let index = anchorIndex
        return walked.first { $0.start <= index && index < $0.end }
    }

    /// ↓ 要換的字：句中是游標右邊那個字（殼層在它底下畫底線，像方塊游標），句尾是最後一個字
    private var anchorIndex: Int { cursor < elements.count ? cursor : max(0, elements.count - 1) }
}
