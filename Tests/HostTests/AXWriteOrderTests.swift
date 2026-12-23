import ApplicationServices
import CoreGraphics
import Foundation
import VistileCore
import XCTest
@testable import Vistile

/// 真实 AX 写入顺序的纯逻辑测试：不构造 AX 元素，也不触碰桌面。
final class AXWriteOrderTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1_440, height: 900)

    func testGrowingWindowMovesToTargetOriginBeforeResizingWhenCurrentOriginWouldOverflowTarget() {
        let before = CGRect(x: 820, y: 520, width: 300, height: 180)
        let target = CGRect(x: 80, y: 60, width: 1_200, height: 760)
        let expandedInPlace = CGRect(origin: before.origin, size: target.size)

        XCTAssertGreaterThan(expandedInPlace.maxX, target.maxX)
        XCTAssertGreaterThan(expandedInPlace.maxY, target.maxY)
        XCTAssertEqual(AXWindowResolver.geometryWritePlan(before: before,
                                                          target: target,
                                                          screenFrames: [screen],
                                                          tolerance: 2),
                       GeometryWritePlan(steps: [.position(target.origin), .size(target.size)],
                                         waitsForShrinkReadBack: false))
    }

    func testCrossScreenGrowthKeepsConservativeSizeThenPositionOrder() {
        let left = CGRect(x: 0, y: 0, width: 2_000, height: 1_000)
        let right = CGRect(x: 2_000, y: 0, width: 1_000, height: 1_000)
        let before = CGRect(x: 2_100, y: 200, width: 180, height: 160)
        let target = CGRect(x: 500, y: 100, width: 1_800, height: 800)

        XCTAssertTrue(target.contains(before))
        XCTAssertEqual(AXWindowResolver.geometryWritePlan(before: before,
                                                          target: target,
                                                          screenFrames: [left, right],
                                                          tolerance: 2),
                       GeometryWritePlan(steps: [.size(target.size), .position(target.origin)],
                                         waitsForShrinkReadBack: false))
    }

    func testGrowthOutsideTargetKeepsSizeThenPositionOrder() {
        let before = CGRect(x: 1_100, y: 200, width: 300, height: 180)
        let target = CGRect(x: 80, y: 60, width: 1_200, height: 760)

        XCTAssertFalse(target.contains(before))
        XCTAssertEqual(AXWindowResolver.geometryWritePlan(before: before,
                                                          target: target,
                                                          screenFrames: [screen],
                                                          tolerance: 2),
                       GeometryWritePlan(steps: [.size(target.size), .position(target.origin)],
                                         waitsForShrinkReadBack: false))
    }

    func testShrinkRetainsSizeThenReadBackThenPositionPolicy() {
        let before = CGRect(x: 200, y: 180, width: 900, height: 500)
        let target = CGRect(x: 80, y: 60, width: 600, height: 400)
        XCTAssertEqual(AXWindowResolver.geometryWritePlan(before: before,
                                                          target: target,
                                                          screenFrames: [screen],
                                                          tolerance: 2),
                       GeometryWritePlan(steps: [.size(target.size), .position(target.origin)],
                                         waitsForShrinkReadBack: true))

        // 一个方向缩小、另一个方向增长时也仍属于缩小等待路径。
        let mixedTarget = CGRect(x: 80, y: 60, width: 600, height: 700)
        XCTAssertEqual(AXWindowResolver.geometryWritePlan(before: before,
                                                          target: mixedTarget,
                                                          screenFrames: [screen],
                                                          tolerance: 2),
                       GeometryWritePlan(steps: [.size(mixedTarget.size), .position(mixedTarget.origin)],
                                         waitsForShrinkReadBack: true))

        let originFixedTarget = CGRect(x: 200, y: 180, width: 600, height: 400)
        XCTAssertEqual(AXWindowResolver.geometryWritePlan(before: before,
                                                          target: originFixedTarget,
                                                          screenFrames: [screen],
                                                          tolerance: 2),
                       GeometryWritePlan(steps: [.size(originFixedTarget.size)],
                                         waitsForShrinkReadBack: true))
    }

    func testUnchangedSideIsOmittedAndNoOpWritesNothing() {
        let base = CGRect(x: 100, y: 120, width: 600, height: 400)
        let moved = CGRect(x: 180, y: 160, width: 600, height: 400)
        let moveOnly = AXWindowResolver.geometryWritePlan(before: base,
                                                          target: moved,
                                                          screenFrames: [screen],
                                                          tolerance: 2)
        XCTAssertEqual(moveOnly,
                       GeometryWritePlan(steps: [.position(moved.origin)], waitsForShrinkReadBack: false))
        XCTAssertFalse(moveOnly.writesSize)
        XCTAssertTrue(moveOnly.writesPosition)

        let resized = CGRect(x: 100, y: 120, width: 800, height: 500)
        let resizeOnly = AXWindowResolver.geometryWritePlan(before: base,
                                                            target: resized,
                                                            screenFrames: [screen],
                                                            tolerance: 2)
        XCTAssertEqual(resizeOnly,
                       GeometryWritePlan(steps: [.size(resized.size)], waitsForShrinkReadBack: false))
        XCTAssertTrue(resizeOnly.writesSize)
        XCTAssertFalse(resizeOnly.writesPosition)

        let unchanged = AXWindowResolver.geometryWritePlan(before: base,
                                                           target: base,
                                                           screenFrames: [screen],
                                                           tolerance: 2)
        XCTAssertEqual(unchanged, GeometryWritePlan(steps: [], waitsForShrinkReadBack: false))
        XCTAssertFalse(unchanged.writesSize)
        XCTAssertFalse(unchanged.writesPosition)
    }

    func testMoveBeforeGrowthRequiresSettledPositionAndHonorsRevocation() {
        let targetOrigin = CGPoint(x: 80, y: 60)
        let oldFrame = CGRect(x: 820, y: 520, width: 300, height: 180)
        let movedFrame = CGRect(x: 80, y: 60, width: 300, height: 180)

        XCTAssertEqual(AXWindowResolver.expansionDecision(afterPositionReadBack: movedFrame,
                                                          targetOrigin: targetOrigin,
                                                          permitGranted: true),
                       .expand)
        XCTAssertEqual(AXWindowResolver.expansionDecision(afterPositionReadBack: movedFrame.offsetBy(dx: 1, dy: -1),
                                                          targetOrigin: targetOrigin,
                                                          permitGranted: true),
                       .expand)
        XCTAssertEqual(AXWindowResolver.expansionDecision(afterPositionReadBack: oldFrame,
                                                          targetOrigin: targetOrigin,
                                                          permitGranted: true),
                       .stop)
        XCTAssertEqual(AXWindowResolver.expansionDecision(afterPositionReadBack: nil,
                                                          targetOrigin: targetOrigin,
                                                          permitGranted: true),
                       .stop)
        XCTAssertEqual(AXWindowResolver.expansionDecision(afterPositionReadBack: movedFrame,
                                                          targetOrigin: targetOrigin,
                                                          permitGranted: false),
                       .cancelled)
        XCTAssertEqual(AXWindowResolver.expansionDecision(afterPositionReadBack: oldFrame,
                                                          targetOrigin: targetOrigin,
                                                          permitGranted: false),
                       .cancelled)
    }

    func testCancelledPartialMoveAndCompensationPreserveWriteFacts() {
        let before = CGRect(x: 820, y: 520, width: 300, height: 180)
        let moved = CGRect(x: 80, y: 60, width: 300, height: 180)
        let target = CGRect(x: 80, y: 60, width: 1_200, height: 760)
        let error = Int(AXError.cannotComplete.rawValue)

        let partial = AXWindowResolver.cancelledReport(target: target,
                                                        before: before,
                                                        wroteSize: false,
                                                        wrotePosition: true,
                                                        readBack: moved,
                                                        positionError: error,
                                                        readBackMS: 12)
        XCTAssertEqual(partial.outcome, .cancelled(wroteSize: false, wrotePosition: true, readBack: moved))
        XCTAssertFalse(partial.didWriteSize)
        XCTAssertTrue(partial.didWritePosition)
        XCTAssertEqual(partial.sizeWriteError, Int(AXError.cannotComplete.rawValue))
        XCTAssertEqual(partial.positionWriteError, error)
        XCTAssertEqual(partial.readBack, moved)
        XCTAssertEqual(partial.readBackMS, 12)

        var first = AXWindowResolver.classify(target: target, before: before,
                                               sizeError: 0, positionError: 0,
                                               readBack: moved, tolerance: 2)
        first.didWriteSize = true
        first.didWritePosition = true
        first.readBackMS = 10

        let compensated = AXWindowResolver.cancelledReport(target: target,
                                                            before: moved,
                                                            wroteSize: false,
                                                            wrotePosition: true,
                                                            readBack: moved,
                                                            sizeError: 0,
                                                            positionError: 0,
                                                            readBackMS: 5)
        let combined = AXWindowResolver.combinedReport(first: first, compensated: compensated)
        XCTAssertTrue(combined.isCancelled)
        XCTAssertTrue(combined.didWriteSize)
        XCTAssertTrue(combined.didWritePosition)
        XCTAssertEqual(combined.readBack, moved)
        XCTAssertEqual(combined.readBackMS, 15)
        XCTAssertEqual(combined.outcome, .cancelled(wroteSize: true, wrotePosition: true, readBack: moved))

        let compensatedExact = AXWindowResolver.classify(target: target, before: moved,
                                                          sizeError: 0, positionError: 0,
                                                          readBack: target, tolerance: 2)
        var second = compensatedExact
        second.didWriteSize = true
        second.didWritePosition = true
        second.readBackMS = 7
        let preferred = AXWindowResolver.combinedReport(first: first, compensated: second)
        XCTAssertEqual(preferred.outcome, .exact(readBack: target))
        XCTAssertTrue(preferred.didWriteSize)
        XCTAssertTrue(preferred.didWritePosition)
        XCTAssertEqual(preferred.readBackMS, 17)
    }
}
