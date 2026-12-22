#!/bin/bash
# 確認「版本標籤 → commit」這個請求是真的：
#   1. 格式對  2. 標籤現在就指著這個 commit  3. commit 在主 repo 的 main 歷史裡
# 第 3 點是為了擋 fork：GitHub 用 SHA 也抓得到只存在 fork 裡的 commit。
# 用法：check_request.sh <標籤> <40 碼 commit> <放 git 資料的新資料夾>
set -euo pipefail
TAG="${1-}"; SHA="${2-}"; DIR="${3-}"
: "${SOURCE_URL:?要設 SOURCE_URL}"
[[ "$TAG" =~ ^v[0-9]{2}\.[0-9]{2}\.[0-9]{2}$ ]] || { echo "拒絕：標籤格式不對" >&2; exit 1; }
[[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || { echo "拒絕：commit 不是 40 碼" >&2; exit 1; }
if [ -z "$DIR" ] || [ -e "$DIR" ]; then echo "拒絕：資料夾要是新的" >&2; exit 1; fi
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0
git init -q --bare "$DIR"
git -C "$DIR" fetch -q --no-tags "$SOURCE_URL" "+refs/heads/main:refs/heads/main" "+refs/tags/$TAG:refs/tags/$TAG"
GOT="$(git -C "$DIR" rev-parse --verify "refs/tags/$TAG^{commit}")"
[ "$GOT" = "$SHA" ] || { echo "拒絕：標籤 $TAG 現在指著 ${GOT}，不是請求的 $SHA" >&2; exit 1; }
git -C "$DIR" merge-base --is-ancestor "$SHA" refs/heads/main || { echo "拒絕：$SHA 不在 main 的歷史裡" >&2; exit 1; }
echo "請求正確：$TAG = $SHA"
