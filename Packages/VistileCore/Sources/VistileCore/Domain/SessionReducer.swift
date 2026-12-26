import Foundation
import CoreGraphics

/// 单一 reducer：所有输入进入这里，状态与 effect 一起决定（方案 §7）。
/// View、捕获回调、AX 回调都不得自行维护布尔状态。
public enum SessionReducer {
    public static func reduce(_ state: inout SessionState, _ event: SessionEvent) -> [SessionEffect] {
        if let priority = reducePriority(&state, event) { return priority }
        return reduceNormal(&state, event)
    }

    // MARK: - 优先级高于动画的事件

    private static func reducePriority(_ state: inout SessionState, _ event: SessionEvent) -> [SessionEffect]? {
        switch event {
        case .quitRequested:
            // 已在恢复中就不再叠加第二条恢复路径。
            guard state.phase != .hidden, state.recoveryDestination == nil else { return [] }
            return exitToHidden(&state)

        case let .permissionLost(kind):
            guard state.phase != .hidden, state.recoveryDestination == nil else { return [] }
            return recoverToHidden(&state, destination: .hiddenAfterPermissionLost(kind),
                                   hints: [.presentHint(.permissionMissing(kind))])

        case .screenLocked, .spaceChanged:
            // Space 切换与锁屏：停预览、隐藏总览、结束过渡、执行恢复，结束后落到 hidden（方案 §5.1、§12）。
            guard state.phase != .hidden, state.recoveryDestination == nil else { return [] }
            return recoverToHidden(&state, destination: .hidden)

        case let .windowClosed(identity):
            var effects: [SessionEffect] = [.stopCapture([identity])]
            state.records.removeValue(forKey: identity)
            state.discoverySequence.removeValue(forKey: identity)
            // 关闭只让原格变空：其余格子的矩形与占用关系不动（方案 §8.2）。
            state.slots.release(identity)
            for (displayID, grid) in state.grids where grid.cell(for: identity) != nil {
                state.grids[displayID]?.unbind(identity)
            }
            if let target = state.phase.controlledTarget, target == identity {
                // 目标已销毁：没有可恢复的 frame，只清理事务与捕获。
                // 进行中的代理画面必须先停下：它飞的是这个窗口的位置与快照（方案 §12.2）。
                effects.append(.cancelTransition)
                state.transactions.removeValue(forKey: identity)
                // 窗口没了：日志条目按"移除"处理，不是"已结算清理"（那种只清不需要恢复的条目）。
                effects.append(.updateJournal(JournalUpdateRequest(operationID: nil,
                                                                   identity: identity,
                                                                   mutation: .remove(identity))))
                state.pendingTarget = nil
                // 中文：工作台的阶段由自身收口，不能先激活总览抢走系统替补焦点。
                // English: Workbench owns its phase convergence; never steal system replacement focus with overview.
                if !WorkbenchReducer.isEngaged(state) {
                    state.phase = .overview
                    state.keyboardFocus = .overview
                    effects.append(.setKeyboardFocus(.overview))
                }
            } else if state.pendingTarget == identity {
                state.pendingTarget = nil
            }
            // 工作台：原 slot 留空、主窗口自动替补最多一次，不悬空（方案 §6.2）。
            effects.append(contentsOf: WorkbenchReducer.handleWindowClosed(&state, identity: identity))
            return effects

        case .displaysChanged:
            guard state.phase.isVisible, state.recoveryDestination == nil else { return [] }
            // 屏幕集合变了，旧的冻结几何不再适用：先结束受控聚焦，再安全重建（方案 §8.2、§9.1）。
            state.gridsAreStale = true
            // 工作台依赖活动屏坐标：先安全退出，不用旧坐标继续执行（方案 §13）。
            if state.mode == .workbench || state.workbench.modeTransition.isTransitioning {
                return recoverToHidden(&state, destination: .hidden)
            }
            if state.hasPendingGeometryRestore { return recoverToHidden(&state, destination: .hidden) }
            return [startDiscoveryEffect(&state, reason: .displaysChanged)]


        default:
            return nil
        }
    }

    // MARK: - 常规事件

