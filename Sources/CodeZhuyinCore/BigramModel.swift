import Foundation

/// 整句組字用的詞語接續模型（bigram）。
///
/// 檔案格式是善解輸入法 BopoMola 的 `SJLM0001`（模型「通語」SJ-LM-7-9.7M，CC BY-SA 4.0，
/// 由中文維基百科、Common Voice、Tatoeba 等語料統計），格式與機率公式依
/// BopoMola `docs/spec/models.md` §3.1、`docs/spec/decoder.md` §3.1（Apache-2.0）重寫成 Swift：
///
///     有保留的詞對：P(w|v) = (次數 − D) / 前文總數 + back(v)·pb
///     其他：        P(w|v) = back(v)·pb          （v 沒有前文條目時 back = 1）
///     back(v) = 1 − Σ(次數 − D) / 前文總數
///
/// pb 是詞庫分數換成的機率（呼叫端給）。有「承接」Kneser–Ney 側檔（SJ-KN-2-397K，`SJKN0002`，
/// BopoMola `docs/spec/models.md` §3.3、`decoder.md` §3.3）時，模型詞彙裡的詞的 pb 先換成
///
///     pb_KN = β·(N(w)+1)/ΣN′ + (1−β)·pb      N(w)＝w 接在幾種不同的詞後面
///
/// 只出現在固定搭配裡的字（「長」只在「長大」「長高」裡常見）回退機率因此變小，
/// 常用單字組合不會靠單字頻率贏過整詞。句尾與詞彙外的詞不換。
///
/// 整個檔用唯讀 mmap，不複製進記憶體（約 88 MB 的乾淨頁面，
/// 系統隨時可丟），載入時只多算一張每個前文的 back 表（約 1.8 MB）。
public final class BigramModel: @unchecked Sendable {
    /// 一個詞在模型裡當「前一個詞」的位置（沒有前文條目＝nil，機率只剩回退）
    public struct Context: Equatable, Sendable {
        let index: Int?
        public static let none = Context(index: nil)
    }

    public enum LoadError: Error { case format(String) }

    /// 句首 `<s>` 與句尾 `</s>` 的詞 id
    public static let sentenceStart = "<s>"
    private static let sentenceEndID = 1

    private let storage: NSData
    private let base: UnsafeRawPointer
    private let vocabCount: Int
    /// 第 i 個詞的 UTF-8 位元組在檔案裡的範圍：vocabStart[i] ..< vocabStart[i + 1] − 2
    private let vocabStart: [UInt32]
    private let discount: Double
    private let contextCount: Int
    private let contextIDOffset: Int
    private let contextTotalOffset: Int
    private let contextRangeOffset: Int
    private let nextOffset: Int
    private let countOffset: Int
    private let back: [Double]
    /// P(</s>) 的回退值：句尾總次數 ÷ N
    private let endBackoff: Double
    /// 承接側檔：每個詞的接續次數 N(w)（u32[V]，唯讀映射）；nil＝沒有側檔
    private let continuation: NSData?
    private let continuationTotal: Double
    /// 承接的權重 β（取側檔檔頭；出貨的檔是 1）
    public let kneserNeyBeta: Double
    public var hasKneserNey: Bool { continuation != nil }

    /// - Parameter kneserNey: 承接側檔 `kn.sjkn`；nil 或檔不存在就只用 bigram
    public convenience init(contentsOf url: URL, kneserNey: URL? = nil) throws {
        let side = try kneserNey.flatMap { url -> NSData? in
            FileManager.default.fileExists(atPath: url.path) ? try NSData(contentsOf: url, options: .alwaysMapped) : nil
        }
        try self.init(data: try NSData(contentsOf: url, options: .alwaysMapped), kneserNey: side)
    }

