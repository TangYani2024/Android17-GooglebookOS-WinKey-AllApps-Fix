# Android 17 Desktop / GooglebookOS — Win 键无法呼出应用抽屉深度分析与开机自愈修复

[English](README.md) | [中文详细说明](README_zh.md)

> **一线逆向取证报告 + 开箱即用开机自愈方案**。针对 **GooglebookOS**（原 ALOS / Android 17 Desktop）中谷歌原生桌面 **`NexusLauncher`（`AllAppsActionManager`）的并发竞态 Bug**：开机后按物理 **Win / Meta / 搜索键** 毫无反应（抽屉打不开，开着也关不掉），但**用鼠标点击任务栏应用图标完全正常**。

---

## 1. 故障现象与大白话总结

### 你会看到的现象
- 按键盘上的物理 **Win / Meta 键**（`KEYCODE_META_LEFT` = `117`）、`KEYCODE_ALL_APPS`（`284`），或命令行触发 `cmd accessibility call-system-action 14`，屏幕**完全没有任何反应**（既弹不出应用抽屉 `Taskbar Overlay`，在抽屉已打开时按 Win 键也关不掉）。
- **用鼠标点击任务栏上的「全部应用」按钮**每次都能正常弹出。
- 直接执行 `am start --user <USER_ID> -a android.intent.action.ALL_APPS` 也能正常弹出应用抽屉。
- 查看 `logcat` 会发现每次按 Win 键都会蹦出下面这两条很吓人的日志：
  ```text
  E ActivityManager: Can't use null intent with direct IIntentSender call
  I SceneFramework: REJECTED scene change quick_actions -> <none> because "quick_actions is not a current overlay" (original change reason: "QuickActionChipsInteractor.close")
  ```
- **反直觉真相**：桌面进程 `NexusLauncher` 其实**并没有真的崩溃**（`logcat -b crash`、`/data/system/dropbox`、`/data/tombstones` 均无任何 Launcher 崩溃记录），上面那两条日志也只是**背锅的烟雾弹**。

### 一句话大白话根因
开机初始化与解锁阶段，`com.google.android.apps.nexuslauncher` 里的 `TouchInteractionService` 会因为早期短暂重连，在同一个进程里先后建出**两代「任务栏大管家」（`TaskbarManagerImpl`）**：
1. **1 号僵尸管家**：早已被系统销毁停用，它的显示器清单（`DisplayModel`）已经标成 `closed = true`，里面的主屏任务栏表（`SparseArray`）被清空成 `mSize = 0`，`mActivityInteractor` 也是 `null`。
2. **2 号在职管家**：现在真正在主屏干活的管家，清单里稳稳装着 Display 0 的任务栏（`closed = false, mSize = 1`）。**鼠标点任务栏按钮找的就是 2 号在职管家，所以永远正常。**

但由于谷歌官方 **`AllAppsActionManager`** 存在低级并发缺陷——**注册 Win 键是丢到后台线程异步执行的，而销毁 `onDestroy()` 却在主线程同步执行，且压根没加 `isDestroyed` 保护标志**——导致已经被销毁的 **1 号僵尸管家** 在 2 号在职管家注册完成**之后**“诈尸”重注册，把全局的 Win 键手势和 14 号系统动作全覆盖回了自己身上！

结果每次你按 Win 键，信号其实一路畅通无阻送进了桌面进程，却送到了 **1 号僵尸管家** 手里；它一查自己那本早被清空的空清单，拿到 `null`，就直接静默 `return` 啥也不干了。

---

## 2. 实测验证环境

| 项目 | 详情 |
|---|---|
| 系统 / 版本 | GooglebookOS（原 ALOS）— Android 17 Desktop（API 37，Build `CL3B.260622.301.R2`） |
| 用户模式 | HSUM（无头系统用户模式，前台桌面为 `User 10`） |
| 涉事组件 | `com.google.android.apps.nexuslauncher`（`/system_ext/priv-app/NexusLauncherRelease/NexusLauncherRelease.apk`） |
| 验证硬件 | Google Kled（Acer Chromebook Spin 713 / x86_64）移植 GooglebookOS + SukiSU Nova |