    private static func reduceNormal(_ state: inout SessionState, _ event: SessionEvent) -> [SessionEffect] {
        // 工作台事件与模式相关行为先由 WorkbenchReducer 认领；认不出的交回下面既有逻辑。
        if let workbench = WorkbenchReducer.reduce(&state, event) { return workbench }
        switch event {
        case .globalShortcut:
            return handleShortcut(&state)
        case .currentWindowWorkbenchRequested:
            // WorkbenchReducer accepts this only after discovery has prepared the session.
            return []

        case .returnShortcut:
            switch state.phase {
            case let .focused(target): return beginCollapse(&state, target)
            case let .switching(_, target, _): return beginCollapse(&state, target)
            default: return []
            }

        case .escapePressed:
            // 聚焦真实应用时 Esc 原样交给应用。
            if state.keyboardFocus == .targetApplication { return [] }
            switch state.phase {
            case .overview, .preparing: return exitToHidden(&state)
            case let .focused(target): return beginCollapse(&state, target)
            case let .expanding(target, _), let .collapsing(target, _): return beginCollapse(&state, target)
            case let .switching(_, target, _): return beginCollapse(&state, target)
            default: return []
            }

        case let .cardClicked(identity), let .expandRequested(identity):
            return handleTargetRequest(&state, identity)

        case let .backgroundClicked(interaction):
            switch state.phase {
            case let .focused(target):
                state.trustedInteraction = interaction
                return beginCollapse(&state, target)
            case let .expanding(target, _):
                state.trustedInteraction = interaction
                return beginCollapse(&state, target)
            case let .switching(_, target, _):
                state.trustedInteraction = interaction
                return beginCollapse(&state, target)
            default:
                // 这次点击没有引发任何收起或切换：不能留下令牌去吞掉后来的真实外部激活（方案 §12.2）。
                return []
            }

        case let .focusLost(origin):
            // 自己点击背景引起的应用切换不是外部离开；令牌只允许被消费一次。
            if case let .internalInteraction(token) = origin, state.trustedInteraction == token {
                state.trustedInteraction = nil
                return []
            }
            return handleFocusLost(&state, origin)

        case .openConditionsChanged(let conditions, let reopenIfReady):
            state.openConditions = conditions
            guard case .preparing = state.phase else { return [] }
            guard reopenIfReady else {
                // 条件回报说"不要自动打开"：留在隐藏态等用户再次调用。
                return closePreparingWithoutOpen(&state)
            }
            guard conditions.canOpen else {
                var effects = closePreparingWithoutOpen(&state)
                if let hint = conditions.blockingHint { effects.append(.presentHint(hint)) }
                return effects
            }
            return [startDiscoveryEffect(&state, reason: .shortcut),
                    .scheduleReconcile(state.policy.reconcileInterval)]

        case .catalogDiscoveryFailed(let request, let failure):
            guard state.isCurrentDiscovery(request) else { return [] }
            state.pendingDiscovery = nil
            state.consecutiveDiscoveryFailures += 1
            switch state.phase {
            case .preparing:
                // 无权限且目录为空不得无限留在 preparing（方案 §5.2）。
                var effects = closePreparingWithoutOpen(&state)
                effects.append(.presentHint(failure.hint))
                return effects
            default:
                guard state.consecutiveDiscoveryFailures >= SessionState.discoveryRetryLimit else { return [] }
                // 有界退避到期：保留卡片与最后一帧，把真实原因说出来。
                return [.presentHint(failure.hint)]
            }

        case .expandCompleted(let token):
            let effects: [SessionEffect] = [.setKeyboardFocus(.targetApplication)]
            switch state.phase {
            case let .expanding(target, current) where current == token:
                state.phase = .focused(target: target)
            case let .switching(_, target, current) where current == token:
                state.phase = .focused(target: target)
            default:
                return []
            }
            state.keyboardFocus = .targetApplication
            state.trustedInteraction = nil
            // 键盘必须真的交给前台应用：域状态改了但不发 effect，NSWindow 会照常吃掉输入。
            let target = state.phase.controlledTarget
            if let pending = state.pendingTarget, pending != target {
                state.pendingTarget = nil
                return effects + beginSwitch(&state, from: target ?? pending, to: pending)
            }
            return effects

        case .collapseCompleted(let token):
            guard case let .collapsing(target, current) = state.phase, current == token else { return [] }
            _ = target
            state.phase = .overview
            state.keyboardFocus = .overview
            state.trustedInteraction = nil
            var effects: [SessionEffect] = [.setKeyboardFocus(.overview)]
            if state.isExitPending {
                state.isExitPending = false
                return effects + exitToHidden(&state)
            }
            if let pending = state.pendingTarget {
                state.pendingTarget = nil
                effects += beginExpand(&state, pending)
            }
            return effects

        case .geometryRestoreSettled(let token, let items):
            // 令牌归属：正在走的阶段，或仍挂在 mainSwitch 上的交换。
            // from 为空的交换没有 switching 阶段，补偿结果只能凭 mainSwitch 的意图令牌对上（方案 §8.3）。
            guard state.phase.token == token || state.workbench.mainSwitch.intent?.token == token else { return [] }
            var effects: [SessionEffect] = []
            var settled: [WindowIdentity] = []
            for item in items {
                guard var transaction = state.transactions[item.identity] else { continue }
                // 中文：未写入的交换计划已由执行器撤销。不能把它当成恢复失败重新落盘，
                // 也不能清除该窗口在本次交换前已经承担的恢复义务。
                // English: Never recreate a dropped unwritten plan or discard earlier session writes.
                if item.outcome == .notAttempted(""),
                   let intent = state.workbench.mainSwitch.intent, intent.token == token {
                    if transaction.operationID == intent.operationContext.operationID,
                       transaction.hasSpeculativeOriginal {
                        state.transactions.removeValue(forKey: item.identity)
                    }
                    continue
                }
                if item.outcome.isSettled {
                    transaction = transaction.markingSettled(item.outcome)
                    state.transactions[item.identity] = transaction
                    // 只有确认结算的条目才允许请求清理；未成功的必须留在日志里（方案 §6.4、§7.3）。
                    settled.append(item.identity)
                } else {
                    transaction = transaction.markingFailed(item.outcome.message)
                    state.transactions[item.identity] = transaction
                    effects.append(.updateJournal(JournalUpdateRequest(operationID: transaction.operationID,
                                                                        identity: item.identity,
                                                                        mutation: .upsert(transaction))))
                }
                if item.outcome.isFailure {
                    effects.append(.presentHint(.restoreFailed(item.applicationName)))
                }
            }
            if !settled.isEmpty {
                effects.append(.clearJournal(sessionID: state.sessionID, settledIdentities: settled))
            }
            return effects

        case .restoreCompleted(let token):
            guard case let .recovering(destination, current) = state.phase, current == token else { return [] }
            var effects = landHidden(&state, destination: destination)
            // 未成功的窗口必须继续留在 state 与 journal 里（方案 §6.4）。
            let unresolved = state.transactions.values.filter { $0.state.requiresRestore }
            let settled = state.transactions.values.filter { !$0.state.requiresRestore }.map(\.identity)
            for identity in settled { state.transactions.removeValue(forKey: identity) }
            effects.append(.clearJournal(sessionID: state.sessionID, settledIdentities: settled))
            if !unresolved.isEmpty { effects.append(.presentHint(.restoreIncomplete(unresolved.count))) }
            return effects

        case let .transitionTimedOut(token):
            switch state.phase {
            case let .expanding(target, current) where current == token:
                let appName = state.records[target]?.applicationName ?? "目标应用"
                let effects = beginCollapse(&state, target)
                return effects + [.presentHint(.transitionTimedOut(appName))]
            case let .collapsing(target, current) where current == token:
                // 恢复未确认：保留可重试记录并通知，不弹阻断操作的循环对话框。
                state.phase = .overview
                state.keyboardFocus = .overview
                state.trustedInteraction = nil
                let name = state.records[target]?.applicationName ?? "目标应用"
                return [.setKeyboardFocus(.overview), .presentHint(.restoreFailed(name))]
            case let .switching(_, target, current) where current == token:
                let name = state.records[target]?.applicationName ?? "目标应用"
                return beginCollapse(&state, target) + [.presentHint(.transitionTimedOut(name))]
            case let .recovering(destination, current) where current == token:
                var effects = landHidden(&state, destination: destination)
                effects.append(.presentHint(.restoreFailed("会话恢复")))
                return effects
            default:
                return []
            }

        case let .catalogUpdated(request, records):
            return mergeCatalog(&state, request: request, records: records)

        case let .geometryWriteFinished(result):
            return applyWriteResult(&state, result)

        case let .windowGeometryChangedExternally(identity, frame, source):
            guard var record = state.records[identity] else { return [] }
            record.frame = frame
            state.records[identity] = record
            // 只有确认是用户操作才记录 override；程序写入与"不确定"都不能当成用户改过。
            guard source.recordsUserOverride,
                  var transaction = state.transactions[identity],
                  transaction.state.requiresRestore else { return [] }
            if state.mode == .workbench, state.workbench.placement.main == identity,
               let area = state.workbench.snapshot?.mainRect, area.contains(frame),
               frame.width > 0, frame.height > 0,
               !WindowTransaction.framesClose(area, frame, tolerance: 2) {
                state.workbench.zoomMemory[identity] = WorkbenchZoomMemory(
                    area: area, resting: frame, maximized: nil)
            }
            transaction = transaction.withUserOverride(frame)
            state.transactions[identity] = transaction
            // state 改了但 journal 没同步，恢复执行器就读不到用户尺寸（方案 §6.5）。
            // 这是"已发生事实的追加"，不是准入：准入在操作启动前已经做过。
            return [.updateJournal(JournalUpdateRequest(operationID: transaction.operationID,
                                                        identity: identity,
                                                        mutation: .upsert(transaction)))]

        case let .captureStarted(identity, generation):
            // 目录只看"记录是否至少属于这一次请求的代次"：目录另有自增计数器供无请求刷新使用，
            // 等号比较会让一次无请求刷新之后的所有 captureStarted 永远落空（卡在 .idle）。
            guard var record = state.records[identity], generation <= record.sessionGeneration,
                  record.capture == .idle, !record.isMinimized else { return [] }
            record.capture = .starting(generation: generation)
            state.records[identity] = record
            return []

        case let .captureFirstFrame(identity, date):
            guard var record = state.records[identity] else { return [] }
            record.capture = record.isMinimized ? .pausedMinimized : .live
            record.lastValidFrameDate = date
            state.records[identity] = record
            return []

        case let .captureStreamFailed(identity, reason):
            guard var record = state.records[identity] else { return [] }
            record.capture = .notCapturable(reason)
            state.records[identity] = record
            return []

        case let .captureDowngraded(identity, intervalMilliseconds):
            guard var record = state.records[identity] else { return [] }
            record.capture = .lowFrequency(intervalMilliseconds: intervalMilliseconds)
            state.records[identity] = record
            return []

        case let .windowMinimized(identity, minimized):
            guard var record = state.records[identity] else { return [] }
            let wasMinimized = record.isMinimized || record.capture == .pausedMinimized
            record.isMinimized = minimized
            record.capture = minimized ? .pausedMinimized : (record.capture == .pausedMinimized ? .idle : record.capture)
            state.records[identity] = record
            if minimized { return WorkbenchReducer.handleWindowMinimized(&state, identity: identity) }
            guard wasMinimized, state.mode == .workbench,
                  let presentation = WorkbenchReducer.presentation(state) else { return [] }
            return [.updateWorkbenchLayout(presentation)]

        case .reconcileTick:
            guard state.phase.isVisible, !state.isDiscoveryInFlight, !state.isDiscoveryBudgetExhausted else { return [] }
            return [startDiscoveryEffect(&state, reason: .reconcile)]

        case .organizeRequested:
            // 整理是唯一会重排的用户动作：重新选一次行列，并把待整理窗口全部放进格子。
            rebuildGrids(&state)
            let remaining = state.slots.pending.count
            return remaining > 0 ? [.presentHint(.newWindowsAvailable(remaining))] : []

        case let .searchChanged(query):
            state.searchQuery = query
            return []

        case let .cardDragged(from, to):
            guard from != to, let source = state.slots.identity(at: from),
                  let destination = state.slots.identity(at: to) else { return [] }
            // 同一面板内的手势才可交换。找不到两端时，登记表与网格都不改。
            // A drag belongs to one panel. Commit both slots only after checking both cells.
            for (displayID, grid) in state.grids {
                guard let lhs = grid.localCellIndex(of: from), let rhs = grid.localCellIndex(of: to) else { continue }
                guard grid.identity(atLocalIndex: lhs) == source,
                      grid.identity(atLocalIndex: rhs) == destination else { return [] }
                state.slots.swap(from, to)
                state.grids[displayID]?.swapCells(lhs, rhs)
                state.records[source]?.slot = to
                state.records[destination]?.slot = from
                break
            }
            return []

        case let .policyChanged(policy):
            state.policy = policy
            return []

        case let .settingsChanged(density):
            state.policy.density = density
            state.style = OverviewStyle.style(density)
            // 用户明确修改密度属于允许重排的事件。
            if state.phase.isVisible { rebuildGrids(&state) }
            return []

        case .permissionRestored:
            // 恢复权限本身不抢焦点：隐藏态只重新记录条件，用户再次调用才打开（方案 §5.1）。
            guard state.phase.isVisible else { return [.evaluateOpenConditions(reopenIfReady: false)] }
            return [startDiscoveryEffect(&state, reason: .permissionRestored)]

        default:
            return []
        }
    }

