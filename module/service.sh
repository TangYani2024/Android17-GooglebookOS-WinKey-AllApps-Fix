#!/system/bin/sh
# KernelSU / SukiSU / Magisk / APatch late_start service entrypoint
MODDIR="${0%/*}"
[ -x "$MODDIR/fix-winkey-allapps.sh" ] || chmod 0755 "$MODDIR/fix-winkey-allapps.sh"
/system/bin/sh "$MODDIR/fix-winkey-allapps.sh" >/dev/.alos-winkey-allapps.boot.log 2>&1
