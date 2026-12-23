import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import QuartzCore
import VistileCore

/// 一次几何写入的完整事实：写前 frame、两侧写入的错误码、写后读回、结论。
/// "函数返回成功"不等于窗口到位，偏差也不能自证成部分成功（方案 §6.1）。
struct GeometryWriteReport: Equatable {
    let target: CGRect
    let frameBeforeWrite: CGRect?
    let sizeWriteError: Int
    let positionWriteError: Int
    let readBack: CGRect?
    let outcome: GeometryOutcome
    /// 本次调用真正发起过哪一侧写入：被取消时必须能表达"只改了尺寸、位置还没动"（方案 §5.2）。
    var didWriteSize: Bool = false
    var didWritePosition: Bool = false
    /// 写后读回（含 3×70ms 有界重试）耗了多久：§20.2 要求读回是独立端点，
    /// 不然"写入慢"和"应用刚被改几何时 AX 短暂忙"永远分不开。没做过读回时为 nil。
    var readBackMS: Double? = nil

    var readBackFrame: CGRect? { outcome.readBackFrame }
    var didChangeGeometry: Bool { outcome.didChangeGeometry }
    var isCancelled: Bool {
        if case .cancelled = outcome { return true }
        return false
    }
}

/// 几何写入通道抽象：宿主测试用替身驱动交错与故障注入，真机走 AXWindowResolver（方案 §15.1）。
///
/// 每个写入都必须带着调度器发的许可：MainActor 上"已经取消"这件事，AX 队列自己并不知道，
/// 只有闭包内再查一次才拦得住已经排进队列的命令（方案 §5.2）。
protocol GeometryWriting: AnyObject {
    func currentFrame(of element: AXUIElement) async -> CGRect?
    /// 尺寸 + 位置：只在许可有效时写，被撤销时按真实部分事实回报。
    func apply(frame target: CGRect, element: AXUIElement, permit: GeometryWritePermit) async -> GeometryWriteReport
    /// 仅位置（move-only 路径）：绝不写尺寸，尺寸用实读的当前值（方案 §9.1）。
    func applyPosition(_ origin: CGPoint, element: AXUIElement, permit: GeometryWritePermit) async -> GeometryWriteReport
    func raise(element: AXUIElement) async -> Bool
    func focus(element: AXUIElement) async -> Bool
    /// 最小化状态也是一次真实 AX 变更：与几何写入共用许可校验，撤销时不得执行（方案 §5.2）。
    func setMinimized(_ minimized: Bool, element: AXUIElement, permit: GeometryWritePermit) async -> MinimizeWriteOutcome
    func focusedWindow(pid: pid_t) async -> AXWindowEntry?
    func focusedWindowElement(pid: pid_t) async -> AXUIElement?
    /// 写前直接问窗口一次"位置/尺寸能不能写"：目录快照里的 isMovable/isResizable
    /// 会把读取失败折叠成 false，一次读不到不能当成"窗口不可调整"的事实（方案 §6.1）。
    func geometryWriteability(element: AXUIElement) async -> GeometryWriteability
}

/// 写前事实读取的三种结论。读不到（超时/无响应）不是事实：既不能宣称"可写"，
/// 也不能宣称"不可写"——写入自身的读回才是最终判据。
enum GeometryWriteability: Equatable {
    case writeable
    case sizeNotSettable
    case positionNotSettable
    case unreadable
}

/// 一次几何写入的步骤；顺序即真实 AX 调用顺序，省略的侧表示无需写入。
enum GeometryWriteStep: Equatable {
    case size(CGSize)
    case position(CGPoint)
}

struct GeometryWritePlan: Equatable {
    let steps: [GeometryWriteStep]
    let waitsForShrinkReadBack: Bool

    var writesSize: Bool {
        steps.contains { step in
            if case .size = step { return true }
            return false
        }
    }

    var writesPosition: Bool {
        steps.contains { step in
            if case .position = step { return true }
            return false
        }
    }
}

enum GeometryExpansionDecision: Equatable {
    case expand
    case stop
    case cancelled
}

/// 最小化写入的三种事实（方案 §5.2、§6.4）：
/// - `changed`：真的写入并被读回确认，调用方必须立刻登记可逆副作用；
/// - `notApplied`：尝试过但应用没接受（或读不回），不能宣称已改；
/// - `refused`：许可已撤销，命令根本不该执行——这是"没写过"，不是"写失败"。
enum MinimizeWriteOutcome: Equatable, Sendable {
    case changed
    case notApplied(reason: String)
    case refused(reason: String)

    var didChange: Bool { self == .changed }
}

extension AXWindowResolver: GeometryWriting {}

extension GeometryWriteReport {
    /// 展开阶段可以用实际读回值继续展示；恢复阶段只有 exact 才算结束事务。
    var displayFrame: CGRect { readBackFrame ?? target }
}

enum AXExecutionPriority: Int, Sendable {
    case interactive = 0
    case discovery = 1
}

struct AXExecutorMetricsSnapshot: Equatable {
    let queueWaitCount: UInt64
    let totalQueueWaitMilliseconds: Double
    let maximumQueueWaitMilliseconds: Double
    let executionCount: UInt64
    let totalExecutionMilliseconds: Double
    let maximumExecutionMilliseconds: Double
    let timeoutCount: UInt64
}

/// AX 调用专用执行器：按进程分道（lane），每道内部串行，不同进程互不排队。
///
/// 一条全局队列的问题是队头阻塞：某个应用忙起来（AX 端口不响应）时，它那串读取
/// 每次都要付一次消息超时，而这串读取后面排着全机其它窗口的读取与恢复写入。
/// 分道之后一个忙应用只消耗它自己的道，别的应用照常读；写入与恢复走共享道，
/// 不会被任何进程的发现读取挡住（发现类读取按 pid 入道，交互写入留在共享道）。
///
/// 道内仍按 (priority, sequence) 取活：交互先于发现，单个 job 执行期间不可抢占。
/// 同时在跑的进程道有上限：慢应用一多，线程数跟着道数涨，必须收在有限范围内。
final class AXExecutor: @unchecked Sendable {
    static let shared = AXExecutor()

    /// 道键：进程道（按 pid 分）+ 共享道（拿不到 pid 的调用、所有写入与恢复）。
    enum Lane: Hashable, Sendable {
        case process(pid_t)
        case shared
    }

    /// 同时活动的进程道上限。共享道不受此上限约束：写入与恢复永远优先拿到道。
    static let maximumActiveProcessLanes = 4