    // MARK: - 具体转移

    private static func handleShortcut(_ state: inout SessionState) -> [SessionEffect] {
        switch state.phase {
        case .hidden:
            return openSession(&state)
        case .preparing:
            return exitToHidden(&state)
        case .overview:
            return exitToHidden(&state)
        case let .focused(target):
            return beginCollapse(&state, target)
        case let .expanding(target, _), let .collapsing(target, _):
            return beginCollapse(&state, target)
        case let .switching(_, target, _):
            return beginCollapse(&state, target)
        case .recovering:
            return []
        case .recoveryRequired:
            // 快捷键是安全退出入口：几何不可信时也必须能走，绝不能把用户关死（方案 §6.4、§15）。
            return exitToHidden(&state)
        }
    }

    /// 打开前先重新检查条件：录屏已授予才进入发现（方案 §5.1）。
    private static func openSession(_ state: inout SessionState) -> [SessionEffect] {
        state.sessionID = UUID()
        state.phase = .preparing
        state.keyboardFocus = .none
        state.pendingTarget = nil
        state.isExitPending = false
        state.pendingDiscovery = nil
        state.consecutiveDiscoveryFailures = 0
        state.transactions.removeAll()
        return [.evaluateOpenConditions(reopenIfReady: true)]
    }

    private static func closePreparingWithoutOpen(_ state: inout SessionState) -> [SessionEffect] {
        state.phase = .hidden
        state.keyboardFocus = .none
        state.isExitPending = false
        state.pendingTarget = nil
        state.pendingDiscovery = nil
        state.resetForHiddenSession()
        return [.cancelReconcile, .hideOverview, .hideWorkbench, .stopAllCapture, .setKeyboardFocus(.none)]
    }

