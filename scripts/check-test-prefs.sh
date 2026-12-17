#!/bin/bash
# 跑完整套單元測試，確認 ~/Library/Preferences 沒有新增 codenv-test-* 設定檔。
# 用法（先 swift build --build-tests）：scripts/check-test-prefs.sh
set -u
cd "$(dirname "$0")/.." || exit 2
bundle=.build/out/Products/Debug/WorkbenchTests.xctest
[ -d "$bundle" ] || { echo "找不到 ${bundle}，請先 swift build --build-tests" >&2; exit 2; }
list() { ls "$HOME/Library/Preferences" | grep '^codenv-test-' | sort; }
tmp="$(mktemp -d)" || exit 2
list > "$tmp/before"
(trap '' PIPE; xcrun xctest "$bundle") > "$tmp/test.log" 2>&1
rc=$?
sleep 15   # cfprefsd 是非同步寫檔，等它寫完再比
list > "$tmp/after"
new="$(comm -13 "$tmp/before" "$tmp/after")"
grep "Executed [0-9]* tests" "$tmp/test.log" | tail -1
if [ -n "$new" ]; then
    echo "FAIL：新增 $(printf '%s\n' "$new" | wc -l | tr -d ' ') 個設定檔（紀錄在 ${tmp}/test.log）"
    printf '%s\n' "$new" | head -20
    exit 1
fi
echo "PASS：沒有新增 codenv-test-* 設定檔"
exit "$rc"
