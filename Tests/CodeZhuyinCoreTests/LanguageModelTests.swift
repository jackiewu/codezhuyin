import Foundation
import Testing
@testable import CodeZhuyinCore

/// 在記憶體裡組一個小小的 SJLM0001 模型（格式同 BopoMola docs/spec/models.md §3.1）
func 組模型(
    詞: [String],
    接續: [String: (總數: UInt64, 後繼: [(String, UInt32)])],
    總次數: UInt64 = 1000,
    句尾次數: UInt64 = 100,
    承接: [String: UInt32]? = nil,
    β: Double = 1
) -> BigramModel {
    let vocab = ["<s>", "</s>"] + 詞.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
    let id = Dictionary(uniqueKeysWithValues: vocab.enumerated().map { ($1, $0) })
    var bytes = Data("SJLM0001".utf8)
    func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) } }
    put(UInt32(vocab.count))
    put(總次數)
    put(句尾次數)
    put(0.75.bitPattern)
    for word in vocab {
        put(UInt16(word.utf8.count))
        bytes.append(contentsOf: Array(word.utf8))
    }
    for _ in vocab { put(UInt64(1)) }
    let contexts = 接續.keys.map { id[$0]! }.sorted()
    put(UInt32(contexts.count))
    for c in contexts { put(UInt32(c)) }
    for c in contexts { put(接續[vocab[c]]!.總數) }
    var entries: [(UInt32, UInt32)] = []
    var offsets: [UInt32] = [0]
    for c in contexts {
        let next = 接續[vocab[c]]!.後繼.map { (UInt32(id[$0.0]!), $0.1) }.sorted { $0.0 < $1.0 }
        entries += next
        offsets.append(UInt32(entries.count))
    }
    for o in offsets { put(o) }
    put(UInt32(entries.count))
    for e in entries { put(e.0) }
    for e in entries { put(e.1) }
    // 承接側檔 SJKN0002：magic、V、通語 SHA-256（測試不核對，填 0）、θ、β、ΣN′、N u32[V]
    let side: Data? = 承接.map { counts in
        var side = Data("SJKN0002".utf8)
        func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { side.append(contentsOf: $0) } }
        put(UInt32(vocab.count))
        side.append(Data(count: 32))
        put(UInt32(1))
        put(β.bitPattern)
        let n = vocab.map { counts[$0] ?? 0 }
        put(UInt64(n.dropFirst(2).reduce(0) { $0 + UInt64($1) + 1 }))
        for value in n { put(value) }
        return side
    }
    return try! BigramModel(data: bytes as NSData, kneserNey: side.map { $0 as NSData })
}

private let 接續詞庫 = Lexicon(dataText: """
ㄗㄞˋ 在 -4.0
ㄗㄞˋ 再 -5.0
ㄐㄧㄢˋ 見 -6.0
ㄐㄧㄢˋ 件 -5.5
ㄕㄨㄛ 說 -5.0
""")

private let 接續模型 = 組模型(
    詞: ["在", "再", "見", "件", "說", "我們"],
    接續: [
        "再": (總數: 100, 後繼: [("見", 90)]),
        "在": (總數: 100, 後繼: [("說", 10)]),
        "我們": (總數: 50, 後繼: [("再", 30)]),
    ]
)

@Test func 語言模型機率公式() {
    let model = 接續模型
    let 再 = model.context(of: "再")
    let 見 = model.wordID("見")
    #expect(見 != nil)
    #expect(model.wordID("不存在") == nil)
    // 保留的詞對：(90 − 0.75)/100 + back·pb，back = 1 − (90 − 0.75)/100
    let back = 1 - 89.25 / 100
    #expect(abs(model.probability(of: 見, after: 再, backoff: 0.01) - (0.8925 + back * 0.01)) < 1e-12)
    // 沒保留的詞：只剩 back·pb
    #expect(abs(model.probability(of: model.wordID("件"), after: 再, backoff: 0.01) - back * 0.01) < 1e-12)
    // 沒有前文條目：等於 pb
    #expect(model.probability(of: 見, after: model.context(of: "見"), backoff: 0.01) == 0.01)
}

@Test func 語言模型讓前後詞決定同音字() {
    var decoder = SentenceDecoder(lexicon: 接續詞庫)
    let 讀音: [Element] = [.reading("ㄗㄞˋ"), .reading("ㄐㄧㄢˋ")]
    #expect(decoder.walk(讀音).map(\.value).joined() == "在件")  // 只看詞頻
    decoder.languageModel = 接續模型
    #expect(decoder.walk(讀音).map(\.value).joined() == "再見")  // 再→見 的接續贏過詞頻
}