### 到底是谁的锅？谷歌官方还是移植系统？
- **核心代码 Bug（约 95% 责任）：100% 是谷歌官方 `NexusLauncher` 源码缺陷。** `AllAppsActionManager.java` 缺少 `isDestroyed` 销毁守卫，且把同步反注册与异步 `bgExecutor` 注册混在一起。任何 Android 17 Desktop / GooglebookOS / Pixel Tablet 机器，只要在开机或 SystemUI 初始化阶段触发过一次 `TouchInteractionService` 解绑重连，就会中招，与硬件、驱动、内核无关。
- **触发诱因（约 5% 间接影响）：HSUM 多用户与移植系统开机时序。** 移植版 GooglebookOS 在开机引导与 `User 0 -> User 10` 解锁切换时的时序波动，比原厂固定硬件更容易在开机头几秒触发一次 `TouchInteractionService` 早期重连，等于精准踩响了谷歌早就埋在代码里的这颗竞态地雷。

---

## 3. 完整调用链与底层硬核取证

### 3.1 按 Win 键的完整链路还原

```text
按下物理 Win 键 (KEYCODE_META_LEFT = 117 / KEYCODE_ALL_APPS = 284)
  │
  ├─► KeyGestureController (system_server)
  │     ├─► 旁听通知 SystemUI -> QuickActionChipsInteractor.close()  [无关紧要的顺手关浮层]
  │     └─► 分发 KEY_GESTURE_TYPE_ALL_APPS (21) 给 QuickstepKeyGestureEventsManager (NexusLauncher)
  │           └─► allAppsPendingIntent.send()   (传入的 fill-in intent 为 null)
  │
  ├─► [或走无障碍路径] PhoneWindowManager -> SystemActionPerformer.performSystemAction(14)
  │     └─► remoteAction.getActionIntent().send() (intent 同样为 null)
  │
  ▼
ActivityManagerService.sendIntentSender()  (services.jar)
  │  发现 target 不是 PendingIntentRecord，而是自定义 Binder (IIntentSender.Stub)
  │  └─► 打出 Slog.wtf("ActivityManager", "Can't use null intent with direct IIntentSender call")  [背锅红字！]
  │  └─► 自动补一个 new Intent("android.intent.action.MAIN")，然后【照常】调用 target.send(...)
  ▼
TaskbarManagerImpl$AllAppsIntentSender.send()  (NexusLauncher 的 Binder 线程)
  │  └─► Executors.TASKBAR_UI_THREAD.execute(Lambda1.run)
  ▼
TaskbarManagerImpl$1$$ExternalSyntheticLambda1.run()  (TASKBAR_UI_THREAD)
  │  └─► taskbarManager = mWeakTaskbarManager.get()      <-- 拿到的是【1 号僵尸管家】！
  │  └─► taskbarManager.toggleAllAppsSearch()
  ▼
TaskbarManagerImpl.toggleAllAppsSearch()
  │  1. if (!mDeviceUnlocked) return;                    <-- true（通过）
  │  2. disp = mSystemUiProxy.getFocusState().getFocusedDisplayId();   <-- 0（正确！）
  │  3. ctx  = mResources.getDisplayResource(0).taskbar; <-- SparseArray.get(0) 返回 NULL（mSize=0, closed=true！）
  │  4. if (mActivityInteractor instanceof LauncherInteractor) ...     <-- NULL -> FALSE！
  └─► 静默 return（永远走不到 TaskbarAllAppsController.toggle()）
```

对比之下，**鼠标点击任务栏应用抽屉按钮**直接走在 **2 号在职管家** 进程对象内：
```text
TaskbarViewCallbacks.onClick() -> 在职 TaskbarActivityContext -> uiController.toggleAllApps(true)
  -> TaskbarAllAppsController.toggle(true) -> show(true, true) -> TaskbarOverlayController.requestWindow()  [秒开！]
```

### 3.2 反编译出来的精确源码缺陷（`AllAppsActionManager`）

