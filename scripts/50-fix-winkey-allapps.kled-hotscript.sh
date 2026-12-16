#!/system/bin/sh
# 修复 GooglebookOS（原 ALOS / Android 17）开机早期 NexusLauncher 竞态导致 Win 键无法拉起应用抽屉的官方 Bug：
# 根因：AllAppsActionManager.onDestroy() 缺少 isDestroyed 守卫且注册在 bgExecutor 异步执行，
# 开机早期 TouchInteractionService 重连时，旧僵尸 TaskbarManagerImpl 会反盖 Win 键和 14 号动作。
# 策略：待当前桌面用户完全解锁稳定后，温和重启一次该用户的 NexusLauncher 并校验手势绑定；
# 已解锁场景前台快速完成（<10s），未解锁场景自动派生一次性脱离会话的后台等待器（修完即退出）。

SELF="/data/adb/kled-scripts/50-fix-winkey-allapps.sh"
BB="/data/adb/ksu/bin/busybox"
DONE_FILE="/dev/.kled-winkey-allapps.done"
PID_FILE="/dev/.kled-winkey-allapps.pid"
WORKER_LOG="/data/adb/kled-scripts/.logs/50-fix-winkey-allapps.worker.log"
PKG="com.google.android.apps.nexuslauncher"

log_msg() {
  echo "[$(date "+%H:%M:%S")] $*"
}

run_t() {
  sec="$1"
  shift
  if [ -x "$BB" ]; then
    "$BB" timeout "$sec" "$@"
  else
    "$@"
  fi
}

get_user_id() {
  u=$(run_t 3 am get-current-user 2>/dev/null | tr -cd "0-9")
  case "$u" in
    ""|0) echo "10" ;;
    *) echo "$u" ;;
  esac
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

# 读取 TouchInteractionService 状态，设置 TIS_PID / TIS_READY(0|1)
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
    log_msg "[INFO] 开机刚解锁，静候 4 秒待早期 TouchInteractionService 重连尘埃落定..."
    sleep 4
  fi

  probe_tis "$uid_num" "$tmpf"
  if [ "$TIS_READY" != "1" ] || [ -z "$TIS_PID" ]; then
    log_msg "[WARN] 桌面状态暂未就绪 (user=${uid_num}, pid=${TIS_PID:-none})，跳过本次重启"
    return 1
  fi

  old_pid="$TIS_PID"
  if ! is_launcher_pid "$old_pid"; then
    log_msg "[WARN] PID=${old_pid} 校验非 ${PKG}，中止操作"
    return 1
  fi

  log_msg "[INFO] 温和重启 User ${uid_num} 桌面进程以清除僵尸 TaskbarManagerImpl (old PID=${old_pid})..."
  kill "$old_pid" 2>/dev/null || true

  # 等待系统自动拉起新 NexusLauncher 并完成绑定与手势注册（最多等 12 秒）
  new_pid=""
  w=0
  while [ "$w" -lt 12 ]; do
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
    log_msg "[OK] Win 键应用抽屉自愈完成: user=${uid_num}, PID ${old_pid} -> ${new_pid} (Taskbar/AllApps/KeyGesture 全绿)"
    return 0
  fi

  # 兜底：若新进程已起来但 KeyGesture 仍在退避重试中，再给一次检查
  if [ -n "$TIS_PID" ] && [ "$TIS_PID" != "$old_pid" ] && [ "$TIS_READY" = "1" ]; then
    echo "$TIS_PID" > "$DONE_FILE"
    log_msg "[OK] 桌面已重建为 PID=${TIS_PID} (isActionRegistered=true)，等待输入管理器同步"
    return 0
  fi

  log_msg "[ERR] 等待新桌面进程就绪超时 (last pid=${TIS_PID:-none}, ready=${TIS_READY})"
  return 1
}

