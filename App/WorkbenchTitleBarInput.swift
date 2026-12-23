import AppKit
import ApplicationServices
import VistileCore

/// 中文：先让第一击正常送达，异步确认它确实点中主窗的标题。事件回调绝不等待 AX。
/// English: Pass the first click through and validate it off-thread. Never wait for AX in a tap.
struct WorkbenchTitleHit {
    let point: CGPoint
    let frame: CGRect
    let timestamp: UInt64

    func matches(point next: CGPoint, timestamp now: UInt64, interval: TimeInterval) -> Bool {
        now >= timestamp && Double(now - timestamp) * 1e-9 <= interval
            && abs(point.x - next.x) <= 3 && abs(point.y - next.y) <= 3
    }

    static func isTitlePoint(_ point: CGPoint, window: CGRect, close: CGRect, zoom: CGRect) -> Bool {
        guard window.contains(point), window.intersects(close), window.intersects(zoom),
              close.width > 0, zoom.width > 0, abs(close.midY - zoom.midY) <= 4,
              zoom.midY - window.minY < 48 else { return false }
        let controls = close.union(zoom).insetBy(dx: -6, dy: -6)
        return !controls.contains(point) && point.y >= window.minY + 2
            && point.y <= zoom.maxY + 5 && point.x > window.minX + 4 && point.x < window.maxX - 4
    }

    // Chrome 把标签和空白都映射到覆盖整行的 AXGroup。只认最后一个标签及新建按钮之后的空隙。
    // Chrome exposes a group over the tab row. Exclude the entire occupied span and new-tab control.
    static func isEmptyTabStrip(_ point: CGPoint, strip: CGRect, tabs: [CGRect]) -> Bool {
        guard !tabs.isEmpty, strip.height > 0, strip.height <= 56,
              strip.insetBy(dx: 6, dy: 2).contains(point),
              tabs.allSatisfy({ !$0.isEmpty && strip.intersects($0) }),
              let end = tabs.map(\.maxX).max() else { return false }
        return point.x > end + 52
    }

    // 标签较少时，Chrome 会在新建标签按钮后单独暴露一个空白分组。
    // With few tabs Chrome exposes a separate spacer after the new-tab button.
    static func isChromeSpacer(_ point: CGPoint, spacer: CGRect, tabs: CGRect, button: CGRect) -> Bool {
        guard spacer.height > 0, spacer.height <= 56, spacer.width > 12,
              spacer.insetBy(dx: 6, dy: 2).contains(point),
              !tabs.isEmpty, !button.isEmpty, tabs.minX < button.minX,
              tabs.maxX <= button.maxX, button.maxX <= spacer.minX + 1,
              spacer.minX - button.maxX <= 32,
              abs(tabs.midY - spacer.midY) <= 3, abs(button.midY - spacer.midY) <= 3 else { return false }
        return true
    }

    // 自绘标题栏可能由 WebView 或无操作的分组承载。只允许已知应用的空白区域。
    // Limit custom title hits to passive surfaces in known applications.
    static func usesCustomTitleBar(_ bundleID: String?) -> Bool {
        switch bundleID {
        case "ai.opencode.desktop", "ai.opencode.desktop.dev", "com.tencent.ugit",
             "com.tencent.workbuddy.mac", "ai.l0ng.openidea": return true
        default: return false
        }
    }

    static func isPassiveTitleSurface(_ point: CGPoint, window: CGRect, surface: CGRect,
                                      role: String, actions: [String], focused: Bool) -> Bool {
        guard [kAXGroupRole, "AXWebArea", kAXScrollAreaRole, kAXToolbarRole, kAXSplitGroupRole].contains(role),
              !focused, !actions.contains(where: { [kAXPressAction, kAXPickAction, kAXConfirmAction].contains($0) }),
              surface.contains(point), surface.width >= 48, surface.height >= 12,
              surface.minY <= window.minY + 10, point.y <= window.minY + 40,
              point.x > window.minX + 86, point.x < window.maxX - 12 else { return false }
        return true
    }

