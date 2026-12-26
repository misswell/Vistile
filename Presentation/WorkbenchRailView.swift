import AppKit
import CoreGraphics
import Foundation
import Metal
import QuartzCore
import VistileCore

/// 一条轨道（顶栏 / 侧栏）的承载视图（方案 §9.4、§15.1）。
/// 与总览共用 OverviewRenderer 与 CardChrome，只按冻结投影画这一条栏：
/// 命中测试用卡片外框，滚动只改显示偏移，不改任何逻辑 slot；视图 frame 就是 viewport，
/// 越出视口的卡片由 bounds 裁掉，不画进面板内边距。
final class WorkbenchRailView: NSView {
    enum Action {
        case cardClicked(slot: RailSlotID, identity: WindowIdentity)
        /// 拖动在屏幕上松开：目标 slot 由控制器在两栏之间判定（跨栏拖动必须落在同一次事务里）。
        case cardDragged(from: RailSlotID, screenPoint: CGPoint)
        /// 提出新的滚动偏移；夹取与状态提交由 reducer 负责，视图不自己改快照。
        case scrolled(rail: RailKind, to: CGFloat)
        /// 右键菜单：把这个应用固定在顶部 / 取消固定（方案 §6.2）。
        case cardPinToggled(slot: RailSlotID, identity: WindowIdentity)
    }

    let rail: RailKind
    var onAction: ((Action) -> Void)?

    /// 与总览同一台设备：未绑定 device 的 CAMetalLayer 不会有 drawable。
    let metalLayer = CAMetalLayer()

    private struct SlotGeometry: Equatable {
        let slot: RailSlotID
        let identity: WindowIdentity?
        let cellRect: CGRect
        let contentRect: CGRect
    }

    private var slotRects: [SlotGeometry] = []
    private var slotGeometryBySlot: [RailSlotID: SlotGeometry] = [:]
    private var visibleSlotRects: [SlotGeometry] = []
    private var visibleSlotBounds: CGRect?
    private var lastDrawBounds: CGRect?
    private var chromeLayers: [RailSlotID: CardChrome] = [:]
    private var emptyLayers: [RailSlotID: EmptySlotChrome] = [:]
    private(set) var lastCards: [RailSlotID: WorkbenchCard] = [:]
    /// 过渡承载层正在画这些身份：栏里对应的卡片（含底板与标题）先藏起来，避免出现两份。
    private var hiddenIdentities: Set<WindowIdentity> = []
    private var hiddenDirty = false
    /// 最近一次投影里的滚动偏移：scrollWheel 在它基础上提出新值。
    private(set) var scrollOffset: CGFloat = 0
    private var hoveredSlot: RailSlotID?
    private var hoverScreenPoint: CGPoint?
    private var accentColor = NSColor.controlAccentColor
    private var showsTitles = true
    private var chromeStyle = OverviewStyle.standard
    private var hasConfiguration = false
    private var renderConfigurationDirty = true
    /// CG 全局坐标原点到视图左下的换算基准（视图左上角在 CG 里的坐标）。
    private var originInCG = CGPoint.zero
    private var backingScaleFactor: CGFloat = 2

    init(rail: RailKind, frame frameRect: NSRect, metal: MetalContext) {
        self.rail = rail
        super.init(frame: frameRect)
        commonInit(device: metal.device)
    }

    required init?(coder: NSCoder) {
        rail = .top
        super.init(coder: coder)
        commonInit(device: MTLCreateSystemDefaultDevice())
    }

    private func commonInit(device: MTLDevice?) {
        ImmediateLayerUpdates.configure(metalLayer)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        layer = CALayer()
        layer?.masksToBounds = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.isOpaque = false
        metalLayer.backgroundColor = NSColor.clear.cgColor
        metalLayer.contentsScale = 2
        metalLayer.zPosition = 0
        layer?.addSublayer(metalLayer)
        let chrome = CALayer()
        chrome.name = "chrome"
        chrome.zPosition = 1
        layer?.addSublayer(chrome)
    }

