#!/bin/bash
# 用編號下載一個 GitHub Actions artifact，裡面必須剛好只有一個指定名字的檔案。
# 用法：fetch_artifact.sh <owner/repo> <artifact 編號> <檔名> <存到哪裡> [預期 SHA-256]；需要 GH_TOKEN（actions: read）
set -euo pipefail
REPO="$1"; ID="$2"; NAME="$3"; OUT="$4"; WANT="${5-}"
[[ "$ID" =~ ^[0-9]{1,20}$ ]] || { echo "拒絕：artifact 編號格式不對" >&2; exit 1; }
[[ "$NAME" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "拒絕：檔名格式不對" >&2; exit 1; }
if [ -n "$WANT" ] && ! [[ "$WANT" =~ ^[0-9a-f]{64}$ ]]; then echo "拒絕：SHA-256 格式不對" >&2; exit 1; fi
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
gh api "repos/$REPO/actions/artifacts/$ID/zip" > "$TMP/a.zip"
LIST="$(unzip -Z1 "$TMP/a.zip")"
[ "$LIST" = "$NAME" ] || { echo "拒絕：artifact 的內容不是單一的 $NAME" >&2; exit 1; }
unzip -p "$TMP/a.zip" "$NAME" > "$TMP/file"
GOT="$(shasum -a 256 "$TMP/file" | cut -d' ' -f1)"
if [ -n "$WANT" ] && [ "$GOT" != "$WANT" ]; then echo "拒絕：SHA-256 不符（拿到 ${GOT}，預期 ${WANT}）" >&2; exit 1; fi
mv "$TMP/file" "$OUT"
echo "$GOT"
