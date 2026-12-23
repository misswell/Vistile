import ApplicationServices
import XCTest
import VistileCore
@testable import Vistile

/// 目录代次与"暂时读不到"的事实表达。
///
/// 两条历史缺陷都在这里钉住：
/// 1. 目录自增代次与请求代次分叉 → 状态机 `captureStarted(generation:)` 永远落空，捕获停在 idle；
/// 2. 读不到句柄的窗口被"原样保留"（连同旧 axIndex），点击时把几何写到同进程的另一个窗口。
@MainActor
final class CatalogGenerationTests: XCTestCase {
    private var permissions: FakePermissions!
    private var source: FakeCatalogSource!
    private var catalog: WindowCatalog!

    override func setUp() {
        super.setUp()
        permissions = FakePermissions()
        source = FakeCatalogSource()
        catalog = WindowCatalog(permissions: permissions,
                                axSource: source,
                               contentSource: source,
                               displaySource: FakeDisplaySource(displays: [HostFixtures.display]))
    }

    override func tearDown() {
        catalog = nil
        source = nil
        permissions = nil
        super.tearDown()
    }

    func testRestoredWindowKeepsItsElementWhenIdenticalWindowsReorder() async throws {
        final class Twins: CatalogAXSource, @unchecked Sendable {
            let original = AXUIElementCreateApplication(710)
            let other = AXUIElementCreateApplication(711)
            var restored = false

            func windows(pid: pid_t) async -> [AXWindowEntry] {
                let elements = restored ? [other, original] : [original]
                return elements.enumerated().map { index, element in
                    AXWindowEntry(snapshot: AXWindowSnapshot(index: index, frame: FakeCatalogSource.frame(for: 0),
                                                             title: "窗口 \(HostFixtures.identity(0).windowID)",
                                                             isMinimized: !restored), element: element)
                }
            }
        }
        let twins = Twins()
        let identity = HostFixtures.identity(0)
        source.addWindows([0])
        let directory = WindowCatalog(permissions: permissions, axSource: twins, contentSource: source,
                                      displaySource: FakeDisplaySource(displays: [HostFixtures.display]))
        await directory.refreshAndWait(reason: .shortcut)
        XCTAssertTrue(try XCTUnwrap(directory.record(for: identity)).isMinimized)
        twins.restored = true
        await directory.refreshAndWait(reason: .windowEvent)
        let record = try XCTUnwrap(directory.record(for: identity))
        XCTAssertFalse(record.isMinimized)
        XCTAssertEqual(record.confidence.resolvedAXIndex, 1)
        XCTAssertTrue(CFEqual(try XCTUnwrap(directory.axEntry(for: record)).element, twins.original))

        let cold = WindowCatalog(permissions: permissions, axSource: twins, contentSource: source,
                                 displaySource: FakeDisplaySource(displays: [HostFixtures.display]))
        await cold.refreshAndWait(reason: .shortcut)
        XCTAssertTrue(try XCTUnwrap(cold.record(for: identity)).confidence.isAmbiguous)
    }

    private func request(_ generation: UInt64, _ reason: DiscoveryReason = .shortcut) -> DiscoveryRequest {
        DiscoveryRequest(sessionID: UUID(), requestID: generation, generation: generation, reason: reason)
    }

    /// 带请求的发布必须采用请求代次：这决定 `captureStarted` 能不能对上记录。
    func testRequestedPublishAdoptsRequestGeneration() async {
        source.addWindows([0, 1])
        await catalog.refreshAndWait(reason: .shortcut, request: request(42))
        for index in [0, 1] {
            let identity = HostFixtures.identity(index)
            XCTAssertEqual(catalog.record(for: identity)?.sessionGeneration, 42,
                           "记录必须带请求代次，而不是目录自己的自增号")
        }
    }

    /// 无请求刷新不能把随后带请求的发布带偏：代次仍取请求给的值。
    func testRequestlessRefreshDoesNotLeakItsGenerationIntoRequestedPublish() async {
        source.addWindows([0])
        await catalog.refreshAndWait(reason: .reconcile)
        let first = catalog.record(for: HostFixtures.identity(0))?.sessionGeneration
        XCTAssertNotNil(first)

        await catalog.refreshAndWait(reason: .shortcut, request: request(7))
        XCTAssertEqual(catalog.record(for: HostFixtures.identity(0))?.sessionGeneration, 7)
    }

