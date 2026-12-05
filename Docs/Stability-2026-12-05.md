# 性能 / 稳定性 / 窗口稳定性 优化（2026-12-05）

本轮只动"事实层"与"准入层"，不改产品交互、不改视觉、不改状态机语义。每一次改动都对应
[Docs/Analysis/Tangrid.md](Analysis/Tangrid.md) 里 Tangrid 的一个机制，并且都有确定性用例先钉住。

改动统计：7 个文件，+337 / −60（新增两份文档与一份测试文件不在其中）。

---

## 1. AX 执行器：按进程分道（性能 + 稳定性）

**问题**：`AXExecutor` 是全局单串行队列，所有进程的跨进程读写排在一条线上。某个应用 AX 端口
无响应时，它那串读取每次都要付一次消息超时，而队列后面还排着**全机其它窗口**的读取与恢复写入——
一个忙应用可以把整轮目录刷新和退出恢复一起拖住（队头阻塞）。

**改动**（`Discovery/AXWindowResolver.swift`）：

- 队列按 `pid` 分成独立的道（`Lane.process(pid)` + `Lane.shared`），道内串行、道间并发；
- 道内取活仍按 `(priority, sequence)`：交互先于发现，单个 job 执行期间不可抢占（原语义保留）；
- 同时在跑的进程道上限 4（`maximumActiveProcessLanes`），多出来的道排队等名额，避免慢应用一多线程数失控；
- **共享道不占这个名额**：写入、恢复、以及拿不到 pid 的调用走共享道，永远不会排在进程道后面；
- 道排空后按名额把场外的道放进来；`queuedJobCount` 改为各道排队之和。

**代价与边界**：`AXExecutor` 从"全序"变成"每进程全序、进程间并发"。生产路径的并发上限是
`进程道 4 + 共享道 1`；共享道的语义与以前完全一致，因此几何写入的串行性没有变化。

## 2. 消息超时分级 + 每个 job 重新绑定元素超时（稳定性）

**问题**：`messagingTimeout` 一个 0.35s 打天下。发现路径嫌短（读慢一拍就被判"读不到"），交互路径
也嫌短（v0.1.47 真机日志里就是一次超时把整笔直入否决）。另外**写路径从未设元素超时**：元素超时是
跟着元素引用走的，目录读取会把它改掉，写路径只能继承上一次的值。

**改动**：`discoveryTimeout = 0.5`、`interactiveTimeout = 1.0`（按 `AXExecutionPriority` 取），并把
`bound(_:_:)` 放进每一个 job 的开头（`writeOnce` / `writePositionOnce` / `geometryWriteability` /
`setMinimized` / `raise` / `focus` / `hasAttachedSheet` / `currentFrame` / 读回重试），确保写路径永远
按交互档走，不吃目录读取残留的设置。

## 3. 目录读取跨进程并行（性能）

**问题**：`WindowCatalog.build` 按 pid **串行** await，一个进程读完才读下一个；每个窗口约 10 次
IPC。进程一多，单轮刷新耗时是"各进程之和"，2s 的目录预算与 1s 的交互复核预算都可能被单轮拖过。

**改动**（`Discovery/WindowCatalog.swift`）：`readAX(processes:)` 用 `withTaskGroup` 按 pid 扇出，
按 pid 收齐后仍按 pid 升序组装记录（顺序确定性不变）。实际并发由执行器的道上限约束，
刷新耗时从"各进程之和"变成"≤4 道分批的最大值"。

## 4. 目录代次：带请求的发布采用请求代次（正确性 → 捕获不再卡在 idle）

**问题**：目录有一支自增计数器（`build` 每轮 +1，供无请求刷新用），状态机另有一支请求代次。
带请求的发布此前**不带请求代次**，于是记录里的 `sessionGeneration` 与 `captureStarted(generation:)`
的比较基准分叉：只要期间发生过一次无请求刷新（`refreshAndWait` 共 6 处调用点），等号就永远不成立，
`record.capture` 停 `.idle`，`newlyCapturable` 每轮重算同一批窗口、反复发 `startCapture`。

**改动**：`build(reason:generationHint:)` 有请求时取 `max(request.generation)` 作为本轮代次；
`SessionReducer` 的 `captureStarted` 判据从等号改成"请求代次不新于记录代次"（`<=`），作为第二道保险。

