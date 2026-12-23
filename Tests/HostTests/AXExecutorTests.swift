import ApplicationServices
import XCTest
@testable import Vistile

private final class AXExecutorEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []

    func append(_ event: String) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    var snapshot: [String] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}

@MainActor
final class AXExecutorTests: XCTestCase {
    func testOpenCodeDirectWriteRestoresEnhancedUIEvenOnFailure() {
        func trace(_ bundle: String, initial: Bool? = true, voiceOver: Bool = false) -> [String] {
            var state = initial
            var events: [String] = []
            let result = AXWindowResolver.withDirectGeometryWrite(
                bundleID: bundle, voiceOver: voiceOver, enhanced: { state },
                setEnhanced: { state = $0; events.append("enhanced=\($0)") },
                write: { events.append("write"); return AXError.cannotComplete })
            XCTAssertEqual(result, .cannotComplete)
            XCTAssertEqual(state, initial)
            return events
        }
        XCTAssertEqual(trace("ai.opencode.desktop.dev"), ["enhanced=false", "write", "enhanced=true"])
        XCTAssertEqual(trace("ai.opencode.desktop", initial: nil), ["write"])
        XCTAssertEqual(trace("ai.opencode.desktop", initial: false), ["write"])
        XCTAssertEqual(trace("ai.opencode.desktop", voiceOver: true), ["write"])
        XCTAssertEqual(trace("com.google.Chrome"), ["write"])
    }

    func testMinimizedReadBackWaitsForDockAndStopsOnRevocation() async {
        var values: ArraySlice<Bool?> = [true, nil, true, false, true]
        let outcome = await AXWindowResolver.confirmMinimized(false, gap: 0, canRetry: { true }) {
            values.popFirst() ?? nil
        }
        XCTAssertEqual(outcome, .changed)
        XCTAssertEqual(values.count, 1)
        var reads = 0
        let stopped = await AXWindowResolver.confirmMinimized(false, gap: 0, canRetry: { false }) {
            reads += 1
            return true
        }
        XCTAssertEqual(reads, 1)
        guard case .notApplied = stopped else { return XCTFail("Unconfirmed restoration") }
    }

    func testReadBackWaitsPastOldAndIntermediateFrames() async {
        let target = CGRect(x: -1852, y: 58, width: 1609, height: 903)
        let old = CGRect(x: -1852, y: -76, width: 1864, height: 1050)
        let resizing = CGRect(x: -1852, y: 53, width: 1617, height: 908)
        let moving = target.offsetBy(dx: 0, dy: -4)
        var frames = [old, resizing, moving, target][...]

        let readBack = await AXReadBackRetry.read(attempts: 5, gap: 0, accepts: { $0 == target }) {
            frames.popFirst()
        }

        XCTAssertEqual(readBack, target)
        XCTAssertTrue(frames.isEmpty)
    }

    func testReadBackReturnsLatestFrameWhenTargetNeverArrives() async {
        let first = CGRect(x: 10, y: 30, width: 500, height: 300)
        let latest = first.offsetBy(dx: 0, dy: 4)
        var frames: ArraySlice<CGRect?> = [first, latest, nil][...]

        let readBack = await AXReadBackRetry.read(attempts: 3, gap: 0, accepts: { _ in false }) {
            frames.popFirst() ?? nil
        }

        XCTAssertEqual(readBack, latest)
        XCTAssertTrue(frames.isEmpty)
    }

    func testReadBackStopsAfterPermitIsRevoked() async {
        var allowed = true
        var reads = 0
        let readBack = await AXReadBackRetry.read(attempts: 5, gap: 0, accepts: { _ in false },
                                                 canRetry: { allowed }) {
            reads += 1
            allowed = false
            return reads
        }

        XCTAssertEqual(readBack, 1)
        XCTAssertEqual(reads, 1)
    }

    func testReadBackRetryDoesNotBlockOtherAXWork() async {
        let executor = AXExecutor()
        let firstReadStarted = expectation(description: "first read attempt started")
        firstReadStarted.assertForOverFulfill = false

        let retry = Task {
            await AXReadBackRetry.read(attempts: 3, gap: 0.3) {
                await executor.submit {
                    firstReadStarted.fulfill()
                    return nil as Int?
                }
            }
        }

        await fulfillment(of: [firstReadStarted], timeout: 1)
        let started = CACurrentMediaTime()
        let probe = await executor.submit { true }
        let elapsed = CACurrentMediaTime() - started

        XCTAssertTrue(probe)
        XCTAssertLessThan(elapsed, 0.15,
                          "A delayed read-back retry must yield the shared AX queue")
        _ = await retry.value
    }

    func testInteractiveAXWorkRunsBetweenDiscoveryJobsWithoutPreemptingActiveJob() async {
        let executor = AXExecutor()
        let recorder = AXExecutorEventRecorder()
        let activeStarted = expectation(description: "active discovery job started")
        let releaseActive = DispatchSemaphore(value: 0)

        let active = Task {
            await executor.submit(priority: .discovery) {
                recorder.append("active-start")
                activeStarted.fulfill()
                releaseActive.wait()
                recorder.append("active-end")
            }
        }
        await fulfillment(of: [activeStarted], timeout: 1)

        let discovery = Task {
            await executor.submit(priority: .discovery) { recorder.append("discovery") }
        }
        await waitForQueuedJobs(1, executor: executor)

        let interactive = Task {
            await executor.submit(priority: .interactive) { recorder.append("interactive") }
        }
        await waitForQueuedJobs(2, executor: executor)
        XCTAssertEqual(recorder.snapshot, ["active-start"], "An active AX job must finish atomically")

        releaseActive.signal()
        await active.value
        await interactive.value
        await discovery.value

        XCTAssertEqual(recorder.snapshot,
                       ["active-start", "active-end", "interactive", "discovery"])
    }

