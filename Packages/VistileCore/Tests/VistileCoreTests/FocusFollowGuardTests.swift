import Testing
import Foundation
@testable import VistileCore

@Suite("焦点跟随准入")
struct FocusFollowGuardTests {
    private let guardrail = FocusFollowGuard(echoWindow: 1.0, cooldown: 0.9)

    @Test("没有激活也没有跟随过：允许跟随")
    func freshSessionFollows() {
        #expect(guardrail.decide(now: 100, lastSelfActivation: nil, lastFollow: nil) == .follow)
    }

    @Test("刚由我们自己激活：这是回声，不许跟随")
    func echoWithinWindowIsRejected() {
        let decision = guardrail.decide(now: 100.4, lastSelfActivation: 100, lastFollow: nil)
        guard case let .echo(elapsed) = decision else {
            Issue.record("期望回声，实际 \(decision)")
            return
        }
        #expect(abs(elapsed - 0.4) < 1e-6)
    }

    @Test("回声窗过去之后才允许跟随")
    func followsAfterEchoWindow() {
        #expect(guardrail.decide(now: 101.1, lastSelfActivation: 100, lastFollow: nil) == .follow)
    }

    @Test("冷却窗内的第二次跟随被挡下：A/B 不许互抢")
    func coolingBlocksRapidFollows() {
        let decision = guardrail.decide(now: 100.3, lastSelfActivation: 90, lastFollow: 100)
        guard case let .cooling(elapsed) = decision else {
            Issue.record("期望冷却，实际 \(decision)")
            return
        }
        #expect(abs(elapsed - 0.3) < 1e-6)
    }

    @Test("冷却窗过去后恢复跟随")
    func followsAfterCooldown() {
        #expect(guardrail.decide(now: 101.0, lastSelfActivation: 90, lastFollow: 100) == .follow)
    }

    @Test("回声优先于冷却：两条都命中时按回声报告")
    func echoTakesPrecedence() {
        let decision = guardrail.decide(now: 100.2, lastSelfActivation: 100, lastFollow: 100)
        guard case .echo = decision else {
            Issue.record("期望回声优先，实际 \(decision)")
            return
        }
    }

    @Test("时钟倒退不放过跟随：按刚发生处理")
    func backwardsClockIsTreatedAsEcho() {
        let decision = guardrail.decide(now: 99, lastSelfActivation: 100, lastFollow: nil)
        guard case .echo = decision else {
            Issue.record("期望按回声处理，实际 \(decision)")
            return
        }
    }
}