    override var isFlipped: Bool { false }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    private var chromeHost: CALayer? {
        layer?.sublayers?.first { $0.name == "chrome" }
    }

    // MARK: - 配置

    func configure(cgOrigin: CGPoint,
                   scale: CGFloat,
                   chromeStyle: OverviewStyle,
                   showsTitles: Bool,
                   accent: NSColor) {
        guard !hasConfiguration || originInCG != cgOrigin || backingScaleFactor != scale
                || self.chromeStyle != chromeStyle || self.showsTitles != showsTitles || accentColor != accent else { return }
        hasConfiguration = true
        if self.chromeStyle != chromeStyle || backingScaleFactor != scale {
            renderConfigurationDirty = true
        }
        self.chromeStyle = chromeStyle
        self.showsTitles = showsTitles
        accentColor = accent
        originInCG = cgOrigin
        backingScaleFactor = scale
        metalLayer.contentsScale = scale
        for chrome in chromeLayers.values { chrome.container.contentsScale = scale }
        syncLayerGeometry()
    }

    // MARK: - 同步与绘制

    /// 过渡承载层接管这些卡片：两栏按新集合重绘一次（返回是否有变化）。
    @discardableResult
    func setHiddenRailIdentities(_ identities: Set<WindowIdentity>) -> Bool {
        guard identities != hiddenIdentities else { return false }
        hiddenIdentities = identities
        hiddenDirty = true
        return true
    }

    /// 按冻结投影重建这一条栏的几何与装饰层；画面重绘由新帧或几何变化驱动。
    /// 搜索过滤只影响视图：不匹配的卡片整格退场（与总览同一条规则），
    /// 其余卡片的逻辑 slot、格子几何与滚动偏移都不变（方案 §5.5.5、§6.1）。
    func update(snapshot: WorkbenchLayoutSnapshot,
                cards: [WorkbenchCard],
                emptySlots: [RailSlotID],
                searchQuery: String,
                renderer: OverviewRenderer,
                mailboxes: (WindowIdentity) -> FrameMailbox<MetalFrame>?) {
        let oldGeometry = slotRects
        scrollOffset = snapshot.scrollOffset(rail: rail)
        let bySlot = Dictionary(uniqueKeysWithValues: cards.map { ($0.slot, $0) })
        lastCards = bySlot
        let layout = snapshot.layout
        slotRects = layout.slotOrder
            .filter { $0.rail == rail }
            .compactMap { slot in
                guard let cell = snapshot.rect(for: slot), let content = snapshot.contentRect(for: slot) else { return nil }
                let card = bySlot[slot]
                if let card, !searchQuery.isEmpty, !card.record.matches(searchQuery: searchQuery) { return nil }
                return SlotGeometry(slot: slot,
                                    identity: card?.identity,
                                    cellRect: viewRect(cell),
                                    contentRect: viewRect(content))
            }
        slotGeometryBySlot.removeAll(keepingCapacity: true)
        slotGeometryBySlot.reserveCapacity(slotRects.count)
        for entry in slotRects where slotGeometryBySlot[entry.slot] == nil {
            slotGeometryBySlot[entry.slot] = entry
        }
        let geometryChanged = slotRects != oldGeometry
        if geometryChanged { visibleSlotBounds = nil }
        if let gesture, let slot = gesture.slot,
           slotGeometryBySlot[slot]?.identity != gesture.identity {
            cancelMouseGesture()
        }
        if gesture == nil, let hoverScreenPoint, let window {
            let point = convert(window.convertPoint(fromScreen: hoverScreenPoint), from: nil)
            updateHover(point)
        }

        // 装饰层只保留此刻可能被看见的 slot：滚动轨道可以很长，不为屏幕外的卡片建层。
        let emptySet = Set(emptySlots)
        var keep: Set<RailSlotID> = []
        for entry in visibleGeometry() {
            keep.insert(entry.slot)
            if let identity = entry.identity, hiddenIdentities.contains(identity) {
                // 这张卡片此刻由过渡承载层绘制：栏里的副本（画面、底板、标题）一起藏起来。
                chromeLayers[entry.slot]?.container.isHidden = true
                emptyLayers[entry.slot]?.container.isHidden = true
                continue
            }
            let record = bySlot[entry.slot]?.record
            if entry.identity == nil, emptySet.contains(entry.slot) {
                chromeLayers[entry.slot]?.container.isHidden = true
                let chrome = emptyLayers[entry.slot] ?? {
                    let created = EmptySlotChrome()
                    chromeHost?.addSublayer(created.container)
                    emptyLayers[entry.slot] = created
                    return created
                }()
                chrome.container.isHidden = false
                chrome.layout(in: entry.cellRect, style: chromeStyle, scale: backingScaleFactor)
                continue
            }
            emptyLayers[entry.slot]?.container.isHidden = true
            let chrome = chromeLayers[entry.slot] ?? {
                let created = CardChrome()
                // Rail-only chrome: keep the overview's title treatment unchanged.
                created.titleBar.backgroundColor = NSColor.white.withAlphaComponent(0.035).cgColor
                created.titleText.foregroundColor = NSColor.white.withAlphaComponent(0.88).cgColor
                chromeHost?.addSublayer(created.container)
                chromeLayers[entry.slot] = created
                return created
            }()
            chrome.container.isHidden = false
            applyChrome(chrome, entry: entry, record: record)
        }
        for (slot, chrome) in chromeLayers where !keep.contains(slot) {
            chrome.container.removeFromSuperlayer()
            chromeLayers.removeValue(forKey: slot)
        }
        for (slot, chrome) in emptyLayers where !keep.contains(slot) {
            chrome.container.removeFromSuperlayer()
            emptyLayers.removeValue(forKey: slot)
        }

        let forced = geometryChanged || hiddenDirty || renderConfigurationDirty
        hiddenDirty = false
        renderConfigurationDirty = false
        redraw(using: renderer, mailboxes: mailboxes, force: forced)
    }