## 5. 保留记录不再沿用旧 AX 索引（窗口稳定性）

**问题**：这一代读不到句柄的窗口走"保留原记录"分支，只更新代次，**旧的 `confidence/axIndex` 原样保留**，
而同一轮 `axEntries` 已整表换代。于是 `axEntry(for:)` 可能按旧索引在新表里取到同 pid 的另一个窗口，
点击/恢复时把几何写到兄弟窗口上——这是"窗口被写到别处 / 恢复不回去"最隐蔽的一类来源。

**改动**（`Discovery/WindowCatalog.swift` + `WindowRecord.swift`）：

- 保留分支清空 `axSnapshot`、把 `.unique/.ambiguous` 降为 `.unmatched`（`allowsAXWrite` 变假、`axEntry` 取不到元素）；
- 新增 `WindowRestriction.transientUnavailable`：`blocksFocus`/`blocksGeometry` 为真、`isHardLimit` 为假
  （卡片按预览标注，不升级成"受限"这种长期结论）。

## 6. AX 观察者挂 `.commonModes`，并按同一模式注销（稳定性）

**问题**：`AXObserver` 的 run loop source 挂在主 run loop 的 `.defaultMode`。菜单跟踪、滚动跟踪、
模态面板期间事件**一律不投递**（拖动窗口不刷新、菜单打开后句柄失联）。挂到 `.commonModes` 修事件，
但注销必须用同一个模式集合——挂 `.commonModes` 而摘 `.defaultMode` 会摘不掉，source 留在 run loop 上，
observer 与回调上下文释放后仍被引用。

**改动**：注册与注销都用 `.commonModes`。这一条是本轮实测抓到过的：只改注册侧时，宿主测试在
并行执行下出现 `_xzm_xzone_malloc_freelist_outlined` 堆损坏崩溃（`~/Library/Logs/DiagnosticReports/Vistile-2026-12-05-162146.ips`），
补上注销侧之后该崩溃消失。

---

## 7. 回归与验收

| 项 | 结果 |
| --- | --- |
| 应用目标 `xcodebuild build -scheme Vistile` | `** BUILD SUCCEEDED **` |
| 核心包 `swift test --package-path Packages/VistileCore` | swift-testing **159 项 / 16 suites**、XCTest **143 项**，0 失败 |
| 宿主 `VistileHostTests`（串行） | **363 项执行、1 项跳过、0 失败**（`** TEST SUCCEEDED **`） |
| 新增确定性用例 | 7 条：`AXExecutorLaneTests` 3 条（道间并行 / 共享道不被占满 / 道内优先级与原子性）、`CatalogGenerationTests` 4 条（请求代次被采用 / 无请求刷新不污染 / 保留记录撤销映射 / 句柄取不到） |

跳过项仍是既有环境项 `T01ActionRoutingTests.testKeyboardFocusReallyLandsOnContentView`（需真实前台，按方案 §22 不计成功）。

### 并行执行下的既有缺陷（与本轮改动无关）

`-parallel-testing-enabled YES` 时宿主测试会间歇崩溃。这是**改动前就存在**的：
基线（`git stash -u` 后同一命令）第 2 轮即以 `EXC_BAD_ACCESS` 崩在
`- [CAContext dealloc] → _CGSWindowFinalize → SLSDeviceDestroy` 的后台事务块
（报告文件 `~/Library/Logs/DiagnosticReports/Vistile-2026-12-05-163907.ips`）。
崩溃面在 AppKit/QuartzCore 的窗口销毁路径，不在本轮改动的文件里；本轮不把"并行跑不崩"作为验收条件，
但把它记为一条待查的既有缺陷（症状：窗口/承载层在后台线程被释放时，CA 事务仍在提交）。

---

## 8. 未做（有意留空）

- 焦点归因仍用 0.6s 时间窗（`Presentation/FocusCoordinator.swift:477-482`），未换成令牌表；
- `GeometryOutcome` 未加 `settling` 三态，异步生效仍靠协调器的一次补偿重写兜；
- `WindowMatcher` 仍是贪心，未换匈牙利指派；
- Space / Mission Control 静置窗、唤醒后重绑（`DiscoveryReason.spaceChanged` 仍无使用点）；
- 本机未跑真机验收（桌面锁定条件下无法完成），以上结论只覆盖"代码与替身回归"。
