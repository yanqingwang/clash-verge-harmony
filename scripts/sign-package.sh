#!/usr/bin/env bash
# Sign an unsigned .hap/.app with the AGC materials in sign/.
#
# The keystore password is read from sign/.p12-password (one line, gitignored)
# because hvigor's build-profile only accepts DevEco-encrypted blobs.
#
# Usage: scripts/sign-package.sh <unsigned.hap|.app> <test|release> <out file>
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PKG="${1:?input package required}"
CHANNEL="${2:?channel must be test or release}"
OUT="${3:?output file required}"

DEVECO="${DEVECO_HOME:-/Applications/DevEco-Studio.app/Contents}"
JAVA="$DEVECO/jbr/Contents/Home/bin/java"
SIGN_TOOL="$DEVECO/sdk/default/openharmony/toolchains/lib/hap-sign-tool.jar"

PWD_FILE="${SIGN_P12_PASSWORD_FILE:-$ROOT/sign/.p12-password}"
[ -f "$PWD_FILE" ] || { echo "missing keystore password file: $PWD_FILE" >&2; exit 1; }
PASSWORD="$(head -n1 "$PWD_FILE" | tr -d '\r\n')"
[ -n "$PASSWORD" ] || { echo "empty keystore password in $PWD_FILE" >&2; exit 1; }

case "$CHANNEL" in
  test)
    CERT="$ROOT/sign/clash_verge_test.cer"
    PROFILE="$ROOT/sign/clash_verge_testDebug.p7b"
    ;;
  release)
    CERT="$ROOT/sign/clash_verge_prd.cer"
    PROFILE="$ROOT/sign/clash_verge_prdRelease.p7b"
    ;;
  *)
    echo "channel must be test or release, got: $CHANNEL" >&2
    exit 1
    ;;
esac

"$JAVA" -jar "$SIGN_TOOL" sign-app \
  -mode localSign \
  -keystoreFile "$ROOT/sign/clash_verge.p12" \
  -keystorePwd "$PASSWORD" \
  -keyAlias "${SIGN_KEY_ALIAS:-clash_verge}" \
  -keyPwd "$PASSWORD" \
  -signAlg SHA256withECDSA \
  -profileFile "$PROFILE" \
  -appCertFile "$CERT" \
  -inFile "$PKG" \
  -outFile "$OUT"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
"$JAVA" -jar "$SIGN_TOOL" verify-app -inFile "$OUT" \
  -outCertChain "$TMP/chain.cer" -outProfile "$TMP/profile.p7b" >/dev/null
echo "signed ($CHANNEL): $OUT"
