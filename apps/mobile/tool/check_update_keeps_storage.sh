#!/usr/bin/env bash
# Update test on a TEST device or emulator: build a storage probe from OLD_REF
# and from NEW_REF (default: the working tree), install OLD, store a value,
# install NEW over it with `adb install -r`, and read the value back.
# It UNINSTALLS vn.inviv.pyggsync on that device first, so it refuses to run
# unless PYGG_TEST_DEVICE_OK=1 is set. Never point it at someone's phone.
#   PYGG_TEST_DEVICE_OK=1 tool/check_update_keeps_storage.sh SERIAL OLD_REF [NEW_REF]
# Env: FLUTTER (flutter executable; default: PATH, then C:\tools\flutter\bin), ADB.
# Any failed step exits non-zero; only a matching read-back prints PASS.
set -euo pipefail
[ "${PYGG_TEST_DEVICE_OK:-}" = 1 ] || { echo "Refusing: this uninstalls the app on the device. Set PYGG_TEST_DEVICE_OK=1 for a test device."; exit 2; }
serial=${1:?serial}; old=${2:?old git ref}; new=${3:-}
here=$(cd "$(dirname "$0")/.." && pwd); repo=$(git -C "$here" rev-parse --show-toplevel)
adb=${ADB:-adb}; work=$(mktemp -d); trap 'git -C "$repo" worktree remove --force "$work/old" >/dev/null 2>&1 || true; [ -n "$new" ] && git -C "$repo" worktree remove --force "$work/new" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
die(){ echo "FAIL: $*" >&2; exit 1; }
trap 'echo "FAIL: line $LINENO: $BASH_COMMAND exited $?" >&2' ERR
# Flutter: $FLUTTER, else on PATH, else the usual Windows install.
flutter=${FLUTTER:-$(command -v flutter || true)}
[ -n "$flutter" ] || for f in /c/tools/flutter/bin/flutter "C:/tools/flutter/bin/flutter"; do [ -x "$f" ] && { flutter=$f; break; }; done
[ -n "$flutter" ] && "$flutter" --version >/dev/null 2>&1 || die "flutter not found: set FLUTTER=/path/to/flutter/bin/flutter"
"$adb" -s "$serial" get-state >/dev/null 2>&1 || die "device $serial is not connected"
build(){ # $1=app dir, $2=out apk
  cp "$here/tool/storage_probe.dart" "$1/lib/__storage_probe.dart"
  (cd "$1" && "$flutter" pub get >/dev/null) || die "flutter pub get failed in $1"
  (cd "$1" && "$flutter" build apk --release -t lib/__storage_probe.dart >/dev/null) || die "release build failed in $1"
  [ -f "$1/build/app/outputs/flutter-apk/app-release.apk" ] || die "no APK built in $1"
  cp "$1/build/app/outputs/flutter-apk/app-release.apk" "$2"; rm "$1/lib/__storage_probe.dart"
}
git -C "$repo" worktree add --detach "$work/old" "$old" >/dev/null
build "$work/old/apps/mobile" "$work/old.apk"
if [ -n "$new" ]; then git -C "$repo" worktree add --detach "$work/new" "$new" >/dev/null; build "$work/new/apps/mobile" "$work/new.apk"; else build "$here" "$work/new.apk"; fi
run(){ "$adb" -s "$serial" logcat -c; "$adb" -s "$serial" shell am force-stop vn.inviv.pyggsync; "$adb" -s "$serial" shell monkey -p vn.inviv.pyggsync -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1; sleep 8; "$adb" -s "$serial" logcat -d | grep -o 'PYGG_UPDATE_PROBE .*' | tail -1; }
"$adb" -s "$serial" uninstall vn.inviv.pyggsync >/dev/null 2>&1 || true
"$adb" -s "$serial" install "$work/old.apk" >/dev/null || die "installing the old build failed"
first=$(run); echo "old: $first"
"$adb" -s "$serial" install -r "$work/new.apk" >/dev/null || die "updating to the new build failed"
second=$(run); echo "new: $second"
wrote=${first#PYGG_UPDATE_PROBE wrote }; read=${second#PYGG_UPDATE_PROBE read }
if [[ "$first" == "PYGG_UPDATE_PROBE wrote "* && "$second" == "PYGG_UPDATE_PROBE read "* && "$wrote" == "$read" ]]; then echo "PASS: the update kept secure storage"; else echo "FAIL: the update lost secure storage"; exit 1; fi
