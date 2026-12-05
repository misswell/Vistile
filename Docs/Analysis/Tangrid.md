# Tangrid 实现剖析（REA 流程）与 Vistile 可借鉴清单

对象：`/Applications/Tangrid.app` 1.8.0（`com.wrapper.Tangrid`，Developer ID `XIAO PING PAN`，universal arm64+x86_64，`Contents/MacOS/Tangrid` 28,670,000 字节）。
目的：用 REA 把 Tangrid 的窗口管理层拆到"机制级"，逐条对照 Vistile 长期没处理好的缺陷，给出插入点与验收方式。
本文只写**已取得的证据**与**明确的空白**，不写推测。

---

## 1. 分析方法与命令（可复现）

```bash
# 1) 引擎体检：doctor 默认指向 jdk-11，Ghidra 要求 64-bit full JDK 21+
rea doctor --json
export JAVA_HOME=/opt/homebrew/opt/openjdk@24/libexec/openjdk.jdk/Contents/Home   # 24.0.2 通过
rea doctor --provider ghidra --json          # healthy: true

# 2) 直接 analyze .app 会被拒：Ghidra v1 不能对 universal Mach-O 限定架构
rea analyze /Applications/Tangrid.app --json  # code=provider_unavailable → architecture_unsupported

# 3) 因此先 thin 出 arm64 切片
lipo -thin arm64 -output /tmp/tangrid-re/Tangrid-arm64 /Applications/Tangrid.app/Contents/MacOS/Tangrid
# 13,842,480 B, sha256 aa0298ecb30ff8841a6898eff459dff55e3840029f3ef3aba61b03517ecf1b44

# 4) 默认启动预算 330s 不够导入 13MB Swift 二进制；放大到 3,000,000ms 后一次成功
REA_GHIDRA_STARTUP_TIMEOUT_MS=3000000 rea analyze /tmp/tangrid-re/Tangrid-arm64 \
  --provider ghidra --snapshot /tmp/tangrid-re/ghidra.snapshot.json --json > tangrid-ghidra-arm64-v2.json

# 5) 不需要引擎的部分直接跑（快、且能拿到完整元数据）
rea inspect-macho          /Applications/Tangrid.app/Contents/MacOS/Tangrid --json
rea inspect-signature      /Applications/Tangrid.app --json
rea inspect-plist          /Applications/Tangrid.app --relative-path Contents/Info.plist --json
rea inspect-native-dispatch-metadata /Applications/Tangrid.app --json    # 4.3MB：479 个 ObjC 类 / 1104 个 ivar / 704 个 dispatch 实现

# 6) 与引擎结果交叉：nm / strings / otool
nm -arch arm64 /Applications/Tangrid.app/Contents/MacOS/Tangrid | wc -l        # 4309
nm -arch arm64 -u … | wc -l                                                    # 4253 未定义
otool -L -arch arm64 … | grep -v '系统框架'
strings -a -arch arm64 … > tangrid-strings-arm64.txt                            # 50,857 行
```

产出全部落在 `Docs/Analysis/Tangrid/`：

| 文件 | 内容 |
| --- | --- |
| `tangrid-macho.json` (932KB) | 段/加载命令/符号/架构事实 |
| `tangrid-signature.json` | 签名、CDHash、权限位 |
| `tangrid-info-plist.json` | bundle 元数据（含 `NSAppleEventsUsageDescription`、`NSAllowsArbitraryLoads`） |
| `tangrid-dispatch-metadata.json` (4.3MB) | ObjC 类/Swift 类型/ivar 偏移 |
| `tangrid-ghidra-arm64-v2.json` | Ghidra 12.1.4 导入 + auto-analysis 完成后的 program 概览 |
| `tangrid-strings-arm64.txt` | 全量字符串（源码文件名、日志点、私有 API 名的主要来源） |
| `tangrid-swift-types.txt` | 480 个 mangled Swift 类型 |
| `tangrid-undefined-symbols.txt` | 4253 个外部符号 |

