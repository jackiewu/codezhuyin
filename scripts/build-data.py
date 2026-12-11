#!/usr/bin/env python3
"""將小麥注音（McBopomofo，MIT）原始詞庫轉為 CodeZhuyin 詞庫 data.txt。

輸出行格式（沿用 mcbopomofo sorted 格式）：
    讀音(音節以-連接) 詞 ln機率
"""
import collections
import math
import pathlib

SRC = pathlib.Path(".lexicon-src")
OUT = pathlib.Path("Resources/data/data.txt")


def rows(name):
    path = SRC / name
    if not path.exists():
        return
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        if parts:
            yield parts


def add_sandhi(scores):
    """照實際讀音打也找得到詞（scripts/sandhi-add.tsv，取自善解輸入法 BopoMola，MIT）：
    「一／不／法」的本調與變調互通、「這個」打 ㄓㄟˋ、輕聲詞打本調（東西打 ㄉㄨㄥ ㄒㄧ）。
    新讀音沿用這個詞在詞庫裡最高的分數；詞庫沒有的詞、已經有的讀音不動。"""
    best = {}
    for (r, w), s in scores.items():
        best[w] = max(s, best.get(w, -math.inf))
    added = 0
    path = pathlib.Path(__file__).with_name("sandhi-add.tsv")
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line or line.startswith("#"):
            continue
        reading, word = line.split("\t")[:2]
        if word in best and (reading, word) not in scores:
            scores[(reading, word)] = best[word]
            added += 1
    print(f"變調與輕聲本調讀音：加 {added:,} 條")


# 詞頻（語料出現次數）
counts = {}
for p in rows("phrase.occ"):
    if len(p) >= 2 and p[1].isdigit():
        counts[p[0]] = max(counts.get(p[0], 0), int(p[1]))

# 注意：小麥的 exclusion.txt 是「語料計數修正表」（算 A 的次數時排除 B 裡的 A），
# 不是詞的排除清單；phrase.occ 已是計數後的結果，這裡不需要它。

# 破音字讀音權重（小麥 heterophony 表）：字的詞頻只該歸給常用讀音，
# 否則「和」的超高詞頻會灌進罕用音 ㄏㄨㄛˋ，把「或」壓下去。
hetero = {}  # 字 → {讀音 → 權重}
for name, factor in [("heterophony1.list", 1.0), ("heterophony2.list", 0.2), ("heterophony3.list", 0.05)]:
    for p in rows(name):
        if len(p) >= 2:
            hetero.setdefault(p[0], {})[p[1]] = factor


def reading_factor(ch, syl):
    if ch not in hetero:
        return 1.0  # 非破音字（或表上沒有）：不打折
    return hetero[ch].get(syl, 0.002)  # 表上有這個字但不是列出的讀音：重打折

entries = {}  # (讀音, 詞) -> 出現次數

# 詞條：BPMFMappings 每行「詞 音節…」
for p in rows("BPMFMappings.txt"):
    word, syls = p[0], p[1:]
    if not syls:
        continue
    if len(word) != len(syls):  # 防呆：字數與音節數不符的列
        continue
    key = ("-".join(syls), word)
    entries[key] = max(entries.get(key, 0), counts.get(word, 0))

# 單字（含破音字）：BPMFBase 行序反映同讀音內的預設排序
char_rank = {}
rank_within = collections.Counter()
for p in rows("BPMFBase.txt"):
    ch, syl = p[0], p[1]
    key = (syl, ch)
    if key not in char_rank:
        char_rank[key] = rank_within[syl]
        rank_within[syl] += 1
    weighted = counts.get(ch, 0) * reading_factor(ch, syl)
    entries[key] = max(entries.get(key, 0), weighted)

total = sum(counts.values()) or 1


def score(key, c):
    s = math.log((c + 0.5) / total)
    # ponytail: unigram 加 0.5 平滑；零頻單字靠 BPMFBase 行序微調排序。
    # 品質不夠再升級 bigram。
    return s - 0.0001 * char_rank.get(key, 0)


scores = {key: score(key, c) for key, c in entries.items()}

# 常用詞優先（scripts/preferred-words.txt）：語料偏一般文章，工作用語常輸給同音詞
# （程式→城市、匯出→會出），或根本沒收（截圖、蝦皮）。表上的詞提到同讀音第一名，
# 只領先 0.01——使用者選一次別的字，學習加權（≥1.39）就翻回去。
NEW_WORD_SCORE = -12.0  # 詞庫沒有的詞：約當常見雙字詞，穩贏拆成單字
by_reading = collections.defaultdict(list)
for (r, w), s in scores.items():
    by_reading[r].append((s, w))
preferred = pathlib.Path(__file__).with_name("preferred-words.txt")
preferred_keys = set()  # 表上的（讀音, 詞）：data.txt 第四欄寫 *，整句選字另外加分
for line in preferred.read_text().splitlines():
    parts = line.split()
    if not parts or parts[0].startswith("#"):
        continue
    word, syls = parts[0], parts[1:]
    if syls:
        key = ("-".join(syls), word)
        scores.setdefault(key, NEW_WORD_SCORE)
        by_reading[key[0]].append((scores[key], word))
    keys = [k for k in scores if k[1] == word] if not syls else [key]
    if not keys:
        print(f"警告：{word} 不在詞庫，請在 preferred-words.txt 補上注音")
    for r, w in keys:
        rival = max((s for s, other in by_reading[r] if other != w), default=-math.inf)
        scores[(r, w)] = max(scores[(r, w)], rival + 0.01)
        preferred_keys.add((r, w))

add_sandhi(scores)

lines = [f"{r} {w} {s:.6f}" + (" *" if (r, w) in preferred_keys else "") for (r, w), s in scores.items()]
lines.sort()
OUT.parent.mkdir(parents=True, exist_ok=True)
OUT.write_text("# format org.openvanilla.mcbopomofo.sorted\n" + "\n".join(lines) + "\n")
print(f"完成：{OUT}（{len(lines):,} 條）")
