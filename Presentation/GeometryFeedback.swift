import CoreGraphics
import Foundation
import VistileCore

/// 工作台写入的短时反馈归因：按窗口保存起点、目标与实际读回，避免把在途中间帧当成用户拖动。
struct GeometryFeedback {
    private struct Entry {
        let from: CGRect
        let to: CGRect
        var actual: CGRect?
        var endedAt: TimeInterval?
    }

    private let attributionWindow: TimeInterval
    private let tolerance: CGFloat
    private var entries: [WindowIdentity: Entry] = [:]

    init(attributionWindow: TimeInterval = 0.6, tolerance: CGFloat = 2) {
        self.attributionWindow = attributionWindow
        self.tolerance = tolerance
    }

    var isEmpty: Bool { entries.isEmpty }

    mutating func begin(_ identity: WindowIdentity, from: CGRect, to: CGRect, at now: TimeInterval) {
        prune(at: now)
        entries[identity] = Entry(from: from, to: to, actual: nil, endedAt: nil)
    }

    mutating func end(_ identity: WindowIdentity, actual: CGRect?, at now: TimeInterval) {
        prune(at: now)
        guard var entry = entries[identity], entry.endedAt == nil else { return }
        entry.actual = actual
        entry.endedAt = now
        entries[identity] = entry
    }

    /// 命中短时归因窗内返回程序写入或不确定；nil 表示交回既有归因逻辑。
    mutating func attribution(for identity: WindowIdentity, observed frame: CGRect,
                              at now: TimeInterval) -> GeometryChangeSource? {
        guard let entry = entries[identity] else { return nil }
        if let endedAt = entry.endedAt, now - endedAt >= attributionWindow {
            entries.removeValue(forKey: identity)
            return nil
        }
        return isExpected(frame, entry: entry) ? .programmatic : .uncertain
    }

    mutating func userPressed(_ identity: WindowIdentity) {
        if entries[identity]?.endedAt != nil { entries.removeValue(forKey: identity) }
    }

    mutating func prune(at now: TimeInterval) {
        entries = entries.filter { _, entry in
            guard let endedAt = entry.endedAt else { return true }
            return now - endedAt < attributionWindow
        }
    }

    private func isExpected(_ frame: CGRect, entry: Entry) -> Bool {
        if between(frame, entry.from, entry.to) { return true }
        guard let actual = entry.actual else { return false }
        return between(frame, entry.from, actual) || between(frame, entry.to, actual)
    }

    private func between(_ frame: CGRect, _ start: CGRect, _ end: CGRect) -> Bool {
        func within(_ value: CGFloat, _ lhs: CGFloat, _ rhs: CGFloat) -> Bool {
            value >= min(lhs, rhs) - tolerance && value <= max(lhs, rhs) + tolerance
        }
        return within(frame.minX, start.minX, end.minX) && within(frame.minY, start.minY, end.minY)
            && within(frame.width, start.width, end.width) && within(frame.height, start.height, end.height)
    }
}
