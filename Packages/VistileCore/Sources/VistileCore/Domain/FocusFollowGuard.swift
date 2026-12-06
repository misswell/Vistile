import Foundation

/// 焦点跟随的准入判据：什么时候"前台变了"值得当作**用户意图**去跟随。
///
/// 两条真机缺陷都出在这里，所以规则必须是可单测的纯逻辑，而不是散在协调器里的时序判断：
///
/// 1. **回声**：进入工作台/交换时是我们自己把目标应用带到前台，紧随其后的激活通知
///    是我们造成的。把它当用户意图就会在目标应用还在冷启动、句柄表还没建好时
///    发起一次必然读空的跟随，随后整场退出（真机 22:19:50 播放过渡 → 22:19:51 退出）。
/// 2. **互抢**：工作台里两个窗口 A/B，跟随 A 会激活 A、跟随 B 会激活 B；每一次激活
///    又产生下一次通知。没有最小间隔就会来回翻（真机 22:19:59–22:20:03 四次交换）。
public struct FocusFollowGuard: Equatable, Sendable {
    /// 我们自己激活之后的回声窗。
    public var echoWindow: TimeInterval
    /// 连续两次跟随之间的最小间隔。
    public var cooldown: TimeInterval

    public init(echoWindow: TimeInterval = 1.0, cooldown: TimeInterval = 0.9) {
        self.echoWindow = echoWindow
        self.cooldown = cooldown
    }

    public enum Decision: Equatable, Sendable {
        case follow
        /// 距我们自己激活不足回声窗。
        case echo(elapsed: TimeInterval)
        /// 距上次跟随不足冷却间隔。
        case cooling(elapsed: TimeInterval)
    }

    /// - Parameters:
    ///   - now: 单调时钟当前时刻。
    ///   - lastSelfActivation: 我们最后一次发出激活的时刻；`nil` 表示本次会话还没激活过。
    ///   - lastFollow: 上一次真正开始跟随的时刻；`nil` 表示还没跟随过。
    public func decide(now: TimeInterval,
                       lastSelfActivation: TimeInterval?,
                       lastFollow: TimeInterval?) -> Decision {
        if let activation = lastSelfActivation {
            let elapsed = now - activation
            // 负值说明时钟口径不同（测试注入或回绕）：按"刚发生"处理，宁可少跟一次。
            if elapsed < echoWindow { return .echo(elapsed: elapsed) }
        }
        if let follow = lastFollow {
            let elapsed = now - follow
            if elapsed < cooldown { return .cooling(elapsed: elapsed) }
        }
        return .follow
    }
}
