#!/bin/bash
# 確認回呼說的那次簽章真的發生過：是簽章 repo 的 notarize.yml、從 main 跑、版本與 commit 相同、sign 成功，
# 而且 artifact 出自同一次 run。用法：check_run.sh <簽章 repo> <run 編號> <artifact 編號> <標籤> <commit>；需要 GH_TOKEN
set -euo pipefail
REPO="$1"; RUN="$2"; ART="$3"; TAG="$4"; SHA="$5"
[[ "$RUN" =~ ^[0-9]{1,20}$ && "$ART" =~ ^[0-9]{1,20}$ ]] || { echo "拒絕：編號格式不對" >&2; exit 1; }
RUN_JSON="$(gh api "repos/$REPO/actions/runs/$RUN")"
jq -e --arg t "notarize $TAG $SHA" --arg r "$REPO" '
    .path == ".github/workflows/notarize.yml" and .event == "workflow_dispatch" and .head_branch == "main"
    and .display_title == $t and .repository.full_name == $r and .head_repository.full_name == $r' <<<"$RUN_JSON" >/dev/null \
    || { echo "拒絕：run $RUN 不是 $TAG 的簽章流程" >&2; exit 1; }
# 只看最新一次：整個重跑而 sign 沒成功，就不能拿之前那次的結果來用。只重跑失敗的 callback 時，沒重跑的 sign 也會列在最新一次裡
gh api "repos/$REPO/actions/runs/$RUN/jobs?filter=latest&per_page=100" |
    jq -e '[.jobs[] | select(.name == "sign")] | length == 1 and .[0].conclusion == "success"' >/dev/null \
    || { echo "拒絕：run $RUN 的 sign 沒有成功" >&2; exit 1; }
gh api "repos/$REPO/actions/artifacts/$ART" |
    jq -e --argjson run "$RUN" '.name == "signed-dmg" and .workflow_run.id == $run' >/dev/null \
    || { echo "拒絕：artifact $ART 不是這次簽章的產物" >&2; exit 1; }
echo "簽章紀錄正確：$REPO run $RUN"
