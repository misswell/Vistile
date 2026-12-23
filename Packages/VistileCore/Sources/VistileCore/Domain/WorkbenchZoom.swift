import CoreGraphics
import Foundation

/// 中文：工作台内的可逆缩放独立于会话退出恢复。只有成功读回才提交记忆。
/// English: A workbench zoom is separate from session recovery. Only verified frames become memory.
public struct WorkbenchZoom: Hashable, Sendable {
    public let before: CGRect
    public let target: CGRect
    public let area: CGRect
    public let expanding: Bool

    public var durationMS: Int { expanding ? 160 : 140 }

    static func plan(current: CGRect, area: CGRect, previous: WorkbenchZoomMemory?,
                     original: CGRect?, minimum: CGSize) -> WorkbenchZoom? {
        guard current.width > 0, current.height > 0, area.width > 0, area.height > 0,
              current.intersects(area) else { return nil }
        let learned = previous?.area == area && previous?.maximized.map {
            WindowTransaction.framesClose($0, current, tolerance: 2)
        } == true
        let expanding = !learned && !WindowTransaction.framesClose(current, area, tolerance: 2)
        if expanding {
            return Self(before: current, target: area, area: area, expanding: true)
        }

        // 首次进入已经铺满时优先还原原窗；超出可用尺寸则留出可见的拖动空间。
        let saved = previous?.resting ?? original
        let usable = saved.flatMap { rect -> CGRect? in
            guard rect.width > 0, rect.height > 0, rect.width <= area.width, rect.height <= area.height,
                  rect.width < area.width - 2 || rect.height < area.height - 2 else { return nil }
            return rect
        }
        let width = min(area.width, max(minimum.width, usable?.width ?? floor(area.width * 0.8)))
        let height = min(area.height, max(minimum.height, usable?.height ?? floor(area.height * 0.8)))
        let x = usable?.minX ?? floor(area.midX - width / 2)
        let y = usable?.minY ?? floor(area.midY - height / 2)
        let target = CGRect(x: max(area.minX, min(x, area.maxX - width)),
                            y: max(area.minY, min(y, area.maxY - height)),
                            width: width, height: height)
        guard !WindowTransaction.framesClose(current, target, tolerance: 2) else { return nil }
        return Self(before: current, target: target, area: area, expanding: false)
    }
}

struct WorkbenchZoomMemory: Hashable, Sendable {
    var area: CGRect
    var resting: CGRect?
    var maximized: CGRect?
}

extension SessionState {
    public func mainZoomPlan(for identity: WindowIdentity, current: CGRect) -> WorkbenchZoom? {
        let bench = workbench
        guard phase == .focused(target: identity), mode == .workbench, bench.placement.main == identity,
              bench.modeTransition == .idle, !bench.mainSwitch.isBusy,
              bench.armed == nil, bench.activeContext == nil, bench.mainFrameWrite == nil, bench.recoveryRequired == nil,
              !bench.pendingReturnToOverview, bench.pendingExternalFocus == nil,
              bench.pendingRailSelection == nil, let area = bench.snapshot?.layout.mainRect,
              let record = records[identity], record.allowsGeometryControl, !record.isMinimized,
              let entry = transactions[identity], entry.state.requiresRestore else { return nil }
        return WorkbenchZoom.plan(current: current, area: area, previous: bench.zoomMemory[identity],
                                  original: entry.originalFrame,
                                  minimum: bench.observedMinimumMainSizes[identity] ?? .zero)
    }
}