    static func resolve(point: CGPoint, timestamp: UInt64, expected: AXUIElement, bundleID: String?) -> Self? {
        func value(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
            var result: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
            return result
        }
        func child(_ element: AXUIElement, _ key: String) -> AXUIElement? {
            AXElementValues.windowElement(from: value(element, key))
        }
        func rect(_ element: AXUIElement) -> CGRect? {
            if let pair = AXElementValues.attributes(element, [kAXPositionAttribute, kAXSizeAttribute]) {
                return AXElementValues.rect(position: pair[0], size: pair[1])
            }
            return AXElementValues.rect(position: value(element, kAXPositionAttribute),
                                        size: value(element, kAXSizeAttribute))
        }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.08)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success,
              let hit else { return nil }
        // 工具栏、未识别的自绘元素和文本均交还原应用。
        var checkTabs = false
        var customRole: String?
        let window: AXUIElement
        if CFEqual(hit, expected) {
            window = hit
        } else {
            guard let owner = child(hit, kAXWindowAttribute), CFEqual(owner, expected),
                  let role = value(hit, kAXRoleAttribute) as? String else { return nil }
            if bundleID == "com.google.Chrome" && role == kAXGroupRole {
                checkTabs = true
            } else if usesCustomTitleBar(bundleID), role != kAXStaticTextRole {
                customRole = role
            } else {
                guard role == kAXStaticTextRole, let title = child(owner, kAXTitleUIElementAttribute),
                      CFEqual(hit, title) else { return nil }
            }
            window = owner
        }
        let keys = [kAXSubroleAttribute, kAXMainAttribute, kAXCloseButtonAttribute, kAXZoomButtonAttribute,
                    kAXPositionAttribute, kAXSizeAttribute]
        let info = AXElementValues.attributes(window, keys)
        func attribute(_ index: Int) -> CFTypeRef? { info?[index] ?? value(window, keys[index]) }
        guard attribute(0) as? String == kAXStandardWindowSubrole,
              attribute(1) as? Bool == true,
              let close = AXElementValues.windowElement(from: attribute(2)),
              let zoom = AXElementValues.windowElement(from: attribute(3)) ?? child(window, kAXFullScreenButtonAttribute),
              let frame = AXElementValues.rect(position: attribute(4), size: attribute(5)),
              let red = rect(close), let green = rect(zoom),
              isTitlePoint(point, window: frame, close: red, zoom: green) else { return nil }
        if let customRole {
            var rawActions: CFArray?
            guard let surface = rect(hit),
                  AXUIElementCopyActionNames(hit, &rawActions) == .success,
                  let actions = rawActions as? [String],
                  isPassiveTitleSurface(point, window: frame, surface: surface, role: customRole,
                                        actions: actions, focused: value(hit, kAXFocusedAttribute) as? Bool == true)
            else { return nil }
        }
        if checkTabs {
            guard let strip = rect(hit), abs(strip.minY - frame.minY) <= 2, strip.contains(point),
                  let parent = child(hit, kAXParentAttribute),
                  let siblings = value(parent, kAXChildrenAttribute) as? [AXUIElement],
                  let index = siblings.firstIndex(where: { CFEqual($0, hit) }) else { return nil }
            if siblings.count == 2 {
                let group = siblings[1 - index]
                guard value(group, kAXRoleAttribute) as? String == kAXTabGroupRole, rect(group) == strip,
                      let tabs = value(group, kAXChildrenAttribute) as? [AXUIElement],
                      !tabs.isEmpty, tabs.count <= 32 else { return nil }
                var frames: [CGRect] = []
                for tab in tabs {
                    guard let tabFrame = rect(tab), tabFrame.maxX + 52 < point.x else { return nil }
                    frames.append(tabFrame)
                }
                guard isEmptyTabStrip(point, strip: strip, tabs: frames) else { return nil }
            } else {
                guard index >= 2, index == siblings.count - 1,
                      let children = value(hit, kAXChildrenAttribute) as? [AXUIElement], children.isEmpty,
                      value(siblings[index - 1], kAXRoleAttribute) as? String == kAXButtonRole,
                      let button = rect(siblings[index - 1]),
                      let peers = value(siblings[index - 2], kAXChildrenAttribute) as? [AXUIElement],
                      let group = peers.first(where: { value($0, kAXRoleAttribute) as? String == kAXTabGroupRole }),
                      let tabs = rect(group),
                      isChromeSpacer(point, spacer: strip, tabs: tabs, button: button) else { return nil }
            }
        }
        return Self(point: point, frame: frame, timestamp: timestamp)
    }
}

