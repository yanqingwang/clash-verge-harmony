#!/usr/bin/env bash
# Build → sign → install to the connected phone.
#
# Signing needs a debug profile whose bundle-name is io.github.clashverge.ai and
# whose device-ids include this phone. Regenerate it in DevEco Studio
# (Project Structure → Signing Configs → Automatically generate signature);
# that writes sign/app-signing.{cer,p12,p7b} and updates build-profile.json5.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export JAVA_HOME="${JAVA_HOME:-/Applications/DevEco-Studio.app/Contents/jbr/Contents/Home}"
export DEVECO_SDK_HOME="${DEVECO_SDK_HOME:-/Applications/DevEco-Studio.app/Contents/sdk}"
export PATH="/Applications/DevEco-Studio.app/Contents/tools/hvigor/bin:/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/toolchains:$PATH"

SIGN="$ROOT/sign/app-signing.p7b"
if [ ! -f "$SIGN" ]; then
  echo "缺少签名 profile: $SIGN" >&2
  echo "请在 DevEco Studio 里为 io.github.clashverge.ai 自动生成签名后再运行。" >&2
  exit 1
fi

cd "$ROOT/app"
hvigorw --mode module -p product=default -p module=entry@default assembleHap

HAP="$ROOT/app/entry/build/default/outputs/default/entry-default-signed.hap"
[ -f "$HAP" ] || { echo "签名 HAP 未生成" >&2; exit 1; }

DEV="${1:-}"
if [ -z "$DEV" ]; then
  DEV="$(hdc list targets | grep -v '127.0.0.1' | head -1 | tr -d '\r')"
fi
echo "安装到设备: $DEV"
hdc -t "$DEV" install -r "$HAP"
hdc -t "$DEV" shell aa start -a EntryAbility -b io.github.clashverge.ai
echo "完成。查看日志: hdc -t $DEV shell hilog -x | grep -E 'VergeBridge|SubFetcher'"