    private struct PendingJob {
        let priority: AXExecutionPriority
        let sequence: UInt64
        let enqueuedAt: UInt64
        let work: @Sendable () -> Void
    }

    private struct LaneState {
        var pending: [PendingJob] = []
        var isDraining = false
    }

    private let laneQueue = DispatchQueue(label: "com.misswell.Vistile.ax",
                                          qos: .userInitiated,
                                          attributes: .concurrent,
                                          autoreleaseFrequency: .workItem)
    private let stateLock = NSLock()
    private var lanes: [Lane: LaneState] = [:]
    /// 已在跑（或已派给并发队列）的进程道数量。
    private var activeProcessLanes = 0
    private var parkedProcessLanes: [Lane] = []
    private var nextSequence: UInt64 = 0

    private var queueWaitCount: UInt64 = 0
    private var totalQueueWaitNanoseconds: UInt64 = 0
    private var maximumQueueWaitNanoseconds: UInt64 = 0
    private var executionCount: UInt64 = 0
    private var totalExecutionNanoseconds: UInt64 = 0
    private var maximumExecutionNanoseconds: UInt64 = 0
    private var timeoutCount: UInt64 = 0

    /// 发现类读取的消息超时：目录刷新时目标应用可能正在布局，读慢一点也不要紧，
    /// 但要远小于一次目录预算，避免单个窗口把整轮刷新拖过 2s。
    var discoveryTimeout: TimeInterval = 0.5
    /// 交互类读取的消息超时：用户点了卡片才走到这里，宁可多等一点也不能因为一次忙就放弃。
    var interactiveTimeout: TimeInterval = 1.0

    func timeout(for priority: AXExecutionPriority) -> TimeInterval {
        switch priority {
        case .interactive: return interactiveTimeout
        case .discovery: return discoveryTimeout
        }
    }

    var queuedJobCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return lanes.values.reduce(0) { $0 + $1.pending.count }
    }

    var metricsSnapshot: AXExecutorMetricsSnapshot {
        stateLock.lock()
        defer { stateLock.unlock() }
        return AXExecutorMetricsSnapshot(
            queueWaitCount: queueWaitCount,
            totalQueueWaitMilliseconds: Double(totalQueueWaitNanoseconds) / 1_000_000,
            maximumQueueWaitMilliseconds: Double(maximumQueueWaitNanoseconds) / 1_000_000,
            executionCount: executionCount,
            totalExecutionMilliseconds: Double(totalExecutionNanoseconds) / 1_000_000,
            maximumExecutionMilliseconds: Double(maximumExecutionNanoseconds) / 1_000_000,
            timeoutCount: timeoutCount)
    }

    func submit<T>(priority: AXExecutionPriority = .interactive,
                   pid: pid_t? = nil,
                   _ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            enqueue(lane: Self.lane(for: pid), priority: priority) {
                continuation.resume(returning: work())
            }
        }
    }

    func fire(priority: AXExecutionPriority = .interactive,
              pid: pid_t? = nil,
              _ work: @escaping @Sendable () -> Void) {
        enqueue(lane: Self.lane(for: pid), priority: priority, work: work)
    }

    func recordAXResult(_ error: AXError) {
        guard error == .cannotComplete else { return }
        stateLock.lock()
        timeoutCount &+= 1
        stateLock.unlock()
    }

    private static func lane(for pid: pid_t?) -> Lane {
        // pid 0 是内核，负值/0 都不是真实进程：这类调用一律留在共享道。
        guard let pid, pid > 0 else { return .shared }
        return .process(pid)
    }

    private func enqueue(lane: Lane, priority: AXExecutionPriority,
                         work: @escaping @Sendable () -> Void) {
        stateLock.lock()
        let job = PendingJob(priority: priority, sequence: nextSequence,
                             enqueuedAt: DispatchTime.now().uptimeNanoseconds, work: work)
        nextSequence &+= 1
        var state = lanes[lane] ?? LaneState()
        state.pending.append(job)
        lanes[lane] = state

        var startNow = false
        if !state.isDraining {
            lanes[lane]?.isDraining = true
            if lane == .shared {
                // 共享道（写入/恢复）不受进程道上限约束：永远立刻拿到执行位。
                startNow = true
            } else if activeProcessLanes < Self.maximumActiveProcessLanes {
                activeProcessLanes += 1
                startNow = true
            } else {
                parkedProcessLanes.append(lane)
            }
        }
        stateLock.unlock()

        if startNow {
            laneQueue.async { self.drain(lane) }
        }
    }

    private func drain(_ lane: Lane) {
        while let job = takeNextJob(lane: lane) {
            let startedAt = DispatchTime.now().uptimeNanoseconds
            recordQueueWait(startedAt >= job.enqueuedAt ? startedAt - job.enqueuedAt : 0)
            job.work()
            let finishedAt = DispatchTime.now().uptimeNanoseconds
            recordExecution(finishedAt >= startedAt ? finishedAt - startedAt : 0)
        }
        finishLane(lane)
    }

    private func takeNextJob(lane: Lane) -> PendingJob? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard var state = lanes[lane], !state.pending.isEmpty else { return nil }
        let index = state.pending.indices.min { lhs, rhs in
            let left = state.pending[lhs]
            let right = state.pending[rhs]
            if left.priority != right.priority { return left.priority.rawValue < right.priority.rawValue }
            return left.sequence < right.sequence
        }
        guard let index else { return nil }
        let job = state.pending.remove(at: index)
        lanes[lane] = state
        return job
    }

    /// 一道排空之后：释放进程道名额，并把停在场外的进程道放进来。
    /// 重新起跑的每一道都必须先把 `isDraining` 置真再派发，否则这期间的入队会另派一个
    /// runner，同一道出现两个并发 drain，道内串行与优先级顺序就没了。
    private func finishLane(_ lane: Lane) {
        stateLock.lock()
        var state = lanes[lane] ?? LaneState()
        state.isDraining = false
        lanes[lane] = state

        var toStart: [Lane] = []
        if state.pending.isEmpty {
            lanes.removeValue(forKey: lane)
        } else {
            // 排空与取活之间入队的 job 还在：本道名额不变，立刻再起一轮。
            state.isDraining = true
            lanes[lane] = state
            toStart.append(lane)
        }
        if lane != .shared {
            activeProcessLanes = max(0, activeProcessLanes - 1)
            while activeProcessLanes < Self.maximumActiveProcessLanes, !parkedProcessLanes.isEmpty {
                let next = parkedProcessLanes.removeFirst()
                guard var parked = lanes[next] else { continue }
                if parked.pending.isEmpty { continue }
                if !parked.isDraining {
                    parked.isDraining = true
                    lanes[next] = parked
                }
                activeProcessLanes += 1
                toStart.append(next)
            }
        }
        stateLock.unlock()

        for next in toStart {
            laneQueue.async { self.drain(next) }
        }
    }

    private func recordQueueWait(_ nanoseconds: UInt64) {
        stateLock.lock()
        queueWaitCount &+= 1
        totalQueueWaitNanoseconds &+= nanoseconds
        maximumQueueWaitNanoseconds = max(maximumQueueWaitNanoseconds, nanoseconds)
        stateLock.unlock()
    }

    private func recordExecution(_ nanoseconds: UInt64) {
        stateLock.lock()
        executionCount &+= 1
        totalExecutionNanoseconds &+= nanoseconds
        maximumExecutionNanoseconds = max(maximumExecutionNanoseconds, nanoseconds)
        stateLock.unlock()
    }
}

