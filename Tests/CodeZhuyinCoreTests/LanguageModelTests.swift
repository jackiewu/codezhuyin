import Foundation
import Testing
@testable import CodeZhuyinCore

/// 在記憶體裡組一個小小的 SJLM0001 模型（格式同 BopoMola docs/spec/models.md §3.1）
func 組模型(
    詞: [String],
    接續: [String: (總數: UInt64, 後繼: [(String, UInt32)])],
    總次數: UInt64 = 1000,
    句尾次數: UInt64 = 100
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
    return try! BigramModel(data: bytes as NSData)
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