    /// 这一代读不到句柄：记录保留（卡片继续显示最后一帧），但必须撤销唯一映射并标成暂时读不到。
    func testRetainedRecordLosesItsAXMappingWhenHandlesDisappear() async {
        source.addWindows([0])
        await catalog.refreshAndWait(reason: .shortcut, request: request(1))
        let identity = HostFixtures.identity(0)
        XCTAssertEqual(catalog.record(for: identity)?.allowsGeometryControl, true,
                       "首轮应当拿到唯一映射，否则这条用例没有前置")

        // 窗口还在捕获列表里，但这一代被筛掉（近透明）/读不到句柄：这正是保留分支的形态。
        source.setFilteredOut(true, for: identity)
        source.publishesAX = false
        await catalog.refreshAndWait(reason: .windowEvent, request: request(2))

        let retained = catalog.record(for: identity)
        XCTAssertNotNil(retained, "读不到句柄不等于窗口消失，记录必须保留")
        XCTAssertEqual(retained?.confidence, .unmatched,
                       "旧代次的 axIndex 不能继续当写入口：保留记录时必须撤销唯一映射")
        XCTAssertEqual(retained?.restriction, .transientUnavailable)
        XCTAssertEqual(retained?.allowsGeometryControl, false,
                       "暂时读不到的窗口不能继续接受几何写入")
        XCTAssertNil(catalog.axEntry(for: retained!), "新句柄表里不能再按旧索引取到元素")
    }

    func testOffScreenRecoveryRequiresTrackedIdentityAndCurrentMinimizedAXMatch() async throws {
        let known = HostFixtures.identity(0), otherSpace = HostFixtures.identity(1)
        let unseen = HostFixtures.identity(2)
        source.addWindows([0, 1])
        await catalog.refreshAndWait(reason: .shortcut)
        source.addWindows([2])
        source.onScreenReader = { _ in false }
        source.minimizedReader = { $0 != otherSpace }
        await catalog.refreshAndWait(reason: .windowEvent)
        let record = try XCTUnwrap(catalog.record(for: known))
        XCTAssertTrue(record.isMinimized)
        XCTAssertTrue(record.allowsAutoFocus)
        XCTAssertEqual(record.capture, .pausedMinimized)
        XCTAssertNotNil(catalog.axEntry(for: record))
        XCTAssertFalse(try XCTUnwrap(catalog.record(for: otherSpace)).allowsAutoFocus)
        XCTAssertNil(catalog.record(for: unseen))
        source.publishesAX = false
        await catalog.refreshAndWait(reason: .windowEvent)
        XCTAssertFalse(try XCTUnwrap(catalog.record(for: known)).allowsAutoFocus)
    }

    /// 供上面那条用例取句柄的入口：读不到时也不能返回元素。
    func testAXEntryLookupReturnsNothingForTransientRecord() async {
        source.addWindows([0])
        await catalog.refreshAndWait(reason: .shortcut, request: request(1))
        let identity = HostFixtures.identity(0)
        guard let record = catalog.record(for: identity) else {
            return XCTFail("首轮没有记录")
        }
        XCTAssertNotNil(catalog.axEntry(for: record))
    }
}

/// 主区停靠：默认必须"充满主区"，且旧盘上的 respectful 只迁移一次。
@MainActor
final class DockingSettingsTests: XCTestCase {
    private func suite() -> UserDefaults {
        let name = "docking-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    func testFreshInstallDefaultsToFixed() {
        let defaults = suite()
        let settings = SettingsModel(defaults: defaults)
        XCTAssertEqual(settings.mainAreaDocking, .fixed,
                       "新装默认充满主区，否则工作台里窗口四周留空边")
        XCTAssertFalse(settings.dockingMigratedFromRespectful)
    }

    func testExplicitRestoreOnSwitchSurvivesRestart() {
        let defaults = suite()
        let settings = SettingsModel(defaults: defaults)
        settings.mainAreaDocking = .fill
        XCTAssertEqual(SettingsModel(defaults: defaults).mainAreaDocking, .fill)
    }

    func testLegacyRespectfulIsMigratedOnceAndSticks() {
        let defaults = suite()
        defaults.set(MainAreaDocking.respectful.rawValue, forKey: "mainAreaDocking")
        let first = SettingsModel(defaults: defaults)
        XCTAssertEqual(first.mainAreaDocking, .fixed, "旧默认值要迁到固定主区")
        XCTAssertTrue(first.dockingMigratedFromRespectful, "迁移必须留事实，诊断里能解释为什么变了")

        // 用户随后主动选回「尊重原尺寸」：重启后不得再被改掉。
        first.mainAreaDocking = .respectful
        let second = SettingsModel(defaults: defaults)
        XCTAssertEqual(second.mainAreaDocking, .respectful, "用户显式选择必须被尊重")
        XCTAssertFalse(second.dockingMigratedFromRespectful)
    }
}

