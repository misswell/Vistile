import AppKit
import CoreGraphics
import Foundation
import QuartzCore
import ScreenCaptureKit
import VistileCore

/// 捕获层向上汇报的事实事件；由状态机决定卡片显示什么，捕获层自己不改状态。
enum CaptureFact: Hashable, Sendable {
    case started(WindowIdentity, CaptureRunID)
    case firstFrame(WindowIdentity, Date)
    case failed(WindowIdentity, String)
    case downgraded(WindowIdentity, intervalMilliseconds: Int)
    case budgetApplied(Int)
}

/// 一张卡片为什么需要画面（方案 §13.1 的捕获需求分级）。
///
/// 名称上刻意带 `Target`：核心层的等级枚举由 `CaptureDemand` 承载（`CaptureVisibility`），
/// 宿主这一层只描述"这张卡此刻属于哪一档"，映射集中在一个扩展里，避免两边同名互相遮蔽。
enum CaptureTargetVisibility: Hashable, Sendable {
    /// 飞行交接的参与者：短期最高优先级，结束即释放额外优先级。
    case transition
    /// 此刻在视口里的卡片：balanced 实时档。
    case visible
    /// 相邻一屏以内的预取：低频预热，滚动进来时已经有缓存帧。
    case prefetch
    /// 远离视口：保留最后一帧，按资源压力降频或暂停。
    case offscreen
    /// 隐藏、锁屏、会话结束：不占流也不轮询。
    case paused
    case snapshot

    /// 默认档（未显式分级时按可见卡片处理）。
    static let fallback: CaptureTargetVisibility = .visible

    /// 需求等级越高越该先拿到直播名额（方案 §13.1 的固定顺序）。
    var rank: Int {
        switch self {
        case .transition: return 0
        case .snapshot, .visible: return 1
        case .prefetch: return 2
        case .offscreen: return 3
        case .paused: return 4
        }
    }

    /// 交给核心层的等级（方案 §13.1：`CaptureDemand.visibility`，Core 侧同名枚举）。
    var coreVisibility: CaptureVisibility {
        switch self {
        case .transition: return .transition
        case .visible: return .visible
        case .prefetch: return .prefetch
        case .offscreen: return .offscreen
        case .snapshot, .paused: return .paused
        }
    }
}

/// 一个待捕获目标：卡片几何与源窗口尺寸决定输出像素，不常驻原生全分辨率。
struct CaptureTarget: Hashable {
    let identity: WindowIdentity
    let cellWidth: CGFloat
    let backingScale: CGFloat
    let sourceSize: CGSize
    let isPriority: Bool
    let isMinimized: Bool
    let isCapturable: Bool
    /// 这一档从哪来：过渡参与者 > 可见 > 邻近预取 > 离屏（方案 §13.1）。
    let visibility: CaptureTargetVisibility

    init(record: WindowRecord,
         cellWidth: CGFloat,
         backingScale: CGFloat,
         isPriority: Bool,
         visibility: CaptureTargetVisibility = .fallback) {
        identity = record.identity
        self.cellWidth = cellWidth
        self.backingScale = backingScale
        sourceSize = CGSize(width: record.frame.width, height: record.frame.height)
        self.isPriority = isPriority
        self.visibility = visibility
        isMinimized = record.isMinimized || record.capture == .pausedMinimized
        switch record.capture {
        case .notCapturable, .permissionMissing: isCapturable = false
        default: isCapturable = record.restriction != .protectedContent
        }
    }
}

private struct PendingPoll {
    let identity: WindowIdentity
    let intervalMilliseconds: Int? // nil = one still frame, no timer
    let round: CaptureRoundToken
    let generation: UInt64
}

private struct ActivePoll {
    let request: PendingPoll
}

/// Immutable inputs can cross to the worker task; Metal's shared texture cache is used only
/// through its thread-safe CoreVideo APIs and the image itself is immutable.
private struct LowFrequencyImageMapping: @unchecked Sendable {
    let image: CGImage
    let base: StreamConfig
    let target: CaptureTarget
    let metal: MetalContext
    let observer: (@Sendable () -> Void)?

    func makeFrame() -> MetalFrame? {
        observer?()
        guard let mapped = metal.texture(from: image) else { return nil }
        return MetalFrame(texture: mapped.texture,
                          storage: mapped.storage,
                          meta: CapturedFrameMeta(pixelWidth: base.pixelWidth,
                                                  pixelHeight: base.pixelHeight,
                                                  contentRectInPoints: nil,
                                                  pointPixelScale: target.backingScale,
                                                  contentScale: target.backingScale,
                                                  sourceSizeInPoints: target.sourceSize,
                                                  status: .complete,
                                                  isValid: true,
                                                  presentTime: Date().timeIntervalSince1970),
                          publishedAt: Date())
    }
}

/// 一次运行的创建请求（方案 §15.1）。
/// 生产用真实 ScreenCaptureKit 会话，宿主测试注入假驱动，
/// 才能确定复现"start 还挂着时 stop 到达""旧回调晚到"这类交错，而不是靠随机 sleep。
struct CaptureRunRequest {
    let identity: WindowIdentity
    let runID: CaptureRunID
    let generation: UInt64
    let config: StreamConfig
    let sourceSizeInPoints: CGSize?
    let mailbox: FrameMailbox<MetalFrame>
    /// 目录里当前的可共享窗口；nil 表示这一轮不该启动。
    let window: SCWindow?
}