    public init(data: NSData, kneserNey side: NSData? = nil) throws {
        // 初始化完成前不能碰 self：一律用區域變數讀檔
        let ptr = data.bytes
        let length = data.length
        func r16(_ at: Int) -> Int { Int(UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: at, as: UInt16.self))) }
        func r32(_ at: Int) -> Int { Int(UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: at, as: UInt32.self))) }
        func r64(_ at: Int) -> UInt64 { UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: at, as: UInt64.self)) }

        guard length >= 36, memcmp(ptr, "SJLM0001", 8) == 0 else { throw LoadError.format("magic") }
        let v = r32(8)
        let total = r64(12)
        let endTotal = r64(20)
        let d = Double(bitPattern: r64(28))
        guard v >= 2, total > 0, d.isFinite else { throw LoadError.format("header") }

        var offset = 36
        var starts = [UInt32]()
        starts.reserveCapacity(v + 1)
        for _ in 0..<v {
            guard offset + 2 <= length else { throw LoadError.format("vocab") }
            let size = r16(offset)
            offset += 2
            starts.append(UInt32(offset))
            offset += size
        }
        guard offset <= length else { throw LoadError.format("vocab") }
        starts.append(UInt32(offset + 2))  // 讓最後一個詞也能用「下一個起點 − 2」算結尾
        offset += 8 * v  // unigram 次數：解碼用不到

        guard offset + 4 <= length else { throw LoadError.format("contexts") }
        let c = r32(offset)
        offset += 4
        let idOffset = offset
        offset += 4 * c
        let totalOffset = offset
        offset += 8 * c
        let rangeOffset = offset
        offset += 4 * (c + 1)
        guard offset + 4 <= length else { throw LoadError.format("entries") }
        let e = r32(offset)
        offset += 4
        let nextStart = offset
        offset += 4 * e
        let countStart = offset
        offset += 4 * e
        guard offset == length else { throw LoadError.format("length") }

        var backs = [Double](repeating: 1, count: c)
        for i in 0..<c {
            let lo = r32(rangeOffset + 4 * i)
            let hi = r32(rangeOffset + 4 * (i + 1))
            guard lo <= hi, hi <= e else { throw LoadError.format("range") }
            var kept = 0.0
            for j in lo..<hi { kept += Double(r32(countStart + 4 * j)) - d }
            let contextTotal = Double(r64(totalOffset + 8 * i))
            guard contextTotal > 0 else { throw LoadError.format("total") }
            backs[i] = 1 - kept / contextTotal
        }

        // 承接側檔：magic、V（u32）、通語 SHA-256（32）、θ（u32）、β（f64）、ΣN′（u64）、N u32[V]
        var sideTotal = 0.0
        var beta = 0.0
        if let side {
            let sp = side.bytes
            guard side.length == 64 + 4 * v, memcmp(sp, "SJKN0002", 8) == 0,
                  Int(UInt32(littleEndian: sp.loadUnaligned(fromByteOffset: 8, as: UInt32.self))) == v
            else { throw LoadError.format("kn") }
            beta = Double(bitPattern: UInt64(littleEndian: sp.loadUnaligned(fromByteOffset: 48, as: UInt64.self)))
            sideTotal = Double(UInt64(littleEndian: sp.loadUnaligned(fromByteOffset: 56, as: UInt64.self)))
            guard (0...1).contains(beta), sideTotal > 0 else { throw LoadError.format("kn header") }
        }

        storage = data
        continuation = side
        continuationTotal = sideTotal
        kneserNeyBeta = beta
        base = ptr
        vocabCount = v
        vocabStart = starts
        discount = d
        contextCount = c
        contextIDOffset = idOffset
        contextTotalOffset = totalOffset
        contextRangeOffset = rangeOffset
        nextOffset = nextStart
        countOffset = countStart
        back = backs
        endBackoff = Double(endTotal) / Double(total)
    }

    private func u32(_ at: Int) -> Int {
        Int(UInt32(littleEndian: base.loadUnaligned(fromByteOffset: at, as: UInt32.self)))
    }

    /// 詞的 id（不在模型詞彙裡＝nil）。詞彙 id 2 起依 UTF-8 位元組排序，二分搜尋
    public func wordID(_ word: String) -> Int? {
        if word == Self.sentenceStart { return 0 }
        let key = Array(word.utf8)
        guard !key.isEmpty else { return nil }
        return key.withUnsafeBufferPointer { key -> Int? in
            var lo = 2, hi = vocabCount
            while lo < hi {
                let mid = (lo + hi) / 2
                let start = Int(vocabStart[mid])
                let size = Int(vocabStart[mid + 1]) - 2 - start
                let shared = min(size, key.count)
                var order = memcmp(base + start, key.baseAddress!, shared)
                if order == 0 { order = size < key.count ? -1 : (size > key.count ? 1 : 0) }
                if order == 0 { return mid }
                if order < 0 { lo = mid + 1 } else { hi = mid }
            }
            return nil
        }
    }

    /// 以 id 當前一個詞的前文（nil＝詞彙外，等同沒有前文條目）
    public func context(of id: Int?) -> Context {
        guard let id else { return .none }
        var lo = 0, hi = contextCount
        while lo < hi {
            let mid = (lo + hi) / 2
            let value = u32(contextIDOffset + 4 * mid)
            if value == id { return Context(index: mid) }
            if value < id { lo = mid + 1 } else { hi = mid }
        }
        return .none
    }

    public func context(of word: String) -> Context { context(of: wordID(word)) }

    /// 這個詞在模型裡有沒有接續資料（游標前文要選得出歷史詞才用）
    public func hasContext(_ word: String) -> Bool { context(of: word).index != nil }

    /// 承接換過的回退值：詞彙內的詞（id ≥ 2）換成 β·N′/ΣN′ + (1−β)·pb，其他照舊
    func continuationBackoff(of word: Int?, backoff pb: Double) -> Double {
        guard let continuation, let word, word >= 2 else { return pb }
        let n = UInt32(littleEndian: continuation.bytes.loadUnaligned(fromByteOffset: 64 + 4 * word, as: UInt32.self))
        return kneserNeyBeta * (Double(n) + 1) / continuationTotal + (1 - kneserNeyBeta) * pb
    }

    /// P(w | 前文)；`backoff` 是 w 的詞庫機率（詞庫分數換回機率）。
    /// `kneserNey` 為 false 時不套承接（使用者學過、加了分的詞：換掉 pb 會把加分縮回去，BopoMola 同樣處理）
    public func probability(of word: Int?, after context: Context, backoff: Double, kneserNey: Bool = true) -> Double {
        let pb = kneserNey ? continuationBackoff(of: word, backoff: backoff) : backoff
        guard let i = context.index else { return pb }
        if let word {
            let lo = u32(contextRangeOffset + 4 * i)
            var low = lo, high = u32(contextRangeOffset + 4 * (i + 1))
            while low < high {
                let mid = (low + high) / 2
                let value = u32(nextOffset + 4 * mid)
                if value == word {
                    let count = u32(countOffset + 4 * mid)
                    guard count != 0 else { break }
                    let contextTotal = Double(UInt64(littleEndian: base.loadUnaligned(
                        fromByteOffset: contextTotalOffset + 8 * i, as: UInt64.self)))
                    return (Double(count) - discount) / contextTotal + back[i] * pb
                }
                if value < word { low = mid + 1 } else { high = mid }
            }
        }
        return back[i] * pb
    }

    /// P(</s> | 前文)：句尾項用
    public func endProbability(after context: Context) -> Double {
        probability(of: Self.sentenceEndID, after: context, backoff: endBackoff, kneserNey: false)
    }
}