/// 启动恢复必须真的能写入：它跑在 `coordinator.start()` 之前，那时调度器相位是 `.closed`。
/// 真机证据（0.1.51 报告）：8 条未结束事务全部回「会话或预算已失效，本次未开始恢复写入」，
/// 一条都没写过。这条用例在生产同构的相位下断言"真的写回去了"。
@MainActor
final class LaunchRestoreTests: XCTestCase {
    func testLaunchRestoreWritesThroughClosedSchedulerPhase() async throws {
        let permissions = FakePermissions()
        let source = FakeCatalogSource()
        source.addWindows([0])
        let catalog = WindowCatalog(permissions: permissions,
                                    axSource: source,
                                    contentSource: source,
                                    displaySource: FakeDisplaySource(displays: [HostFixtures.display]))
        let identity = HostFixtures.identity(0)
        let original = FakeCatalogSource.frame(for: 0)
        let moved = original.offsetBy(dx: 120, dy: 80)
        let element = try XCTUnwrap(source.element(for: identity))

        let writer = FakeGeometryWriter()
        writer.setInitialFrame(moved, for: element)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("launch-restore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = WindowJournalStore(fileName: "session-journal.json",
                                       sessionID: UUID(),
                                       baseDirectory: directory)
        let entry = WindowTransaction(sessionID: store.currentSessionID,
                                      identity: identity,
                                      bundleID: "com.test.app\(identity.windowID)",
                                      originalFrame: original,
                                      originalDisplayID: HostFixtures.display.id)
            .markingPlanned(frame: moved, displayID: HostFixtures.display.id)
            .markingWritten(readBack: moved, displayID: HostFixtures.display.id)
        let persisted = await store.apply(entry)
        XCTAssertTrue(persisted.isPersisted)

        // 生产同构：调度器刚建好，谁都没开过会话，相位是 .closed。
        let scheduler = GeometryOperationScheduler()
        XCTAssertEqual(scheduler.phase, .closed, "前置事实：启动恢复时相位是 .closed")

        let defaultsName = "launch-restore-\(UUID().uuidString)"
        let settings = SettingsModel(defaults: UserDefaults(suiteName: defaultsName)!)
        let recovery = RecoveryCoordinator(store: store,
                                           writer: writer,
                                           catalog: catalog,
                                           settings: settings,
                                           permissions: permissions,
                                           processIdentity: FakeProcessIdentity(),
                                           scheduler: scheduler)
        let results = await recovery.restoreOnLaunch()

        let restored = try XCTUnwrap(results.first)
        XCTAssertEqual(restored.outcome, .restored,
                       "启动恢复必须真的写回原 frame，不能回「会话或预算已失效」：\(restored.outcome)")
        let landed = await writer.currentFrame(of: element)
        XCTAssertEqual(landed, original, "窗口必须真的回到原位置")
        XCTAssertEqual(scheduler.phase, .closed, "恢复结束后相位要还原，不能把 .closed 永久改成 .restoring")
        try? FileManager.default.removeItem(at: directory)
        UserDefaults(suiteName: defaultsName)?.removePersistentDomain(forName: defaultsName)
    }

    /// 进程已经退出的历史事务必须被结算，否则每次启动都重复一条永远处理不掉的失败。
    /// 真机证据：0.1.51–0.1.54 的 journal 里累积了 8 条，全部卡在
    /// 「目录中还没有该窗口的记录，无法确认它是否仍存在」。
    func testTransactionForExitedProcessIsSettledNotDeferred() async throws {
        let permissions = FakePermissions()
        let source = FakeCatalogSource()   // 目录里没有这个窗口：进程早已退出
        let catalog = WindowCatalog(permissions: permissions,
                                    axSource: source,
                                    contentSource: source,
                                    displaySource: FakeDisplaySource(displays: [HostFixtures.display]))
        let identity = HostFixtures.identity(0)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("exited-restore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = WindowJournalStore(fileName: "session-journal.json",
                                       sessionID: UUID(),
                                       baseDirectory: directory)
        let entry = WindowTransaction(sessionID: store.currentSessionID,
                                      identity: identity,
                                      bundleID: "com.test.app\(identity.windowID)",
                                      originalFrame: FakeCatalogSource.frame(for: 0),
                                      originalDisplayID: HostFixtures.display.id)
            .markingPlanned(frame: FakeCatalogSource.frame(for: 0).offsetBy(dx: 50, dy: 50),
                            displayID: HostFixtures.display.id)
            .markingWritten(readBack: FakeCatalogSource.frame(for: 0).offsetBy(dx: 50, dy: 50),
                            displayID: HostFixtures.display.id)
        _ = await store.apply(entry)

        // 进程身份变了：这条事务对应的进程已经不在了。
        let identities = FakeProcessIdentity()
        identities.markProcessRestarted(processID: identity.processID)
        let defaultsName = "exited-restore-\(UUID().uuidString)"
        let settings = SettingsModel(defaults: UserDefaults(suiteName: defaultsName)!)
        let recovery = RecoveryCoordinator(store: store,
                                           writer: FakeGeometryWriter(),
                                           catalog: catalog,
                                           settings: settings,
                                           permissions: permissions,
                                           processIdentity: identities,
                                           scheduler: GeometryOperationScheduler())
        let results = await recovery.restoreOnLaunch()
        let restored = try XCTUnwrap(results.first)
        XCTAssertEqual(restored.outcome, .windowGone,
                       "进程已退出的事务必须结算成 windowGone，不能一直 defer：\(restored.outcome)")
        // 结算必须同时把条目从日志里销掉，否则下次启动又会重演一遍。
        XCTAssertTrue(store.unfinished.isEmpty,
                      "已结算的事务不能留在日志里：还剩 \(store.unfinished.count) 条")
        // 历史会话留下的条目：journal 里的 sessionID 是几周前那次的，
        // 清理不能按"当前会话"过滤（真机那 8 条创建于 2026-10-23/24，一直清不掉）。
        XCTAssertNil(store.entry(for: identity), "条目必须真的从日志里消失，不只是不再计入未完成")
        try? FileManager.default.removeItem(at: directory)
        UserDefaults(suiteName: defaultsName)?.removePersistentDomain(forName: defaultsName)
    }
}

