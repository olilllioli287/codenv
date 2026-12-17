#!/bin/bash
set -eu
umask 077
cd "$(dirname "$0")/../.."
T=$(mktemp -d /private/tmp/claude-isolation.XXXXXXXX)
echo "$T"
mkdir -p "$T/state" "$T/default/hooks" "$T/project/.claude" "$T/accounts"
cp Tests/ClaudeMultiAccount/fake-claude "$T/fake-claude"
printf '#!/bin/sh\nexit 99\n' > "$T/fake-agy"
printf '#!/bin/sh\nexit 0\n' > "$T/default/hooks/check"
chmod 700 "$T/fake-claude" "$T/fake-agy" "$T/default/hooks/check"
printf '{"permissions":{"deny":["Bash(false)"]},"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"%s/default/hooks/check"}]}]}}' "$T" > "$T/default/settings.json"
touch "$T/default/ready"
export CODENV_COMPACT_DIR="$T/state/compact" CODENV_CLAUDE_HOME="$T/default" CODENV_STATE_DIR="$T/state"
{ echo 'import Foundation'; echo 'enum Handoff {'; sed -n '/^    struct GroupRun /,$p' Sources/Workbench/Handoff.swift; } > "$T/Grouped.swift"
{ echo 'import Foundation'; echo 'extension UsageMonitor {'; sed -n '/^    static func friendlyDate(/,/^    }/p' Sources/Workbench/Usage.swift; echo '}'; } > "$T/Date.swift"
sources=("$T/Grouped.swift" "$T/Date.swift" Sources/Workbench/{ClaudeAccountUsage,BoundedProcess,ClaudeAccount,ClaudeAccountManager,ClaudeEnvironment,ClaudeSessionLocation}.swift Tests/ClaudeMultiAccount/Doubles.swift)
swiftc "${sources[@]}" -module-cache-path "$T/modules" Tests/ClaudeMultiAccount/main.swift -o "$T/check"
args=(--state-dir "$T/state" --claude-home "$T/default" --agy-bin "$T/fake-agy" --chat-claude "$T/fake-claude")
# 在獨立測試程式或指定的 Workbench 執行檔上驗證唯讀模式。
dry=("${WORKBENCH_DRY_RUN_BIN:-$T/check}" --claude-account-dry-run --state-dir "$T/uncreated" --claude-home "$T/dry" --agy-bin "$T/fake-agy")
mkdir -p "$T/dry/hooks"
printf '{}' > "$T/dry/settings.json"
snapshot() { find "$T/dry" -exec stat -f '%N %i %m %c %z' {} + | sort; }
before=$(snapshot)
report=$("${dry[@]}")
test "$(grep -c '^警告' <<< "$report")" = 2
test ! -e "$T/uncreated" && test "$before" = "$(snapshot)" || exit 1
printf '{"disableAllHooks":true,"apiKeyHelper":"hidden@example.test","env":{"ANTHROPIC_BASE_URL":"hidden"},"permissions":{"allow":false}}' > "$T/dry/settings.json"
printf '{"proxy":"hidden"}' > "$T/dry/settings.local.json"
before=$(snapshot)
if report=$("${dry[@]}" 2>&1); then exit 1; else test "$?" = 1; fi
for key in disableAllHooks apiKeyHelper env.ANTHROPIC_BASE_URL permissions.allow settings.local.json.proxy permissions.deny hooks.PreToolUse; do
    grep -Fq "$key" <<< "$report"
