import XCTest
import AppKit
import VistileCore
@testable import Vistile

final class WorkbenchTitleBarTests: XCTestCase {
    func testCustomTitleBarRequiresPassiveBackgroundOnKnownApps() {
        for bundle in ["ai.opencode.desktop.dev", "ai.opencode.desktop", "com.tencent.ugit",
                       "com.tencent.workbuddy.mac", "ai.l0ng.openidea"] {
            XCTAssertTrue(WorkbenchTitleHit.usesCustomTitleBar(bundle))
        }
        XCTAssertFalse(WorkbenchTitleHit.usesCustomTitleBar("com.google.Chrome"))
        XCTAssertFalse(WorkbenchTitleHit.usesCustomTitleBar(nil))
        let window = CGRect(x: -1530, y: 170, width: 900, height: 580)
        func hit(_ role: String, _ actions: [String] = [], x: CGFloat = 420, y: CGFloat = 18,
                 focused: Bool = false, surface: CGRect? = nil) -> Bool {
            WorkbenchTitleHit.isPassiveTitleSurface(CGPoint(x: window.minX + x, y: window.minY + y),
                window: window, surface: surface ?? window, role: role, actions: actions, focused: focused)
        }
        XCTAssertTrue(hit("AXGroup"))
        XCTAssertTrue(hit("AXWebArea", ["AXShowMenu"]))
        XCTAssertTrue(hit("AXToolbar"))
        XCTAssertFalse(hit("AXGroup", ["AXPress"]))
        XCTAssertFalse(hit("AXTextField"))
        XCTAssertFalse(hit("AXButton"))
        XCTAssertFalse(hit("AXTabGroup"))
        XCTAssertFalse(hit("AXStaticText"))
        XCTAssertFalse(hit("AXGroup", x: 60))
        XCTAssertFalse(hit("AXGroup", y: 48))
        XCTAssertFalse(hit("AXGroup", focused: true))
        XCTAssertFalse(hit("AXGroup", surface: CGRect(x: -1120, y: 170, width: 24, height: 24)))
    }

    func testOnlyTitleStripAwayFromControlsAndResizeEdgesQualifies() {
        let frame = CGRect(x: -1280, y: 40, width: 990, height: 740)
        let red = CGRect(x: -1268, y: 48, width: 14, height: 14)
        let green = red.offsetBy(dx: 40, dy: 0)
        func hit(_ x: CGFloat, _ y: CGFloat) -> Bool {
            WorkbenchTitleHit.isTitlePoint(CGPoint(x: x, y: y), window: frame, close: red, zoom: green)
        }
        XCTAssertTrue(hit(-980, 55))
        XCTAssertFalse(hit(-1242, 55))
        XCTAssertFalse(hit(-1222, 55))
        XCTAssertFalse(hit(-1000, 41))
        XCTAssertFalse(hit(-1000, 90))
        XCTAssertFalse(hit(100, 55))
    }

    func testChromeTabStripRequiresVerifiedSpaceAfterTabsAndNewTabButton() {
        let strip = CGRect(x: 74, y: 0, width: 1714, height: 41)
        let tabs = [CGRect(x: 74, y: 0, width: 118, height: 41),
                    CGRect(x: 174, y: 0, width: 118, height: 41)]
        func hit(_ x: CGFloat, _ frames: [CGRect]) -> Bool {
            WorkbenchTitleHit.isEmptyTabStrip(CGPoint(x: x, y: 20), strip: strip, tabs: frames)
        }
        XCTAssertTrue(hit(600, tabs))
        XCTAssertFalse(hit(205, tabs))
        XCTAssertFalse(hit(318, tabs))
        XCTAssertFalse(hit(600, []))
        XCTAssertFalse(hit(1600, tabs + [CGRect(x: 1671, y: 0, width: 117, height: 41)]))
    }

    func testChromeSeparateSpacerExcludesTabsAndNewTabButton() {
        let tabs = CGRect(x: 126, y: 148, width: 256, height: 41)
        let button = CGRect(x: 376, y: 148, width: 28, height: 41)
        let spacer = CGRect(x: 416, y: 148, width: 832, height: 41)
        func accepts(_ x: CGFloat, row: CGRect = spacer) -> Bool {
            WorkbenchTitleHit.isChromeSpacer(CGPoint(x: x, y: 168), spacer: row, tabs: tabs, button: button)
        }
        XCTAssertTrue(accepts(815))
        XCTAssertFalse(accepts(247))
        XCTAssertFalse(accepts(388))
        XCTAssertFalse(accepts(420))
        XCTAssertFalse(accepts(815, row: spacer.offsetBy(dx: -70, dy: 0)))
        XCTAssertFalse(accepts(815, row: spacer.offsetBy(dx: 0, dy: 10)))
    }

