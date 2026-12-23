#!/bin/bash
# 建立 Release 並放上 DMG。先建草稿、檔案傳完才公開，使用者不會看到沒有檔案的版本。
# 同一版已經有檔案（公開或草稿）：相同就沿用，不同就拒絕，不覆蓋。
# 用法：publish_release.sh <標籤> <DMG> <SHA-256> <說明檔>；需要 GH_TOKEN（contents: write）、GH_REPO
# NOTARIZE_PRERELEASE=true 時發布成測試版（不會變成「最新版」）；規則見 release_channel.sh
set -euo pipefail
TAG="$1"; DMG="$2"; WANT="$3"; NOTES="$4"
[[ "$TAG" =~ ^v[0-9]{2}\.[0-9]{2}\.[0-9]{2}$ ]] || { echo "拒絕：標籤格式不對" >&2; exit 1; }
[[ "$WANT" =~ ^[0-9a-f]{64}$ ]] || { echo "拒絕：SHA-256 格式不對" >&2; exit 1; }
VER="${TAG#v}"; NAME="codenv-$VER.dmg"
PRE="$("$(dirname "$0")/release_channel.sh")"
[ "$(basename "$DMG")" = "$NAME" ] || { echo "拒絕：檔名不是 $NAME" >&2; exit 1; }
[ "$(shasum -a 256 "$DMG" | cut -d' ' -f1)" = "$WANT" ] || { echo "拒絕：DMG 的 SHA-256 不符" >&2; exit 1; }

# 跟 Release 上已有的同名檔案比：0＝相同、1＝沒有這個檔案，不同就直接拒絕
same_asset() {
    local N TMP
    N="$(gh release view "$TAG" --json assets | jq --arg n "$NAME" '[.assets[] | select(.name == $n)] | length')" || exit 1
    [ "$N" != 0 ] || return 1
    TMP="$(mktemp -d)"
    gh release download "$TAG" --pattern "$NAME" --dir "$TMP" || exit 1
    if [ "$(shasum -a 256 "$TMP/$NAME" | cut -d' ' -f1)" != "$WANT" ]; then
        rm -rf "$TMP"
        echo "拒絕：$TAG 已經有不同的 ${NAME}，不覆蓋。確定不要舊的，請先自己刪掉那個草稿或檔案" >&2; exit 1
    fi
    rm -rf "$TMP"
}

# 用清單查（查得到草稿）；查詢失敗會停下來，不會被當成「還沒發布過」
ALL="$(gh release list --limit 1000 --json tagName,isDraft,isLatest,isPrerelease)"
case "$(jq -r --arg t "$TAG" '.[] | select(.tagName == $t) | .isDraft' <<<"$ALL")" in
    false)
        WAS="$(jq -r --arg t "$TAG" '.[] | select(.tagName == $t) | .isPrerelease' <<<"$ALL")"
        [ "$WAS" = "$PRE" ] || { echo "拒絕：$TAG 已經發布，但測試版設定不同（已發布的是 ${WAS}，這次是 ${PRE}）。要改請自己到 Release 頁改" >&2; exit 1; }
        same_asset || { echo "拒絕：$TAG 已經發布，但沒有 $NAME" >&2; exit 1; }
        echo "$TAG 已經發布過同一個檔案，不用再做"; exit 0 ;;
    true)
        # 公開草稿會連裡面的所有檔案一起公開，所以不能有沒驗過的
        EXTRA="$(gh release view "$TAG" --json assets | jq -r --arg n "$NAME" '[.assets[].name | select(. != $n)] | join("、")')" || exit 1
        [ -z "$EXTRA" ] || { echo "拒絕：$TAG 的草稿裡有別的檔案（${EXTRA}），沒有公開。請先自己刪掉那些檔案或整個草稿" >&2; exit 1; }
        echo "接續之前的草稿"
        same_asset || gh release upload "$TAG" "$DMG" ;;
    "")
        gh release create "$TAG" --verify-tag --draft --prerelease="$PRE" --title "codenv $VER" --notes-file "$NOTES"
        gh release upload "$TAG" "$DMG" ;;
    *) echo "拒絕：$TAG 有不只一個 Release" >&2; exit 1 ;;
esac

# 版本是固定兩位數，字串比較就等於版本比較；測試版、比目前最新版舊的都不標成最新
LATEST="$(jq -r '.[] | select(.isLatest) | .tagName' <<<"$ALL")"
if [[ "$PRE" = false && ( -z "$LATEST" || "$TAG" > "$LATEST" ) ]]; then FLAG=--latest; else FLAG=--latest=false; fi
# 標題與說明在公開的同時寫入：接續草稿時，草稿原本寫什麼都不沿用
gh release edit "$TAG" --title "codenv $VER" --notes-file "$NOTES" --draft=false --prerelease="$PRE" "$FLAG"
if [ "$PRE" = true ]; then echo "已發布測試版 $TAG"; else echo "已發布 $TAG"; fi