**空白（如实记录）**：Ghidra 把全部过程命名为 `FUN_<addr>`（43,887 个），Swift 符号未 demangle；字符串字面量走 Swift 的 relative-pointer 元数据，`rea xrefs 0x100a7bba0` 回空数组，因此**没有取得函数级伪代码**。数值型默认值（`requiredStableTicks`、`minimumStableDuration`、`maximumWindowServerWait` 等的具体毫秒）存在 init 内联常量里，需要 Hopper/IDA 的 Swift demangle 或运行期采样才能读出。本文所有 Tangrid 结论都来自：类型名、ivar 布局、日志字符串、链接符号、私有 API 名单。

---

## 2. 包与集成事实

- Mach-O：universal（x86_64 + arm64），`flags=0x10000(runtime)`，`VersionSDK=1769984` → SDK macosx27.2，`LSMinimumSystemVersion 14.0`。
- entitlements：`com.apple.security.automation.apple-events`、`keychain-access-groups`。**没有** `com.apple.security.app-sandbox` → 可读写 `~/Library`、可 dlopen 私有框架。
- 第三方：`MediaRemoteAdapter`、`Sparkle`（2.10.0）、`Sentry`（含 `SentryANRTracker`、`SentryReplay`）、`PostHog`（session replay）、`Permiso`（权限引导）、`KeyboardShortcuts`、`CocoaLumberjack`。
- 有 `Contents/CLI` 与 `TangridCLI/TangridIPC` 两个模块：socket 走 `/tmp/tangrid-cli-*`、`/tmp/tangrid-ipc-*`，带 `incompatibleVersion` / `messageTooLarge` / `already_listening` 错误码与版本协商。
- 私有 API 两条路线并存：
  1. **直接链接 CoreGraphics 的 CGS 符号**（不是 dlopen）：`_CGSCopyWindowsWithOptionsAndTags`、`_CGSSetWindowTags`、`_CGSGetSymbolicHotKeyValue`、`_CGSCopyManagedDisplaySpaces`、`_CGSGetActiveSpace`、`_CGSMainConnectionID`、`_CGSCopyActiveMenuBarDisplayIdentifier`、`_CGSIsSymbolicHotKeyEnabled`。
  2. **SkyLight 运行时加载**：字符串 `/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight` + `Failed to load SkyLight.framework`，并配一张 `SLS* / CGS*` **成对符号表**（源码里 159 处 `SLS|CGS`），例如 `SLSCopyWindowsWithOptionsAndTags`↔`CGSCopyWindowsWithOptionsAndTags`、`SLSRegisterNotifyProc`↔`CGSRegisterNotifyProc`、`SLSWindowSetShadowProperties`↔`CGSWindowSetShadowProperties`、`SLSGetWindowBounds`↔`CGSGetWindowBounds`。即"能拿 SL 前缀就用，不行回落到 CG 名"。
- 桌面/空间操作用 `SLSAsynchronousBridgedWindowManagementOperation` + `SLSBridgedSpaceCreateOperation` / `SLSBridgedSpaceDestroyOperation` / `SLSBridgedMoveWindowsToManagedSpaceOperation` / `SLSBridgedMoveManagedSpaceToDisplayIndexOperation`（异步桥接，不是同步改 space）。

---

## 3. 模块地图（185 个 Swift 源文件名 / 23 个模块）

