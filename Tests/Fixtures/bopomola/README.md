# BopoMola 評測集（CC0）

取自善解輸入法 BopoMola 的 `eval/dev/`（https://github.com/Nanako0129/BopoMola ，CC0 1.0），
轉成 `codezhuyin-cli --eval` 的格式：`讀音1-讀音2-…⇥正解⇥游標前文（可空）`。

| 檔案 | 列數 | 來源 |
|---|---|---|
| `dev302.tsv` | 302 | `existing.txt`＋`homophones.txt`＋`oov.txt`＋`user-reported.txt` 前 3 列（BopoMola 的開發集 dev302） |
| `user-reported.tsv` | 206 | `user-reported.txt`：使用者回報的真實錯字句 |
| `user-typing.tsv` | 76 | `user-typing.txt`：打字測驗，前文是同一段前面的子句 |

量法（需先 `scripts/fetch-lm.sh`）：

```sh
swift build -c release --product codezhuyin-cli
.build/release/codezhuyin-cli --eval Tests/Fixtures/bopomola/dev302.tsv                                      # 只看詞頻
.build/release/codezhuyin-cli --eval Tests/Fixtures/bopomola/dev302.tsv --lm Resources/data/lm/bigram.sjlm   # 加語言模型（同資料夾的 kn.sjkn 承接側檔一起載入）
.build/release/codezhuyin-cli --eval Tests/Fixtures/bopomola/dev302.tsv --lm Resources/data/lm/bigram.sjlm --no-kn   # 只用 bigram
```

對答案用寬鬆對照（BopoMola 論文 §4.1）：「她妳它牠嘗周臺裏」當成「他你他他嚐週台裡」，只差在這些寫法的句子算對。