    private func applyChrome(_ chrome: CardChrome, entry: SlotGeometry, record: WindowRecord?) {
        let title = record.map { "\($0.applicationName) — \($0.title)" } ?? ""
        chrome.layout(in: entry.cellRect, style: chromeStyle, showsTitle: showsTitles, showsStatus: false)
        chrome.apply(title: title,
                     status: nil,
                     isSelected: lastCards[entry.slot]?.isCurrent == true,
                     isHovered: hoveredSlot == entry.slot,
                     accent: accentColor,
                     style: chromeStyle,
                     showsTitle: showsTitles,
                     scale: backingScaleFactor)
        chrome.titleText.contentsScale = backingScaleFactor
        chrome.pinBadge.contentsScale = backingScaleFactor
        chrome.applyPinned(lastCards[entry.slot]?.isPinned == true)
    }

    func chrome(for slot: RailSlotID) -> CardChrome? { chromeLayers[slot] }

    private func refreshChrome(for slots: [RailSlotID]) {
        for slot in slots {
            guard let chrome = chromeLayers[slot], let entry = slotGeometryBySlot[slot] else { continue }
            applyChrome(chrome, entry: entry, record: lastCards[slot]?.record)
        }
    }

    /// 几何或视口变化时更新一次；捕获帧和鼠标移动只遍历屏幕内的格子。
    private func visibleGeometry() -> [SlotGeometry] {
        if visibleSlotBounds != bounds {
            visibleSlotRects = slotRects.filter { $0.cellRect.intersects(bounds) }
            visibleSlotBounds = bounds
        }
        return visibleSlotRects
    }

    /// 有新鲜帧或几何变化才提交绘制；屏幕外的卡片不进入 draw 列表。
    func redraw(using renderer: OverviewRenderer,
                mailboxes: (WindowIdentity) -> FrameMailbox<MetalFrame>?,
                force: Bool = false) {
        let visible = visibleGeometry()
        let sources = visible.compactMap { entry -> (identity: WindowIdentity, mailbox: FrameMailbox<MetalFrame>)? in
            guard let identity = entry.identity, let mailbox = mailboxes(identity) else { return nil }
            return (identity, mailbox)
        }
        let changed = renderer.absorbFrames(from: sources)
        guard changed || force || lastDrawBounds != bounds else { return }

        syncLayerGeometry()
        let content = drawingContent(using: renderer)
        renderer.draw(layer: metalLayer,
                      cards: content.cards,
                      placeholders: [],
                      panels: content.panels,
                      viewBounds: bounds,
                      scale: backingScaleFactor,
                      clearColor: content.clearColor)
        lastDrawBounds = bounds
    }