    func testDoubleClickNeedsMatchingLocationAndSystemInterval() {
        let first = WorkbenchTitleHit(point: .zero, frame: .zero, timestamp: 100)
        XCTAssertTrue(first.matches(point: CGPoint(x: 1, y: 2), timestamp: 90_000_000, interval: 0.4))
        XCTAssertFalse(first.matches(point: CGPoint(x: 10, y: 0), timestamp: 90_000_000, interval: 0.4))
        XCTAssertFalse(first.matches(point: .zero, timestamp: 500_000_000, interval: 0.4))
        XCTAssertFalse(first.matches(point: .zero, timestamp: 99, interval: 0.4))
    }

    @MainActor
    func testRespectsDisabledAndMinimizeSystemActions() {
        XCTAssertTrue(WorkbenchTitleBarInput.supports("Maximize", minimizes: false))
        XCTAssertTrue(WorkbenchTitleBarInput.supports("Fill", minimizes: false))
        XCTAssertFalse(WorkbenchTitleBarInput.supports("None", minimizes: false))
        XCTAssertFalse(WorkbenchTitleBarInput.supports("Minimize", minimizes: false))
        XCTAssertFalse(WorkbenchTitleBarInput.supports(nil, minimizes: true))
    }

    func testSlowDividerWritesBackOffAndNewDragIsImmediate() {
        var policy = RailSizeWritePolicy()
        policy.recordWrite(at: 0)
        policy.observe(duration: 0.16)
        XCTAssertFalse(policy.allowsWrite(now: 0.17, hasInFlightWrite: false))
        XCTAssertTrue(policy.allowsWrite(now: 0.21, hasInFlightWrite: false))
        XCTAssertFalse(policy.allowsWrite(now: 1, hasInFlightWrite: true))
        policy.reset()
        XCTAssertTrue(policy.allowsWrite(now: 0.01, hasInFlightWrite: false))
    }
}

extension WorkbenchTitleBarTests {
    @MainActor
    func testSecondClickAndReleaseAreConsumedOnlyForConfirmedTitleAndAcceptedOperation() async throws {
        let frame = CGRect(x: 100, y: 100, width: 800, height: 600)
        var isTitle = true
        var accepts = true
        var revision = 1
        let input = WorkbenchTitleBarInput { _, point, timestamp in
            isTitle ? WorkbenchTitleHit(point: point, frame: frame, timestamp: timestamp) : nil
        }
        let session = UUID()
        let element = AXUIElementCreateApplication(100)
        let identity = WindowIdentity(processID: 100, processStartIdentity: 2, windowID: 12)
        input.target = { .init(session: session, identity: identity, element: element, revision: revision) }
        var calls = 0
        input.toggle = { target, before in
            XCTAssertEqual(target.identity, identity)
            XCTAssertEqual(before, frame)
            calls += 1
            return accepts
        }
        // 事件只在进程内交给过滤器，不发到系统。
        let event = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                                           mouseCursorPosition: CGPoint(x: 140, y: 114), mouseButton: .left))
        event.flags = []
        event.setIntegerValueField(.eventTargetUnixProcessID, value: 100)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: 12)
        func firstClick() async {
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            XCTAssertFalse(input.receive(.leftMouseDown, event))
            XCTAssertFalse(input.receive(.leftMouseUp, event))
            await input.validation?.value
            event.setIntegerValueField(.mouseEventClickState, value: 2)
        }
        await firstClick()
        XCTAssertTrue(input.receive(.leftMouseDown, event))
        XCTAssertTrue(input.receive(.leftMouseUp, event))
        XCTAssertFalse(input.receive(.leftMouseUp, event))
        XCTAssertEqual(calls, 1)
        await firstClick()
        revision += 1
        XCTAssertFalse(input.receive(.leftMouseDown, event))
        await firstClick()
        XCTAssertFalse(input.receive(.leftMouseDragged, event))
        XCTAssertFalse(input.receive(.leftMouseDown, event))
        isTitle = false
        await firstClick()
        XCTAssertFalse(input.receive(.leftMouseDown, event))
        XCTAssertEqual(calls, 1)
        isTitle = true
        accepts = false
        await firstClick()
        XCTAssertFalse(input.receive(.leftMouseDown, event))
        XCTAssertFalse(input.receive(.leftMouseUp, event))
        XCTAssertEqual(calls, 2)
        await firstClick()
        input.stop()
        XCTAssertFalse(input.receive(.leftMouseDown, event))
        XCTAssertEqual(calls, 2)
    }
}