@Test func 游標前文當第一個詞的前一詞() {
    var decoder = SentenceDecoder(lexicon: 接續詞庫)
    decoder.languageModel = 接續模型
    #expect(decoder.walk([.reading("ㄗㄞˋ")]).map(\.value) == ["在"])
    decoder.leftContext = "下次我們"
    #expect(SentenceDecoder.historyWord(decoder.leftContext, model: 接續模型) == "我們")
    #expect(decoder.walk([.reading("ㄗㄞˋ")]).map(\.value) == ["再"])
    // 結尾不是漢字：從句首算
    #expect(SentenceDecoder.historyWord("我們 ok", model: 接續模型) == "<s>")
}

@Test func 前文出現過的字對加分() {
    #expect(SentenceDecoder.recurringPairs("上次那份文件").contains("文件"))
    #expect(SentenceDecoder.recurringPairs("abc見面").contains("見面"))
    #expect(!SentenceDecoder.recurringPairs("ab cd").contains("ab"))
    // 前文有「再見」：就算詞頻偏「在件」、也沒有接續資料，重現加分把它拉回來
    var decoder = SentenceDecoder(lexicon: 接續詞庫)
    decoder.languageModel = 組模型(詞: ["在", "再", "見", "件"], 接續: [:])
    #expect(decoder.walk([.reading("ㄗㄞˋ"), .reading("ㄐㄧㄢˋ")]).map(\.value).joined() == "在件")
    decoder.leftContext = "剛剛說了再見"
    #expect(decoder.walk([.reading("ㄗㄞˋ"), .reading("ㄐㄧㄢˋ")]).map(\.value).joined() == "再見")
}

@Test func 語言模型下pin照樣強制() {
    var decoder = SentenceDecoder(lexicon: 接續詞庫)
    decoder.languageModel = 接續模型
    let pin = DecodedSegment(start: 0, length: 1, value: "在", reading: "ㄗㄞˋ")
    let result = decoder.walk([.reading("ㄗㄞˋ"), .reading("ㄐㄧㄢˋ")], pins: [pin])
    #expect(result.first?.value == "在")
}

@Test func 承接換掉回退值() {
    // 「長」只出現在固定搭配裡（接續次數 0），「漲」接在很多詞後面
    let model = 組模型(
        詞: ["長", "漲", "高"],
        接續: ["高": (總數: 10, 後繼: [("長", 5)])],
        承接: ["長": 0, "漲": 9, "高": 3],
        β: 1
    )
    #expect(model.hasKneserNey)
    let ΣN = Double(1 + 10 + 4)
    let 長 = model.wordID("長"), 漲 = model.wordID("漲")
    // 沒有前文條目：P = pb_KN = β·N′/ΣN′ + (1−β)·pb，β = 1 時和詞庫機率無關
    #expect(abs(model.probability(of: 漲, after: .none, backoff: 0.5) - 10 / ΣN) < 1e-12)
    #expect(abs(model.probability(of: 長, after: .none, backoff: 0.5) - 1 / ΣN) < 1e-12)
    // 學過的詞不套承接
    #expect(model.probability(of: 長, after: .none, backoff: 0.5, kneserNey: false) == 0.5)
    // 保留的詞對：(c − D)/總數 + back·pb_KN
    let 高 = model.context(of: "高")
    let back = 1 - 4.25 / 10
    #expect(abs(model.probability(of: 長, after: 高, backoff: 0.5) - (0.425 + back / ΣN)) < 1e-12)
    // 句尾不套承接
    #expect(model.endProbability(after: .none) == 0.1)
}

@Test func 承接側檔詞數不合就載入失敗() {
    let bad = Data("SJKN0002".utf8) + Data(count: 56)
    #expect(throws: BigramModel.LoadError.self) {
        _ = try BigramModel(data: 組模型資料() as NSData, kneserNey: bad as NSData)
    }
}