    func testUnexpectedAXTypesAreIgnoredInsteadOfTrapping() throws {
        var size = CGSize(width: 320, height: 200)
        let sizeValue = try XCTUnwrap(AXValueCreate(.cgSize, &size))
        XCTAssertNil(AXElementValues.point(from: sizeValue))

        var point = CGPoint(x: 20, y: 30)
        let pointValue = try XCTUnwrap(AXValueCreate(.cgPoint, &point))
        XCTAssertNil(AXElementValues.size(from: pointValue))
        XCTAssertEqual(AXElementValues.rect(position: pointValue, size: sizeValue), CGRect(origin: point, size: size))
        XCTAssertNil(AXElementValues.rect(position: sizeValue, size: pointValue))
        XCTAssertNil(AXElementValues.rect(position: pointValue, size: kCFNull))
        XCTAssertNil(AXElementValues.windowElement(from: NSNumber(value: 42)))
    }

    private func waitForQueuedJobs(_ count: Int, executor: AXExecutor) async {
        for _ in 0..<100 {
            if executor.queuedJobCount >= count { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail("Expected at least \(count) queued AX jobs")
    }
}

/// 分道是为了"一个忙应用不拖住别的应用"。这三条用例锁住分道的三个不变量：
/// 道内串行、道间并行、共享道（写入与恢复）不被进程道占满。
@MainActor
final class AXExecutorLaneTests: XCTestCase {
    func testSlowProcessLaneDoesNotBlockAnotherProcessLane() async {
        let executor = AXExecutor()
        let slowStarted = expectation(description: "slow lane started")
        let releaseSlow = DispatchSemaphore(value: 0)

        let slow = Task {
            await executor.submit(priority: .discovery, pid: 9001) {
                slowStarted.fulfill()
                releaseSlow.wait()
            }
        }
        await fulfillment(of: [slowStarted], timeout: 1)

        let started = CACurrentMediaTime()
        await executor.submit(priority: .discovery, pid: 9002) { }
        let elapsed = CACurrentMediaTime() - started
        XCTAssertLessThan(elapsed, 0.2,
                          "另一个进程的道必须能在慢进程的道还在跑时立刻执行")

        releaseSlow.signal()
        await slow.value
    }

    func testSharedLaneRunsWhileProcessLanesAreSaturated() async {
        let executor = AXExecutor()
        let gate = DispatchSemaphore(value: 0)
        let startedCount = expectation(description: "all process lanes started")
        startedCount.expectedFulfillmentCount = AXExecutor.maximumActiveProcessLanes
        startedCount.assertForOverFulfill = false
        var blockers: [Task<Void, Never>] = []

        for offset in 0..<AXExecutor.maximumActiveProcessLanes {
            let pid = pid_t(9100 + offset)
            blockers.append(Task {
                await executor.submit(priority: .discovery, pid: pid) {
                    startedCount.fulfill()
                    gate.wait()
                }
            })
        }
        await fulfillment(of: [startedCount], timeout: 2)

        // 进程道全满，写入/恢复所在的共享道仍必须有执行位。
        let sharedStarted = expectation(description: "shared lane started")
        let shared = Task {
            await executor.submit(priority: .interactive) { sharedStarted.fulfill() }
        }
        await fulfillment(of: [sharedStarted], timeout: 1)

        for _ in blockers { gate.signal() }
        for blocker in blockers { await blocker.value }
        await shared.value
    }

    func testProcessLaneKeepsPriorityAndOrderInsideItself() async {
        let executor = AXExecutor()
        let recorder = AXExecutorEventRecorder()
        let activeStarted = expectation(description: "active job started")
        let releaseActive = DispatchSemaphore(value: 0)

        let active = Task {
            await executor.submit(priority: .discovery, pid: 9200) {
                recorder.append("active-start")
                activeStarted.fulfill()
                releaseActive.wait()
                recorder.append("active-end")
            }
        }
        await fulfillment(of: [activeStarted], timeout: 1)

        let discovery = Task {
            await executor.submit(priority: .discovery, pid: 9200) { recorder.append("discovery") }
        }
        await waitForQueuedJobs(1, executor: executor)
        let interactive = Task {
            await executor.submit(priority: .interactive, pid: 9200) { recorder.append("interactive") }
        }
        await waitForQueuedJobs(2, executor: executor)
        XCTAssertEqual(recorder.snapshot, ["active-start"], "同一道内一个 job 必须原子执行完")
        releaseActive.signal()
        await active.value
        await interactive.value
        await discovery.value
        XCTAssertEqual(recorder.snapshot,
                       ["active-start", "active-end", "interactive", "discovery"])
    }

    private func waitForQueuedJobs(_ count: Int, executor: AXExecutor) async {
        for _ in 0..<200 {
            if executor.queuedJobCount >= count { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail("Expected at least \(count) queued AX jobs")
    }
}
