#!/bin/bash
# 下載整句選字用的模型（善解輸入法 BopoMola，CC BY-SA 4.0）到 Resources/data/lm/，比對 SHA-256 後才留下：
#   bigram.sjlm — 通語 SJ-LM-7-9.7M，詞與詞的接續次數（約 88 MB）
#   kn.sjkn     — 承接 SJ-KN-2-397K，Kneser–Ney 接續次數側檔（約 1.6 MB），綁定上面這份通語
# 檔案不進 git。打包（scripts/package-app.sh）時有這些檔就放進 App；沒有就退回只看詞頻的組字。
set -euo pipefail
cd "$(dirname "$0")/.."

BASE="https://github.com/Nanako0129/BopoMola/releases/download"
mkdir -p Resources/data/lm

check() { [ -f "$1" ] && [ "$(shasum -a 256 "$1" | cut -d' ' -f1)" = "$2" ]; }

fetch() {  # fetch <release tag> <檔名> <sha256>
  local dest="Resources/data/lm/$2"
  if check "$dest" "$3"; then
    echo "已就緒：${dest}"
    return
  fi
  curl -fL --retry 3 -o "${dest}.part" "$BASE/$1/$2"
  if ! check "${dest}.part" "$3"; then
    rm -f "${dest}.part"
    echo "$2 的 SHA-256 不符，已刪除" >&2
    exit 1
  fi
  mv "${dest}.part" "$dest"
  echo "下載完成：${dest}（$(du -h "$dest" | cut -f1)）"
}

fetch sj-lm-7-9.7m bigram.sjlm e3fb60561ea0c9a1908e8c4fc2cd8c28c36ffacd015ba45c17223a046148eb5a
fetch sj-kn-2-397k kn.sjkn 880ee87c6cbedf4097a8f73540de335a5bfe6abb48413513a83e7f75254e985a