/// 最小的 SJLM0001：只有 <s>、</s> 與一個詞，沒有前文條目
private func 組模型資料() -> Data {
    var bytes = Data("SJLM0001".utf8)
    func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) } }
    let vocab = ["<s>", "</s>", "長"]
    put(UInt32(vocab.count))
    put(UInt64(1000))
    put(UInt64(100))
    put(0.75.bitPattern)
    for word in vocab {
        put(UInt16(word.utf8.count))
        bytes.append(contentsOf: Array(word.utf8))
    }
    for _ in vocab { put(UInt64(1)) }
    put(UInt32(0))      // 前文數
    put(UInt32(0))      // offsets[0]
    put(UInt32(0))      // 條目數
    return bytes
}

@Test func 常用詞優先表的詞在語言模型下仍然優先() {
    // 使用者回報：單打 ㄔㄥˊ ㄕˋ 出「城市」。表上的詞在詞庫只領先 0.01，語料統計一壓就輸
    let 詞庫 = Lexicon(dataText: """
    ㄔㄥˊ-ㄕˋ 程式 -6.99 *
    ㄔㄥˊ-ㄕˋ 城市 -7.0
    """)
    #expect(詞庫.unigrams("ㄔㄥˊ-ㄕˋ").first?.preferred == true)
    let model = 組模型(詞: ["城市", "程式"], 接續: ["<s>": (總數: 1000, 後繼: [("城市", 2)])])
    var decoder = SentenceDecoder(lexicon: 詞庫)
    decoder.languageModel = model
    let 讀音: [Element] = [.reading("ㄔㄥˊ"), .reading("ㄕˋ")]
    #expect(decoder.walk(讀音).map(\.value) == ["程式"])
    decoder.preferredBonus = 0
    #expect(decoder.walk(讀音).map(\.value) == ["城市"])  // 沒有加分就被語料統計蓋掉
}

@Test func 罕用讀音的字不會蓋過這個音的常用字() {
    // 使用者回報：打 ㄧㄡˋ 一直出「有」。語言模型不看讀音，只知道「有」比「又」常見
    let 詞庫 = Lexicon(dataText: """
    ㄧㄡˇ 有 -4.9
    ㄧㄡˋ 又 -7.2
    ㄧㄡˋ 有 -11.1
    ㄔㄤˊ 長 -6.5
    ㄓㄤˇ 長 -12.7
    ㄔㄥˊ-ㄓㄤˇ 成長 -8.0
    ㄧˊ 一 -12.0
    ㄧ 一 -4.0
    """)
    #expect(詞庫.isRareReading("ㄧㄡˋ", "有"))
    #expect(!詞庫.isRareReading("ㄧㄡˋ", "又"))
    #expect(!詞庫.isRareReading("ㄓㄤˇ", "長"))  // 多字詞（成長）常用這個讀音
    #expect(!詞庫.isRareReading("ㄧˊ", "一"))    // 變調照唸法打
    let model = 組模型(詞: ["有", "又"], 接續: ["<s>": (總數: 1000, 後繼: [("有", 300), ("又", 5)])])
    var decoder = SentenceDecoder(lexicon: 詞庫)
    decoder.languageModel = model
    #expect(decoder.walk([.reading("ㄧㄡˋ")]).map(\.value) == ["又"])
    decoder.rareReadingPenalty = 0
    #expect(decoder.walk([.reading("ㄧㄡˋ")]).map(\.value) == ["有"])  // 不扣分就被語料統計蓋掉
}

@Test func 單打一個音時選過的字優先() {
    // 使用者回報：打「地」出現別的字。語言模型覺得單獨一個字「第」比較常見，選過「地」也沒用
    let 詞庫 = Lexicon(dataText: """
    ㄉㄧˋ 地 -6.1
    ㄉㄧˋ 第 -6.9
    ㄧ 一 -4.0
    ㄉㄧˋ-ㄧ 第一 -7.0
    """)
    let model = 組模型(
        詞: ["地", "第", "一", "第一"],
        接續: ["<s>": (總數: 1000, 後繼: [("第", 300), ("地", 20), ("第一", 50)])]
    )
    var decoder = SentenceDecoder(lexicon: 詞庫)
    decoder.languageModel = model
    #expect(decoder.walk([.reading("ㄉㄧˋ")]).map(\.value) == ["第"])
    decoder.scoreBonus = { _, value in value == "地" ? 2.0 * log(2.0) : 0 }  // 選過一次
    #expect(decoder.walk([.reading("ㄉㄧˋ")]).map(\.value) == ["地"])
    // 句子裡照舊看前後文：不會把「第一」拆成「地」＋「一」
    #expect(decoder.walk([.reading("ㄉㄧˋ"), .reading("ㄧ")]).map(\.value).joined() == "第一")
}
