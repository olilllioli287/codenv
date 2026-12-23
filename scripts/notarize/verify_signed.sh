#!/bin/bash
# 驗收已簽章、已公證的 DMG。只讀，不執行裡面的 App。簽章 repo 與主 repo 各放一份相同內容，各驗一次。
# 用法：verify_signed.sh <DMG> <版本> <Bundle ID> <Team ID> <架構> <允許的 entitlement，逗號分隔>
set -euo pipefail
DMG="$1"; VERSION="$2"; BUNDLE="$3"; TEAM="$4"; ARCHS="$5"; ENTS="${6-}"
APP_NAME="${APP_NAME:-codenv.app}"
fail() { echo "驗收失敗：$*" >&2; exit 1; }
[[ "$TEAM" =~ ^[A-Z0-9]{10}$ ]] || fail "Team ID 要是 10 碼"
[[ "$BUNDLE" =~ ^[A-Za-z0-9.-]+$ ]] || fail "Bundle ID 格式不對"
# 這兩個 OID 代表「Apple 簽發的 Developer ID Application」
REQ="anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$TEAM\""

assess() {  # Gatekeeper 若被關掉，spctl 會直接放行，所以一定要看到公證來源
    local OUT; OUT="$(spctl --assess -vv "$@" 2>&1)" || fail "spctl 不接受：$OUT"
    grep -qx 'source=Notarized Developer ID' <<<"$OUT" || fail "spctl 沒有回報公證來源：$OUT"
}

codesign --verify --strict -R="$REQ" "$DMG" || fail "DMG 簽章不是這個 Team 的 Developer ID"
codesign --verify --strict -R="notarized" "$DMG" || fail "DMG 沒有公證"
xcrun stapler validate -q "$DMG" || fail "DMG 沒有裝訂票據"
assess --type open --context context:primary-signature "$DMG"

MNT="$(mktemp -d)"
detach() {
    hdiutil detach -quiet "$MNT" >/dev/null 2>&1 || hdiutil detach -quiet -force "$MNT" >/dev/null 2>&1 || true
    rmdir "$MNT" 2>/dev/null || true
}
trap detach EXIT
hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$MNT" "$DMG" </dev/null
APP="$MNT/$APP_NAME"
EXTRA="$(find "$MNT" -mindepth 1 -maxdepth 1 ! -name "$APP_NAME" ! -name Applications ! -name .Trashes ! -name .fseventsd)"
[ -z "$EXTRA" ] || fail "DMG 裡有多的東西：$EXTRA"
if [ ! -d "$APP" ] || [ -L "$APP" ]; then fail "DMG 裡沒有 $APP_NAME"; fi
[ "$(readlink "$MNT/Applications")" = /Applications ] || fail "Applications 捷徑不對"

codesign --verify --strict --deep --all-architectures -R="$REQ and identifier \"$BUNDLE\"" "$APP" || fail "App 簽章不對"
codesign --verify --strict -R="notarized" "$APP" || fail "App 沒有公證"
xcrun stapler validate -q "$APP" || fail "App 沒有裝訂票據"
assess --type execute "$APP"

entitlements() {  # 每個架構都看，只准有允許清單裡的
    local A LIST
    LIST="$(lipo -archs "$1")" && [ -n "$LIST" ] || return 1
    for A in $LIST; do
        codesign -d -a "$A" --entitlements - --xml "$1" 2>/dev/null | python3 -I -c '
import plistlib, sys
raw = sys.stdin.buffer.read()
got = plistlib.loads(raw) if raw.strip() else {}
allowed = {x for x in sys.argv[1].split(",") if x}
bad = sorted(k for k, v in got.items() if k not in allowed or v is not True)
sys.exit("多出來的 entitlement：%s" % bad if bad else 0)' "$ENTS" || return 1
    done
}

# -R 只驗最外層，裡面每個 Mach-O（包括主程式）都要各自屬於同一個 Team、每個架構都有效、沒有多的權限
while IFS= read -r -d '' F; do
    case "$(head -c 4 "$F" | xxd -p)" in
        cffaedfe|cefaedfe|feedfacf|feedface|cafebabe|bebafeca|cafebabf|bfbafeca)
            codesign --verify --strict --all-architectures -R="$REQ" "$F" || fail "內含的執行檔簽章不對：${F#"$MNT/"}"
            entitlements "$F" || fail "內含的執行檔 entitlement 不對：${F#"$MNT/"}" ;;
    esac
done < <(find "$APP" -type f -print0)

INFO="$(codesign -d --verbose=4 "$APP" 2>&1)"
grep -qE '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime' <<<"$INFO" || fail "沒有開 hardened runtime"
grep -q '^Timestamp=' <<<"$INFO" || fail "沒有安全時間戳記"
PL="$APP/Contents/Info.plist"
[ "$(plutil -extract CFBundleIdentifier raw -o - "$PL")" = "$BUNDLE" ] || fail "Bundle ID 不對"
for K in CFBundleShortVersionString CFBundleVersion; do
    [ "$(plutil -extract "$K" raw -o - "$PL")" = "$VERSION" ] || fail "$K 不是 $VERSION"
done
EXE="$APP/Contents/MacOS/$(plutil -extract CFBundleExecutable raw -o - "$PL")"
GOT="$(lipo -archs "$EXE")"
[ "$GOT" = "$ARCHS" ] || fail "架構是 ${GOT}，不是 $ARCHS"
entitlements "$EXE" || fail "主程式的 entitlement 不對"
echo "驗收通過：$BUNDLE ${VERSION}（Team ${TEAM}，${ARCHS}）"
