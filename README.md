# Android 17 Desktop / GooglebookOS — Win / Meta Key All-Apps Drawer Fix

[English](README.md) | [中文详细说明](README_zh.md)

> **Root-cause reverse-engineering report and ready-to-use auto-heal fix** for an upstream **Google `NexusLauncher` (`AllAppsActionManager`) race condition** in **GooglebookOS** (formerly ALOS / Android 17 Desktop), where pressing the physical **Win / Meta / Search** key silently fails to open (or close) the All-Apps drawer, while clicking the taskbar All-Apps button works normally.

---

## 1. Symptom & Quick Summary

### What you experience
- Pressing the physical **Win / Meta** key (`KEYCODE_META_LEFT` = `117`), `KEYCODE_ALL_APPS` (`284`), or running `cmd accessibility call-system-action 14` does **nothing** — the All-Apps drawer (`Taskbar Overlay`) never opens (and if already open, pressing Win does not close it either).
- **Clicking** the All-Apps icon on the taskbar works normally every single time.
- Running `am start --user <USER_ID> -a android.intent.action.ALL_APPS` also opens the All-Apps drawer normally.
- Checking `logcat` shows the following ominous-looking pair of lines on every Win key press:
  ```text
  E ActivityManager: Can't use null intent with direct IIntentSender call
  I SceneFramework: REJECTED scene change quick_actions -> <none> because "quick_actions is not a current overlay" (original change reason: "QuickActionChipsInteractor.close")
  ```
- **Surprise:** Neither line is the actual cause of failure, and `NexusLauncher` does **not** actually crash (`logcat -b crash`, `/data/system/dropbox`, and `/data/tombstones` have zero Launcher crashes).

### TL;DR Root Cause (Plain English)
During early boot / user unlock, `TouchInteractionService` inside `com.google.android.apps.nexuslauncher` can briefly tear down and recreate its Dagger `SysUIConnectionComponent`, leaving **two** `TaskbarManagerImpl` / `AllAppsActionManager` instances in the same process:
1. **Zombie Instance #1**: Destroyed (`DisplayModel.closed = true`, `SparseArray.mSize = 0`, `mActivityInteractor = null`), yet leaked in memory.
2. **Live Instance #2**: Actively renders Display 0's taskbar (`DisplayModel.closed = false`, `SparseArray.mSize = 1`). Clicking the taskbar hits Instance #2 and works.

Because Google's **`AllAppsActionManager`** registers the Win key (`KEY_GESTURE_TYPE_ALL_APPS`) and System Action #14 **asynchronously** on `bgExecutor`, while `onDestroy()` runs **synchronously** on the main thread **without an `isDestroyed` guard**, the destroyed **Zombie #1** can re-register its stale `AllAppsIntentSender #1` **after** Live #2 has registered — hijacking the Win key permanently until the launcher process restarts.

Every Win key press is therefore faithfully delivered into `NexusLauncher`'s `TASKBAR_UI_THREAD`, runs `toggleAllAppsSearch()` on **Zombie #1**, looks up `displayId = 0` in Zombie #1's **cleared empty `SparseArray`**, gets `null`, sees `mActivityInteractor == null`, and silently returns.

---

## 2. Verified Environment

| Item | Value |
|---|---|
| OS / Build | GooglebookOS (formerly ALOS) — Android 17 Desktop (API 37, Build `CL3B.260622.301.R2`) |
| Multi-user Mode | HSUM (Headless System User Mode, foreground desktop user = `User 10`) |
| Affected Package | `com.google.android.apps.nexuslauncher` (`/system_ext/priv-app/NexusLauncherRelease/NexusLauncherRelease.apk`) |
| Test Hardware | Google Kled (Acer Chromebook Spin 713 / x86_64) running ported GooglebookOS + SukiSU Nova |

### Is this a Google bug or a porting bug?
- **Core Bug (~95%): Upstream Google `NexusLauncher` bug.** `AllAppsActionManager.java` lacks an `isDestroyed` guard and mixes synchronous `onDestroy()` unregistration with asynchronous `bgExecutor` registration. Any Android 17 Desktop / GooglebookOS / Pixel Tablet device whose `TouchInteractionService` reconnects once during boot or SystemUI startup can hit this exact race.
- **Trigger Factor (~5%): HSUM / Ported GooglebookOS boot timing.** Ported builds and HSUM (`User 0` -> `User 10` unlock handoff) change startup timing enough that `TouchInteractionService` frequently performs an early tear-down/rebind right after boot, reliably tripping Google's latent race condition.