@MainActor
final class WorkbenchTitleBarInput {
    struct Target {
        let session: UUID
        let identity: WindowIdentity
        let element: AXUIElement
        let revision: Int
        var bundleID: String?
        var knownFrames: [CGRect] = []
    }
    typealias HitTest = (Target, CGPoint, UInt64) async -> WorkbenchTitleHit?
    private let hitTest: HitTest

    init(hitTest: @escaping HitTest = { target, point, time in
        await AXExecutor.shared.submit(pid: target.identity.processID) {
            WorkbenchTitleHit.resolve(point: point, timestamp: time, expected: target.element, bundleID: target.bundleID)
        }
    }) {
        self.hitTest = hitTest
    }

    var target: (() -> Target?)?
    var toggle: ((Target, CGRect) -> Bool)?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private(set) var validation: Task<Void, Never>?
    private var first: (Target, WorkbenchTitleHit)?
    private var miss: String?
    private var suppressRelease = false

    static func supports(_ action: String?, minimizes: Bool) -> Bool {
        guard !minimizes else { return false }
        switch action?.lowercased() {
        case nil, "maximize", "zoom", "fill": return true
        default: return false
        }
    }

    func start() {
        guard tap == nil, Self.supports(UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick"),
                                       minimizes: UserDefaults.standard.bool(forKey: "AppleMiniaturizeOnDoubleClick"))
        else { return }
        let mask = [CGEventType.leftMouseDown, .leftMouseUp, .leftMouseDragged].reduce(CGEventMask(0)) {
            $0 | (1 << $1.rawValue)
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                           options: .defaultTap, eventsOfInterest: mask, callback: {
            _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let input = Unmanaged<WorkbenchTitleBarInput>.fromOpaque(context).takeUnretainedValue()
            let consume = MainActor.assumeIsolated { input.receive(type, event) }
            return consume ? nil : Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            CFMachPortInvalidate(port)
            return
        }
        tap = port
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    func stop() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        source = nil
        tap = nil
        reset()
    }

    deinit {
        if let tap { CFMachPortInvalidate(tap) }
    }

    private func reset() {
        validation?.cancel()
        validation = nil
        first = nil
        miss = nil
        suppressRelease = false
    }

    func receive(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            reset()
            if let tap, type == .tapDisabledByTimeout { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        if type == .leftMouseUp {
            defer { suppressRelease = false }
            return suppressRelease
        }
        if type == .leftMouseDragged {
            if suppressRelease { return true }
            reset()
            miss = "drag"
            return false
        }
        let candidate = first
        let previousMiss = validation != nil ? "pending" : miss
        reset()
        guard type == .leftMouseDown,
              event.flags.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl]).isEmpty else { return false }
        let count = event.getIntegerValueField(.mouseEventClickState)
        func pass(_ reason: String) -> Bool {
            if count == 1 { miss = reason }
            if count == 2 {
                VistileLog.session.log(level: .info, "[双击] 交回原应用：\(reason, privacy: .public)")
            }
            return false
        }
        guard let current = target?() else { return pass("target") }
        let pid = event.getIntegerValueField(.eventTargetUnixProcessID)
        let id = event.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent)
        guard pid <= 0 || pid == Int64(current.identity.processID),
              id <= 0 || id == Int64(current.identity.windowID) else { return pass("windowID") }
        let point = event.location, time = event.timestamp
        switch count {
        case 1:
            guard current.knownFrames.isEmpty || current.knownFrames.contains(where: {
                $0.contains(point) && point.y <= $0.minY + 64
            }) else { return pass("bounds") }
            validation = Task(priority: .userInitiated) { [weak self, hitTest] in
                guard !Task.isCancelled else { return }
                let result = await hitTest(current, point, time)
                guard !Task.isCancelled else { return }
                self?.validation = nil
                guard let result else { self?.miss = "hit"; return }
                self?.first = (current, result)
            }
        case 2:
            guard let (initial, hit) = candidate else { return pass(previousMiss ?? "unpaired") }
            guard initial.session == current.session,
                  initial.identity == current.identity, initial.revision == current.revision,
                  CFEqual(initial.element, current.element) else { return pass("revision") }
            guard hit.matches(point: point, timestamp: time, interval: NSEvent.doubleClickInterval)
            else { return pass("interval") }
            guard toggle?(current, hit.frame) == true else { return pass("plan") }
            suppressRelease = true
            return true
        default: break
        }
        return false
    }
}
