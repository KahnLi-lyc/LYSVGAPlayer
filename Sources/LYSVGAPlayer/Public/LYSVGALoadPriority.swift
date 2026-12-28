import Foundation
import os

/// 仅决定尚未开始的工作顺序，不中断正在进行的加载。
public enum LYSVGALoadPriority: Int, Comparable, Sendable {
    /// 预加载及暂不可见资源。
    case low
    /// 默认优先级。
    case normal
    /// 当前交互或需要尽快显示的资源。
    case high

    /// 按低、普通、高排序。
    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

// MARK: - 合并请求的有效优先级

/// 合并端与调度器共享轻量快照，出队时读取，避免异步更新乱序。
final class LYSVGARequestPriority: Sendable {
    /// 每个有效等待者独立登记，锁内不调用外部代码。
    private let waiters: OSAllocatedUnfairLock<[UUID: LYSVGALoadPriority]>

    /// 首次请求入队。
    init(_ priority: LYSVGALoadPriority, id: UUID) {
        waiters = OSAllocatedUnfairLock(initialState: [id: priority])
    }

    /// 后续请求复用同一工作和原始排队位置。
    func add(_ priority: LYSVGALoadPriority, id: UUID) {
        waiters.withLock { $0[id] = priority }
    }

    /// 取消只撤销对应等待者的提权。
    func remove(id: UUID) {
        waiters.withLock { $0[id] = nil }
    }

    /// 实际出队时按仍在等待的最高优先级排序。
    var current: LYSVGALoadPriority {
        waiters.withLock { $0.values.max() ?? .low }
    }
}