---

## 3. Deep Technical Analysis & Forensic Proof

### 3.1 Full Execution Path of the Win Key

```text
Physical Win key (KEYCODE_META_LEFT = 117 / KEYCODE_ALL_APPS = 284)
  │
  ├─► KeyGestureController (system_server)
  │     ├─► notifies SystemUI (KeyGestureEventListener) -> QuickActionChipsInteractor.close()  [benign side-effect]
  │     └─► dispatches KEY_GESTURE_TYPE_ALL_APPS (21) to QuickstepKeyGestureEventsManager (NexusLauncher)
  │           └─► allAppsPendingIntent.send()   (fill-in intent = null)
  │
  ├─► [Or via Accessibility] PhoneWindowManager -> SystemActionPerformer.performSystemAction(14)
  │     └─► remoteAction.getActionIntent().send() (fill-in intent = null)
  │
  ▼
ActivityManagerService.sendIntentSender()  (services.jar)
  │  target is NOT a PendingIntentRecord (it's a direct IIntentSender.Stub!)
  │  └─► Slog.wtf("ActivityManager", "Can't use null intent with direct IIntentSender call")  [RED HERRING!]
  │  └─► Substitutes new Intent("android.intent.action.MAIN") and STILL invokes target.send(...)
  ▼
TaskbarManagerImpl$AllAppsIntentSender.send()  (binder thread in NexusLauncher)
  │  └─► Executors.TASKBAR_UI_THREAD.execute(Lambda1.run)
  ▼
TaskbarManagerImpl$1$$ExternalSyntheticLambda1.run()  (TASKBAR_UI_THREAD)
  │  └─► taskbarManager = mWeakTaskbarManager.get()      <-- returns ZOMBIE #1!
  │  └─► taskbarManager.toggleAllAppsSearch()
  ▼
TaskbarManagerImpl.toggleAllAppsSearch()
  │  1. if (!mDeviceUnlocked) return;                    <-- true (passes)
  │  2. disp = mSystemUiProxy.getFocusState().getFocusedDisplayId();   <-- 0 (correct!)
  │  3. ctx  = mResources.getDisplayResource(0).taskbar; <-- SparseArray.get(0) == NULL (mSize=0, closed=true!)
  │  4. if (mActivityInteractor instanceof LauncherInteractor) ...     <-- NULL -> FALSE!
  └─► SILENT RETURN (TaskbarAllAppsController.toggle() is NEVER reached)
```

By contrast, clicking the taskbar All-Apps button runs inside **Live Instance #2** directly:
```text
TaskbarViewCallbacks.onClick() -> Live TaskbarActivityContext -> uiController.toggleAllApps(true)
  -> TaskbarAllAppsController.toggle(true) -> show(true, true) -> TaskbarOverlayController.requestWindow()  [WORKS!]
```

### 3.2 Decompiled Buggy Code (`AllAppsActionManager`)

Decompiling `com.android.quickstep.AllAppsActionManager` from `NexusLauncherRelease.apk` reveals the exact defect:

