#!/usr/bin/env bash
# After `flutter build apk --release`: R8 must keep what is reached by reflection.
# - flutter_secure_storage saves its cipher algorithms by enum name and reads
#   them back with valueOf(); renamed constants make a release build lose the
#   saved connection and keys.
# - Firebase / ML Kit call ComponentRegistrar no-arg constructors; without them
#   the QR scanner fails.
set -euo pipefail
cd "$(dirname "$0")/.."
m=build/app/outputs/mapping/release/mapping.txt
[ -f "$m" ] || { echo "FAIL: $m missing (run flutter build apk --release)"; exit 1; }
fail=0
check(){ if grep -qE "$1" "$m"; then echo "ok   $2"; else echo "FAIL $2"; fail=1; fi; }
check '^com\.it_nomads\.fluttersecurestorage\.ciphers\.KeyCipherAlgorithm -> com\.it_nomads\.fluttersecurestorage\.ciphers\.KeyCipherAlgorithm:' 'secure storage KeyCipherAlgorithm kept'
check '^com\.it_nomads\.fluttersecurestorage\.ciphers\.StorageCipherAlgorithm -> com\.it_nomads\.fluttersecurestorage\.ciphers\.StorageCipherAlgorithm:' 'secure storage StorageCipherAlgorithm kept'
if grep -A40 '^com\.it_nomads\.fluttersecurestorage\.ciphers\.KeyCipherAlgorithm ->' "$m" | grep -E ' RSA_ECB_PKCS1Padding -> [a-zA-Z0-9_]+$' | grep -vq ' -> RSA_ECB_PKCS1Padding$'; then echo "FAIL enum constant renamed"; fail=1; else echo "ok   enum constant names unchanged"; fi
check '^com\.google\.mlkit\.common\.internal\.CommonComponentRegistrar -> com\.google\.mlkit\.common\.internal\.CommonComponentRegistrar:' 'ML Kit CommonComponentRegistrar kept'
if grep -A3 '^com\.google\.mlkit\.common\.internal\.CommonComponentRegistrar ->' "$m" | grep -q '<init>'; then echo "ok   ML Kit registrar constructor kept"; else echo "FAIL ML Kit registrar constructor missing"; fail=1; fi
exit $fail