    private static func handleTargetRequest(_ state: inout SessionState, _ identity: WindowIdentity) -> [SessionEffect] {
        switch state.phase {
        case .overview, .preparing:
            return beginExpand(&state, identity)
        case let .focused(current):
            if current == identity { return beginCollapse(&state, current) }
            // 默认：聚焦时点击背景卡片只回总览；开启直接切换才换窗口。
            if state.policy.backgroundClickSwitches { return beginSwitch(&state, from: current, to: identity) }
            return beginCollapse(&state, current)
        case let .expanding(current, _):
            guard identity != current else { return [] }
            state.pendingTarget = identity
            return []
        case let .switching(_, current, _):
            guard identity != current else { return [] }
            state.pendingTarget = identity
            return []
        case .collapsing:
            state.pendingTarget = identity
            return []
        case .hidden, .recovering:
            return []
        case let .recoveryRequired(_, reason):
            // 未能恢复一致：新的选择只会叠加写入，必须先把这一次收口（方案 §15）。
            // 但用户不能被"点什么都不动"卡死：点击任何卡片 = 按日志收口并退出恢复，
            // 下一次再打开就是干净会话。
            var effects: [SessionEffect] = [.presentHint(.workbenchSwitchFailed(reason))]
            effects.append(contentsOf: exitToHidden(&state))
            return effects
        }
    }

    private static func handleFocusLost(_ state: inout SessionState, _ origin: FocusLossOrigin) -> [SessionEffect] {
        switch origin {
        case let .internalInteraction(token):
            if state.trustedInteraction == token { state.trustedInteraction = nil }
            return []
        case let .otherApplication(bundleID):
            // 主动唤起受控目标应用不算外部离开。
            if let target = state.phase.controlledTarget,
               state.records[target]?.bundleID != nil,
               state.records[target]?.bundleID == bundleID {
                return []
            }
            // 内部点击背景也会切换前台应用，这属于正常返回总览，不能当成外部离开。
            guard state.trustedInteraction == nil else { return [] }
            guard state.phase.isVisible else { return [] }
            return exitToHidden(&state)
        case .commandTab, .dock, .unknown:
            guard state.phase.isVisible else { return [] }
            return exitToHidden(&state)
        }
    }