/// 捕获流生命周期与并发控制（方案 §7、§9）。
///
/// 长期并发流上限、降级阈值都必须由实测记录校准，这里只是保守起点。
/// 会话表、轮询表、信箱表只在主 Actor 上增删；帧回调在 sampleQueue 上落进信箱后不回读目录。
@MainActor
final class CaptureCoordinator {
    var onFact: ((CaptureFact) -> Void)?

    /// 至多 2 个启动操作同时进行，避免几十个流同一时间申请资源。
    let maxConcurrentStarts = 2
    /// 至多 2 个低频截图操作在底层等待或转换，跨所有窗口共享。
    let maxConcurrentPolls = 2
    /// 实测前的保守软上限；Performance 文档会用真实数据替换。
    var streamSoftLimit: Int = 12

    private let metal: MetalContext
    private let catalog: WindowCatalog
    private let makeRun: (CaptureRunRequest) -> CaptureRunning

    /// 一次运行的登记项。收敛前不会从管理表里消失（方案 §7.2 第四条）。
    private final class Entry {
        let identity: WindowIdentity
        let runID: CaptureRunID
        let round: CaptureRoundToken
        let run: CaptureRunning
        var startTask: Task<Bool, Never>?
        var stopTask: Task<Void, Never>?

        init(identity: WindowIdentity, runID: CaptureRunID, round: CaptureRoundToken, run: CaptureRunning) {
            self.identity = identity
            self.runID = runID
            self.round = round
            self.run = run
        }

        /// 先让在途的启动收敛，再由这一条路径执行停止（方案 §7.2 第四条）。
        func stopAfterStart() async {
            if let startTask { _ = await startTask.value }
            await run.stop()
        }

        /// 等待这一轮彻底结束。stopTask 自己调用它会造成死锁，所以只等已有的那条。
        func awaitConvergence() async {
            if let stopTask { await stopTask.value; return }
            await stopAfterStart()
        }
    }

    private struct PendingStart {
        let identity: WindowIdentity
        let runID: CaptureRunID
        let round: CaptureRoundToken
    }
    private var runs: [WindowIdentity: Entry] = [:]
    private var reaping: [CaptureRunID: Entry] = [:]
    /// 每个身份最近登记的一轮。判据用它而不是 `runs`：启动失败时条目先被清掉，
    /// 若按"还在表里"过滤，真正的失败会被当成晚到回调一起吞掉（方案 §7.2 第五条）。
    private var latestRun: [WindowIdentity: CaptureRunID] = [:]
    private var mailboxes: [WindowIdentity: FrameMailbox<MetalFrame>] = [:]
    private var inFlightStarts: Set<CaptureRunID> = []
    private var pendingStarts: [PendingStart] = []
    private var polledIntervals: [WindowIdentity: Int] = [:]
    private var snapshotAttempts: Set<WindowIdentity> = []
    private var pollTimers: [WindowIdentity: Timer] = [:]
    private var pollTasks: [UUID: Task<Void, Never>] = [:]
    private var activePolls: [UUID: ActivePoll] = [:]
    private var activePollByIdentity: [WindowIdentity: UUID] = [:]
    private var pendingPolls: [WindowIdentity: PendingPoll] = [:]
    private var pollGenerations: [WindowIdentity: UInt64] = [:]
    private var nextPollGeneration: UInt64 = 0
    /// 过渡交接前的一次性刷新：同一身份最多一个请求在途（方案 §10.6）。
    private var appliedAction: [WindowIdentity: BudgetAction] = [:]
    private var lastConfigurationChange: [WindowIdentity: TimeInterval] = [:]
    private var desiredTargets: [WindowIdentity: CaptureTarget] = [:]
    private var currentTier: CaptureTier = .balanced
    private var currentActivity = TransitionActivity()
    /// 本轮代次：stopAll 立刻推进，旧 run 的一切回调从此不被消费（方案 §7.3）。
    private var round = CaptureRoundToken(0)
    private let sampleQueue: DispatchQueue
    private let singleFrame: @MainActor (WindowIdentity, StreamConfig) async -> SingleFrameOutcome
    private let imageMappingObserver: (@Sendable () -> Void)?

    /// 合并后的尺寸重配请求：一个显示周期内到达的多次 delta 只兑现最后一次（方案 §13.2）。
    /// 每个 identity 至多一条，天然 latest-wins；过渡期间留在表里，取消或过渡结束立刻兑现。
    private var pendingReconfigurations: [WindowIdentity: StreamConfig] = [:]
    private var reconfigurationCycleScheduled = false
    /// 宿主测试可控制时间和投递，生产环境在节流期限后回到主队列。
    var reconfigurationClock: () -> TimeInterval = { CACurrentMediaTime() }
    var displayCycleScheduler: ((TimeInterval, @escaping () -> Void) -> Void)?

