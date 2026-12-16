#!/system/bin/sh
# Universal boot auto-heal script for the Android 17 Desktop / GooglebookOS (formerly ALOS)
# Win/Meta key All-Apps drawer bug in com.google.android.apps.nexuslauncher.
#
# Root Cause:
#   In Google's AllAppsActionManager, updateSystemAction() registers System Action #14
#   and KEY_GESTURE_TYPE_ALL_APPS (21) asynchronously on bgExecutor, while onDestroy()
#   runs synchronously on the main thread without an isDestroyed guard. When
#   TouchInteractionService reconnects during early boot/unlock (common on HSUM /
#   ported GooglebookOS builds), the destroyed zombie AllAppsActionManager #1 can re-register
#   its stale AllAppsIntentSender #1 pointing to a closed TaskbarManagerImpl (DisplayModel
#   closed=true, SparseArray mSize=0), overwriting the live instance #2.
#
# Strategy:
#   Wait until the active foreground desktop user is fully unlocked and settled, then
#   gently kill that user's NexusLauncher PID once so SystemUI immediately rebinds a
#   single clean TouchInteractionService / TaskbarManagerImpl instance.
#
# Compatible with:
#   - Magisk / KernelSU / SukiSU / APatch (/data/adb/service.d/ or module service.sh)
#   - kled-hotscripts (/data/adb/kled-scripts/)
#   - Both HSUM (User 10+) and standard single-user (User 0) Android 17 Desktop builds
#
# Usage:
#   sh fix-winkey-allapps.sh          # Idempotent run (skips if already healed this boot)
#   FORCE=1 sh fix-winkey-allapps.sh  # Force re-heal immediately

SELF="${0}"
case "$SELF" in
  /*) ;;
  *) SELF="$(pwd)/$SELF" ;;
esac
DONE_FILE="/dev/.gbos-winkey-allapps.done"
PID_FILE="/dev/.gbos-winkey-allapps.pid"
WORKER_LOG="/dev/.gbos-winkey-allapps.worker.log"
PKG="com.google.android.apps.nexuslauncher"

# Auto-detect busybox across KernelSU / SukiSU / Magisk / APatch
BB=""
for cand in \
  /data/adb/ksu/bin/busybox \
  /data/adb/magisk/busybox \
  /data/adb/ap/bin/busybox \
  /system/xbin/busybox \
  /system/bin/busybox; do
  if [ -x "$cand" ]; then
    BB="$cand"
    break
  fi
done

log_msg() {
  echo "[$(date "+%H:%M:%S")] $*"
}

run_t() {
  sec="$1"
  shift
  if [ -n "$BB" ]; then
    "$BB" timeout "$sec" "$@"
  elif command -v timeout >/dev/null 2>&1; then
    timeout "$sec" "$@"
  else
    "$@"
  fi
}

# Detect target desktop user ID (supports both HSUM User 10+ and standard User 0)
get_target_user() {
  if [ -n "${TARGET_USER:-}" ]; then
    echo "$TARGET_USER"
    return
  fi
  u=$(run_t 3 am get-current-user 2>/dev/null | tr -cd "0-9")
  if [ -n "$u" ]; then
    echo "$u"
    return
  fi
  # Fallback: inspect TouchInteractionService dump directly
  u=$(run_t 4 dumpsys activity service TouchInteractionService 2>/dev/null \
      | sed -n 's/.*TouchInteractionService .* pid=[0-9][0-9]* user=\([0-9][0-9]*\).*/\1/p' \
      | head -n 1)
  echo "${u:-10}"
}

is_launcher_pid() {
  p="$1"
  [ -n "$p" ] || return 1
  [ -r "/proc/$p/cmdline" ] || return 1
  cmd=$(tr "\0" " " < "/proc/$p/cmdline" 2>/dev/null)
  case "$cmd" in
    *"$PKG"*) return 0 ;;
    *) return 1 ;;
  esac
}

pid_in_key_gestures() {
  p="$1"
  [ -n "$p" ] || return 1
  line=$(run_t 4 dumpsys input 2>/dev/null | grep "mKeyGestureHandlerRecords" | head -n 1)
  echo "$line" | grep -qE "(^|[^0-9])${p}([^0-9]|$)"
}

# Probe TouchInteractionService state for a given user ID.
# Sets global variables: TIS_PID, TIS_READY (0 or 1).
probe_tis() {
  uid_num="$1"
  tmpf="$2"
  TIS_PID=""
  TIS_READY=0
  run_t 4 dumpsys activity service TouchInteractionService > "$tmpf" 2>/dev/null || return 1
  TIS_PID=$(sed -n "s/.*TouchInteractionService .* pid=\([0-9][0-9]*\) user=${uid_num}.*/\1/p" "$tmpf" | head -n 1)
  [ -n "$TIS_PID" ] || return 1
  if grep -q "mDeviceUnlocked=true" "$tmpf" \
     && grep -q "isUserUnlocked=true" "$tmpf" \
     && grep -q "isActionRegistered=true" "$tmpf" \
     && grep -q "Taskbar at display 0:" "$tmpf"; then
    TIS_READY=1
  fi
  return 0
}

