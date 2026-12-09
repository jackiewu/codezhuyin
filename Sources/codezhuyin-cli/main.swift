import Foundation
import CodeZhuyinCore

// codezhuyin-cli：組字管線 REPL——不安裝輸入法也能驗證整條管線。
// 控制鍵對應：<=← >=→ [=↓ ]=↑ `=退格 \=Esc !=Enter 空白=空白鍵 大寫字母=直出英文

var args = Array(CommandLine.arguments.dropFirst())

// 評估模式：codezhuyin-cli --eval <tsv>（每行「讀音1-讀音2-…⇥預期句子」），量測組句正確率
// 可加 --train <tsv>：先把該檔的句子當作使用者打過的內容學進去，再評估
// 可加 --lm <bigram.sjlm>：用詞語接續模型組字（BK_LAMBDA 可改 λ）。tsv 第三欄（選填）是游標前文
// 同資料夾有承接側檔 kn.sjkn 就一起載入；--no-kn 只用 bigram
// 對答案時「她妳它牠嘗周臺裏」當成「他你他他嚐週台裡」（BopoMola 論文 §4.1 的寬鬆對照）
var evalPath: String?
let noKneserNey = args.contains("--no-kn")
args.removeAll { $0 == "--no-kn" }
var trainPath: String?
var lmPath: String?
for flag in ["--eval", "--train", "--lm"] {
    if let index = args.firstIndex(of: flag), index + 1 < args.count {
        switch flag {
        case "--eval": evalPath = args[index + 1]
        case "--train": trainPath = args[index + 1]
        default: lmPath = args[index + 1]
        }
        args.removeSubrange(index...(index + 1))
    }
}
let languageModel: BigramModel? = lmPath.flatMap { path in
    do {
        let url = URL(fileURLWithPath: path)
        let side = noKneserNey ? nil : url.deletingLastPathComponent().appendingPathComponent("kn.sjkn")
        return try BigramModel(contentsOf: url, kneserNey: side)
    } catch {
        print("語言模型載入失敗：\(path)（\(error)）")
        exit(1)
    }
}

let dataPath = args.first ?? "Resources/data/data.txt"

let lexicon: Lexicon
if let text = try? String(contentsOfFile: dataPath, encoding: .utf8) {
    lexicon = Lexicon(dataText: text)
    print("詞庫：\(dataPath)（\(lexicon.entryCount) 條）")
} else {
    lexicon = Lexicon(dataText: """
    ㄋㄧˇ 你 -4.0
    ㄏㄠˇ 好 -4.5
    ㄋㄧˇ-ㄏㄠˇ 你好 -6.0
    """)
    print("找不到 \(dataPath)，改用內建示範詞庫（先跑 scripts/build-data.sh）")
}

func rows(_ path: String) -> [(readings: [String], expected: String)] {
    ((try? String(contentsOfFile: path, encoding: .utf8))?.split(separator: "\n") ?? []).compactMap {
        let parts = $0.split(separator: "\t", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return nil }
        return (parts[0].split(separator: "-").map(String.init), String(parts[1]))
    }
}

