#!/bin/bash
# 公版出版與本機測試包
#   ./release-public.sh --tag <說明檔.md>   出版：在本機打標籤 v<版本>（說明檔的內容就是 Release 說明），不編譯。
#                                          推上去之後由 GitHub Actions 接手簽章、公證、發布（docs/notarized-release.md）
#   ./release-public.sh                    只做本機測試用的 dmg（臨時簽章），放進 dist/；不打標籤，也不能拿來發布
# 版本讀 Info.plist。這支腳本不 push、不建 repo、不發 Release
set -euo pipefail
NOTES_FILE=""
if [ "${1:-}" = --tag ]; then
    if [ $# -ne 2 ] || [ ! -f "$2" ] || [ ! -s "$2" ]; then echo "用法：./release-public.sh --tag <說明檔.md>（只能給一個檔案，不能是空的）"; exit 1; fi
    NOTES_FILE="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
elif [ $# -gt 0 ]; then
    echo "用法：./release-public.sh --tag <說明檔.md>（出版），或不加參數（只做本機測試用的 dmg）"; exit 1
fi
cd "$(dirname "$0")"
VER=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)
TAG="v$VER"
[ -z "$(git status --porcelain)" ] || { echo "有還沒 commit 的檔案，先 commit"; exit 1; }
if [ -n "$NOTES_FILE" ]; then
    [[ "$TAG" =~ ^v[0-9]{2}\.[0-9]{2}\.[0-9]{2}$ ]] || { echo "版本格式要是 00.00.00：$VER"; exit 1; }
    if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then echo "$TAG 已經有了；同一個版本不能重打，要改內容請升版號"; exit 1; fi
    # 標籤推上去就不能改也不能刪：GitHub 那邊會擋下的情況，先在這裡擋
    python3 -I scripts/notarize/check_version.py Info.plist "$TAG" || { echo "兩個版本欄位要一致，沒有打標籤"; exit 1; }
    [ "$(git symbolic-ref -q --short HEAD)" = main ] || { echo "現在不在 main，沒有打標籤"; exit 1; }
    REMOTE="$(git ls-remote origin refs/heads/main "refs/tags/$TAG")" || REMOTE=""
    MAIN="$(awk '$2 == "refs/heads/main" {print $1}' <<<"$REMOTE")"
    [ -n "$MAIN" ] || { echo "查不到 GitHub 上的 main，沒有打標籤"; exit 1; }
    [[ "$REMOTE" != *"refs/tags/$TAG"* ]] || { echo "GitHub 上已經有 $TAG 了，沒有打標籤。同一個版本不能重打，要改內容請升版號"; exit 1; }
    [ "$MAIN" = "$(git rev-parse HEAD)" ] || { echo "這裡跟 GitHub 上的 main 不同，沒有打標籤。先推 main、等 CI 過了再來"; exit 1; }
    git tag -a "$TAG" --cleanup=whitespace -F "$NOTES_FILE"
    echo "已在本機打好 ${TAG}（$(git rev-parse --short HEAD)）。確認後自己推，推了就會送出簽章請求："
    echo
    echo "  git push origin \"refs/tags/$TAG\""
    exit 0
fi

WORK=$(mktemp -d /tmp/codenv-public.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/dmg" "$WORK/src" dist
# 在中性的暫存資料夾裡編譯已 commit 的內容：這個資料夾的路徑（含你的使用者名稱）就不會被編進執行檔（#filePath 會把原始碼的完整路徑寫進去）
git archive -o "$WORK/src.tar" HEAD; tar -xf "$WORK/src.tar" -C "$WORK/src"
CODENV_SIGN_IDENTITY=- APP="$WORK/dmg/codenv.app" "$WORK/src/build.sh" --no-open --no-register

# 檢查：命令列工具一定要在 App 裡（總指揮派工、看板、記憶檢查、壓縮防失憶都靠它們）
for t in codenv-todo codenv-browser memory-check compact-guard.py; do
    [ -x "$WORK/dmg/codenv.app/Contents/Resources/bin/$t" ] || { echo "App 裡缺少 $t，沒有做 dmg"; exit 2; }
done
echo "檢查：App 裡有 codenv-todo、codenv-browser、memory-check、compact-guard.py"

# 檢查：做好的 App 裡面不能有你的家目錄路徑或使用者名稱
LEAK=0
for NEEDLE in "$HOME" "$(id -un)"; do
    [ -n "$NEEDLE" ] || continue
    while IFS= read -r -d '' F; do
        HIT=$(strings -a "$F" 2>/dev/null | grep -F -m3 -- "$NEEDLE" || true)
        if [ -n "$HIT" ]; then echo "發現 \"$NEEDLE\"：${F#$WORK/dmg/}"; echo "$HIT" | sed 's/^/    /'; LEAK=1; fi
    done < <(find "$WORK/dmg/codenv.app" -type f -print0)
done
[ "$LEAK" = 0 ] || { echo "App 裡有你的個人路徑或名稱，沒有做 dmg"; exit 2; }
echo "檢查：App 裡沒有家目錄路徑或使用者名稱"
ln -s /Applications "$WORK/dmg/Applications"
DMG="dist/codenv-$VER.dmg"
rm -f "$DMG"
hdiutil create -quiet -volname "codenv $VER" -srcfolder "$WORK/dmg" -ov -format UDZO "$DMG"
echo "做好：${DMG}（$(du -h "$DMG" | cut -f1)）"
echo "這是臨時簽章的測試包，只給自己這台電腦試用。要出版請用 ./release-public.sh --tag <說明檔.md>"
