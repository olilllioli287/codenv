#!/bin/bash
# 看 NOTARIZE_PRERELEASE 決定這次發布的種類，印出 true（測試版）或 false（正式版）。
# 只有剛好是 true 才是測試版；沒設、空的、剛好是 false 是正式版；其他寫法一律停下，免得打錯字就當成正式版發出去。
set -euo pipefail
case "${NOTARIZE_PRERELEASE-}" in
    true) echo true ;;
    ""|false) echo false ;;
    *) echo "拒絕：NOTARIZE_PRERELEASE 只能是 true、false 或不設，現在是「${NOTARIZE_PRERELEASE}」" >&2; exit 1 ;;
esac