    private static func beginExpand(_ state: inout SessionState, _ target: WindowIdentity) -> [SessionEffect] {
        // 几何不可信时不再叠加写入：只允许重试补偿或安全退出（方案 §6.4、§15）。
        guard state.workbench.recoveryRequired == nil else {
            return [.presentHint(.workbenchSwitchFailed(state.workbench.recoveryRequired!.reason))]
        }
        guard let record = state.records[target] else { return [.presentHint(.cannotLocateWindow)] }
        // 未确定唯一身份不得写 AX（方案 §7 不变量）。
        guard record.allowsAutoFocus else {
            return [.presentHint(record.confidence.isAmbiguous ? .ambiguousWindow : .cannotLocateWindow)]
        }
        guard let display = targetDisplay(for: record, state: state) else {
            return [.presentHint(.displayUnavailable(record.applicationName))]
        }
        guard let planned = plannedFrame(for: record, display: display, state: state) else { return [] }
        let token = state.nextTransitionToken()
        var effects: [SessionEffect] = []
        // 修改意图先落盘，宿主确认写盘成功后才允许动 AX（方案 §6.2）。
        // 旧展开路径没有操作级补偿，用无 operationID 的追加通道；工作台路径一律走批量 prepare。
        if let transaction = ensureTransaction(&state, target: target, planned: planned, displayID: display.id) {
            effects.append(.updateJournal(JournalUpdateRequest(operationID: nil,
                                                               identity: target,
                                                               mutation: .upsert(transaction))))
        }
        effects.append(.expand(target, targetFrame: planned, token: token,
                               animationMS: state.policy.animationMS(isExpand: true, style: state.style)))
        state.phase = .expanding(target: target, token: token)
        state.keyboardFocus = .targetApplication
        state.trustedInteraction = nil
        // 展开开始就让出键盘：动画期间用户已经在往这个窗口里打字。
        effects.append(.setKeyboardFocus(.targetApplication))
        return effects
    }

    private static func beginCollapse(_ state: inout SessionState, _ target: WindowIdentity) -> [SessionEffect] {
        let token = state.nextTransitionToken()
        var effects: [SessionEffect] = []
        if state.transactions[target]?.state.requiresRestore == true {
            effects.append(.restoreGeometry(target, token: token))
        }
        effects.append(.collapse(target, token: token,
                                 animationMS: state.policy.animationMS(isExpand: false, style: state.style)))
        state.phase = .collapsing(target: target, token: token)
        return effects
    }

    private static func beginSwitch(_ state: inout SessionState, from: WindowIdentity, to: WindowIdentity) -> [SessionEffect] {
        guard state.workbench.recoveryRequired == nil else {
            return [.presentHint(.workbenchSwitchFailed(state.workbench.recoveryRequired!.reason))]
        }
        guard state.records[to] != nil, state.records[to]?.allowsAutoFocus == true else {
            return beginCollapse(&state, from)
        }
        guard let record = state.records[to],
              let display = targetDisplay(for: record, state: state),
              let planned = plannedFrame(for: record, display: display, state: state) else {
            return beginCollapse(&state, from)
        }
        let token = state.nextTransitionToken()
        var effects: [SessionEffect] = []
        if state.transactions[from]?.state.requiresRestore == true {
            effects.append(.restoreGeometry(from, token: token))
        }
        if let transaction = ensureTransaction(&state, target: to, planned: planned, displayID: display.id) {
            effects.append(.updateJournal(JournalUpdateRequest(operationID: nil,
                                                               identity: to,
                                                               mutation: .upsert(transaction))))
        }
        effects.append(.expand(to, targetFrame: planned, token: token,
                               animationMS: state.policy.animationMS(isExpand: true, style: state.style)))
        state.phase = .switching(from: from, to: to, token: token)
        state.keyboardFocus = .targetApplication
        effects.append(.setKeyboardFocus(.targetApplication))
        return effects
    }

    /// 同一事务不能反复覆盖原 frame：已存在的未完成事务只更新计划目标。
    /// 工作台的两窗口交换复用同一入口，日志格式不分叉。
    static func ensureTransaction(_ state: inout SessionState,
                                  target: WindowIdentity,
                                  planned: CGRect,
                                  displayID: UInt32) -> WindowTransaction? {
        guard let transaction = preparedTransaction(state, target: target, planned: planned, displayID: displayID) else {
            return nil
        }
        state.transactions[target] = transaction
        return transaction
    }

    /// 只算不写：本次操作要落盘的事务在 `journalPrepared` 之前绝不进内存（方案 §7.1）。
    /// 否则会出现"事务已改、日志没落"的中间态：prepare 失败后这条记录既不是事实也没被持久化。
    /// 操作前快照由调用方用 `markingOperationBefore` 补上——那是补偿依据，不能在这里猜。
    static func preparedTransaction(_ state: SessionState,
                                    target: WindowIdentity,
                                    planned: CGRect,
                                    displayID: UInt32) -> WindowTransaction? {
        if let existing = state.transactions[target], existing.state.requiresRestore {
            return existing.markingPlanned(frame: planned, displayID: displayID)
        }
        guard let record = state.records[target] else { return nil }
        return WindowTransaction(sessionID: state.sessionID,
                                 identity: target,
                                 bundleID: record.bundleID,
                                 originalFrame: record.frame,
                                 originalDisplayID: record.displayID)
            .markingPlanned(frame: planned, displayID: displayID)
    }

    static func targetDisplay(for record: WindowRecord, state: SessionState) -> DisplayInfo? {
        state.displays.first { $0.id == record.displayID } ?? state.displays.first { $0.isPrimary } ?? state.displays.first
    }

    /// 目标 frame 在核心层算一次：日志里的计划与实际写入的必须是同一个值。
    private static func plannedFrame(for record: WindowRecord, display: DisplayInfo, state: SessionState) -> CGRect? {
        guard display.visibleFrame.width > 0, display.visibleFrame.height > 0 else { return nil }
        return FocusGeometry.targetRect(visibleFrame: display.visibleFrame,
                                       policy: state.policy,
                                       currentSize: record.frame.size,
                                       isResizable: record.allowsGeometryControl)
    }