直接对系统自带的 `NexusLauncherRelease.apk` 进行 JADX 反编译，问题代码一目了然：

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
        // 缺陷 1：注册动作被丢到后台线程 bgExecutor 异步执行
        this.bgExecutor.execute(() -> {
            AccessibilityManager am = context.getSystemService(AccessibilityManager.class);
            if (am == null) return;
            if (!shouldRegister) {
                am.unregisterSystemAction(14);
                quickstepKeyGestureEventsManager.unregisterAllAppsKeyGestureEvent();
            } else {
                // 缺陷 2：真正注册前没有任何 isDestroyed 校验！
                PendingIntent pi = new PendingIntent((IIntentSender) allAppsIntentSenderProvider.get());
                am.registerSystemAction(new RemoteAction(..., pi), 14);
                quickstepKeyGestureEventsManager.registerAllAppsKeyGestureEvent(pi);
            }
        });
    }
}

public final void onDestroy() {
    synchronized (this) {
        // 缺陷 3：仅把 isActionRegistered 置为 false，没有设置 isDestroyed = true 锁死后续更新！
        this.isActionRegistered = false;
        // 缺陷 4：反注册在主线程同步执行，未与 bgExecutor 上的异步注册串行化！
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

以及 `TaskbarManagerImpl.toggleAllAppsSearch()` 的反编译逻辑：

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
            // 投递到主线程打开 AllApps
        }
    }
}
```

### 3.3 零侵入现场取证（CPU 寄存器快照 + ART 堆内存对照）

全程零代码注入，仅通过内核级采样工具 `simpleperf record --call-graph dwarf --no-unwind` 采样 `TASKBAR_UI_THREAD`（`tid 2316`），并配合纯只读 `process_vm_readv` 检查运行中的 `NexusLauncher`（`pid 2293`）ART 堆内存：

1. **线程唤醒对照实验（连续触发 20 次 `cmd accessibility call-system-action 14`）**：
   - `binder:2293_1` 上下文切换次数：**精准 `+20`**
   - `TASKBAR_UI_THREAD`（`tid 2316`）上下文切换次数：**`+23`**（`+20` 次执行 + 后台心跳）
   - `main` 主线程（`tid 2293`）与 `RenderThread`：**`0`**

2. **现场捕获到的 `TaskbarManagerImpl.toggleAllAppsSearch()` 真实 x86_64 寄存器**：
   - `+0x60` 处（刚执行完 `mov edx, [rax+0xc]` 读取 `FocusState.focusedDisplayId`）：
     - `rsi`（`this` = `TaskbarManagerImpl`）：`0x02023358`
     - `rax`（`mSystemUiProxy.mFocusState`）：`0x02032140`
     - `rdx`（`focusedDisplayId`）：**`0x00000000`**（确实是主屏 `0`）
   - `+0x7f` 处（刚调用完 `SparseArray.get(0)` 返回）：
     - `r13`（`this` = `TaskbarManagerImpl`）：`0x02023358`
     - `rbp`（`this.mResources` = `DisplayModel`）：`0x02025678`
     - `r12`（`displayResourceArray` = `SparseArray`）：`0x020256a0`
     - `rax`（`SparseArray.get(0)` 返回值）：**`0x00000000`（`null`！）**
     - `r8 / r9 / r10`（二分查找结果）：**`0xffffffff`（`-1`，表里压根没有 key `0`）**
   - `+0xd2` 处（检查 `mActivityInteractor instanceof LauncherInteractor`）：判断为 `false`，直接静默 `return`（`+0x1e5` 的 `toggleAllApps(true)` 分支采样数为 `0`）。

3. **同进程内双实例实时堆内存对照表（`pid 2293`）**：

| 对象 / 字段 | 1 号僵尸实例（`0x02023358`） | 2 号在职实例（`0x020ca258`） |
|---|---|---|
| `mActivityInteractor`（`+0x08`） | `0x00000000`（`null`） | `0x0266dec8`（`LauncherInteractor`） |
| `mResources`（`DisplayModel`） | `0x02025678`（**`closed=true`**） | `0x020ca3b0`（`closed=false`） |
| `SparseArray.mSize`（`+0x10`） | **`0`**（已清空！） | **`1`**（装着主屏 Display 0 任务栏） |
| `AllAppsActionManager` | `0x0207c378`（`onSettingsChangeSafeCloseable = null`，证明 **`onDestroy()` 早已执行过**，但 `isActionRegistered` 又变成了 `true`！） | `0x02093358`（`onSettingsChangeSafeCloseable = 0x020933a0`，`isActionRegistered = true`） |
| `AllAppsIntentSender` | **`0x0202e420`**（`mWeakTaskbarManager` -> `0x02023358`） | **`0x0202e570`**（`mWeakTaskbarManager = null`，**开机 21 小时一次没被调用过！**） |
| 是否挂在全局单例 `QuickstepKeyGestureEventsManager`（`0x0207b7b8`） | **是 —— `PendingIntent @ 0x0202e5d8` -> `0x0202e420`** | **否（被僵尸 1 号顶掉了！）** |

更绝的是，这三个对象的堆内存分配地址把竞态先后顺序拍成了“行车记录仪”：
1. `0x0202e420` —— 先分配了 `AllAppsIntentSender #1`；
2. `0x0202e570` —— 重连后分配了 `AllAppsIntentSender #2`；
3. `0x0202e5d8` —— **最后**分配的 `PendingIntent`（地址比 `#2` 还晚！）竟然包的是旧的 `AllAppsIntentSender #1`，把全局单例 `QuickstepKeyGestureEventsManager` 和系统 14 号动作硬生生覆盖回了 1 号僵尸！

