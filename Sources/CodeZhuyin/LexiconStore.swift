import Foundation
import CodeZhuyinCore

/// 詞庫單例：首次啟動於背景載入，載妥前按鍵一律放行（不到一秒）。
enum LexiconStore {
    private(set) static var lexicon: Lexicon?
    private(set) static var englishDetector: EnglishDetector?
    /// 詞語接續模型（App 內附 data/lm/bigram.sjlm＋承接側檔 kn.sjkn，CC BY-SA 4.0）：沒有檔就是 nil，組字退回只看詞頻
    private(set) static var languageModel: BigramModel?
    private static var loading = false
    private static var systemWords: [String] = []

    /// 情境的英文詞變了：重建英文偵測詞表（背景做，約 0.1 秒）
    static func refreshEnglish() {
        guard lexicon != nil else { return }
        let words = systemWords + TechWords.list + Contexts.store.englishWords
        DispatchQueue.global(qos: .userInitiated).async {
            let detector = EnglishDetector(words: words)
            DispatchQueue.main.async { englishDetector = detector }
        }
    }

    static func bootstrap() {
        guard lexicon == nil, !loading else { return }
        loading = true
        let url = Bundle.main.url(forResource: "data", withExtension: "txt", subdirectory: "data")
        let lmURL = Bundle.main.url(forResource: "bigram", withExtension: "sjlm", subdirectory: "data/lm")
        let knURL = Bundle.main.url(forResource: "kn", withExtension: "sjkn", subdirectory: "data/lm")
        let contextEnglish = Contexts.store.englishWords  // 主執行緒先取好，背景只讀複本
        DispatchQueue.global(qos: .userInitiated).async {
            let loaded: Lexicon
            if let url, let lex = try? Lexicon(contentsOf: url) {
                loaded = lex
            } else {
                Log.general.error("詞庫載入失敗（bundle 缺 data/data.txt），改用空詞庫")
                loaded = Lexicon(dataText: "")
            }
            // 英文偵測：系統內建詞表（公有領域），失敗只是少了自動偵測
            // 再補上系統詞典沒有的現代與技術用詞（google、github、docker…）
            let system = (try? String(contentsOf: URL(fileURLWithPath: "/usr/share/dict/words"), encoding: .utf8))?
                .split(separator: "\n").map(String.init) ?? []
            let detector: EnglishDetector? = EnglishDetector(words: system + TechWords.list + contextEnglish)
            var model: BigramModel?
            if let lmURL {
                do {
                    do {
                        model = try BigramModel(contentsOf: lmURL, kneserNey: knURL)
                    } catch {
                        // 承接側檔壞了也不影響 bigram：退回不帶側檔
                        Log.general.error("承接側檔載入失敗：\(String(describing: error), privacy: .public)，只用 bigram")
                        model = try BigramModel(contentsOf: lmURL)
                    }
                } catch {
                    Log.general.error("語言模型載入失敗：\(String(describing: error), privacy: .public)，組字改回只看詞頻")
                }
            }
            DispatchQueue.main.async {
                languageModel = model
                lexicon = loaded
                systemWords = system
                englishDetector = detector
                loading = false
                Log.general.info("詞庫就緒：\(loaded.entryCount) 條；英文偵測：\(detector == nil ? "無" : "有")；語言模型：\(model == nil ? "無" : "有")")
            }
        }
    }
}