```java
// com.android.quickstep.AllAppsActionManager
private final void updateSystemAction() {
    synchronized (this) {
        boolean shouldRegister = true;
        boolean setupIncomplete = this.isSetupUiVisible || !this.isUserSetupComplete;
        if ((!this.isHomeAndOverviewSame && !this.isTaskbarPresent) || setupIncomplete || !this.isUserUnlocked) {
            shouldRegister = false;
        }
        if (this.isActionRegistered == shouldRegister) {
            return;
        }
        this.isActionRegistered = shouldRegister;
        // BUG #1: Registration is dispatched ASYNCHRONOUSLY on bgExecutor
        this.bgExecutor.execute(() -> {
            AccessibilityManager am = context.getSystemService(AccessibilityManager.class);
            if (am == null) return;
            if (!shouldRegister) {
                am.unregisterSystemAction(14);
                quickstepKeyGestureEventsManager.unregisterAllAppsKeyGestureEvent();
            } else {
                // BUG #2: No isDestroyed check before registering!
                PendingIntent pi = new PendingIntent((IIntentSender) allAppsIntentSenderProvider.get());
                am.registerSystemAction(new RemoteAction(..., pi), 14);
                quickstepKeyGestureEventsManager.registerAllAppsKeyGestureEvent(pi);
            }
        });
    }
}

public final void onDestroy() {
    synchronized (this) {
        // BUG #3: Resets isActionRegistered = false without setting any isDestroyed flag!
        this.isActionRegistered = false;
        // BUG #4: Unregisters SYNCHRONOUSLY on caller thread instead of serializing on bgExecutor!
        AccessibilityManager am = context.getSystemService(AccessibilityManager.class);
        if (am != null) {
            am.unregisterSystemAction(14);
        }
        this.quickstepKeyGestureEventsManager.unregisterAllAppsKeyGestureEvent();
        if (this.onSettingsChangeSafeCloseable != null) {
            this.onSettingsChangeSafeCloseable.close();
        }
        this.onSettingsChangeSafeCloseable = null;
    }
}
```

And in `TaskbarManagerImpl.toggleAllAppsSearch()`:

```java
public void toggleAllAppsSearch() {
    if (this.mDeviceUnlocked) {
        TaskbarActivityContext taskbarForDisplay =
            getTaskbarForDisplay(this.mSystemUiProxy.getFocusState().getFocusedDisplayId());
        if (taskbarForDisplay != null) {
            taskbarForDisplay.getControllers().uiController.toggleAllApps(true);
            return;
        }
        if (this.mActivityInteractor instanceof LauncherInteractor) {
            // posts toggleAllApps to main thread
        }
    }
}
```

### 3.3 Live Runtime Evidence (x86_64 Registers & ART Heap Proof)

We verified the execution passively with **zero code injection** using `simpleperf record --call-graph dwarf --no-unwind` on `TASKBAR_UI_THREAD` (`tid 2316`) + read-only `process_vm_readv` inspection of the live ART heap of `com.google.android.apps.nexuslauncher` (`pid 2293`):

1. **Thread wakeup control experiment (20x `cmd accessibility call-system-action 14`)**:
   - `binder:2293_1` voluntary context switches: **exactly `+20`**
   - `TASKBAR_UI_THREAD` (`tid 2316`) voluntary context switches: **`+23`** (`+20` + idle ticks)
   - `main` thread (`tid 2293`) & `RenderThread`: **`0`**

2. **Captured live x86_64 CPU registers inside `TaskbarManagerImpl.toggleAllAppsSearch()`**:
   - At `+0x60` (immediately after `mov edx, [rax+0xc]` reading `FocusState.focusedDisplayId`):
     - `rsi` (`this` = `TaskbarManagerImpl`): `0x02023358`
     - `rax` (`mSystemUiProxy.mFocusState`): `0x02032140`
     - `rdx` (`focusedDisplayId`): **`0x00000000`** (`0`)
   - At `+0x7f` (immediately after `SparseArray.get(0)` returns):
     - `r13` (`this` = `TaskbarManagerImpl`): `0x02023358`
     - `rbp` (`this.mResources` = `DisplayModel`): `0x02025678`
     - `r12` (`displayResourceArray` = `SparseArray`): `0x020256a0`
     - `rax` (return value of `SparseArray.get(0)`): **`0x00000000` (`null`)**
     - `r8 / r9 / r10` (`ContainerHelpers.binarySearch` result): **`0xffffffff` (`-1`, not found)**
   - At `+0xd2` (`test ebp, ebp` checking `mActivityInteractor instanceof LauncherInteractor`): fell straight through to silent `return` (zero samples in the `+0x1e5` `toggleAllApps(true)` branch).

3. **Live ART Heap Comparison (two `TaskbarManagerImpl` instances coexisting in `pid 2293`)**:

| Object / Field | Zombie Instance #1 (`0x02023358`) | Live Instance #2 (`0x020ca258`) |
|---|---|---|
| `mActivityInteractor` (`+0x08`) | `0x00000000` (`null`) | `0x0266dec8` (`LauncherInteractor`) |
| `mResources` (`DisplayModel`) | `0x02025678` (**`closed=true`**) | `0x020ca3b0` (`closed=false`) |
| `SparseArray.mSize` (`+0x10`) | **`0`** (cleared!) | **`1`** (Display 0 taskbar) |
| `AllAppsActionManager` | `0x0207c378` (`onSettingsChangeSafeCloseable = null` -> **`onDestroy()` already ran!**, yet `isActionRegistered = true`!) | `0x02093358` (`onSettingsChangeSafeCloseable = 0x020933a0`, `isActionRegistered = true`) |
| `AllAppsIntentSender` | **`0x0202e420`** (`mWeakTaskbarManager` -> `0x02023358`) | **`0x0202e570`** (`mWeakTaskbarManager = null`, **never called once in 21 hours!**) |
| Bound in `QuickstepKeyGestureEventsManager` (Singleton `0x0207b7b8`)? | **YES — `PendingIntent @ 0x0202e5d8` -> `0x0202e420`** | **NO (overwritten!)** |

Notice the heap allocation addresses prove the exact chronological order of the race:
1. `0x0202e420` — `AllAppsIntentSender #1` allocated first.
2. `0x0202e570` — `AllAppsIntentSender #2` allocated second (after reconnect).
3. `0x0202e5d8` — `PendingIntent(AllAppsIntentSender #1)` allocated **third** (after `#2`!), overwriting the singleton `QuickstepKeyGestureEventsManager.allAppsPendingIntent` and `AccessibilityManagerService` System Action #14 with the dead zombie!

4. **After restarting `NexusLauncher` once (`kill 2293` -> new `pid 22326`)**:
   - Heap scan confirmed **`TaskbarManagerImpl` count = `1`** (`closed=false`, `mSize=1`).
   - `dumpsys input` confirmed `mKeyGestureHandlerRecords` bound to the new PID.
   - Physical **Win key** immediately opened and closed the All-Apps drawer normally.

---

## 4. Fixes & Installation

### Option A — Instant Manual Recovery (No Reboot)

With **Root shell**:
```sh
# Find the active desktop user's TouchInteractionService PID (e.g. user=10 on HSUM, or user=0)
dumpsys activity service TouchInteractionService | grep "SERVICE com.google.android.apps.nexuslauncher"
# Kill ONLY that PID (SystemUI will automatically respawn a clean NexusLauncher in <1s)
kill <PID>
```

Without Root (**via ADB**):
```sh
# Replace 10 with 0 if your device is not using HSUM
adb shell am force-stop --user 10 com.google.android.apps.nexuslauncher
```
*(No open app windows are closed; only the taskbar and wallpaper blink briefly for ~0.5s.)*

---

### Option B — Automatic Boot Auto-Heal Script (Magisk / KernelSU / SukiSU / APatch)

Copy [`scripts/fix-winkey-allapps.sh`](scripts/fix-winkey-allapps.sh) to `/data/adb/service.d/`:

```sh
cp scripts/fix-winkey-allapps.sh /data/adb/service.d/99-fix-winkey-allapps.sh
chmod 0755 /data/adb/service.d/99-fix-winkey-allapps.sh
# Run immediately to test (idempotent):
/system/bin/sh /data/adb/service.d/99-fix-winkey-allapps.sh
```

**How the script works safely:**
- **Dual-mode execution**:
  - If the device is still locked during early boot, it spawns a **detached one-shot background waiter** (`setsid ... --worker`, singleton PID-locked) and exits immediately with `rc=0` (safe for timeout-guarded boot runners). The waiter checks every 2s until the active foreground user is fully unlocked (`mDeviceUnlocked=true`, `isUserUnlocked=true`, `isActionRegistered=true`, `Taskbar at display 0:`), waits 4s for early reconnects to settle, gently restarts `NexusLauncher` once, verifies `mKeyGestureHandlerRecords`, records the healed PID in `/dev/.gbos-winkey-allapps.done`, and **exits** (zero resident daemon, zero battery drain).
  - If the desktop is already unlocked, it heals synchronously in ~2–6 seconds.