    /// Shared by submission and geometry tests. Rounded GPU fills, not rectangular
    /// placeholders under a rounded border, leave the shell visible between cards.
    func drawingContent(using renderer: OverviewRenderer)
        -> (cards: [CardDraw], panels: [PanelDraw], clearColor: SIMD4<Float>) {
        var cards: [CardDraw] = []
        var panels: [PanelDraw] = []
        for entry in visibleGeometry() {
            // 由过渡承载层绘制的身份：栏里连底板带画面都不画，交给承载层画一份。
            if let identity = entry.identity, hiddenIdentities.contains(identity) { continue }
            let radius = max(0, min(chromeStyle.cornerRadius, min(entry.cellRect.width, entry.cellRect.height) / 2))
            let fill = entry.identity == nil
                ? SIMD4<Float>(0.125, 0.133, 0.153, 1)
                : SIMD4<Float>(0.145, 0.153, 0.176, 1)
            panels.append(PanelDraw(rect: entry.cellRect, fill: fill, stroke: .zero,
                                    strokeWidth: 0, cornerRadius: radius))
            guard let identity = entry.identity else { continue }
            let aspect = TransitionSceneFactory.aspect(frame: renderer.texture(for: identity),
                                                        recordFrame: lastCards[entry.slot]?.record.frame,
                                                        fallback: entry.contentRect)
            // Fit the entire image inside the rounded plate's safe rectangle. Do not
            // mask the captured image: even a window's bottom corners must remain visible.
            let safeContent = entry.contentRect.intersection(entry.cellRect.insetBy(dx: radius / 2, dy: radius / 2))
            guard !safeContent.isNull, safeContent.width > 0, safeContent.height > 0 else { continue }
            let imageRect = TransitionTimeline.aspectFit(aspect: aspect, in: safeContent)
            cards.append(CardDraw(identity: identity, imageRect: imageRect, opacity: 1, frame: nil))
        }
        return (cards, panels, .zero)
    }

    func syncLayerGeometry() {
        metalLayer.frame = CGRect(origin: .zero, size: bounds.size)
        metalLayer.contentsScale = backingScaleFactor
        let pixels = CGSize(width: (bounds.width * backingScaleFactor).rounded(),
                            height: (bounds.height * backingScaleFactor).rounded())
        if pixels.width > 1, pixels.height > 1, metalLayer.drawableSize != pixels {
            metalLayer.drawableSize = pixels
        }
    }

    /// CG 全局（左上原点）到视图本地（左下原点）的换算。视图 frame 就是 viewport。
    private func viewRect(_ cgRect: CGRect) -> CGRect {
        CGRect(x: cgRect.minX - originInCG.x,
               y: (bounds.height + originInCG.y) - cgRect.maxY,
               width: cgRect.width,
               height: cgRect.height)
    }

    // MARK: - 命中的事实（供交互与探针共用）

    /// 命中的占用卡片：点击与拖动起点都用它。
    func hitTestCard(at point: CGPoint) -> (slot: RailSlotID, identity: WindowIdentity)? {
        guard bounds.contains(point),
              let entry = visibleGeometry().first(where: { $0.cellRect.contains(point) }),
              let identity = entry.identity else {
            return nil
        }
        return (entry.slot, identity)
    }

    /// 命中的逻辑 slot：拖动落点允许是空位（拖到空位就是移过去）。
    func hitTestSlot(at point: CGPoint) -> RailSlotID? {
        guard bounds.contains(point) else { return nil }
        return visibleGeometry().first { $0.cellRect.contains(point) }?.slot
    }

