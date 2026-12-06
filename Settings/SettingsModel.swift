import Foundation
import AppKit
import Combine
import Carbon.HIToolbox
import VistileCore

/// 窗口层级策略。默认使用公开能力最保守的组合，P0 实测后才允许切换。
enum OrderingStrategy: String, CaseIterable, Codable {
    /// 背景总览保持普通 level，激活目标应用并执行 AX Raise。
    case normalLevelActivateAndRaise
    /// 显式把总览排到目标窗口编号之下。
    case orderedBelowTarget
    /// 用围绕目标矩形的多个背景承载窗口避开目标区域。
    ///
    /// 未实现：代码里没有任何分块窗口、裁剪或命中测试，旧的"由 FocusCoordinator 承载"注释不成立。
    /// 保留枚举值只为识别遗留持久化值，不对用户开放（方案 §12.1）。
    case splitBackgroundTiles

    /// 只有真实实现并通过同一兼容矩阵验证的策略才对用户开放。
    static var userSelectableCases: [OrderingStrategy] { allCases.filter { !$0.isUnimplemented } }

    var isUnimplemented: Bool { self == .splitBackgroundTiles }

    var displayName: String {
        switch self {
        case .normalLevelActivateAndRaise: return "普通层级 + 激活 + AX Raise"
        case .orderedBelowTarget: return "排序到目标窗口之下"
        case .splitBackgroundTiles: return "背景分块避让"
        }
    }
}

enum OverviewSortMode: String, CaseIterable, Codable {
    case remembered
    case appGrouped
    case discoveryOrder

    var displayName: String {
        switch self {
        case .remembered: return "按记忆顺序"
        case .appGrouped: return "按应用分组"
        case .discoveryOrder: return "按发现顺序"
        }
    }
}

struct HotKeyBinding: Codable, Equatable {
    var keyCode: UInt32
    var carbonModifiers: UInt32

    /// 默认 Control+Option+Space。
    static let `default` = HotKeyBinding(keyCode: UInt32(kVK_Space),
                                        carbonModifiers: UInt32(controlKey | optionKey))

    /// 名称必须由 keyCode 推出，不能写死"空格"，否则用户改完键看到的还是旧标签。
    var displayString: String {
        var parts: [String] = []
        if carbonModifiers & UInt32(controlKey) != 0 { parts.append("⌃") }
        if carbonModifiers & UInt32(optionKey) != 0 { parts.append("⌥") }
        if carbonModifiers & UInt32(cmdKey) != 0 { parts.append("⌘") }
        if carbonModifiers & UInt32(shiftKey) != 0 { parts.append("⇧") }
        parts.append(keyName)
        return parts.joined()
    }

    var keyName: String {
        if let named = Self.keyNames[Int(truncatingIfNeeded: keyCode)] { return named }
        return "键码 \(keyCode)"
    }

    /// 只覆盖会用到与常见的键；未知键如实显示键码，不猜字符。
    private static let keyNames: [Int: String] = [
        kVK_Space: "空格", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Escape: "⎋",
        kVK_Delete: "⌫", kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4",
        kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9",
        kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
        kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D",
        kVK_ANSI_E: "E", kVK_ANSI_F: "F", kVK_ANSI_G: "G", kVK_ANSI_H: "H",
        kVK_ANSI_I: "I", kVK_ANSI_J: "J", kVK_ANSI_K: "K", kVK_ANSI_L: "L",
        kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O", kVK_ANSI_P: "P",
        kVK_ANSI_Q: "Q", kVK_ANSI_R: "R", kVK_ANSI_S: "S", kVK_ANSI_T: "T",
        kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X",
        kVK_ANSI_Y: "Y", kVK_ANSI_Z: "Z",
        kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3",
        kVK_ANSI_4: "4", kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7",
        kVK_ANSI_8: "8", kVK_ANSI_9: "9",
    ]