| 模块 | 文件数 | 职责（据类型名与日志点） |
| --- | --- | --- |
| `WMFlow` | 35 | 布局/拖拽流：`FlowController`、`FlowTabGroupDragCoordinator`、`FlowTabWindowStateObject`、`FlowVirtualDesktop`、`WindowSlot`、`FlowSeamCandidateResolver` |
| `Tangrid` | 27 | App 层：`AppDelegate`、`DockMonitor`、`WindowSwitcherManager`、`VirtualDesktopController`、`PreviewWindowCaptureCoordinator` |
| `Utils` | 25 | `HungarianSolver`、`SerialTaskQueue`、`AsyncSerialQueue`、`GenerationTaskScheduler`、`Debouncer`、`SingleInstanceCoordinator`、`LicenseKeyTextField` |
| `AXLiveWindow` | 18 | AX 实时窗口层（本文重点）：`AXLiveWindowManager`、`AXProcessSession`、`AXProcessEventSource`、`SLSWindowEventSource`、`AXWindowSemanticEventReducer`、`AXWindowCreationGate`、`AXWindowProgrammaticUpdateState`、`WindowFocusTracker`、`MouseInteractionReducer` |
| `WindowTools` | 16 | 系统事实层：`WindowManagementReadiness`、`ScreenSpaceStateObserver`、`MissionControlObserver(27/Legacy)`、`WakeEventPublisher`、`SleepEventPublisher`、`WakeDisplayReconfigurationMonitor`、`DisplayConnectionMonitor`、`SCShareableContentManager`、`LayoutCacheManager`、`WorkerThreadManager`、`SkyLightDesktopSpaceBridge`、`AXWindowBruteForceResolver`、`WindowCapturer` |
| `WMCore` | 12 | `BSPTree+Rebuild`、`SnapshotWindowTransitionManager`、`ModifierEventMonitor`、`ScreenVirtualDesktopAdaptar`、`WindowCandidateZoneController`、`OverlayBorderTipManager` |
| `WMSnap` | 10 | `SnapController`、`SnapVirtualDesktop`、`SnapScreenEdgeDragController` |
| `SpaceSwitcher` / `SpaceIndicator` | 7 / 2 | 空间切换浮层与编号指示 |
| `TangridCLI` / `TangridIPC` | 6 / 4 | 外部控制与进程内 IPC |
| `CoreSupport` | 2 | `WorkerThread`、`BudgetedLogFileManager`、`UserDefaultsDataSyncer`、`GenerationTaskScheduler` |

分层读法：`WindowTools` = 系统事实（就绪、空间、唤醒、捕获、worker）→ `AXLiveWindow` = 把事实变成"窗口对象 + 语义事件"→ `WMCore`/`WMFlow`/`WMSnap` = 布局与拖拽 → `Tangrid` = 产品编排。Vistile 的对应分层是 `Discovery` / `Capture` / `Presentation` / `Packages/VistileCore`，形状相近，差别集中在 `WindowTools` 那一层：**Vistile 没有"系统事实层"**。

---

## 4. 七个可复用的机制

### M1 窗口服务器就绪门禁 `WindowManagementReadiness`

证据（类型 + ivar + 字符串）：

- ivar：`lock`、`subject`、`displayReadinessSubject`、`sessionReadinessSubject`、`readinessGateSubject`、`nextStableState`、`cancellables`。
- 初始化形参（字符串里直接可见，说明是公开的注入点）：`init(initialScreenReady:initialSessionReady:wakeEvents:sleepEvents:screenParameterEvents:sessionReadinessEvents:displayReconfigurationEvents:currentwindowManagementReadiness:evaluatesInitialwindowManagementReadiness:tickPublisher:now:maximumWindowServerWait:isWindowServerStable:)`。
- 状态枚举 `WMReadinessState` / `WindowManagementAXWindowState`；快照 `WakeDisplayReadinessSnapshot`、`WakeDisplayHardwareReadinessSnapshot`、`WakeDisplaySpaceReadinessSnapshot`，各带 `stableReadyTickCount`、`stableReadyBeganAt`、`settleBeganAt`、`timedOut`、`isSettled`、`unresolvedDisplayIdentifiers`。
- 稳定判据参数（`WakeEventPublisher` 形参）：`settleCheckInterval`、`requiredStableTicks`、`minimumStableDuration`、`maximumDisplaySettleWait`。
- 失败降级有明文：`WindowServer settle timed out; proceeding as ready`、`Wake display hardware readiness timed out`、`Wake display space readiness timed out`。

语义：**"就绪"是一个可观测状态，不是布尔权限**。三路 subject（显示硬件 / 会话 / 空间）各自喂入，合并成 `readinessGateSubject`；只有连续 N 个 tick 稳定且持续超过最短时长，才判 ready；超过最大等待时间则以"降级为 ready"继续，但打日志。窗口管理器在 ready 之前不采样、不写入。

### M2 Space / Mission Control 观察器 `ScreenSpaceStateObserver`