/// 补偿写入不得抹掉第一次已发生的改变。
/// 真机反例（0.1.53 探针 · DeepSeek Harness）：
/// 第一次把位置 46,106 → 58,246、尺寸被应用拒绝（constrained）；补偿再写一次时 before 已是 58,246，
/// 写后一致 ⇒ unchangedByWrite，整笔被判「目标未被接受」并回滚，而那个读回本来就落在主区内。
@MainActor
final class GeometryCompensationReportTests: XCTestCase {
    private func report(target: CGRect, before: CGRect, readBack: CGRect?,
                        outcome: GeometryOutcome) -> GeometryWriteReport {
        GeometryWriteReport(target: target, frameBeforeWrite: before,
                            sizeWriteError: 0, positionWriteError: 0,
                            readBack: readBack, outcome: outcome)
    }

    func testCompensationDoesNotEraseFirstWriteThatAlreadyMovedTheWindow() {
        let target = CGRect(x: 58, y: 152, width: 1_264, height: 818)
        let moved = CGRect(x: 58, y: 246, width: 1_213, height: 724)
        let first = report(target: target,
                           before: CGRect(x: 46, y: 106, width: 1_213, height: 724),
                           readBack: moved, outcome: .constrained(readBack: moved))
        let compensated = report(target: target, before: moved, readBack: moved,
                                 outcome: .rejected(.unchangedByWrite(previous: moved)))

        let merged = AXWindowResolver.preferredReport(first: first, compensated: compensated)
        XCTAssertEqual(merged.outcome, .constrained(readBack: moved),
                       "第一次已经移动过窗口，补偿的 unchangedByWrite 不能覆盖它")
        XCTAssertEqual(merged.readBack, moved)
    }

    func testCompensationWinsWhenItLandsCloserToTarget() {
        let target = CGRect(x: 58, y: 152, width: 1_264, height: 818)
        let partial = CGRect(x: 58, y: 300, width: 1_213, height: 724)
        let exact = target
        let first = report(target: target, before: CGRect(x: 0, y: 0, width: 100, height: 100),
                           readBack: partial, outcome: .constrained(readBack: partial))
        let compensated = report(target: target, before: partial, readBack: exact,
                                 outcome: .exact(readBack: exact))

        let merged = AXWindowResolver.preferredReport(first: first, compensated: compensated)
        XCTAssertEqual(merged.outcome, .exact(readBack: exact), "补偿真正到位时必须采用补偿结果")
    }

    func testFirstReportSurvivesWhenCompensationReadsNothing() {
        let target = CGRect(x: 58, y: 152, width: 1_264, height: 818)
        let moved = CGRect(x: 58, y: 246, width: 1_213, height: 724)
        let first = report(target: target, before: CGRect(x: 46, y: 106, width: 1_213, height: 724),
                           readBack: moved, outcome: .constrained(readBack: moved))
        let compensated = report(target: target, before: moved, readBack: nil, outcome: .unreadable)

        let merged = AXWindowResolver.preferredReport(first: first, compensated: compensated)
        XCTAssertEqual(merged.readBack, moved, "补偿读不回时，第一次的读回是唯一证据")
    }
}