4. **温和重启桌面一次后的实测验证（`kill 2293` -> 新进程 `pid 22326`）**：
   - 只读扫描新进程堆内存：`TaskbarManagerImpl` 实例数变为 **`1`**（`closed=false`, `mSize=1`）。
   - `dumpsys input` 确认 `mKeyGestureHandlerRecords` 已重新绑定到新 PID。
   - 按物理 **Win 键** 立刻恢复丝滑打开/关闭应用抽屉！

---

## 4. 修复与使用指南

### 方案 A — 立竿见影的手动临时恢复（无需重启电脑）

**有 Root 权限**：
```sh
# 查出当前桌面用户的 TouchInteractionService 所在 PID（HSUM 为 user=10，普通机型为 user=0）
dumpsys activity service TouchInteractionService | grep "SERVICE com.google.android.apps.nexuslauncher"
# 只杀掉这个 PID（SystemUI 会在 1 秒内自动重拉干净的 NexusLauncher）
kill <PID>
```

**无 Root（通过 ADB）**：
```sh
# 若非 HSUM 多用户机型，把 10 改为 0
adb shell am force-stop --user 10 com.google.android.apps.nexuslauncher
```
*（不会关闭你当前开着的任何应用窗口或终端，只会短暂闪一下任务栏与壁纸约 0.5 秒。）*

---

### 方案 B — 通用开机自动自愈脚本（Magisk / KernelSU / SukiSU / APatch）

直接把 [`scripts/fix-winkey-allapps.sh`](scripts/fix-winkey-allapps.sh) 放到 `/data/adb/service.d/`：

```sh
cp scripts/fix-winkey-allapps.sh /data/adb/service.d/99-fix-winkey-allapps.sh
chmod 0755 /data/adb/service.d/99-fix-winkey-allapps.sh
# 立刻手动测试一次（幂等安全）：
/system/bin/sh /data/adb/service.d/99-fix-winkey-allapps.sh
```

**脚本安全设计亮点**：
- **双模防卡开机**：
  - 开机早期如果还没解锁桌面，主脚本不到 1 秒内派生一个彻底脱离会话的**一次性后台等待器**（`setsid ... --worker`，带单例 PID 锁）并立刻 `exit 0`（绝不触发超时/卡开机）；等用户完全解锁（`mDeviceUnlocked=true`、`isUserUnlocked=true`、`isActionRegistered=true`、`Taskbar at display 0:`）后再静候 4 秒让早期重连结束，温和重拉一次桌面并校验 `mKeyGestureHandlerRecords`，写完标记就**自动退出**（零常驻、零耗电）。
  - 如果桌面已经解锁，则前台 2~6 秒内同步完成修复与校验。
- **严格幂等不闪屏**：修复成功后会在内存 `/dev/.gbos-winkey-allapps.done` 记录干净的 PID；重复执行脚本时若该 PID 仍存活且手势绑定健康，直接跳过重启、零闪屏（如需强制重修可带 `FORCE=1` 运行）。
- **精准识别多用户**：自动探测当前前台桌面用户（同时兼容 HSUM User 10+ 与传统 User 0），`kill` 前二次校验 `/proc/<pid>/cmdline`，绝不误伤其他进程。

---