- ivar：`isMissionControlActive`、`isMissionControlExitResolving`、`hasPendingMissionControlSpaceChange`、`hasPublishedMissionControlExitSpaceChange`、`missionControlEntryStatesByDisplayIdentifier`、`refreshTask`、`refreshPolicy`（32 字节结构：`sampleInterval`、`requiredStableSamples`、`maximumSamples`、`publish`、`deferUntilMissionControlExit`）。
- 日志点：`ScreenSpaceStateObserver.missionControlEnter. entryStates:`、`.missionControlExitRefresh.start / .sample / .resolved`、`handleActiveSpaceDidChange()`。
- Mission Control 入口来自两条：Dock 的 AX（`AXExposeShowAllWindows` / `AXExposeExit` 通知，`MissionControlObserverLegacy`）与 WindowServer 的 Exposé 事件（`MissionControlObserver27` 通过 SkyLight `SLSRegisterNotifyProc`，失败时回退 Dock AX，再失败才降级）。
- 关键差异：**Mission Control 期间不发布空间变化**（`deferUntilMissionControlExit`），退出后用 `requiredStableSamples` 次采样确认空间已落定才 publish；`handleActiveSpaceDidChange()` 只记 pending，不立刻广播。

### M3 语义事件归约 + 创建闸门 `AXWindowSemanticEventReducer` / `AXWindowCreationGate`

- 语义事件枚举（`AXWindow` 上的 `WindowAttributes` 区域）：`windowCreated / windowTabChanged / windowResized / windowMoved / windowMiniaturized / windowDeminiaturized / windowEnterFullScreen / windowExitFullScreen / windowWillDestroyed / windowDestroyed / windowFocused / windowEndMoving / windowEndResizing / appHide / appUnhide`，另有 `appUnhideWindowIDsAwaitingOrderedIn`。
- `AXWindowCreationGate` 只有 1 个 ivar：`inFlightWindowIDs`、内部类型 `Claim`；日志 `Rejected AXWindow creation due to missing pid` / `due to mismatched root pid` / `AXUIElement rebuilt` / `tryCreateNewWindow(_:source:)`。即**同一 windowID 的创建只允许一个 owner**，来源要过 `shouldOwnAXUIElement(_:windowID:source:)`。
- 创建来源是枚举 `AXWindowCreationOrigin`（`lifecycle-created`、`slsCreate(_:pid:observedAt:)`、`axCreated(_:origin:)`），三路来源收敛到同一个闸门。
- 事件源不止轮询：`SLSWindowEventSource` 订阅 `SLSRequestNotificationsForWindows`，收到就 `slsCreate/slsDestroy`；AX 侧 `AXProcessEventSource` 订阅 8+ 类通知，注册失败会 `createObserver(pid:...)` 失败 → `notification registration degraded` → `scheduleRetry(reason:lifecycleToken:)`，并且 `requiredObserveEvents` 缺失会单独记录。
- 归约产物：`AXWindowSemanticEventReducer.reduce(windowID:event:)` + `MouseInteractionReducer`（"mouse interaction handoff"）+ `AXWindowTabChangeReducer`。

### M4 写入令牌与三态结算 `AXWindowProgrammaticUpdateState` / `AXWindow+SetAxFrame`

- ivar：`programmaticUpdateState`（内部 `tokens` 字典），类型 `AXWindowProgrammaticUpdateToken`；另有 `_startMoveOrResizeAttributes`、`_fullScreenSpaceTransitionResizeSuppressionUntil`、`_lastValidAttributes`、`_attributes`。
- 三态类型是显式的：`AXWindowSetFrameReason`、`AXWindowSetFrameError`、`AXWindowSetFrameSettling`（含 `isSettling`），以及 `AXIntrinsicClamp` / `AXIntrinsicRepair`（日志 `repairInstricSizeAfterManualResize()`）。
- 动作语义是"动作 + 等变化"：`performActionAndWait(timeout:isChanged:action:)`，以及 `privateSafelySetAxFrameAndWait(_:in:testInstrictSize:)`。**写完不是立刻读回判死，而是等 `isChanged` 在 timeout 内成立**。
- 取消/抑制是时间戳而不是布尔：`_fullScreenSpaceTransitionResizeSuppressionUntil`、日志 `isExitingFullScreenSpaceTransitionResize suppressed`。

### M5 按 PID 的 worker 队列 `WorkerThreadManager`