    /// 录制到的 NSEvent 转成绑定；修饰键必须原样保留，否则注册的是另一个组合键。
    static func binding(from event: NSEvent) -> HotKeyBinding {
        HotKeyBinding(keyCode: UInt32(truncatingIfNeeded: event.keyCode),
                      carbonModifiers: HotKeyBinding.carbonModifiers(of: event.modifierFlags))
    }

    var hasModifier: Bool {
        carbonModifiers & UInt32(controlKey | optionKey | cmdKey | shiftKey) != 0
    }

    /// 持久化值进入 Carbon 前必须过这里：越界键码会让 `UInt32(...)` 直接崩溃，
    /// 没有修饰键的组合则会把普通按键注册成全局热键。nil 表示应回退到默认值。
    static func sanitizing(keyCode: Int, carbonModifiers: Int) -> HotKeyBinding? {
        let known = controlKey | optionKey | cmdKey | shiftKey
        guard keyCode >= 0, keyCode <= Int(UInt16.max),
              carbonModifiers >= 0, carbonModifiers & ~known == 0 else { return nil }
        let binding = HotKeyBinding(keyCode: UInt32(keyCode), carbonModifiers: UInt32(carbonModifiers))
        return binding.hasModifier ? binding : nil
    }

    /// NSEvent 修饰位映射到 Carbon 位；必须用 mask 比较，equal 判断会漏掉其它位。
    static func carbonModifiers(of flags: NSEvent.ModifierFlags) -> UInt32 {
        var carbon: UInt32 = 0
        if flags.contains(.control) { carbon |= UInt32(controlKey) }
        if flags.contains(.option) { carbon |= UInt32(optionKey) }
        if flags.contains(.command) { carbon |= UInt32(cmdKey) }
        if flags.contains(.shift) { carbon |= UInt32(shiftKey) }
        return carbon
    }
}

/// 设置项集中在此，UI 只显示有意义的选项，不暴露 buffer 参数。
final class SettingsModel: ObservableObject {
    fileprivate enum Key: String {
        case launchAtLogin, hotKeyCode, hotKeyModifiers, opensCurrentWindowWorkbench, density, showsTitles, sortMode, mainAreaDocking
        case dockingChosen
        case foregroundWidth, foregroundHeight, backgroundClickSwitches, preserveUserGeometry
        case tier, priorityKeys, excludedBundles, orderingStrategy, didCompleteGuidedSetup
        case slotOrder, compactMode, systemLogging
        case workbenchSide, workbenchTopHeight, workbenchSideWidth, workbenchDisplay
        case workbenchRailSizesByDisplay
        case workbenchOverflow, workbenchSchema, workbenchRailOrder, workbenchPins
        case autoCheckUpdates, skippedUpdateVersion, lastUpdateCheckAt
    }

    private let defaults: UserDefaults