do_heal_once() {
  uid_num="$1"
  tmpf="$2"
  wait_settle="$3"

  if [ "$wait_settle" = "1" ]; then
    log_msg "[INFO] Early boot detected; waiting 4s for initial TouchInteractionService reconnects to settle..."
    sleep 4
  fi

  probe_tis "$uid_num" "$tmpf"
  if [ "$TIS_READY" != "1" ] || [ -z "$TIS_PID" ]; then
    log_msg "[WARN] Desktop launcher is not ready yet (user=${uid_num}, pid=${TIS_PID:-none}); skipping"
    return 1
  fi

  old_pid="$TIS_PID"
  if ! is_launcher_pid "$old_pid"; then
    log_msg "[WARN] PID=${old_pid} does not match ${PKG}; aborting safely"
    return 1
  fi

  log_msg "[INFO] Restarting user ${uid_num} NexusLauncher (old PID=${old_pid}) to clear zombie TaskbarManagerImpl..."
  kill "$old_pid" 2>/dev/null || true

  new_pid=""
  w=0
  while [ "$w" -lt 15 ]; do
    sleep 1
    w=$((w + 1))
    probe_tis "$uid_num" "$tmpf"
    if [ "$TIS_READY" = "1" ] && [ -n "$TIS_PID" ] && [ "$TIS_PID" != "$old_pid" ]; then
      if pid_in_key_gestures "$TIS_PID"; then
        new_pid="$TIS_PID"
        break
      fi
    fi
  done

  if [ -n "$new_pid" ]; then
    echo "$new_pid" > "$DONE_FILE"
    log_msg "[OK] Win-key All-Apps auto-heal succeeded: user=${uid_num}, PID ${old_pid} -> ${new_pid} (Taskbar + AllApps + KeyGesture verified)"
    return 0
  fi

  if [ -n "$TIS_PID" ] && [ "$TIS_PID" != "$old_pid" ] && [ "$TIS_READY" = "1" ]; then
    echo "$TIS_PID" > "$DONE_FILE"
    log_msg "[OK] Launcher restarted as PID=${TIS_PID} (isActionRegistered=true); KeyGesture syncing"
    return 0
  fi

  log_msg "[ERR] Timed out waiting for new NexusLauncher instance (last pid=${TIS_PID:-none}, ready=${TIS_READY})"
  return 1
}

# --- One-shot detached background unlock waiter (exits immediately after healing) ---
if [ "$1" = "--worker" ]; then
  TMPF="/dev/.gbos-winkey-tis-worker.$$.tmp"
  trap 'rm -f "$PID_FILE" "$TMPF"' EXIT
  echo "$$" > "$PID_FILE"
  log_msg "=== Detached one-shot unlock waiter started (worker PID=$$) ==="

  waited=0
  max_wait=300
  while [ "$waited" -lt "$max_wait" ]; do
    booted=$(getprop sys.boot_completed 2>/dev/null)
    if [ "$booted" = "1" ]; then
      uid_num=$(get_target_user)
      probe_tis "$uid_num" "$TMPF"
      if [ "$TIS_READY" = "1" ]; then
        log_msg "[INFO] Detected unlocked desktop for user ${uid_num} (PID=${TIS_PID}, waited=${waited}s)"
        do_heal_once "$uid_num" "$TMPF" 1
        exit $?
      fi
    fi
    sleep 2
    waited=$((waited + 2))
  done

  log_msg "[WARN] Waited ${max_wait}s without desktop unlock; exiting cleanly"
  exit 0
fi

# --- Main entrypoint (fast return <25s, safe for timeout-protected boot runners) ---
TMPF="/dev/.gbos-winkey-tis-main.$$.tmp"
trap 'rm -f "$TMPF"' EXIT

USER_ID=$(get_target_user)
probe_tis "$USER_ID" "$TMPF"

# 1. Idempotency check: skip restart if already healed on this boot and launcher is healthy
if [ "${FORCE:-0}" != "1" ] && [ -r "$DONE_FILE" ]; then
  read fixed_pid < "$DONE_FILE" 2>/dev/null || fixed_pid=""
  if [ -n "$fixed_pid" ] && [ "$fixed_pid" = "$TIS_PID" ] && [ "$TIS_READY" = "1" ] && pid_in_key_gestures "$fixed_pid"; then
    log_msg "[OK] Already healed on this boot and healthy (user=${USER_ID}, PID=${fixed_pid}); skipping"
    exit 0
  fi
fi

# 2. If boot or user unlock has not finished yet, spawn a detached one-shot waiter and return 0
BOOT_DONE=$(getprop sys.boot_completed 2>/dev/null)
if [ "$BOOT_DONE" != "1" ] || [ "$TIS_READY" != "1" ]; then
  if [ -r "$PID_FILE" ]; then
    read wpid < "$PID_FILE" 2>/dev/null || wpid=""
    if [ -n "$wpid" ] && [ -d "/proc/$wpid" ]; then
      log_msg "[INFO] Unlock waiter already running (worker PID=${wpid}); skipping duplicate spawn"
      exit 0
    fi
  fi
  if [ -n "$BB" ] && "$BB" setsid --help >/dev/null 2>&1; then
    "$BB" setsid /system/bin/sh "$SELF" --worker </dev/null >>"$WORKER_LOG" 2>&1 &
  elif command -v setsid >/dev/null 2>&1; then
    setsid /system/bin/sh "$SELF" --worker </dev/null >>"$WORKER_LOG" 2>&1 &
  else
    nohup /system/bin/sh "$SELF" --worker </dev/null >>"$WORKER_LOG" 2>&1 &
  fi
  log_msg "[OK] Desktop not unlocked yet; spawned detached one-shot waiter (log: $WORKER_LOG)"
  exit 0
fi

# 3. Already unlocked: settle briefly only during early boot (uptime < 120s), then heal synchronously
UP_SEC=$(awk -F. '{print $1}' /proc/uptime 2>/dev/null)
SETTLE=0
case "$UP_SEC" in
  ""|*[!0-9]*) SETTLE=0 ;;
  *) [ "$UP_SEC" -lt 120 ] && SETTLE=1 ;;
esac

do_heal_once "$USER_ID" "$TMPF" "$SETTLE"
exit $?