    /// 恢复/退出/中断的唯一收口：有待恢复事务就走 recovering，没有就直接落 hidden（方案 §5.1）。
    private static func recoverToHidden(_ state: inout SessionState,
                                       destination: RecoveryDestination,
                                       hints: [SessionEffect] = []) -> [SessionEffect] {
        state.pendingTarget = nil
        state.trustedInteraction = nil
        state.pendingDiscovery = nil
        // 先取排空清单：preparing 中的意图一次 AX 都没写，撤掉即可；已放出的操作必须等写入收敛（方案 §5.2）。
        let drains = state.pendingDrainEffects
        // 取消屏障落在状态上：代次加一次之后，旧会话的迟到回执与新令牌一起失效，
        // 宿主把这份身份下发给调度器，普通写入此后连准入都拿不到（方案 §5.1、§15）。
        state.sessionEpoch &+= 1
        state.workbench.armed = nil
        state.workbench.pendingExternalFocus = nil
        state.workbench.pendingRailSelection = nil
        state.workbench.pendingReturnToOverview = false
        state.workbench.pendingReplacement = nil
        state.workbench.recentMainIdentities.removeAll()
        state.workbench.runningOperation = nil
        state.workbench.activeContext = nil
        state.workbench.switchCorrection = nil
        var activity = state.workbench.transitionActivity
        activity.cancellationRequested = true
        state.workbench.transitionActivity = activity
        let identities = state.transactions.values.filter { $0.state.requiresRestore }
            .sorted { $0.created < $1.created }.map(\.identity)
        var effects: [SessionEffect] = drains + [.cancelReconcile, .hideOverview, .hideWorkbench, .stopAllCapture]
        guard !identities.isEmpty else {
            state.phase = .hidden
            state.isExitPending = false
            state.keyboardFocus = .none
            state.resetForHiddenSession()
            let settled = state.transactions.values.filter { !$0.state.requiresRestore }.map(\.identity)
            for identity in settled { state.transactions.removeValue(forKey: identity) }
            effects.append(.clearJournal(sessionID: state.sessionID, settledIdentities: settled))
            effects.append(.setKeyboardFocus(.none))
            return effects + hints
        }
        let token = state.nextTransitionToken()
        state.isExitPending = true
        state.keyboardFocus = .none
        state.phase = .recovering(destination: destination, token: token)
        effects.append(.setKeyboardFocus(.none))
        effects.append(.restoreAll(token: token, identities: identities))
        return effects + hints
    }

    static func exitToHidden(_ state: inout SessionState) -> [SessionEffect] {
        recoverToHidden(&state, destination: .hidden)
    }

    /// 恢复批次结束（成功或超时）后落到隐藏态。
    private static func landHidden(_ state: inout SessionState, destination: RecoveryDestination) -> [SessionEffect] {
        state.phase = .hidden
        state.isExitPending = false
        state.pendingTarget = nil
        state.pendingDiscovery = nil
        state.keyboardFocus = .none
        state.resetForHiddenSession()
        var effects: [SessionEffect] = [.cancelReconcile, .stopAllCapture, .hideOverview, .hideWorkbench,
                                        .setKeyboardFocus(.none)]
        if case let .hiddenAfterPermissionLost(kind) = destination {
            effects.append(.presentHint(.permissionMissing(kind)))
        }
        return effects
    }

    // MARK: - 写入结果

    private static func applyWriteResult(_ state: inout SessionState,
                                         _ result: GeometryWriteResult) -> [SessionEffect] {
        // 工作台主窗口微调（侧栏切换/尺寸收敛）不在过渡令牌里，凭 mainFrameWrite 对账（方案 §11.2）。
        if let pending = state.workbench.mainFrameWrite,
           pending.token == result.token, pending.identity == result.identity {
            return WorkbenchReducer.applyMainFrameResult(&state, result)
        }
        guard var transaction = state.transactions[result.identity] else { return [] }
        guard state.phase.token == result.token else {
            // 过期结果不改状态：写入事实已经发生，事务必须留在 state 与 journal 里等恢复（方案 §5.2）。
            return []
        }
        switch result.outcome {
        case let .exact(readBack):
            transaction = transaction.markingVerified(readBack: readBack, displayID: result.displayID)
        case let .constrained(readBack):
            transaction = transaction.markingWritten(readBack: readBack, displayID: result.displayID,
                                                     note: result.outcome.message)
        case let .cancelled(wroteSize, wrotePosition, readBack):
            // 许可中途撤销：部分写入同样是"改过"，按已写入处理，恢复义务不能因此消失（方案 §5.2）。
            transaction = (wroteSize || wrotePosition)
                ? transaction.markingWritten(readBack: readBack, displayID: result.displayID,
                                             note: result.outcome.message)
                : transaction.markingWriteFailed(result.outcome.message)
        case .rejected, .unreadable:
            transaction = transaction.markingWriteFailed(result.outcome.message)
        case .targetGone:
            state.transactions.removeValue(forKey: result.identity)
            return [.updateJournal(JournalUpdateRequest(operationID: result.operationID,
                                                        identity: result.identity,
                                                        mutation: .remove(result.identity))),
                    .presentHint(.cannotLocateWindow)]
        }
        state.transactions[result.identity] = transaction
        return [.updateJournal(JournalUpdateRequest(operationID: result.operationID,
                                                    identity: result.identity,
                                                    mutation: .upsert(transaction)))]
    }

    // MARK: - 目录合并

    private static func startDiscoveryEffect(_ state: inout SessionState,
                                             reason: DiscoveryReason) -> SessionEffect {
        .discover(request: state.nextDiscoveryRequest(reason: reason))
    }