/// Validates values returned by AX before decoding them. The accessibility server may return a
/// different Core Foundation value when a window disappears or its attributes change mid-query.
enum AXElementValues {
    /// 同一元素的属性合并为一次 AX 往返。单项错误仍由各自的类型检查拒绝。
    /// Fetch related attributes in one AX round trip. Validate each result independently.
    static func attributes(_ element: AXUIElement, _ names: [String],
                           record: (AXError) -> Void = { _ in }) -> [CFTypeRef]? {
        var raw: CFArray?
        let error = AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &raw)
        record(error)
        guard error == .success, let values = raw as? [CFTypeRef], values.count == names.count else {
            return nil
        }
        return values
    }

    static func rect(position: CFTypeRef?, size: CFTypeRef?) -> CGRect? {
        guard let origin = point(from: position), let dimension = self.size(from: size) else { return nil }
        return CGRect(origin: origin, size: dimension)
    }

    static func windowElement(from raw: CFTypeRef?) -> AXUIElement? {
        guard let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(raw, to: AXUIElement.self)
    }

    static func point(from raw: CFTypeRef?) -> CGPoint? {
        guard let value = axValue(from: raw), AXValueGetType(value) == .cgPoint else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(value, .cgPoint, &point) else { return nil }
        return point
    }

    static func size(from raw: CFTypeRef?) -> CGSize? {
        guard let value = axValue(from: raw), AXValueGetType(value) == .cgSize else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(value, .cgSize, &size) else { return nil }
        return size
    }

    private static func axValue(from raw: CFTypeRef?) -> AXValue? {
        guard let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        return unsafeBitCast(raw, to: AXValue.self)
    }
}

/// Retries yield between reads. Each read closure can submit one independent AX job so other work
/// can run while the target application settles after a geometry write.
enum AXReadBackRetry {
    static func read<T>(attempts: Int,
                        gap: TimeInterval,
                        accepts: (T) -> Bool = { _ in true },
                        canRetry: () -> Bool = { true },
                        read: () async -> T?) async -> T? {
        guard attempts > 0 else { return nil }
        var latest: T?
        for attempt in 0..<attempts {
            if let value = await read() {
                latest = value
                if accepts(value) { return value }
            }
            guard attempt < attempts - 1, canRetry(), !Task.isCancelled else { break }
            do { try await Task.sleep(for: .seconds(gap)) } catch { break }
            guard canRetry() else { break }
        }
        return latest
    }
}

/// 一个 AX 窗口句柄 + 读取时的快照。句柄只在同一次解析内使用。
struct AXWindowEntry {
    let snapshot: AXWindowSnapshot
    let element: AXUIElement
}

/// 公开辅助功能接口封装。不使用任何私有 API，也不假设可以拿到 CGWindowID。
final class AXWindowResolver: @unchecked Sendable {
    private enum GeometryWritePreparation {
        case cancelledBeforeWrite
        case unreadable
        case unchanged(CGRect)
        case cancelledAfterSize(before: CGRect, sizeError: Int)
        case cancelledAfterPosition(before: CGRect, positionError: Int)
        case awaitingShrink(before: CGRect, sizeError: Int)
        case positionWritten(before: CGRect, positionError: Int)
        case written(before: CGRect, sizeError: Int?, positionError: Int?)
    }

    private enum PositionWritePreparation {
        case cancelled
        case unreadable
        case written(before: CGRect, error: Int)
        case unchanged(CGRect)
    }

    private let executor: AXExecutor
    private let geometryTolerance: CGFloat

    init(executor: AXExecutor = .shared, geometryTolerance: CGFloat = 2) {
        self.executor = executor
        self.geometryTolerance = geometryTolerance
    }

    // MARK: - 只读