    @Published var launchAtLogin: Bool { didSet { defaults.set(launchAtLogin, for: .launchAtLogin) } }
    @Published var hotKey: HotKeyBinding {
        didSet {
            defaults.set(Int(truncatingIfNeeded: hotKey.keyCode), for: .hotKeyCode)
            defaults.set(Int(truncatingIfNeeded: hotKey.carbonModifiers), for: .hotKeyModifiers)
        }
    }
    @Published var opensCurrentWindowWorkbench: Bool { didSet { defaults.set(opensCurrentWindowWorkbench, for: .opensCurrentWindowWorkbench) } }
    @Published var density: LayoutDensity { didSet { defaults.set(density.rawValue, for: .density) } }
    @Published var showsTitles: Bool { didSet { defaults.set(showsTitles, for: .showsTitles) } }
    @Published var sortMode: OverviewSortMode { didSet { defaults.set(sortMode.rawValue, for: .sortMode) } }
    /// 主区停靠模式：尊重原尺寸（默认）或充满主区（v0.1.41 前的旧语义）。
    @Published var mainAreaDocking: MainAreaDocking {
        didSet {
            defaults.set(mainAreaDocking.rawValue, for: .mainAreaDocking)
            defaults.set(true, for: .dockingChosen)
        }
    }
    @Published var foregroundWidthRatio: Double { didSet { defaults.set(foregroundWidthRatio, for: .foregroundWidth) } }
    @Published var foregroundHeightRatio: Double { didSet { defaults.set(foregroundHeightRatio, for: .foregroundHeight) } }
    @Published var backgroundClickSwitches: Bool { didSet { defaults.set(backgroundClickSwitches, for: .backgroundClickSwitches) } }
    @Published var preserveUserGeometry: Bool { didSet { defaults.set(preserveUserGeometry, for: .preserveUserGeometry) } }
    @Published var tier: CaptureTier { didSet { defaults.set(tier.rawValue, for: .tier) } }
    @Published var priorityWindowKeys: [String] { didSet { defaults.set(priorityWindowKeys, for: .priorityKeys) } }
    @Published var excludedBundleIDs: [String] { didSet { defaults.set(excludedBundleIDs, for: .excludedBundles) } }
    @Published var orderingStrategy: OrderingStrategy { didSet { defaults.set(orderingStrategy.rawValue, for: .orderingStrategy) } }
    @Published var didCompleteGuidedSetup: Bool { didSet { defaults.set(didCompleteGuidedSetup, for: .didCompleteGuidedSetup) } }
    @Published var verboseLogging: Bool { didSet { defaults.set(verboseLogging, for: .systemLogging) } }
    /// GitHub Releases 更新通道（方案 §21）：自动检查开关、跳过的版本、上次检查时间。
    @Published var autoCheckUpdates: Bool { didSet { defaults.set(autoCheckUpdates, for: .autoCheckUpdates) } }
    /// 用户明确跳过过的版本（"跳过此版本"）：同一版本不再自动提示，手动检查仍会展示。
    var skippedUpdateVersion: String? {
        get { defaults.string(for: .skippedUpdateVersion) }
        set { defaults.set(newValue, for: .skippedUpdateVersion) }
    }
    /// 上次检查时间：自动检查按 24h 节流，避免每次启动都打 GitHub API（未认证限额 60 次/小时）。
    var lastUpdateCheckAt: Date? {
        get { defaults.doubleValue(for: .lastUpdateCheckAt).map { Date(timeIntervalSince1970: $0) } }
        set { defaults.set(newValue.map(\.timeIntervalSince1970), for: .lastUpdateCheckAt) }
    }
    /// 侧栏方向与分隔线偏好：清洗规则在核心 `WorkbenchPreferences`，宿主只负责键值往返（方案 §16）。
    @Published var workbenchSide: RailSide { didSet { defaults.set(workbenchSide.rawValue, for: .workbenchSide) } }
    /// nil 表示用布局默认；拖动结束才写盘（方案 §11.2）。
    @Published var workbenchTopHeight: CGFloat? {
        didSet { defaults.set(workbenchTopHeight.map { Double($0) }, for: .workbenchTopHeight) }
    }
    @Published var workbenchSideWidth: CGFloat? {
        didSet { defaults.set(workbenchSideWidth.map { Double($0) }, for: .workbenchSideWidth) }
    }
    /// 工作台优先显示器；nil = 跟随点击的窗口所在屏幕（方案 §13）。
    @Published var preferredWorkbenchDisplayID: UInt32? {
        didSet { defaults.set(preferredWorkbenchDisplayID.map { Int($0) }, for: .workbenchDisplay) }
    }
    @Published var workbenchOverflow: OverflowBehavior {
        didSet { defaults.set(workbenchOverflow.rawValue, for: .workbenchOverflow) }
    }
    /// 轨道顺序偏好与「固定在顶部」：键是应用级 preferenceKey，不含窗口标题（方案 §16）。
    /// 只在用户明确整理或右键固定时写盘，不随卡片落位自动漂移。
    @Published var workbenchRailOrder: [String: Int] {
        didSet { defaults.set(workbenchRailOrder.mapValues { NSNumber(value: $0) }, for: .workbenchRailOrder) }
    }
    @Published var workbenchPins: [String] {
        didSet { defaults.set(workbenchPins, for: .workbenchPins) }
    }
    /// 旧版本持久化值的一次性迁移说明；空数组表示这次启动没有可迁移的旧值。
    private(set) var workbenchMigrationNotes: [String] = []
    /// 这一次启动把盘上的「尊重原尺寸」迁成了「充满主区」：诊断里要能说清为什么变了。
    private(set) var dockingMigratedFromRespectful = false
    /// 本次启动从持久化值里迁移掉的未实现策略；nil 表示没有发生过迁移。
    private(set) var migratedOrderingStrategy: OrderingStrategy?
    /// 持久化里现在到底存着哪个策略：P0 探针用它确认迁移已写回，不会每次启动重演（方案 §12.1）。
    var persistedOrderingStrategy: OrderingStrategy? {
        OrderingStrategy(rawValue: defaults.string(for: .orderingStrategy) ?? "")
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            Key.launchAtLogin.rawValue: false,
            Key.opensCurrentWindowWorkbench.rawValue: false,
            Key.hotKeyCode.rawValue: Int(truncatingIfNeeded: HotKeyBinding.default.keyCode),
            Key.hotKeyModifiers.rawValue: Int(truncatingIfNeeded: HotKeyBinding.default.carbonModifiers),
            Key.density.rawValue: LayoutDensity.standard.rawValue,
            Key.showsTitles.rawValue: true,
            Key.sortMode.rawValue: OverviewSortMode.remembered.rawValue,
            Key.mainAreaDocking.rawValue: MainAreaDocking.fill.rawValue,
            Key.foregroundWidth.rawValue: 0.86,
            Key.foregroundHeight.rawValue: 0.88,
            Key.backgroundClickSwitches.rawValue: false,
            Key.preserveUserGeometry.rawValue: false,
            Key.tier.rawValue: CaptureTier.balanced.rawValue,
            Key.orderingStrategy.rawValue: OrderingStrategy.normalLevelActivateAndRaise.rawValue,
            Key.didCompleteGuidedSetup.rawValue: false,
            Key.systemLogging.rawValue: false,
            // 更新通道默认开启：一次/24h 的静默检查，只有发现新版本才提示（方案 §21）。
            Key.autoCheckUpdates.rawValue: true
        ])

        launchAtLogin = defaults.bool(for: .launchAtLogin)
        opensCurrentWindowWorkbench = defaults.bool(for: .opensCurrentWindowWorkbench)
        // 盘上坏值（旧版本或手改 plist）不能让普通按键变成全局热键，也不能把键码转换撑崩。
        let storedHotKey = HotKeyBinding.sanitizing(keyCode: defaults.integer(for: .hotKeyCode),
                                                    carbonModifiers: defaults.integer(for: .hotKeyModifiers))
        hotKey = storedHotKey ?? .default
        if storedHotKey == nil {
            defaults.set(Int(truncatingIfNeeded: HotKeyBinding.default.keyCode), for: .hotKeyCode)
            defaults.set(Int(truncatingIfNeeded: HotKeyBinding.default.carbonModifiers), for: .hotKeyModifiers)
        }
        density = LayoutDensity(rawValue: defaults.string(for: .density) ?? "") ?? .standard
        showsTitles = defaults.bool(for: .showsTitles)
        sortMode = OverviewSortMode(rawValue: defaults.string(for: .sortMode) ?? "") ?? .remembered
        // 停靠模式：v0.1.52 起默认改为「充满主区」。旧版本会把默认值 .respectful 写进盘里
        // （设置页一打开就落盘），因此"没选过"和"选过 respectful"在盘上分不开。
        // 迁移规则：盘上是 respectful 且从未显式改过（没有 dockingChosen 标记）→ 迁到 fill，
        // 并写回标记，之后用户自己再选 respectful 就不会被再次改掉。
        let storedDocking = defaults.string(for: .mainAreaDocking)
        let dockingChosen = defaults.bool(for: .dockingChosen)
        if storedDocking == MainAreaDocking.respectful.rawValue, !dockingChosen {
            mainAreaDocking = .fill
            defaults.set(MainAreaDocking.fill.rawValue, for: .mainAreaDocking)
            dockingMigratedFromRespectful = true
        } else {
            mainAreaDocking = MainAreaDocking(rawValue: storedDocking ?? "") ?? .fill
        }
        foregroundWidthRatio = defaults.double(for: .foregroundWidth)
        foregroundHeightRatio = defaults.double(for: .foregroundHeight)
        backgroundClickSwitches = defaults.bool(for: .backgroundClickSwitches)
        preserveUserGeometry = defaults.bool(for: .preserveUserGeometry)
        tier = CaptureTier(rawValue: defaults.string(for: .tier) ?? "") ?? .balanced
        // 方案 §16：旧值可能是「应用标识|标题」；启动时清洗成应用级键、写回盘上，说明记进迁移备注。
        var titleKeyNotes: [String] = []
        let storedPriorityKeys = defaults.stringArray(for: .priorityKeys) ?? []
        let cleanedPriorityKeys = LegacyTitleDerivedKeys.cleanKeys(storedPriorityKeys)
        priorityWindowKeys = cleanedPriorityKeys
        if cleanedPriorityKeys != storedPriorityKeys {
            defaults.set(cleanedPriorityKeys, for: .priorityKeys)
            let count = LegacyTitleDerivedKeys.titleDerivedCount(inKeys: storedPriorityKeys)
            titleKeyNotes.append(count > 0
                ? "优先刷新清单里有 \(count) 条标题派生键，已清洗为应用级标识（方案 §16）"
                : "优先刷新清单已归一为小写应用标识")
        }
        excludedBundleIDs = defaults.stringArray(for: .excludedBundles) ?? []
        let storedStrategy = OrderingStrategy(rawValue: defaults.string(for: .orderingStrategy) ?? "")
            ?? .normalLevelActivateAndRaise
        // 未实现的策略不能继续「看起来开着」：迁移到普通层级，并留下一次诊断事实（方案 §12.1）。
        let needsMigration = storedStrategy.isUnimplemented
        let resolvedStrategy = needsMigration ? OrderingStrategy.normalLevelActivateAndRaise : storedStrategy
        migratedOrderingStrategy = needsMigration ? storedStrategy : nil
        orderingStrategy = resolvedStrategy
        // init 里 didSet 不触发，迁移结果必须显式写回：否则每次启动都重演一遍迁移。
        if needsMigration { defaults.set(resolvedStrategy.rawValue, for: .orderingStrategy) }
        didCompleteGuidedSetup = defaults.bool(for: .didCompleteGuidedSetup)
        verboseLogging = defaults.bool(for: .systemLogging)
        autoCheckUpdates = defaults.bool(for: .autoCheckUpdates)

        // 0.1.3–0.1.5 遗留值：只识别，不让它们改变入口或再次缩放主区（方案 §16）。
        // 旧键不在 register 域里，且必须读"真的写过的"持久化域，否则默认值会被当成用户设置；
        // standard 的持久化域是应用 id，注入的测试套件没有持久化域，一律视为"没设置过旧值"。
        let persisted: [String: Any]
        if defaults === UserDefaults.standard, let bundleID = Bundle.main.bundleIdentifier {
            persisted = defaults.persistentDomain(forName: bundleID) ?? [:]
        } else {
            persisted = [:]
        }
        let legacy = LegacyWorkbenchValues(
            defaultPresentationMode: persisted["defaultPresentationMode"] as? String,
            lastPresentationMode: persisted["lastPresentationMode"] as? String,
            foregroundWidthRatio: persisted[Key.foregroundWidth.rawValue] as? Double,
            foregroundHeightRatio: persisted[Key.foregroundHeight.rawValue] as? Double,
            backgroundClickSwitches: persisted[Key.backgroundClickSwitches.rawValue] as? Bool)
        let migrated = WorkbenchPreferences.migrating(from: legacy)
        // 格子顺序偏好同样清洗并写回：旧盘值里的「bundle|标题」键只留应用标识，同一个应用合并取最靠前的序号。
        let storedSlotOrder = (defaults.dictionaryValue(for: .slotOrder) as? [String: Int]) ?? [:]
        let cleanedSlotOrder = LegacyTitleDerivedKeys.cleanOrder(storedSlotOrder)
        if cleanedSlotOrder != storedSlotOrder {
            defaults.set(cleanedSlotOrder.mapValues { NSNumber(value: $0) }, for: .slotOrder)
            let count = LegacyTitleDerivedKeys.titleDerivedCount(inOrder: storedSlotOrder)
            titleKeyNotes.append(count > 0
                ? "格子顺序偏好里有 \(count) 条标题派生键，已清洗为应用级标识（方案 §16）"
                : "格子顺序偏好里的键已归一为小写应用标识")
        }
        workbenchMigrationNotes = migrated.notes + titleKeyNotes
        // 迁移结果不是"新的默认设置"：用户已存的键仍以持久化值为准，只对坏值做清洗。
        let stored = WorkbenchPreferences(
            side: RailSide(rawValue: defaults.string(for: .workbenchSide) ?? "") ?? migrated.preferences.side,
            topHeightPreference: defaults.doubleValue(for: .workbenchTopHeight).map { CGFloat($0) }
                ?? migrated.preferences.topHeightPreference,
            sideWidthPreference: defaults.doubleValue(for: .workbenchSideWidth).map { CGFloat($0) }
                ?? migrated.preferences.sideWidthPreference,
            preferredDisplayID: defaults.integerValue(for: .workbenchDisplay).flatMap { UInt32(exactly: $0) }
                ?? migrated.preferences.preferredDisplayID,
            overflowBehavior: OverflowBehavior(rawValue: defaults.string(for: .workbenchOverflow) ?? "")
                ?? migrated.preferences.overflowBehavior,
            railOrderPreference: (defaults.dictionaryValue(for: .workbenchRailOrder) as? [String: Int]) ?? [:],
            pinnedKeys: Set(defaults.stringArray(for: .workbenchPins) ?? [])).sanitized()
        workbenchSide = stored.side
        workbenchTopHeight = stored.topHeightPreference
        workbenchSideWidth = stored.sideWidthPreference
        preferredWorkbenchDisplayID = stored.preferredDisplayID
        workbenchOverflow = stored.overflowBehavior
        workbenchRailOrder = stored.railOrderPreference
        workbenchPins = stored.pinnedKeys.sorted()
        // 清洗结果与 schema 版本显式写回：坏值（NaN/负值）不能每次启动重演，版本号供后续迁移判断。
        defaults.set(stored.topHeightPreference.map { Double($0) }, for: .workbenchTopHeight)
        defaults.set(stored.sideWidthPreference.map { Double($0) }, for: .workbenchSideWidth)
        defaults.set(stored.railOrderPreference.mapValues { NSNumber(value: $0) }, for: .workbenchRailOrder)
        defaults.set(stored.pinnedKeys.sorted(), for: .workbenchPins)
        defaults.set(WorkbenchPreferences.currentSchemaVersion, for: .workbenchSchema)
    }

    func workbenchRailSizes(for displayKey: String) -> (topHeight: CGFloat?, sideWidth: CGFloat?) {
        guard let displays = defaults.dictionaryValue(for: .workbenchRailSizesByDisplay),
              let values = displays[displayKey] as? [String: Any] else {
            return (workbenchTopHeight, workbenchSideWidth)
        }
        // 两个字段分开读取：盘上某一项是字符串/布尔等坏值时，不能让另一项的有效偏好跟着作废。
        let preferences = WorkbenchPreferences(
            topHeightPreference: Self.number(values["topHeight"]).map { CGFloat($0) },
            sideWidthPreference: Self.number(values["sideWidth"]).map { CGFloat($0) }).sanitized()
        return (preferences.topHeightPreference, preferences.sideWidthPreference)
    }

    private static func number(_ value: Any?) -> Double? {
        (value as? NSNumber)?.doubleValue
    }

    func saveWorkbenchRailSizes(for displayKey: String, topHeight: CGFloat?, sideWidth: CGFloat?) {
        let preferences = WorkbenchPreferences(topHeightPreference: topHeight,
                                               sideWidthPreference: sideWidth).sanitized()
        var displays = defaults.dictionaryValue(for: .workbenchRailSizesByDisplay) ?? [:]
        var values: [String: Double] = [:]
        values["topHeight"] = preferences.topHeightPreference.map(Double.init)
        values["sideWidth"] = preferences.sideWidthPreference.map(Double.init)
        displays[displayKey] = values
        defaults.set(displays, for: .workbenchRailSizesByDisplay)
    }

    var reduceMotion: Bool {
        (NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    var style: OverviewStyle {
        OverviewStyle.style(density)
    }

    func sessionPolicy() -> SessionPolicy {
        SessionPolicy(backgroundClickSwitches: backgroundClickSwitches,
                      preserveUserGeometry: preserveUserGeometry,
                      foregroundWidthRatio: foregroundWidthRatio,
                      foregroundHeightRatio: foregroundHeightRatio,
                      mainAreaDocking: mainAreaDocking,
                      density: density,
                      tier: tier,
                      reduceMotion: reduceMotion)
    }

    func isExcluded(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return excludedBundleIDs.contains(bundleID)
    }

    func isPriority(_ memoryKey: String) -> Bool {
        priorityWindowKeys.contains(memoryKey)
    }

    func togglePriority(_ memoryKey: String) {
        if let index = priorityWindowKeys.firstIndex(of: memoryKey) {
            priorityWindowKeys.remove(at: index)
        } else {
            priorityWindowKeys.append(memoryKey)
        }
    }

    /// 跨会话记住卡片顺序。键只准是应用级标识（方案 §16）：读时也过一遍清洗，盘上残留的旧键不进入会话。
    var slotOrderPreference: [String: Int] {
        get { LegacyTitleDerivedKeys.cleanOrder((defaults.dictionaryValue(for: .slotOrder) as? [String: Int]) ?? [:]) }
        set { defaults.set(newValue.mapValues { NSNumber(value: $0) }, for: .slotOrder) }
    }

    func apply(_ registry: SlotRegistry) {
        slotOrderPreference = registry.orderPreference
    }
}

fileprivate extension UserDefaults {
    func bool(for key: SettingsModel.Key) -> Bool { object(forKey: key.rawValue) as? Bool ?? false }
    func integer(for key: SettingsModel.Key) -> Int { object(forKey: key.rawValue) as? Int ?? 0 }
    /// nil 与 0 必须区分：显示器编号和栏尺寸偏好里 0 不是合法值。
    func integerValue(for key: SettingsModel.Key) -> Int? { object(forKey: key.rawValue) as? Int }
    func doubleValue(for key: SettingsModel.Key) -> Double? { object(forKey: key.rawValue) as? Double }
    func double(for key: SettingsModel.Key) -> Double { object(forKey: key.rawValue) as? Double ?? 0 }
    func string(for key: SettingsModel.Key) -> String? { object(forKey: key.rawValue) as? String }
    func stringArray(for key: SettingsModel.Key) -> [String]? { stringArray(forKey: key.rawValue) }
    func dictionaryValue(for key: SettingsModel.Key) -> [String: Any]? {
        dictionary(forKey: key.rawValue)
    }

    func set(_ value: Any?, for key: SettingsModel.Key) {
        if let value { set(value, forKey: key.rawValue) } else { removeObject(forKey: key.rawValue) }
    }
}
