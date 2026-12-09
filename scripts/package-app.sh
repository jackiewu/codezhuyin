#!/bin/bash
# 打包 CodeZhuyin.app：swift build → 組 .app bundle → 簽章
# 環境變數：CONFIG=debug|release（預設 release）、CODESIGN_IDENTITY（預設 ad-hoc "-"）
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${CONFIG:-release}"
IDENTITY="${CODESIGN_IDENTITY:--}"

swift build -c "$CONFIG" --product CodeZhuyin
BIN="$(swift build -c "$CONFIG" --show-bin-path)/CodeZhuyin"

APP="build/CodeZhuyin.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$BIN" "$APP/Contents/MacOS/CodeZhuyin"
cp Resources/Info.plist "$APP/Contents/Info.plist"
plutil -lint -s "$APP/Contents/Info.plist"
cp Resources/MenuIcon.tiff "$APP/Contents/Resources/" 2>/dev/null || echo "（尚無圖示，略過）"
cp -R Resources/zh-Hant.lproj "$APP/Contents/Resources/"

# 詞庫（M1 起由 scripts/build-data.sh 產生）
if [ -f Resources/data/data.txt ]; then
  mkdir -p "$APP/Contents/Resources/data"
  cp Resources/data/data.txt Resources/data/LICENSE-* "$APP/Contents/Resources/data/" 2>/dev/null || true
fi
# 整句選字的語言模型（scripts/fetch-lm.sh 下載，約 88 MB）：沒有就退回只看詞頻
if [ -f Resources/data/lm/bigram.sjlm ]; then
  mkdir -p "$APP/Contents/Resources/data/lm"
  cp Resources/data/lm/bigram.sjlm Resources/data/lm/LICENSE-* "$APP/Contents/Resources/data/lm/"
  # 承接側檔（約 1.6 MB）：綁定這份通語，有就一起放
  if [ -f Resources/data/lm/kn.sjkn ]; then
    cp Resources/data/lm/kn.sjkn "$APP/Contents/Resources/data/lm/"
  fi
else
  echo "（沒有 Resources/data/lm/bigram.sjlm，App 不含語言模型；先跑 scripts/fetch-lm.sh）"
fi

codesign --force --options runtime --entitlements Resources/CodeZhuyin.entitlements --sign "$IDENTITY" "$APP"
echo "完成：$APP"