if let evalPath {
    var decoder = SentenceDecoder(lexicon: lexicon)
    decoder.languageModel = languageModel
    if let lambda = ProcessInfo.processInfo.environment["BK_LAMBDA"].flatMap(Double.init) {
        decoder.lambda = lambda
    }
    print("語言模型：\(languageModel.map { "有（λ \(decoder.lambda)，承接\($0.hasKneserNey ? "開" : "關")）" } ?? "無（unigram）")")
    if ProcessInfo.processInfo.environment["BK_FUZZY"] == "1" {
        decoder.fuzzyEnabled = true
        print("相似音：開")
    }

    // 訓練：把句子的正確斷詞當作「使用者打過並上屏」餵進學習庫
    if let trainPath {
        let store = UserPhraseStore(fileURL: nil)
        let plain = SentenceDecoder(lexicon: lexicon)
        for row in rows(trainPath) {
            let elements = row.readings.map { Element.reading($0) }
            // 以正確答案為準：用該句的實際斷詞（先解一次拿到詞邊界，再校正為預期字）
            let segments = plain.walk(elements)
            var words: [String] = []
            var index = 0
            for segment in segments {
                let end = min(index + segment.length, row.expected.count)
                let start = row.expected.index(row.expected.startIndex, offsetBy: index)
                words.append(String(row.expected[start..<row.expected.index(row.expected.startIndex, offsetBy: end)]))
                index = end
            }
            store.noteCommit(words)
        }
        decoder.transitionBonus = { [store] previous, next in
            store.transitionBonus(from: previous, to: next)
        }
        if let weight = ProcessInfo.processInfo.environment["BK_TRANS_WEIGHT"].flatMap(Double.init) {
            decoder.transitionWeight = weight
        }
        print("訓練：\(rows(trainPath).count) 句 → \(store.transitionCount) 組詞對")
    }

    // 寬鬆對照：只差在這幾個通用寫法的句子算對
    func relaxed(_ text: String) -> String {
        let map: [Character: Character] = ["她": "他", "妳": "你", "它": "他", "牠": "他", "嘗": "嚐", "周": "週", "臺": "台", "裏": "裡"]
        return String(text.map { map[$0] ?? $0 })
    }
    var sentenceHits = 0, total = 0, charHits = 0, charTotal = 0
    for line in (try? String(contentsOfFile: evalPath, encoding: .utf8))?.split(separator: "\n") ?? [] {
        let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { continue }
        let elements = parts[0].split(separator: "-").map { Element.reading(String($0)) }
        decoder.leftContext = parts.count > 2 ? String(parts[2]) : ""
        let got = decoder.walk(elements).map(\.value).joined()
        let want = String(parts[1])
        total += 1
        if relaxed(got) == relaxed(want) { sentenceHits += 1 } else { print("✗ \(want)　→　\(got)") }
        charTotal += want.count
        charHits += zip(relaxed(got), relaxed(want)).count { $0 == $1 }
    }
    let sentenceRate = Double(sentenceHits) / Double(max(total, 1)) * 100
    let charRate = Double(charHits) / Double(max(charTotal, 1)) * 100
    print(String(format: "\n整句正確 %d/%d（%.0f%%）　單字正確率 %.1f%%",
                 sentenceHits, total, sentenceRate, charRate))
    exit(0)
}

let engine = InputEngine(lexicon: lexicon)
engine.languageModel = languageModel
engine.userPhrases = UserPhraseStore(fileURL: nil)  // 記憶體版：本次執行內可示範選字學習與自動造詞
engine.englishDetector = try? EnglishDetector(contentsOf: URL(fileURLWithPath: "/usr/share/dict/words"))
print("英文偵測：\(engine.englishDetector == nil ? "無" : "有（Tab 接受提示）")")
print("鍵入大千鍵序（例：su3cl3 → 你好）。控制鍵：< > [ ] ` \\ !　結束：Ctrl-D")

while true {
    print("鍵入> ", terminator: "")
    guard let line = readLine() else { break }
    for ch in line {
        let key: KeyInput
        switch ch {
        case "<": key = .arrowLeft
        case ">": key = .arrowRight
        case "[": key = .arrowDown
        case "]": key = .arrowUp
        case "`": key = .backspace
        case "\\": key = .escape
        case "!": key = .enter
        case "\t": key = .tab
        case " ": key = .space
        case let c where c.isUppercase: key = .englishLiteral(c)
        default: key = .character(ch)
        }
        let output = engine.handle(key)
        if let commit = output.commitText {
            print("【上屏】\(commit)")
        }
    }
    let preedit = engine.preedit()
    if !preedit.isEmpty {
        print("組字區：\(preedit.text)")
    }
    if let sheet = engine.sheetView() ?? engine.englishHintView() {
        let items = sheet.items.enumerated().map { index, item in
            index == sheet.highlightedInPage ? "▶\(item.label).\(item.value)" : " \(item.label).\(item.value)"
        }
        print("候選：\(items.joined(separator: "  "))　（\(sheet.pageIndex + 1)/\(sheet.pageCount) 頁）")
    }
}
