#!/bin/bash
# 下載整句選字用的詞語接續模型（善解輸入法 BopoMola 的「通語」SJ-LM-7-9.7M，CC BY-SA 4.0）
# 到 Resources/data/lm/bigram.sjlm，比對 SHA-256 後才留下。檔案約 88 MB，不進 git。
# 打包（scripts/package-app.sh）時有這個檔就放進 App；沒有就退回只看詞頻的組字。
set -euo pipefail
cd "$(dirname "$0")/.."

URL="https://github.com/Nanako0129/BopoMola/releases/download/sj-lm-7-9.7m/bigram.sjlm"
SHA256="e3fb60561ea0c9a1908e8c4fc2cd8c28c36ffacd015ba45c17223a046148eb5a"
DEST="Resources/data/lm/bigram.sjlm"

mkdir -p "$(dirname "${DEST}")"
check() { [ -f "$1" ] && [ "$(shasum -a 256 "$1" | cut -d' ' -f1)" = "$SHA256" ]; }
if check "${DEST}"; then
  echo "語言模型已就緒：${DEST}"
  exit 0
fi
TMP="${DEST}.part"
curl -fL --retry 3 -o "${TMP}" "$URL"
if ! check "${TMP}"; then
  rm -f "${TMP}"
  echo "語言模型的 SHA-256 不符，已刪除" >&2
  exit 1
fi
mv "${TMP}" "${DEST}"
echo "語言模型下載完成：${DEST}（$(du -h "${DEST}" | cut -f1)）"