    var thermalState: ThermalState {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return .nominal
        case .fair: return .fair
        case .serious: return .serious
        default: return .critical
        }
    }

    convenience init(metal: MetalContext, catalog: WindowCatalog) {
        let queue = DispatchQueue(label: "com.misswell.Vistile.capture.frames.shared",
                                  qos: .userInitiated,
                                  autoreleaseFrequency: .workItem)
        self.init(metal: metal,
                  catalog: catalog,
                  sampleQueue: queue,
                  runFactory: { request in
                      guard let window = request.window else { return FailedCaptureRun(request: request) }
                      return WindowCaptureSession(identity: request.identity,
                                                  runID: request.runID,
                                                  generation: request.generation,
                                                  window: window,
                                                  sourceSizeInPoints: request.sourceSizeInPoints,
                                                  config: request.config,
                                                  mailbox: request.mailbox,
                                                  metal: metal,
                                                  sampleQueue: queue)
                  }, singleFrame: { identity, config in
                      guard let window = catalog.scWindow(for: identity) else { return .unavailable }
                      let streamConfig = SCStreamConfiguration()
                      streamConfig.apply(config)
                      let filter = SCContentFilter(desktopIndependentWindow: window)
                      guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter,
                                                                                    configuration: streamConfig) else {
                          return .failed
                      }
                      return .image(image)
                  })
    }

    /// 宿主测试注入点：假驱动 + 假信箱，交错完全由测试控制。
    init(metal: MetalContext,
         catalog: WindowCatalog,
         sampleQueue: DispatchQueue,
         runFactory: @escaping (CaptureRunRequest) -> CaptureRunning,
         singleFrame: @escaping (WindowIdentity, StreamConfig) async -> SingleFrameOutcome,
         imageMappingObserver: (@Sendable () -> Void)? = nil) {
        self.metal = metal
        self.catalog = catalog
        self.sampleQueue = sampleQueue
        self.makeRun = runFactory
        self.singleFrame = singleFrame
        self.imageMappingObserver = imageMappingObserver
    }

    // MARK: - 对外事实

    /// "已经有运行/启动中的一轮"：并发上限按它算，不能按已经 running 的算。
    var activeStreamCount: Int { runs.count }
    var queuedStartCount: Int { pendingStarts.count }
    var activeStartCount: Int { inFlightStarts.count }
    var polledCount: Int { pollTimers.count }
    var activePollCount: Int { activePolls.count }
    var queuedPollCount: Int { pendingPolls.count }
    var trackedRunIdentityCount: Int { latestRun.count }
    /// 合并中的尺寸重配数量（方案 §13.2）：连续滚动几十个 delta 也只应留下每身份一条。
    var pendingReconfigurationCount: Int { pendingReconfigurations.count }
    /// 逻辑已失效：不再有待启动、没有存活的一轮。
    var isLogicallyIdle: Bool { runs.isEmpty && pendingStarts.isEmpty && reaping.isEmpty }
    var liveCount: Int { runs.values.filter { $0.run.phase == .running || $0.run.phase == .starting }.count }

    func mailbox(for identity: WindowIdentity) -> FrameMailbox<MetalFrame> {
        if let existing = mailboxes[identity] { return existing }
        let created = FrameMailbox<MetalFrame>()
        mailboxes[identity] = created
        return created
    }

    func allMailboxes() -> [(identity: WindowIdentity, mailbox: FrameMailbox<MetalFrame>)] {
        mailboxes.map { ($0.key, $0.value) }
    }

    func mode(for identity: WindowIdentity) -> DesiredCaptureMode {
        if desiredTargets[identity]?.visibility.coreVisibility == .paused { return .paused }
        if let interval = polledIntervals[identity] { return .poll(intervalMilliseconds: interval) }
        if runs[identity] != nil { return .live }
        return desiredTargets[identity] == nil ? .paused
            : (desiredTargets[identity]!.isCapturable && !desiredTargets[identity]!.isMinimized ? .live : .paused)
    }

    func frameCounts(for identity: WindowIdentity) -> CaptureFrameCounts {
        if let entry = runs[identity] { return entry.run.frameCounts }
        if let entry = reaping.values.first(where: { $0.identity == identity }) { return entry.run.frameCounts }
        return CaptureFrameCounts()
    }

    /// 等待所有在途启动/停止收敛。只给测试与退出路径用，主线程不阻塞等待。
    ///
    /// 这里给出两个事实：调用返回即"逻辑已失效"（代次作废、旧回调不再被消费），
    /// `waitForQuiet()` 完成才是"底层已停止"（方案 §7.3）。
    func waitForQuiet() async {
        while !reaping.isEmpty || !inFlightStarts.isEmpty {
            let entries = Array(reaping.values)
            if entries.isEmpty {
                await Task.yield()
                continue
            }
            await withTaskGroup(of: Void.self) { group in
                for entry in entries { group.addTask { await entry.awaitConvergence() } }
            }
        }
    }

    // MARK: - 同步目标集合

    /// 先决定模式，再执行启动/重配置/停止（方案 §7.5）。
    ///
    /// `activity` 是三路过渡事实合并后的统一判据（方案 §13.2）：它只延后"可合并的尺寸重配"，
    /// 启动、停止、释放、取消一律立即执行——否则动画期间资源根本放不掉。
    func sync(targets: [CaptureTarget], tier: CaptureTier, activity: TransitionActivity) {
        currentTier = tier
        currentActivity = activity
        desiredTargets = Dictionary(targets.map { ($0.identity, $0) }, uniquingKeysWith: { first, _ in first })
        let roundToken = round

        // 已彻底消失的窗口：释放信箱与纹理；最小化只是暂停，保留最后一帧。
        for identity in Array(mailboxes.keys) where desiredTargets[identity] == nil && runs[identity] == nil {
            releaseWindow(identity)
        }
        // 目标消失即作废它的待重配意图：不留"给已释放窗口改配置"的过期请求。
        for identity in Array(pendingReconfigurations.keys) where desiredTargets[identity] == nil {
            pendingReconfigurations.removeValue(forKey: identity)
        }

        let liveStreams = Set(runs.keys)
        let demands = targets.map { target in
            CaptureDemand(identity: target.identity,
                          isCapturable: target.isCapturable,
                          isMinimized: target.isMinimized,
                          isPriority: target.isPriority,
                          // 可见性档位决定直播名额顺序（方案 §13.1）；用户 priority 在同档内生效。
                          visibility: target.visibility.coreVisibility,
                          currentFPS: runs[target.identity]?.run.config.fps ?? tier.targetFPS,
                          currentPixelWidth: runs[target.identity]?.run.config.pixelWidth ?? tier.maxPixelWidth)
        }
        let plan = CaptureModePlanner.plan(demands: demands,
                                           liveStreams: liveStreams,
                                           polledIntervals: polledIntervals,
                                           streamSoftLimit: streamSoftLimit,
                                           thermal: thermalState)

        // 1. 停：不再需要直播流的一律收敛，先让出并发额度。停止不受过渡状态抑制。
        for identity in plan.streamsToStop where runs[identity] != nil {
            pendingReconfigurations.removeValue(forKey: identity)
            terminate(identity: identity)
        }
        // 2. 留：模式没变的存量只做配置对齐，不重建流。
        for target in targets where plan.mode(for: target.identity) == .live && runs[target.identity] != nil {
            appliedAction[target.identity] = plan.actions[target.identity] ?? .keep
            reconfigureIfNeeded(target, tier: tier, activity: activity)
        }
        // 3. 轮询：只在计划要求的间隔上刷新，绝不再顺手启动直播流。
        reconcilePolling(plan: plan, round: roundToken)
        // 4. 起：按并发上限排队，过期项直接跳过。启动同样不受过渡状态抑制。
        pendingStarts = plan.streamsToStart.map {
            PendingStart(identity: $0, runID: CaptureRunID(), round: roundToken)
        }
        drainPendingStarts()
        if plan.overBudget {
            let degraded = plan.actions.values.filter { if case .keep = $0 { return false }; return true }.count
            if degraded > 0 { onFact?(.budgetApplied(degraded)) }
        }
        // 一个显示周期只兑现一次合并后的重配（方案 §13.2：滚动几十个 delta 也只停启一次）。
        scheduleReconfigurationFlush(round: roundToken)
    }

    /// 记录一次尺寸重配意图并按 latest-wins 合并；真正下发在下一个显示周期（方案 §13.2）。
    private func reconfigureIfNeeded(_ target: CaptureTarget, tier: CaptureTier, activity: TransitionActivity) {
        guard let entry = runs[target.identity] else { return }
        let candidate = config(for: target, tier: tier)
        guard candidate != entry.run.config else {
            pendingReconfigurations.removeValue(forKey: target.identity)
            return
        }
        // 抑制的只有"可延后的重配"；取消已请求时立刻当作不抑制，释放不被动画拖住。
        // 判据仍走核心层那条统一规则（动画中 + 250ms 节流），宿主不另立一套。
        let elapsed = reconfigurationClock() - (lastConfigurationChange[target.identity] ?? 0)
        guard entry.run.config.needsReconfiguration(to: candidate,
                                                    elapsedSinceLastChange: elapsed,
                                                    isAnimating: activity.blocksGeometryReconfiguration) else {
            pendingReconfigurations[target.identity] = candidate
            return
        }
        pendingReconfigurations.removeValue(forKey: target.identity)
        applyReconfiguration(identity: target.identity, candidate: candidate, in: entry)
    }

    private func applyReconfiguration(identity: WindowIdentity, candidate: StreamConfig, in entry: Entry) {
        lastConfigurationChange[identity] = reconfigurationClock()
        let run = entry.run
        Task { [weak self] in
            let ok = await run.update(configuration: candidate)
            guard let self, !ok, let message = run.lastError else { return }
            self.deliver(identity: identity, runID: entry.runID) { self.onFact?(.failed(identity, message)) }
        }
    }

    /// 把本轮合并出的重配意图投递到下一个显示周期；已排过的周期不重复排。
    private func scheduleReconfigurationFlush(round roundToken: CaptureRoundToken) {
        guard !currentActivity.blocksGeometryReconfiguration,
              !pendingReconfigurations.isEmpty, !reconfigurationCycleScheduled else { return }
        reconfigurationCycleScheduled = true
        let body: @Sendable () -> Void = { [weak self] in
            MainActor.assumeIsolated { self?.flushPendingReconfigurations(round: roundToken) }
        }
        let nextEligible = pendingReconfigurations.keys
            .map { (lastConfigurationChange[$0] ?? 0) + 0.25 }.min() ?? 0
        let delay = max(0, nextEligible - reconfigurationClock())
        if let displayCycleScheduler {
            displayCycleScheduler(delay, body)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: body)
        }
    }

    /// 兑现合并后的重配：一个显示周期一次，每个身份只写最后一次意图（方案 §13.2）。
    /// 取消/停止路径会直接调它，因此"延后"永远不会变成"不释放"。
    func flushPendingReconfigurations(round roundToken: CaptureRoundToken? = nil) {
        if let roundToken, roundToken != round {
            // 旧回调不能清除新一轮的意图或调度标记。
            return
        }
        reconfigurationCycleScheduled = false
        guard !currentActivity.blocksGeometryReconfiguration else { return }
        guard !pendingReconfigurations.isEmpty else { return }
        let batch = pendingReconfigurations
        pendingReconfigurations.removeAll()
        for (identity, candidate) in batch.sorted(by: { $0.key.journalKey < $1.key.journalKey }) {
            guard let entry = runs[identity], desiredTargets[identity] != nil else { continue }
            guard candidate != entry.run.config else { continue }
            let elapsed = reconfigurationClock() - (lastConfigurationChange[identity] ?? 0)
            guard elapsed >= 0.25 else {
                // 节流未过：留到下一个周期，不丢掉这份最新意图。
                pendingReconfigurations[identity] = candidate
                continue
            }
            applyReconfiguration(identity: identity, candidate: candidate, in: entry)
        }
        if !pendingReconfigurations.isEmpty { scheduleReconfigurationFlush(round: round) }
    }

    private func config(for target: CaptureTarget, tier: CaptureTier) -> StreamConfig {
        let base = StreamConfig.build(cellWidth: target.cellWidth,
                                      backingScale: target.backingScale,
                                      sourceSize: target.sourceSize,
                                      tier: tier)
        guard let action = appliedAction[target.identity] else { return base }
        switch action {
        case .keep, .poll:
            return base
        case let .lowerFPS(fps):
            return StreamConfig(pixelWidth: base.pixelWidth,
                                pixelHeight: base.pixelHeight,
                                fps: fps,
                                queueDepth: base.queueDepth,
                                capturesAudio: false,
                                showsCursor: false)
        case let .lowerOutputWidth(width):
            return StreamConfig.build(cellWidth: target.cellWidth,
                                      backingScale: target.backingScale,
                                      sourceSize: target.sourceSize,
                                      tier: tier,
                                      fpsOverride: base.fps,
                                      widthCapOverride: width)
        }
    }

    // MARK: - 启动 / 收敛

    /// 循环排空队列：跳过已失效、已启动、被移除的条目，直到达到并发上限或队列为空（方案 §7.3）。
    private func drainPendingStarts() {
        while inFlightStarts.count < maxConcurrentStarts, !pendingStarts.isEmpty {
            // 同一窗口的旧流彻底停完前不能再开新流；其他窗口仍可使用空闲额度。
            guard let index = pendingStarts.firstIndex(where: { pending in
                !reaping.values.contains { $0.identity == pending.identity }
            }) else { return }
            let next = pendingStarts.remove(at: index)
            guard next.round == round else { continue }
            guard runs[next.identity] == nil, inFlightStarts.insert(next.runID).inserted else { continue }
            guard let target = desiredTargets[next.identity], target.isCapturable, !target.isMinimized else {
                inFlightStarts.remove(next.runID)
                continue
            }
            launch(next, target: target)
        }
    }

    private func launch(_ pending: PendingStart, target: CaptureTarget) {
        let mailbox = self.mailbox(for: target.identity)
        // 代次由管理者在切换运行时同步分配；旧 session 无权推进（方案 §7.4）。
        let generation = mailbox.beginRun()
        let request = CaptureRunRequest(identity: target.identity,
                                       runID: pending.runID,
                                       generation: generation,
                                       config: config(for: target, tier: currentTier),
                                       sourceSizeInPoints: target.sourceSize,
                                       mailbox: mailbox,
                                       window: catalog.scWindow(for: target.identity))
        let run = makeRun(request)
        let entry = Entry(identity: target.identity, runID: pending.runID, round: pending.round, run: run)
        runs[target.identity] = entry
        // 新的一轮登记后，旧回调立刻失去对外发事实的资格（方案 §7.2 第五条）。
        latestRun[target.identity] = pending.runID
        lastConfigurationChange[target.identity] = reconfigurationClock()
        wireCallbacks(of: run, entry: entry)
        onFact?(.started(target.identity, pending.runID))
        entry.startTask = Task { [weak self] in
            let ok = await run.start()
            guard let self else { return ok }
            self.inFlightStarts.remove(pending.runID)
            // 失败事实由 onFailure 回调给，这里不再补发一次，避免同一轮报两条（方案 §7.2 最后一条）。
            if !ok { self.retire(entry) }
            self.drainPendingStarts()
            return ok
        }
    }

    /// 回调只认自己那一轮：旧失败、旧首帧、旧停止一律不影响新 run（方案 §7.2 第五条）。
    /// 会话在 sampleQueue 上触发它们，回到主 Actor 后才能碰管理表。
    private func wireCallbacks(of run: CaptureRunning, entry: Entry) {
        let identity = entry.identity
        let roundToken = entry.round
        let expectedRunID = entry.runID
        run.onFirstFrame = { [weak self] runID, date in
            guard runID == expectedRunID else { return }
            DispatchQueue.main.async {
                guard let self, self.round == roundToken,
                      self.runs[identity]?.runID == runID else { return }
                self.deliver(identity: identity, runID: runID) { self.onFact?(.firstFrame(identity, date)) }
            }
        }
        run.onFailure = { [weak self] runID, message in
            guard runID == expectedRunID else { return }
            DispatchQueue.main.async {
                guard let self, self.round == roundToken else { return }
                self.deliver(identity: identity, runID: runID) {
                    self.terminate(identity: identity)
                    self.latestRun.removeValue(forKey: identity)
                    self.onFact?(.failed(identity, message))
                    self.drainPendingStarts()
                }
            }
        }
        run.onFramePublished = { [weak self] runID, _ in
            guard runID == expectedRunID else { return }
            DispatchQueue.main.async {
                guard let self, self.round == roundToken,
                      self.runs[identity]?.runID == runID else { return }
                self.onFrame?(identity)
            }
        }
    }

    /// 只有该身份"最近登记的那一轮"才能对外发事实。
    /// 判据不能是"还在 runs 表里"：启动失败时退役先于回调到达，那样真正的失败会被吞掉。
    private func deliver(identity: WindowIdentity, runID: CaptureRunID, _ emit: () -> Void) {
        guard latestRun[identity] == runID else { return }
        emit()
    }

    /// 启动失败或提前结束：从管理表移除但保留收敛权。
    private func retire(_ entry: Entry) {
        guard runs[entry.identity]?.runID == entry.runID else { return }
        runs.removeValue(forKey: entry.identity)
        mailboxes[entry.identity]?.beginRun()
        pendingReconfigurations.removeValue(forKey: entry.identity)
        appliedAction.removeValue(forKey: entry.identity)
        lastConfigurationChange.removeValue(forKey: entry.identity)
        drainPendingStarts()
    }

    /// 从集合移除之前先标为 stopping，并把这一轮放进收敛表（方案 §7.2 第四条）。
    private func terminate(identity: WindowIdentity) {
        guard let entry = runs.removeValue(forKey: identity) else { return }
        if latestRun[identity] == entry.runID { latestRun.removeValue(forKey: identity) }
        // 立即冻结最后一帧，不等异步停止完成才使旧帧失效。
        mailboxes[identity]?.beginRun()
        // 流都没了就没有"延后的重配"可言：意图必须一起丢掉，否则新流会被旧意图改写。
        pendingReconfigurations.removeValue(forKey: identity)
        reaping[entry.runID] = entry
        stopPolling(identity)
        polledIntervals.removeValue(forKey: identity)
        appliedAction.removeValue(forKey: identity)
        lastConfigurationChange.removeValue(forKey: identity)
        entry.stopTask = Task { [weak self] in
            await entry.stopAfterStart()
            guard let self else { return }
            self.reaping.removeValue(forKey: entry.runID)
            self.inFlightStarts.remove(entry.runID)
            self.drainPendingStarts()
        }
    }

    /// hidden、锁屏、睡眠、切换用户后停流；releasing 时连信箱与纹理一起释放（方案 §9.7）。
    /// 调用返回即"逻辑已失效"，底层是否停止由 `waitForQuiet()` 给结论。
    func stopAll(releasingMailboxes: Bool = false) {
        round = round.next()
        snapshotAttempts.removeAll()
        desiredTargets.removeAll()
        pendingStarts.removeAll()
        // 停止/取消从不延后：合并中的重配意图随本轮一起作废（方案 §13.2）。
        pendingReconfigurations.removeAll()
        reconfigurationCycleScheduled = false
        for identity in Array(runs.keys) {
            terminate(identity: identity)
        }
        latestRun.removeAll()
        let pollingIdentities = Set(pollTimers.keys)
            .union(pendingPolls.keys)
            .union(activePollByIdentity.keys)
        for identity in pollingIdentities { stopPolling(identity) }
        if releasingMailboxes {
            for identity in Array(mailboxes.keys) { mailboxes[identity]?.release() }
            mailboxes.removeAll()
            metal.purgeTextureCache()
        }
    }

    /// 确认销毁的窗口：释放信箱并通知渲染层丢弃纹理。
    private func releaseWindow(_ identity: WindowIdentity) {
        terminate(identity: identity)
        stopPolling(identity)
        polledIntervals.removeValue(forKey: identity)
        appliedAction.removeValue(forKey: identity)
        lastConfigurationChange.removeValue(forKey: identity)
        mailboxes.removeValue(forKey: identity)?.release()
        latestRun.removeValue(forKey: identity)
        onWindowReleased?(identity)
    }

    var onFrame: ((WindowIdentity) -> Void)?
    /// 已销毁窗口的纹理回收钩子：renderer.forget 必须接上，不能只清信箱（方案 §7.5）。
    var onWindowReleased: ((WindowIdentity) -> Void)?

    // MARK: - 轮询

    /// 计划里要求轮询的目标才有定时器；升降级滞后由 planner 决定，sync 不会把它又变成直播流。
    private func reconcilePolling(plan: CaptureModePlan, round: CaptureRoundToken) {
        let snapshots = desiredTargets.filter { $0.value.visibility == .snapshot
            && $0.value.isCapturable && !$0.value.isMinimized }
        for identity in snapshotAttempts.subtracting(snapshots.keys) {
            stopPolling(identity)
            snapshotAttempts.remove(identity)
        }
        for identity in Array(pollTimers.keys) {
            let mode = plan.modes[identity] ?? .paused
            if case let .poll(interval) = mode, polledIntervals[identity] == interval { continue }
            stopPolling(identity)
            if plan.mode(for: identity) == .paused { polledIntervals.removeValue(forKey: identity) }
        }
        for (identity, mode) in plan.modes.sorted(by: { $0.key.journalKey < $1.key.journalKey }) {
            guard case let .poll(interval) = mode, let target = desiredTargets[identity] else { continue }
            if polledIntervals[identity] == interval, pollTimers[identity] != nil { continue }
            startPolling(target, intervalMilliseconds: interval, round: round, drainImmediately: false)
        }
        // 中文：缺帧时只补一次，复用两路并发上限，失败不随布局刷新重试。
        // English: Fill missing frames once under the same concurrency cap, even on failure.
        for (identity, target) in snapshots where mailboxes[identity]?.lastPublishedAt == nil {
            guard snapshotAttempts.insert(identity).inserted else { continue }
            captureSingleFrame(target, intervalMilliseconds: nil, round: round,
                               generation: advancePollGeneration(for: identity), drainImmediately: false)
        }
        drainPendingPolls()
    }

    private func startPolling(_ target: CaptureTarget,
                              intervalMilliseconds: Int,
                              round: CaptureRoundToken,
                              drainImmediately: Bool = true) {
        let identity = target.identity
        guard pollTimers[identity] == nil else { return }
        if runs[identity] != nil {
            // 轮询卡片不保留活跃流。
            terminate(identity: identity)
        }
        polledIntervals[identity] = intervalMilliseconds
        appliedAction[identity] = .poll(intervalMilliseconds: intervalMilliseconds)
        onFact?(.downgraded(identity, intervalMilliseconds: intervalMilliseconds))
        let generation = advancePollGeneration(for: identity)
        let timer = Timer(timeInterval: max(0.5, Double(intervalMilliseconds) / 1000), repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self,
                      self.round == round,
                      self.pollGenerations[identity] == generation,
                      self.pollTimers[identity] != nil else { return }
                guard let current = self.desiredTargets[identity] else { return }
                self.captureSingleFrame(current,
                                        intervalMilliseconds: intervalMilliseconds,
                                        round: round,
                                        generation: generation)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimers[identity] = timer
        captureSingleFrame(target,
                           intervalMilliseconds: intervalMilliseconds,
                           round: round,
                           generation: generation,
                           drainImmediately: drainImmediately)
    }

    private func stopPolling(_ identity: WindowIdentity) {
        pollTimers.removeValue(forKey: identity)?.invalidate()
        pendingPolls.removeValue(forKey: identity)
        _ = advancePollGeneration(for: identity)
        if let pollID = activePollByIdentity[identity] {
            // Cancellation invalidates the result. The active slot remains occupied until its
            // singleFrame await (and any started conversion) actually returns.
            pollTasks[pollID]?.cancel()
        } else {
            pollGenerations.removeValue(forKey: identity)
        }
    }

    /// 一次性单窗口捕获（公开 SCScreenshotManager，由 `singleFrame` 注入）。
    /// 跨窗口共享两路预算；同一窗口最多一个物理请求，等待中的重复 tick 合并为一条最新意图。
    private func captureSingleFrame(_ target: CaptureTarget,
                                    intervalMilliseconds: Int?,
                                    round: CaptureRoundToken,
                                    generation: UInt64,
                                    drainImmediately: Bool = true) {
        let identity = target.identity
        let request = PendingPoll(identity: identity,
                                  intervalMilliseconds: intervalMilliseconds,
                                  round: round,
                                  generation: generation)
        guard isCurrentPoll(request) else { return }
        if let activeID = activePollByIdentity[identity],
           activePolls[activeID]?.request.generation == generation {
            return
        }
        pendingPolls[identity] = request
        if drainImmediately { drainPendingPolls() }
    }

    private func drainPendingPolls() {
        for (identity, request) in Array(pendingPolls) where !isCurrentPoll(request) {
            pendingPolls.removeValue(forKey: identity)
        }
        while activePolls.count < maxConcurrentPolls {
            let eligible = pendingPolls.values.filter { activePollByIdentity[$0.identity] == nil }
            guard let request = eligible.min(by: pollRequestHasPriority) else { return }
            pendingPolls.removeValue(forKey: request.identity)
            guard let target = desiredTargets[request.identity], isCurrentPoll(request) else { continue }
            beginPoll(request, target: target)
        }
    }

    private func pollRequestHasPriority(_ lhs: PendingPoll, _ rhs: PendingPoll) -> Bool {
        let lhsTarget = desiredTargets[lhs.identity]
        let rhsTarget = desiredTargets[rhs.identity]
        let lhsRank = lhsTarget?.visibility.rank ?? CaptureTargetVisibility.paused.rank
        let rhsRank = rhsTarget?.visibility.rank ?? CaptureTargetVisibility.paused.rank
        if lhsRank != rhsRank { return lhsRank < rhsRank }
        if lhsTarget?.isPriority != rhsTarget?.isPriority { return lhsTarget?.isPriority == true }
        return lhs.identity.journalKey < rhs.identity.journalKey
    }

    private func isCurrentPoll(_ request: PendingPoll) -> Bool {
        guard request.round == round, pollGenerations[request.identity] == request.generation,
              let target = desiredTargets[request.identity] else { return false }
        guard let interval = request.intervalMilliseconds else {
            return target.visibility == .snapshot && snapshotAttempts.contains(request.identity)
        }
        return pollTimers[request.identity] != nil && polledIntervals[request.identity] == interval
    }

    private func advancePollGeneration(for identity: WindowIdentity) -> UInt64 {
        nextPollGeneration &+= 1
        pollGenerations[identity] = nextPollGeneration
        return nextPollGeneration
    }

    private func beginPoll(_ request: PendingPoll, target: CaptureTarget) {
        let base = StreamConfig.build(cellWidth: target.cellWidth,
                                      backingScale: target.backingScale,
                                      sourceSize: target.sourceSize,
                                      tier: .powerSaving)
        let mailbox = self.mailbox(for: request.identity)
        let generation = mailbox.currentGeneration
        let pollID = UUID()
        activePolls[pollID] = ActivePoll(request: request)
        activePollByIdentity[request.identity] = pollID
        let task = Task { [weak self] in
            guard let self else { return }
            guard !Task.isCancelled else {
                self.finishPoll(pollID, request: request, outcome: nil, payload: nil,
                                mailbox: mailbox, mailboxGeneration: generation)
                return
            }
            let outcome = await self.singleFrame(request.identity, base)
            let payload: MetalFrame?
            if case .image(let captured) = outcome,
               !Task.isCancelled,
               self.isCurrentPoll(request) {
                payload = await self.mappedFrame(captured, base: base, target: target)
            }
            else { payload = nil }
            self.finishPoll(pollID, request: request, outcome: outcome, payload: payload,
                            mailbox: mailbox, mailboxGeneration: generation)
        }
        pollTasks[pollID] = task
    }

    private func finishPoll(_ pollID: UUID,
                            request: PendingPoll,
                            outcome: SingleFrameOutcome?,
                            payload: MetalFrame?,
                            mailbox: FrameMailbox<MetalFrame>,
                            mailboxGeneration: UInt64) {
        let isCurrent = isCurrentPoll(request)
        activePolls.removeValue(forKey: pollID)
        pollTasks.removeValue(forKey: pollID)
        if activePollByIdentity[request.identity] == pollID {
            activePollByIdentity.removeValue(forKey: request.identity)
        }
        if pollTimers[request.identity] == nil, pendingPolls[request.identity] == nil {
            pollGenerations.removeValue(forKey: request.identity)
        }
        if isCurrent, let outcome {
            switch outcome {
            case .unavailable:
                break
            case .failed:
                if request.intervalMilliseconds != nil {
                    onFact?(.failed(request.identity, "低频更新捕获失败"))
                }
            case .image:
                // 降级事实只在 startPolling 改变轮询状态时宣布一次；例行轮询帧只驱动重绘。
                // 若每帧都发事实，reducer 侧会把同一个低频间隔反复写回并触发全量同步
                // （布局重建 + 观察者重注册），N 张轮询卡就是 N 次/秒的整轮白做。
                if let payload,
                   mailbox.publish(payload, generation: mailboxGeneration, at: payload.publishedAt) {
                    onFrame?(request.identity)
                }
            }
        }
        drainPendingPolls()
    }

    /// 低频帧与流帧走同一条纹理路径；昂贵的像素缓冲转换和 CGContext 绘制在后台执行。
    private func mappedFrame(_ captured: CGImage, base: StreamConfig, target: CaptureTarget) async -> MetalFrame? {
        let mapping = LowFrequencyImageMapping(image: captured,
                                               base: base,
                                               target: target,
                                               metal: metal,
                                               observer: imageMappingObserver)
        return await Task.detached(priority: .userInitiated) { mapping.makeFrame() }.value
    }

}