- ivar：`workers`、`rootPIDCache`、`lock`、`workerTerminationObservers`、`cachedPIDTerminationObservers`。
- 日志：`[WorkerManager] Created worker for PID: `、`[WorkerManager] Stopping and removing worker for PID: `、`[WorkerThread] Deinit`、`enqueueAndWaitThrowing(id:delay:file:line:work:)`。
- 配套：`SerialTaskQueue`、`AsyncSerialQueue`、`GenerationTaskScheduler`（带 generation 的任务调度）、`Debouncer`、`WorkerThread stopped`。
- 语义：**每个目标进程有自己的串行 worker**，慢应用只堵自己；`rootPIDCache` 把 helper/XPC 的 pid 归到根进程。

### M6 全局最优窗口↔位置匹配 `HungarianSolver`

- 类型：`Utils/HungarianSolver`，无 ivar（`size 16`，纯静态/函数式）。出现位置在布局与候选窗口配对（`WMFlow/WindowSlot`、`FlowSeamCandidateResolver`、`CandidateZone`）。
- 意义：**指派是全局最优，不是逐个贪心**。Vistile 的 `WindowMatcher` 正是贪心（见下）。

### M7 快照过渡 `SnapshotWindowTransitionManager`

- 日志点把整条状态机暴露出来：`prepareBefore.evaluate / skip(reason: eligibility|staleAfterSourceCapture|hiddenOrMinimizedAfterSourceCapture)`、`prepareAfter.evaluate / rebuildViews`、`moveAnimation.start/completionIgnored(activeTokenMismatch)/end`、`container.create/reuseActive/releaseToPool/releaseDrop(reason: poolFull)`、`finishRecord`。
- 语义：过渡用**快照窗口池**（复用 container、`sharedImage` 共享图像层），token 不匹配即丢弃（`activeTokenMismatch`），全程有 `reason:` 的显式拒绝理由，没有"静默不动"的分支。

---

## 5. Vistile 长期没处理好的缺陷 × Tangrid 机制 × 改法

Vistile 侧事实来自本仓代码（行号已核）。Tangrid 侧为上面 M1–M7。

### B1 单次 AX 读超时否决整笔操作（v0.1.47 才补了两次重试）

- 现状：`Discovery/AXWindowResolver.swift:124` 一个全局 `messagingTimeout = 0.35`；`AXWindowResolver.swift:108-113` 全进程共享一条 `AXExecutor.shared` 串行队列；`301/319/332/342` 逐元素设超时。`App/AppCoordinator.swift:457` 注释已自认"真机上 0.35s 不够"。
- 后果：任一忙应用把整条队列拖住（队头阻塞），且交互路径与发现路径共用同一预算。
- Tangrid：M5（按 PID worker）+ M1（就绪之前不采样）+ M4（`performActionAndWait(timeout:isChanged:)` 把"动作后等变化"变成显式等待）。
- 改法：`AXExecutor` 由单例改为 `pid → serial queue` 的 `WorkerPool`（`rootPID` 归一，参考 `rootPIDCache`）；超时分两级：发现 `.discovery` 0.5s、交互 `.interactive` 1.0s；队列优先级保留（`AXWindowResolver.swift:194-199` 已按 priority+sequence 排序）。

### B2 读回晚一拍被当成"写入被拒"（v0.1.42 / v0.1.45）

- 现状：结论判定在 `AXWindowResolver.swift:566-593`：读回不达标 → 错误码非 0 即 `.rejected`，否则 `.unchangedByWrite`；补偿只做"一次重写"（`apply` 的 `:410`、`applyPosition` 在 `WorkbenchSwitchCoordinator.swift:721-735`）。`WindowCatalog.swift:370-371` 把 `settable` 读失败折叠成 `?? false`。
- 后果：异步生效的窗口移动被判失败并整笔回滚；一次 `settable` 读失败把窗口记成"不可移动/不可调整"，进而让 `allowsGeometryControl` 永久为假。
- Tangrid：M4 的 `AXWindowSetFrameSettling` / `SetFrameReason` / `SetFrameError` 三态 + `AXIntrinsicClamp/Repair`。
- 改法：`GeometryOutcome` 增 `settling(until:)`（`Packages/VistileCore/Sources/VistileCore/Recovery/GeometryOutcome.swift`），结论判定把"读回未变但窗口在有界窗内变为目标"归入 settling 而不是 rejected；`settable` 读失败改为三态（`writeable / notWriteable / unreadable`，`AXWindowResolver.swift:546-554` 已有 `GeometryWriteability.unreadable`，但目录侧把它折叠了）。