    /// 某个 slot 的视图本地中心：P0 探针用它造真实鼠标事件。返回 nil 表示此刻不在画面上。
    func cellCenter(for slot: RailSlotID) -> CGPoint? {
        guard let entry = slotGeometryBySlot[slot] else { return nil }
        let visible = entry.cellRect.intersection(bounds)
        guard !visible.isNull, visible.width > 0, visible.height > 0 else { return nil }
        return CGPoint(x: visible.midX, y: visible.midY)
    }

    /// 可见的卡片格数：宿主测试与诊断用，证明"可见 n"不是编的。
    var visibleCardCount: Int {
        visibleGeometry().filter { $0.identity != nil }.count
    }

    /// 某格的「已固定」标记此刻是否可见：宿主测试与诊断用，证明画出来的和展示事实一致。
    /// nil = 这一格此刻没有建层（被过滤或在视口外）。
    func pinBadgeVisible(for slot: RailSlotID) -> Bool? {
        chromeLayers[slot].map { !$0.pinBadge.isHidden }
    }

    /// VoiceOver 需要读到的卡片事实：位置按这一条栏此刻看得见的第几张，
    /// 状态取目录里的真实捕获阶段，动作与点击走同一条路径（方案 §13）。
    var accessibilityCardDescriptors: [CardAccessibilityDescriptor] {
        let railName = rail == .top ? "顶栏" : "侧栏"
        var position = 0
        return visibleGeometry().compactMap { entry in
            guard let identity = entry.identity else { return nil }
            position += 1
            let card = lastCards[entry.slot]
            let record = card?.record
            let visibleRect = entry.cellRect.intersection(bounds)
            let screenRect = window?.convertToScreen(convert(visibleRect, to: nil)) ?? visibleRect
            let slot = entry.slot
            let previewStatus: String
            switch record?.capture {
            case .live, .starting, .lowFrequency, .idle: previewStatus = "静态预览"
            default: previewStatus = CardAccessibilityBuilder.statusText(record?.capture)
            }
            let pinnedSuffix = card?.isPinned == true ? "，已固定在顶部" : ""
            return CardAccessibilityDescriptor(
                screenRect: screenRect,
                applicationName: record?.applicationName ?? "未知应用",
                title: record?.title ?? "",
                statusText: previewStatus + pinnedSuffix
                    + (card?.isCurrent == true ? "，当前窗口" : ""),
                roleDescription: "\(railName)卡片 \(position)",
                actionName: "切换到主工作区",
                activate: { [weak self] in self?.onAction?(.cardClicked(slot: slot, identity: identity)) }
            )
        }
    }

    // MARK: - 输入

    private struct PendingGesture {
        let start: CGPoint
        let slot: RailSlotID?
        let identity: WindowIdentity?
        let cellRect: CGRect?
    }

    private var gesture: PendingGesture?
    private var didDrag = false
    private static let dragThreshold: CGFloat = 10

