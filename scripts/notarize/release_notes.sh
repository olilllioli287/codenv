#!/bin/bash
# 發布說明＝標籤的說明文字（原樣，不含簽名）＋固定的安裝段落。用法：release_notes.sh <git 資料夾> <標籤>
set -euo pipefail
VER="${2#v}"
if [ "$(git -C "$1" cat-file -t "refs/tags/$2")" = tag ]; then
    # 不用 contents:subject：它會把第一段的每一行併成一行
    git -C "$1" for-each-ref --format='%(contents)' "refs/tags/$2" | sed '/^-----BEGIN [A-Z ]*SIGNATURE-----$/,$d'
else
    echo "codenv $VER"
fi
cat <<EOM

## 安裝
1. 下載 \`codenv-$VER.dmg\`，打開後把 codenv 拖進「應用程式」。
2. 打開 codenv。這一版由協助發布的 Nanako0129 以 Apple Developer ID 簽章，並已通過 Apple 公證。codenv 由 olilllioli287 開發與維護，使用問題請回報到這個 repo。
3. 需要先裝好 [Claude Code](https://claude.com/claude-code)（終端機打 \`claude\` 能用）。
EOM