    func applicationElement(pid: pid_t, priority: AXExecutionPriority = .interactive) -> AXUIElement {
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, Float(executor.timeout(for: priority)))
        return element
    }

    /// 读取某进程的全部窗口。不支持 AX 的应用返回空数组，调用方据此降级为 previewOnly。
    func windows(pid: pid_t) async -> [AXWindowEntry] {
        let elements: [AXUIElement] = await executor.submit(priority: .discovery, pid: pid) {
            let app = self.applicationElement(pid: pid, priority: .discovery)
            guard let raw = self.copy(app, kAXWindowsAttribute),
                  let array = raw as? [AXUIElement] else { return [] }
            return array
        }

        var entries: [AXWindowEntry] = []
        entries.reserveCapacity(elements.count)
        for (index, element) in elements.enumerated() {
            let entry = await executor.submit(priority: .discovery, pid: pid) {
                AXUIElementSetMessagingTimeout(element, Float(self.executor.timeout(for: .discovery)))
                return AXWindowEntry(snapshot: self.snapshot(of: element, index: index), element: element)
            }
            entries.append(entry)
        }
        return entries
    }

    /// AXWindows 为空时，仅复核之前已绑定的窗口，避免误用同进程的另一个焦点窗口。
    /// When AXWindows is empty, revalidate the bound window instead of guessing from app focus.
    func recoveredWindow(pid: pid_t, element: AXUIElement, index: Int) async -> AXWindowEntry? {
        await executor.submit(priority: .discovery, pid: pid) {
            self.bound(element, .discovery)
            guard self.string(element, kAXRoleAttribute) == kAXWindowRole,
                  self.boolean(element, kAXMinimizedAttribute) != nil else { return nil }
            let snapshot = self.snapshot(of: element, index: index)
            guard !snapshot.isSheetLike, snapshot.frame != nil else { return nil }
            return AXWindowEntry(snapshot: snapshot, element: element)
        }
    }

    func focusedWindow(pid: pid_t) async -> AXWindowEntry? {
        await executor.submit(pid: pid) {
            let app = self.applicationElement(pid: pid)
            guard let raw = self.copy(app, kAXFocusedWindowAttribute),
                  let element = AXElementValues.windowElement(from: raw) else { return nil }
            AXUIElementSetMessagingTimeout(element, Float(self.executor.timeout(for: .interactive)))
            return AXWindowEntry(snapshot: self.snapshot(of: element, index: -1), element: element)
        }
    }

    func focusedWindowElement(pid: pid_t) async -> AXUIElement? {
        await executor.submit(pid: pid) {
            let app = self.applicationElement(pid: pid)
            guard let raw = self.copy(app, kAXFocusedWindowAttribute),
                  let element = AXElementValues.windowElement(from: raw) else { return nil }
            AXUIElementSetMessagingTimeout(element, Float(self.executor.timeout(for: .interactive)))
            return element
        }
    }

    /// 该窗口是否挂着需要用户处理的 Sheet（方案 §8.2.4）：只读公开属性，不做任何关闭动作。
    /// 公开 SDK 里没有 "AXSheets" 这个属性（实测 AppKit 窗口的属性表里不存在）；
    /// 真实的公开事实是：附着的 sheet 会作为窗口的一个 child 出现、role 为 AXSheet。
    /// 读不到一律按"没有"回答：不能因为读不到就替产品宣称阻塞，也不能拿它当拒绝的理由。
    func hasAttachedSheet(element: AXUIElement) async -> Bool {
        await executor.submit {
            self.bound(element)
            guard let children = self.copy(element, kAXChildrenAttribute) as? [AXUIElement] else { return false }
            for child in children where self.string(child, kAXRoleAttribute) == NSAccessibility.Role.sheet.rawValue {
                return true
            }
            return false
        }
    }

    private func snapshot(of element: AXUIElement, index: Int) -> AXWindowSnapshot {
        AXWindowSnapshot(index: index,
                         frame: frame(of: element),
                         title: string(element, kAXTitleAttribute) ?? "",
                         role: string(element, kAXRoleAttribute) ?? "AXWindow",
                         subrole: string(element, kAXSubroleAttribute),
                         isMinimized: boolean(element, kAXMinimizedAttribute) ?? false,
                         isMain: boolean(element, kAXMainAttribute) ?? false,
                         isFocused: boolean(element, kAXFocusedAttribute) ?? false,
                         isMovable: settable(element, kAXPositionAttribute),
                         isResizable: settable(element, kAXSizeAttribute))
    }

    /// AX frame：左上原点的全局坐标，与 CG 全局坐标系一致。
    /// 同步版本只允许在 AX 执行队列或启动恢复路径上使用；主线程请用 currentFrame。
    func frame(of element: AXUIElement) -> CGRect? {
        var timedOut = false
        if let pair = AXElementValues.attributes(element, [kAXPositionAttribute, kAXSizeAttribute], record: {
            executor.recordAXResult($0)
            timedOut = $0 == .cannotComplete
        }),
           let rect = AXElementValues.rect(position: pair[0], size: pair[1]) { return rect }
        guard !timedOut, let position = copy(element, kAXPositionAttribute),
              let size = copy(element, kAXSizeAttribute) else { return nil }
        return AXElementValues.rect(position: position, size: size)
    }

    /// 主线程安全的读取：跨进程调用放到 AX 队列，避免通知密集时卡住 UI。
    func currentFrame(of element: AXUIElement) async -> CGRect? {
        await executor.submit { self.bound(element); return self.frame(of: element) }
    }

    // MARK: - 写入（每一步都读回，每一步都查许可）

    /// 设置几何：同屏向外扩展先定位，缩小先调尺寸。偏差最多补偿一次。
    /// 写前读不到 frame 就不写：没有基准就无法判断这次写入到底改了什么。
    ///
    /// 许可检查全部发生在 AX 队列内部：入队之后被取消的操作不能再靠"入队前查过"来阻止真实写入。
    func apply(frame target: CGRect, element: AXUIElement, permit: GeometryWritePermit) async -> GeometryWriteReport {
        let clamped = target.standardized
        bound(element)
        let first = await writeOnce(clamped, element: element, permit: permit)
        if first.isCancelled { return first }
        guard let before = first.frameBeforeWrite,
              needsCompensation(first, before: before) else { return first }
        guard permit.isGranted else {
            // 已经动过窗口才被取消：回报真实部分事实，让补偿按这些事实回位。
            return Self.cancelledReport(target: clamped, before: before,
                                        wroteSize: first.didWriteSize,
                                        wrotePosition: first.didWritePosition,
                                        readBack: first.readBack,
                                        sizeError: first.sizeWriteError,
                                        positionError: first.positionWriteError,
                                        readBackMS: first.readBackMS)
        }
        // 跨不同 scaling 的显示器常见"位置被接受但尺寸被应用重算"：补偿一次，最多一次。
        let compensated = await writeOnce(clamped, element: element, permit: permit)
        return Self.combinedReport(first: first, compensated: compensated)
    }

    /// 两次写入的结论合并：补偿真正改善了落点时采用补偿结果，否则保留第一次的事实。
    /// 判定只看"离目标更近"，不看成败字面——失败字面会把一次已经到位的写入说成没发生过。
    static func preferredReport(first: GeometryWriteReport,
                                compensated: GeometryWriteReport) -> GeometryWriteReport {
        guard let firstRead = first.readBack, let secondRead = compensated.readBack else {
            // 补偿读不回：第一次的读回才是唯一证据。
            return first.readBack != nil ? first : compensated
        }
        if case .exact = compensated.outcome { return compensated }
        let firstDeviation = deviation(first.target, firstRead)
        let secondDeviation = deviation(compensated.target, secondRead)
        // 严格更近才换：两次落点相同时，第一次的结论才带着"窗口确实变过"这件事，
        // 换成补偿的 unchangedByWrite 会把已发生的改变说成没发生。
        guard secondDeviation < firstDeviation else { return first }
        return compensated
    }

    /// 合并补偿写回前后的完整事实：任一段真正写过的侧都必须保留，读回耗时累计。
    /// 补偿中途被撤销时仍按两段并集回报已发生的写入与最后读回。
    static func combinedReport(first: GeometryWriteReport,
                               compensated: GeometryWriteReport) -> GeometryWriteReport {
        let elapsed = (first.readBackMS ?? 0) + (compensated.readBackMS ?? 0)
        if compensated.isCancelled {
            return Self.cancelledReport(target: first.target,
                                        before: first.frameBeforeWrite ?? compensated.frameBeforeWrite,
                                        wroteSize: first.didWriteSize || compensated.didWriteSize,
                                        wrotePosition: first.didWritePosition || compensated.didWritePosition,
                                        readBack: compensated.readBack ?? first.readBack,
                                        sizeError: compensated.didWriteSize
                                            ? compensated.sizeWriteError : first.sizeWriteError,
                                        positionError: compensated.didWritePosition
                                            ? compensated.positionWriteError : first.positionWriteError,
                                        readBackMS: elapsed)
        }
        // 补偿不得抹掉第一次已发生的改变。实机反例（0.1.53 探针，DeepSeek Harness）：
        // 第一次把位置从 46,106 挪到 58,246、尺寸被应用拒绝（constrained）；补偿再写一次，
        // 此时 before 已是 58,246，写后一致 ⇒ unchangedByWrite，整笔判"目标未被接受"并回滚。
        // 但那个读回本来就落在主区内，本该提交。补偿只在"确实改善了落点"时才覆盖结论。
        var preferred = Self.preferredReport(first: first, compensated: compensated)
        preferred.didWriteSize = first.didWriteSize || compensated.didWriteSize
        preferred.didWritePosition = first.didWritePosition || compensated.didWritePosition
        preferred.readBackMS = elapsed
        return preferred
    }

    /// 仅移动路径：只写 position，尺寸保持实读的当前值（方案 §9.1）。
    /// "读回晚一拍"的补偿重试在协调器的写入通道里统一做（对真实与替身写入器一致）。
    func applyPosition(_ origin: CGPoint,
                       element: AXUIElement,
                       permit: GeometryWritePermit) async -> GeometryWriteReport {
        await writePositionOnce(origin, element: element, permit: permit)
    }

    private func writePositionOnce(_ origin: CGPoint,
                                   element: AXUIElement,
                                   permit: GeometryWritePermit) async -> GeometryWriteReport {
        let targetOrigin = origin
        let preparation = await executor.submit {
            self.bound(element)
            guard permit.isGranted else {
                return PositionWritePreparation.cancelled
            }
            guard let before = self.frame(of: element) else {
                return PositionWritePreparation.unreadable
            }
            if before.origin == targetOrigin { return PositionWritePreparation.unchanged(before) }
            // 目标矩形只是给判定用；真实尺寸来自写前实读，绝不为了"看着像主区"而裁小。
            return PositionWritePreparation.written(before: before,
                                                    error: self.writePosition(origin, element: element, permit: permit))
        }

        let targetSize: CGSize
        if case let .written(before, _) = preparation {
            targetSize = before.size
        } else {
            targetSize = .zero
        }
        let target = CGRect(origin: targetOrigin, size: targetSize)
        switch preparation {
        case let .unchanged(frame):
            return GeometryWriteReport(target: frame, frameBeforeWrite: frame, sizeWriteError: 0,
                                       positionWriteError: 0, readBack: frame, outcome: .exact(readBack: frame))
        case .cancelled:
            return Self.cancelledReport(target: target, before: nil, wroteSize: false,
                                        wrotePosition: false, readBack: nil)
        case .unreadable:
            return GeometryWriteReport(target: target, frameBeforeWrite: nil,
                                       sizeWriteError: Int(AXError.cannotComplete.rawValue),
                                       positionWriteError: Int(AXError.cannotComplete.rawValue),
                                       readBack: nil, outcome: .unreadable)
        case let .written(before, positionError):
            let readBackStarted = CACurrentMediaTime()
            let readBack = await readBackFrame(element, permit: permit) { frame in
                abs(frame.minX - targetOrigin.x) <= 1 && abs(frame.minY - targetOrigin.y) <= 1
            }
            let elapsed = (CACurrentMediaTime() - readBackStarted) * 1000
            guard permit.isGranted else {
                return Self.cancelledReport(target: target, before: before, wroteSize: false,
                                            wrotePosition: true, readBack: readBack, readBackMS: elapsed)
            }
            var report = Self.classify(target: target, before: before, sizeError: 0,
                                       positionError: positionError, readBack: readBack,
                                       tolerance: geometryTolerance)
            report.didWriteSize = false
            report.didWritePosition = true
            report.readBackMS = elapsed
            return report
        }
    }

    static func sameSize(_ a: CGSize, _ b: CGSize) -> Bool {
        abs(a.width - b.width) <= 0.5 && abs(a.height - b.height) <= 0.5
    }

    /// 纯逻辑写入计划：增长时若原地扩大后的矩形越过目标边界，
    /// 且前后窗口同屏、原窗口完整位于目标内，则先移到目标 origin 再扩大；
    /// 跨屏或原窗口不在目标内保持尺寸优先。缩小始终沿用先写尺寸、读回收敛后再移动的策略。
    static func geometryWritePlan(before: CGRect,
                                  target: CGRect,
                                  screenFrames: @autoclosure () -> [CGRect],
                                  tolerance: CGFloat) -> GeometryWritePlan {
        let resize = !sameSize(before.size, target.size)
        let move = before.origin != target.origin
        let shrinking = resize && (before.width > target.width + tolerance ||
                                   before.height > target.height + tolerance)
        var steps: [GeometryWriteStep] = []
        if resize { steps.append(.size(target.size)) }
        if move { steps.append(.position(target.origin)) }
        // 只有向左上扩展、原窗和目标完整落在同屏时才查询显示器，常规写入不增加 IPC。
        if resize, move, !shrinking, target.contains(before),
           screenFrames().contains(where: { $0.contains(target) }) {
            steps.reverse()
        }
        return GeometryWritePlan(steps: steps, waitsForShrinkReadBack: shrinking)
    }

    static func expansionDecision(afterPositionReadBack readBack: CGRect?,
                                  targetOrigin: CGPoint,
                                  permitGranted: Bool) -> GeometryExpansionDecision {
        guard permitGranted else { return .cancelled }
        guard let readBack, Self.isAtOrigin(readBack, targetOrigin) else { return .stop }
        return .expand
    }

    private static func isAtOrigin(_ frame: CGRect, _ origin: CGPoint) -> Bool {
        abs(frame.minX - origin.x) <= 1 && abs(frame.minY - origin.y) <= 1
    }

    private static func screenFrames(intersecting target: CGRect) -> [CGRect] {
        var display: CGDirectDisplayID = 0
        var count: UInt32 = 0
        guard CGGetDisplaysWithRect(target, 1, &display, &count) == .success, count == 1 else { return [] }
        return [CGDisplayBounds(display)]
    }

    private func writeOnce(_ target: CGRect,
                           element: AXUIElement,
                           permit: GeometryWritePermit) async -> GeometryWriteReport {
        let preparation = await executor.submit {
            self.bound(element)
            guard permit.isGranted else { return GeometryWritePreparation.cancelledBeforeWrite }
            guard let before = self.frame(of: element) else { return GeometryWritePreparation.unreadable }

            let plan = Self.geometryWritePlan(before: before,
                                              target: target,
                                              screenFrames: Self.screenFrames(intersecting: target),
                                              tolerance: self.geometryTolerance)
            guard let firstStep = plan.steps.first else { return .unchanged(before) }
            switch firstStep {
            case let .position(origin):
                let positionError = self.writePosition(origin, element: element, permit: permit)
                guard permit.isGranted else {
                    return .cancelledAfterPosition(before: before, positionError: positionError)
                }
                guard plan.writesSize else {
                    return .written(before: before, sizeError: nil, positionError: positionError)
                }
                return .positionWritten(before: before, positionError: positionError)
            case .size:
                let sizeError = self.writeSize(target.size, element: element, permit: permit)
                guard permit.isGranted else {
                    return .cancelledAfterSize(before: before, sizeError: sizeError)
                }
                // 缩小尚未生效时，应用可能按旧尺寸把位置限制在屏幕边缘。
                // 其余尺寸优先写入仍在同一个 AX job 内完成。
                if plan.waitsForShrinkReadBack {
                    return .awaitingShrink(before: before, sizeError: sizeError)
                }
                let positionError = plan.writesPosition
                    ? self.writePosition(target.origin, element: element, permit: permit)
                    : nil
                return GeometryWritePreparation.written(before: before, sizeError: sizeError,
                                                        positionError: positionError)
            }
        }

        switch preparation {
        case let .unchanged(frame):
            return GeometryWriteReport(target: target, frameBeforeWrite: frame, sizeWriteError: 0,
                                       positionWriteError: 0, readBack: frame, outcome: .exact(readBack: frame))
        case .cancelledBeforeWrite:
            return Self.cancelledReport(target: target, before: nil, wroteSize: false,
                                        wrotePosition: false, readBack: nil)
        case .unreadable:
            return GeometryWriteReport(target: target, frameBeforeWrite: nil,
                                       sizeWriteError: Int(AXError.cannotComplete.rawValue),
                                       positionWriteError: Int(AXError.cannotComplete.rawValue),
                                       readBack: nil, outcome: .unreadable)
        case let .cancelledAfterSize(before, sizeError):
            let readBackStarted = CACurrentMediaTime()
            let readBack = await readBackFrame(element, permit: permit)
            return Self.cancelledReport(target: target, before: before, wroteSize: true,
                                        wrotePosition: false, readBack: readBack, sizeError: sizeError,
                                        readBackMS: (CACurrentMediaTime() - readBackStarted) * 1000)
        case let .cancelledAfterPosition(before, positionError):
            let readBackStarted = CACurrentMediaTime()
            let readBack = await readBackFrame(element, permit: permit)
            return Self.cancelledReport(target: target, before: before, wroteSize: false,
                                        wrotePosition: true, readBack: readBack,
                                        positionError: positionError,
                                        readBackMS: (CACurrentMediaTime() - readBackStarted) * 1000)
        case let .awaitingShrink(before, sizeError):
            let readBackStarted = CACurrentMediaTime()
            let shrunk = await readBackFrame(element, permit: permit) { frame in
                frame.width <= target.width + 1 && frame.height <= target.height + 1
            }
            if let shrunk, shrunk.origin == target.origin, permit.isGranted {
                return await readAfterGeometryWrite(target, before: before, element: element, permit: permit,
                                                    sizeError: sizeError, positionError: nil,
                                                    readBackStarted: readBackStarted)
            }
            let positionError: Int? = await executor.submit {
                guard permit.isGranted else { return nil }
                return self.writePosition(target.origin, element: element, permit: permit)
            }
            guard let positionError else {
                return Self.cancelledReport(target: target, before: before, wroteSize: true,
                                            wrotePosition: false, readBack: shrunk, sizeError: sizeError,
                                            readBackMS: (CACurrentMediaTime() - readBackStarted) * 1000)
            }
            return await readAfterGeometryWrite(target, before: before, element: element, permit: permit,
                                                sizeError: sizeError, positionError: positionError,
                                                readBackStarted: readBackStarted)
        case let .positionWritten(before, positionError):
            return await expandAfterPosition(target, before: before, element: element,
                                             permit: permit, positionError: positionError)
        case let .written(before, sizeError, positionError):
            return await readAfterGeometryWrite(target, before: before, element: element, permit: permit,
                                                sizeError: sizeError, positionError: positionError,
                                                readBackStarted: CACurrentMediaTime())
        }
    }

    /// 先移动后增长：必须读回确认窗口已到目标 origin，才提交尺寸写入；
    /// 中途撤销或位置未到位时停止扩大，避免仍从旧 origin 扩大造成越界闪跳。
    private func expandAfterPosition(_ target: CGRect,
                                     before: CGRect,
                                     element: AXUIElement,
                                     permit: GeometryWritePermit,
                                     positionError: Int) async -> GeometryWriteReport {
        let readBackStarted = CACurrentMediaTime()
        let moved = await readBackFrame(element, permit: permit) { frame in
            Self.isAtOrigin(frame, target.origin)
        }
        let decision = Self.expansionDecision(afterPositionReadBack: moved,
                                              targetOrigin: target.origin,
                                              permitGranted: permit.isGranted)
        switch decision {
        case .cancelled:
            return Self.cancelledReport(target: target, before: before, wroteSize: false,
                                        wrotePosition: true, readBack: moved,
                                        positionError: positionError,
                                        readBackMS: (CACurrentMediaTime() - readBackStarted) * 1000)
        case .stop:
            var report = Self.classify(target: target, before: before,
                                       sizeError: Int(AXError.success.rawValue),
                                       positionError: positionError,
                                       readBack: moved, tolerance: geometryTolerance)
            report.didWriteSize = false
            report.didWritePosition = true
            report.readBackMS = (CACurrentMediaTime() - readBackStarted) * 1000
            return report
        case .expand:
            let sizeError: Int? = await executor.submit {
                self.bound(element)
                guard permit.isGranted else { return nil }
                return self.writeSize(target.size, element: element, permit: permit)
            }
            guard let sizeError else {
                return Self.cancelledReport(target: target, before: before, wroteSize: false,
                                            wrotePosition: true, readBack: moved,
                                            positionError: positionError,
                                            readBackMS: (CACurrentMediaTime() - readBackStarted) * 1000)
            }
            return await readAfterGeometryWrite(target, before: before, element: element, permit: permit,
                                                sizeError: sizeError, positionError: positionError,
                                                readBackStarted: readBackStarted)
        }
    }

    private func readAfterGeometryWrite(_ target: CGRect,
                                        before: CGRect,
                                        element: AXUIElement,
                                        permit: GeometryWritePermit,
                                        sizeError: Int?,
                                        positionError: Int?,
                                        readBackStarted: CFTimeInterval) async -> GeometryWriteReport {
        let readBack = await readBackFrame(element, permit: permit) { frame in
            Self.deviation(target, frame) <= 1 &&
                abs(frame.maxX - target.maxX) <= 1 && abs(frame.maxY - target.maxY) <= 1
        }
        let elapsed = (CACurrentMediaTime() - readBackStarted) * 1000
        guard permit.isGranted else {
            return Self.cancelledReport(target: target, before: before, wroteSize: sizeError != nil,
                                        wrotePosition: positionError != nil, readBack: readBack, sizeError: sizeError ?? 0,
                                        positionError: positionError ?? Int(AXError.success.rawValue),
                                        readBackMS: elapsed)
        }
        var report = Self.classify(target: target, before: before, sizeError: sizeError ?? 0,
                                   positionError: positionError ?? 0, readBack: readBack,
                                   tolerance: geometryTolerance)
        report.didWriteSize = sizeError != nil
        report.didWritePosition = positionError != nil
        report.readBackMS = elapsed
        return report
    }

    /// 取消后的回报：错误码记为"未执行"，但已写入侧与读回事实原样保留。
    static func cancelledReport(target: CGRect,
                                before: CGRect?,
                                wroteSize: Bool,
                                wrotePosition: Bool,
                                readBack: CGRect?,
                                sizeError: Int = Int(AXError.success.rawValue),
                                positionError: Int = Int(AXError.success.rawValue),
                                readBackMS: Double? = nil) -> GeometryWriteReport {
        GeometryWriteReport(target: target, frameBeforeWrite: before,
                            sizeWriteError: wroteSize ? sizeError : Int(AXError.cannotComplete.rawValue),
                            positionWriteError: wrotePosition ? positionError : Int(AXError.cannotComplete.rawValue),
                            readBack: readBack,
                            outcome: .cancelled(wroteSize: wroteSize, wrotePosition: wrotePosition, readBack: readBack),
                            didWriteSize: wroteSize, didWritePosition: wrotePosition,
                            readBackMS: readBackMS)
    }

    /// AX 可能先读回旧尺寸或动画中的位置。到位即返回；等待后仍有偏差，则用最后的实读判定。
    private func readBackFrame(_ element: AXUIElement, permit: GeometryWritePermit,
                               accepts: (CGRect) -> Bool = { _ in true }) async -> CGRect? {
        await AXReadBackRetry.read(attempts: 5, gap: 0.07, accepts: accepts,
                                   canRetry: { permit.isGranted }) {
            await self.executor.submit {
                self.bound(element)
                return self.frame(of: element)
            }
        }
    }

    /// 写前事实：分别读 kAXSize / kAXPosition 的可写性。任一读不到就整体按"读不到"回报，
    /// 因为把半次读取拼成结论同样是把读失败当事实（方案 §6.1）。
    func geometryWriteability(element: AXUIElement) async -> GeometryWriteability {
        await executor.submit {
            self.bound(element)
            guard let size = self.settable(element, kAXSizeAttribute),
                  let position = self.settable(element, kAXPositionAttribute) else { return .unreadable }
            if !size { return .sizeNotSettable }
            if !position { return .positionNotSettable }
            return .writeable
        }
    }

    /// 只有"确实发生了变化但没到位"才值得再补偿一次；完全没变化说明被拒绝，重试只会白等。
    private func needsCompensation(_ report: GeometryWriteReport, before: CGRect) -> Bool {
        guard case .constrained = report.outcome else { return false }
        return report.readBackFrame != nil
    }

    /// 结论判定：exact 只在容差内；被拒绝或读不回都不能宣称成功（方案 §6.1）。
    /// 读回优先于错误码：-25204 这类"无法完成"的报错在实机上窗口可能已经到位
    /// （run10：Chrome 位置写入报 -25204，读回 66,184 ≈ 目标 66,183）。此时宣布失败
    /// 会把一个已经在目标位的窗口拉回去——错误码不许覆盖读回证据。
    static func classify(target: CGRect,
                         before: CGRect,
                         sizeError: Int,
                         positionError: Int,
                         readBack: CGRect?,
                         tolerance: CGFloat) -> GeometryWriteReport {
        let outcome: GeometryOutcome
        let sizeFailed = sizeError != Int(AXError.success.rawValue)
        let positionFailed = positionError != Int(AXError.success.rawValue)
        if let readBack, Self.deviation(target, readBack) <= tolerance {
            // 读回是事实：只要落点在容差内就是 exact，哪怕这次写入报了错。
            outcome = .exact(readBack: readBack)
        } else if sizeFailed || positionFailed {
            outcome = .rejected(sizeFailed ? .sizeWrite(code: sizeError) : .positionWrite(code: positionError))
        } else if let readBack {
            if readBack != before {
                // 有明确证据说明应用接受了部分写入（多为自身尺寸约束）：不等于回到目标，也不等于失败。
                outcome = .constrained(readBack: readBack)
            } else {
                outcome = .rejected(.unchangedByWrite(previous: before))
            }
        } else {
            outcome = .unreadable
        }
        return GeometryWriteReport(target: target, frameBeforeWrite: before,
                                   sizeWriteError: sizeError, positionWriteError: positionError,
                                   readBack: readBack, outcome: outcome)
    }

    static func deviation(_ a: CGRect, _ b: CGRect) -> CGFloat {
        max(abs(a.origin.x - b.origin.x), abs(a.origin.y - b.origin.y),
            abs(a.width - b.width), abs(a.height - b.height))
    }

    /// 修改最小化状态：写后读回确认，不返回未验证的成功。
    ///
    /// 许可是在 AX 执行队列**内部**再查一次（方案 §5.2）：命令可能已经排进队列，
    /// MainActor 上的"已取消"传不到这里，只有真正开始执行前那一次检查才拦得住。
    func setMinimized(_ minimized: Bool,
                      element: AXUIElement,
                      permit: GeometryWritePermit) async -> MinimizeWriteOutcome {
        let refusal: MinimizeWriteOutcome? = await executor.submit {
            self.bound(element)
            guard permit.isGranted else {
                return .refused(reason: "写入许可已撤销，未改动最小化状态")
            }
            let error = AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString,
                                                     minimized ? kCFBooleanTrue : kCFBooleanFalse)
            self.executor.recordAXResult(error)
            guard error == .success else {
                return .notApplied(reason: "写入 kAXMinimized 报错 \(error.rawValue)")
            }
            return nil
        }
        if let refusal { return refusal }
        return await Self.confirmMinimized(minimized, canRetry: { permit.isGranted }) {
            await self.executor.submit {
                self.bound(element)
                return self.boolean(element, kAXMinimizedAttribute)
            }
        }
    }

    // Dock 动画期间可能短暂读回旧状态。只重读，不重复写入或占住 AX 队列。
    // During a Dock animation only retry the read, releasing the AX queue between samples.
    static func confirmMinimized(_ expected: Bool, gap: TimeInterval = 0.06,
                                 canRetry: () -> Bool, read: () async -> Bool?) async -> MinimizeWriteOutcome {
        let value = await AXReadBackRetry.read(attempts: 8, gap: gap, accepts: { $0 == expected },
                                               canRetry: canRetry, read: read)
        guard let value else { return .notApplied(reason: "写后读不到 kAXMinimized，不能宣称已改") }
        guard value == expected else {
            return .notApplied(reason: "写后读回最小化=\(value)，与目标 \(expected) 不符")
        }
        return .changed
    }

    // OpenCode 开启增强辅助功能后会分别动画化位置和尺寸，导致两次写入互相覆盖。
    // Scope the workaround to a single synchronous OpenCode write, never across a suspension.
    static func withDirectGeometryWrite<T>(bundleID: String?, voiceOver: @autoclosure () -> Bool,
                                           enhanced: () -> Bool?, setEnhanced: (Bool) -> Void,
                                           write: () -> T) -> T {
        guard bundleID == "ai.opencode.desktop.dev" || bundleID == "ai.opencode.desktop",
              !voiceOver(), enhanced() == true else { return write() }
        // 应用可能返回 attributeUnsupported 却已生效，恢复以读回为准。
        // The app can return attributeUnsupported despite applying the change.
        defer {
            setEnhanced(true)
            if enhanced() == false { setEnhanced(true) }
        }
        setEnhanced(false)
        return write()
    }

    private func writeGeometry(_ value: AXValue, attribute: String, element: AXUIElement,
                               permit: GeometryWritePermit) -> Int {
        let pid = pid(of: element)
        let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        lazy var app = applicationElement(pid: pid)
        let key = "AXEnhancedUserInterface"
        let error: AXError = Self.withDirectGeometryWrite(
            bundleID: bundle, voiceOver: NSWorkspace.shared.isVoiceOverEnabled,
            enhanced: { self.boolean(app, key) },
            setEnhanced: { enabled in
                AXUIElementSetAttributeValue(app, key as CFString, enabled ? kCFBooleanTrue : kCFBooleanFalse)
            },
            write: {
                guard permit.isGranted else { return .cannotComplete }
                return AXUIElementSetAttributeValue(element, attribute as CFString, value)
            })
        executor.recordAXResult(error)
        return Int(error.rawValue)
    }

    private func writeSize(_ size: CGSize, element: AXUIElement, permit: GeometryWritePermit) -> Int {
        var value = size
        guard let axValue = AXValueCreate(.cgSize, &value) else { return Int(AXError.invalidUIElement.rawValue) }
        return writeGeometry(axValue, attribute: kAXSizeAttribute, element: element, permit: permit)
    }

    private func writePosition(_ origin: CGPoint, element: AXUIElement, permit: GeometryWritePermit) -> Int {
        var value = origin
        guard let axValue = AXValueCreate(.cgPoint, &value) else { return Int(AXError.invalidUIElement.rawValue) }
        return writeGeometry(axValue, attribute: kAXPositionAttribute, element: element, permit: permit)
    }

    /// 公开 Raise action；是否足以稳定压过其他应用窗口需要 P0 实测。
    func raise(element: AXUIElement) async -> Bool {
        await executor.submit {
            self.bound(element)
            let error = AXUIElementPerformAction(element, kAXRaiseAction as CFString)
            self.executor.recordAXResult(error)
            return error == .success
        }
    }

    func focus(element: AXUIElement) async -> Bool {
        await executor.submit {
            self.bound(element)
            let app = self.applicationElement(pid: self.pid(of: element))
            let error = AXUIElementSetAttributeValue(app, kAXFocusedWindowAttribute as CFString, element)
            self.executor.recordAXResult(error)
            guard error == .success else { return false }
            if let focused = self.copy(app, kAXFocusedWindowAttribute) {
                return CFEqual(focused, element)
            }
            return false
        }
    }


    /// 给元素设本次调用档位的消息超时。元素引用是每次跨进程读写各自携带超时的，
    /// 写路径此前只依赖调用前那次设置（目录读取会重设），这里统一在每个 job 开头再设一次，
    /// 避免"上一次读改写过的超时"漏到写路径上。
    @discardableResult
    private func bound(_ element: AXUIElement, _ priority: AXExecutionPriority = .interactive) -> AXUIElement {
        AXUIElementSetMessagingTimeout(element, Float(executor.timeout(for: priority)))
        return element
    }

    // MARK: - 属性原语

    private func copy(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        executor.recordAXResult(error)
        guard error == .success else { return nil }
        return value
    }

    private func string(_ element: AXUIElement, _ attribute: String) -> String? {
        copy(element, attribute) as? String
    }

    private func boolean(_ element: AXUIElement, _ attribute: String) -> Bool? {
        guard let value = copy(element, attribute) else { return nil }
        if let number = value as? NSNumber { return number.boolValue }
        return nil
    }

    private func settable(_ element: AXUIElement, _ attribute: String) -> Bool? {
        var flag: DarwinBoolean = false
        let error = AXUIElementIsAttributeSettable(element, attribute as CFString, &flag)
        executor.recordAXResult(error)
        guard error == .success else { return nil }
        return flag.boolValue
    }

    private func pid(of element: AXUIElement) -> pid_t {
        var processID: pid_t = 0
        let error = AXUIElementGetPid(element, &processID)
        executor.recordAXResult(error)
        return processID
    }
}

extension AXWindowSnapshot {
    /// 只有属性可读且位置/尺寸可写时，才允许几何事务。
    var supportsGeometryWrite: Bool {
        isMovable == true && isResizable == true
    }
}
