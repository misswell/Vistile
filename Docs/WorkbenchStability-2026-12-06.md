# 工作台稳定性：刚出现就退出 / A-B 来回翻（2026-12-06）

对象：`/Applications/Vistile.app` 0.1.50 的真机日志（`log show --last 2d --predicate 'subsystem == "com.misswell.Vistile"'`）。
症状：**第一次**创建工作台，界面刚显示就整场退出；之后进入工作台时主区窗口在 A/B 之间来回翻。

---

## 1. 证据

```
22:19:34.882  [直入] 开始 pid=1874
22:19:35.453  [直入] 前台窗口读不到或为 sheet（pid=1874，含一次重试）
22:19:50.009  [直入] 开始 pid=2296
22:19:50.105  [直入] 目标确认 2296:…:148，发起总览会话
22:19:50.153  [过渡] 播放 总览→L 型：1 张卡片，240ms
22:19:51.665  [hint/隐藏态] 可能的问题：当前窗口暂时无法可靠识别…
22:19:54.758  [直入] 开始 pid=2296
22:19:54.843  [过渡] 播放 总览→L 型：1 张卡片，240ms
22:19:59.455  [过渡] 播放 L 型内交换：1 张卡片，180ms
22:20:00.816  [过渡] 播放 L 型内交换：1 张卡片，180ms
22:20:01.917  [过渡] 播放 L 型内交换：1 张卡片，180ms
22:20:02.819  [过渡] 播放 L 型内交换：1 张卡片，180ms
22:20:03.529  [过渡] 播放 L 型内交换：1 张卡片，180ms
```

两条独立缺陷，症状不同、根因不同。

## 2. 缺陷 A：工作台刚出现就整场退出

### 链路

1. 进入工作台时执行器把目标应用带到前台（`WorkbenchSwitchCoordinator.confirmActivation` → `FocusCoordinator.activateAndRaise`）。
2. 系统发出 `NSWorkspace.didActivateApplicationNotification`，pid 等于受控目标。
3. `AppCoordinator` 走 `verifyControlledWindowIsFrontmost`，而它第一句是
   `if canFollowWorkbenchFocus { requestWorkbenchFocusFollow() }`（`App/AppCoordinator.swift:2458`）——
   过渡期间 `canFollowWorkbenchFocus` 恒为真，于是**我们自己的激活被当成"可能有用户意图"**，转入焦点跟随。
4. 跟随等 400ms 稳定窗后开始读前台窗口。此刻正是 AX 写入刚落地、目标应用还在冷启动的窗口，
   `catalog.record(forAXElement:)` 按旧句柄表查不到 → 返回 nil。
5. 6 次尝试（每次 120ms）全部落空，末尾发 `workbenchFocusUnavailable`。
6. `WorkbenchReducer` 对该事件的处理是 `exitToHidden` —— **整场退出**，并提示"当前窗口暂时无法可靠识别"。

首次进入最明显，因为应用是冷的、AX 端口首次往返最慢；第二次进同一个应用时句柄已在缓存里，所以"第二次就好了"。

### 为什么原来的守卫没挡住

`verifyControlledWindowIsFrontmost` 里有 `guard modeTransition == .idle, !mainSwitch.isBusy`，
但那段守卫**在 `canFollowWorkbenchFocus` 分支之后**——过渡在途时根本走不到守卫，直接转跟随。
注释里写着"过渡/交换在途时不插话"，实现顺序却反了。

### 修法（三处，逐层收窄）

| 层 | 改动 | 文件 |
| --- | --- | --- |
| 入口 | 过渡在途时 `verifyControlledWindowIsFrontmost` 直接返回，交给执行器的写入读回判定 | `App/AppCoordinator.swift:2479` |
| 判据 | `workbenchFocusUnavailable` 不再无条件整场退出：只有"被关掉的主窗口还在等替补"这种未了义务才收口，其余只提示、会话保留 | `Domain/WorkbenchReducer.swift:29` |
| 阶梯 | 读不到句柄时在第 3/第 6 次尝试各补一轮 `refreshAndWait`；只有"确实换到另一个进程、且它整段阶梯里一直在前台"才允许收口；前台仍是受控进程时一律保持 | `App/AppCoordinator.swift:726` |

## 3. 缺陷 B：A/B 来回翻

### 链路

工作台里主区是 A、轨道上有 B。跟随 B 会激活 B；激活 B 产生新的焦点通知；如果通知里报的是 A（同进程兄弟窗口在冷启动时常见），又会跟随 A —— 每次 180ms 的交换叠起来就是日志里那 5 次。

根因与 A 同源：**我们自己造成的激活回声被当成用户意图**，只是 A 表现为"退出"，B 表现为"来回翻"。

### 修法

新增 `Packages/VistileCore/Sources/VistileCore/Domain/FocusFollowGuard.swift`，把准入判据做成可单测的纯逻辑：

- `echoWindow = 1.0s`：我们自己发出过激活之后这段时间内的焦点通知是回声；
- `cooldown = 0.9s`：连续两次跟随之间的最小间隔，A/B 互抢的护栏；
- 回声优先于冷却；时钟倒退按"刚发生"处理（宁可少跟一次）。

宿主侧只在真正发出激活时打点（`FocusCoordinator.onSelfActivation` → `AppCoordinator.noteSelfActivation()`），
`requestWorkbenchFocusFollow()` 开头过一次判据，命中就记日志并返回。

## 4. 回归

| 项 | 结果 |
| --- | --- |
| 应用目标构建 | `** BUILD SUCCEEDED **` |
| 核心包 | swift-testing **166 项 / 17 suites**、XCTest **144 项**，0 失败 |
| 宿主 | **367 项执行、1 项跳过、0 失败**（`** TEST SUCCEEDED **`） |
| 新增用例 | 7 条 `FocusFollowGuardTests`（回声窗、冷却窗、优先级、时钟倒退）+ 改写 2 条 `WorkbenchFocusTests`（读不到保留会话 / 有未了替补义务才退出） |

## 5. 未验证的部分

真机验收没跑：这两条修复的判据来自真机日志，但修复后的行为只能在真机复现一次"第一次创建工作台"才算数。
桌面锁定条件下跑不了探针，因此本轮结论只覆盖"代码与替身回归"。