    func cancelMouseGesture() {
        gesture = nil
        didDrag = false
        stopAutoScroll()
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        didDrag = false
        let hit = hitTestCard(at: point)
        gesture = PendingGesture(start: point,
                                 slot: hit?.slot,
                                 identity: hit?.identity,
                                 cellRect: hit.flatMap { slotGeometryBySlot[$0.slot]?.cellRect })
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = gesture, start.slot != nil else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard didDrag || hypot(point.x - start.start.x, point.y - start.start.y) > Self.dragThreshold else { return }
        didDrag = true
        updateAutoScroll(point: point)
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            cancelMouseGesture()
            updateHover(with: event)
        }
        guard let start = gesture else { return }
        let point = convert(event.locationInWindow, from: nil)
        if didDrag {
            let screen = window?.convertPoint(toScreen: event.locationInWindow) ?? point
            guard let from = start.slot else { return }
            onAction?(.cardDragged(from: from, screenPoint: screen))
            return
        }
        guard let slot = start.slot, let identity = start.identity else { return }
        // 起点必须仍在同一个格子里，否则这次按下落在已被重排的画面之上。
        guard slotGeometryBySlot[slot]?.cellRect == start.cellRect else { return }
        guard hitTestCard(at: point)?.slot == slot else { return }
        onAction?(.cardClicked(slot: slot, identity: identity))
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(with: event)
    }

    override func mouseEntered(with event: NSEvent) {
        updateHover(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        hoverScreenPoint = nil
        guard let previous = hoveredSlot else { return }
        hoveredSlot = nil
        toolTip = nil
        refreshChrome(for: [previous])
    }

    private func updateHover(with event: NSEvent) {
        hoverScreenPoint = window?.convertPoint(toScreen: event.locationInWindow)
        updateHover(convert(event.locationInWindow, from: nil))
    }

    private func updateHover(_ point: CGPoint) {
        let hit = hitTestCard(at: point)
        let next = hit?.slot
        let title = next.flatMap { lastCards[$0]?.record }.map { "\($0.applicationName) — \($0.title)" }
        if next == hoveredSlot {
            if next != nil, toolTip != title { toolTip = title }
            return
        }
        let previous = hoveredSlot
        hoveredSlot = next
        toolTip = title
        refreshChrome(for: [previous, next].compactMap { $0 })
    }

    private var trackingArea: NSTrackingArea?
    override func updateTrackingAreas() {
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways],
                                  owner: self,
                                  userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
        super.updateTrackingAreas()
    }

    /// Keep a trackpad gesture on its initial dominant axis, including momentum.
    /// A new gesture chooses again; ordinary wheel events remain independent.
    private enum ScrollAxis { case horizontal, vertical }
    private var scrollAxis: ScrollAxis?

    override func scrollWheel(with event: NSEvent) {
        let x = event.scrollingDeltaX
        let y = event.scrollingDeltaY
        if event.phase.contains(.began) || event.phase.contains(.mayBegin) {
            scrollAxis = nil
        }
        let hasGesturePhase = !event.phase.isEmpty || !event.momentumPhase.isEmpty
        defer {
            if !hasGesturePhase || event.phase.contains(.cancelled)
                || event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) {
                scrollAxis = nil
            }
        }
        guard x != 0 || y != 0 else { return }
        let delta: CGFloat
        switch rail {
        case .top:
            if scrollAxis == nil {
                scrollAxis = abs(x) > abs(y) ? .horizontal : .vertical
            }
            delta = scrollAxis == .horizontal ? x : y
        case .side:
            delta = y
        }
        guard delta != 0 else { return }
        // Precise trackpad deltas already use points and include system momentum.
        // Discrete wheels report lines; give each line a useful point distance.
        let points = delta * (event.hasPreciseScrollingDeltas ? 1 : 10)
        onAction?(.scrolled(rail: rail, to: scrollOffset - points))
    }

    // MARK: - 拖到边缘的有界自动滚动（方案 §6.2）

    /// 拖动中指针贴住视口边缘时按固定步长提出新的滚动偏移。
    /// 步长恒定、不加加速；夹取与到界后不再变化都由 reducer 保证，这里只负责提节奏。
    private static let autoScrollEdgeZone: CGFloat = 36
    private static let autoScrollStep: CGFloat = 14
    private static let autoScrollInterval: TimeInterval = 1.0 / 30

    private var autoScrollTimer: Timer?
    private var autoScrollDirection: CGFloat = 0

    private func updateAutoScroll(point: CGPoint) {
        let direction: CGFloat
        switch rail {
        case .top:
            guard point.y >= bounds.minY, point.y <= bounds.maxY else {
                stopAutoScroll()
                return
            }
            // 非翻转视图：右边缘 = x 大。offset 增大 = 内容左移，露出右边缘外的卡片。
            if point.x > bounds.maxX - Self.autoScrollEdgeZone { direction = 1 }
            else if point.x < bounds.minX + Self.autoScrollEdgeZone { direction = -1 }
            else { direction = 0 }
        case .side:
            guard point.x >= bounds.minX, point.x <= bounds.maxX else {
                stopAutoScroll()
                return
            }
            // 非翻转视图：底边缘 = y 小。offset 增大 = 内容上移，露出下边缘外的卡片。
            if point.y < bounds.minY + Self.autoScrollEdgeZone { direction = 1 }
            else if point.y > bounds.maxY - Self.autoScrollEdgeZone { direction = -1 }
            else { direction = 0 }
        }
        autoScrollDirection = direction
        guard direction != 0 else {
            stopAutoScroll()
            return
        }
        guard autoScrollTimer == nil else { return }
        let timer = Timer(timeInterval: Self.autoScrollInterval, repeats: true) { [weak self] _ in
            self?.tickAutoScroll()
        }
        RunLoop.main.add(timer, forMode: .common)
        autoScrollTimer = timer
    }

    private func tickAutoScroll() {
        guard autoScrollDirection != 0 else { return }
        onAction?(.scrolled(rail: rail, to: scrollOffset + autoScrollDirection * Self.autoScrollStep))
    }

    private func stopAutoScroll() {
        autoScrollTimer?.invalidate()
        autoScrollTimer = nil
        autoScrollDirection = 0
    }

    /// 30Hz 的定时器不能比视图活得久：视图退场时先停掉，别留一个空转的 runloop 源。
    deinit {
        autoScrollTimer?.invalidate()
    }

    // MARK: - 右键菜单（方案 §6.2）

    /// 右键菜单只承载"固定在顶部"这一个轨道偏好：点击卡片仍然是左键的事。
    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenu(forLocalPoint: convert(event.locationInWindow, from: nil))
    }

    /// 菜单构造与 `menu(for:)` 分开：探针/宿主测试直接按本地坐标取菜单，不必伪造 NSEvent。
    func contextMenu(forLocalPoint point: CGPoint) -> NSMenu? {
        guard let hit = hitTestCard(at: point) else { return nil }
        let pinned = lastCards[hit.slot]?.isPinned == true
        let item = NSMenuItem(title: pinned ? "取消固定在顶部" : "固定在顶部",
                              action: #selector(togglePinFromMenu(_:)),
                              keyEquivalent: "")
        item.target = self
        item.representedObject = PinMenuTarget(slot: hit.slot, identity: hit.identity)
        let menu = NSMenu()
        menu.addItem(item)
        return menu
    }

    private final class PinMenuTarget: NSObject {
        let slot: RailSlotID
        let identity: WindowIdentity

        init(slot: RailSlotID, identity: WindowIdentity) {
            self.slot = slot
            self.identity = identity
        }
    }

    @objc private func togglePinFromMenu(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? PinMenuTarget else { return }
        onAction?(.cardPinToggled(slot: target.slot, identity: target.identity))
    }

    override func layout() {
        super.layout()
        syncLayerGeometry()
    }
}