### B3 后台应用瞬时激活抢走主窗口（v0.1.49 用 400ms 硬等兜住）

- 现状：`App/AppCoordinator.swift:700-757` 焦点跟随稳定窗 400ms + 最多 6×120ms 复读；`FocusCoordinator.swift:23` 写后归因窗 0.6s + `framesClose(tolerance: 2)`。
- 后果：稳定窗是常量，快慢机器两类误判都出现；归因靠时间窗，迟到通知被判成用户操作。
- Tangrid：`WindowFocusTracker`（ivar `focusHistory`、`zOrderWindowIDs`、`zOrderUpdatedAt`、`isRefreshingZOrder`、`maxHistoryLimit`、`zOrderMaxAge`）+ M3 的 `MouseInteractionReducer`（鼠标交互交接点）+ M4 令牌。
- 改法：把"前台是谁"从一次读 + 定时器，改为 **z-order 历史 + 新鲜度上界**：`Discovery/WindowCatalog` 发布时带该显示的 z-order 序列与抓取时刻，判定"切走"要求目标不在最近一次 z-order 的前 N 且历史已过期；归因用令牌表（`beginProgrammaticWrite` 改为写入窗口 id 的 token，`endProgrammaticWrite(token:frame:)` 按 token 匹配），不再用 0.6s 窗。

### B4 过渡完成依赖显示时钟（v0.1.44 修过一次，仍留一个静默洞）

- 现状：`ModeTransitionCoordinator.swift:569-574` 只有 `CADisplayLink` 时钟；`596-606` 有场景 deadline，但 `App/AppCoordinator.swift:1978-1987` 的 `reachedEnd` 只由 `onSceneReachedEnd` 置位，而 `ModeTransitionCoordinator.swift:1013` 在 `displayFacts` 缺失时**静默 return**（不设 token、不设回调）。
- 后果：返回总览路径可能永久停在 `pendingReveal`，总览被 `shouldShow` 压住（`App/AppCoordinator.swift:1503-1509`），没有独立超时。
- Tangrid：M1（就绪门禁）+ M7（快照过渡的 `reason:` 全枚举 + token 不匹配即丢）。
- 改法：`play()` 的失败分支必须回执（`.transitionUnavailable(reason:)`），`pendingReveal` 增独立 deadline；起播前先查 M1 的最小就绪（会话活跃 + 显示 online），未就绪直接走同步 presentation，不进 `pendingReveal`。

### B5 同名多窗口：贪心匹配 + 0.05 歧义阈值

- 现状：`Packages/VistileCore/Sources/VistileCore/Discovery/WindowMatcher.swift:9/27-35`（`geometry 0.62 / title 0.28 / role 0.10`，`acceptScore 0.55`、`ambiguityDelta 0.05`、`frameTolerance 6`、`centerFalloff 48`），`:79-131` 贪心一对一 + `claimedAX`；只有 `.unique` 才允许 AX 写（`WindowRecord.swift:14-18`）。
- 后果：贪心的次优解在"标题撞车 + 几何接近"时直接判 `.ambiguous`，卡片可用但永远点不开；Chrome 那条历史红（`Docs/Compatibility.md` §2）就落在这个边界上。
- Tangrid：M6 `HungarianSolver`。
- 改法：把 `WindowMatcher.match` 的贪心换成指派：以 `-score` 为代价做匈牙利指派，`ambiguityDelta` 改成"最优指派与次优指派的总代价差"；`unmatched` 的窗口仍按今天的规则保留预览。输入不变（仍不看标题做唯一判据），因此既有回归用例语义可保留。

### B6 Space / 唤醒 / 显示器变更没有重绑