# --- 后台一次性等待解锁模式（仅开机未解锁时派生，修完即退出） ---
if [ "$1" = "--worker" ]; then
  TMPF="/dev/.kled-winkey-tis-worker.$$.tmp"
  trap 'rm -f "$PID_FILE" "$TMPF"' EXIT
  echo "$$" > "$PID_FILE"
  log_msg "=== 一次性解锁等待器已启动 (worker PID=$$) ==="

  waited=0
  max_wait=300
  while [ "$waited" -lt "$max_wait" ]; do
    booted=$(getprop sys.boot_completed 2>/dev/null)
    if [ "$booted" = "1" ]; then
      uid_num=$(get_user_id)
      probe_tis "$uid_num" "$TMPF"
      if [ "$TIS_READY" = "1" ]; then
        log_msg "[INFO] 检测到 User ${uid_num} 桌面已解锁就绪 (PID=${TIS_PID}, waited=${waited}s)"
        do_heal_once "$uid_num" "$TMPF" 1
        exit $?
      fi
    fi
    sleep 2
    waited=$((waited + 2))
  done

  log_msg "[WARN] 等待桌面解锁超过 ${max_wait}s，自动退出（可随时 hotscript run 手动触发）"
  exit 0
fi

# --- 主入口（受 hotscript 25s 超时保护，快速完成） ---
TMPF="/dev/.kled-winkey-tis-main.$$.tmp"
trap 'rm -f "$TMPF"' EXIT

USER_ID=$(get_user_id)
probe_tis "$USER_ID" "$TMPF"

# 1. 幂等校验：本次开机已修复且当前桌面 PID 就是干净实例、手势绑定正常 -> 直接跳过不闪屏
if [ "${FORCE:-0}" != "1" ] && [ -r "$DONE_FILE" ]; then
  read fixed_pid < "$DONE_FILE" 2>/dev/null || fixed_pid=""
  if [ -n "$fixed_pid" ] && [ "$fixed_pid" = "$TIS_PID" ] && [ "$TIS_READY" = "1" ] && pid_in_key_gestures "$fixed_pid"; then
    log_msg "[OK] 本次开机已完成 Win 键自愈且状态健康 (user=${USER_ID}, PID=${fixed_pid})，跳过重复重启"
    exit 0
  fi
fi

# 2. 若系统尚未开机完成或用户尚未解锁 -> 派生脱离会话的一次性后台等待器，主脚本秒退防熔断
BOOT_DONE=$(getprop sys.boot_completed 2>/dev/null)
if [ "$BOOT_DONE" != "1" ] || [ "$TIS_READY" != "1" ]; then
  if [ -r "$PID_FILE" ]; then
    read wpid < "$PID_FILE" 2>/dev/null || wpid=""
    if [ -n "$wpid" ] && [ -d "/proc/$wpid" ]; then
      log_msg "[INFO] 解锁等待器已在运行中 (worker PID=${wpid})，不重复拉起"
      exit 0
    fi
  fi
  mkdir -p "$(dirname "$WORKER_LOG")"
  if [ -x "$BB" ]; then
    "$BB" setsid /system/bin/sh "$SELF" --worker </dev/null >>"$WORKER_LOG" 2>&1 &
  else
    nohup /system/bin/sh "$SELF" --worker </dev/null >>"$WORKER_LOG" 2>&1 &
  fi
  log_msg "[OK] 桌面尚未完成解锁，已派生一次性后台等待器 (日志: $WORKER_LOG)，待解锁稳态后自动修复"
  exit 0
fi

# 3. 已完成解锁：判断是否是开机早期（uptime < 120s），决定是否多静候 4 秒再执行同步自愈
UP_SEC=$(awk -F. "{print \$1}" /proc/uptime 2>/dev/null)
SETTLE=0
case "$UP_SEC" in
  ""|*[!0-9]*) SETTLE=0 ;;
  *) [ "$UP_SEC" -lt 120 ] && SETTLE=1 ;;
esac

do_heal_once "$USER_ID" "$TMPF" "$SETTLE"
exit $?