    private static func mergeCatalog(_ state: inout SessionState,
                                     request: DiscoveryRequest,
                                     records: [WindowRecord]) -> [SessionEffect] {
        // 旧会话或旧请求的结果一律丢弃：只看可增长的 generation 不足以判定异步有效性（方案 §5.2）。
        guard state.isCurrentDiscovery(request) else { return [] }
        switch state.phase {
        case .hidden, .recovering:
            state.pendingDiscovery = nil
            return []
        default:
            break
        }
        state.pendingDiscovery = nil
        state.consecutiveDiscoveryFailures = 0
        state.catalogGeneration = max(state.catalogGeneration, request.generation)

        let rebuild = state.phase == .preparing || state.gridsAreStale
        let incoming = Set(records.map { $0.identity })
        var queued: [WindowRecord] = []
        var needsCardRefresh = false

        for record in records {
            let previous = state.records[record.identity]
            if !rebuild, previous == nil {
                // 新窗口只允许进空格：格子矩形不会因为它的到来而移动（方案 §8.2）。
                queued.append(record)
            }
            // 首次发现序号只登记一次：之后的标题更新、目录重排都不能改它（方案 §11）。
            if state.discoverySequence[record.identity] == nil {
                state.recordSequence += 1
                state.discoverySequence[record.identity] = state.recordSequence
            }
            // slot 不因标题更新或源窗口调整尺寸而改变。
            var merged = record
            merged.slot = previous?.slot
            if let previous, merged.capture == .idle {
                // 只延续本轮运行状态。目录已确认恢复时，旧的最小化或不可捕获标记必须失效。
                // Retain active capture only. A fresh eligible record clears obsolete restrictions.
                switch previous.capture {
                case .starting, .live, .lowFrequency:
                    merged.capture = previous.capture
                    merged.lastValidFrameDate = previous.lastValidFrameDate ?? merged.lastValidFrameDate
                case .pausedMinimized, .notCapturable, .permissionMissing, .idle:
                    break
                }
            }
            // 轨道卡片持有记录的值拷贝。仅展示或预览输入有变化时重投影，忽略目录代次和帧时间。
            // Rail cards store value copies. Ignore discovery generations and frame timestamps.
            if !needsCardRefresh, state.mode == .workbench, let previous {
                needsCardRefresh = previous.title != merged.title || previous.applicationName != merged.applicationName
                    || previous.bundleID != merged.bundleID || previous.frame.size != merged.frame.size
                    || previous.isMinimized != merged.isMinimized || previous.restriction != merged.restriction
                    || previous.capture != merged.capture
            }
            state.records[record.identity] = merged
        }

        for identity in Array(state.records.keys) where !incoming.contains(identity) {
            // 关闭的窗口原 slot 成为占位，后面的窗口不依次前移。
            state.slots.release(identity)
            for (displayID, grid) in state.grids where grid.cell(for: identity) != nil {
                state.grids[displayID]?.unbind(identity)
            }
            state.discoverySequence.removeValue(forKey: identity)
            state.records.removeValue(forKey: identity)
        }
        // 先释放同批消失的窗口。首轮和换屏只建一次网格，不逐个试放后再推倒重建。
        // Reuse vacancies from this update and skip incremental placement on a full rebuild.
        if rebuild {
            rebuildGrids(&state)
        } else if !queued.isEmpty {
            for record in queued { placeRecord(&state, record) }
            state.syncRecordSlots()
        }
        // 放置完再判定：新卡片必须先有格子才谈得上启动捕获（方案 §8.2）。
        var firstDisplayID: UInt32?
        var newlyCapturable: [WindowIdentity] = []
        for content in state.slots.slots {
            guard let identity = content.identity, let record = state.records[identity] else { continue }
            if firstDisplayID == nil { firstDisplayID = record.displayID }
            if record.capture == .idle, !record.isMinimized { newlyCapturable.append(identity) }
        }
        // 工作台独立补位，不改变冻结的总览网格。
        // Workbench compaction does not move the frozen overview cells.
        let workbenchEffects = WorkbenchReducer.syncCatalog(&state, generation: request.generation)

        var effects: [SessionEffect] = []
        switch state.phase {
        case .preparing:
            effects.append(.showOverview(displayID: firstDisplayID))
            effects.append(.startCapture(newlyCapturable, generation: request.generation))
            effects.append(.setKeyboardFocus(.overview))
            state.phase = .overview
            state.keyboardFocus = .overview
        case .overview, .focused, .expanding, .collapsing, .switching:
            if !newlyCapturable.isEmpty {
                effects.append(.startCapture(newlyCapturable, generation: request.generation))
            }
            let waiting = state.slots.pending.count
            if waiting > 0 { effects.append(.presentHint(.newWindowsAvailable(waiting))) }
        default:
            break
        }
        effects.append(contentsOf: workbenchEffects)
        if needsCardRefresh, workbenchEffects.isEmpty, let presentation = WorkbenchReducer.presentation(state) {
            effects.append(.updateWorkbenchLayout(presentation))
        }
        return effects
    }

    // MARK: - 网格放置与重建