### 方案 C — 打包成标准 Root 模块 ZIP 一键刷入

可直接前往 [Releases](https://github.com/TangYani2024/Android17-GooglebookOS-WinKey-AllApps-Fix/releases) 下载已打包好的 `googlebookos-winkey-allapps-fix-v1.0.0.zip` 刷入，也可以在本地一键打包（支持 Magisk / KernelSU / SukiSU / APatch 管理器）：

```bash
chmod +x build-module.sh
./build-module.sh
# 生成模块刷机包：googlebookos-winkey-allapps-fix-v1.0.0.zip
```

---

### 方案 D — `kled-hotscripts`（热生效开机脚本管家）

如果你正在使用 `kled-hotscripts`：

```sh
cp scripts/50-fix-winkey-allapps.kled-hotscript.sh /data/adb/kled-scripts/50-fix-winkey-allapps.sh
chmod 0755 /data/adb/kled-scripts/50-fix-winkey-allapps.sh
hotscript run 50-fix-winkey-allapps.sh
```

---

## 5. 读者自查：如何确认自己遇到的是同一个 Bug？

在设备上运行以下只读诊断命令即可一眼确认：

```sh
# 1. 确认按 Win 键确实被系统识别为 KEY_GESTURE_TYPE_ALL_APPS
dumpsys input | grep -A 15 "Last handled KeyGestureEvents"

# 2. 确认 NexusLauncher 已经在 KeyGestureHandlerRecords 里
dumpsys input | grep "mKeyGestureHandlerRecords"

# 3. 确认 TouchInteractionService 报告 isActionRegistered=true 且主屏 Taskbar 存在
dumpsys activity service TouchInteractionService | grep -E "SERVICE |mDeviceUnlocked|isActionRegistered|Taskbar at display|mFocusState="

# 4. 直接调用 14 号系统动作并观察 logcat
cmd accessibility call-system-action 14
logcat -d -t 30 | grep -E "Can't use null intent|TaskbarOverlayController|TaskbarAllAppsController"
# 典型特征：能看到 "Can't use null intent with direct IIntentSender call"，
# 但完全没有任何 TaskbarOverlayController / TaskbarAllAppsController 日志。

# 5. 验证直接拉起 ALL_APPS Intent 是好的（证明应用抽屉界面本身完好无损）
am start --user 10 -a android.intent.action.ALL_APPS
```

---

## 6. 给谷歌上游 / AOSP Launcher3 编译者的根治建议

修改 `packages/apps/Launcher3/quickstep/src/com/android/quickstep/AllAppsActionManager.kt`：

1. 新增 `private var isDestroyed: Boolean = false` 标志，在 `synchronized (this)` 内拦截所有销毁后的 `updateSystemAction()` 调用，并在 `bgExecutor` 的 lambda 内部真正注册前再二次校验 `isDestroyed`。
2. 将 `onDestroy()` 中的 `unregisterSystemAction(GLOBAL_ACTION_ACCESSIBILITY_ALL_APPS)` 与 `unregisterAllAppsKeyGestureEvent()` 投递到与注册**同一条串行 `bgExecutor`**，彻底消除同步反注册与异步注册之间的竞态乱序。
3. 改用标准 `PendingIntent` 或传入非空 `Intent`，顺手消除 Android 17 上 `ActivityManager: Can't use null intent with direct IIntentSender call` 的无意义 `Slog.wtf` 刷屏。
4. 在 `TouchInteractionHandler` 销毁时释放强引用，让旧 `TaskbarManagerImpl` 能真正被 GC 回收，而不是长期驻留内存成为僵尸。

---

## 仓库目录结构

```text
.
├── README.md                                        # 英文完整技术分析与使用指南
├── README_zh.md                                     # 中文完整技术分析与使用指南
├── LICENSE                                          # MIT 开源协议
├── build-module.sh                                  # 一键打包 Magisk/KSU/SukiSU/APatch 模块 ZIP
├── module/
│   ├── module.prop
│   └── service.sh
└── scripts/
    ├── fix-winkey-allapps.sh                        # 通用开机自愈脚本（service.d / 模块）
    └── 50-fix-winkey-allapps.kled-hotscript.sh      # kled-hotscripts 专用版本
```

## 开源协议

MIT License — 详见 [LICENSE](LICENSE)。
