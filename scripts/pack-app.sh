#!/usr/bin/env bash
# Build a .app whose inner HAP is signed, then sign the outer package.
#
# hvigor's assembleApp packs the *unsigned* module hap, and hap-sign-tool's
# sign-app does not recurse into .app — so the uploaded package carries no HAP
# signing block and AppGallery rejects it with 993 (Profile文件非法).
# This script re-packs the .app around an already-signed hap and signs the outer
# layer with the same AGC materials.
#
# Usage: scripts/pack-app.sh <signed.hap> <test|release> <out.app>
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HAP="${1:?signed hap required}"
CHANNEL="${2:?channel must be test or release}"
OUT="${3:?output app required}"
REF="${REF_APP:-$ROOT/app/build/outputs/default/app-default-unsigned.app}"

[ -f "$HAP" ] || { echo "hap not found: $HAP" >&2; exit 1; }
[ -f "$REF" ] || { echo "reference app not found: $REF (build assembleApp once)" >&2; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

python3 -I - "$REF" "$HAP" "$TMP/unsigned.app" <<'PY'
import sys, zipfile
ref, hap, out = sys.argv[1:4]
z = zipfile.ZipFile(ref)
pack, pac = z.read('pack.info'), z.read('pac.json')
z.close()
with zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED) as o:
    o.writestr('pac.json', pac)
    o.writestr('pack.info', pack)
    o.write(hap, 'entry-default.hap')
PY

bash "$ROOT/scripts/sign-package.sh" "$TMP/unsigned.app" "$CHANNEL" "$OUT"

# The inner HAP must verify on its own — that is what AppGallery inspects.
DEVECO="${DEVECO_HOME:-/Applications/DevEco-Studio.app/Contents}"
JAVA="$DEVECO/jbr/Contents/Home/bin/java"
SIGN_TOOL="$DEVECO/sdk/default/openharmony/toolchains/lib/hap-sign-tool.jar"
python3 -I -c "
import sys, zipfile
zipfile.ZipFile(sys.argv[1]).extract('entry-default.hap', sys.argv[2])
" "$OUT" "$TMP"
"$JAVA" -jar "$SIGN_TOOL" verify-app -inFile "$TMP/entry-default.hap" \
  -outCertChain "$TMP/inner.cer" -outProfile "$TMP/inner.p7b" >/dev/null
echo "inner hap verified, app signed ($CHANNEL): $OUT"