- **Idempotent**: Re-running the script when the healed PID is still alive and healthy skips restarting (zero taskbar blink). Use `FORCE=1 sh /data/adb/service.d/99-fix-winkey-allapps.sh` to force a manual re-heal.
- **HSUM & User 0 safe**: Automatically detects the active foreground user (`am get-current-user`) and verifies `/proc/<pid>/cmdline` before sending `kill`, never touching `User 0`'s background launcher process on HSUM systems.

---

### Option C — Flashable KernelSU / SukiSU / Magisk / APatch Module ZIP

Download the pre-built `googlebookos-winkey-allapps-fix-v1.0.0.zip` directly from [Releases](https://github.com/TangYani2024/Android17-GooglebookOS-WinKey-AllApps-Fix/releases), or build it locally and flash it in your root manager:

```bash
chmod +x build-module.sh
./build-module.sh
# Outputs: googlebookos-winkey-allapps-fix-v1.0.0.zip
```

---

### Option D — `kled-hotscripts` (`/boot` Hot-Reload Manager)

If you use `kled-hotscripts` on Kled GooglebookOS:

```sh
cp scripts/50-fix-winkey-allapps.kled-hotscript.sh /data/adb/kled-scripts/50-fix-winkey-allapps.sh
chmod 0755 /data/adb/kled-scripts/50-fix-winkey-allapps.sh
hotscript run 50-fix-winkey-allapps.sh
```

---

## 5. How to Verify You Have This Exact Bug

Run these read-only checks on your device:

```sh
# 1. Confirm Win key is recognized as KEY_GESTURE_TYPE_ALL_APPS
dumpsys input | grep -A 15 "Last handled KeyGestureEvents"

# 2. Confirm NexusLauncher is registered in KeyGestureHandlerRecords
dumpsys input | grep "mKeyGestureHandlerRecords"

# 3. Confirm TouchInteractionService says isActionRegistered=true and Taskbar at display 0 exists
dumpsys activity service TouchInteractionService | grep -E "SERVICE |mDeviceUnlocked|isActionRegistered|Taskbar at display|mFocusState="

# 4. Trigger System Action #14 directly and watch logcat
cmd accessibility call-system-action 14
logcat -d -t 30 | grep -E "Can't use null intent|TaskbarOverlayController|TaskbarAllAppsController"
# Bug signature: "Can't use null intent with direct IIntentSender call" appears,
# while ZERO TaskbarOverlayController / TaskbarAllAppsController lines appear.

# 5. Confirm direct ALL_APPS intent works (proving the drawer itself is healthy)
am start --user 10 -a android.intent.action.ALL_APPS
```

---

## 6. Recommended Upstream Fix for Google / AOSP Launcher3

In `packages/apps/Launcher3/quickstep/src/com/android/quickstep/AllAppsActionManager.kt`:

1. Add a `private var isDestroyed: Boolean = false` guard checked inside `synchronized (this)` in **both** `updateSystemAction()` and inside the `bgExecutor` runnable itself.
2. Serialize `onDestroy()`'s `unregisterSystemAction(GLOBAL_ACTION_ACCESSIBILITY_ALL_APPS)` and `unregisterAllAppsKeyGestureEvent()` onto the **same `bgExecutor`** as registration (instead of running synchronously on the main thread while `register` is still queued on `bgExecutor`), or keep registration strictly ordered on a single-threaded executor.
3. Pass a non-null `Intent` (or a proper `PendingIntentRecord`) to eliminate the benign `ActivityManager: Can't use null intent with direct IIntentSender call` `Slog.wtf` spam on Android 17+.
4. Clear stale strong references holding destroyed `TouchInteractionHandler` / `TaskbarManagerImpl` graphs so `AllAppsIntentSender.mWeakTaskbarManager` is actually reclaimable by GC.

---

## Repository Layout

```text
.
├── README.md                                        # Detailed English technical report & guide
├── README_zh.md                                     # 详尽中文技术分析与使用指南
├── LICENSE                                          # MIT License
├── build-module.sh                                  # Builds flashable Magisk/KSU/SukiSU/APatch ZIP
├── module/
│   ├── module.prop
│   └── service.sh
└── scripts/
    ├── fix-winkey-allapps.sh                        # Universal boot auto-heal script (service.d / module)
    └── 50-fix-winkey-allapps.kled-hotscript.sh      # Variant tuned for kled-hotscripts runner
```

## License

MIT License — see [LICENSE](LICENSE).