/// 单窗口一次捕获的结果。区分"目标已经不在了"与"捕获报错"，否则关窗口会被误报成流失败。
enum SingleFrameOutcome {
    case image(CGImage)
    case unavailable
    case failed
}

/// 目录里已经找不到可共享窗口时的一轮：明确失败，不留下半个 stream（方案 §7.2）。
private final class FailedCaptureRun: CaptureRunning {
    let identity: WindowIdentity
    let runID: CaptureRunID
    var onFirstFrame: ((CaptureRunID, Date) -> Void)?
    var onFailure: ((CaptureRunID, String) -> Void)?
    var onFramePublished: ((CaptureRunID, MetalFrame) -> Void)?
    private let configStore: StreamConfig

    init(request: CaptureRunRequest) {
        identity = request.identity
        runID = request.runID
        configStore = request.config
    }

    var phase: CaptureRunPhase { .stopped }
    var config: StreamConfig { configStore }
    var lastError: String? { "捕获目标已不在当前共享内容列表中" }
    var frameCounts: CaptureFrameCounts { CaptureFrameCounts() }

    @discardableResult
    func start() async -> Bool {
        onFailure?(runID, lastError!)
        return false
    }

    func stop() async {}
    @discardableResult func update(configuration: StreamConfig) async -> Bool { false }
}