done
if grep -Eq 'hidden|example.test|/private/' <<< "$report"; then exit 1; fi
test ! -e "$T/uncreated" && test "$before" = "$(snapshot)" || exit 1
echo 'PASS dry-run'
mkdir "$T/usage"
cp Tests/ClaudeMultiAccount/usage-main.swift "$T/usage/main.swift"
swiftc "${sources[@]}" -module-cache-path "$T/modules" "$T/usage/main.swift" -o "$T/usage/check"
"$T/usage/check" "${args[@]}" --claude-accounts-dir "$T/accounts"
python3 Tests/ClaudeMultiAccount/default-usage.py
"$T/check" --state-dir "$T/state" --background
# 755 暫存 state（模擬既有測試用 mkdir -p 建目錄）：只帶 --state-dir --background 應通過 preflight，衍生子資料夾為 0700；越界 --claude-accounts-dir 仍拒（結束碼 2）。
T755=$(mktemp -d /private/tmp/claude-755.XXXXXXXX)
trap 'rm -rf "$T755"' EXIT
chmod 755 "$T755"
(umask 022 && mkdir -p "$T755/state")
test "$(stat -f '%Lp' "$T755/state")" = 755
(umask 022 && "$T/check" --state-dir "$T755/state" --background)
test -d "$T755/state/claude-accounts" && test "$(stat -f '%Lp' "$T755/state/claude-accounts")" = 700
test -d "$T755/state/.claude" && test "$(stat -f '%Lp' "$T755/state/.claude")" = 700
(umask 022 && "$T/check" --state-dir "$T755" --background)
test -d "$T755/claude-accounts" && test "$(stat -f '%Lp' "$T755/claude-accounts")" = 700
test -d "$T755/.claude" && test "$(stat -f '%Lp' "$T755/.claude")" = 700
if "$T/check" --state-dir "$T755" --claude-accounts-dir /private/tmp/claude-outside-accounts --reject; then exit 1; else test "$?" = 2; fi
if "$T/check" --state-dir "$T755/state" --claude-accounts-dir "$HOME/.claude-codenv" --reject; then exit 1; else test "$?" = 2; fi
if "$T/check" --state-dir "$T755/state" --claude-accounts-dir "$T/accounts" --reject; then exit 1; else test "$?" = 2; fi
ln -s "$T755/state" "$T755/state-link"
if "$T/check" --state-dir "$T755/state-link" --background --reject; then exit 1; else test "$?" = 2; fi
if "$T/check" --state-dir "$T755/state/../state" --background --reject; then exit 1; else test "$?" = 2; fi
(umask 022 && mkdir -p "$T755/bad-derived/claude-accounts")
if "$T/check" --state-dir "$T755/bad-derived" --background --reject; then exit 1; else test "$?" = 2; fi
"$T/check" "${args[@]}" --check-parent
if "$T/check" "${args[@]}" --claude-accounts-dir --reject; then exit 1; else test "$?" = 2; fi
if "$T/check" "${args[@]}" --claude-accounts-dir "$T/default" --reject; then exit 1; else test "$?" = 2; fi
"$T/check" "${args[@]}" --claude-accounts-dir "$T/accounts"
if grep -ERiq 'example\.test|authMethod|loggedIn|oauth|token|email' "$T/state"; then exit 1; fi
echo PASS

# 去掉只依賴 App Store 的角色查詢，排程控制器及持久化完整保留。
mkdir "$T/quota"
cp Tests/ClaudeMultiAccount/quota-main.swift "$T/quota/main.swift"
git show main:Sources/Workbench/QuotaWakeStore.swift > "$T/quota/base.swift"
for version in base current; do
    src="$T/quota/base.swift"
    flags=(-D MAIN_BASELINE)
    if [[ $version == current ]]; then
        src=Sources/Workbench/QuotaWakeStore.swift
        flags=(-D ACCOUNT_TEST)
        grep -Fq 'quotaWakes.accountID = { [weak store] in store?.conversation($0)?.claudeAccountID }' Sources/Workbench/MainWindow.swift
    fi
    sed '/^extension Store {/,$d' "$src" > "$T/quota/QuotaWakeStore.swift"
    swiftc -module-cache-path "$T/modules" "${flags[@]}" "$T/quota/"{QuotaWakeStore,main}.swift -o "$T/quota/$version"
    "$T/quota/$version" "$T/quota/$version.json" > "$T/quota/$version.out"
done
diff -u "$T/quota/base.out" "$T/quota/current.out"
echo 'PASS quota main'
