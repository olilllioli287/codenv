#!/bin/bash
# 用真正的 XCTest、聊天室和假 CLI 測試，不啟動正式 App。
set -euo pipefail
umask 077
cd "$(dirname "$0")/../.."
T=$(mktemp -d /private/tmp/claude-quota.XXXXXXXX)
echo "$T"
mkdir -p "$T/state" "$T/default/hooks" "$T/accounts"
printf '{}\n' > "$T/default/settings.json"
cp Tests/ClaudeMultiAccount/fake-claude "$T/cli"
printf '#!/bin/sh\nexit 99\n' > "$T/agy"
chmod 700 "$T/cli" "$T/agy"
export CODENV_COMPACT_DIR="$T/state/compact" CODENV_CLAUDE_HOME="$T/default" CODENV_STATE_DIR="$T/state"
swift build --build-tests
env -i HOME="$HOME" PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin" TMPDIR="$TMPDIR" \
    CODENV_COMPACT_DIR="$CODENV_COMPACT_DIR" CODENV_CLAUDE_HOME="$CODENV_CLAUDE_HOME" CODENV_STATE_DIR="$CODENV_STATE_DIR" \
    xcrun xctest -XCTest WorkbenchTests.QuotaWakeTests --state-dir "$T/state" \
    --claude-accounts-dir "$T/accounts" --claude-home "$T/default" --chat-claude "$T/cli" --agy-bin "$T/agy" \
    "$PWD/.build/debug/WorkbenchTests.xctest"