/// 空位的轻量外观：只留一圈淡边与"空位"字样，不残留已关闭窗口的标题（方案 §6.2）。
final class EmptySlotChrome {
    let container = CALayer()
    private let border = CALayer()
    private let label = CATextLayer()

    init() {
        ImmediateLayerUpdates.configure(container, border, label)
        container.name = "empty-slot"
        container.masksToBounds = true
        container.contentsScale = 2
        border.borderWidth = 1
        border.borderColor = NSColor.white.withAlphaComponent(0.07).cgColor
        container.addSublayer(border)
        label.alignmentMode = .center
        label.truncationMode = .end
        label.isWrapped = false
        label.fontSize = 10
        label.font = CTFontCreateWithName(".AppleSystemUIFont" as CFString, 10, nil)
        label.foregroundColor = NSColor.white.withAlphaComponent(0.34).cgColor
        label.contentsScale = 2
        label.string = "空位"
        container.addSublayer(label)
    }

    func layout(in rect: CGRect, style: OverviewStyle, scale: CGFloat) {
        container.frame = rect
        border.frame = CGRect(origin: .zero, size: rect.size)
        container.cornerRadius = style.cornerRadius
        border.cornerRadius = style.cornerRadius
        container.contentsScale = scale
        border.contentsScale = scale
        label.contentsScale = scale
        label.frame = CGRect(x: 0, y: rect.height / 2 - 6, width: rect.width, height: 12)
    }
}