- 现状：`Packages/VistileCore/Sources/VistileCore/Domain/SessionReducer.swift:26-30` 对 `.spaceChanged` 只做 `recoverToHidden`；`DiscoveryReason.spaceChanged` 在 `Events.swift:10` 有定义但**全仓无使用点**；`App/AppCoordinator.swift:2582-2587` 的 `didWake` 只 `rebuildDisplayMapping()` + `reconcileTick`，而隐藏态 reconcile 被 `SessionReducer.swift:325` 的 `phase.isVisible` 拦住；`AXObserverHub.swift:74` 订阅挂在主 run loop 的 `.defaultMode`。
- 后果：切 Space / 唤醒后句柄表与观察者集合都不重建；菜单跟踪、滚动跟踪期间 AX 事件全部丢失；`NSWorkspace.screensDidWakeNotification` 未注册。
- Tangrid：M2（Mission Control 期间不发布、退出后稳定采样再发布）+ M1（唤醒后 `settleCheckInterval/requiredStableTicks` 判 ready 再采样）+ `DisplayConnectionMonitor` / `WakeDisplayReconfigurationMonitor`（`com.apple.screenIsLocked` / `screenIsUnlocked` 双通知）。
- 改法：三处小改 —— `SessionReducer.swift:26` 的 `.spaceChanged` 加一次 `startDiscoveryEffect(reason: .spaceChanged)`；`AppCoordinator.swift:2582` 唤醒分支加静置窗后再 `refreshAndWait`，并补 `screensDidWake`；`AXObserverHub.swift:74` 改 `.commonModes`。

### B7 自己的写入被当成用户改动 / 或被丢弃

- 现状：`FocusCoordinator.swift:477-482` 的 `changeSource` 依赖 `writing` 集合 + 0.6s 窗口；`GeometryOperationScheduler.swift:298-308` 的 `cancelOrdinaryWrites` 只做一次清扫，不持有"已取消"状态，之后新入队的普通操作照常准入；`.raiseTarget` 用 `TransitionToken(generation: 0)` 的普通上下文（`App/AppCoordinator.swift:1223-1228`）。
- 后果：取消屏障形同虚设；慢通知被判成 `.user` 并写进用户覆盖，恢复时按错误的原 frame 走。
- Tangrid：M4（`programmaticUpdateState.tokens` 按 token 而非时间窗）+ M3（`appUnhideWindowIDsAwaitingOrderedIn` 这类"待下单的窗口"单独排队）。
- 改法：`GeometryWritePermit` 增"取消代数"，撤销后普通操作需重新绑定新代数才能准入；归因改成 token 表（见 B3）。

### B8 目录与状态机双代次错位 + `transientUnavailable` 无消费者

- 现状：`Discovery/WindowCatalog.swift:278` 每次 build 自增 `generation`；`SessionState.swift:254-263` 另有一套 `catalogGeneration`；`SessionReducer.swift:292` 用等号比较 `generation == record.sessionGeneration` → 只要发生过无请求刷新（`refreshAndWait` 共 6 处），`captureStarted` 判据永不成立，`record.capture` 停在 `.idle`，`newlyCapturable` 每轮重算同一批；`WindowCatalog.swift:60/323-333` 的 `transientUnavailable` **没有任何消费者**（仅定义与组装）；保留分支 `:324-335` 只更新 `sessionGeneration`，旧的 `confidence/axIndex/frame/restriction` 原样保留，而同一轮 `:241` 已换掉 `axEntries`。
- 后果：`axEntry(for:)` 可能按旧索引在新表里取到同 pid 的另一个窗口；身份在目录里已唯一、状态机仍判不可写（最长等一个 2s 周期）。
- Tangrid：M3（单一闸门 `AXWindowCreationGate` + 三路来源收敛到同一 `AXWindow` 对象）+ M7（token 失配才丢，不是"两层各自判定"）。
- 改法：删掉 `WindowCatalog.generation` 自增，目录只回填 `request.generation`；`axEntries` 与 `records` 在同一次 publish 里**成对**重建（不允许保留旧索引）；`transientUnavailable` 接进状态机（卡片显式标"暂时读不到"，禁止用它继续 AX 写入）。

---

## 6. 落地状态（2026-12-05 更新）

本轮已落地 B1 / B6（观察者模式）/ B8，并把 B2 的一半（元素超时绑定）做完；详见
[Stability-2026-12-05.md](../Stability-2026-12-05.md)。