    /// 把一个窗口放进网格：优先它自己那屏的空格，其次任意一屏的空格，都没有才进待整理。
    /// 绝不扩容、绝不移动已有卡片（方案 §8.2）。
    private static func placeRecord(_ state: inout SessionState, _ record: WindowRecord) {
        for displayID in preferredDisplayOrder(for: record, state: state) {
            if state.grids[displayID] == nil {
                // 这一屏还没有网格（打开时它上面没有窗口）：新建网格不会移动任何已有卡片。
                guard state.displays.contains(where: { $0.id == displayID }) else { continue }
                state.grids[displayID] = freshGrid(state,
                                                   displayID: displayID,
                                                   entries: [(identity: record.identity, memoryKey: record.memoryKey,
                                                             size: record.frame.size)],
                                                   startingSlot: state.gridCapacity)
            }
            guard let grid = state.grids[displayID] else { continue }
            // 新建的网格已经把它放进第一格，其余屏取自己的第一个空格。
            let alreadyPlaced = grid.cell(for: record.identity) != nil
            guard let slot = alreadyPlaced ? grid.cell(for: record.identity)?.slot : grid.firstVacantSlot else { continue }
            state.slots.capacity = max(state.slots.capacity, state.gridCapacity)
            guard state.slots.occupy(record.identity, memoryKey: record.memoryKey, at: slot) else {
                if alreadyPlaced { state.grids[displayID]?.unbind(record.identity) }
                continue
            }
            if alreadyPlaced { return }
            // 绑定失败必须撤销登记，否则会出现"有 slot 但没有格子"的隐形窗口。
            guard state.grids[displayID]?.bind(slot: slot, identity: record.identity) == true else {
                state.slots.release(record.identity)
                continue
            }
            return
        }
        state.slots.enqueuePending(record)
    }

    /// 自己那屏优先，其余屏按显示器顺序补位；不在 state.displays 里的屏一律不放。
    private static func preferredDisplayOrder(for record: WindowRecord, state: SessionState) -> [UInt32] {
        let known = state.displays.map(\.id)
        guard known.contains(record.displayID) else { return known }
        return [record.displayID] + known.filter { $0 != record.displayID }
    }

    /// 明确允许重排的事件才走这里：初次打开、整理、密度变化、显示器配置变化（方案 §8.2）。
    static func rebuildGrids(_ state: inout SessionState) {
        state.layoutRevision += 1
        state.gridsAreStale = false
        let ordered = layoutOrder(Array(state.records.values), preference: state.slots.orderPreference)
        let memoryKeys = Dictionary(uniqueKeysWithValues: ordered.map { ($0.identity, $0.memoryKey) })
        var grids: [UInt32: DisplayGridSnapshot] = [:]
        var occupied: [(slot: SlotID, identity: WindowIdentity, memoryKey: String)] = []
        var capacity = 0
        var placed: Set<WindowIdentity> = []
        var nextSlot = 0
        for display in state.displays {
            let entries = ordered.filter { $0.displayID == display.id }.map {
                (identity: $0.identity, memoryKey: $0.memoryKey, size: $0.frame.size)
            }
            guard !entries.isEmpty else { continue }
            // 全局 slot 按"位置"连续：每屏从上一屏的格子总数接着编号，
            // 所以副屏的本地 0 号格是全局稀疏编号。
            let grid = freshGrid(state, displayID: display.id, entries: entries,
                                 startingSlot: nextSlot, revision: state.layoutRevision)
            grids[display.id] = grid
            capacity += grid.capacity
            nextSlot += grid.capacity
            for cell in grid.cells {
                guard let slot = cell.slot, let identity = cell.identity else { continue }
                occupied.append((slot, identity, memoryKeys[identity] ?? ""))
                placed.insert(identity)
            }
        }
        var registry = SlotRegistry(capacity: capacity, orderPreference: state.slots.orderPreference)
        let waiting = ordered.filter { !placed.contains($0.identity) }
        registry.adopt(capacity: capacity, occupied: occupied,
                       pending: waiting.map {
                           SlotRegistry.PendingWindow(identity: $0.identity, memoryKey: $0.memoryKey,
                                                      applicationName: $0.applicationName, title: $0.title)
                       })
        state.grids = grids
        state.slots = registry
        state.syncRecordSlots()
    }

    /// 一屏一份新网格：行列由原算法决定一次，之后格子矩形不再参与优化。
    private static func freshGrid(_ state: SessionState,
                                  displayID: UInt32,
                                  entries: [(identity: WindowIdentity, memoryKey: String, size: CGSize)],
                                  startingSlot: Int? = nil,
                                  revision: Int? = nil) -> DisplayGridSnapshot {
        let display = state.displays.first { $0.id == displayID }
        let placements = entries.enumerated().map { pair in
            GridPlacement(localIndex: pair.offset,
                          slot: SlotID(index: (startingSlot ?? state.slots.capacity) + pair.offset),
                          identity: pair.element.identity,
                          size: pair.element.size)
        }
        return DisplayGridSnapshot(displayID: displayID,
                                   layoutRevision: revision ?? state.layoutRevision,
                                   visibleFrame: display?.visibleFrame ?? .zero,
                                   style: state.style,
                                   placements: placements,
                                   startingSlot: startingSlot ?? 0)
    }

    /// 排布顺序：记忆位置优先，其次应用名 + 稳定身份，保证同样输入得到同样网格。
    private static func layoutOrder(_ records: [WindowRecord], preference: [String: Int]) -> [WindowRecord] {
        records.sorted { lhs, rhs in
            let lRank = preference[lhs.memoryKey] ?? Int.max
            let rRank = preference[rhs.memoryKey] ?? Int.max
            if lRank != rRank { return lRank < rRank }
            if lhs.applicationName != rhs.applicationName { return lhs.applicationName < rhs.applicationName }
            if lhs.identity.processID != rhs.identity.processID { return lhs.identity.processID < rhs.identity.processID }
            return lhs.identity.windowID < rhs.identity.windowID
        }
    }
}

