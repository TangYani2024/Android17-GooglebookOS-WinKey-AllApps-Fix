#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
OUT_ZIP="${ROOT_DIR}/googlebookos-winkey-allapps-fix-v1.0.0.zip"
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT

cp "${ROOT_DIR}/module/module.prop" "${STAGE_DIR}/"
cp "${ROOT_DIR}/module/service.sh" "${STAGE_DIR}/"
cp "${ROOT_DIR}/scripts/fix-winkey-allapps.sh" "${STAGE_DIR}/fix-winkey-allapps.sh"
mkdir -p "${STAGE_DIR}/META-INF/com/google/android"

cat << 'EOF' > "${STAGE_DIR}/META-INF/com/google/android/update-binary"
#!/sbin/sh
umask 022
ui_print() { echo "$1"; }
require_new_magisk() {
  ui_print "***********************************"
  ui_print " Please install in Magisk / KernelSU / SukiSU / APatch Manager"
  ui_print "***********************************"
  exit 1
}
OUTFD=$2
ZIPFILE=$3
mount /data 2>/dev/null
[ -f /data/adb/magisk/util_functions.sh ] || require_new_magisk
. /data/adb/magisk/util_functions.sh
[ $MAGISK_VER_CODE -lt 20400 ] && require_new_magisk
install_module
exit 0
EOF

cat << 'EOF' > "${STAGE_DIR}/META-INF/com/google/android/updater-script"
#MAGISK
EOF

chmod 0644 "${STAGE_DIR}/module.prop" "${STAGE_DIR}/META-INF/com/google/android/updater-script"
chmod 0755 "${STAGE_DIR}/service.sh" "${STAGE_DIR}/fix-winkey-allapps.sh" "${STAGE_DIR}/META-INF/com/google/android/update-binary"

rm -f "$OUT_ZIP"
if command -v zip >/dev/null 2>&1; then
  (cd "$STAGE_DIR" && zip -r9 "$OUT_ZIP" .) >/dev/null
elif command -v python3 >/dev/null 2>&1; then
  python3 - "$STAGE_DIR" "$OUT_ZIP" << 'PYEOF'
import os, stat, sys, zipfile
stage, out_zip = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(out_zip, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
    for root, dirs, files in os.walk(stage):
        dirs.sort()
        files.sort()
        for fname in files:
            full = os.path.join(root, fname)
            rel = os.path.relpath(full, stage)
            st = os.stat(full)
            zi = zipfile.ZipInfo(rel)
            zi.compress_type = zipfile.ZIP_DEFLATED
            zi.external_attr = (stat.S_IMODE(st.st_mode) | stat.S_IFREG) << 16
            with open(full, "rb") as f:
                zf.writestr(zi, f.read())
PYEOF
else
  echo "[ERR] Neither 'zip' nor 'python3' is installed." >&2
  exit 1
fi
echo "[OK] Built module ZIP: $OUT_ZIP"