| 缺陷 | 状态 | 落点 |
| --- | --- | --- |
| B1 单次 AX 读超时否决整笔 | **已落地**：按 pid 分道 + 共享道 + 分级超时（发现 0.5s / 交互 1.0s）+ 每个 job 重绑元素超时 | `Discovery/AXWindowResolver.swift` |
| B8 双代次错位 + `transientUnavailable` 无消费者 | **已落地**：带请求的发布采用请求代次；保留记录撤销旧 AX 映射并标 `.transientUnavailable`；`captureStarted` 判据改 `<=` | `Discovery/WindowCatalog.swift`、`Domain/WindowRecord.swift`、`Domain/SessionReducer.swift` |
| B6 观察者事件丢失 | **已落地（观察者部分）**：挂 `.commonModes` 且按同一模式注销。Space/唤醒重绑仍未做 | `Discovery/AXObserverHub.swift` |
| 目录串行读 AX | **已落地**：跨进程扇出读取，按 pid 收齐 | `Discovery/WindowCatalog.swift` |
| B2 settling 三态 / B5 匈牙利指派 / B3 令牌归因 / B7 取消代数 | 未做 | — |

## 7. 落地顺序

**P0（先消掉复现率最高的两类）**

1. `AXExecutor` → 按 PID 的 worker 池 + 两级超时（B1）。文件：`Discovery/AXWindowResolver.swift:98-199`。
2. 就绪维度进准入：`GeometryOperationScheduler.isAdmissible`（`Presentation/GeometryOperationScheduler.swift:269-276`）与 `canStartNewWrite`（`:242-245`）增加 `sessionActive && displayOnline && !asleep`；未就绪返回 `.deferred`（不是 `.rejected`）。
3. 双代次归一 + `transientUnavailable` 消费（B8）。文件：`Discovery/WindowCatalog.swift:231-256/318-342`、`Domain/SessionReducer.swift:292`。

**P1（把"偶尔失败"变成"能解释的失败"）**

4. `GeometryOutcome` 增 `settling` 三态 + `settable` 三态（B2）。
5. `WindowMatcher` 贪心 → 匈牙利指派（B5）。文件：`Packages/VistileCore/Sources/VistileCore/Discovery/WindowMatcher.swift`。
6. 写入令牌表替代 0.6s 归因窗（B3/B7）。文件：`Presentation/FocusCoordinator.swift:472-482`。

**P2（结构性补齐）**

7. Space/Mission Control 静置窗 + 唤醒重绑 + `.commonModes`（B6）。
8. 焦点跟踪改 z-order 历史 + 新鲜度上界（B3 正解）。
9. `play()` 失败回执 + `pendingReveal` 独立 deadline（B4）。

每项都要先加确定性替身用例再改代码（本仓既有接缝：`Tests/HostTests/_HostGeometryFakes.swift`、`WindowCatalog` 的 `CatalogContentSource/CatalogAXSource` 注入、`AXExecutor` 的 `_HostGeometryFakes.swift:435` 计时备注）。验收口径沿用 `Docs/Acceptance.md` §12.3 的"代码与替身回归 ≠ 真机验收"，真机项仍按 §19/§20 单独记录。

---

## 8. 与 Vistile 现状的一处结构性差异（值得记一笔）

Tangrid 有独立"系统事实层"（`WindowTools`：就绪、空间、唤醒、显示连接、worker、捕获），所有上层模块都从这一层拿事实；Vistile 的事实散在 `Discovery/WindowCatalog`、`Presentation/FocusCoordinator`、`App/AppCoordinator` 三处，各自的计时器与阈值互不相知（本仓现有 5 套独立预算：2500ms 执行器、1740ms/440ms 聚焦、2400ms 承载层保持、2840ms 场景限时、110ms 执行延迟）。B1–B8 里有 5 条最终都指向"缺这一层"。

---

## 9. 证据限制

1. 没有函数级伪代码：Ghidra 对 13MB Swift 二进制把 43,887 个过程命名为 `FUN_<addr>`，字符串走 relative-pointer，`xrefs` 回空。
2. 数值默认值未取得：`requiredStableTicks`、`minimumStableDuration`、`maximumWindowServerWait`、`maximumDisplaySettleWait`、`settleCheckInterval`、`zOrderMaxAge`、`maxHistoryLimit` 的**参数名**有证据，**具体值**需要 Hopper/IDA demangle 或运行时 `capture-process`。
3. 私有 API 的实际调用顺序未取得：符号清单与字符串清单可靠，调用点需反汇编。
4. 本文对 Vistile 的判断是"缺陷定位"，不是"修复后的效果"；任何一条改动都要按 §6 的替身用例先红后绿。
