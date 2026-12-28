import Foundation
import os

/// 仅诊断日志和基准测试启用计数，不采集素材内容或路径。
enum LYSVGAResourceMetrics {
    // MARK: - 指标

    /// 解析、两阶段实际解码、缓存命中及合并。
    enum Event: String {
        case assetDecode, deferredDecode, eagerDecode, imageHit, imageJoin
    }

    /// nil 表示不采集，避免常规播放产生统计字典。
    private static let counts = OSAllocatedUnfairLock<[String: Int]?>(initialState: nil)

    /// 仅在开关变化时启停计数。
    static func setLogging(_ enabled: Bool) {
        counts.withLock { $0 = enabled ? [:] : nil }
    }

    /// 计数点位于真实工作开始处，不按播放器数量推算。
    static func record(_ event: Event) {
        counts.withLock { $0?[event.rawValue, default: 0] += 1 }
    }

    /// 开始一次新的测量。
    static func reset() {
        setLogging(true)
    }

    /// 返回当前累计值。
    static func snapshot() -> [String: Int] {
        counts.withLock { $0 ?? [:] }
    }
}
