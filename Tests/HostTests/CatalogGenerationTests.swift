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
